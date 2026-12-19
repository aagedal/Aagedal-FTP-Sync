import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Result of running Auto Draft on a staged photo.
struct ResolvedAutoDraftChanges: Equatable, Sendable {
    let settings: AutoDevelopCameraRawSettings
    let usesIncrementalWhiteBalance: Bool
    let asShotNeutralTemperature: Double
    let asShotNeutralTint: Double
    let sourceHasHDRHeadroom: Bool
    let summary: String
    let reviewReasons: [String]

    init(
        settings: AutoDevelopCameraRawSettings,
        usesIncrementalWhiteBalance: Bool,
        asShotNeutralTemperature: Double = 6_500,
        asShotNeutralTint: Double = 0,
        sourceHasHDRHeadroom: Bool = false,
        summary: String,
        reviewReasons: [String] = []
    ) {
        self.settings = settings
        self.usesIncrementalWhiteBalance = usesIncrementalWhiteBalance
        self.asShotNeutralTemperature = asShotNeutralTemperature
        self.asShotNeutralTint = asShotNeutralTint
        self.sourceHasHDRHeadroom = sourceHasHDRHeadroom
        self.summary = summary
        self.reviewReasons = reviewReasons
    }
}

/// Serialized, memory-bounded headless image decoder and Auto Draft solver for sync jobs.
///
/// Shares a single serial executor so concurrent jobs never overlap `CIRAWFilter` demosaics
/// in memory, mirroring Photo Agent's `DevelopSourceDecodeService` + `AutoDevelopBatchService`.
actor AutoDevelopImageAnalyzer {
    static let shared = AutoDevelopImageAnalyzer()
    static let dependencyRevision = "photo-agent-auto-draft-v3"
    static let analysisMaxPixelSize: CGFloat = 1_280

    nonisolated let executionQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executionQueue.asUnownedSerialExecutor()
    }

    private let draftService: AutoDevelopDraftService

    init(
        draftService: AutoDevelopDraftService = AutoDevelopDraftService(),
        executionQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "no.aagedal.ftp-sync.auto-draft",
            qos: .utility
        )
    ) {
        self.draftService = draftService
        self.executionQueue = executionQueue
    }

    func analyze(
        fileURL: URL,
        relativePath: String,
        settings: MetadataAutoDraftSettings
    ) async throws -> ResolvedAutoDraftChanges? {
        try Task.checkCancellation()
        return try autoreleasepool {
            let loaded = try Self.loadSource(fileURL: fileURL, relativePath: relativePath)
            try Task.checkCancellation()
            guard let loaded else {
                throw AppError.invalidConfiguration("Could not decode image for automatic draft editing.")
            }

            // Coerce any previously saved `.advanced` mode to standard Fast Auto Draft,
            // matching Aagedal Photo Agent 3.0.0-beta.7.
            let options = AutoDevelopDraftOptions(
                adjustWhiteBalance: true,
                adjustTone: true,
                adjustColor: true,
                useFaceDetection: settings.useFaceDetection,
                mode: .fast
            )
            let result = draftService.generateDraft(
                for: loaded.image,
                context: loaded.context,
                existingSettings: nil,
                options: options
            )
            try Task.checkCancellation()
            guard let result else {
                throw AppError.invalidConfiguration("Could not compute automatic draft adjustments for this image.")
            }

            // When rendering edited copies is enabled, return the result even when the photo is
            // already balanced so the Auto Edited folder receives a complete set of photos.
            guard result.settings.hasDevelopAdjustments || settings.rendersEditedCopies else {
                return nil
            }

            return ResolvedAutoDraftChanges(
                settings: result.settings,
                usesIncrementalWhiteBalance: loaded.context.usesIncrementalWhiteBalance,
                asShotNeutralTemperature: loaded.context.asShotNeutralTemperature,
                asShotNeutralTint: loaded.context.asShotNeutralTint,
                sourceHasHDRHeadroom: loaded.context.sourceHasHDRHeadroom,
                summary: result.diagnostics.summaryNotice,
                reviewReasons: result.diagnostics.reviewReasons
            )
        }
    }

    // MARK: - Bounded Source Decoding

    private struct LoadedSource {
        let image: CIImage
        let context: AutoDevelopSourceContext
    }

    private static func loadSource(fileURL: URL, relativePath: String) throws -> LoadedSource? {
        try Task.checkCancellation()
        let orientation = fileEXIFOrientation(at: fileURL)
        if MetadataWriter.usesXMPSidecar(for: relativePath) {
            guard let raw = try decodeRAW(
                from: fileURL,
                maxPixelSize: analysisMaxPixelSize,
                orientation: orientation
            ) else {
                return nil
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: Double(raw.neutralTemperature),
                asShotNeutralTint: Double(raw.neutralTint),
                sourceHasHDRHeadroom: true,
                exifOrientation: orientation
            )
            return LoadedSource(image: raw.image, context: context)
        } else {
            guard let image = decodeNonRAW(from: fileURL, maxPixelSize: analysisMaxPixelSize) else {
                return nil
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: true,
                asShotNeutralTemperature: 6_500,
                asShotNeutralTint: 0,
                sourceHasHDRHeadroom: false,
                exifOrientation: orientation
            )
            return LoadedSource(image: image, context: context)
        }
    }

    static func decodeRAW(
        from url: URL,
        maxPixelSize: CGFloat?,
        orientation: Int
    ) throws -> (image: CIImage, neutralTemperature: Float, neutralTint: Float)? {
        try Task.checkCancellation()
        guard let filter = CIRAWFilter(imageURL: url) else { return nil }
        let longestSide = nativeLongestSide(of: url)

        let supported = filter.supportedDecoderVersions
        let orderedRawValues = supported
            .map(\.rawValue)
            .filter { $0.first?.isNumber == true }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        let candidates: [CIRAWDecoderVersion?] = orderedRawValues.isEmpty
            ? [nil]
            : orderedRawValues.compactMap { raw in supported.first(where: { $0.rawValue == raw }) }

        for candidate in candidates {
            try Task.checkCancellation()
            if let candidate {
                filter.decoderVersion = candidate
            }
            // Configure decoder-version-dependent parameters AFTER selecting decoderVersion,
            // because mutating CIRAWFilter.decoderVersion can reset defaults such as
            // extendedDynamicRangeAmount, scaleFactor, and orientation.
            filter.isDraftModeEnabled = false
            if let cgOrientation = CGImagePropertyOrientation(rawValue: UInt32(orientation)) {
                filter.orientation = cgOrientation
            }
            if let maxPixelSize, let longestSide, longestSide > maxPixelSize * 1.5 {
                filter.scaleFactor = Float(maxPixelSize / longestSide)
            } else {
                filter.scaleFactor = 1.0
            }
            filter.extendedDynamicRangeAmount = 2.0

            let temperature = filter.neutralTemperature
            let tint = filter.neutralTint
            guard temperature.isFinite, temperature > 0, tint.isFinite,
                  var output = filter.outputImage else { continue }
            try Task.checkCancellation()
            let extent = output.extent
            guard extent.width.isFinite, extent.height.isFinite, extent.width > 0, extent.height > 0,
                  extent.width < Double(Int.max), extent.height < Double(Int.max),
                  Double(temperature) < Double(Int.max), abs(Double(tint)) < Double(Int.max) else { continue }
            if let maxPixelSize {
                output = downsampleIfNeeded(output, maxPixelSize: maxPixelSize)
            }
            return (output, temperature, tint)
        }
        return nil
    }

    private static func decodeNonRAW(from url: URL, maxPixelSize: CGFloat) -> CIImage? {
        // Fast ImageIO downsampled decode preserves orientation and avoids decoding huge full-res JPEGs.
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize),
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return CIImage(cgImage: cgImage)
            }
        }
        guard let ciImage = CIImage(
            contentsOf: url,
            options: [.applyOrientationProperty: true, .toneMapHDRtoSDR: false]
        ) else {
            return nil
        }
        return downsampleIfNeeded(ciImage, maxPixelSize: maxPixelSize)
    }

    static func downsampleIfNeeded(_ image: CIImage, maxPixelSize: CGFloat) -> CIImage {
        let extent = image.extent
        let longestSide = max(extent.width, extent.height)
        guard longestSide > maxPixelSize * 1.5, longestSide.isFinite else { return image }
        let scale = maxPixelSize / longestSide
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    static func nativePixelSize(of url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int,
              pw > 0, ph > 0 else { return nil }
        return CGSize(width: pw, height: ph)
    }

    static func nativeLongestSide(of url: URL) -> CGFloat? {
        guard let size = nativePixelSize(of: url) else { return nil }
        return max(size.width, size.height)
    }

    static func fileEXIFOrientation(at url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return 1
        }
        func number(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
        if let direct = number(properties[kCGImagePropertyOrientation]), (1...8).contains(direct), direct != 1 {
            return direct
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let value = number(tiff[kCGImagePropertyTIFFOrientation]), (1...8).contains(value), value != 1 {
            return value
        }
        if let heic = properties[kCGImagePropertyHEICSDictionary] as? [CFString: Any],
           let value = number(heic[kCGImagePropertyOrientation]), (1...8).contains(value) {
            return value
        }
        return 1
    }
}
