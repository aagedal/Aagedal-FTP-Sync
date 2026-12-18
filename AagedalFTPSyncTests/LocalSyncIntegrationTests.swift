import AppKit
import Darwin
import Foundation
import SwiftMediaMetadata
import XCTest
@testable import AagedalFTPSync

private actor ResetPlanningGate {
    private let pauseOnCall: Int
    private let entered: XCTestExpectation
    private var calls = 0
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(pauseOnCall: Int, entered: XCTestExpectation) {
        self.pauseOnCall = pauseOnCall
        self.entered = entered
    }

    func pause() async {
        calls += 1
        guard calls == pauseOnCall, !released else { return }
        entered.fulfill()
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class ResetSessionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}

final class TransactionalRemovalTests: XCTestCase {
    func testFirstDeletionFailureRestoresEveryStagedSource() async throws {
        let sources = ["first.source", "second.source"]
        let holdings = ["first.hold", "second.hold"]
        var locations = Set(sources)

        do {
            try await TransactionalRemoval.stageAndDelete(
                sources: sources,
                holdings: holdings,
                labels: ["first.raw", "second.xmp"],
                move: { source, destination in
                    guard locations.remove(source) != nil else {
                        throw AppError.transferFailed("Missing \(source)")
                    }
                    locations.insert(destination)
                },
                delete: { _ in
                    throw AppError.transferFailed("Injected delete failure")
                }
            )
            XCTFail("The injected deletion failure should be reported.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("No source files were deleted"))
            XCTAssertTrue(error.localizedDescription.contains("restored to its original name"))
        }

        XCTAssertEqual(locations, Set(sources))
        XCTAssertTrue(locations.isDisjoint(with: holdings))
    }

    func testLaterDeletionFailureRestoresRemainingSourceAndReportsRemovedItem() async throws {
        let sources = ["first.source", "second.source"]
        let holdings = ["first.hold", "second.hold"]
        var locations = Set(sources)
        var deletionCount = 0

        do {
            try await TransactionalRemoval.stageAndDelete(
                sources: sources,
                holdings: holdings,
                labels: ["first.raw", "second.xmp"],
                move: { source, destination in
                    guard locations.remove(source) != nil else {
                        throw AppError.transferFailed("Missing \(source)")
                    }
                    locations.insert(destination)
                },
                delete: { holding in
                    deletionCount += 1
                    if deletionCount == 2 {
                        throw AppError.transferFailed("Injected second delete failure")
                    }
                    guard locations.remove(holding) != nil else {
                        throw AppError.transferFailed("Missing \(holding)")
                    }
                }
            )
            XCTFail("The injected second deletion failure should be reported.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("already removed: first.raw"))
            XCTAssertTrue(error.localizedDescription.contains("restored to its original name"))
        }

        XCTAssertFalse(locations.contains(sources[0]))
        XCTAssertTrue(locations.contains(sources[1]))
        XCTAssertTrue(locations.isDisjoint(with: holdings))
    }
}

final class LocalSyncIntegrationTests: XCTestCase {
    @MainActor
    func testResetRejectsDestinationChangesDuringPreviewAndAfterReview() async throws {
        for changesDuringPreview in [false, true] {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let entered = XCTestExpectation(description: "Reset planning suspended")
            let gate = ResetPlanningGate(pauseOnCall: changesDuringPreview ? 1 : 0, entered: entered)
            let (store, job, _) = try makeResetReviewStore(fixture, planningHook: { _ in await gate.pause() })
            let original = fixture.right.appendingPathComponent("Synced Files/download.jpg")
            let replacement = fixture.processed.appendingPathComponent("Synced Files/download.jpg")
            for url in [original, replacement] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(url == original ? "reviewed folder".utf8 : "unreviewed folder".utf8).write(to: url)
            }
            var changed = job
            changed.right = try fixture.endpoint(for: fixture.processed)
            if changesDuringPreview {
                let task = Task { await store.resetPreview(for: job.id) }
                await fulfillment(of: [entered], timeout: 3)
                XCTAssertTrue(store.saveJob(changed, leftPassword: "", rightPassword: ""))
                await gate.release()
                let stale = await task.value
                XCTAssertNil(stale)
            } else {
                let prepared = await store.resetPreview(for: job.id)
                let review = try XCTUnwrap(prepared)
                XCTAssertEqual(review.preview.filesToDelete, 1)
                XCTAssertTrue(store.saveJob(changed, leftPassword: "", rightPassword: ""))
                XCTAssertFalse(store.resetJob(review))
            }
            XCTAssertTrue(store.alertMessage?.contains("Review Reset Job again") == true)
            XCTAssertFalse(store.isJobBusy(job.id))
            XCTAssertEqual(try Data(contentsOf: original), Data("reviewed folder".utf8))
            XCTAssertEqual(try Data(contentsOf: replacement), Data("unreviewed folder".utf8))
            let prepared = await store.resetPreview(for: job.id)
            let currentReview = try XCTUnwrap(prepared)
            XCTAssertEqual(currentReview.preview.downloadFolderPath, replacement.deletingLastPathComponent().resolvingSymlinksInPath().path)
            XCTAssertTrue(store.resetJob(currentReview))
            for _ in 0..<500 {
                if !store.isJobBusy(job.id) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(store.isJobBusy(job.id))
            XCTAssertEqual(try Data(contentsOf: original), Data("reviewed folder".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
        }
    }

    @MainActor
    func testResetBlocksStartSaveAndSchedulerAdmissionUntilItDrains() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let entered = expectation(description: "Reset held before deletion")
        let gate = ResetPlanningGate(pauseOnCall: 2, entered: entered)
        let (store, job, counter) = try makeResetReviewStore(fixture, planningHook: { _ in await gate.pause() })
        let downloaded = fixture.right.appendingPathComponent("Synced Files/download.jpg")
        try FileManager.default.createDirectory(at: downloaded.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("downloaded bytes".utf8).write(to: downloaded)
        let prepared = await store.resetPreview(for: job.id)
        let review = try XCTUnwrap(prepared)
        XCTAssertTrue(store.resetJob(review))
        await fulfillment(of: [entered], timeout: 3)
        store.setEnabled(true, for: job.id)
        store.startAll()
        store.runNow(job.id)
        var changed = job
        changed.name = "Unreviewed edit during reset"
        XCTAssertFalse(store.saveJob(changed, leftPassword: "", rightPassword: ""))
        let attempt = await store.syncSchedulerPerformSync(job.id)
        if case .skipped = attempt {} else { XCTFail("Scheduler must reject work while reset is active") }
        XCTAssertEqual(counter.count, 0)
        XCTAssertFalse(try XCTUnwrap(store.jobs.first).isEnabled)
        XCTAssertEqual(store.jobs.first?.name, job.name)
        XCTAssertTrue(store.resettingJobs.contains(job.id))
        XCTAssertEqual(try Data(contentsOf: downloaded), Data("downloaded bytes".utf8))
        await gate.release()
        for _ in 0..<500 {
            if !store.isJobBusy(job.id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.isJobBusy(job.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
        let retry = await store.syncSchedulerPerformSync(job.id)
        if case .succeeded = retry {} else { XCTFail("A fresh sync must be admitted after reset drains") }
        XCTAssertGreaterThan(counter.count, 0)
    }

    @MainActor
    private func makeResetReviewStore(_ fixture: LocalFixture,
        planningHook: @escaping @Sendable (SyncJob) async throws -> Void
    ) throws -> (AppStore, SyncJob, ResetSessionCounter) {
        let storage = AppStorageLayout(root: fixture.root.appendingPathComponent("reset-review-store"))
        let repository = JobRepository(storage: storage)
        var job = try fixture.job(direction: .leftToRight)
        job.processedFilesLocation = .processedSubfolder
        job.isEnabled = false
        job.startsOnAppLaunch = false
        try repository.save([job])
        let manifests = DownloadManifestRepository(storage: storage)
        let counter = ResetSessionCounter()
        let store = AppStore(repository: repository,
            metadataPresetRepository: MetadataPresetRepository(storage: storage),
            photographerProfileRepository: PhotographerProfileRepository(storage: storage),
            serverProfileRepository: ServerProfileRepository(storage: storage),
            metadataAuditRepository: MetadataAuditRepository(storage: storage),
            syncFailureRepository: SyncFailureRepository(storage: storage),
            sourceSignatureRepository: SourceSignatureRepository(storage: storage),
            downloadManifestRepository: manifests,
            jobResetService: JobResetService(downloadManifestRepository: manifests, planningHook: planningHook),
            engine: SyncEngine(sessionFactory: { endpoint, _, managed in
                counter.record()
                return try LocalEndpointSession(endpoint: endpoint, managedFolder: managed)
            }), startsJobsOnInitialization: false)
        return (store, job, counter)
    }

    func testSyncRequiresRecoveryReconciliationBeforeAnyTransfer() async throws {
        for direction in [SyncDirection.leftToRight, .rightToLeft, .bidirectional] {
            for recoveryOnLeft in [false, true] {
                for suffix in ["transaction", "trash"] {
                    let fixture = try LocalFixture()
                    defer { fixture.cleanUp() }
                    let job = try fixture.job(direction: direction)
                    let source = direction == .rightToLeft ? fixture.right : fixture.left
                    let destination = direction == .rightToLeft ? fixture.left : fixture.right
                    let incoming = source.appendingPathComponent("photo.jpg")
                    try Data("incoming".utf8).write(to: incoming)
                    let root = recoveryOnLeft ? fixture.left : fixture.right
                    let recovery = root.appendingPathComponent(suffix == "transaction"
                        ? ".aagedal-sync-interrupted.transaction" : ".aagedal-sync-reset-interrupted.trash")
                    try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: false)
                    let held = recovery.appendingPathComponent("original-held-0")
                    try Data("retained original".utf8).write(to: held)
                    let manifest = DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("downloads.json"))
                    let engine = SyncEngine(
                        sourceSignatureRepository: SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.sqlite")),
                        downloadManifestRepository: manifest)
                    do {
                        _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                        XCTFail("Sync must reject unresolved recovery before publishing")
                    } catch {
                        XCTAssertTrue(error.localizedDescription.contains(recovery.path), error.localizedDescription)
                    }
                    XCTAssertEqual(try Data(contentsOf: held), Data("retained original".utf8))
                    XCTAssertEqual(try Data(contentsOf: incoming), Data("incoming".utf8))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("photo.jpg").path))
                    let paths = try await manifest.relativePaths(jobID: job.id, destinationEndpoint: direction == .rightToLeft ? job.left : job.right)
                    XCTAssertTrue(paths.isEmpty)
                    try FileManager.default.removeItem(at: recovery)
                    let retry = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                    XCTAssertEqual(retry.transferred, 1)
                    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("photo.jpg")), Data("incoming".utf8))
                }
            }
        }
    }

    func testSyncChecksManagedAndCustomProcessedRecoveryBeforeDownload() async throws {
        for location in ProcessedFilesLocation.allCases {
            for inProcessedFolder in [false, true] {
                let fixture = try LocalFixture()
                defer { fixture.cleanUp() }
                var job = try fixture.job(direction: .leftToRight)
                job.processedFilesLocation = location
                if location == .customFolder { job.processedFolder = try fixture.endpoint(for: fixture.processed) }
                let destination = location == .processedSubfolder
                    ? fixture.right.appendingPathComponent("Synced Files") : fixture.right
                let processed = location == .processedSubfolder
                    ? fixture.right.appendingPathComponent("Processed Files") : fixture.processed
                let root = inProcessedFolder ? processed : destination
                let recovery = root.appendingPathComponent(".aagedal-sync-interrupted.transaction")
                try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
                let held = recovery.appendingPathComponent("original-held-0")
                try Data("retained original".utf8).write(to: held)
                try Data("incoming".utf8).write(to: fixture.left.appendingPathComponent("photo.jpg"))
                let engine = SyncEngine(
                    sourceSignatureRepository: SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.sqlite")),
                    downloadManifestRepository: DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("downloads.json")))
                do {
                    _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                    XCTFail("Recovery in any output root must prevent even the initial download")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains(recovery.path), error.localizedDescription)
                }
                XCTAssertEqual(try Data(contentsOf: held), Data("retained original".utf8))
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("photo.jpg").path))
                try FileManager.default.removeItem(at: recovery)
                let retry = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                XCTAssertEqual(retry.transferred, 1)
            }
        }
    }

    func testChangedSourceSidecarReappliesMetadataWithoutRepeatedTransfers() async throws {
        for preserveDates in [true, false] {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let raw = fixture.left.appendingPathComponent("TA_001.NEF")
            let sidecar = fixture.left.appendingPathComponent("TA_001.xmp")
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try Data("camera raw".utf8).write(to: raw)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: raw.path)
            var xmp = XMPData()
            xmp.city = "Bergen"
            try XMPSidecar.write(xmp, to: sidecar)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(10)], ofItemAtPath: sidecar.path)
            let photographer = PhotographerProfile(name: "Photographer", filenamePrefix: "TA", creator: "Photographer", copyrightNotice: "")
            let clip = MetadataScheduleClip(photographerID: photographer.id, name: "Assignment",
                startsAt: date.addingTimeInterval(-60), endsAt: date.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "News"))
            var job = try fixture.job(direction: .leftToRight)
            job.preserveModificationDates = preserveDates
            job.metadataAutomation = MetadataAutomation(isEnabled: true, photographers: [photographer], clips: [clip])
            let engine = SyncEngine(
                sourceSignatureRepository: SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.sqlite")),
                downloadManifestRepository: DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("manifest.json")))
            let first = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(first.metadataReport.applied, 1)
            let second = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(second.transferred, 0)
            xmp.city = "Oslo"
            try XMPSidecar.write(xmp, to: sidecar)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(20)], ofItemAtPath: sidecar.path)
            let updated = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(updated.transferred, 1)
            XCTAssertEqual(updated.metadataReport.applied, 1)
            let result = try XMPSidecar.read(from: fixture.right.appendingPathComponent("TA_001.xmp"))
            XCTAssertEqual(result.city, "Oslo")
            XCTAssertEqual(result.headline, "News")
            let unchanged = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(unchanged.transferred, 0)
        }
    }

    func testResetRollbackCollisionRetainsRecoveryFilesAndManifest() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let paths = ["a.jpg", "b.jpg"]
        let first = fixture.right.appendingPathComponent(paths[0])
        for path in paths {
            try Data(path.utf8).write(to: fixture.right.appendingPathComponent(path))
        }
        let job = try fixture.job(direction: .leftToRight)
        let manifest = DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("downloads.json"))
        try await manifest.record(relativePaths: paths, jobID: job.id, destinationEndpoint: job.right)
        let operations = JobResetFileOperations(
            createDirectory: { url, intermediate in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: intermediate)
            },
            moveItem: { source, destination in
                if source.lastPathComponent == "b.jpg" {
                    // Another writer occupies the first file's original location
                    // after it was staged, preventing rollback from restoring it.
                    try Data("new arrival".utf8).write(to: first)
                    throw AppError.transferFailed("Injected staging failure")
                }
                try FileManager.default.moveItem(at: source, to: destination)
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        let service = JobResetService(downloadManifestRepository: manifest, fileOperations: operations)
        var message = ""
        do {
            _ = try await service.resetDownloads(for: job)
            XCTFail("The reset should fail when staging and rollback both fail")
        } catch { message = error.localizedDescription }

        let recovery = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: fixture.right, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(".aagedal-sync-reset-") }
        )
        XCTAssertTrue(message.contains(recovery.resolvingSymlinksInPath().path), message)
        XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("a.jpg")), Data("a.jpg".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("new arrival".utf8))
        XCTAssertEqual(try Data(contentsOf: fixture.right.appendingPathComponent("b.jpg")), Data("b.jpg".utf8))
        let retained = try await manifest.relativePaths(jobID: job.id, destinationEndpoint: job.right)
        XCTAssertEqual(retained, Set(paths))
        do {
            _ = try await service.resetDownloads(for: job)
            XCTFail("A retry must preserve the unresolved recovery folder")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("recovery folder"))
        }
    }

    func testSortingPreferencesWithoutMetadataSyncWithoutMovingSource() async throws {
        for location in ProcessedFilesLocation.allCases {
            for metadata in [nil, MetadataAutomation(isEnabled: false)] as [MetadataAutomation?] {
                let fixture = try LocalFixture()
                defer { fixture.cleanUp() }
                let source = fixture.left.appendingPathComponent("JAD_PHOTO.jpg")
                let contents = Data("untagged photo".utf8)
                try contents.write(to: source)
                var job = try fixture.job(direction: .leftToRight)
                job.metadataAutomation = metadata
                job.processedFilesLocation = location
                if location == .customFolder {
                    job.processedFolder = try fixture.endpoint(for: fixture.processed)
                }
                job.sortsProcessedFilesByPhotographer = true
                XCTAssertNil(job.validationMessage)

                let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

                XCTAssertEqual(result.transferred, 1)
                XCTAssertEqual(result.processed, 0)
                XCTAssertEqual(try Data(contentsOf: source), contents)
                let destination = URL(fileURLWithPath: try XCTUnwrap(job.localDestinationDisplayPath))
                XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent)), contents)
                let processed = location == .customFolder
                    ? fixture.processed
                    : fixture.right.appendingPathComponent("Processed Files")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: processed.path), [])
            }
        }
    }

    func testVerifiedRemovalRestoresWholePairWhenSameSizeSourceChanges() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let paths = ["PAIR.CR3", "PAIR.xmp"]
        let originals = [Data("raw".utf8), Data("xmp".utf8)]
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        var snapshots: [URL] = []
        for (path, data) in zip(paths, originals) {
            let source = fixture.left.appendingPathComponent(path)
            let snapshot = fixture.outside.appendingPathComponent(path)
            try data.write(to: source)
            try data.write(to: snapshot)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
            snapshots.append(snapshot)
        }
        let changed = fixture.left.appendingPathComponent(paths[1])
        try Data("NEW".utf8).write(to: changed)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: changed.path)
        let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.left))
        let files = paths.map { SyncFile(relativePath: $0, size: 3, modifiedAt: timestamp) }
        do {
            try await session.removeFilesTransactionally(files, matching: snapshots)
            XCTFail("Changed source contents must prevent removal even with identical size and date")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("source changed"))
        }
        XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent(paths[0])), originals[0])
        XCTAssertEqual(try Data(contentsOf: changed), Data("NEW".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.left.path)), Set(paths))

        try originals[1].write(to: changed)
        try await session.removeFilesTransactionally(files, matching: snapshots)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.left.path), [])
    }

    func testLocalArrivalDateIsSetForNewAndReplacementPublication() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let input = fixture.outside.appendingPathComponent("arrival-input.jpg")
        try Data("new contents".utf8).write(to: input)
        let oldDate = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: input.path)
        let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.right))
        let file = SyncFile(relativePath: "arrival.jpg", size: 12, modifiedAt: oldDate)

        let firstStart = Date()
        try await session.importFile(from: input, as: file, preserveDate: false, verifySize: true)
        let firstDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fixture.right.appendingPathComponent("arrival.jpg").path)[.modificationDate] as? Date
        )
        XCTAssertGreaterThanOrEqual(firstDate, firstStart.addingTimeInterval(-1))

        try Data("replacement!".utf8).write(to: input)
        let replacement = SyncFile(relativePath: "arrival.jpg", size: 12, modifiedAt: oldDate)
        let replacementStart = Date()
        try await session.importFile(from: input, as: replacement, preserveDate: false, verifySize: true)
        let replacementDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fixture.right.appendingPathComponent("arrival.jpg").path)[.modificationDate] as? Date
        )
        XCTAssertGreaterThanOrEqual(replacementDate, replacementStart.addingTimeInterval(-1))
    }

    func testDownloadTimeStillDetectsChangedSourcesWithoutMetadataAutomation() async throws {
        for verifySizes in [true, false] {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let relativePaths = ["resend.jpg", "resend.CR3", "resend.xmp"]
            let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
            for path in relativePaths {
                let source = fixture.left.appendingPathComponent(path)
                try Data("old".utf8).write(to: source)
                try FileManager.default.setAttributes([.modificationDate: sourceDate], ofItemAtPath: source.path)
            }
            var job = try fixture.job(direction: .leftToRight)
            job.preserveModificationDates = false
            job.verifyFileSizes = verifySizes
            let engine = SyncEngine()
            let first = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            let unchanged = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(first.transferred, 2)
            XCTAssertEqual(unchanged.transferred, 0)

            // Both resends still have a source date older than the local download.
            // The RAW stays unchanged; only its existing companion is resent.
            for path in ["resend.jpg", "resend.xmp"] {
                let source = fixture.left.appendingPathComponent(path)
                try Data("new".utf8).write(to: source)
                try FileManager.default.setAttributes(
                    [.modificationDate: sourceDate.addingTimeInterval(30)], ofItemAtPath: source.path
                )
            }
            let downloadStart = Date()
            let updated = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            let downloadEnd = Date()
            let unchangedAgain = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
            XCTAssertEqual(updated.transferred, 2)
            XCTAssertEqual(unchangedAgain.transferred, 0)
            for path in relativePaths {
                let destination = fixture.right.appendingPathComponent(path)
                XCTAssertEqual(try Data(contentsOf: destination), Data((path.hasSuffix("CR3") ? "old" : "new").utf8))
                try checkModificationDate(
                    at: destination, sourceDate: sourceDate, preserveDates: false,
                    downloadStart: downloadStart, downloadEnd: downloadEnd
                )
            }
        }
    }

    func testDirectoryWatcherSeesFinalModificationTimeOnNewAndReplacedFiles() async throws {
        for preserveDates in [true, false] {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let input = fixture.outside.appendingPathComponent("input.jpg")
            let destination = fixture.right.appendingPathComponent("watched.jpg")
            let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.right))
            for version in 0..<2 {
                let contents = Data("version-\(version)".utf8)
                try contents.write(to: input)
                let sourceDate = Date(timeIntervalSince1970: 1_700_000_000 + Double(version) * 60)
                // The incoming temporary file deliberately has a different date.
                try FileManager.default.setAttributes(
                    [.modificationDate: sourceDate.addingTimeInterval(-3_600)], ofItemAtPath: input.path
                )
                let observed = expectation(description: "Folder watcher sees published version \(version)")
                observed.assertForOverFulfill = false
                let descriptor = open(fixture.right.path, O_EVTONLY)
                guard descriptor >= 0 else { return XCTFail("Could not watch the destination folder") }
                let queue = DispatchQueue(label: "AagedalSyncTests.modification-date-watcher")
                let watcher = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: descriptor, eventMask: .write, queue: queue
                )
                let downloadStart = Date()
                watcher.setEventHandler {
                    // Staging events and the previous version do not count as publication.
                    guard (try? Data(contentsOf: destination)) == contents else { return }
                    let date = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.modificationDate] as? Date
                    if let date {
                        if preserveDates {
                            XCTAssertEqual(date.timeIntervalSince1970, sourceDate.timeIntervalSince1970, accuracy: 0.001)
                        } else {
                            XCTAssertGreaterThanOrEqual(date, downloadStart.addingTimeInterval(-0.001))
                            XCTAssertLessThanOrEqual(date, Date().addingTimeInterval(0.001))
                        }
                    } else {
                        XCTFail("The published file has no modification date")
                    }
                    observed.fulfill()
                }
                watcher.setCancelHandler { close(descriptor) }
                watcher.resume()
                defer {
                    watcher.cancel()
                    queue.sync {}
                }
                try await session.importFile(
                    from: input,
                    as: SyncFile(relativePath: "watched.jpg", size: Int64(contents.count), modifiedAt: sourceDate),
                    preserveDate: preserveDates, verifySize: true
                )
                await fulfillment(of: [observed], timeout: 5)
            }
        }
    }

    func testTransactionalLocalPairRemovalRollsBackWhenSecondStageFails() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let raw = fixture.left.appendingPathComponent("PAIR.CR3")
        let xmp = fixture.left.appendingPathComponent("PAIR.xmp")
        let rawData = Data("raw".utf8)
        let xmpData = Data("xmp".utf8)
        try rawData.write(to: raw)
        try xmpData.write(to: xmp)
        let sharedHolding = fixture.left.appendingPathComponent(".aagedal-sync-injected.hold")
        let session = try LocalEndpointSession(
            endpoint: fixture.endpoint(for: fixture.left),
            holdingURLFactory: { _ in sharedHolding }
        )
        let timestamp = Date()

        do {
            try await session.removeFilesTransactionally([
                SyncFile(relativePath: "PAIR.CR3", size: 3, modifiedAt: timestamp),
                SyncFile(relativePath: "PAIR.xmp", size: 3, modifiedAt: timestamp),
            ])
            XCTFail("The injected second staging move should fail")
        } catch {}

        XCTAssertEqual(try Data(contentsOf: raw), rawData)
        XCTAssertEqual(try Data(contentsOf: xmp), xmpData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedHolding.path))
    }

    func testFastStartDestinationLookupRejectsCaseEquivalentCollision() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let existingURL = fixture.right.appendingPathComponent("NEWS_001.JPG")
        try Data("existing".utf8).write(to: existingURL)
        let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.right))

        let existing = try await session.fileInfo(relativePath: "NEWS_001.JPG")
        XCTAssertEqual(existing?.size, 8)
        do {
            _ = try await session.fileInfo(relativePath: "news_001.jpg")
            XCTFail("Expected the case-equivalent destination path to be rejected.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cannot safely coexist"))
        }
        XCTAssertEqual(try Data(contentsOf: existingURL), Data("existing".utf8))
    }

    func testConditionalLocalGroupCommitPreservesCollisionAndRollsBackPrimary() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let primaryInput = fixture.outside.appendingPathComponent("conditional.CR3")
        let sidecarInput = fixture.outside.appendingPathComponent("conditional.xmp")
        try Data("primary".utf8).write(to: primaryInput)
        try Data("incoming-sidecar".utf8).write(to: sidecarInput)
        let existingSidecar = fixture.right.appendingPathComponent("conditional.xmp")
        try Data("existing-sidecar".utf8).write(to: existingSidecar)
        let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.right))
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        do {
            try await session.importFilesTransactionallyIfAbsent(
                [
                    EndpointFileImport(
                        localURL: primaryInput,
                        file: SyncFile(relativePath: "conditional.CR3", size: 7, modifiedAt: date)
                    ),
                    EndpointFileImport(
                        localURL: sidecarInput,
                        file: SyncFile(relativePath: "conditional.xmp", size: 16, modifiedAt: date)
                    ),
                ],
                preserveDate: true,
                verifySize: true
            )
            XCTFail("The exclusive sidecar commit must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("appeared at conditional.xmp"))
        }

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.right.appendingPathComponent("conditional.CR3").path
            )
        )
        XCTAssertEqual(try Data(contentsOf: existingSidecar), Data("existing-sidecar".utf8))
    }

    @MainActor
    func testResetJobClearsPersistedDownloadHistory() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let downloadedFile = fixture.right.appendingPathComponent("incoming/JAD_HISTORY.jpg")
        try FileManager.default.createDirectory(
            at: downloadedFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("downloaded".utf8).write(to: downloadedFile)

        let persistenceRoot = fixture.root.appendingPathComponent("persistence", isDirectory: true)
        let jobRepository = JobRepository(fileURL: persistenceRoot.appendingPathComponent("jobs.json"))
        let auditRepository = MetadataAuditRepository(fileURL: persistenceRoot.appendingPathComponent("audit.json"))
        let failureRepository = SyncFailureRepository(fileURL: persistenceRoot.appendingPathComponent("failures.json"))
        let signatureRepository = SourceSignatureRepository(
            fileURL: persistenceRoot.appendingPathComponent("signatures.json")
        )
        let manifestRepository = DownloadManifestRepository(
            fileURL: persistenceRoot.appendingPathComponent("downloads.json")
        )
        let job = try fixture.job(direction: .leftToRight)
        try jobRepository.save([job])
        try await manifestRepository.record(
            relativePaths: ["incoming/JAD_HISTORY.jpg"],
            jobID: job.id,
            destinationEndpoint: job.right
        )

        let auditEntry = MetadataAuditEntry(
            runID: UUID(),
            jobID: job.id,
            operation: .transfer,
            relativePath: "incoming/JAD_HISTORY.jpg",
            status: .applied,
            timestampPolicy: .sourceModification,
            scheduledAt: Date()
        )
        try auditRepository.append(MetadataRunReport(entries: [auditEntry]))
        try failureRepository.append(SyncFailureRecord(jobID: job.id, message: "Previous failure"))
        try await signatureRepository.record(
            SyncFile(
                relativePath: "incoming/JAD_HISTORY.jpg",
                size: 10,
                modifiedAt: Date()
            ),
            jobID: job.id,
            sourceEndpoint: job.left
        )

        let store = AppStore(
            repository: jobRepository,
            metadataPresetRepository: MetadataPresetRepository(
                fileURL: persistenceRoot.appendingPathComponent("presets.json")
            ),
            photographerProfileRepository: PhotographerProfileRepository(
                fileURL: persistenceRoot.appendingPathComponent("photographers.json")
            ),
            metadataAuditRepository: auditRepository,
            syncFailureRepository: failureRepository,
            sourceSignatureRepository: signatureRepository,
            downloadManifestRepository: manifestRepository
        )
        XCTAssertEqual(store.metadataAuditTrail(for: job.id).map(\.relativePath), [auditEntry.relativePath])
        XCTAssertEqual(store.syncFailureHistory(for: job.id).count, 1)

        let preparedReview = await store.resetPreview(for: job.id)
        let review = try XCTUnwrap(preparedReview)
        XCTAssertTrue(store.resetJob(review))
        while store.resettingJobs.contains(job.id) {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedFile.path))
        XCTAssertEqual(store.metadataAuditTrail(for: job.id), [])
        XCTAssertEqual(store.syncFailureHistory(for: job.id), [])
        let remainingSignatures = try await signatureRepository.signatures(
            jobID: job.id,
            sourceEndpoint: job.left
        )
        XCTAssertEqual(remainingSignatures, [:])
        XCTAssertFalse(try XCTUnwrap(store.jobs.first).isEnabled)
        XCTAssertFalse(try XCTUnwrap(store.jobs.first).startsOnAppLaunch)
        XCTAssertEqual(store.phases[job.id], .stopped)
        XCTAssertTrue(store.alertMessage?.contains("was reset") == true)
    }

    func testResetJobClearsOnlyManagedSyncedFiles() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let syncedRoot = fixture.right.appendingPathComponent("Synced Files", isDirectory: true)
        let processedRoot = fixture.right.appendingPathComponent("Processed Files", isDirectory: true)
        let syncedFiles = [
            syncedRoot.appendingPathComponent("incoming/JAD_0001.jpg"),
            syncedRoot.appendingPathComponent("incoming/JAD_0002.xmp"),
        ]
        let processedFile = processedRoot.appendingPathComponent("Jane/incoming/JAD_0001.jpg")
        let sourceFile = fixture.left.appendingPathComponent("incoming/JAD_0001.jpg")
        for url in syncedFiles + [processedFile, sourceFile] {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(url.lastPathComponent.utf8).write(to: url)
        }

        var job = try fixture.job(direction: .leftToRight)
        job.processedFilesLocation = .processedSubfolder
        let result = try await JobResetService().resetDownloads(for: job)

        XCTAssertEqual(result.deletedFiles, 2)
        XCTAssertEqual(result.downloadFolderPath, syncedRoot.path)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: syncedRoot.path),
            []
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: processedFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceFile.path))
    }

    func testResetPreservesRecoveryFilesAndHistoryUntilRecoveryIsResolved() async throws {
        for managed in [false, true] {
            for suffix in ["transaction", "trash"] {
                let fixture = try LocalFixture()
                defer { fixture.cleanUp() }
                var job = try fixture.job(direction: .leftToRight)
                if managed { job.processedFilesLocation = .processedSubfolder }
                let root = managed
                    ? fixture.right.appendingPathComponent("Synced Files", isDirectory: true)
                    : fixture.right
                let recovery = root.appendingPathComponent(
                    suffix == "transaction" ? ".aagedal-sync-\(UUID()).transaction"
                        : ".aagedal-sync-reset-\(UUID()).trash", isDirectory: true)
                try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
                let retained = recovery.appendingPathComponent("original-held-0")
                let downloaded = root.appendingPathComponent("photo.jpg")
                try Data("retained original".utf8).write(to: retained)
                try Data("published edit".utf8).write(to: downloaded)
                let manifest = DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("downloads.json"))
                try await manifest.record(relativePaths: ["photo.jpg"], jobID: job.id, destinationEndpoint: job.right)
                let service = JobResetService(downloadManifestRepository: manifest)
                for previewOnly in [true, false] {
                    do {
                        if previewOnly { _ = try await service.preview(for: job) }
                        else { _ = try await service.resetDownloads(for: job) }
                        XCTFail("Reset must preserve unresolved \(suffix) recovery, managed=\(managed)")
                    } catch {
                        XCTAssertTrue(error.localizedDescription.contains("recovery folder"))
                    }
                    XCTAssertEqual(try? Data(contentsOf: retained), Data("retained original".utf8))
                    XCTAssertEqual(try? Data(contentsOf: downloaded), Data("published edit".utf8))
                    let paths = try await manifest.relativePaths(jobID: job.id, destinationEndpoint: job.right)
                    XCTAssertEqual(paths, ["photo.jpg"])
                }
                // Resolving the recovery explicitly admits an ordinary reset again.
                try? FileManager.default.removeItem(at: recovery)
                let result = try await service.resetDownloads(for: job)
                XCTAssertEqual(result.deletedFiles, 1)
                XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
                let paths = try await manifest.relativePaths(jobID: job.id, destinationEndpoint: job.right)
                XCTAssertTrue(paths.isEmpty)
            }
        }
    }

    func testResetJobDeletesOnlyManifestOwnedFilesFromOrdinaryDestination() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let downloadedFile = fixture.right.appendingPathComponent("incoming/JAD_0001.jpg")
        let unrelatedFile = fixture.right.appendingPathComponent("notes.txt")
        for url in [downloadedFile, unrelatedFile] {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(url.lastPathComponent.utf8).write(to: url)
        }

        let job = try fixture.job(direction: .leftToRight)
        let manifest = DownloadManifestRepository(
            fileURL: fixture.root.appendingPathComponent("downloads.json")
        )
        try await manifest.record(
            relativePaths: ["incoming/JAD_0001.jpg"],
            jobID: job.id,
            destinationEndpoint: job.right
        )
        let service = JobResetService(downloadManifestRepository: manifest)
        let preview = try await service.preview(for: job)
        let result = try await service.resetDownloads(for: job)

        XCTAssertEqual(
            preview,
            JobResetPreview(
                filesToDelete: 1,
                downloadFolderPath: fixture.right.path,
                deletesWholeManagedFolder: false
            )
        )
        XCTAssertEqual(result.deletedFiles, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.right.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.left.path))
        let remainingManifestPaths = try await manifest.relativePaths(
            jobID: job.id,
            destinationEndpoint: job.right
        )
        XCTAssertEqual(remainingManifestPaths, [])
    }

    func testResetJobRejectsLegacyOrdinaryDestinationWithoutManifest() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let unrelatedFile = fixture.right.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelatedFile)

        let job = try fixture.job(direction: .leftToRight)
        do {
            _ = try await JobResetService().preview(for: job)
            XCTFail("An ordinary non-empty destination without a manifest must not be reset.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no ownership manifest"))
        }
        XCTAssertEqual(try Data(contentsOf: unrelatedFile), Data("keep".utf8))
    }

    func testSuccessfulLocalPublicationCreatesDurableResetManifest() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_MANIFEST.jpg"
        let sourceFile = fixture.left.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: sourceFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("published".utf8).write(to: sourceFile)

        let job = try fixture.job(direction: .leftToRight)
        let manifestURL = fixture.root.appendingPathComponent("downloads.json")
        let writer = DownloadManifestRepository(fileURL: manifestURL)
        let result = try await SyncEngine(downloadManifestRepository: writer).run(
            job: job,
            leftPassword: nil,
            rightPassword: nil
        )
        XCTAssertEqual(result.transferred, 1)

        let unrelatedFile = fixture.right.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelatedFile)
        let reader = DownloadManifestRepository(fileURL: manifestURL)
        let service = JobResetService(downloadManifestRepository: reader)
        let preview = try await service.preview(for: job)
        XCTAssertEqual(preview.filesToDelete, 1)
        _ = try await service.resetDownloads(for: job)

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.right.appendingPathComponent(relativePath).path
            )
        )
        XCTAssertEqual(try Data(contentsOf: unrelatedFile), Data("keep".utf8))
    }

    func testResetStagingFailureRestoresOwnedFilesAndKeepsManifest() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let paths = ["incoming/JAD_0001.jpg", "incoming/JAD_0002.jpg"]
        for path in paths {
            let url = fixture.right.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(path.utf8).write(to: url)
        }
        let job = try fixture.job(direction: .leftToRight)
        let manifest = DownloadManifestRepository(
            fileURL: fixture.root.appendingPathComponent("downloads.json")
        )
        try await manifest.record(
            relativePaths: paths,
            jobID: job.id,
            destinationEndpoint: job.right
        )
        let operations = JobResetFileOperations(
            createDirectory: { url, intermediate in
                try FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: intermediate
                )
            },
            moveItem: { source, destination in
                if source.lastPathComponent == "JAD_0002.jpg" {
                    throw NSError(domain: "ResetTest", code: 1)
                }
                try FileManager.default.moveItem(at: source, to: destination)
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )

        do {
            _ = try await JobResetService(
                downloadManifestRepository: manifest,
                fileOperations: operations
            ).resetDownloads(for: job)
            XCTFail("The injected staging failure should stop reset.")
        } catch {}

        for path in paths {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent(path).path)
            )
        }
        let retainedPaths = try await manifest.relativePaths(
            jobID: job.id,
            destinationEndpoint: job.right
        )
        XCTAssertEqual(retainedPaths, Set(paths))
    }

    func testResetFinalDeletionFailureLeavesRecoverableTreeAndKeepsManifest() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_RECOVER.jpg"
        let downloadedFile = fixture.right.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: downloadedFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("recover".utf8).write(to: downloadedFile)
        let job = try fixture.job(direction: .leftToRight)
        let manifest = DownloadManifestRepository(
            fileURL: fixture.root.appendingPathComponent("downloads.json")
        )
        try await manifest.record(
            relativePaths: [relativePath],
            jobID: job.id,
            destinationEndpoint: job.right
        )
        let operations = JobResetFileOperations(
            createDirectory: { url, intermediate in
                try FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: intermediate
                )
            },
            moveItem: { try FileManager.default.moveItem(at: $0, to: $1) },
            removeItem: { url in
                if url.lastPathComponent.hasPrefix(".aagedal-sync-reset-") {
                    throw NSError(domain: "ResetTest", code: 2)
                }
                try FileManager.default.removeItem(at: url)
            }
        )

        do {
            _ = try await JobResetService(
                downloadManifestRepository: manifest,
                fileOperations: operations
            ).resetDownloads(for: job)
            XCTFail("The injected final deletion failure should stop reset.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("hidden reset folder remains"))
        }

        let hiddenFolder = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: fixture.right,
                includingPropertiesForKeys: nil
            ).first { $0.lastPathComponent.hasPrefix(".aagedal-sync-reset-") }
        )
        XCTAssertEqual(
            try Data(contentsOf: hiddenFolder.appendingPathComponent(relativePath)),
            Data("recover".utf8)
        )
        let retainedPaths = try await manifest.relativePaths(
            jobID: job.id,
            destinationEndpoint: job.right
        )
        XCTAssertEqual(retainedPaths, [relativePath])
        do {
            _ = try await JobResetService(
                downloadManifestRepository: manifest
            ).preview(for: job)
            XCTFail("A retry must not clear history while the recovery tree remains.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("recovery folder"))
        }
    }

    func testResetJobRejectsOverlappingLocalSourceAndDestination() throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let nestedDestination = fixture.left.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDestination, withIntermediateDirectories: true)
        let retainedFile = nestedDestination.appendingPathComponent("keep.jpg")
        try Data("keep".utf8).write(to: retainedFile)
        var job = try fixture.job(direction: .leftToRight)
        job.right = try fixture.endpoint(for: nestedDestination)

        XCTAssertEqual(
            JobResetService.validationMessage(for: job),
            "Reset Job is unavailable because the local source and download folders overlap."
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedFile.path))
    }

    func testManagedStructureCreatesSiblingRootsAndSortsProcessedRawByPhotographer() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_2600.CR3"
        let source = fixture.left.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let rawData = Data("managed-structure-camera-data".utf8)
        try rawData.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let photographer = PhotographerProfile(
            name: "Jane/News: Desk",
            filenamePrefix: "JAD",
            creator: "Jane/News: Desk",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Managed assignment",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Managed RAW")
            )]
        )
        job.processedFilesLocation = .processedSubfolder
        job.sortsProcessedFilesByPhotographer = true

        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let secondResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(firstResult.processed, 1)
        XCTAssertEqual(secondResult, SyncResult(transferred: 0, deleted: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

        let syncedRoot = fixture.right.appendingPathComponent("Synced Files")
        let processedRoot = fixture.right
            .appendingPathComponent("Processed Files")
            .appendingPathComponent("Jane News Desk (JAD)")
        let syncedRaw = syncedRoot.appendingPathComponent(relativePath)
        let syncedSidecar = syncedRoot.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )
        let processedRaw = processedRoot.appendingPathComponent(relativePath)
        let processedSidecar = processedRoot.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )

        XCTAssertEqual(try Data(contentsOf: syncedRaw), rawData)
        XCTAssertEqual(try Data(contentsOf: processedRaw), rawData)
        XCTAssertEqual(try XMPSidecar.read(from: syncedSidecar).headline, "Managed RAW")
        XCTAssertEqual(try XMPSidecar.read(from: processedSidecar).headline, "Managed RAW")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.right.appendingPathComponent(relativePath).path
            )
        )
    }

    private func processedHandoffJob(_ fixture: LocalFixture, location: ProcessedFilesLocation) throws -> SyncJob {
        let source = fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original camera RAW".utf8).write(to: source)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        var sidecar = XMPData()
        sidecar.city = "Bergen"
        sidecar.description = "Original source caption"
        let sourceSidecar = source.deletingPathExtension().appendingPathExtension("xmp")
        try XMPSidecar.write(sidecar, to: sourceSidecar)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: sourceSidecar.path)
        let photographer = PhotographerProfile(name: "Jane", filenamePrefix: "JAD", creator: "Jane", copyrightNotice: "")
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(isEnabled: true, timestampPolicy: .sourceModification,
            photographers: [photographer], clips: [MetadataScheduleClip(photographerID: photographer.id,
                name: "Handoff", startsAt: date.addingTimeInterval(-60), endsAt: date.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Durable handoff"))])
        job.processedFilesLocation = location
        if location == .customFolder { job.processedFolder = try fixture.endpoint(for: fixture.processed) }
        return job
    }

    func testProcessedHandoffCancellationRollsBackPairAndAllowsRetry() async throws {
        for location in ProcessedFilesLocation.allCases {
            for boundary in ["prepared", "first", "commit"] {
                let fixture = try LocalFixture()
                defer { fixture.cleanUp() }
                let job = try processedHandoffJob(fixture, location: location)
                let sourceSidecar = fixture.left.appendingPathComponent("nested/JAD_HANDOFF.xmp")
                let originalSidecar = try Data(contentsOf: sourceSidecar)
                let root = location == .customFolder ? fixture.processed : fixture.right.appendingPathComponent("Processed Files")
                let customPath = job.processedFolder?.localPath
                let engine = SyncEngine(sessionFactory: { endpoint, _, managed in
                    let isProcessed: Bool
                    if case .processedFiles? = managed { isProcessed = true }
                    else { isProcessed = endpoint.localPath == customPath }
                    return try LocalEndpointSession(endpoint: endpoint, managedFolder: managed, matchingImportHook: { phase in
                        guard isProcessed else { return }
                        switch (boundary, phase) {
                        case ("prepared", .prepared), ("first", .published(0)), ("commit", .beforeCommit):
                            throw CancellationError()
                        default: break
                        }
                    })
                })
                do {
                    _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                    XCTFail("Processed publication must stop at \(boundary)")
                } catch { XCTAssertEqual(error.localizedDescription, CancellationError().localizedDescription) }
                XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3")), Data("original camera RAW".utf8))
                XCTAssertEqual(try Data(contentsOf: sourceSidecar), originalSidecar)
                for path in ["nested/JAD_HANDOFF.CR3", "nested/JAD_HANDOFF.xmp"] {
                    XCTAssertEqual(try fixture.left.appendingPathComponent(path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                                   Date(timeIntervalSince1970: 1_700_000_000))
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/JAD_HANDOFF.CR3").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/JAD_HANDOFF.xmp").path))
                XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains(where: LocalEndpointSession.isRecoveryArtifact))
                let retry = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
                XCTAssertEqual(retry.processed, 1)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: sourceSidecar.path))
                XCTAssertEqual(try XMPSidecar.read(from: root.appendingPathComponent("nested/JAD_HANDOFF.xmp")).headline, "Durable handoff")
            }
        }
    }

    func testProcessedHandoffPreservesConcurrentEditsAndBlocksRetryWithRecovery() async throws {
        for location in ProcessedFilesLocation.allCases {
            for replaceInode in [false, true] {
                let fixture = try LocalFixture()
                defer { fixture.cleanUp() }
                let job = try processedHandoffJob(fixture, location: location)
                let sourceSidecar = fixture.left.appendingPathComponent("nested/JAD_HANDOFF.xmp")
                let originalSidecar = try Data(contentsOf: sourceSidecar)
                let root = location == .customFolder ? fixture.processed : fixture.right.appendingPathComponent("Processed Files")
                let customPath = job.processedFolder?.localPath
                let output = root.appendingPathComponent("nested/JAD_HANDOFF.CR3")
                let edit = Data("concurrent operator edit".utf8)
                let engine = SyncEngine(sessionFactory: { endpoint, _, managed in
                    let isProcessed: Bool
                    if case .processedFiles? = managed { isProcessed = true }
                    else { isProcessed = endpoint.localPath == customPath }
                    return try LocalEndpointSession(endpoint: endpoint, managedFolder: managed, matchingImportHook: { phase in
                        if isProcessed, case .published(0) = phase {
                            try edit.write(to: output, options: replaceInode ? .atomic : [])
                            throw CancellationError()
                        }
                    })
                })
                do {
                    _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                    XCTFail("The edited partial group must retain recovery")
                } catch { XCTAssertTrue(error.localizedDescription.contains("Recover retained files")) }
                XCTAssertEqual(try Data(contentsOf: output), edit)
                let source = fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3")
                XCTAssertEqual(try Data(contentsOf: source), Data("original camera RAW".utf8))
                XCTAssertEqual(try Data(contentsOf: sourceSidecar), originalSidecar)
                let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first(where: { LocalEndpointSession.isRecoveryArtifact(named: $0.lastPathComponent) }))
                let manifest = try JSONDecoder().decode(LocalEndpointSession.MatchingRecoveryManifest.self,
                    from: Data(contentsOf: recovery.appendingPathComponent("recovery.json")))
                XCTAssertTrue(manifest.originals.isEmpty)
                XCTAssertEqual(Set(manifest.outputs.map(\.relativePath)), ["nested/JAD_HANDOFF.CR3", "nested/JAD_HANDOFF.xmp"])
                XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent(manifest.outputs[0].snapshotFilename)), Data("original camera RAW".utf8))
                let manifestBytes = try Data(contentsOf: recovery.appendingPathComponent("recovery.json"))
                for _ in 0..<2 {
                    do {
                        _ = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
                        XCTFail("Retained processed recovery must block admission")
                    } catch { XCTAssertTrue(error.localizedDescription.contains("recovery folder")) }
                    XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("recovery.json")), manifestBytes)
                }
                XCTAssertEqual(try Data(contentsOf: output), edit)
                XCTAssertEqual(try Data(contentsOf: source), Data("original camera RAW".utf8))
                XCTAssertEqual(try Data(contentsOf: sourceSidecar), originalSidecar)
            }
        }
    }

    func testProcessedHandoffRejectsLateSameSizeSourceSidecarEditAndPreservesItOnRetry() async throws {
        for location in ProcessedFilesLocation.allCases {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let job = try processedHandoffJob(fixture, location: location)
            let rawPath = "nested/JAD_HANDOFF.CR3"
            let sidecarPath = "nested/JAD_HANDOFF.xmp"
            let sourceRAW = fixture.left.appendingPathComponent(rawPath)
            let sourceSidecar = fixture.left.appendingPathComponent(sidecarPath)
            let rawBytes = try Data(contentsOf: sourceRAW)
            let originalSidecar = try Data(contentsOf: sourceSidecar)
            let changedSidecar = Data(try XCTUnwrap(String(data: originalSidecar, encoding: .utf8))
                .replacingOccurrences(of: "Original source caption", with: "Revised! source caption").utf8)
            XCTAssertNotEqual(changedSidecar, originalSidecar)
            XCTAssertEqual(changedSidecar.count, originalSidecar.count)
            let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
            let sourceInodes = try [sourceRAW, sourceSidecar].map {
                try XCTUnwrap(FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber)
            }
            let root = location == .customFolder ? fixture.processed : fixture.right.appendingPathComponent("Processed Files")
            let syncedRoot = job.usesManagedFolderStructure ? fixture.right.appendingPathComponent("Synced Files") : fixture.right
            let customPath = job.processedFolder?.localPath
            let signatures = SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.sqlite"))
            let manifest = DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("downloads.json"))
            let engine = SyncEngine(sourceSignatureRepository: signatures, downloadManifestRepository: manifest,
                sessionFactory: { endpoint, _, managed in
                    let isProcessed: Bool
                    if case .processedFiles? = managed { isProcessed = true }
                    else { isProcessed = endpoint.localPath == customPath }
                    return try LocalEndpointSession(endpoint: endpoint, managedFolder: managed, matchingImportHook: { phase in
                        if isProcessed, case .beforeCommit = phase {
                            // Both processed outputs are visible. Keep size, date
                            // and inode unchanged to exercise final byte validation.
                            try changedSidecar.write(to: sourceSidecar)
                            try FileManager.default.setAttributes([.modificationDate: sourceDate], ofItemAtPath: sourceSidecar.path)
                        }
                    })
                })
            do {
                _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                XCTFail("A changed original companion must prevent final source removal")
            } catch let failure as SyncRunFailure {
                XCTAssertEqual(failure.partialResult.processed, 0)
                XCTAssertTrue(failure.localizedDescription.contains("source changed"))
            }
            XCTAssertEqual(try Data(contentsOf: sourceRAW), rawBytes)
            XCTAssertEqual(try Data(contentsOf: sourceSidecar), changedSidecar)
            for (url, inode) in zip([sourceRAW, sourceSidecar], sourceInodes) {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, inode)
                XCTAssertEqual(attributes[.modificationDate] as? Date, sourceDate)
            }
            let published = [root.appendingPathComponent(rawPath), root.appendingPathComponent(sidecarPath)]
            let publishedBytes = try published.map { try Data(contentsOf: $0) }
            let publishedAttributes = try published.map { try FileManager.default.attributesOfItem(atPath: $0.path) }
            XCTAssertEqual(publishedBytes[0], rawBytes)
            XCTAssertEqual(try XMPSidecar.read(from: published[1]).description, "Original source caption")
            XCTAssertEqual(try XMPSidecar.read(from: published[1]).headline, "Durable handoff")
            XCTAssertEqual(try Data(contentsOf: syncedRoot.appendingPathComponent(rawPath)), rawBytes)
            XCTAssertEqual(try XMPSidecar.read(from: syncedRoot.appendingPathComponent(sidecarPath)).description, "Original source caption")

            let retry = SyncEngine(sourceSignatureRepository: signatures, downloadManifestRepository: manifest)
            for _ in 0..<2 {
                do {
                    _ = try await retry.run(job: job, leftPassword: nil, rightPassword: nil)
                    XCTFail("A stale processed companion must not authorize removal of an edited source")
                } catch let failure as SyncRunFailure {
                    XCTAssertEqual(failure.partialResult.processed, 0)
                    XCTAssertTrue(failure.localizedDescription.contains("processed folder already contains"))
                }
                XCTAssertEqual(try Data(contentsOf: sourceRAW), rawBytes)
                XCTAssertEqual(try Data(contentsOf: sourceSidecar), changedSidecar)
                for (url, inode) in zip([sourceRAW, sourceSidecar], sourceInodes) {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, inode)
                    XCTAssertEqual(attributes[.modificationDate] as? Date, sourceDate)
                }
                for (index, url) in published.enumerated() {
                    XCTAssertEqual(try Data(contentsOf: url), publishedBytes[index])
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, publishedAttributes[index][.systemFileNumber] as? NSNumber)
                    XCTAssertEqual(attributes[.modificationDate] as? Date, publishedAttributes[index][.modificationDate] as? Date)
                }
            }
        }
    }

    func testProcessedHandoffLateSidecarCollisionPreservesCompetingFileAndSources() async throws {
        for location in ProcessedFilesLocation.allCases {
            let fixture = try LocalFixture()
            defer { fixture.cleanUp() }
            let job = try processedHandoffJob(fixture, location: location)
            let root = location == .customFolder ? fixture.processed : fixture.right.appendingPathComponent("Processed Files")
            let customPath = job.processedFolder?.localPath
            let collision = root.appendingPathComponent("nested/JAD_HANDOFF.xmp")
            let competingBytes = Data("another operator's sidecar".utf8)
            let sourceSidecar = fixture.left.appendingPathComponent("nested/JAD_HANDOFF.xmp")
            let originalSidecar = try Data(contentsOf: sourceSidecar)
            let engine = SyncEngine(sessionFactory: { endpoint, _, managed in
                let isProcessed: Bool
                if case .processedFiles? = managed { isProcessed = true }
                else { isProcessed = endpoint.localPath == customPath }
                return try LocalEndpointSession(endpoint: endpoint, managedFolder: managed, matchingImportHook: { phase in
                    if isProcessed, case .published(0) = phase { try competingBytes.write(to: collision) }
                })
            })
            do {
                _ = try await engine.run(job: job, leftPassword: nil, rightPassword: nil)
                XCTFail("A late processed sidecar collision must stop source removal")
            } catch { XCTAssertTrue(error.localizedDescription.contains("appeared")) }
            XCTAssertEqual(try Data(contentsOf: collision), competingBytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/JAD_HANDOFF.CR3").path))
            XCTAssertEqual(try Data(contentsOf: sourceSidecar), originalSidecar)
            XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3")), Data("original camera RAW".utf8))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains(where: LocalEndpointSession.isRecoveryArtifact))
            do {
                _ = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
                XCTFail("A partial competing processed group must not authorize source removal")
            } catch { XCTAssertTrue(error.localizedDescription.contains("processed folder already contains")) }
            XCTAssertEqual(try Data(contentsOf: collision), competingBytes)
            XCTAssertEqual(try Data(contentsOf: sourceSidecar), originalSidecar)
            XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent("nested/JAD_HANDOFF.CR3")), Data("original camera RAW".utf8))
        }
    }

    func testIdenticalProcessedCopiesLetRetryFinishRemovingSource() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_RETRY.CR3"
        let source = fixture.left.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let rawData = Data("retry-after-source-delete-failure".utf8)
        try rawData.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Retry assignment",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Retry safely")
            )]
        )
        job.processedFilesLocation = .processedSubfolder
        job.sortsProcessedFilesByPhotographer = true

        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        XCTAssertEqual(firstResult.processed, 1)

        let processedRoot = fixture.right
            .appendingPathComponent("Processed Files")
            .appendingPathComponent("Jane Doe (JAD)")
        let processedRaw = processedRoot.appendingPathComponent(relativePath)
        let processedSidecar = processedRoot.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )
        let archivedRawData = try Data(contentsOf: processedRaw)
        let archivedSidecarData = try Data(contentsOf: processedSidecar)

        // Simulate an interrupted final cleanup: the processed outputs were
        // published, but the source file is still present for the next pass.
        try rawData.write(to: source)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let retryResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(retryResult.processed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: processedRaw), archivedRawData)
        XCTAssertEqual(try Data(contentsOf: processedSidecar), archivedSidecarData)
    }

    func testSortedProcessedFoldersDisambiguateCollidingReadableNamesAndInitials() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let first = PhotographerProfile(
            name: "Alex/Smith",
            filenamePrefix: "ABCDEFGHIJKL1",
            creator: "Alex/Smith",
            copyrightNotice: ""
        )
        let second = PhotographerProfile(
            name: "Alex:Smith",
            filenamePrefix: "ABCDEFGHIJKL2",
            creator: "Alex:Smith",
            copyrightNotice: ""
        )
        let sourceFiles = [
            (photographer: first, relativePath: "incoming/ABCDEFGHIJKL1_ONE.CR3"),
            (photographer: second, relativePath: "incoming/ABCDEFGHIJKL2_TWO.CR3"),
        ]
        for sourceFile in sourceFiles {
            let source = fixture.left.appendingPathComponent(sourceFile.relativePath)
            try FileManager.default.createDirectory(
                at: source.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(sourceFile.relativePath.utf8).write(to: source)
            try FileManager.default.setAttributes(
                [.modificationDate: timestamp],
                ofItemAtPath: source.path
            )
        }

        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [first, second],
            clips: [first, second].map { photographer in
                MetadataScheduleClip(
                    photographerID: photographer.id,
                    name: "Assignment",
                    startsAt: timestamp.addingTimeInterval(-60),
                    endsAt: timestamp.addingTimeInterval(60),
                    fields: ScheduledMetadataFields(headline: "Sorted")
                )
            }
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)
        job.sortsProcessedFilesByPhotographer = true

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result.processed, 2)
        let processedRoot = fixture.processed
        for sourceFile in sourceFiles {
            let shortIdentifier = String(sourceFile.photographer.id.uuidString.prefix(8)).lowercased()
            let folder = "Alex Smith (ABCDEFGHIJKL) [\(shortIdentifier)]"
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: processedRoot
                        .appendingPathComponent(folder)
                        .appendingPathComponent(sourceFile.relativePath)
                        .path
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.left.appendingPathComponent(sourceFile.relativePath).path
                )
            )
        }
    }

    func testManagedStructureReprocessingScansOnlySyncedFiles() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "JAD_REPROCESS.CR3"
        let syncedRoot = fixture.right.appendingPathComponent("Synced Files")
        let processedRoot = fixture.right.appendingPathComponent("Processed Files")
        try FileManager.default.createDirectory(at: syncedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: processedRoot, withIntermediateDirectories: true)
        let syncedRaw = syncedRoot.appendingPathComponent(relativePath)
        let processedRaw = processedRoot.appendingPathComponent(relativePath)
        try Data("synced-raw".utf8).write(to: syncedRaw)
        try Data("processed-raw".utf8).write(to: processedRaw)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: syncedRaw.path)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: processedRaw.path)

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Reprocess managed download",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Synced only")
            )]
        )
        job.processedFilesLocation = .processedSubfolder

        let result = try await SyncEngine().reprocessExistingLocalFiles(job: job)

        XCTAssertEqual(result.scanned, 1)
        XCTAssertEqual(result.applied, 1)
        XCTAssertEqual(
            try XMPSidecar.read(
                from: syncedRoot.appendingPathComponent(
                    MetadataWriter.sidecarRelativePath(for: relativePath)
                )
            ).headline,
            "Synced only"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: processedRoot.appendingPathComponent(
                    MetadataWriter.sidecarRelativePath(for: relativePath)
                ).path
            )
        )
    }

    func testSuccessfulMetadataWriteMovesTaggedFileToPerJobProcessedFolder() async throws {
        for preserveDates in [true, false] {
            try await checkProcessedJPEGModificationDate(preserveDates: preserveDates)
        }
    }

    private func checkProcessedJPEGModificationDate(preserveDates: Bool) async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("incoming/JAD_0001.jpg")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: "© Example News"
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .overwrite,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Processed assignment",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Ready for desk")
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)
        job.preserveModificationDates = preserveDates

        let downloadStart = Date()
        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let downloadEnd = Date()
        let secondResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(firstResult.processed, 1)
        XCTAssertEqual(firstResult.metadataReport.applied, 1)
        XCTAssertEqual(secondResult, SyncResult(transferred: 0, deleted: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        let relativePath = "incoming/JAD_0001.jpg"
        let destination = fixture.right.appendingPathComponent(relativePath)
        let processed = fixture.processed.appendingPathComponent(relativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: processed.path))
        XCTAssertEqual(try ImageMetadata.read(from: destination).iptc.headline, "Ready for desk")
        XCTAssertEqual(try ImageMetadata.read(from: processed).iptc.headline, "Ready for desk")
        for url in [destination, processed] {
            try checkModificationDate(
                at: url, sourceDate: timestamp, preserveDates: preserveDates,
                downloadStart: downloadStart, downloadEnd: downloadEnd
            )
        }
    }

    func testMetadataSkipLeavesSourceOutsideProcessedFolder() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("JAD_UNSCHEDULED.jpg")
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Different day",
                startsAt: timestamp.addingTimeInterval(3_600),
                endsAt: timestamp.addingTimeInterval(7_200)
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result.processed, 0)
        XCTAssertEqual(result.metadataReport.skipped, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.processed.appendingPathComponent(source.lastPathComponent).path
            )
        )
    }

    func testSuccessfulRawMetadataMovesRawAndGeneratedSidecarToProcessedFolder() async throws {
        for preserveDates in [true, false] {
            try await checkProcessedRAWModificationDates(preserveDates: preserveDates)
        }
    }

    private func checkProcessedRAWModificationDates(preserveDates: Bool) async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_0002.CR3"
        let source = fixture.left.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let rawData = Data("untouched-camera-data".utf8)
        try rawData.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "RAW assignment",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Processed RAW")
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)
        job.preserveModificationDates = preserveDates

        let downloadStart = Date()
        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let downloadEnd = Date()

        XCTAssertEqual(result.processed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        let processedRaw = fixture.processed.appendingPathComponent(relativePath)
        let processedSidecar = fixture.processed.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )
        XCTAssertEqual(try Data(contentsOf: processedRaw), rawData)
        XCTAssertEqual(try XMPSidecar.read(from: processedSidecar).headline, "Processed RAW")
        XCTAssertEqual(
            try XMPSidecar.read(
                from: fixture.right.appendingPathComponent(
                    MetadataWriter.sidecarRelativePath(for: relativePath)
                )
            ).headline,
            "Processed RAW"
        )
        for url in [
            processedRaw, processedSidecar,
            fixture.right.appendingPathComponent(relativePath),
            fixture.right.appendingPathComponent(MetadataWriter.sidecarRelativePath(for: relativePath)),
        ] {
            try checkModificationDate(
                at: url, sourceDate: timestamp, preserveDates: preserveDates,
                downloadStart: downloadStart, downloadEnd: downloadEnd
            )
        }
    }

    private func checkModificationDate(
        at url: URL, sourceDate: Date, preserveDates: Bool,
        downloadStart: Date, downloadEnd: Date,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let date = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date,
            file: file, line: line
        )
        if preserveDates {
            XCTAssertEqual(date.timeIntervalSince1970, sourceDate.timeIntervalSince1970,
                           accuracy: 0.001, url.path, file: file, line: line)
        } else {
            XCTAssertGreaterThanOrEqual(date, downloadStart.addingTimeInterval(-0.001), url.path, file: file, line: line)
            XCTAssertLessThanOrEqual(date, downloadEnd.addingTimeInterval(0.001), url.path, file: file, line: line)
        }
    }

    func testProcessedSidecarCollisionDoesNotLeavePartialRawCopy() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "incoming/JAD_PARTIAL.CR3"
        let source = fixture.left.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("source-raw".utf8).write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let processedRaw = fixture.processed.appendingPathComponent(relativePath)
        let processedSidecar = fixture.processed.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )
        try FileManager.default.createDirectory(
            at: processedSidecar.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let existingSidecarData = Data("existing-sidecar".utf8)
        try existingSidecarData.write(to: processedSidecar)

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Partial pair collision",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "New metadata")
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)

        do {
            _ = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
            XCTFail("A processed sidecar collision should fail safely")
        } catch let failure as SyncRunFailure {
            XCTAssertTrue(failure.localizedDescription.contains("already contains a file"))
            XCTAssertEqual(failure.partialResult.transferred, 1)
            XCTAssertEqual(failure.partialResult.processed, 0)
            XCTAssertEqual(failure.partialResult.metadataReport.applied, 1)
        } catch {
            XCTFail("Expected a partial sync failure, got \(error)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: processedRaw.path))
        XCTAssertEqual(try Data(contentsOf: processedSidecar), existingSidecarData)
    }

    func testRawFilesWithSameStemAreRejectedBeforeAnyOutputIsWritten() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePaths = ["incoming/JAD_0099.CR3", "incoming/JAD_0099.DNG"]
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        for relativePath in relativePaths {
            let source = fixture.left.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: source.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(relativePath.utf8).write(to: source)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        }

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Conflicting RAW sidecars",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Must not overwrite")
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)

        do {
            _ = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
            XCTFail("RAW files that generate the same sidecar should be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("would both write"))
        }

        for relativePath in relativePaths {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: fixture.left.appendingPathComponent(relativePath).path
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.right.appendingPathComponent(relativePath).path
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.processed.appendingPathComponent(relativePath).path
                )
            )
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.right.appendingPathComponent("incoming/JAD_0099.xmp").path
            )
        )
    }

    func testProcessedFolderCollisionNeverOverwritesOrRemovesSource() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let filename = "JAD_COLLISION.jpg"
        let source = fixture.left.appendingPathComponent(filename)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)
        let existingProcessedData = Data("keep existing processed file".utf8)
        let processed = fixture.processed.appendingPathComponent(filename)
        try existingProcessedData.write(to: processed)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Collision assignment",
                startsAt: timestamp.addingTimeInterval(-60),
                endsAt: timestamp.addingTimeInterval(60),
                fields: ScheduledMetadataFields(headline: "Do not archive over existing")
            )]
        )
        job.processedFolder = try fixture.endpoint(for: fixture.processed)

        do {
            _ = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
            XCTFail("A processed-folder filename collision should fail safely")
        } catch let failure as SyncRunFailure {
            XCTAssertTrue(failure.localizedDescription.contains("already contains a file"))
            XCTAssertEqual(failure.partialResult.transferred, 1)
            XCTAssertEqual(failure.partialResult.processed, 0)
            XCTAssertEqual(failure.partialResult.metadataReport.applied, 1)
        } catch {
            XCTFail("Expected a partial sync failure, got \(error)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: processed), existingProcessedData)
    }

    func testOneWaySyncAppliesScheduledMetadataAndDoesNotRepeatTransfer() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("JAD_0001.jpg")
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: "© Example News"
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Political conference",
            startsAt: timestamp.addingTimeInterval(-3_600),
            endsAt: timestamp.addingTimeInterval(3_600),
            fields: ScheduledMetadataFields(
                headline: "Political conference",
                description: "Delegates gather in Oslo.",
                keywords: ["politics", "Oslo"]
            )
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .overwrite,
            photographers: [photographer],
            clips: [clip]
        )

        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let secondResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(firstResult.transferred, 1)
        XCTAssertEqual(firstResult.deleted, 0)
        XCTAssertEqual(firstResult.metadataReport.applied, 1)
        XCTAssertEqual(firstResult.metadataReport.skipped, 0)
        XCTAssertEqual(firstResult.metadataReport.failed, 0)
        XCTAssertEqual(firstResult.metadataReport.entries.first?.photographerName, "Jane Doe")
        XCTAssertEqual(firstResult.metadataReport.entries.first?.clipName, "Political conference")
        XCTAssertEqual(secondResult, SyncResult(transferred: 0, deleted: 0))

        let destination = fixture.right.appendingPathComponent("JAD_0001.jpg")
        let metadata = try ImageMetadata.read(from: destination)
        XCTAssertEqual(metadata.iptc.headline, "Political conference")
        XCTAssertEqual(metadata.iptc.caption, "Delegates gather in Oslo.")
        XCTAssertEqual(metadata.iptc.byline, "Jane Doe")
        XCTAssertEqual(metadata.iptc.copyright, "© Example News")
        XCTAssertEqual(metadata.iptc.keywords, ["politics", "Oslo"])
    }

    func testMetadataWriterCanFillEmptyFieldsOrAlwaysOverwrite() throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let fillURL = fixture.left.appendingPathComponent("JAD_FILL.jpg")
        let overwriteURL = fixture.left.appendingPathComponent("JAD_OVERWRITE.jpg")
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        var original = try ImageMetadata.read(from: jpeg)
        try original.iptc.setValue("Existing headline", for: .headline)
        try original.iptc.setValues(["existing"], for: .keywords)
        let originalData = try original.writeToData()
        try originalData.write(to: fillURL)
        try originalData.write(to: overwriteURL)

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Programmed creator",
            copyrightNotice: "Programmed copyright"
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Policy test",
            startsAt: timestamp.addingTimeInterval(-60),
            endsAt: timestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(
                headline: "Programmed headline",
                description: "Programmed description",
                keywords: ["programmed"]
            )
        )

        let fillAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .fillEmpty,
            photographers: [photographer],
            clips: [clip]
        )
        let overwriteAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .overwrite,
            photographers: [photographer],
            clips: [clip]
        )
        let fillAssignment = try XCTUnwrap(fillAutomation.assignment(for: fillURL.lastPathComponent, scheduledAt: timestamp))
        let overwriteAssignment = try XCTUnwrap(overwriteAutomation.assignment(for: overwriteURL.lastPathComponent, scheduledAt: timestamp))

        try MetadataWriter.apply(fillAssignment, to: fillURL)
        try MetadataWriter.apply(overwriteAssignment, to: overwriteURL)

        let filled = try ImageMetadata.read(from: fillURL)
        XCTAssertEqual(filled.iptc.headline, "Existing headline")
        XCTAssertEqual(filled.iptc.keywords, ["existing"])
        XCTAssertEqual(filled.iptc.caption, "Programmed description")
        XCTAssertEqual(filled.iptc.byline, "Programmed creator")
        XCTAssertEqual(filled.iptc.copyright, "Programmed copyright")

        let overwritten = try ImageMetadata.read(from: overwriteURL)
        XCTAssertEqual(overwritten.iptc.headline, "Programmed headline")
        XCTAssertEqual(overwritten.iptc.keywords, ["programmed"])
    }

    func testOneWaySyncCanScheduleMetadataByLocalArrivalTime() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("JAD_ARRIVAL.jpg")
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
            ofItemAtPath: source.path
        )

        let now = Date()
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Arrival window",
            startsAt: now.addingTimeInterval(-60),
            endsAt: now.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "Arrived now")
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .localArrival,
            photographers: [photographer],
            clips: [clip]
        )

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result.transferred, 1)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.metadataReport.applied, 1)
        XCTAssertEqual(result.metadataReport.entries.first?.timestampPolicy, .localArrival)
        let destination = fixture.right.appendingPathComponent("JAD_ARRIVAL.jpg")
        let metadata = try ImageMetadata.read(from: destination)
        XCTAssertEqual(metadata.iptc.headline, "Arrived now")
    }

    func testOneWaySyncCanScheduleMetadataByExifCaptureTime() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("JAD_CAPTURE.jpg")
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: source)

        let captureValue = "2026:08:29 14:30:45"
        var sourceMetadata = try ImageMetadata.read(from: source)
        var exif = ExifData(byteOrder: .bigEndian)
        let captureData = Data((captureValue + "\0").utf8)
        exif.exifIFD = IFD(entries: [
            IFDEntry(
                tag: ExifTag.dateTimeOriginal,
                type: .ascii,
                count: UInt32(captureData.count),
                valueData: captureData
            ),
        ])
        sourceMetadata.exif = exif
        try sourceMetadata.write(to: source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
            ofItemAtPath: source.path
        )
        let captureDate = try XCTUnwrap(MetadataWriter.captureDate(from: source))

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Capture window",
            startsAt: captureDate.addingTimeInterval(-60),
            endsAt: captureDate.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "Captured then")
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .cameraCapture,
            photographers: [photographer],
            clips: [clip]
        )

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result.transferred, 1)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.metadataReport.applied, 1)
        XCTAssertEqual(result.metadataReport.entries.first?.timestampPolicy, .cameraCapture)
        let destination = fixture.right.appendingPathComponent("JAD_CAPTURE.jpg")
        let metadata = try ImageMetadata.read(from: destination)
        XCTAssertEqual(metadata.iptc.headline, "Captured then")
    }

    func testOneWaySyncCopiesDataAndModificationDate() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("selects/NEWS_001.CR3")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("camera-data".utf8).write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)

        let result = try await SyncEngine().run(job: fixture.job(direction: .leftToRight), leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 1, deleted: 0))
        let destination = fixture.right.appendingPathComponent("selects/NEWS_001.CR3")
        XCTAssertEqual(try Data(contentsOf: destination), Data("camera-data".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, timestamp.timeIntervalSince1970, accuracy: 1)
    }

    func testOneWaySyncWritesXMPCompanionsForDNGAndCR3WithoutChangingRawData() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let sourceFiles = [
            fixture.left.appendingPathComponent("selects/JAD_0001.DNG"),
            fixture.left.appendingPathComponent("selects/JAD_0002.CR3"),
        ]
        for (index, source) in sourceFiles.enumerated() {
            try FileManager.default.createDirectory(
                at: source.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("untouched-camera-data-\(index)".utf8).write(to: source)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        }
        var existingXMP = XMPData()
        existingXMP.city = "Bergen"
        try XMPSidecar.write(
            existingXMP,
            to: sourceFiles[0].deletingPathExtension().appendingPathExtension("xmp")
        )

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: "© Example News"
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Political conference",
            startsAt: timestamp.addingTimeInterval(-60),
            endsAt: timestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(
                headline: "Political conference",
                description: "Delegates gather in Oslo.",
                keywords: ["politics", "Oslo"]
            )
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .overwrite,
            photographers: [photographer],
            clips: [clip]
        )

        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let secondResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(firstResult.transferred, 2)
        XCTAssertEqual(firstResult.deleted, 0)
        XCTAssertEqual(firstResult.metadataReport.applied, 2)
        XCTAssertEqual(firstResult.metadataReport.failed, 0)
        XCTAssertEqual(secondResult, SyncResult(transferred: 0, deleted: 0))
        for source in sourceFiles {
            let relativePath = "selects/\(source.lastPathComponent)"
            let destination = fixture.right.appendingPathComponent(relativePath)
            XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: source))

            let sidecar = fixture.right.appendingPathComponent(
                MetadataWriter.sidecarRelativePath(for: relativePath)
            )
            let xmp = try XMPSidecar.read(from: sidecar)
            XCTAssertEqual(xmp.headline, "Political conference")
            XCTAssertEqual(xmp.description, "Delegates gather in Oslo.")
            XCTAssertEqual(xmp.subject, ["politics", "Oslo"])
            XCTAssertEqual(xmp.creator, ["Jane Doe"])
            XCTAssertEqual(xmp.rights, "© Example News")
            if source == sourceFiles[0] {
                XCTAssertEqual(xmp.city, "Bergen")
            }

            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            XCTAssertEqual(
                (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                timestamp.timeIntervalSince1970,
                accuracy: 1
            )
        }
    }

    func testAllFilesFilterTreatsExistingXMPAsRawCompanion() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let relativePath = "selects/JAD_COMPANION.CR3"
        let source = fixture.left.appendingPathComponent(relativePath)
        let sourceSidecar = fixture.left.appendingPathComponent(
            MetadataWriter.sidecarRelativePath(for: relativePath)
        )
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let rawData = Data("raw-with-existing-companion".utf8)
        try rawData.write(to: source)
        var existingXMP = XMPData()
        existingXMP.city = "Bergen"
        try XMPSidecar.write(existingXMP, to: sourceSidecar)

        var job = try fixture.job(direction: .leftToRight)
        job.filter = FileFilter(preset: .all)

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 1, deleted: 0))
        XCTAssertEqual(
            try Data(contentsOf: fixture.right.appendingPathComponent(relativePath)),
            rawData
        )
        XCTAssertEqual(
            try XMPSidecar.read(
                from: fixture.right.appendingPathComponent(
                    MetadataWriter.sidecarRelativePath(for: relativePath)
                )
            ).city,
            "Bergen"
        )
    }

    func testEveryCameraRawFilterExtensionUsesXMPSidecars() throws {
        let rawExtensions = try XCTUnwrap(FilterPreset.raw.extensions)

        for fileExtension in rawExtensions {
            let relativePath = "incoming/JAD_0001.\(fileExtension.uppercased())"
            XCTAssertTrue(
                MetadataWriter.usesXMPSidecar(for: relativePath),
                "Expected .\(fileExtension) to use an XMP sidecar"
            )
            XCTAssertEqual(
                MetadataWriter.sidecarRelativePath(for: relativePath),
                "incoming/JAD_0001.xmp"
            )
        }
        XCTAssertFalse(MetadataWriter.usesXMPSidecar(for: "incoming/JAD_0001.jpg"))
    }

    func testReprocessExistingLocalJPEGAppliesMetadataAndPreservesModificationDate() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let destination = fixture.right.appendingPathComponent("archive/JAD_EXISTING.jpg")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else {
            return XCTFail("Could not create the JPEG fixture")
        }
        try jpeg.write(to: destination)
        let source = fixture.left.appendingPathComponent("archive/JAD_EXISTING.jpg")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try jpeg.write(to: source)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let shiftedDestinationTimestamp = timestamp.addingTimeInterval(-2 * 3_600)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: source.path)
        try FileManager.default.setAttributes(
            [.modificationDate: shiftedDestinationTimestamp],
            ofItemAtPath: destination.path
        )

        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: "© Example News"
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Archive assignment",
            startsAt: timestamp.addingTimeInterval(-60),
            endsAt: timestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(
                headline: "Reprocessed headline",
                description: "Existing local file.",
                keywords: ["archive"]
            )
        )
        var job = try fixture.job(direction: .leftToRight)
        job.filter.recentHours = 1
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            existingFieldPolicy: .overwrite,
            photographers: [photographer],
            clips: [clip]
        )

        // The source time recorded at download wins over the shifted local date;
        // reprocessing does not list the source.
        let signatures = SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.json"))
        try await signatures.record(
            SyncFile(relativePath: "archive/JAD_EXISTING.jpg", size: Int64(jpeg.count), modifiedAt: timestamp),
            jobID: job.id, sourceEndpoint: job.left)
        let result = try await SyncEngine(sourceSignatureRepository: signatures).reprocessExistingLocalFiles(job: job)

        XCTAssertEqual(result.scanned, 1)
        XCTAssertEqual(result.applied, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.metadataReport.applied, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let metadata = try ImageMetadata.read(from: destination)
        XCTAssertEqual(metadata.iptc.headline, "Reprocessed headline")
        XCTAssertEqual(metadata.iptc.caption, "Existing local file.")
        XCTAssertEqual(metadata.iptc.keywords, ["archive"])
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(
            (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
            shiftedDestinationTimestamp.timeIntervalSince1970,
            accuracy: 1
        )

        let latestOutcomes = Dictionary(uniqueKeysWithValues: result.metadataReport.entries.map {
            ($0.relativePath, $0)
        })
        let secondResult = try await SyncEngine(sourceSignatureRepository: signatures).reprocessExistingLocalFiles(
            job: job,
            filter: .staleOrIncomplete,
            latestOutcomes: latestOutcomes
        )
        XCTAssertEqual(secondResult.scanned, 1)
        XCTAssertEqual(secondResult.applied, 0)
        XCTAssertEqual(secondResult.skipped, 1)
        XCTAssertEqual(secondResult.failed, 0)
        XCTAssertEqual(secondResult.conflicts, [])
        XCTAssertNotNil(secondResult.metadataReport.entries.first?.processingFingerprint)
    }

    func testReprocessExistingRawCreatesSidecarWithoutRewritingRaw() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let destination = fixture.right.appendingPathComponent("JAD_EXISTING.CR3")
        let original = Data("existing-camera-data".utf8)
        try original.write(to: destination)
        var existingXMP = XMPData()
        existingXMP.description = "Existing description"
        try XMPSidecar.write(
            existingXMP,
            to: destination.deletingPathExtension().appendingPathExtension("xmp")
        )
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: destination.path)
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "RAW assignment",
            startsAt: timestamp.addingTimeInterval(-60),
            endsAt: timestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "RAW headline")
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            photographers: [photographer],
            clips: [clip]
        )

        let result = try await SyncEngine().reprocessExistingLocalFiles(job: job)

        XCTAssertEqual(result.scanned, 1)
        XCTAssertEqual(result.applied, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.metadataReport.applied, 1)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        let xmp = try XMPSidecar.read(from: fixture.right.appendingPathComponent("JAD_EXISTING.xmp"))
        XCTAssertEqual(xmp.headline, "RAW headline")
        XCTAssertEqual(xmp.description, "Existing description")
        XCTAssertEqual(xmp.creator, ["Jane Doe"])
    }

    func testReprocessCanTargetOnePhotographerOrOneClip() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let firstTimestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let secondTimestamp = firstTimestamp.addingTimeInterval(3_600)
        let files: [(name: String, timestamp: Date)] = [
            ("JAD_FIRST.CR3", firstTimestamp),
            ("JAD_SECOND.CR3", secondTimestamp),
            ("SAM_FIRST.CR3", firstTimestamp)
        ]
        for file in files {
            let url = fixture.right.appendingPathComponent(file.name)
            try Data("camera-data-\(file.name)".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: file.timestamp],
                ofItemAtPath: url.path
            )
        }

        let jane = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "Jane Doe",
            copyrightNotice: ""
        )
        let sam = PhotographerProfile(
            name: "Sam Example",
            filenamePrefix: "SAM",
            creator: "Sam Example",
            copyrightNotice: ""
        )
        let janeFirstClip = MetadataScheduleClip(
            photographerID: jane.id,
            name: "Jane first assignment",
            startsAt: firstTimestamp.addingTimeInterval(-60),
            endsAt: firstTimestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "Jane first")
        )
        let janeSecondClip = MetadataScheduleClip(
            photographerID: jane.id,
            name: "Jane second assignment",
            startsAt: secondTimestamp.addingTimeInterval(-60),
            endsAt: secondTimestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "Jane second")
        )
        let samClip = MetadataScheduleClip(
            photographerID: sam.id,
            name: "Sam assignment",
            startsAt: firstTimestamp.addingTimeInterval(-60),
            endsAt: firstTimestamp.addingTimeInterval(60),
            fields: ScheduledMetadataFields(headline: "Sam first")
        )
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .sourceModification,
            photographers: [jane, sam],
            clips: [janeFirstClip, janeSecondClip, samClip]
        )

        let photographerResult = try await SyncEngine().reprocessExistingLocalFiles(
            job: job,
            scope: .photographer(sam.id)
        )

        XCTAssertEqual(photographerResult.scanned, 1)
        XCTAssertEqual(photographerResult.applied, 1)
        XCTAssertEqual(
            try XMPSidecar.read(from: fixture.right.appendingPathComponent("SAM_FIRST.xmp")).headline,
            "Sam first"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("JAD_FIRST.xmp").path))

        let clipResult = try await SyncEngine().reprocessExistingLocalFiles(
            job: job,
            scope: .clip(janeFirstClip.id)
        )

        XCTAssertEqual(clipResult.scanned, 1)
        XCTAssertEqual(clipResult.applied, 1)
        XCTAssertEqual(
            try XMPSidecar.read(from: fixture.right.appendingPathComponent("JAD_FIRST.xmp")).headline,
            "Jane first"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("JAD_SECOND.xmp").path))
    }

    func testReprocessRejectsLocalArrivalPolicy() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let photographer = PhotographerProfile(
            name: "Jane Doe",
            filenamePrefix: "JAD",
            creator: "",
            copyrightNotice: ""
        )
        let now = Date()
        var job = try fixture.job(direction: .leftToRight)
        job.metadataAutomation = MetadataAutomation(
            isEnabled: true,
            timestampPolicy: .localArrival,
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Arrival",
                startsAt: now.addingTimeInterval(-60),
                endsAt: now.addingTimeInterval(60)
            )]
        )

        do {
            _ = try await SyncEngine().reprocessExistingLocalFiles(job: job)
            XCTFail("Local-arrival reprocessing should be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("arrival times were not recorded"))
        }
    }

    func testOneWaySyncDoesNotTransferAnUnchangedFileAgain() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("NEWS_001.jpg")
        try Data("camera-data".utf8).write(to: source)
        let job = try fixture.job(direction: .leftToRight)

        let firstResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let secondResult = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(firstResult, SyncResult(transferred: 1, deleted: 0))
        XCTAssertEqual(secondResult, SyncResult(transferred: 0, deleted: 0))
    }

    func testOneWayIntegrityModeRepairsEqualMetadataContentMismatch() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("NEWS_001.jpg")
        let destination = fixture.right.appendingPathComponent("NEWS_001.jpg")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("source-data".utf8).write(to: source)
        try Data("broken-data".utf8).write(to: destination)
        for url in [source, destination] {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }
        var job = try fixture.job(direction: .leftToRight)
        job.verifiesMatchingFileContents = true

        let repair = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)
        let unchanged = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(repair, SyncResult(transferred: 1, deleted: 0))
        XCTAssertEqual(try Data(contentsOf: destination), Data("source-data".utf8))
        XCTAssertEqual(unchanged, SyncResult(transferred: 0, deleted: 0))
    }

    func testEqualMetadataContentMismatchIsIgnoredWithoutIntegrityMode() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("NEWS_001.jpg")
        let destination = fixture.right.appendingPathComponent("NEWS_001.jpg")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("source-data".utf8).write(to: source)
        try Data("broken-data".utf8).write(to: destination)
        for url in [source, destination] {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }

        let result = try await SyncEngine().run(
            job: fixture.job(direction: .leftToRight),
            leftPassword: nil,
            rightPassword: nil
        )

        XCTAssertEqual(result, SyncResult(transferred: 0, deleted: 0))
        XCTAssertEqual(try Data(contentsOf: destination), Data("broken-data".utf8))
    }

    func testTwoWaySyncCopiesUniqueFilesInBothDirections() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        try Data("left".utf8).write(to: fixture.left.appendingPathComponent("left.jpg"))
        try Data("right".utf8).write(to: fixture.right.appendingPathComponent("right.nef"))

        let result = try await SyncEngine().run(job: fixture.job(direction: .bidirectional), leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 2, deleted: 0))
        XCTAssertEqual(try Data(contentsOf: fixture.right.appendingPathComponent("left.jpg")), Data("left".utf8))
        XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent("right.nef")), Data("right".utf8))
    }

    func testTwoWaySyncReportsAmbiguousSameTimestampConflict() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let leftFile = fixture.left.appendingPathComponent("conflict.jpg")
        let rightFile = fixture.right.appendingPathComponent("conflict.jpg")
        try Data("left".utf8).write(to: leftFile)
        try Data("different-right".utf8).write(to: rightFile)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        for url in [leftFile, rightFile] {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }

        let result = try await SyncEngine().run(
            job: fixture.job(direction: .bidirectional),
            leftPassword: nil,
            rightPassword: nil
        )

        XCTAssertEqual(result, SyncResult(transferred: 0, deleted: 0, conflicts: ["conflict.jpg"]))
        XCTAssertEqual(try Data(contentsOf: leftFile), Data("left".utf8))
        XCTAssertEqual(try Data(contentsOf: rightFile), Data("different-right".utf8))
    }

    func testTwoWayIntegrityModeReportsEqualMetadataContentMismatch() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let leftFile = fixture.left.appendingPathComponent("conflict.jpg")
        let rightFile = fixture.right.appendingPathComponent("conflict.jpg")
        try Data("left-version".utf8).write(to: leftFile)
        try Data("right-versio".utf8).write(to: rightFile)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        for url in [leftFile, rightFile] {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }
        var job = try fixture.job(direction: .bidirectional)
        job.verifiesMatchingFileContents = true

        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 0, deleted: 0, conflicts: ["conflict.jpg"]))
        XCTAssertEqual(try Data(contentsOf: leftFile), Data("left-version".utf8))
        XCTAssertEqual(try Data(contentsOf: rightFile), Data("right-versio".utf8))
    }

    func testCleanupDeletesOnlyOldMatchingFilesFromTarget() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let now = Date()
        let oldDate = now.addingTimeInterval(-3 * 3_600)
        let recentDate = now.addingTimeInterval(-30 * 60)
        let oldSource = fixture.left.appendingPathComponent("source-old.jpg")
        let recentSource = fixture.left.appendingPathComponent("source-new.jpg")
        let oldTarget = fixture.right.appendingPathComponent("target-old.jpg")
        let oldNonMatchingTarget = fixture.right.appendingPathComponent("keep-old.txt")
        let recentTarget = fixture.right.appendingPathComponent("keep-new.jpg")

        for url in [oldSource, recentSource, oldTarget, oldNonMatchingTarget, recentTarget] {
            try Data(url.lastPathComponent.utf8).write(to: url)
        }
        for url in [oldSource, oldTarget, oldNonMatchingTarget] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        for url in [recentSource, recentTarget] {
            try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: url.path)
        }

        var job = try fixture.job(direction: .leftToRight)
        job.filter = FileFilter(preset: .photos, recentHours: 1)
        job.targetCleanup = TargetCleanup(olderThanHours: 2)
        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 1, deleted: 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldSource.path), "Cleanup must never touch the source")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentSource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("source-new.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldNonMatchingTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentTarget.path))
    }

    func testRawCleanupDeletesOldPrimaryAndXMPCompanionAsOneGroup() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let oldDate = Date().addingTimeInterval(-3 * 3_600)
        let raw = fixture.right.appendingPathComponent("NEWS.CR3")
        let sidecar = fixture.right.appendingPathComponent("NEWS.xmp")
        let jpeg = fixture.right.appendingPathComponent("KEEP.JPG")

        for url in [raw, sidecar, jpeg] {
            try Data(url.lastPathComponent.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }

        var job = try fixture.job(direction: .leftToRight)
        job.filter = FileFilter(preset: .raw, recentHours: 1)
        job.targetCleanup = TargetCleanup(olderThanHours: 2)
        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 0, deleted: 2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: jpeg.path))
    }

    func testAllPhotosCleanupDiscoversXMPCompanionsWithoutTreatingXMPAsAStandalonePhoto() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let oldDate = Date().addingTimeInterval(-3 * 3_600)
        let raw = fixture.right.appendingPathComponent("ARCHIVE.DNG")
        let sidecar = fixture.right.appendingPathComponent("ARCHIVE.xmp")
        let jpeg = fixture.right.appendingPathComponent("ARCHIVE.JPG")
        let text = fixture.right.appendingPathComponent("KEEP.txt")

        for url in [raw, sidecar, jpeg, text] {
            try Data(url.lastPathComponent.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }

        var job = try fixture.job(direction: .leftToRight)
        job.filter = FileFilter(preset: .photos, recentHours: 1)
        job.targetCleanup = TargetCleanup(olderThanHours: 2)
        let result = try await SyncEngine().run(job: job, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(result, SyncResult(transferred: 0, deleted: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jpeg.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: text.path))
    }

    func testCleanupRechecksEveryCompanionAgeImmediatelyBeforeDeletion() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let cutoff = Date().addingTimeInterval(-2 * 3_600)
        let oldDate = cutoff.addingTimeInterval(-3_600)
        let recentDate = Date().addingTimeInterval(-60)
        let raw = fixture.right.appendingPathComponent("HOLD.CR3")
        let sidecar = fixture.right.appendingPathComponent("HOLD.xmp")
        try Data("raw".utf8).write(to: raw)
        try Data("xmp".utf8).write(to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: raw.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: sidecar.path)
        let session = try LocalEndpointSession(endpoint: fixture.endpoint(for: fixture.right))

        let deleted = try await session.deleteFilesTransactionally(
            [
                SyncFile(relativePath: "HOLD.CR3", size: 3, modifiedAt: oldDate),
                SyncFile(relativePath: "HOLD.xmp", size: 3, modifiedAt: oldDate),
            ],
            ifOlderThan: cutoff,
            matching: FileFilter(preset: .raw)
        )

        XCTAssertEqual(deleted, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
    }

    func testCleanupRestoresRawGroupWhenCompanionStagingFails() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let oldDate = Date().addingTimeInterval(-3 * 3_600)
        let raw = fixture.right.appendingPathComponent("RESTORE.CR3")
        let sidecar = fixture.right.appendingPathComponent("RESTORE.xmp")
        try Data("raw".utf8).write(to: raw)
        try Data("xmp".utf8).write(to: sidecar)
        for url in [raw, sidecar] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        let sharedHolding = fixture.right.appendingPathComponent(".aagedal-sync-cleanup.hold")
        let session = try LocalEndpointSession(
            endpoint: fixture.endpoint(for: fixture.right),
            holdingURLFactory: { _ in sharedHolding }
        )

        do {
            _ = try await session.deleteFilesTransactionally(
                [
                    SyncFile(relativePath: "RESTORE.CR3", size: 3, modifiedAt: oldDate),
                    SyncFile(relativePath: "RESTORE.xmp", size: 3, modifiedAt: oldDate),
                ],
                ifOlderThan: Date().addingTimeInterval(-2 * 3_600),
                matching: FileFilter(preset: .raw)
            )
            XCTFail("The second staging move should fail")
        } catch {}

        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedHolding.path))
    }

    func testCleanupRestoresXMPWhenPrimaryDeletionFails() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let oldDate = Date().addingTimeInterval(-3 * 3_600)
        let raw = fixture.right.appendingPathComponent("DELETE.CR3")
        let sidecar = fixture.right.appendingPathComponent("DELETE.xmp")
        let primaryHolding = fixture.right.appendingPathComponent(".primary.hold")
        let companionHolding = fixture.right.appendingPathComponent(".companion.hold")
        try Data("raw".utf8).write(to: raw)
        try Data("xmp".utf8).write(to: sidecar)
        for url in [raw, sidecar] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        let session = try LocalEndpointSession(
            endpoint: fixture.endpoint(for: fixture.right),
            holdingURLFactory: { source in
                source.pathExtension.lowercased() == "cr3" ? primaryHolding : companionHolding
            },
            holdingRemoval: { holding in
                if holding == primaryHolding {
                    throw AppError.transferFailed("Injected primary deletion failure")
                }
                try FileManager.default.removeItem(at: holding)
            }
        )

        do {
            _ = try await session.deleteFilesTransactionally(
                [
                    SyncFile(relativePath: "DELETE.CR3", size: 3, modifiedAt: oldDate),
                    SyncFile(relativePath: "DELETE.xmp", size: 3, modifiedAt: oldDate),
                ],
                ifOlderThan: Date().addingTimeInterval(-2 * 3_600),
                matching: FileFilter(preset: .raw)
            )
            XCTFail("The primary deletion should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("complete output group was restored"))
        }

        XCTAssertEqual(try Data(contentsOf: raw), Data("raw".utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), Data("xmp".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryHolding.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: companionHolding.path))
    }

    func testSyncRejectsSymlinkedDestinationDirectory() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let source = fixture.left.appendingPathComponent("nested/escape.jpg")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("camera-data".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(
            at: fixture.right.appendingPathComponent("nested"),
            withDestinationURL: fixture.outside
        )

        do {
            _ = try await SyncEngine().run(
                job: fixture.job(direction: .leftToRight),
                leftPassword: nil,
                rightPassword: nil
            )
            XCTFail("The sync should reject a destination path containing a symbolic link")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("symbolic link"))
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.outside.appendingPathComponent("escape.jpg").path)
        )
    }

    func testIgnoreSubfoldersSkipsNestedFilesInOneWayTwoWayAndCleanup() async throws {
        let fixture = try LocalFixture()
        defer { fixture.cleanUp() }
        let oldDate = Date().addingTimeInterval(-3 * 3_600)
        let recentDate = Date().addingTimeInterval(-10 * 60)

        let rootSource = fixture.left.appendingPathComponent("top.jpg")
        let nestedSource = fixture.left.appendingPathComponent("sub/nested.jpg")
        let unreadableDir = fixture.left.appendingPathComponent("unreadable")
        try FileManager.default.createDirectory(at: nestedSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
        try Data("root-photo".utf8).write(to: rootSource)
        try Data("nested-photo".utf8).write(to: nestedSource)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: rootSource.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: nestedSource.path)

        // Existing old files in destination: root old file should be cleaned up,
        // nested old file must be left completely untouched when ignoring sub-folders.
        let oldRootTarget = fixture.right.appendingPathComponent("expired.jpg")
        let oldNestedTarget = fixture.right.appendingPathComponent("sub/keep_old.jpg")
        try FileManager.default.createDirectory(at: oldNestedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old-root".utf8).write(to: oldRootTarget)
        try Data("old-nested".utf8).write(to: oldNestedTarget)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldRootTarget.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldNestedTarget.path)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableDir.path) }

        var oneWayJob = try fixture.job(direction: .leftToRight)
        oneWayJob.filter.ignoresSubfolders = true
        oneWayJob.filter.recentHours = 1
        oneWayJob.targetCleanup = TargetCleanup(olderThanHours: 2)

        let engine = SyncEngine(
            sourceSignatureRepository: SourceSignatureRepository(fileURL: fixture.root.appendingPathComponent("signatures.sqlite")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: fixture.root.appendingPathComponent("manifest.json"))
        )
        let oneWayResult = try await engine.run(job: oneWayJob, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(oneWayResult.transferred, 1)
        XCTAssertEqual(oneWayResult.deleted, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("top.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("sub/nested.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldRootTarget.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldNestedTarget.path))

        // Bidirectional sync also ignores sub-folders on both sides.
        let rightRoot = fixture.right.appendingPathComponent("from_right.jpg")
        try Data("right-photo".utf8).write(to: rightRoot)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: rightRoot.path)

        var twoWayJob = try fixture.job(direction: .bidirectional)
        twoWayJob.filter.ignoresSubfolders = true
        let twoWayResult = try await engine.run(job: twoWayJob, leftPassword: nil, rightPassword: nil)

        XCTAssertEqual(twoWayResult.transferred, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.left.appendingPathComponent("from_right.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.left.appendingPathComponent("sub/keep_old.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("sub/nested.jpg").path))
    }
}

private final class LocalFixture {
    let root: URL
    let left: URL
    let right: URL
    let processed: URL
    let outside: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AagedalSyncTests-\(UUID().uuidString)")
        left = root.appendingPathComponent("left")
        right = root.appendingPathComponent("right")
        processed = root.appendingPathComponent("processed")
        outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: processed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    func job(direction: SyncDirection) throws -> SyncJob {
        let leftEndpoint = try endpoint(for: left)
        let rightEndpoint = try endpoint(for: right)
        var job = SyncJob(
            name: "Test",
            left: leftEndpoint,
            right: rightEndpoint,
            direction: direction,
            filter: FileFilter(preset: .photos),
            intervalSeconds: 5,
            isEnabled: false
        )
        job.startsOnAppLaunch = false
        return job
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func endpoint(for url: URL) throws -> Endpoint {
        let bookmark = try FolderBookmark.create(for: url)
        return Endpoint(kind: .local, localPath: bookmark.resolvedURL.path, bookmark: bookmark.data)
    }
}
