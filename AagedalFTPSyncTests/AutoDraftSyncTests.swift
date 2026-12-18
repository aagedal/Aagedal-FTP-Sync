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
