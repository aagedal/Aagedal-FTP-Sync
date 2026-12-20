import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import simd
import SwiftMediaMetadata
import UniformTypeIdentifiers

/// Request to render an Auto Edited JPEG copy using the Photo Agent Metal pipeline.
struct AutoDraftRenderRequest: Sendable {
    let sourceImageURL: URL
    let metadataSourceURL: URL
    let sidecarURL: URL?
    let relativePath: String
    let draft: ResolvedAutoDraftChanges
    let settings: MetadataAutoDraftSettings
    let destinationURL: URL
}

/// Uniform struct matching `AutoDevelopEdit.metal::AutoDevelopEditParams`.
private struct AutoDevelopEditParams {
    var whiteBalanceMatrix: simd_float3x3 = matrix_identity_float3x3
    var vibrance: Float = 0
    var saturation: Float = 1
    var lutDomainMin: Float = AutoDevelopToneCurveGenerator.domainMin
    var lutDomainMax: Float = AutoDevelopToneCurveGenerator.domainMax
    var activeFlags: UInt32 = 0
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

/// Serialized, offscreen Photo Agent renderer for Auto Edited JPEG outputs.
///
/// Mirrors Aagedal Photo Agent's `EditedImageRenderer` + `MetalEditPipeline` global shader
/// pass (white balance 3×3 matrix, 4096-entry ACR tone LUT + highlight desaturation,
/// vibrance, saturation, SDR output tonemap) and copies EXIF/IPTC/XMP metadata onto the
/// rendered JPEG with `crs:AlreadyApplied="True"`.
actor AutoDevelopImageRenderer {
    static let shared = AutoDevelopImageRenderer()
    static let dependencyRevision = "photo-agent-renderer-v1"

    nonisolated let renderQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        renderQueue.asUnownedSerialExecutor()
    }

    private static let linearColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private let metalDevice: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let computePipeline: MTLComputePipelineState?
    private let ciContext: CIContext

    var isMetalPipelineActive: Bool { computePipeline != nil }

