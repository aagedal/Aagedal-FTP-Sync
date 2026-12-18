import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import SwiftMediaMetadata
import UniformTypeIdentifiers
import XCTest
@testable import AagedalFTPSync

final class AutoDraftSyncTests: XCTestCase {
    // MARK: - Settings & Model Tests

    func testSettingsPersistenceValidationAndPhotographerExclusions() throws {
        let excludedID = UUID()
        let allowedID = UUID()
        var settings = MetadataAutoDraftSettings(
            mode: .advanced,
            useFaceDetection: false,
            excludedPhotographerIDs: [excludedID, excludedID]
        )
        XCTAssertEqual(settings.excludedPhotographerIDs, [excludedID])
        XCTAssertTrue(settings.isExcludedInJob(photographerID: excludedID))
        XCTAssertFalse(settings.isExcludedInJob(photographerID: allowedID))

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: encoded)
        XCTAssertEqual(decoded, settings)

        let jobExcludedProfile = PhotographerProfile(
            id: excludedID, name: "Jane", filenamePrefix: "JAD", creator: "Jane", copyrightNotice: ""
        )
        var profileDisabled = PhotographerProfile(
            id: allowedID, name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: ""
        )
        XCTAssertFalse(profileDisabled.disablesAutoDraft)
        XCTAssertFalse(settings.isExcluded(photographer: profileDisabled))
        XCTAssertTrue(settings.isExcluded(photographer: jobExcludedProfile))

        profileDisabled.disablesAutoDraft = true
        XCTAssertTrue(settings.isExcluded(photographer: profileDisabled))
        let decodedProfile = try JSONDecoder().decode(PhotographerProfile.self, from: JSONEncoder().encode(profileDisabled))
        XCTAssertTrue(decodedProfile.disablesAutoDraft)

