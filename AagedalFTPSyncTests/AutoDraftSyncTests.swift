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
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "False")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "CompatibleVersion"), "234881024")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "ProcessVersion"), "15.4")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "WhiteBalance"), "Custom")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "IncrementalTemperature"), "+8")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "IncrementalTint"), "-3")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+0.75")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Contrast2012"), "+12")
        XCTAssertEqual(jpegXMP.simpleValue(namespace: XMPNamespace.crs, property: "Saturation"), "+6")
        XCTAssertEqual(try MetadataWriter.assess(jpegChanges, at: jpegURL, relativePath: "TA_001.JPG"), .alreadyApplied)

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
        let rawChanges = ResolvedMetadataChanges(autoDraft: rawDraft)
        let writeResult = try MetadataWriter.apply(rawChanges, to: rawURL, relativePath: "TA_002.NEF")
        guard case .sidecar(let sidecarURL, _, _) = writeResult else {
            return XCTFail("RAW auto draft must write to an XMP sidecar")
        }
        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: rawURL, relativePath: "TA_002.NEF"))
        let sidecarXMP = try XMPSidecar.read(from: sidecarURL)
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "HasSettings"), "True")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "False")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "CompatibleVersion"), "234881024")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Temperature"), "5200")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Tint"), "+4")
        XCTAssertEqual(sidecarXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "-0.35")
        XCTAssertEqual(try MetadataWriter.assess(rawChanges, at: rawURL, relativePath: "TA_002.NEF"), .alreadyApplied)
    }

    func testAutoDraftDigestAllowsSafeRedraftingWhilePreservingManualEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftDigest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let jpegURL = root.appendingPathComponent("TA_001.JPG")
        try writeSolidJPEG(to: jpegURL, r: 40, g: 45, b: 50)

        let firstDraft = ResolvedMetadataChanges(autoDraft: ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(
                exposure2012: 0.60,
                contrast2012: 14,
                highlights2012: -20
            ),
            usesIncrementalWhiteBalance: true,
            summary: "First draft"
        ))
        _ = try MetadataWriter.apply(firstDraft, to: jpegURL, relativePath: "TA_001.JPG")
        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))
        XCTAssertFalse(try MetadataWriter.hasExternalCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))

        // Re-drafting an untouched Auto Draft replaces sliders cleanly and clears removed ones.
        let secondDraft = ResolvedMetadataChanges(autoDraft: ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(
                exposure2012: 0.35,
                shadows2012: 25
            ),
            usesIncrementalWhiteBalance: true,
            summary: "Second draft"
        ))
        XCTAssertEqual(try MetadataWriter.assess(secondDraft, at: jpegURL, relativePath: "TA_001.JPG"), .willApply)
        _ = try MetadataWriter.apply(secondDraft, to: jpegURL, relativePath: "TA_001.JPG")
        let updatedXMP = try XCTUnwrap(ImageMetadata.read(from: jpegURL).xmp)
        XCTAssertEqual(updatedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+0.35")
        XCTAssertEqual(updatedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Shadows2012"), "+25")
        XCTAssertNil(updatedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Contrast2012"), "Removed slider must not linger after re-draft")
        XCTAssertNil(updatedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Highlights2012"))
        XCTAssertTrue(MetadataWriter.isUntouchedAutoDraft(in: updatedXMP))

        // Manual edit in Bridge/ACR/Photo Agent breaks the digest and is preserved on subsequent drafts.
        var manuallyEdited = try ImageMetadata.read(from: jpegURL)
        manuallyEdited.xmp?.setValue(.simple("+0.80"), namespace: XMPNamespace.crs, property: "Exposure2012")
        _ = try manuallyEdited.write(to: jpegURL)

        XCTAssertTrue(try MetadataWriter.hasExternalCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))
        XCTAssertEqual(try MetadataWriter.assess(firstDraft, at: jpegURL, relativePath: "TA_001.JPG"), .existingMetadataPreserved)
        _ = try MetadataWriter.apply(firstDraft, to: jpegURL, relativePath: "TA_001.JPG")
        let preservedXMP = try XCTUnwrap(ImageMetadata.read(from: jpegURL).xmp)
        XCTAssertEqual(preservedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+0.80")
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

    func testAsShotOnlyRawSettingsAreNotDevelopAdjustments() throws {
        let asShotOnly = AutoDevelopCameraRawSettings(whiteBalance: "As Shot")
        XCTAssertFalse(asShotOnly.hasDevelopAdjustments)
        XCTAssertFalse(asShotOnly.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftAsShot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let jpegURL = root.appendingPathComponent("TA_001.JPG")
        try writeSolidJPEG(to: jpegURL, r: 120, g: 120, b: 120)
        let draft = ResolvedAutoDraftChanges(
            settings: asShotOnly,
            usesIncrementalWhiteBalance: false,
            summary: "Auto draft (scene tone, 0–100%)"
        )
        let changes = ResolvedMetadataChanges(autoDraft: draft)
        XCTAssertEqual(try MetadataWriter.assess(changes, at: jpegURL, relativePath: "TA_001.JPG"), .alreadyApplied)
        _ = try MetadataWriter.apply(changes, to: jpegURL, relativePath: "TA_001.JPG")
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))
    }

    func testMetadataWriterPreservesExistingEditsDirectlyAndValidatesMalformedSidecarInAssess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftDefense-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Direct MetadataWriter.apply/assess must preserve existing Camera Raw edits
        let jpegURL = root.appendingPathComponent("TA_001.JPG")
        try writeSolidJPEG(to: jpegURL, r: 40, g: 45, b: 50)
        var existingMeta = try ImageMetadata.read(from: jpegURL)
        var existingXMP = existingMeta.xmp ?? XMPData()
        existingXMP.setValue(.simple("+15"), namespace: XMPNamespace.crs, property: "Clarity2012")
        existingMeta.xmp = existingXMP
        _ = try existingMeta.write(to: jpegURL)

        XCTAssertTrue(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: jpegURL, relativePath: "TA_001.JPG"))
        let proposed = ResolvedMetadataChanges(autoDraft: ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(exposure2012: 0.75),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft"
        ))
        XCTAssertEqual(try MetadataWriter.assess(proposed, at: jpegURL, relativePath: "TA_001.JPG"), .existingMetadataPreserved)
        _ = try MetadataWriter.apply(proposed, to: jpegURL, relativePath: "TA_001.JPG")
        let afterXMP = try XCTUnwrap(ImageMetadata.read(from: jpegURL).xmp)
        XCTAssertNil(afterXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"))
        XCTAssertEqual(afterXMP.simpleValue(namespace: XMPNamespace.crs, property: "Clarity2012"), "+15")

        // 2. Malformed RAW sidecar must be rejected by assess() as well as apply()
        let rawURL = root.appendingPathComponent("TA_002.NEF")
        let sidecarURL = root.appendingPathComponent("TA_002.xmp")
        try Data("stub-raw".utf8).write(to: rawURL)
        try Data("<not-valid-xml".utf8).write(to: sidecarURL)
        XCTAssertThrowsError(try MetadataWriter.assess(proposed, at: rawURL, relativePath: "TA_002.NEF"))
    }

    func testStaleOrIncompleteReprocessMatchesAutoDraftFingerprintWithoutRewriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftFingerprint-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try writeDarkGradientJPEG(to: sourceDir.appendingPathComponent("TA_001.JPG"))

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        var job = SyncJob(
            name: "Auto Draft Receipt",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(mode: .fast, useFaceDetection: true)

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json"))
        )
        let first = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(first.transferred, 1)
        let latestOutcomes = first.metadataReport.latestOutcomes
        XCTAssertEqual(latestOutcomes["TA_001.JPG"]?.status, .applied)
        XCTAssertNotNil(latestOutcomes["TA_001.JPG"]?.processingFingerprint)

        let reprocessed = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: latestOutcomes
        )
        XCTAssertEqual(reprocessed.applied, 0)
        XCTAssertEqual(reprocessed.skipped, 1)
        XCTAssertEqual(reprocessed.failed, 0)
        let entry = try XCTUnwrap(reprocessed.metadataReport.entries.first)
        XCTAssertEqual(entry.detail, "The latest complete processing receipt is current; the destination was not rewritten.")
        XCTAssertEqual(entry.processingFingerprint, latestOutcomes["TA_001.JPG"]?.processingFingerprint)
    }

    func testAutoDraftOnlyPreviewShowsProposedDraftAndHonorsExclusions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftPreview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try writeDarkGradientJPEG(to: root.appendingPathComponent("TA_001.JPG"))
        try writeDarkGradientJPEG(to: root.appendingPathComponent("SAM_001.JPG"))

        let taProfile = PhotographerProfile(name: "Truls", filenamePrefix: "TA", creator: "Truls", copyrightNotice: "")
        var samProfile = PhotographerProfile(name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: "")
        samProfile.disablesAutoDraft = true

        let bookmark = try FolderBookmark.create(for: root)
        var job = SyncJob(
            name: "Auto Draft Preview",
            left: Endpoint(kind: .ftp, host: "sync.example.org", username: "desk"),
            right: Endpoint(kind: .local, localPath: bookmark.resolvedURL.path, bookmark: bookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(mode: .fast)

        let preview = try await MetadataPreviewService.previewLocalFolder(
            at: root,
            savedJob: job,
            knownPhotographers: [taProfile, samProfile]
        )
        XCTAssertEqual(preview.items.count, 2)
        let taItem = try XCTUnwrap(preview.items.first { $0.relativePath == "TA_001.JPG" })
        XCTAssertEqual(taItem.status, .willApply)
        XCTAssertNotNil(taItem.processing?.changes.autoDraft)
        XCTAssertNotNil(taItem.processing?.autoDraftNote)

        let samItem = try XCTUnwrap(preview.items.first { $0.relativePath == "SAM_001.JPG" })
        XCTAssertEqual(samItem.status, .noChanges)
        XCTAssertNil(samItem.processing)
    }

    func testVersion3PersistenceFailClosedAndConfigurationTransferForAutoDraft() throws {
        var job = SyncJob(name: "Auto Draft V3")
        job.metadataAutoDraft = MetadataAutoDraftSettings(mode: .advanced, useFaceDetection: false)
        XCTAssertTrue(job.requiresVersion3MetadataConfiguration)

        // Legacy storage must reject metadataAutoDraft
        let legacy = VersionedStoreCodec(format: .legacy, store: .jobs)
        XCTAssertThrowsError(try legacy.encode([job], encoder: JSONEncoder())) {
            XCTAssertEqual($0 as? VersionedStoreCodec.HeaderError, .requiresVersion3Storage)
        }

        // Malformed/null metadataAutoDraft in v3 store must fail closed without backup recovery
        let version3 = VersionedStoreCodec(format: .version3, store: .jobs)
        var rawJob = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
        for invalid in [NSNull(), ["mode": "unknown", "useFaceDetection": true], ["mode": "fast", "useFaceDetection": true, "extraKey": 1]] as [Any] {
            rawJob["metadataAutoDraft"] = invalid
            let envelope: [String: Any] = [
                "format": "AagedalFTPSync.store",
                "schemaVersion": 3,
                "store": "jobs",
                "payload": [rawJob],
            ]
            let data = try JSONSerialization.data(withJSONObject: envelope)
            XCTAssertThrowsError(try version3.decode([SyncJob].self, from: data, decoder: JSONDecoder())) {
                XCTAssertEqual($0 as? MetadataAutoDraftSettingsError, .invalidSettings)
                XCTAssertFalse(VersionedStoreCodec.permitsBackupRecovery(after: $0))
            }
        }

        // ConfigurationTransfer exports version 3 and round-trips metadataAutoDraft
        let transfer = ConfigurationTransfer(
            scope: .jobs,
            jobs: [job],
            metadataPresets: [],
            photographers: []
        )
        XCTAssertEqual(transfer.version, 3)
        XCTAssertTrue(transfer.requiresVersion3Contents)
        let decoded = try ConfigurationTransferCodec.decode(
            ConfigurationTransferCodec.encode(transfer, password: nil),
            password: nil
        )
        XCTAssertEqual(decoded.jobs.first?.metadataAutoDraft, job.metadataAutoDraft)
    }

    func testSharedCalendarStrippedProfilePreservesLibraryDisableAutoDraft() {
        let id = UUID()
        var libraryProfile = PhotographerProfile(
            id: id, name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: ""
        )
        libraryProfile.disablesAutoDraft = true

        // Simulate a shared calendar copy where local-only disableAutoDraft was stripped
        let calendarCopy = PhotographerProfile(
            id: id, name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: ""
        )
        var job = SyncJob(name: "Calendar Job")
        job.metadataAutomation = MetadataAutomation(photographers: [calendarCopy])

        let matched = job.matchingPhotographer(for: "SAM_001.JPG", knownPhotographers: [libraryProfile])
        XCTAssertEqual(matched?.id, id)
        XCTAssertEqual(matched?.disablesAutoDraft, true)
    }

    func testAnalyzerPropagatesCancellationError() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftCancel-\(UUID().uuidString)")
        let fileURL = root.appendingPathComponent("TA_001.JPG")
        let task = Task<ResolvedAutoDraftChanges?, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AutoDevelopImageAnalyzer.shared.analyze(
                fileURL: fileURL,
                relativePath: "TA_001.JPG",
                settings: MetadataAutoDraftSettings()
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    // MARK: - Updated Auto Draft Algorithm Tests

    func testUpdatedAlgorithmVectorscopeSkinTintRefinement() {
        let width = 32
        let height = 32
        var scenePixels: [SIMD3<Float>] = []
        scenePixels.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let t = Float(x + y) / Float(width + height - 2)
                let v = 0.03 + t * 0.45
                scenePixels.append(SIMD3<Float>(v, v, v))
            }
        }

        // Greenish-cast skin tone (excess green pulls Cb/Cr toward yellow-green below the skin vectorscope line)
        let greenishSkin = [SIMD3<Float>](repeating: SIMD3<Float>(0.34, 0.28, 0.16), count: 80)
        let balancedSkin = [SIMD3<Float>](repeating: SIMD3<Float>(0.36, 0.21, 0.14), count: 80)

        let greenSample = AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: scenePixels,
            faceSkinPixels: greenishSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let balancedSample = AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: scenePixels,
            faceSkinPixels: balancedSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let greenResult = AutoDevelopDraftService().solve(from: greenSample, options: .whiteBalanceOnly)
        let balancedResult = AutoDevelopDraftService().solve(from: balancedSample, options: .whiteBalanceOnly)

        let greenTint = greenResult.settings.incrementalTint ?? 0
        let balancedTint = balancedResult.settings.incrementalTint ?? 0
        XCTAssertGreaterThan(greenTint, 0, "Green-shifted skin should receive positive magenta Tint correction")
        XCTAssertGreaterThan(greenTint, balancedTint, "Green-shifted skin should receive more magenta Tint than balanced skin")
    }

    func testUpdatedAlgorithmExpandedBlacksAndContrastRecovery() {
        let width = 32
        let height = 32
        // Hazy / milky-blacks scene with compressed mid-tone contrast
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let t = Float(x + y) / Float(width + height - 2)
                // Black floor elevated around 0.08 linear (~32% sRGB) with narrow range
                let v = 0.08 + t * 0.22
                pixels.append(SIMD3<Float>(v, v, v))
            }
        }
        let sample = AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let result = AutoDevelopDraftService().solve(from: sample, options: .toneOnly)
        XCTAssertLessThan(result.settings.blacks2012 ?? 0, -10, "Hazy black floor should leverage expanded Blacks range below -10")
        XCTAssertGreaterThan(result.settings.contrast2012 ?? 0, 0, "Low-contrast hazy scene should receive positive Contrast recovery")
    }

    func testProminentFaceWithBrightBackgroundLightsPrioritizesFaceExposure() {
        let total = 64 * 64
        let lightCount = Int(Float(total) * 0.025)
        let darkCount = total - lightCount
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<darkCount {
            let t = Float(i) / Float(max(darkCount - 1, 1))
            let v = 0.01 + 0.27 * powf(t, 1.4)
            pixels.append(srgbColor(v, v, v))
        }
        let ceilingLight = srgbColor(0.92, 0.92, 0.93)
        for _ in 0..<lightCount {
            pixels.append(ceilingLight)
        }

        var faceSkin: [SIMD3<Float>] = []
        var faceHL: [SIMD3<Float>] = []
        for i in 0..<120 {
            let t = Float(i) / 119.0
            let srgb = 0.09 + 0.17 * t
            let p = srgbColor(srgb * 1.18, srgb * 0.96, srgb * 0.88)
            faceSkin.append(p)
            faceHL.append(p)
        }
        for i in 0..<30 {
            let t = Float(i) / 29.0
            let srgb = 0.26 + 0.10 * t
            faceHL.append(srgbColor(srgb * 1.12, srgb * 0.97, srgb * 0.90))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceHL,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.148,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = AutoDevelopDraftService().solve(from: sample, options: .toneOnly)
        let ev = result.settings.exposure2012 ?? 0
        let faceAfter = result.diagnostics.faceLumaAfter ?? 0
        let facePeakAfter = result.diagnostics.facePeakAfter ?? 1.0

        XCTAssertGreaterThanOrEqual(ev, 1.80, "Expected strong face exposure lift (>= +1.80 EV), got \(ev)")
        XCTAssertGreaterThanOrEqual(faceAfter, 0.40, "Expected face luma to lift meaningfully, got \(faceAfter)")
        XCTAssertLessThanOrEqual(facePeakAfter, 0.95, "Must still protect face highlights, got \(facePeakAfter)")
    }

    func testProminentFaceStillProtectsOwnHighlights() {
        let total = 64 * 64
        let screenCount = Int(Float(total) * 0.08)
        let darkCount = total - screenCount
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<darkCount {
            let t = Float(i) / Float(max(darkCount - 1, 1))
            let v = 0.01 + 0.30 * powf(t, 1.5)
            pixels.append(srgbColor(v, v, v))
        }
        let screen = srgbColor(0.86, 0.88, 0.92)
        for _ in 0..<screenCount { pixels.append(screen) }

        var faceSkin: [SIMD3<Float>] = []
        var faceHL: [SIMD3<Float>] = []
        for i in 0..<100 {
            let t = Float(i) / 99.0
            let v = 0.16 + 0.32 * t
            let p = srgbColor(v * 1.12, v * 0.98, v * 0.92)
            faceSkin.append(p)
            faceHL.append(p)
        }
        for _ in 0..<25 {
            faceHL.append(srgbColor(0.75, 0.72, 0.70))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceHL,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.07,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = AutoDevelopDraftService().solve(from: sample, options: .toneOnly)
        XCTAssertLessThanOrEqual(result.diagnostics.facePeakAfter ?? 1.0, 0.95)
        XCTAssertLessThanOrEqual(result.settings.exposure2012 ?? 0, 1.05)
    }

    func testCoolPurpleCastPortraitCorrectsWBMeaningfully() {
        let total = 48 * 48
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<total {
            let t = Float(i) / Float(total - 1)
            if t < 0.70 {
                let v = 0.005 + 0.03 * (t / 0.70)
                pixels.append(SIMD3<Float>(v * 0.95, v * 0.92, v * 1.12))
            } else {
                let v = 0.12 + 0.30 * ((t - 0.70) / 0.30)
                pixels.append(SIMD3<Float>(v * 0.94, v * 0.91, v * 1.14))
            }
        }
        let purpleCastSkin = SIMD3<Float>(0.0470, 0.0389, 0.0546)
        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            faceSkin.append(purpleCastSkin * (0.85 + 0.30 * (Float(i) / 99.0)))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.068,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = AutoDevelopDraftService().solve(from: sample, options: .whiteBalanceOnly)
        let temp = result.settings.incrementalTemperature ?? 0
        let tint = result.settings.incrementalTint ?? 0
        XCTAssertGreaterThanOrEqual(temp, 28, "Expected meaningful warming for cool purple cast, got \(temp)")
        XCTAssertLessThanOrEqual(tint, -8, "Expected meaningful green shift to remove magenta cast on skin, got \(tint)")
    }

    private func srgbColor(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> {
        SIMD3<Float>(
            AutoDevelopDraftService.srgbToLinear(r),
            AutoDevelopDraftService.srgbToLinear(g),
            AutoDevelopDraftService.srgbToLinear(b)
        )
    }

    // MARK: - Photo Agent Metal Renderer Tests

    func testPhotoAgentMetalRendererProducesBrighterJPEGWithBakedMetadataAndRespectsMaxLongEdge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftRender-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = root.appendingPathComponent("TA_001.JPG")
        try writeDarkGradientJPEG(to: sourceURL, width: 320, height: 200)

        // Stamp IPTC metadata + live Auto Draft digest on source to verify metadata preservation & cleanup
        var sourceMeta = try ImageMetadata.read(from: sourceURL)
        try sourceMeta.iptc.setValue("Press photo test caption", for: .captionAbstract)
        try sourceMeta.iptc.setValue("Truls Aagedal", for: .byline)
        var sourceXMP = sourceMeta.xmp ?? XMPData()
        sourceXMP.setValue(.simple("stale-digest"), namespace: MetadataWriter.autoDraftNamespace, property: "DraftDigest")
        sourceMeta.xmp = sourceXMP
        _ = try sourceMeta.write(to: sourceURL)

        let draft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(
                whiteBalance: "Custom",
                incrementalTemperature: 6,
                incrementalTint: 2,
                exposure2012: 1.50,
                contrast2012: 10,
                saturation: 5
            ),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft (scene tone, 2–92%)"
        )

        let resizedURL = root.appendingPathComponent("TA_001_resized.jpg")
        let settingsResized = MetadataAutoDraftSettings(
            mode: .fast,
            outputMode: .xmpAndRendered,
            renderedLocation: .autoEditedSubfolder,
            jpegQuality: 92,
            maxLongEdge: 160
        )
        let bytesWritten = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: sourceURL,
                metadataSourceURL: sourceURL,
                sidecarURL: nil,
                relativePath: "TA_001.JPG",
                draft: draft,
                settings: settingsResized,
                destinationURL: resizedURL
            )
        )
        XCTAssertGreaterThan(bytesWritten, 0)

        let metalActive = await AutoDevelopImageRenderer.shared.isMetalPipelineActive
        XCTAssertTrue(metalActive, "Photo Agent Metal compute shader should compile and load")

        let sourceStats = try readJPEGDimensionsAndMeanLuma(at: sourceURL)
        let renderedStats = try readJPEGDimensionsAndMeanLuma(at: resizedURL)
        XCTAssertEqual(renderedStats.width, 160)
        XCTAssertEqual(renderedStats.height, 100)
        XCTAssertGreaterThan(renderedStats.meanLuma, sourceStats.meanLuma + 15.0, "Positive +1.50 EV render should visibly brighten output pixels")

        let renderedMeta = try ImageMetadata.read(from: resizedURL)
        XCTAssertEqual(renderedMeta.iptc.caption, "Press photo test caption")
        XCTAssertEqual(renderedMeta.iptc.byline, "Truls Aagedal")
        XCTAssertEqual(renderedMeta.exif?.orientation, 1)
        let renderedXMP = try XCTUnwrap(renderedMeta.xmp)
        XCTAssertEqual(renderedXMP.simpleValue(namespace: XMPNamespace.crs, property: "HasSettings"), "True")
        XCTAssertEqual(renderedXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "True")
        XCTAssertEqual(renderedXMP.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012"), "+1.50")
        XCTAssertTrue(renderedXMP.simpleValue(namespace: XMPNamespace.xmp, property: "CreatorTool")?.hasPrefix("Aagedal FTP Sync") == true)
        XCTAssertNil(renderedXMP.simpleValue(namespace: MetadataWriter.autoDraftNamespace, property: "DraftDigest"))

        // Larger maxLongEdge must never upscale
        let noUpscaleURL = root.appendingPathComponent("TA_001_noupscale.jpg")
        let settingsNoUpscale = MetadataAutoDraftSettings(
            mode: .fast,
            outputMode: .renderedOnly,
            jpegQuality: 90,
            maxLongEdge: 2048
        )
        _ = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: sourceURL,
                metadataSourceURL: sourceURL,
                sidecarURL: nil,
                relativePath: "TA_001.JPG",
                draft: draft,
                settings: settingsNoUpscale,
                destinationURL: noUpscaleURL
            )
        )
        let noUpscaleStats = try readJPEGDimensionsAndMeanLuma(at: noUpscaleURL)
        XCTAssertEqual(noUpscaleStats.width, 320)
        XCTAssertEqual(noUpscaleStats.height, 200)
    }

    func testRenderedRelativePathDisambiguatesRAWAndJPEGPairs() {
        let batch = [
            "TA_001.JPG",
            "TA_001.WAV",
            "day1/IMG_100.ARW",
            "day1/IMG_100.JPG",
            "day1/IMG_200.NEF",
            "day1/IMG_200.xmp",
            "day1/IMG_200.MOV",
        ]
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "TA_001.JPG", allCandidatePaths: batch),
            "TA_001.jpg"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "day1/IMG_100.ARW", allCandidatePaths: batch),
            "day1/IMG_100_ARW.jpg"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "day1/IMG_100.JPG", allCandidatePaths: batch),
            "day1/IMG_100_JPG.jpg"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "day1/IMG_200.NEF", allCandidatePaths: batch),
            "day1/IMG_200.jpg"
        )
    }

    func testHasCameraRawDevelopSettingsDetectsCropOnlyEdits() {
        var xmp = XMPData()
        xmp.setValue(.simple("False"), namespace: XMPNamespace.crs, property: "HasSettings")
        xmp.setValue(.simple("True"), namespace: XMPNamespace.crs, property: "HasCrop")
        XCTAssertTrue(MetadataWriter.hasCameraRawDevelopSettings(in: xmp))
    }

    func testRenderedJPEGSanitizesSRGBMetadataAndRemovesStaleDimensions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftMetaSanitize-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceURL = root.appendingPathComponent("ADOBE_RGB.JPG")
        try writeUnderexposedSceneJPEG(to: sourceURL, width: 320, height: 200)

        var sourceMeta = try ImageMetadata.read(from: sourceURL)
        var xmp = sourceMeta.xmp ?? XMPData()
        xmp.setValue(.simple("65535"), namespace: XMPNamespace.exif, property: "ColorSpace")
        xmp.setValue(.simple("320"), namespace: XMPNamespace.exif, property: "PixelXDimension")
        xmp.setValue(.simple("200"), namespace: XMPNamespace.exif, property: "PixelYDimension")
        xmp.setValue(.simple("320"), namespace: XMPNamespace.tiff, property: "ImageWidth")
        xmp.setValue(.simple("200"), namespace: XMPNamespace.tiff, property: "ImageLength")
        sourceMeta.xmp = xmp
        var exif = sourceMeta.exif ?? ExifData(byteOrder: .bigEndian)
        let uncalibrated = exif.byteOrder == .littleEndian ? Data([0xFF, 0xFF]) : Data([0xFF, 0xFF])
        var exifEntries = (exif.exifIFD?.entries ?? []).filter { $0.tag != 0xA001 }
        exifEntries.append(IFDEntry(tag: 0xA001, type: .short, count: 1, valueData: uncalibrated))
        exif.exifIFD = IFD(entries: exifEntries, nextIFDOffset: exif.exifIFD?.nextIFDOffset ?? 0)
        sourceMeta.exif = exif
        _ = try sourceMeta.write(to: sourceURL)

        let renderedURL = root.appendingPathComponent("ADOBE_RGB_rendered.jpg")
        let draft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(whiteBalance: "As Shot", exposure2012: 0.5),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft (sanitize test)"
        )
        let settings = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedLocation: .autoEditedSubfolder,
            jpegQuality: 90,
            maxLongEdge: 160
        )
        _ = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: sourceURL,
                metadataSourceURL: sourceURL,
                sidecarURL: nil,
                relativePath: "ADOBE_RGB.JPG",
                draft: draft,
                settings: settings,
                destinationURL: renderedURL
            )
        )

        let outMeta = try ImageMetadata.read(from: renderedURL)
        XCTAssertEqual(outMeta.xmp?.simpleValue(namespace: XMPNamespace.exif, property: "ColorSpace"), "1")
        XCTAssertNil(outMeta.xmp?.value(namespace: XMPNamespace.exif, property: "PixelXDimension"))
        XCTAssertNil(outMeta.xmp?.value(namespace: XMPNamespace.exif, property: "PixelYDimension"))
        XCTAssertNil(outMeta.xmp?.value(namespace: XMPNamespace.tiff, property: "ImageWidth"))
        XCTAssertNil(outMeta.xmp?.value(namespace: XMPNamespace.tiff, property: "ImageLength"))
        let csEntry = try XCTUnwrap(outMeta.exif?.exifIFD?.entry(for: 0xA001))
        let expectedBytes = outMeta.exif?.byteOrder == .littleEndian ? Data([0x01, 0x00]) : Data([0x00, 0x01])
        XCTAssertEqual(csEntry.valueData, expectedBytes)
    }

    func testRenderOutputSettingsValidationAndConfigurationTransfer() throws {
        // 1. xmpOnly omits render-specific keys for backward compatibility
        let xmpOnly = MetadataAutoDraftSettings(mode: .fast, outputMode: .xmpOnly)
        let xmpOnlyJSON = String(decoding: try JSONEncoder().encode(xmpOnly), as: UTF8.self)
        XCTAssertFalse(xmpOnlyJSON.contains("outputMode"))
        XCTAssertFalse(xmpOnlyJSON.contains("jpegQuality"))
        XCTAssertFalse(xmpOnlyJSON.contains("renderedLocation"))

        // 2. Render modes round-trip all settings
        let customEndpoint = Endpoint(kind: .local, localPath: "/tmp/auto-edited-custom", bookmark: Data([9, 8, 7]))
        let renderedSettings = MetadataAutoDraftSettings(
            mode: .fast,
            useFaceDetection: false,
            outputMode: .renderedOnly,
            renderedLocation: .customFolder,
            renderedFolder: customEndpoint,
            jpegQuality: 85,
            maxLongEdge: 2048
        )
        let encoded = try JSONEncoder().encode(renderedSettings)
        let decoded = try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: encoded)
        XCTAssertEqual(decoded, renderedSettings)

        // 3. Out-of-range quality or maxLongEdge fails decoding strictly
        for invalidPayload in [
            #"{"mode":"fast","useFaceDetection":true,"outputMode":"renderedOnly","jpegQuality":10}"#,
            #"{"mode":"fast","useFaceDetection":true,"outputMode":"renderedOnly","jpegQuality":101}"#,
            #"{"mode":"fast","useFaceDetection":true,"outputMode":"renderedOnly","maxLongEdge":100}"#,
            #"{"mode":"fast","useFaceDetection":true,"outputMode":"renderedOnly","maxLongEdge":50000}"#,
        ] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: Data(invalidPayload.utf8))
            ) { error in
                XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .invalidSettings)
            }
        }

        // 4. SyncJob validation checks for custom rendered folder
        var job = SyncJob(
            name: "Render Validation",
            left: Endpoint(kind: .local, localPath: "/tmp/src", bookmark: Data([1])),
            right: Endpoint(kind: .local, localPath: "/tmp/dst", bookmark: Data([2])),
            direction: .leftToRight
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .xmpAndRendered,
            renderedLocation: .customFolder,
            renderedFolder: nil
        )
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.requiresRenderedFolder.localizedDescription)

        job.metadataAutoDraft?.renderedFolder = Endpoint(kind: .ftp, host: "ftp.example.org", username: "user")
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.renderedFolderMustBeLocal.localizedDescription)

        job.metadataAutoDraft?.renderedFolder = Endpoint(kind: .local, localPath: "/tmp/dst/sub", bookmark: Data([3]))
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.renderedFolderOverlapsOtherFolders.localizedDescription)

        job.metadataAutoDraft?.renderedFolder = Endpoint(kind: .local, localPath: "/tmp/src", bookmark: Data([3]))
        XCTAssertEqual(job.validationMessage, MetadataAutoDraftSettingsError.renderedFolderOverlapsOtherFolders.localizedDescription)

        job.metadataAutoDraft?.renderedFolder = customEndpoint
        XCTAssertNil(job.validationMessage)

        // 5. ConfigurationTransfer strips security-scoped bookmarks on renderedFolder
        let transfer = ConfigurationTransfer(scope: .jobs, jobs: [job], metadataPresets: [], photographers: [])
        let transferDecoded = try ConfigurationTransferCodec.decode(
            ConfigurationTransferCodec.encode(transfer, password: nil),
            password: nil
        )
        let transferredFolder = try XCTUnwrap(transferDecoded.jobs.first?.metadataAutoDraft?.renderedFolder)
        XCTAssertEqual(transferredFolder.localPath, "/tmp/auto-edited-custom")
        XCTAssertNil(transferredFolder.bookmark)
    }

    func testJobFolderPickerAppliesSelectionAfterSwiftUIDismissal() throws {
        var job = SyncJob(
            name: "Custom Folder Picker",
            left: Endpoint(kind: .local, localPath: "/tmp/src", bookmark: Data([1])),
            right: Endpoint(kind: .local, localPath: "/tmp/dst", bookmark: Data([2])),
            direction: .leftToRight
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .xmpAndRendered,
            renderedLocation: .customFolder,
            renderedFolder: .local
        )

        var picker = JobFolderPickerState()
        picker.present(.autoEditedFolder)
        XCTAssertTrue(picker.isPresented)
        XCTAssertEqual(picker.target, .autoEditedFolder)

        // SwiftUI's .fileImporter sets isPresented = false before invoking onCompletion.
        picker.isPresented = false

        let autoEditedURL = URL(fileURLWithPath: "/tmp/auto-edited-custom")
        let autoEditedError = picker.apply(.success([autoEditedURL]), to: &job) { url in
            (data: Data([4, 5, 6]), resolvedURL: url)
        }
        XCTAssertNil(autoEditedError)
        XCTAssertNil(picker.target)
        XCTAssertFalse(picker.isPresented)
        XCTAssertEqual(job.metadataAutoDraft?.renderedLocation, .customFolder)
        XCTAssertEqual(job.metadataAutoDraft?.renderedFolder?.localPath, "/tmp/auto-edited-custom")
        XCTAssertEqual(job.metadataAutoDraft?.renderedFolder?.bookmark, Data([4, 5, 6]))
        XCTAssertNil(job.validationMessage)

        // Also verify processed folder picker target survives isPresented = false
        picker.present(.processedFolder)
        picker.isPresented = false
        let processedURL = URL(fileURLWithPath: "/tmp/processed-custom")
        let processedError = picker.apply(.success([processedURL]), to: &job) { url in
            (data: Data([7, 8, 9]), resolvedURL: url)
        }
        XCTAssertNil(processedError)
        XCTAssertEqual(job.processedFilesLocation, .customFolder)
        XCTAssertEqual(job.processedFolder?.localPath, "/tmp/processed-custom")
        XCTAssertEqual(job.processedFolder?.bookmark, Data([7, 8, 9]))

        // Verify failure preserves the alert title for autoEditedFolder after dismissal
        picker.present(.autoEditedFolder)
        picker.isPresented = false
        let failure = picker.apply(.failure(CocoaError(.fileReadNoPermission)), to: &job)
        XCTAssertEqual(failure?.title, "Auto Edited Folder")
        XCTAssertNil(picker.target)

        // Verify cancellation clears target
        picker.present(.autoEditedFolder)
        picker.cancel()
        XCTAssertFalse(picker.isPresented)
        XCTAssertNil(picker.target)

        // Verify round-trip persistence through JobRepository preserves the custom Auto Edited folder
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftFolderPersist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = AppStorageLayout(root: root, storageFormat: .version3)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let emptyStore = try VersionedStoreCodec(format: .version3, store: .jobs).encode([SyncJob](), encoder: encoder)
        try emptyStore.write(to: storage.jobs)
        let repo = JobRepository(storage: storage)
        try repo.save([job])
        let reloaded = try repo.load()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.metadataAutoDraft?.renderedLocation, .customFolder)
        XCTAssertEqual(reloaded.first?.metadataAutoDraft?.renderedFolder?.localPath, "/tmp/auto-edited-custom")
        XCTAssertEqual(reloaded.first?.metadataAutoDraft?.renderedFolder?.bookmark, Data([4, 5, 6]))
    }

    func testSyncXMPAndRenderedToAutoEditedSubfolderAndStaleReprocess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftRenderSubfolder-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let taPhoto = sourceDir.appendingPathComponent("TA_001.JPG")
        let samPhoto = sourceDir.appendingPathComponent("SAM_001.JPG")
        let preEditedPhoto = sourceDir.appendingPathComponent("TA_002.JPG")
        for url in [taPhoto, samPhoto, preEditedPhoto] {
            try writeUnderexposedSceneJPEG(to: url, width: 120, height: 80)
        }
        var preMeta = try ImageMetadata.read(from: preEditedPhoto)
        var preXMP = preMeta.xmp ?? XMPData()
        preXMP.setValue(.simple("True"), namespace: XMPNamespace.crs, property: "HasSettings")
        preXMP.setValue(.simple("+1.10"), namespace: XMPNamespace.crs, property: "Exposure2012")
        preMeta.xmp = preXMP
        _ = try preMeta.write(to: preEditedPhoto)

        let taProfile = PhotographerProfile(name: "Truls", filenamePrefix: "TA", creator: "Truls Aagedal", copyrightNotice: "© Truls")
        var samProfile = PhotographerProfile(name: "Sam", filenamePrefix: "SAM", creator: "Sam", copyrightNotice: "")
        samProfile.disablesAutoDraft = true

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        var job = SyncJob(
            name: "Auto Edited Subfolder Sync",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        var clipFields = ScheduledMetadataFields()
        clipFields.headline = "Press Event"
        let clip = MetadataScheduleClip(
            photographerID: taProfile.id,
            name: "Main Stage",
            startsAt: Date().addingTimeInterval(-3_600),
            endsAt: Date().addingTimeInterval(3_600),
            fields: clipFields
        )
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            photographers: [taProfile, samProfile],
            clips: [clip]
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            mode: .fast,
            useFaceDetection: false,
            outputMode: .xmpAndRendered,
            renderedLocation: .autoEditedSubfolder,
            jpegQuality: 90,
            maxLongEdge: nil
        )

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json"))
        )
        let first = try await engine.run(
            job: job,
            leftPassword: nil,
            rightPassword: nil,
            knownPhotographers: [taProfile, samProfile]
        )
        XCTAssertEqual(first.transferred, 3)

        // 1. Original TA_001.JPG has non-destructive XMP AND Auto Edited/TA_001.jpg has baked JPEG + IPTC
        let taOrig = destDir.appendingPathComponent("TA_001.JPG")
        let autoEditedDir = destDir.appendingPathComponent(ManagedOutputFolder.autoEdited.directoryName)
        let taRendered = autoEditedDir.appendingPathComponent("TA_001.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: taRendered.path))

        let origXMP = try XCTUnwrap(ImageMetadata.read(from: taOrig).xmp)
        XCTAssertEqual(origXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "False")

        let renderedMeta = try ImageMetadata.read(from: taRendered)
        XCTAssertEqual(renderedMeta.iptc.byline, "Truls Aagedal")
        XCTAssertEqual(renderedMeta.iptc.headline, "Press Event")
        let renderedXMP = try XCTUnwrap(renderedMeta.xmp)
        XCTAssertEqual(renderedXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "True")

        let origStats = try readJPEGDimensionsAndMeanLuma(at: taOrig)
        let renderedStats = try readJPEGDimensionsAndMeanLuma(at: taRendered)
        XCTAssertGreaterThan(renderedStats.meanLuma, origStats.meanLuma + 10.0)

        // 2. Opted-out photographer and externally edited photo are not rendered into Auto Edited/
        XCTAssertFalse(FileManager.default.fileExists(atPath: autoEditedDir.appendingPathComponent("SAM_001.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: autoEditedDir.appendingPathComponent("TA_002.jpg").path))

        // 3. Re-running sync must not re-download or conflict with Auto Edited subfolder
        let second = try await engine.run(
            job: job,
            leftPassword: nil,
            rightPassword: nil,
            knownPhotographers: [taProfile, samProfile]
        )
        XCTAssertEqual(second.transferred, 0)

        // 4. Preview excludes Auto Edited subfolder
        let preview = try await MetadataPreviewService.previewLocalFolder(
            at: destDir,
            savedJob: job,
            knownPhotographers: [taProfile, samProfile]
        )
        XCTAssertFalse(preview.items.contains { $0.relativePath.hasPrefix("Auto Edited/") })

        // 5. Deleting a rendered file causes staleOrIncomplete reprocess to regenerate it
        try FileManager.default.removeItem(at: taRendered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: taRendered.path))
        let reprocessed = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: first.metadataReport.latestOutcomes,
            knownPhotographers: [taProfile, samProfile]
        )
        XCTAssertEqual(reprocessed.failed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: taRendered.path))
    }

    func testSyncRenderedOnlyToCustomFolderLeavesOriginalsCleanAndUpgradesFromXMPOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftRenderCustom-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        let customDir = root.appendingPathComponent("custom-edited")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try writeUnderexposedSceneJPEG(to: sourceDir.appendingPathComponent("TA_001.JPG"), width: 480, height: 360)

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        let customBookmark = try FolderBookmark.create(for: customDir)
        var job = SyncJob(
            name: "Rendered Only Custom Folder",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            mode: .fast,
            useFaceDetection: false,
            outputMode: .renderedOnly,
            renderedLocation: .customFolder,
            renderedFolder: Endpoint(kind: .local, localPath: customBookmark.resolvedURL.path, bookmark: customBookmark.data),
            jpegQuality: 88,
            maxLongEdge: 320
        )

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json"))
        )
        let first = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(first.transferred, 1)

        // Original synced file has NO Camera Raw XMP edits
        let origURL = destDir.appendingPathComponent("TA_001.JPG")
        XCTAssertFalse(try MetadataWriter.hasExistingCameraRawDevelopSettings(at: origURL, relativePath: "TA_001.JPG"))

        // Custom folder contains resized, brighter JPEG with AlreadyApplied="True"
        let customRenderedURL = customDir.appendingPathComponent("TA_001.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: customRenderedURL.path))
        let stats = try readJPEGDimensionsAndMeanLuma(at: customRenderedURL)
        XCTAssertEqual(stats.width, 320)
        XCTAssertEqual(stats.height, 240)
        let renderedXMP = try XCTUnwrap(ImageMetadata.read(from: customRenderedURL).xmp)
        XCTAssertEqual(renderedXMP.simpleValue(namespace: XMPNamespace.crs, property: "AlreadyApplied"), "True")

        // Audit outcome should be .applied so staleOrIncomplete sees it as up-to-date
        XCTAssertEqual(first.metadataReport.latestOutcomes["TA_001.JPG"]?.status, .applied)

        let second = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(second.transferred, 0)

        // Preview in renderedOnly mode still reports .willApply for renderable photos
        let preview = try await MetadataPreviewService.previewLocalFolder(at: destDir, savedJob: job)
        XCTAssertEqual(preview.items.first?.status, .willApply)

        // Switching destination to autoEditedSubfolder changes fingerprint and renders on staleOrIncomplete reprocess
        job.metadataAutoDraft?.renderedLocation = .autoEditedSubfolder
        job.metadataAutoDraft?.renderedFolder = nil
        let upgraded = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: first.metadataReport.latestOutcomes
        )
        XCTAssertEqual(upgraded.applied, 1)
        let subfolderRenderedURL = destDir
            .appendingPathComponent(ManagedOutputFolder.autoEdited.directoryName)
            .appendingPathComponent("TA_001.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: subfolderRenderedURL.path))
    }

    func testRenderedMetadataSettingsPersistenceValidationAndTransfer() throws {
        // 1. Normalization & deduplication
        let settings = MetadataAutoDraftSettings(
            mode: .fast,
            outputMode: .xmpAndRendered,
            renderedKeywords: [" Auto Edited ", "Fast Desk", "auto edited", "", "   ", "Østlandet"],
            renderedDescriptionSuffix: "  (Auto edited)  "
        )
        XCTAssertEqual(settings.renderedKeywords, ["Auto Edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(settings.normalizedRenderedKeywords, ["Auto Edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(settings.normalizedRenderedDescriptionSuffix, "(Auto edited)")

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: encoded)
        XCTAssertEqual(decoded.renderedKeywords, ["Auto Edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(decoded.renderedDescriptionSuffix, "(Auto edited)")

        // 2. Empty values are omitted from JSON and xmpOnly omits render metadata keys
        let emptyRendered = MetadataAutoDraftSettings(outputMode: .renderedOnly)
        let emptyJSON = String(decoding: try JSONEncoder().encode(emptyRendered), as: UTF8.self)
        XCTAssertFalse(emptyJSON.contains("renderedKeywords"))
        XCTAssertFalse(emptyJSON.contains("renderedDescriptionSuffix"))

        let xmpOnly = MetadataAutoDraftSettings(
            outputMode: .xmpOnly,
            renderedKeywords: ["Auto Edited"],
            renderedDescriptionSuffix: "(Auto edited)"
        )
        let xmpOnlyJSON = String(decoding: try JSONEncoder().encode(xmpOnly), as: UTF8.self)
        XCTAssertFalse(xmpOnlyJSON.contains("renderedKeywords"))
        XCTAssertFalse(xmpOnlyJSON.contains("renderedDescriptionSuffix"))

        // 3. Validation enforces IPTC keyword/description length, count, and XML safety
        var tooLongKeyword = settings
        tooLongKeyword.renderedKeywords = [String(repeating: "a", count: 65)]
        XCTAssertThrowsError(try tooLongKeyword.validate()) { error in
            XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .renderedKeywordTooLong)
        }

        var tooManyKeywords = settings
        tooManyKeywords.renderedKeywords = (0..<65).map { "kw-\($0)" }
        XCTAssertThrowsError(try tooManyKeywords.validate()) { error in
            XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .tooManyRenderedKeywords)
        }

        var tooLongSuffix = settings
        tooLongSuffix.renderedDescriptionSuffix = String(repeating: "x", count: 2_001)
        XCTAssertThrowsError(try tooLongSuffix.validate()) { error in
            XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .renderedDescriptionSuffixTooLong)
        }

        var invalidControl = settings
        invalidControl.renderedDescriptionSuffix = "bad\u{0000}text"
        XCTAssertThrowsError(try invalidControl.validate()) { error in
            XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .invalidRenderedMetadataText)
        }

        // Strict JSON decoding rejects invalid persisted values
        let invalidKeywordPayload = #"{"mode":"fast","useFaceDetection":true,"outputMode":"renderedOnly","renderedKeywords":["\#(String(repeating: "a", count: 65))"]}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: Data(invalidKeywordPayload.utf8))
        ) { error in
            XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .invalidSettings)
        }

        // 4. ConfigurationTransfer preserves rendered keywords & description suffix
        var job = SyncJob(
            name: "Transfer Rendered Metadata",
            left: Endpoint(kind: .local, localPath: "/tmp/src", bookmark: Data([1])),
            right: Endpoint(kind: .local, localPath: "/tmp/dst", bookmark: Data([2])),
            direction: .leftToRight
        )
        job.metadataAutoDraft = settings
        let transfer = ConfigurationTransfer(scope: .jobs, jobs: [job], metadataPresets: [], photographers: [])
        let transferDecoded = try ConfigurationTransferCodec.decode(
            ConfigurationTransferCodec.encode(transfer, password: nil),
            password: nil
        )
        let transferredAutoDraft = try XCTUnwrap(transferDecoded.jobs.first?.metadataAutoDraft)
        XCTAssertEqual(transferredAutoDraft.renderedKeywords, ["Auto Edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(transferredAutoDraft.renderedDescriptionSuffix, "(Auto edited)")
    }

    func testAppendingDescriptionSuffixSpacingAndEmptyHandling() {
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("(Auto edited)", to: "Main description."),
            "Main description. (Auto edited)"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("  (Auto edited)  ", to: "Main description.   "),
            "Main description. (Auto edited)"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("(Auto edited)", to: nil),
            "(Auto edited)"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("(Auto edited)", to: ""),
            "(Auto edited)"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("(Auto edited)", to: "   \n  "),
            "(Auto edited)"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("   ", to: "Main description."),
            "Main description."
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.appendingDescriptionSuffix("[Auto]", to: "Line 1\nLine 2"),
            "Line 1\nLine 2 [Auto]"
        )
    }

    func testRendererAppendsCustomKeywordsAndDescriptionSuffixOnlyToRenderedJPEG() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftRenderMeta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Source JPEG with existing IPTC caption and keywords (and no XMP description/subject)
        let withCaptionURL = root.appendingPathComponent("TA_001.JPG")
        try writeUnderexposedSceneJPEG(to: withCaptionURL, width: 160, height: 120)
        var sourceMeta = try ImageMetadata.read(from: withCaptionURL)
        sourceMeta.iptc = try MetadataWriter.utf8IPTCForWriting(sourceMeta.iptc)
        try sourceMeta.iptc.setValue("Athlete celebrates victory.", for: .captionAbstract)
        try sourceMeta.iptc.setValues(["Sports", "Auto Edited"], for: .keywords)
        _ = try sourceMeta.write(to: withCaptionURL)

        // 2. Source JPEG with NO caption and NO keywords
        let emptyMetaURL = root.appendingPathComponent("TA_002.JPG")
        try writeUnderexposedSceneJPEG(to: emptyMetaURL, width: 160, height: 120)

        let draft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(exposure2012: 0.90),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft"
        )
        let settings = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedKeywords: ["auto edited", "Fast Desk", "Østlandet"],
            renderedDescriptionSuffix: "(Auto edited)"
        )

        let renderedWithCaptionURL = root.appendingPathComponent("TA_001_rendered.jpg")
        _ = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: withCaptionURL,
                metadataSourceURL: withCaptionURL,
                sidecarURL: nil,
                relativePath: "TA_001.JPG",
                draft: draft,
                settings: settings,
                destinationURL: renderedWithCaptionURL
            )
        )

        let rendered1 = try ImageMetadata.read(from: renderedWithCaptionURL)
        XCTAssertEqual(rendered1.iptc.caption, "Athlete celebrates victory. (Auto edited)")
        XCTAssertEqual(rendered1.xmp?.description, "Athlete celebrates victory. (Auto edited)")
        // Deduplicates "auto edited" against existing "Auto Edited" while preserving order
        XCTAssertEqual(rendered1.iptc.keywords, ["Sports", "Auto Edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(rendered1.xmp?.subject, ["Sports", "Auto Edited", "Fast Desk", "Østlandet"])

        // Source JPEG remains completely untouched
        let untouchedSource = try ImageMetadata.read(from: withCaptionURL)
        XCTAssertEqual(untouchedSource.iptc.caption, "Athlete celebrates victory.")
        XCTAssertEqual(untouchedSource.iptc.keywords, ["Sports", "Auto Edited"])

        // Empty-description source receives suffix without leading space and custom keywords
        let renderedEmptyURL = root.appendingPathComponent("TA_002_rendered.jpg")
        _ = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: emptyMetaURL,
                metadataSourceURL: emptyMetaURL,
                sidecarURL: nil,
                relativePath: "TA_002.JPG",
                draft: draft,
                settings: settings,
                destinationURL: renderedEmptyURL
            )
        )

        let rendered2 = try ImageMetadata.read(from: renderedEmptyURL)
        XCTAssertEqual(rendered2.iptc.caption, "(Auto edited)")
        XCTAssertEqual(rendered2.xmp?.description, "(Auto edited)")
        XCTAssertEqual(rendered2.iptc.keywords, ["auto edited", "Fast Desk", "Østlandet"])
        XCTAssertEqual(rendered2.xmp?.subject, ["auto edited", "Fast Desk", "Østlandet"])
    }

    func testSyncRenderedMetadataLeavesOriginalsUntouchedAndStaleReprocessUpdatesRenderedCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftRenderMetaSync-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try writeUnderexposedSceneJPEG(to: sourceDir.appendingPathComponent("TA_001.JPG"), width: 120, height: 80)

        let taProfile = PhotographerProfile(name: "Truls", filenamePrefix: "TA", creator: "Truls Aagedal", copyrightNotice: "© Truls")
        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        var job = SyncJob(
            name: "Rendered Metadata Sync",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        var clipFields = ScheduledMetadataFields()
        clipFields.description = "Press conference in Oslo."
        clipFields.keywords = ["News", "Oslo"]
        let clip = MetadataScheduleClip(
            photographerID: taProfile.id,
            name: "Briefing",
            startsAt: Date().addingTimeInterval(-3_600),
            endsAt: Date().addingTimeInterval(3_600),
            fields: clipFields
        )
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            photographers: [taProfile],
            clips: [clip]
        )
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            mode: .fast,
            useFaceDetection: false,
            outputMode: .xmpAndRendered,
            renderedLocation: .autoEditedSubfolder,
            renderedKeywords: ["Auto Edited", "Fast Desk"],
            renderedDescriptionSuffix: "(Auto edited)"
        )

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json"))
        )
        let first = try await engine.run(
            job: job,
            leftPassword: nil,
            rightPassword: nil,
            knownPhotographers: [taProfile]
        )
        XCTAssertEqual(first.transferred, 1)

        // Synced original has scheduled metadata + XMP draft edits, WITHOUT rendered keywords or description suffix
        let origURL = destDir.appendingPathComponent("TA_001.JPG")
        let origMeta = try ImageMetadata.read(from: origURL)
        XCTAssertEqual(origMeta.iptc.caption, "Press conference in Oslo.")
        XCTAssertEqual(origMeta.xmp?.description, "Press conference in Oslo.")
        XCTAssertEqual(origMeta.iptc.keywords, ["News", "Oslo"])
        XCTAssertEqual(origMeta.xmp?.subject, ["News", "Oslo"])

        // Rendered Auto Edited JPEG has scheduled metadata + custom keywords + description suffix with automatic space
        let renderedURL = destDir
            .appendingPathComponent(ManagedOutputFolder.autoEdited.directoryName)
            .appendingPathComponent("TA_001.jpg")
        let renderedMeta = try ImageMetadata.read(from: renderedURL)
        XCTAssertEqual(renderedMeta.iptc.caption, "Press conference in Oslo. (Auto edited)")
        XCTAssertEqual(renderedMeta.xmp?.description, "Press conference in Oslo. (Auto edited)")
        XCTAssertEqual(renderedMeta.iptc.keywords, ["News", "Oslo", "Auto Edited", "Fast Desk"])
        XCTAssertEqual(renderedMeta.xmp?.subject, ["News", "Oslo", "Auto Edited", "Fast Desk"])

        // Stale reprocess with unchanged settings skips cleanly
        let unchangedReprocess = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: first.metadataReport.latestOutcomes,
            knownPhotographers: [taProfile]
        )
        XCTAssertEqual(unchangedReprocess.applied, 0)
        XCTAssertEqual(unchangedReprocess.skipped, 1)

        // Changing custom keywords & description suffix updates fingerprint and re-renders only the Auto Edited copy
        job.metadataAutoDraft?.renderedKeywords = ["Quick Edit"]
        job.metadataAutoDraft?.renderedDescriptionSuffix = "Edited automatically."
        let updatedReprocess = try await engine.reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: first.metadataReport.latestOutcomes,
            knownPhotographers: [taProfile]
        )
        XCTAssertEqual(updatedReprocess.applied, 1)
        XCTAssertEqual(updatedReprocess.failed, 0)

        let origAfterReprocess = try ImageMetadata.read(from: origURL)
        XCTAssertEqual(origAfterReprocess.iptc.caption, "Press conference in Oslo.")
        XCTAssertEqual(origAfterReprocess.iptc.keywords, ["News", "Oslo"])

        let renderedAfterReprocess = try ImageMetadata.read(from: renderedURL)
        XCTAssertEqual(renderedAfterReprocess.iptc.caption, "Press conference in Oslo. Edited automatically.")
        XCTAssertEqual(renderedAfterReprocess.xmp?.description, "Press conference in Oslo. Edited automatically.")
        XCTAssertEqual(renderedAfterReprocess.iptc.keywords, ["News", "Oslo", "Quick Edit"])
        XCTAssertEqual(renderedAfterReprocess.xmp?.subject, ["News", "Oslo", "Quick Edit"])
    }

    func testRenderedFilenameSuffixValidationPersistenceAndDisambiguation() throws {
        let settings = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            addStandardFilenameSuffix: true,
            customFilenameSuffix: "_DESK"
        )
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: encoded)
        XCTAssertEqual(decoded, settings)
        XCTAssertTrue(decoded.addStandardFilenameSuffix)
        XCTAssertEqual(decoded.customFilenameSuffix, "_DESK")

        // Default false/empty omits keys from JSON
        let plain = MetadataAutoDraftSettings(outputMode: .renderedOnly)
        let plainJSON = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        XCTAssertFalse(plainJSON.contains("addStandardFilenameSuffix"))
        XCTAssertFalse(plainJSON.contains("customFilenameSuffix"))

        // Invalid custom suffix rejected
        for bad in [" _DESK", "_DESK ", "a/b", "a:b", String(repeating: "x", count: 129)] {
            let invalid = MetadataAutoDraftSettings(outputMode: .renderedOnly, customFilenameSuffix: bad)
            XCTAssertThrowsError(try invalid.validate()) { error in
                XCTAssertEqual(error as? MetadataAutoDraftSettingsError, .invalidRenderedFilenameSuffix)
            }
        }

        // Rendered path placement: after RAW/JPEG disambiguator, before .jpg, no double-append
        let batch = ["TA_001.JPG", "day1/IMG_100.ARW", "day1/IMG_100.JPG", "TA_002_aftp_edited.JPG"]
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "TA_001.JPG", allCandidatePaths: batch, settings: settings),
            "TA_001_DESK_aftp_edited.jpg"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "day1/IMG_100.ARW", allCandidatePaths: batch, settings: settings),
            "day1/IMG_100_ARW_DESK_aftp_edited.jpg"
        )
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "day1/IMG_100.JPG", allCandidatePaths: batch, settings: settings),
            "day1/IMG_100_JPG_DESK_aftp_edited.jpg"
        )
        let standardOnly = MetadataAutoDraftSettings(outputMode: .renderedOnly, addStandardFilenameSuffix: true)
        XCTAssertEqual(
            AutoDevelopImageRenderer.renderedRelativePath(for: "TA_002_aftp_edited.JPG", allCandidatePaths: batch, settings: standardOnly),
            "TA_002_aftp_edited.jpg"
        )
    }

    func testIgnoreAFTPEditedFilterAndSiblingIndex() throws {
        var filter = FileFilter(preset: .photos)
        XCTAssertFalse(filter.ignoresAFTPEditedFiles)
        XCTAssertFalse(filter.skipsOriginalsWithAFTPEditedSibling)
        XCTAssertTrue(filter.includesFilename(path: "TA_001_aftp_edited.jpg"))

        filter.ignoresAFTPEditedFiles = true
        filter.skipsOriginalsWithAFTPEditedSibling = true
        let roundTripped = try JSONDecoder().decode(FileFilter.self, from: JSONEncoder().encode(filter))
        XCTAssertTrue(roundTripped.ignoresAFTPEditedFiles)
        XCTAssertTrue(roundTripped.skipsOriginalsWithAFTPEditedSibling)

        XCTAssertFalse(roundTripped.includesFilename(path: "TA_001_aftp_edited.jpg"))
        XCTAssertFalse(roundTripped.includesFilename(path: "sub/TA_001_AFTP_EDITED.JPG"))
        XCTAssertFalse(roundTripped.includesFilename(path: "TA_001_aftp_edited_aftpsync.jpg"))
        XCTAssertTrue(roundTripped.includesFilename(path: "TA_001.JPG"))

        // Sibling index matches same-directory regular, disambiguated, and stacked _aftpsync siblings,
        // while leaving other directories, non-edited originals, and videos untouched.
        let index = AFTPEditedSiblingIndex(sourcePaths: [
            "TA_001.JPG",
            "TA_001_aftp_edited.jpg",
            "TA_001.MOV",
            "TA_002.JPG",
            "day1/IMG_100.ARW",
            "day1/IMG_100.JPG",
            "day1/IMG_100_ARW_aftp_edited.jpg",
            "day1/IMG_200.NEF",
            "day1/IMG_200_aftp_edited_aftpsync.jpg",
            "day2/TA_001.JPG",
        ])
        XCTAssertTrue(index.hasEditedSibling(for: "TA_001.JPG"))
        XCTAssertFalse(index.hasEditedSibling(for: "TA_001_aftp_edited.jpg"))
        XCTAssertFalse(index.hasEditedSibling(for: "TA_001.MOV"), "Videos sharing a stem must not be skipped")
        XCTAssertFalse(index.hasEditedSibling(for: "TA_002.JPG"))
        XCTAssertTrue(index.hasEditedSibling(for: "day1/IMG_100.ARW"))
        XCTAssertFalse(index.hasEditedSibling(for: "day1/IMG_100.JPG"))
        XCTAssertTrue(index.hasEditedSibling(for: "day1/IMG_200.NEF"))
        XCTAssertFalse(index.hasEditedSibling(for: "day2/TA_001.JPG"), "Sibling in another folder must not match")
    }

    func testSyncAppliesEditedSuffixSetsRenderModTimeAndHonorsSiblingSkip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftLoopWorkflow-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // TA_001.JPG: old source mtime + EXIF capture date, no edited sibling yet -> should download & render.
        // TA_002.JPG: already has TA_002_aftp_edited.jpg in sourceDir -> both should be skipped.
        let ta1 = sourceDir.appendingPathComponent("TA_001.JPG")
        let ta2 = sourceDir.appendingPathComponent("TA_002.JPG")
        let ta2Edited = sourceDir.appendingPathComponent("TA_002_aftp_edited.jpg")
        for url in [ta1, ta2, ta2Edited] {
            try writeUnderexposedSceneJPEG(to: url, width: 120, height: 80)
        }
        // Stamp EXIF DateTimeOriginal on TA_001.JPG and an old filesystem mtime (5 hours ago)
        var meta1 = try ImageMetadata.read(from: ta1)
        var exif1 = meta1.exif ?? ExifData(byteOrder: .bigEndian)
        let captureDateString = "2026:05:10 14:30:00\0"
        let dtOriginalEntry = IFDEntry(tag: 0x9003, type: .ascii, count: UInt32(captureDateString.utf8.count), valueData: Data(captureDateString.utf8))
        var exifEntries = (exif1.exifIFD?.entries ?? []).filter { $0.tag != 0x9003 }
        exifEntries.append(dtOriginalEntry)
        exif1.exifIFD = IFD(entries: exifEntries, nextIFDOffset: exif1.exifIFD?.nextIFDOffset ?? 0)
        meta1.exif = exif1
        _ = try meta1.write(to: ta1)

        let renderClock = Date(timeIntervalSince1970: 1_800_000_000)
        let fiveHoursEarlier = renderClock.addingTimeInterval(-5 * 3_600)
        try FileManager.default.setAttributes([.modificationDate: fiveHoursEarlier], ofItemAtPath: ta1.path)

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        var job = SyncJob(
            name: "FTP Relay",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos)
        )
        job.filter.ignoresAFTPEditedFiles = true
        job.filter.skipsOriginalsWithAFTPEditedSibling = true
        job.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedLocation: .autoEditedSubfolder,
            addStandardFilenameSuffix: true
        )

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json")),
            now: { renderClock }
        )
        let result = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(result.transferred, 1)
        XCTAssertEqual(result.renderedAutoEdited, 1)

        // TA_002.JPG and TA_002_aftp_edited.jpg were both skipped
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("TA_002.JPG").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("TA_002_aftp_edited.jpg").path))

        // TA_001 rendered copy has _aftp_edited suffix, render-time mtime, and preserved EXIF DateTimeOriginal
        let renderedURL = destDir
            .appendingPathComponent(ManagedOutputFolder.autoEdited.directoryName)
            .appendingPathComponent("TA_001_aftp_edited.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderedURL.path))

        let renderedMtime = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: renderedURL.path)[.modificationDate] as? Date
        )
        XCTAssertEqual(renderedMtime.timeIntervalSince1970, renderClock.timeIntervalSince1970, accuracy: 2.0)

        let renderedMeta = try ImageMetadata.read(from: renderedURL)
        XCTAssertEqual(renderedMeta.exif?.dateTimeOriginal, "2026:05:10 14:30:00")
    }

    func testAutoEditedCleanupFollowsJobCleanupAndLongestSharedFolderRule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftCleanup-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        let sharedEditedDir = root.appendingPathComponent("shared-edited")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedEditedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nowTime = Date(timeIntervalSince1970: 1_800_000_000)
        let old20h = sharedEditedDir.appendingPathComponent("OLD_20H_aftp_edited.jpg")
        let old80h = sharedEditedDir.appendingPathComponent("OLD_80H_aftp_edited.jpg")
        let fresh2h = sharedEditedDir.appendingPathComponent("FRESH_2H_aftp_edited.jpg")
        for url in [old20h, old80h, fresh2h] {
            try writeSolidJPEG(to: url, r: 90, g: 90, b: 90)
        }
        try FileManager.default.setAttributes([.modificationDate: nowTime.addingTimeInterval(-20 * 3_600)], ofItemAtPath: old20h.path)
        try FileManager.default.setAttributes([.modificationDate: nowTime.addingTimeInterval(-80 * 3_600)], ofItemAtPath: old80h.path)
        try FileManager.default.setAttributes([.modificationDate: nowTime.addingTimeInterval(-2 * 3_600)], ofItemAtPath: fresh2h.path)

        let sourceBookmark = try FolderBookmark.create(for: sourceDir)
        let destBookmark = try FolderBookmark.create(for: destDir)
        let sharedBookmark = try FolderBookmark.create(for: sharedEditedDir)
        let sharedEndpoint = Endpoint(kind: .local, localPath: sharedBookmark.resolvedURL.path, bookmark: sharedBookmark.data)

        var jobA = SyncJob(
            name: "Job A (10h)",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos, recentHours: 2)
        )
        jobA.filter.ignoresAFTPEditedFiles = true
        jobA.targetCleanup = TargetCleanup(olderThanHours: 10)
        jobA.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedLocation: .customFolder,
            renderedFolder: sharedEndpoint,
            addStandardFilenameSuffix: true
        )

        var jobB = SyncJob(
            name: "Job B (72h)",
            left: Endpoint(kind: .local, localPath: sourceBookmark.resolvedURL.path, bookmark: sourceBookmark.data),
            right: Endpoint(kind: .local, localPath: destBookmark.resolvedURL.path, bookmark: destBookmark.data),
            direction: .leftToRight,
            filter: FileFilter(preset: .photos, recentHours: 2)
        )
        jobB.targetCleanup = TargetCleanup(olderThanHours: 72)
        jobB.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedLocation: .customFolder,
            renderedFolder: sharedEndpoint
        )

        var jobCNoDelete = jobB
        jobCNoDelete.id = UUID()
        jobCNoDelete.name = "Job C (Never delete)"
        jobCNoDelete.targetCleanup = nil

        // Pure rule checks
        XCTAssertEqual(jobA.effectiveAutoEditedCleanupHours(considering: [jobA]), 10)
        XCTAssertEqual(jobA.effectiveAutoEditedCleanupHours(considering: [jobA, jobB]), 72)
        XCTAssertNil(jobA.effectiveAutoEditedCleanupHours(considering: [jobA, jobB, jobCNoDelete]))

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json")),
            now: { nowTime }
        )

        // 1. With Job C (no deletion) sharing the folder, NOTHING is deleted
        let pausedResult = try await engine.run(job: jobA, leftPassword: nil, rightPassword: nil, allJobs: [jobA, jobB, jobCNoDelete])
        XCTAssertEqual(pausedResult.deleted, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old80h.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old20h.path))

        // 2. With Job A (10h) + Job B (72h), 72h applies: 80h file deleted, 20h and 2h files preserved!
        let sharedResult = try await engine.run(job: jobA, leftPassword: nil, rightPassword: nil, allJobs: [jobA, jobB])
        XCTAssertEqual(sharedResult.deleted, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old80h.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old20h.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh2h.path))

        // 3. With only Job A (10h), the 20h _aftp_edited file is deleted (even though Job A ignores _aftp_edited on download!)
        let soloResult = try await engine.run(job: jobA, leftPassword: nil, rightPassword: nil, allJobs: [jobA])
        XCTAssertEqual(soloResult.deleted, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old20h.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh2h.path))
    }

    func testChainedJobCycleDetectionAndLoopPreventionGuardrails() throws {
        let remoteEndpoint = Endpoint(kind: .ftps, host: "ftp.example.org", port: 990, username: "desk", remotePath: "/incoming")
        let localDest = Endpoint(kind: .local, localPath: "/tmp/relay-dest", bookmark: Data([1]))
        let autoEditedSource = Endpoint(kind: .local, localPath: "/tmp/relay-dest/Auto Edited", bookmark: Data([2]))

        var downloadJob = SyncJob(
            name: "Download & Edit",
            left: remoteEndpoint,
            right: localDest,
            direction: .leftToRight
        )
        downloadJob.metadataAutoDraft = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedLocation: .autoEditedSubfolder
        )

        let uploadJob = SyncJob(
            name: "Upload Edited",
            left: autoEditedSource,
            right: remoteEndpoint,
            direction: .leftToRight
        )

        // Chaining & cycle detection
        downloadJob.triggeredJobID = uploadJob.id
        XCTAssertFalse(downloadJob.wouldCreateTriggerCycle(triggering: uploadJob.id, in: [downloadJob, uploadJob]))
        XCTAssertTrue(uploadJob.wouldCreateTriggerCycle(triggering: downloadJob.id, in: [downloadJob, uploadJob]))
        XCTAssertTrue(downloadJob.wouldCreateTriggerCycle(triggering: downloadJob.id, in: [downloadJob, uploadJob]))

        let roundTripped = try JSONDecoder().decode(SyncJob.self, from: JSONEncoder().encode(downloadJob))
        XCTAssertEqual(roundTripped.triggeredJobID, uploadJob.id)

        // Loop prevention detects unprotected download <-> upload pair and offers quick fix
        let unprotectedWarnings = downloadJob.loopPreventionWarnings(against: [downloadJob, uploadJob])
        XCTAssertEqual(unprotectedWarnings.count, 1)
        XCTAssertEqual(unprotectedWarnings.first?.quickFix, .enableEditedSuffixAndIgnore)

        // Upload side also warns when unprotected
        XCTAssertEqual(uploadJob.loopPreventionWarnings(against: [downloadJob, uploadJob]).count, 1)

        // Enabling _aftp_edited suffix alone still warns until Ignore _aftp_edited is on
        downloadJob.metadataAutoDraft?.addStandardFilenameSuffix = true
        XCTAssertEqual(downloadJob.loopPreventionWarnings(against: [downloadJob, uploadJob]).count, 1)

        // Enabling Ignore _aftp_edited clears warnings on BOTH jobs
        downloadJob.filter.ignoresAFTPEditedFiles = true
        XCTAssertTrue(downloadJob.loopPreventionWarnings(against: [downloadJob, uploadJob]).isEmpty)
        XCTAssertTrue(uploadJob.loopPreventionWarnings(against: [downloadJob, uploadJob]).isEmpty)

        // Standalone single-job check: _aftp_edited suffix on without Ignore _aftp_edited warns with quick fix
        downloadJob.filter.ignoresAFTPEditedFiles = false
        let soloWarnings = downloadJob.loopPreventionWarnings(against: [downloadJob])
        XCTAssertEqual(soloWarnings.count, 1)
        XCTAssertEqual(soloWarnings.first?.quickFix, .enableIgnoreAFTPEditedFiles)
    }

    func testStandardAFTPEditedKeywordToggleOnRenderedJPEGs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftEditedKeyword-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let settings = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedKeywords: ["Sports", "AFTP_EDITED"],
            addStandardEditedKeyword: true
        )
        XCTAssertEqual(settings.effectiveRenderedKeywords, ["Sports", "AFTP_EDITED"])

        let withoutDuplicate = MetadataAutoDraftSettings(
            outputMode: .renderedOnly,
            renderedKeywords: ["Sports"],
            addStandardEditedKeyword: true
        )
        XCTAssertEqual(withoutDuplicate.effectiveRenderedKeywords, ["Sports", "aftp_edited"])
        let decoded = try JSONDecoder().decode(MetadataAutoDraftSettings.self, from: JSONEncoder().encode(withoutDuplicate))
        XCTAssertTrue(decoded.addStandardEditedKeyword)

        let offSettings = MetadataAutoDraftSettings(outputMode: .renderedOnly, addStandardEditedKeyword: false)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(offSettings), as: UTF8.self).contains("addStandardEditedKeyword"))

        let sourceURL = root.appendingPathComponent("TA_001.JPG")
        try writeUnderexposedSceneJPEG(to: sourceURL, width: 120, height: 80)
        let renderedURL = root.appendingPathComponent("TA_001_rendered.jpg")
        let draft = ResolvedAutoDraftChanges(
            settings: AutoDevelopCameraRawSettings(exposure2012: 0.7),
            usesIncrementalWhiteBalance: true,
            summary: "Auto draft"
        )
        _ = try await AutoDevelopImageRenderer.shared.renderJPEG(
            AutoDraftRenderRequest(
                sourceImageURL: sourceURL,
                metadataSourceURL: sourceURL,
                sidecarURL: nil,
                relativePath: "TA_001.JPG",
                draft: draft,
                settings: withoutDuplicate,
                destinationURL: renderedURL
            )
        )
        let renderedMeta = try ImageMetadata.read(from: renderedURL)
        XCTAssertEqual(renderedMeta.iptc.keywords, ["Sports", "aftp_edited"])
        XCTAssertEqual(renderedMeta.xmp?.subject, ["Sports", "aftp_edited"])
        XCTAssertTrue(try ImageMetadata.read(from: sourceURL).iptc.keywords.isEmpty)
    }

    func testUploadSyncKeywordAppendsAFTPSyncWithoutModifyingLocalsOrReuploading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("UploadSyncKeyword-\(UUID().uuidString)")
        let localDir = root.appendingPathComponent("local")
        let remoteDir = root.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Local JPEG (already has "Sports" + "aftp_edited")
        let localJPEG = localDir.appendingPathComponent("TA_001_aftp_edited.jpg")
        try writeSolidJPEG(to: localJPEG, r: 80, g: 80, b: 80)
        var jpegMeta = try ImageMetadata.read(from: localJPEG)
        jpegMeta.iptc = try MetadataWriter.utf8IPTCForWriting(jpegMeta.iptc)
        try jpegMeta.iptc.setValues(["Sports", "aftp_edited"], for: .keywords)
        var jpegXMP = jpegMeta.xmp ?? XMPData()
        jpegXMP.subject = ["Sports", "aftp_edited"]
        jpegMeta.xmp = jpegXMP
        _ = try jpegMeta.write(to: localJPEG)

        // 2. Local RAW + XMP sidecar
        let localRAW = localDir.appendingPathComponent("TA_002.NEF")
        let localSidecar = localDir.appendingPathComponent("TA_002.xmp")
        try Data("stub-raw".utf8).write(to: localRAW)
        var sidecarXMP = XMPData()
        sidecarXMP.subject = ["News"]
        try XMPSidecar.write(sidecarXMP, to: localSidecar)

        // 3. Non-photo file (should upload untouched)
        let localNote = localDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: localNote)

        let localBookmark = try FolderBookmark.create(for: localDir)
        let remoteBookmark = try FolderBookmark.create(for: remoteDir)
        let remoteBackingEndpoint = Endpoint(kind: .local, localPath: remoteBookmark.resolvedURL.path, bookmark: remoteBookmark.data)

        var naming = UploadNaming()
        naming.addsSyncKeyword = true
        XCTAssertTrue(naming.isEnabled)
        XCTAssertFalse(naming.hasFilenameChanges)
        let decodedNaming = try JSONDecoder().decode(UploadNaming.self, from: JSONEncoder().encode(naming))
        XCTAssertTrue(decodedNaming.addsSyncKeyword)

        var job = SyncJob(
            name: "Upload with aftp_sync keyword",
            left: Endpoint(kind: .local, localPath: localBookmark.resolvedURL.path, bookmark: localBookmark.data),
            right: Endpoint(kind: .ftps, host: "ftp.example.org", port: 990, username: "desk", remotePath: "/out"),
            direction: .leftToRight,
            filter: FileFilter(preset: .all)
        )
        job.uploadNaming = naming

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json")),
            sessionFactory: { endpoint, _, managedFolder in
                if endpoint.kind.isRemote {
                    return try LocalEndpointSession(endpoint: remoteBackingEndpoint, managedFolder: managedFolder)
                }
                return try LocalEndpointSession(endpoint: endpoint, managedFolder: managedFolder)
            }
        )

        let first = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(first.transferred, 3)

        // Uploaded JPEG has aftp_sync added to IPTC & XMP; local JPEG is untouched
        let uploadedJPEG = remoteDir.appendingPathComponent("TA_001_aftp_edited.jpg")
        let uploadedJPEGMeta = try ImageMetadata.read(from: uploadedJPEG)
        XCTAssertEqual(uploadedJPEGMeta.iptc.keywords, ["Sports", "aftp_edited", "aftp_sync"])
        XCTAssertEqual(uploadedJPEGMeta.xmp?.subject, ["Sports", "aftp_edited", "aftp_sync"])

        let localJPEGAfter = try ImageMetadata.read(from: localJPEG)
        XCTAssertEqual(localJPEGAfter.iptc.keywords, ["Sports", "aftp_edited"])
        XCTAssertEqual(localJPEGAfter.xmp?.subject, ["Sports", "aftp_edited"])

        // Uploaded RAW sidecar has aftp_sync added; local sidecar is untouched
        let uploadedSidecar = remoteDir.appendingPathComponent("TA_002.xmp")
        XCTAssertEqual(try XMPSidecar.read(from: uploadedSidecar).subject, ["News", "aftp_sync"])
        XCTAssertEqual(try XMPSidecar.read(from: localSidecar).subject, ["News"])

        // Non-photo file uploaded intact
        XCTAssertEqual(try Data(contentsOf: remoteDir.appendingPathComponent("notes.txt")), Data("hello".utf8))

        // Re-running sync must NOT re-upload despite larger remote file sizes
        let second = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(second.transferred, 0)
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

    private func writeDarkGradientJPEG(to url: URL, width: Int = 64, height: Int = 64) throws {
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

    private func writeUnderexposedSceneJPEG(to url: URL, width: Int = 120, height: Int = 80) throws {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                // Anchored black floor (sRGB 4) up to underexposed highlights (sRGB 115)
                let v = UInt8(4 + ((x + y) * 111) / (width + height))
                bytes[idx] = v
                bytes[idx + 1] = v
                bytes[idx + 2] = v
            }
        }
        try writeRGBAAsJPEG(bytes: bytes, width: width, height: height, to: url)
    }

    private func readJPEGDimensionsAndMeanLuma(at url: URL) throws -> (width: Int, height: Int, meanLuma: Double) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw AppError.transferFailed("Could not decode JPEG at \(url.path).")
        }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AppError.transferFailed("Could not create CGContext for JPEG inspection.")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var sum = 0.0
        for i in 0..<(width * height) {
            let r = Double(bytes[i * 4])
            let g = Double(bytes[i * 4 + 1])
            let b = Double(bytes[i * 4 + 2])
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return (width, height, sum / Double(max(width * height, 1)))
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