    init(
        renderQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "no.aagedal.ftp-sync.auto-draft-render",
            qos: .utility
        )
    ) {
        self.renderQueue = renderQueue
        assert(MemoryLayout<AutoDevelopEditParams>.stride == 80)

        let device = MTLCreateSystemDefaultDevice()
        let queue = device?.makeCommandQueue()
        let library = device?.makeDefaultLibrary()
            ?? (try? device?.makeDefaultLibrary(bundle: Bundle(for: BundleLookupToken.self)))
        let pipeline = library?.makeFunction(name: "autoDevelopGlobalEdit")
            .flatMap { try? device?.makeComputePipelineState(function: $0) }

        self.metalDevice = device
        self.commandQueue = queue
        self.computePipeline = pipeline
        if let device {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .workingFormat: CIFormat.RGBAh,
                .workingColorSpace: Self.linearColorSpace,
                .cacheIntermediates: false,
            ])
        } else {
            self.ciContext = CIContext(options: [
                .workingFormat: CIFormat.RGBAh,
                .workingColorSpace: Self.linearColorSpace,
                .cacheIntermediates: false,
            ])
        }
    }

    private final class BundleLookupToken {}

    /// Renders `request.sourceImageURL` with `request.draft` into `request.destinationURL`
    /// as an sRGB JPEG and copies EXIF/IPTC/XMP metadata from `request.metadataSourceURL`
    /// (plus `request.sidecarURL` for RAW sources).
    func renderJPEG(_ request: AutoDraftRenderRequest) throws -> Int64 {
        try Task.checkCancellation()
        return try autoreleasepool {
            let decoded = try decodeExportSource(
                from: request.sourceImageURL,
                relativePath: request.relativePath,
                draft: request.draft,
                maxLongEdge: request.settings.maxLongEdge
            )
            try Task.checkCancellation()

            var renderSettings = request.draft.settings
            renderSettings.asShotNeutralTemperature = decoded.asShotNeutralTemperature
            renderSettings.asShotNeutralTint = decoded.asShotNeutralTint
            renderSettings.sourceHasHDRHeadroom = decoded.sourceHasHDRHeadroom ? true : nil

            let edited = applyEdits(to: decoded.image, settings: renderSettings)
            try Task.checkCancellation()

            let sized = limitResolution(edited, maxLongEdge: request.settings.maxLongEdge)
            try Task.checkCancellation()

            try encodeSRGBJPEG(
                sized,
                to: request.destinationURL,
                quality: Double(request.settings.jpegQuality) / 100.0
            )
            try Task.checkCancellation()

            try copyMetadataToRenderedJPEG(
                from: request.metadataSourceURL,
                sidecarURL: request.sidecarURL,
                relativePath: request.relativePath,
                bakedDraft: request.draft,
                settings: request.settings,
                to: request.destinationURL
            )

            let values = try request.destinationURL.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size > 0 else {
                throw AppError.transferFailed("The rendered Auto Edited JPEG could not be verified.")
            }
            return Int64(size)
        }
    }

    /// Computes deterministic rendered `.jpg` relative paths for a batch of source relative paths.
    /// Unique stems map directly to `<stem>.jpg`; colliding photo stems (such as a RAW+JPEG pair
    /// `IMG_001.ARW` and `IMG_001.JPG`) are disambiguated with their uppercase source extension
    /// (`IMG_001_ARW.jpg` and `IMG_001_JPG.jpg`) so neither overwrites the other.
    /// Optional rendered filename suffixes (custom suffix and/or standard `_aftp_edited`) are appended
    /// before `.jpg` so suffix-exclusion filters match both regular and disambiguated filenames.
    /// Non-photo companions (such as `.xmp` sidecars or `.wav` voice memos) are ignored.
    static func renderedRelativePath(
        for relativePath: String,
        allCandidatePaths: [String],
        settings: MetadataAutoDraftSettings? = nil
    ) -> String {
        let photoExtensions = FilterPreset.photos.extensions
        let baseKey = normalizedStemPath(for: relativePath)
        let matching = allCandidatePaths.filter { candidate in
            guard normalizedStemPath(for: candidate) == baseKey else { return false }
            let ext = (candidate as NSString).pathExtension.lowercased()
            guard let photoExtensions else { return !ext.isEmpty }
            return photoExtensions.contains(ext)
        }
        let nsPath = relativePath as NSString
        let directory = nsPath.deletingLastPathComponent
        let filename = nsPath.lastPathComponent as NSString
        let stem = filename.deletingPathExtension
        let ext = filename.pathExtension.uppercased()

        var matchingExtensions = Set(matching.map { ($0 as NSString).pathExtension.lowercased() })
        if !ext.isEmpty {
            matchingExtensions.insert(ext.lowercased())
        }
        var outputStem: String
        if matchingExtensions.count > 1, !ext.isEmpty {
            outputStem = "\(stem)_\(ext)"
        } else {
            outputStem = stem
        }
        if let settings {
            if !settings.customFilenameSuffix.isEmpty {
                outputStem += settings.customFilenameSuffix
            }
            if settings.addStandardFilenameSuffix,
               !outputStem.lowercased().hasSuffix(MetadataAutoDraftSettings.standardEditedSuffix) {
                outputStem += MetadataAutoDraftSettings.standardEditedSuffix
            }
        }
        let renderedName = "\(outputStem).jpg"
        return directory.isEmpty ? renderedName : "\(directory)/\(renderedName)"
    }

    private static func normalizedStemPath(for relativePath: String) -> String {
        let nsPath = relativePath as NSString
        let directory = nsPath.deletingLastPathComponent
        let stem = (nsPath.lastPathComponent as NSString).deletingPathExtension
        let joined = directory.isEmpty ? stem : "\(directory)/\(stem)"
        return joined.precomposedStringWithCanonicalMapping.lowercased()
    }

    // MARK: - Source Decoding

    private struct DecodedExportSource {
        let image: CIImage
        let asShotNeutralTemperature: Double
        let asShotNeutralTint: Double
        let sourceHasHDRHeadroom: Bool
    }

    private func decodeExportSource(
        from url: URL,
        relativePath: String,
        draft: ResolvedAutoDraftChanges,
        maxLongEdge: Int?
    ) throws -> DecodedExportSource {
        let orientation = AutoDevelopImageAnalyzer.fileEXIFOrientation(at: url)
        let decodeMaxPixelSize: CGFloat? = {
            guard let maxLongEdge, maxLongEdge > 0 else { return nil }
            let padded = CGFloat(maxLongEdge) * 1.04 + 8
            guard let nativeLongest = AutoDevelopImageAnalyzer.nativeLongestSide(of: url),
                  nativeLongest > padded * 1.5 else {
                return nil
            }
            return padded
        }()

        if MetadataWriter.usesXMPSidecar(for: relativePath) {
            var rawResult = try AutoDevelopImageAnalyzer.decodeRAW(
                from: url,
                maxPixelSize: decodeMaxPixelSize,
                orientation: orientation
            )
            // Never let header-based scaleFactor rounding shrink below the requested maxLongEdge.
            if let maxLongEdge, maxLongEdge > 0, let decoded = rawResult,
               max(decoded.image.extent.width, decoded.image.extent.height) < CGFloat(maxLongEdge) {
                rawResult = try AutoDevelopImageAnalyzer.decodeRAW(
                    from: url,
                    maxPixelSize: nil,
                    orientation: orientation
                )
            }
            if let rawResult {
                return DecodedExportSource(
                    image: rawResult.image,
                    asShotNeutralTemperature: Double(rawResult.neutralTemperature),
                    asShotNeutralTint: Double(rawResult.neutralTint),
                    sourceHasHDRHeadroom: true
                )
            }
            guard let fallback = CIImage(contentsOf: url, options: [
                .applyOrientationProperty: true,
                .expandToHDR: true,
                .toneMapHDRtoSDR: false,
            ]) else {
                throw AppError.transferFailed("Could not decode RAW image for Auto Edited rendering.")
            }
            return DecodedExportSource(
                image: downsampledForExport(fallback, maxPixelSize: decodeMaxPixelSize),
                asShotNeutralTemperature: draft.asShotNeutralTemperature,
                asShotNeutralTint: draft.asShotNeutralTint,
                sourceHasHDRHeadroom: true
            )
        } else {
            // Decode non-RAW images as SDR to match AutoDevelopImageAnalyzer.decodeNonRAW
            // and avoid expanding gain-map HDR pixels above 1.0 without an HDR tone-map pass.
            let options: [CIImageOption: Any] = [
                .applyOrientationProperty: true,
                .toneMapHDRtoSDR: false,
            ]
            guard let ciImage = CIImage(contentsOf: url, options: options) else {
                throw AppError.transferFailed("Could not decode image for Auto Edited rendering.")
            }
            return DecodedExportSource(
                image: downsampledForExport(ciImage, maxPixelSize: decodeMaxPixelSize),
                asShotNeutralTemperature: 6_500,
                asShotNeutralTint: 0,
                sourceHasHDRHeadroom: false
            )
        }
    }

    private func downsampledForExport(_ image: CIImage, maxPixelSize: CGFloat?) -> CIImage {
        guard let maxPixelSize, maxPixelSize > 0 else { return image }
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest.isFinite, longest > maxPixelSize else { return image }
        let scale = maxPixelSize / longest
        let targetWidth = max(1, (extent.width * scale).rounded())
        let targetHeight = max(1, (extent.height * scale).rounded())
        return image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .clampedToExtent()
            .transformed(
                by: CGAffineTransform(scaleX: targetWidth / extent.width, y: targetHeight / extent.height),
                highQualityDownsample: true
            )
            .cropped(to: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    }

    // MARK: - Photo Agent Metal + CIFilter Render

    private func applyEdits(to input: CIImage, settings: AutoDevelopCameraRawSettings) -> CIImage {
        let extent = input.extent
        guard !extent.isEmpty, extent.width.isFinite, extent.height.isFinite else { return input }
        let normalized = extent.origin == .zero
            ? input
            : input.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))

        let hasTone = !AutoDevelopToneCurveGenerator.isIdentity(settings: settings)
        let hasVibrance = (settings.vibrance ?? 0) != 0
        let hasSaturation = (settings.saturation ?? 0) != 0
        let refTemp = settings.asShotNeutralTemperature ?? 6_500
        let refTint = settings.asShotNeutralTint ?? 0
        let wbTarget = settings.resolvedWhiteBalanceTarget(
            absoluteDefaultTemperature: refTemp,
            absoluteDefaultTint: refTint
        )
        let hasWB = wbTarget != nil
        let hasHDRHeadroom = settings.sourceHasHDRHeadroom == true && (settings.hdrEditMode ?? 0) != 1

        guard hasTone || hasVibrance || hasSaturation || hasWB || hasHDRHeadroom else {
            return normalized
        }

        if let metalOutput = renderWithMetal(
            normalized,
            settings: settings,
            hasTone: hasTone,
            hasVibrance: hasVibrance,
            hasSaturation: hasSaturation,
            wbTarget: wbTarget,
            reference: (refTemp, refTint),
            hasHDRHeadroom: hasHDRHeadroom
        ) {
            return metalOutput
        }
        return applyCIFilterFallback(
            to: normalized,
            settings: settings,
            wbTarget: wbTarget,
            reference: (refTemp, refTint),
            hasHDRHeadroom: hasHDRHeadroom
        )
    }

    private func renderWithMetal(
        _ input: CIImage,
        settings: AutoDevelopCameraRawSettings,
        hasTone: Bool,
        hasVibrance: Bool,
        hasSaturation: Bool,
        wbTarget: (temperature: Double, tint: Double)?,
        reference: (temperature: Double, tint: Double),
        hasHDRHeadroom: Bool
    ) -> CIImage? {
        guard let device = metalDevice,
              let commandQueue,
              let computePipeline else {
            return nil
        }

        let maxDim: CGFloat = 16_384
        var working = input
        if input.extent.width > maxDim || input.extent.height > maxDim {
            let scale = min(maxDim / input.extent.width, maxDim / input.extent.height)
            working = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let width = Int(working.extent.width.rounded())
        let height = Int(working.extent.height.rounded())
        guard width >= 1, height >= 1 else { return nil }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead, .shaderWrite]
        srcDesc.storageMode = .private

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        dstDesc.usage = [.shaderRead, .shaderWrite]
        dstDesc.storageMode = .private

        guard let srcTexture = device.makeTexture(descriptor: srcDesc),
              let dstTexture = device.makeTexture(descriptor: dstDesc),
              let lutTexture = makeToneLUTTexture(device: device, settings: hasTone ? settings : nil),
              let uploadCommandBuffer = commandQueue.makeCommandBuffer(),
              let computeCommandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let destination = CIRenderDestination(
            width: width,
            height: height,
            pixelFormat: .rgba16Float,
            commandBuffer: uploadCommandBuffer,
            mtlTextureProvider: { srcTexture }
        )
        destination.isFlipped = true
        destination.colorSpace = Self.linearColorSpace

        let translated = working.transformed(by: CGAffineTransform(
            translationX: -working.extent.origin.x,
            y: -working.extent.origin.y
        ))
        do {
            try ciContext.startTask(
                toRender: translated,
                from: CGRect(x: 0, y: 0, width: width, height: height),
                to: destination,
                at: .zero
            )
        } catch {
            return nil
        }
        uploadCommandBuffer.commit()

        var params = AutoDevelopEditParams()
        var flags: UInt32 = 0
        if hasTone { flags |= (1 << 0) }
        if hasVibrance {
            flags |= (1 << 1)
            params.vibrance = Float(settings.vibrance ?? 0) / 100.0
        }
        if hasSaturation {
            flags |= (1 << 2)
            params.saturation = Float(min(max(1.0 + Double(settings.saturation ?? 0) / 100.0, 0.0), 2.0))
        }
        if let wbTarget {
            flags |= (1 << 3)
            params.whiteBalanceMatrix = AutoDevelopDraftService.extractWBMatrix(
                temperature: wbTarget.temperature,
                tint: wbTarget.tint,
                reference: reference
            )
        }
        if hasHDRHeadroom { flags |= (1 << 7) }
        params.activeFlags = flags

        guard let encoder = computeCommandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(computePipeline)
        encoder.setTexture(srcTexture, index: 0)
        encoder.setTexture(dstTexture, index: 1)
        encoder.setTexture(lutTexture, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<AutoDevelopEditParams>.stride, index: 0)

        let threadWidth = computePipeline.threadExecutionWidth
        let threadHeight = max(1, computePipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        let threadsPerGroup = MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()

        computeCommandBuffer.commit()
        uploadCommandBuffer.waitUntilCompleted()
        computeCommandBuffer.waitUntilCompleted()
        guard uploadCommandBuffer.status == .completed,
              computeCommandBuffer.status == .completed else {
            return nil
        }

        // CIImage(mtlTexture:) produces a vertically flipped image relative to isFlipped=true upload.
        return CIImage(mtlTexture: dstTexture, options: [.colorSpace: Self.linearColorSpace])?
            .oriented(.downMirrored)
    }

    private func makeToneLUTTexture(
        device: MTLDevice,
        settings: AutoDevelopCameraRawSettings?
    ) -> MTLTexture? {
        let lut = AutoDevelopToneCurveGenerator.generateLUT(
            settings: settings,
            includeOutputToneMap: false
        )
        let desc = MTLTextureDescriptor()
        desc.textureType = .type1D
        desc.pixelFormat = .r32Float
        desc.width = lut.count
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        lut.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake1D(0, lut.count),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: 0
            )
        }
        return texture
    }

    private func applyCIFilterFallback(
        to input: CIImage,
        settings: AutoDevelopCameraRawSettings,
        wbTarget: (temperature: Double, tint: Double)?,
        reference: (temperature: Double, tint: Double),
        hasHDRHeadroom: Bool
    ) -> CIImage {
        var output = input

        if let wbTarget, let filter = CIFilter(name: "CITemperatureAndTint") {
            filter.setValue(output, forKey: kCIInputImageKey)
            filter.setValue(CIVector(x: wbTarget.temperature, y: wbTarget.tint), forKey: "inputNeutral")
            filter.setValue(CIVector(x: reference.temperature, y: reference.tint), forKey: "inputTargetNeutral")
            if let filtered = filter.outputImage { output = filtered }
        }

        if !AutoDevelopToneCurveGenerator.isIdentity(settings: settings) || hasHDRHeadroom {
            let lut = AutoDevelopToneCurveGenerator.generateLUT(
                settings: settings,
                includeOutputToneMap: hasHDRHeadroom
            )
            let points = AutoDevelopToneCurveGenerator.sampleForToneCurve(lut)
            if let filter = CIFilter(name: "CIToneCurve") {
                filter.setValue(output, forKey: kCIInputImageKey)
                filter.setValue(CIVector(x: points[0].x, y: points[0].y), forKey: "inputPoint0")
                filter.setValue(CIVector(x: points[1].x, y: points[1].y), forKey: "inputPoint1")
                filter.setValue(CIVector(x: points[2].x, y: points[2].y), forKey: "inputPoint2")
                filter.setValue(CIVector(x: points[3].x, y: points[3].y), forKey: "inputPoint3")
                filter.setValue(CIVector(x: points[4].x, y: points[4].y), forKey: "inputPoint4")
                if let filtered = filter.outputImage { output = filtered }
            }
        }

        if let vib = settings.vibrance, vib != 0, let filter = CIFilter(name: "CIVibrance") {
            filter.setValue(output, forKey: kCIInputImageKey)
            filter.setValue(min(max(Double(vib) / 100.0, -1.0), 1.0), forKey: "inputAmount")
            if let filtered = filter.outputImage { output = filtered }
        }

        if let sat = settings.saturation, sat != 0, let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(output, forKey: kCIInputImageKey)
            filter.setValue(min(max(1.0 + Double(sat) / 100.0, 0.0), 2.0), forKey: kCIInputSaturationKey)
            if let filtered = filter.outputImage { output = filtered }
        }

        return output
    }

    // MARK: - Resize & JPEG Encode

    private func limitResolution(_ image: CIImage, maxLongEdge: Int?) -> CIImage {
        guard let maxLongEdge, maxLongEdge > 0 else { return image }
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest.isFinite, longest > CGFloat(maxLongEdge) else { return image }
        let scale = CGFloat(maxLongEdge) / longest
        let targetWidth = max(1, (extent.width * scale).rounded())
        let targetHeight = max(1, (extent.height * scale).rounded())
        return image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .clampedToExtent()
            .transformed(
                by: CGAffineTransform(scaleX: targetWidth / extent.width, y: targetHeight / extent.height),
                highQualityDownsample: true
            )
            .cropped(to: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    }

    private func encodeSRGBJPEG(_ image: CIImage, to url: URL, quality: Double) throws {
        guard let cgImage = ciContext.createCGImage(
            image,
            from: image.extent,
            format: .RGBA8,
            colorSpace: Self.srgbColorSpace
        ) else {
            throw AppError.transferFailed("Could not materialize rendered pixels for Auto Edited JPEG.")
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw AppError.transferFailed("Could not create JPEG encoder for Auto Edited output.")
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.5), 1.0),
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw AppError.transferFailed("Could not write rendered Auto Edited JPEG.")
        }
    }

    /// Joins an optional rendered-output description suffix onto an existing description,
    /// always separating non-empty text with a single automatic space and omitting any
    /// leading space when the existing description is empty.
    static func appendingDescriptionSuffix(_ suffix: String, to existing: String?) -> String {
        let cleanSuffix = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSuffix.isEmpty else {
            return existing ?? ""
        }
        let trimmedExisting = existing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedExisting.isEmpty else {
            return cleanSuffix
        }
        return "\(trimmedExisting) \(cleanSuffix)"
    }

    // MARK: - Rendered Metadata Copy (Matching Photo Agent's SwiftExifWriteEngine)

    private func copyMetadataToRenderedJPEG(
        from sourceURL: URL,
        sidecarURL: URL?,
        relativePath: String,
        bakedDraft: ResolvedAutoDraftChanges,
        settings: MetadataAutoDraftSettings,
        to destinationURL: URL
    ) throws {
        var destMetadata = try ImageMetadata.read(from: destinationURL)
        let sourceMetadata = try? ImageMetadata.read(from: sourceURL)

        if let sourceMetadata {
            destMetadata.exif = sourceMetadata.exif
            destMetadata.iptc = sourceMetadata.iptc
            destMetadata.xmp = sourceMetadata.xmp
        }

        // For RAW sources with an XMP sidecar (either synced from source or written by metadata processing),
        // overlay sidecar XMP onto the rendered JPEG and mirror into IPTC so downstream tools read both.
        if MetadataWriter.usesXMPSidecar(for: relativePath),
           let sidecarURL,
           FileManager.default.fileExists(atPath: sidecarURL.path),
           let sidecarXMP = try? XMPSidecar.read(from: sidecarURL) {
            var mergedXMP = sidecarXMP
            if let existing = destMetadata.xmp {
                // Preserve any embedded properties missing from sidecar (e.g. EXIF/TIFF/aux).
                for namespace in [XMPNamespace.exif, XMPNamespace.tiff, XMPNamespace.aux] {
                    for (key, value) in existing.properties(in: namespace)
                    where mergedXMP.value(namespace: namespace, property: key) == nil {
                        mergedXMP.setValue(value, namespace: namespace, property: key)
                    }
                }
            }
            destMetadata.xmp = mergedXMP
            try mirrorSidecarXMPIntoIPTC(sidecarXMP, metadata: &destMetadata)
            if let sidecarGPS = MetadataWriter.xmpGPSPosition(sidecarXMP) {
                destMetadata.setGPS(
                    latitude: sidecarGPS.latitude,
                    longitude: sidecarGPS.longitude,
                    altitude: sidecarGPS.altitudeMeters
                )
                if sidecarXMP.exifGPSTimeStamp == nil {
                    _ = destMetadata.removeGPSTag(ExifTag.gpsTimeStamp)
                    _ = destMetadata.removeGPSTag(ExifTag.gpsDateStamp)
                }
            }
        }

        // Start from a clean Camera Raw slate, then document baked adjustments as AlreadyApplied="True"
        // so Bridge / ACR / Photo Agent never double-apply the edits on top of the rendered pixels.
        var xmp = destMetadata.xmp ?? XMPData()
        xmp.removeAll(namespace: XMPNamespace.crs)
        xmp.removeAll(namespace: MetadataWriter.autoDraftNamespace)
        xmp.removeValue(namespace: XMPNamespace.xmp, property: "Thumbnails")
        xmp.removeValue(namespace: "http://purl.org/dc/terms/", property: "provenance")
        xmp.removeAll(namespace: XMPNamespace.gImage)
        xmp.removeAll(namespace: XMPNamespace.gDepth)
        xmp.removeAll(namespace: "http://ns.adobe.com/xap/1.0/g/img/")
        xmp.removeValue(namespace: XMPNamespace.exif, property: "PixelXDimension")
        xmp.removeValue(namespace: XMPNamespace.exif, property: "PixelYDimension")
        xmp.removeValue(namespace: XMPNamespace.tiff, property: "ImageWidth")
        xmp.removeValue(namespace: XMPNamespace.tiff, property: "ImageLength")
        if xmp.value(namespace: XMPNamespace.exif, property: "ColorSpace") != nil {
            xmp.setValue(.simple("1"), namespace: XMPNamespace.exif, property: "ColorSpace")
        }

        if bakedDraft.settings.hasDevelopAdjustments {
            MetadataWriter.applyBakedAutoDraft(bakedDraft, to: &xmp)
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3"
        xmp.setValue(.simple("Aagedal FTP Sync \(version)"), namespace: XMPNamespace.xmp, property: "CreatorTool")

        destMetadata.iptc = try MetadataWriter.utf8IPTCForWriting(destMetadata.iptc)
        try applyRenderedMetadataAdditions(settings, metadata: &destMetadata, xmp: &xmp)
        destMetadata.xmp = xmp

        // Drop source thumbnail, TIFF raster-structure tags (from TIFF-based RAWs),
        // stale pixel-dimension tags (may differ if resized), and Adobe RGB interop pointers.
        destMetadata.exif?.ifd1 = nil
        for tiffRasterTag: UInt16 in [
            0x0100, 0x0101, 0x0102, 0x0103, 0x0106,
            0x0111, 0x0115, 0x0116, 0x0117, 0x014A,
            0x0201, 0x0202,
        ] {
            _ = destMetadata.removeExifTag(tiffRasterTag)
        }
        _ = destMetadata.removeExifSubIFDTag(0xA002)
        _ = destMetadata.removeExifSubIFDTag(0xA003)
        _ = destMetadata.removeExifSubIFDTag(0xA005)
        if var exif = destMetadata.exif, let exifIFD = exif.exifIFD {
            let colorSpaceBytes = exif.byteOrder == .littleEndian
                ? Data([0x01, 0x00])
                : Data([0x00, 0x01])
            let srgbEntry = IFDEntry(tag: 0xA001, type: .short, count: 1, valueData: colorSpaceBytes)
            var entries = exifIFD.entries.filter { $0.tag != 0xA001 }
            entries.append(srgbEntry)
            exif.exifIFD = IFD(entries: entries, nextIFDOffset: exifIFD.nextIFDOffset)
            destMetadata.exif = exif
        }

        // Rendered pixels are already baked upright.
        destMetadata.setOrientation(1)
        if destMetadata.xmp?.value(namespace: XMPNamespace.tiff, property: "Orientation") != nil {
            destMetadata.xmp?.setValue(.simple("1"), namespace: XMPNamespace.tiff, property: "Orientation")
        }
        if destMetadata.xmp?.value(namespace: XMPNamespace.exif, property: "Orientation") != nil {
            destMetadata.xmp?.setValue(.simple("1"), namespace: XMPNamespace.exif, property: "Orientation")
        }

        _ = try destMetadata.write(to: destinationURL)
    }

    private func applyRenderedMetadataAdditions(
        _ settings: MetadataAutoDraftSettings,
        metadata: inout ImageMetadata,
        xmp: inout XMPData
    ) throws {
        let extraKeywords = settings.normalizedRenderedKeywords
        if !extraKeywords.isEmpty {
            let baseXMPKeywords = xmp.subject.isEmpty ? metadata.iptc.keywords : xmp.subject
            let mergedXMPKeywords = MetadataWriter.appendingUnique(extraKeywords, to: baseXMPKeywords)
            xmp.subject = mergedXMPKeywords

            let maxIPTCKeywordBytes = IPTCTag.keywords.maxLength
                ?? MetadataAutoDraftSettings.maximumRenderedKeywordUTF8Bytes
            let baseIPTCKeywords = metadata.iptc.keywords.isEmpty
                ? xmp.subject.filter { $0.utf8.count <= maxIPTCKeywordBytes }
                : metadata.iptc.keywords
            let mergedIPTCKeywords = MetadataWriter.appendingUnique(extraKeywords, to: baseIPTCKeywords)
                .filter { $0.utf8.count <= maxIPTCKeywordBytes }
            if mergedIPTCKeywords != metadata.iptc.keywords {
                try metadata.iptc.setValues(mergedIPTCKeywords, for: .keywords)
            }
        }

        let descriptionSuffix = settings.normalizedRenderedDescriptionSuffix
        if !descriptionSuffix.isEmpty {
            let existingIPTC = metadata.iptc.caption?.trimmingCharacters(in: .whitespacesAndNewlines)
            let existingXMP = xmp.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseIPTC = (existingIPTC?.isEmpty == false) ? existingIPTC : existingXMP
            let baseXMP = (existingXMP?.isEmpty == false) ? existingXMP : existingIPTC

            xmp.description = Self.appendingDescriptionSuffix(descriptionSuffix, to: baseXMP)

            let updatedIPTC = Self.appendingDescriptionSuffix(descriptionSuffix, to: baseIPTC)
            let maxCaptionBytes = IPTCTag.captionAbstract.maxLength
                ?? MetadataAutoDraftSettings.maximumRenderedDescriptionSuffixUTF8Bytes
            if updatedIPTC.utf8.count <= maxCaptionBytes {
                try metadata.iptc.setValue(updatedIPTC, for: .captionAbstract)
            }
        }
    }

    private func mirrorSidecarXMPIntoIPTC(_ xmp: XMPData, metadata: inout ImageMetadata) throws {
        var iptc = try MetadataWriter.utf8IPTCForWriting(metadata.iptc)
        if let headline = xmp.headline, !headline.isEmpty {
            try? iptc.setValue(headline, for: .headline)
        }
        if let description = xmp.description, !description.isEmpty {
            try? iptc.setValue(description, for: .captionAbstract)
        }
        if !xmp.subject.isEmpty {
            try? iptc.setValues(xmp.subject, for: .keywords)
        }
        if let creator = xmp.creator.first, !creator.isEmpty {
            try? iptc.setValue(creator, for: .byline)
        }
        if let rights = xmp.rights, !rights.isEmpty {
            try? iptc.setValue(rights, for: .copyrightNotice)
        }
        if let city = xmp.city, !city.isEmpty {
            try? iptc.setValue(city, for: .city)
        }
        if let state = xmp.state, !state.isEmpty {
            try? iptc.setValue(state, for: .provinceState)
        }
        if let country = xmp.country, !country.isEmpty {
            try? iptc.setValue(country, for: .countryPrimaryLocationName)
        }
        if let countryCode = xmp.simpleValue(namespace: XMPNamespace.iptcCore, property: "CountryCode"),
           !countryCode.isEmpty {
            try? iptc.setValue(countryCode, for: .countryPrimaryLocationCode)
        }
        if let credit = xmp.credit, !credit.isEmpty {
            try? iptc.setValue(credit, for: .credit)
        }
        if let source = xmp.source, !source.isEmpty {
            try? iptc.setValue(source, for: .source)
        }
        metadata.iptc = iptc
    }
}