        profileDisabled.disablesAutoDraft = false
        XCTAssertNil(profileDisabled.disableAutoDraft)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(profileDisabled), as: UTF8.self).contains("disableAutoDraft"))

        settings.setExcludedInJob(false, photographerID: excludedID)
        XCTAssertTrue(settings.excludedPhotographerIDs.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains("excludedPhotographerIDs"))
    }

    func testSyncJobValidationRequiresOneWayLocalDestinationForAutoDraft() throws {
        var job = SyncJob()
        job.left = Endpoint(kind: .ftp, host: "sync.example.org", username: "desk")
        job.right = Endpoint(kind: .local, localPath: "/tmp/local", bookmark: Data([1]))
        job.direction = .leftToRight
        job.metadataAutoDraft = MetadataAutoDraftSettings(mode: .fast)
        XCTAssertNil(job.validationMessage)

        let roundTripped = try JSONDecoder().decode(SyncJob.self, from: JSONEncoder().encode(job))
        XCTAssertEqual(roundTripped.metadataAutoDraft, job.metadataAutoDraft)

        job.direction = .bidirectional
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.requiresOneWayJob.localizedDescription)

        job.direction = .rightToLeft
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.requiresLocalDestination.localizedDescription)
    }

    // MARK: - Pure Solver & Writer Tests

    func testPureSolverLiftsUnderexposedImageAndProducesDevelopAdjustments() {
        let width = 32
        let height = 32
        // Uniformly underexposed dark mid-gray image with slight tonal range so tone solver lifts exposure.
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let t = Float(x + y) / Float(width + height - 2)
                let v = 0.015 + t * 0.045
                pixels.append(SIMD3<Float>(v, v, v))
            }
        }
        let sample = AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let result = AutoDevelopDraftService().solve(from: sample, options: .all)
        XCTAssertTrue(result.settings.hasDevelopAdjustments)
        XCTAssertGreaterThan(result.settings.exposure2012 ?? 0, 0.3)
    }

    func testMetadataWriterWritesAndDetectsCameraRawSettingsOnJPEGAndRAWSidecar() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftWriter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Embedded JPEG
        let jpegURL = root.appendingPathComponent("TA_001.JPG")
        try writeSolidJPEG(to: jpegURL, r: 40, g: 45, b: 50)
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))

        let jpegDraft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(
                whiteBalance: "Custom",
                incrementalTemperature: 8,
                incrementalTint: -3,
                exposure2012: 0.75,
                contrast2012: 12,
                highlights2012: -10,
                shadows2012: 15,
                whites2012: 5,
                blacks2012: -8,
                saturation: 6
            ),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft (scene tone, 2–95%)"
        )
        let jpegChanges = ResolvedMetadataChanges(autoDraft: jpegDraft)
        _ = try MetadataWriter.apply(jpegChanges, to: jpegURL, relativePath: "TA_001.JPG")

        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))
        let readJPEG = try ImageMetadata.read(from: jpegURL)
        let jpegXMP = try XCTUnwrap(readJPEG.xmp)
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "HasSettings"), "True")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "ProcessVersion"), "15.4")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "WhiteBalance"), "Custom")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "IncrementalTemperature"), "+8")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "IncrementalTint"), "-3")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+0.75")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Contrast2012"), "+12")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Saturation"), "+6")

        // 2. RAW XMP sidecar
        let rawURL = root.appendingPathComponent("TA_002.NEF")
        try Data("stub-raw".utf8).write(to: rawURL)
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: rawURL, relativePath: "TA_002.NEF"))

        let rawDraft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(
                whiteBalance: "Custom",
                temperature: 5_200,
                tint: 4,
                exposure2012: -0.35
            ),
            usesIncrementalWhiteBalance: false,
            summary: "Auto draft (1 face · 68%, 0–94%)"
        )
        let writeResult = try MetadataWriter.apply(ResolvedMetadataChanges(autoDraft: rawDraft), to: rawURL, relativePath: "TA_002.NEF")
        guard case .sidecar(let sidecarURL, _, _) = writeResult else {
            return XCTFail("RAW auto draft must write to an XMP sidecar")
        }
        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: rawURL, relativePath: "TA_002.NEF"))
        let sidecarXMP = try XMPSidecar.read(from: sidecarURL)
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "HasSettings"), "True")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Temperature"), "5200")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Tint"), "+4")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "-0.35")
    }

    // MARK: - SyncEngine Integration Tests

    func testSyncAutoDraftsIncomingPhotosHonorsPerPhotographerOptOutAndPreservesExistingEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftSync-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Underexposed incoming photos for 3 photographers + 1 already-edited photo.
        let taPhoto = sourceDir.appendingPathComponent("TA_001.JPG")
        let jadPhoto = sourceDir.appendingPathComponent("JAD_001.JPG")
        let samPhoto = sourceDir.appendingPathComponent("SAM_001.JPG")
        let preEditedPhoto = sourceDir.appendingPathComponent("TA_002.JPG")
        for url in [taPhoto, jadPhoto, samPhoto, preEditedPhoto] {
            try writeDarkGradientJPEG(to: url)
        }
        // Pre-apply a manual Camera Raw edit to TA_002.JPG — Auto Draft must preserve it untouched.
        var preMeta = try ImageMetadata.read(from: preEditedPhoto)
        var preXMP = preMeta.xmp ?? XMPData()
        preXMP.setValue(.simple("True"), namespace: XMPNamespace.crs, property: "HasSettings")
        preXMP.setValue(.simple("+1.25"), namespace: XMPNamespace.crs, property: "Exposure2012")
        preMeta.xmp = preXMP
        _ = try preMeta.write(to: preEditedPhoto)

        let taProfile = PhotographerProfile(name: "Truls", filenamePrefix: "TA", creator: "Truls", copyrightNotice: "")
        let jadProfile = PhotographerProfile(name: "Jane", filenamePrefix: "JAD", creator: "Jane", copyrightNotice: "")
        var samProfile = PhotographerProfile(name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: "")
        samProfile.disablesAutoDraft = true // Profile-level opt-out

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        var job = SyncJob(
            name: "Auto Draft Sync",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        // Job-level opt-out for Jane; Sam opted out globally on profile; Truls enabled.
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            mode: .fast,
            useFaceDetection: true,
            excludedPhotographerIDs: [jadProfile.id]
        )

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json"))
        )
        let first = try await engine.run(
            job: job,
            leftPassword: nil,
            rightPassword: nil,
            knownPhotographers: [taProfile, jadProfile, samProfile]
        )
        XCTAssertEqual(first.transferred, 4)

        // 1. TA_001.JPG should have Camera Raw draft edits written.
        let taDest = destDir.appendingPathComponent("TA_001.JPG")
        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: taDest, relativePath: "TA_001.JPG"))
        let taXMP = try XCTUnwrap(ImageMetadata.read(from: taDest).xmp)
        XCTAssertEqual(taXMP.simpleValue(namespace: XMPNamespace.crs, property: "HasSettings"), "True")
        XCTAssertNotNil(taXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"))

        // 2. JAD_001.JPG (job-level opt-out) and SAM_001.JPG (profile-level opt-out) must remain unedited.
        let jadDest = destDir.appendingPathComponent("JAD_001.JPG")
        let samDest = destDir.appendingPathComponent("SAM_001.JPG")
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jadDest, relativePath: "JAD_001.JPG"))
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: samDest, relativePath: "SAM_001.JPG"))

        // 3. TA_002.JPG must keep its original +1.25 exposure untouched.
        let preEditedDest = destDir.appendingPathComponent("TA_002.JPG")
        let preEditedXMP = try XCTUnwrap(ImageMetadata.read(from: preEditedDest).xmp)
        XCTAssertEqual(preEditedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+1.25")

        // 4. Re-running sync must NOT re-download the rewritten JPEGs.
        let second = try await engine.run(
            job: job,
            leftPassword: nil,
            rightPassword: nil,
            knownPhotographers: [taProfile, jadProfile, samProfile]
        )
        XCTAssertEqual(second.transferred, 0)

        // 5. Reprocessing after removing Jane's job-level exclusion drafts JAD_001.JPG
        //    while leaving SAM_001.JPG (still disabled in profile) untouched.
        job.metadataAutoDraft?.setExcludedInJob(false, photographerID: jadProfile.id)
        let reprocessed = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .all,
            knownPhotographers: [taProfile, jadProfile, samProfile]
        )
        XCTAssertGreaterThanOrEqual(reprocessed.applied, 1)
        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jadDest, relativePath: "JAD_001.JPG"))
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: samDest, relativePath: "SAM_001.JPG"))
    }

    // MARK: - Helpers

    private func writeSolidJPEG(to url: URL, r: UInt8, g: UInt8, b: UInt8) throws {
        let width = 64
        let height = 64
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            bytes[i * 4] = r
            bytes[i * 4 + 1] = g
            bytes[i * 4 + 2] = b
        }
        try writeRGBAAsJPEG(bytes: bytes, width: width, height: height, to: url)
    }

    private func writeDarkGradientJPEG(to url: URL) throws {
        let width = 64
        let height = 64
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let v = UInt8(18 + ((x + y) * 32) / (width + height))
                bytes[idx] = v
                bytes[idx + 1] = v
                bytes[idx + 2] = v
            }
        }
        try writeRGBAAsJPEG(bytes: bytes, width: width, height: height, to: url)
    }

    private func writeRGBAAsJPEG(bytes: [UInt8], width: Int, height: Int, to url: URL) throws {
        var mutable = bytes
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: &mutable,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage(),
           let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppError.transferFailed("Could not create test JPEG fixture.")
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AppError.transferFailed("Could not write test JPEG fixture.")
        }
    }
}
