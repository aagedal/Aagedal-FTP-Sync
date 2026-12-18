import XCTest
@testable import AagedalFTPSync

@MainActor
final class MetadataProgrammingCoordinatorTests: XCTestCase {
    func testProcessedFileCountUsesDisplayedSchedulingDayAndUniqueSuccessfulFiles() throws {
        var calendar = utcCalendar
        calendar.timeZone = TimeZone(identifier: "Europe/Oslo")!
        let day = date(2026, 9, 8, 0, 0, calendar: calendar)
        let nextDay = date(2026, 9, 9, 0, 0, calendar: calendar)
        let photographer = PhotographerProfile(
            name: "Desk", filenamePrefix: "DSK", creator: "Desk", copyrightNotice: ""
        )
        let otherPhotographer = PhotographerProfile(
            name: "Other", filenamePrefix: "OTH", creator: "Other", copyrightNotice: ""
        )
        let jobID = UUID()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("metadata-day-count-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let auditRepository = MetadataAuditRepository(fileURL: root.appendingPathComponent("audit.json"))
        func entry(
            _ path: String, at scheduledAt: Date?, status: MetadataAuditStatus = .applied,
            photographer profile: PhotographerProfile? = nil, job: UUID? = nil
        ) -> MetadataAuditEntry {
            MetadataAuditEntry(
                runID: UUID(), jobID: job ?? jobID, occurredAt: nextDay,
                operation: .reprocess, relativePath: path, status: status,
                timestampPolicy: .cameraCapture, scheduledAt: scheduledAt,
                matchedPhotographer: profile ?? photographer
            )
        }
        try auditRepository.save([
            entry("start.jpg", at: day),
            entry("start.jpg", at: day),
            entry("end.jpg", at: nextDay.addingTimeInterval(-1)),
            entry("previous.jpg", at: day.addingTimeInterval(-1)),
            entry("next.jpg", at: nextDay),
            entry("unknown.jpg", at: nil),
            entry("failed.jpg", at: day, status: .failed),
            entry("skipped.jpg", at: day, status: .skipped),
            entry("other.jpg", at: day, photographer: otherPhotographer),
            entry("other-job.jpg", at: day, job: UUID())
        ])
        let store = AppStore(
            repository: JobRepository(fileURL: root.appendingPathComponent("jobs.json")),
            metadataPresetRepository: MetadataPresetRepository(fileURL: root.appendingPathComponent("presets.json")),
            photographerProfileRepository: PhotographerProfileRepository(fileURL: root.appendingPathComponent("photographers.json")),
            serverProfileRepository: ServerProfileRepository(fileURL: root.appendingPathComponent("servers.json")),
            metadataAuditRepository: auditRepository,
            syncFailureRepository: SyncFailureRepository(fileURL: root.appendingPathComponent("failures.json")),
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.json"))
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        XCTAssertEqual(coordinator.processedFileCount(for: photographer, in: store), 0)
        coordinator.loadedJobID = jobID
        XCTAssertEqual(coordinator.processedFileCount(for: photographer, in: store), 2)
        coordinator.selectedDate = nextDay
        XCTAssertEqual(coordinator.processedFileCount(for: photographer, in: store), 1)
        coordinator.selectedDate = date(2026, 9, 10, 0, 0, calendar: calendar)
        XCTAssertEqual(coordinator.processedFileCount(for: photographer, in: store), 0)
    }

    func testSavedReprocessReviewRejectsChangedSettingsFilterScopeAndUnfinishedWork() throws {
        var job = previewJob()
        job.metadataGeocoding = try .init(cityPolicy: .overwrite, localeIdentifier: "en")
        let review = SavedMetadataReprocessReview(job: job, filter: .staleOrIncomplete)
        let result = MetadataReprocessPreflight(scanned: 3, ready: 1, skipped: 1, failed: 1,
            conflicts: ["edited.jpg"], conflictOutputRevisions: ["edited.jpg": "reviewed-content"])
        let ready = MetadataReprocessPhase.ready(Date(), .all, .staleOrIncomplete, result)
        XCTAssertEqual(review.result(currentJob: job, filter: .staleOrIncomplete, phase: ready), result)
        XCTAssertNil(review.result(currentJob: nil, filter: .staleOrIncomplete, phase: ready))
        XCTAssertNil(review.result(currentJob: job, filter: .all, phase: ready))
        XCTAssertNil(review.result(currentJob: job, filter: .staleOrIncomplete,
                                   phase: .ready(Date(), .all, .all, result)))
        XCTAssertNil(review.result(currentJob: job, filter: .staleOrIncomplete,
                                   phase: .ready(Date(), .photographer(UUID()), .staleOrIncomplete, result)))
        for phase: MetadataReprocessPhase? in [nil, .idle, .preflighting, .running, .failed("cancelled")] {
            XCTAssertNil(review.result(currentJob: job, filter: .staleOrIncomplete, phase: phase))
        }
        let scope = MetadataReprocessScope.clip(UUID())
        let scopedReview = SavedMetadataReprocessReview(job: job, filter: .staleOrIncomplete, scope: scope)
        XCTAssertEqual(scopedReview.result(currentJob: job, filter: .staleOrIncomplete,
            phase: .ready(Date(), scope, .staleOrIncomplete, result)), result)
        XCTAssertNil(scopedReview.result(currentJob: job, filter: .staleOrIncomplete, phase: ready))
        job.metadataGeocoding = try .init(cityPolicy: .fillEmpty, localeIdentifier: "en")
        XCTAssertNil(review.result(currentJob: job, filter: .staleOrIncomplete, phase: ready),
                     "A confirmation must not apply newer saved choices using an older review")
    }

    func testProgrammingReviewInvalidatesChangedDraftFilterSettingsAndSelection() async throws {
        for change in ["draft", "filter", "settings", "selection", "close"] {
            let (root, store, _, coordinator, source, target) = try switchFixture(realFolders: true)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertTrue(coordinator.beginReprocessing(.all, in: store))
            let deadline = Date().addingTimeInterval(5)
            while store.isJobBusy(source), Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(store.isJobBusy(source))
            XCTAssertNotNil(coordinator.reprocessPreflight(in: store), "Real empty-folder preflight should complete: \(store.metadataReprocessPhases)")
            switch change {
            case "draft":
                coordinator.draft.clips[0].name = "Unreviewed caption assignment"
            case "filter":
                coordinator.reprocessFilter = .all
            case "settings":
                var job = try XCTUnwrap(store.jobs.first { $0.id == source })
                job.metadataAutomation?.existingFieldPolicy = .fillEmpty
                XCTAssertTrue(store.saveJob(job, leftPassword: "", rightPassword: ""), store.alertMessage ?? "Save failed")
            case "selection":
                store.selectedJobID = target
            default:
                coordinator.cancelPendingReprocessing(in: store)
            }
            // Call confirmation before SwiftUI onChange can dismiss the stale dialog.
            XCTAssertNil(coordinator.reprocessPreflight(in: store), change)
            XCTAssertFalse(coordinator.confirmReprocessing(in: store), change)
            XCTAssertNil(coordinator.pendingReprocessScope, change)
            XCTAssertFalse(store.isJobBusy(source), "Stale approval must not enqueue writes")
        }
    }

    func testProgrammingReviewShowsRecoveryFailureAndClearsItOnRetryForEveryScope() async throws {
        let (root, store, _, coordinator, jobID, _) = try switchFixture(realFolders: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let recovery = root.appendingPathComponent("output/.aagedal-sync-review.transaction")
        let retained = Data("retained original".utf8)
        let scopes: [MetadataReprocessScope] = [
            .all, .photographer(coordinator.draft.photographers[0].id), .clip(coordinator.draft.clips[0].id)
        ]
        for scope in scopes {
            try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
            let original = recovery.appendingPathComponent("original-held-0")
            try retained.write(to: original)
            XCTAssertTrue(coordinator.beginReprocessing(scope, in: store))
            let deadline = Date().addingTimeInterval(5)
            while store.isJobBusy(jobID), Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard case .failed = store.metadataReprocessPhases[jobID] else {
                return XCTFail("Retained recovery must reject preflight")
            }
            let message = coordinator.reprocessConfirmationMessage(in: store)
            XCTAssertTrue(message.contains("Preflight failed:"))
            XCTAssertTrue(message.contains(recovery.path))
            XCTAssertTrue(message.contains("Recover the retained files"))
            XCTAssertFalse(message.contains("is checking"))
            XCTAssertNil(store.alertMessage, "The sheet must contain the failure without a competing alert")
            XCTAssertFalse(coordinator.confirmReprocessing(in: store))
            XCTAssertEqual(try Data(contentsOf: original), retained)
            coordinator.cancelPendingReprocessing(in: store)
            XCTAssertNil(coordinator.pendingReprocessScope)

            // Reconcile only this disposable transaction, preserving its contents.
            try FileManager.default.moveItem(at: recovery, to: root.appendingPathComponent(UUID().uuidString))
            XCTAssertTrue(coordinator.beginReprocessing(scope, in: store))
            XCTAssertFalse(coordinator.reprocessConfirmationMessage(in: store).contains("Preflight failed:"))
            let retryDeadline = Date().addingTimeInterval(5)
            while store.isJobBusy(jobID), Date() < retryDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(coordinator.reprocessPreflight(in: store))
            XCTAssertTrue(coordinator.reprocessConfirmationMessage(in: store).contains("Preflight checked 0 files"))
            coordinator.cancelPendingReprocessing(in: store)
        }
    }

    func testProgrammingReviewCancellationStopsInFlightPreflight() throws {
        let (root, store, _, coordinator, source, _) = try switchFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(coordinator.beginReprocessing(.all, in: store))
        XCTAssertEqual(store.metadataReprocessPhases[source], .preflighting)
        coordinator.draft.clips[0].name = "Changed while checking"
        coordinator.invalidateReprocessingReviewIfNeeded(in: store)
        XCTAssertNil(coordinator.pendingReprocessScope)
        XCTAssertEqual(store.metadataReprocessPhases[source], .idle)
        XCTAssertFalse(coordinator.confirmReprocessing(in: store))
    }

    func testScheduledSyncRespectsQueuedMetadataWorkReservation() async throws {
        for preflight in [false, true] {
            let controller = SyncConcurrencyController(policy: .init(globalLimit: 1, perHostLimit: nil))
            let heldLease = try await controller.acquire(hosts: [])
            let (root, store, _, _, jobID, otherJobID) = try switchFixture(
                realFolders: true, concurrencyController: controller)
            defer { try? FileManager.default.removeItem(at: root) }
            store.removeJob(otherJobID)
            if preflight { XCTAssertTrue(store.preflightMetadataReprocess(jobID)) }
            else { store.reprocessExistingLocalFiles(jobID) }
            let deadline = Date().addingTimeInterval(5)
            while await controller.snapshot().pendingCount == 0, Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let initiallyQueued = await controller.snapshot()
            XCTAssertEqual(initiallyQueued.pendingCount, 1)
            store.setEnabled(true, for: jobID)
            store.startAll()
            let returned = XCTestExpectation(description: "Scheduled sync skips reserved job")
            let sync = Task {
                let attempt = await store.syncSchedulerPerformSync(jobID)
                returned.fulfill()
                return attempt
            }
            let completion = await XCTWaiter.fulfillment(of: [returned], timeout: 1)
            let duringMetadata = await controller.snapshot()
            // Always drain both paths, including when this regression fails.
            sync.cancel()
            store.stopAll()
            if preflight { store.cancelMetadataReprocessPreflight(jobID) }
            else { store.cancelMetadataReprocess(jobID) }
            await controller.release(heldLease)
            let attempt = await sync.value
            let drainDeadline = Date().addingTimeInterval(5)
            while store.isJobBusy(jobID), Date() < drainDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(completion, .completed)
            XCTAssertEqual(duringMetadata.pendingCount, 1, "Only the requested metadata work should wait for a slot")
            if case .skipped = attempt {} else { XCTFail("Scheduled sync must leave the registered metadata operation in control") }
            XCTAssertFalse(store.isJobBusy(jobID))
            XCTAssertTrue(store.preflightMetadataReprocess(jobID))
            let retryDeadline = Date().addingTimeInterval(5)
            while store.isJobBusy(jobID), Date() < retryDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard case .ready = store.metadataReprocessPhases[jobID] else {
                return XCTFail("A fresh metadata run must still work after the reservation drains")
            }
        }
    }

    func testStopQueuedReprocessingDrainsLeaseAndAllowsAnotherRun() async throws {
        let controller = SyncConcurrencyController(policy: .init(globalLimit: 1, perHostLimit: nil))
        let heldLease = try await controller.acquire(hosts: [])
        let (root, store, _, coordinator, jobID, _) = try switchFixture(
            realFolders: true, concurrencyController: controller)
        defer { try? FileManager.default.removeItem(at: root) }
        store.reprocessExistingLocalFiles(jobID)
        XCTAssertEqual(store.metadataReprocessPhases[jobID], .running)
        let admissionDeadline = Date().addingTimeInterval(5)
        while await controller.snapshot().pendingCount == 0, Date() < admissionDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let queued = await controller.snapshot()
        XCTAssertEqual(queued.pendingCount, 1)
        store.cancelMetadataReprocess(jobID)
        XCTAssertEqual(store.metadataReprocessPhases[jobID], .cancelling)
        XCTAssertTrue(store.isJobBusy(jobID), "Stopping must retain the job until its task drains")
        XCTAssertTrue(coordinator.isReprocessing(in: store))
        XCTAssertFalse(store.preflightMetadataReprocess(jobID))
        let stopDeadline = Date().addingTimeInterval(5)
        while store.isJobBusy(jobID), Date() < stopDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.isJobBusy(jobID))
        XCTAssertEqual(store.metadataReprocessPhases[jobID], .cancelled)
        XCTAssertEqual(coordinator.reprocessStatusText(in: store),
                       "Reprocessing stopped. Files already completed remain updated.")
        XCTAssertNil(store.alertMessage)
        let drained = await controller.snapshot()
        XCTAssertEqual(drained.pendingCount, 0)
        XCTAssertEqual(drained.activeCount, 1, "The unrelated lease remains owned")
        await controller.release(heldLease)
        XCTAssertTrue(store.preflightMetadataReprocess(jobID))
        let retryDeadline = Date().addingTimeInterval(5)
        while store.isJobBusy(jobID), Date() < retryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .ready = store.metadataReprocessPhases[jobID] else {
            return XCTFail("The stopped job must admit a fresh preflight")
        }
        store.cancelMetadataReprocess(jobID)
        guard case .ready = store.metadataReprocessPhases[jobID] else {
            return XCTFail("Stop must not discard a finished preflight")
        }
    }

    func testSyncSchedulerNotifiesBusyChangesAndWaitUntilNotRunningResumesAndCancels() async throws {
        final class RecordingDelegate: SyncSchedulerDelegate {
            var busyNotifications: [UUID?] = []
            func syncSchedulerJob(_ jobID: UUID) -> SyncJob? { nil }
            func syncSchedulerPerformSync(_ jobID: UUID) async -> SyncAttempt { .skipped }
            func syncSchedulerDidStop(_ jobID: UUID) {}
            func syncSchedulerDidChangeBusyState(_ jobID: UUID?) { busyNotifications.append(jobID) }
            func syncScheduler(_ jobID: UUID, scheduledNextRunAt date: Date, after attempt: SyncAttempt) {}
        }

        let scheduler = SyncScheduler()
        let delegate = RecordingDelegate()
        scheduler.delegate = delegate
        let jobID = UUID()

        XCTAssertTrue(scheduler.beginRunning(jobID))
        XCTAssertEqual(delegate.busyNotifications, [jobID])

        let resumed = XCTestExpectation(description: "Waiter resumes when endRunning fires")
        let waiter = Task { @MainActor in
            await scheduler.waitUntilNotRunning(jobID)
            resumed.fulfill()
        }
        await Task.yield()
        scheduler.endRunning(jobID)
        await fulfillment(of: [resumed], timeout: 2)
        _ = await waiter.value
        XCTAssertEqual(delegate.busyNotifications, [jobID, jobID])

        // Cancellation unblocks a waiting task without needing endRunning.
        XCTAssertTrue(scheduler.beginRunning(jobID))
        let cancelled = XCTestExpectation(description: "Cancelled waiter returns promptly")
        let cancellableWaiter = Task { @MainActor in
            await scheduler.waitUntilNotRunning(jobID)
            cancelled.fulfill()
        }
        await Task.yield()
        cancellableWaiter.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        _ = await cancellableWaiter.value
        scheduler.endRunning(jobID)
    }

    func testReprocessPreflightQueuesBehindActiveSyncAndCompletesWithoutGettingStuck() async throws {
        let controller = SyncConcurrencyController(policy: .init(globalLimit: 1, perHostLimit: nil))
        let heldLease = try await controller.acquire(hosts: [])
        let (root, store, _, coordinator, jobID, otherJobID) = try switchFixture(
            realFolders: true, concurrencyController: controller)
        defer { try? FileManager.default.removeItem(at: root) }
        store.removeJob(otherJobID)
        store.selectedJobID = jobID
        coordinator.loadSelectedJob(from: store)

        // Start a manual sync that blocks on the concurrency lease (job is busy syncing).
        store.runNow(jobID)
        let syncQueuedDeadline = Date().addingTimeInterval(5)
        while await controller.snapshot().pendingCount == 0, Date() < syncQueuedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(store.isJobBusy(jobID))

        // Reprocess must remain available while a normal sync is in flight and queue cleanly behind it.
        XCTAssertTrue(coordinator.canReprocessMetadata(in: store))
        XCTAssertNil(coordinator.reprocessDisabledReason(in: store))
        XCTAssertTrue(store.preflightMetadataReprocess(jobID))
        XCTAssertEqual(store.metadataReprocessPhases[jobID], .preflighting)

        // Release the held lease: the active sync finishes (or skips) and preflight completes to .ready.
        await controller.release(heldLease)
        let doneDeadline = Date().addingTimeInterval(5)
        while store.isJobBusy(jobID), Date() < doneDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.isJobBusy(jobID))
        guard case .ready = store.metadataReprocessPhases[jobID] else {
            return XCTFail("Expected preflight to finish cleanly instead of getting stuck, got \(String(describing: store.metadataReprocessPhases[jobID]))")
        }
    }

    func testReprocessDisabledReasonExplainsBlockersClearly() throws {
        let (root, store, _, coordinator, jobID, _) = try switchFixture(realFolders: true)
        defer { try? FileManager.default.removeItem(at: root) }
        store.selectedJobID = jobID
        coordinator.loadSelectedJob(from: store)
        XCTAssertNil(coordinator.reprocessDisabledReason(in: store))

        coordinator.draft.timestampPolicy = .localArrival
        XCTAssertFalse(coordinator.canReprocessMetadata(in: store))
        XCTAssertEqual(
            coordinator.reprocessDisabledReason(in: store),
            "Arrival timestamps were not recorded for existing files. Choose source modification or camera capture time."
        )

        coordinator.draft.isEnabled = false
        XCTAssertFalse(coordinator.canReprocessMetadata(in: store))
        XCTAssertEqual(
            coordinator.reprocessDisabledReason(in: store),
            "Enable scheduled metadata, geocoding, face recognition, or Auto Draft before reprocessing."
        )
    }

    func testIndependentReprocessingAdmissionPreservesRuntimeAndTimestampGuards() throws {
        let coordinator = MetadataProgrammingCoordinator()
        var job = previewJob()
        coordinator.draft = previewAutomation()
        coordinator.draft.isEnabled = false
        coordinator.draft.timestampPolicy = .localArrival
        func available(_ runtime: Bool = true) -> Bool {
            coordinator.canReprocessMetadata(for: job, faceRecognitionRuntimeAvailable: runtime)
        }
        XCTAssertFalse(available())
        job.metadataGeocoding = try .init(cityPolicy: .fillEmpty, localeIdentifier: "en")
        XCTAssertTrue(available())
        coordinator.draft.isEnabled = true
        XCTAssertFalse(available())
        coordinator.draft.timestampPolicy = .sourceModification
        XCTAssertTrue(available())
        coordinator.draft.isEnabled = false
        job.metadataFaceRecognition = .init()
        XCTAssertFalse(available(false), "Missing runtime must block combined processing")
        XCTAssertTrue(available())
        job.metadataGeocoding = nil
        XCTAssertTrue(available(), "Recognition alone does not require a schedule or geocoding")
        job.direction = .bidirectional
        XCTAssertFalse(available())
    }

    func testOpenClipSelectsItsDayTrackAndEditor() {
        let calendar = utcCalendar
        let photographerID = UUID()
        let instant = date(2026, 9, 3, 14, 15, calendar: calendar)
        let clip = MetadataScheduleClip(
            photographerID: photographerID,
            name: "Assignment",
            startsAt: instant.addingTimeInterval(-1_800),
            endsAt: instant.addingTimeInterval(1_800)
        )
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)
        coordinator.draft.clips = [clip]

        XCTAssertTrue(coordinator.openClip(clip.id, at: instant))

        XCTAssertEqual(coordinator.selectedDate, calendar.startOfDay(for: instant))
        XCTAssertEqual(coordinator.selectedPhotographerID, photographerID)
        XCTAssertEqual(coordinator.selectedPhotographerIDs, [photographerID])
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
        XCTAssertEqual(coordinator.editingClipID, clip.id)
        XCTAssertEqual(coordinator.playhead, TimelinePlayhead(photographerID: photographerID, date: instant))
    }

    func testExternalGPSPositionMergesWithoutMakingCleanDraftDirty() throws {
        let jobID = UUID()
        let clip = MetadataScheduleClip(
            photographerID: UUID(),
            name: "Assignment",
            startsAt: Date(),
            endsAt: Date().addingTimeInterval(3_600),
            gpsPosition: ScheduledGPSPosition(latitude: 59.91, longitude: 10.75)
        )
        let coordinator = MetadataProgrammingCoordinator()
        coordinator.loadedJobID = jobID
        coordinator.draft.clips = [clip]
        coordinator.lastSavedDraft = coordinator.draft
        let moved = ScheduledGPSPosition(latitude: 60.39, longitude: 5.32)

        coordinator.applyExternalGPSPosition(moved, to: clip.id, jobID: jobID)

        XCTAssertEqual(coordinator.draft.clips.first?.gpsPosition, moved)
        XCTAssertEqual(coordinator.lastSavedDraft, coordinator.draft)

        coordinator.draft.clips[0].name = "Unsaved name"
        coordinator.applyExternalGPSPosition(
            ScheduledGPSPosition(latitude: 63.43, longitude: 10.39),
            to: clip.id,
            jobID: jobID
        )

        XCTAssertEqual(coordinator.draft.clips.first?.name, "Unsaved name")
        XCTAssertNotEqual(coordinator.lastSavedDraft, coordinator.draft)
    }

    func testCopyAndPasteCoordinatesSelectionAndTargetTrack() {
        let calendar = utcCalendar
        let sourcePhotographerID = UUID()
        let targetPhotographerID = UUID()
        let firstStart = date(2026, 8, 29, 9, 0, calendar: calendar)
        let secondStart = date(2026, 8, 29, 11, 30, calendar: calendar)
        let targetStart = date(2026, 8, 30, 14, 15, calendar: calendar)
        let source = [
            MetadataScheduleClip(
                photographerID: sourcePhotographerID,
                name: "First",
                startsAt: firstStart,
                endsAt: firstStart.addingTimeInterval(3_600)
            ),
            MetadataScheduleClip(
                photographerID: sourcePhotographerID,
                name: "Second",
                startsAt: secondStart,
                endsAt: secondStart.addingTimeInterval(1_800)
            ),
        ]
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)
        coordinator.draft.clips = source
        coordinator.selectedClipIDs = Set(source.map(\.id))

        coordinator.copySelectedClips()
        coordinator.pasteClips(to: targetStart, on: targetPhotographerID)

        let pasted = coordinator.draft.clips
            .filter { coordinator.selectedClipIDs.contains($0.id) }
            .sorted { $0.startsAt < $1.startsAt }
        XCTAssertEqual(pasted.count, 2)
        XCTAssertEqual(pasted.map(\.photographerID), [targetPhotographerID, targetPhotographerID])
        XCTAssertEqual(pasted[0].startsAt, targetStart)
        XCTAssertEqual(pasted[1].startsAt.timeIntervalSince(pasted[0].startsAt), 2.5 * 3_600)
        XCTAssertEqual(coordinator.playhead, TimelinePlayhead(
            photographerID: targetPhotographerID,
            date: targetStart
        ))
    }

    func testPasteCopiesSingleTrackProgrammingToEverySelectedTrack() {
        let calendar = utcCalendar
        let sourcePhotographer = PhotographerProfile(
            name: "Source", filenamePrefix: "SRC", creator: "Source", copyrightNotice: ""
        )
        let firstTarget = PhotographerProfile(
            name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: ""
        )
        let secondTarget = PhotographerProfile(
            name: "Second", filenamePrefix: "TWO", creator: "Second", copyrightNotice: ""
        )
        let sourceStart = date(2026, 8, 29, 9, 0, calendar: calendar)
        let targetStart = date(2026, 8, 29, 14, 15, calendar: calendar)
        let sourceClips = [
            MetadataScheduleClip(
                photographerID: sourcePhotographer.id,
                name: "First clip",
                startsAt: sourceStart,
                endsAt: sourceStart.addingTimeInterval(1_800)
            ),
            MetadataScheduleClip(
                photographerID: sourcePhotographer.id,
                name: "Second clip",
                startsAt: sourceStart.addingTimeInterval(3_600),
                endsAt: sourceStart.addingTimeInterval(5_400)
            ),
        ]
        let coordinator = MetadataProgrammingCoordinator(selectedDate: sourceStart, calendar: calendar)
        coordinator.draft = MetadataAutomation(
            photographers: [sourcePhotographer, firstTarget, secondTarget],
            clips: sourceClips
        )
        coordinator.draft.addPhotographerTrack(firstTarget.id, on: sourceStart, calendar: calendar)
        coordinator.draft.addPhotographerTrack(secondTarget.id, on: sourceStart, calendar: calendar)
        coordinator.selectedClipIDs = Set(sourceClips.map(\.id))
        coordinator.copySelectedClips()
        coordinator.selectPhotographer(firstTarget.id, extendingSelection: false)
        coordinator.selectPhotographer(secondTarget.id, extendingSelection: true)
        coordinator.placePlayhead(on: firstTarget.id, at: targetStart)

        coordinator.pasteClips()

        let pasted = coordinator.draft.clips.filter { coordinator.selectedClipIDs.contains($0.id) }
        XCTAssertEqual(pasted.count, 4)
        XCTAssertEqual(Set(pasted.map(\.photographerID)), [firstTarget.id, secondTarget.id])
        for targetID in [firstTarget.id, secondTarget.id] {
            let targetClips = pasted.filter { $0.photographerID == targetID }.sorted { $0.startsAt < $1.startsAt }
            XCTAssertEqual(targetClips.map(\.startsAt), [targetStart, targetStart.addingTimeInterval(3_600)])
        }
        XCTAssertEqual(coordinator.selectedPhotographerIDs, [firstTarget.id, secondTarget.id])
        XCTAssertEqual(coordinator.playhead, TimelinePlayhead(photographerID: firstTarget.id, date: targetStart))
    }

    func testVerticalTrackNavigationMovesPlayheadWithoutChangingItsTime() {
        let calendar = utcCalendar
        let first = PhotographerProfile(
            name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: ""
        )
        let second = PhotographerProfile(
            name: "Second", filenamePrefix: "TWO", creator: "Second", copyrightNotice: ""
        )
        let targetDate = date(2026, 8, 29, 14, 15, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: targetDate, calendar: calendar)
        coordinator.draft.photographers = [first, second]
        coordinator.draft.addPhotographerTrack(first.id, on: targetDate, calendar: calendar)
        coordinator.draft.addPhotographerTrack(second.id, on: targetDate, calendar: calendar)
        coordinator.placePlayhead(on: first.id, at: targetDate)

        coordinator.selectAdjacentTrack(offset: 1)

        XCTAssertEqual(coordinator.selectedPhotographerID, second.id)
        XCTAssertEqual(coordinator.selectedPhotographerIDs, [second.id])
        XCTAssertEqual(coordinator.playhead, TimelinePlayhead(photographerID: second.id, date: targetDate))
    }

    func testTrackNavigationSelectsOnlyClipContainingPlayhead() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let first = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let second = PhotographerProfile(name: "Second", filenamePrefix: "TWO", creator: "Second", copyrightNotice: "")
        let clip = MetadataScheduleClip(photographerID: second.id, name: "Assignment",
            startsAt: day.addingTimeInterval(3600), endsAt: day.addingTimeInterval(7200))
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft = MetadataAutomation(photographers: [first, second], clips: [clip])
        coordinator.draft.addPhotographerTrack(first.id, on: day, calendar: calendar)
        coordinator.draft.movePhotographerTrack(first.id, before: second.id, on: day, calendar: calendar)

        for offset in [0.0, 3600, 5400, 7200, 9000] {
            let instant = day.addingTimeInterval(offset)
            coordinator.placePlayhead(on: first.id, at: instant)
            coordinator.selectAdjacentTrack(offset: 1)
            XCTAssertEqual(coordinator.playhead, TimelinePlayhead(photographerID: second.id, date: instant))
            XCTAssertEqual(coordinator.selectedClipIDs, clip.contains(instant) ? [clip.id] : [])
        }
    }

    func testHorizontalNavigationClearsSelectionInGapAndMoveShortcutDoesNothing() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let clip = MetadataScheduleClip(photographerID: UUID(), name: "Assignment",
            startsAt: day, endsAt: day.addingTimeInterval(1800))
        coordinator.draft.clips = [clip]
        coordinator.snapMinutes = 15
        coordinator.placePlayhead(on: clip.photographerID, at: day)
        coordinator.movePlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
        coordinator.movePlayhead(bySnapIntervals: 1)
        XCTAssertTrue(coordinator.selectedClipIDs.isEmpty)
        XCTAssertNil(coordinator.clipAtPlayhead)
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.draft.clips, [clip])
        coordinator.movePlayhead(bySnapIntervals: -1)
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
    }

    func testHorizontalNavigationMovesPlayheadBySnapIntervalAndClampsToDay() {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(
            name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: ""
        )
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        coordinator.snapMinutes = 15
        coordinator.placePlayhead(on: photographer.id, at: date(2026, 8, 29, 10, 0, calendar: calendar))

        coordinator.movePlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.playhead?.date, date(2026, 8, 29, 10, 15, calendar: calendar))

        coordinator.placePlayhead(on: photographer.id, at: day)
        coordinator.movePlayhead(bySnapIntervals: -1)
        XCTAssertEqual(coordinator.playhead?.date, day)

        coordinator.placePlayhead(on: photographer.id, at: date(2026, 8, 29, 23, 45, calendar: calendar))
        coordinator.movePlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.playhead?.date, date(2026, 8, 29, 23, 45, calendar: calendar))
    }

    func testKeyboardRangeCreatesClipInEitherDirectionAndClearsAfterCreation() throws {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        let origin = day.addingTimeInterval(10 * 3_600)
        coordinator.placePlayhead(on: photographer.id, at: origin)

        coordinator.movePlayhead(bySnapIntervals: 2, extendingSelection: true)
        XCTAssertEqual(coordinator.selectedTimeRange, DateInterval(start: origin, duration: 1_800))
        coordinator.movePlayhead(bySnapIntervals: -3, extendingSelection: true)
        XCTAssertEqual(coordinator.selectedTimeRange, DateInterval(start: origin.addingTimeInterval(-900), end: origin))
        coordinator.addClip()

        let clip = try XCTUnwrap(coordinator.draft.clips.last)
        XCTAssertEqual(clip.startsAt, origin.addingTimeInterval(-900))
        XCTAssertEqual(clip.endsAt, origin)
        XCTAssertEqual(coordinator.editingClipID, clip.id)
        XCTAssertNil(coordinator.selectedTimeRange)
    }

    func testKeyboardRangeCanEndAtMidnightAndClearsOnNavigation() {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        let midnight = day.addingTimeInterval(86_400)
        coordinator.placePlayhead(on: photographer.id, at: midnight.addingTimeInterval(-900))
        coordinator.movePlayhead(bySnapIntervals: 2, extendingSelection: true)
        XCTAssertEqual(coordinator.selectedTimeRange?.end, midnight)
        coordinator.movePlayhead(bySnapIntervals: -1)
        XCTAssertNil(coordinator.selectedTimeRange)
        coordinator.movePlayhead(bySnapIntervals: -1, extendingSelection: true)
        coordinator.placePlayhead(on: photographer.id, at: day)
        XCTAssertNil(coordinator.selectedTimeRange)
        coordinator.movePlayhead(bySnapIntervals: 1, extendingSelection: true)
        coordinator.moveDay(by: 1)
        XCTAssertNil(coordinator.selectedTimeRange)
    }

    func testOpenClipAtPlayheadUsesTrackAndExclusiveEndBoundary() {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        let first = MetadataScheduleClip(photographerID: photographer.id, name: "First", startsAt: day, endsAt: day.addingTimeInterval(900))
        let second = MetadataScheduleClip(photographerID: photographer.id, name: "Second", startsAt: first.endsAt, endsAt: day.addingTimeInterval(1_800))
        let otherTrack = MetadataScheduleClip(photographerID: UUID(), name: "Other", startsAt: day, endsAt: second.endsAt)
        coordinator.draft.clips = [otherTrack, first, second]
        coordinator.placePlayhead(on: photographer.id, at: first.endsAt)
        coordinator.selectedClipIDs = [first.id]
        coordinator.editClipAtPlayhead()
        XCTAssertEqual(coordinator.editingClipID, second.id)
        coordinator.editingClipID = nil
        coordinator.placePlayhead(on: photographer.id, at: second.endsAt)
        coordinator.editClipAtPlayhead()
        XCTAssertNil(coordinator.editingClipID)
    }

    func testKeyboardClipMovementRepeatsAndPreservesDurationAndPlayheadOffset() throws {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        coordinator.snapMinutes = 15
        let clip = MetadataScheduleClip(photographerID: photographer.id, name: "Move me", startsAt: day.addingTimeInterval(120), endsAt: day.addingTimeInterval(420))
        let overlapping = MetadataScheduleClip(photographerID: photographer.id, name: "Leave me", startsAt: day, endsAt: day.addingTimeInterval(7_200))
        coordinator.draft.clips = [overlapping, clip]
        coordinator.placePlayhead(on: photographer.id, at: clip.startsAt.addingTimeInterval(60))
        coordinator.selectedClipIDs = [clip.id]
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        coordinator.moveClipAtPlayhead(bySnapIntervals: -1)
        let moved = try XCTUnwrap(coordinator.draft.clips.first(where: { $0.id == clip.id }))
        XCTAssertEqual(moved.startsAt, clip.startsAt.addingTimeInterval(900))
        XCTAssertEqual(moved.endsAt, clip.endsAt.addingTimeInterval(900))
        XCTAssertEqual(coordinator.playhead?.date, moved.startsAt.addingTimeInterval(60))
        XCTAssertEqual(coordinator.draft.clips.first, overlapping)
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
        XCTAssertNil(coordinator.editingClipID)
        coordinator.placePlayhead(on: photographer.id, at: day.addingTimeInterval(8_000))
        let before = coordinator.draft
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.draft, before)
        XCTAssertEqual(coordinator.playhead?.date, day.addingTimeInterval(8_000))
    }

    func testKeyboardClipMovementFollowsAcrossMidnightAndClearsRange() throws {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: "")
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft.photographers = [photographer]
        let clip = MetadataScheduleClip(photographerID: photographer.id, name: "Move me", startsAt: day, endsAt: day.addingTimeInterval(3_600))
        coordinator.draft.clips = [clip]
        coordinator.placePlayhead(on: photographer.id, at: day)
        coordinator.rangeSelectionAnchor = day.addingTimeInterval(900)
        coordinator.moveClipAtPlayhead(bySnapIntervals: -1)
        XCTAssertEqual(coordinator.selectedDate, day.addingTimeInterval(-86_400))
        XCTAssertEqual(coordinator.playhead?.date, day.addingTimeInterval(-900))
        XCTAssertNil(coordinator.selectedTimeRange)
        XCTAssertTrue(coordinator.draft.photographerIDs(on: coordinator.selectedDate, calendar: calendar).contains(photographer.id))
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        XCTAssertEqual(coordinator.selectedDate, day)
        XCTAssertEqual(coordinator.draft.clips.first, clip)
    }

    func testDeleteAtPlayheadRemovesOnlyHighlightedClipAndKeepsPlayhead() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let photographerID = UUID()
        let first = MetadataScheduleClip(photographerID: photographerID, name: "First", startsAt: day, endsAt: day.addingTimeInterval(900))
        let target = MetadataScheduleClip(photographerID: photographerID, name: "Target", startsAt: day, endsAt: day.addingTimeInterval(900))
        let other = MetadataScheduleClip(photographerID: UUID(), name: "Other track", startsAt: day, endsAt: day.addingTimeInterval(900))
        coordinator.draft.clips = [first, target, other]
        coordinator.placePlayhead(on: photographerID, at: day)
        coordinator.selectedClipIDs = [target.id, other.id]
        XCTAssertEqual(coordinator.clipAtPlayhead?.id, target.id)
        coordinator.deleteClipAtPlayhead()
        XCTAssertEqual(coordinator.draft.clips, [first, other])
        XCTAssertEqual(coordinator.selectedClipIDs, [other.id])
        XCTAssertEqual(coordinator.playhead, TimelinePlayhead(photographerID: photographerID, date: day))

        // The remaining clip can also be deleted using only its playhead highlight.
        coordinator.deleteClipAtPlayhead()
        XCTAssertEqual(coordinator.draft.clips, [other])
        coordinator.deleteClipAtPlayhead()
        XCTAssertEqual(coordinator.draft.clips, [other])
    }

    func testUndoRedoDeletionRestoresClipsAndSelection() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let clip = MetadataScheduleClip(photographerID: UUID(), name: "Delete me", startsAt: day, endsAt: day.addingTimeInterval(900))
        coordinator.draft.clips = [clip]
        coordinator.placePlayhead(on: clip.photographerID, at: day)
        coordinator.deleteClipAtPlayhead()
        XCTAssertTrue(coordinator.canUndoTimelineEdit)
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [clip])
        XCTAssertEqual(coordinator.clipAtPlayhead?.id, clip.id)
        coordinator.redoTimelineEdit()
        XCTAssertTrue(coordinator.draft.clips.isEmpty)
        coordinator.undoTimelineEdit()
        coordinator.selectedClipIDs = [clip.id]
        coordinator.deleteSelectedClips()
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
        XCTAssertEqual(coordinator.draft.clips, [clip])
    }

    func testUndoRedoKeyboardMoveRestoresDayPlayheadAndTracks() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let clip = MetadataScheduleClip(photographerID: UUID(), name: "Move me", startsAt: day, endsAt: day.addingTimeInterval(900))
        coordinator.draft = MetadataAutomation(clips: [clip])
        let originalTracks = coordinator.draft.photographerTracks
        coordinator.placePlayhead(on: clip.photographerID, at: day)
        coordinator.moveClipAtPlayhead(bySnapIntervals: -1)
        let moved = coordinator.draft
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [clip])
        XCTAssertEqual(coordinator.draft.photographerTracks, originalTracks)
        XCTAssertEqual(coordinator.selectedDate, day)
        XCTAssertEqual(coordinator.playhead?.date, day)
        XCTAssertFalse(coordinator.canUndoTimelineEdit)
        coordinator.redoTimelineEdit()
        XCTAssertEqual(coordinator.draft, moved)
        XCTAssertEqual(coordinator.playhead?.date, day.addingTimeInterval(-900))
        XCTAssertEqual(coordinator.selectedDate, day.addingTimeInterval(-86_400))
    }

    func testUndoDragResizeAndEditorChangeAndInvalidateRedoOnNewEdit() throws {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let clip = MetadataScheduleClip(photographerID: UUID(), name: "Edit me", startsAt: day.addingTimeInterval(3_600), endsAt: day.addingTimeInterval(7_200))
        coordinator.draft = MetadataAutomation(clips: [clip])
        coordinator.moveClip(clip, by: 900, duplicating: false)
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [clip])
        XCTAssertTrue(coordinator.canRedoTimelineEdit)
        coordinator.resizeClip(clip, edge: .end, by: 900)
        XCTAssertFalse(coordinator.canRedoTimelineEdit)
        XCTAssertEqual(coordinator.draft.clips.first?.endsAt, clip.endsAt.addingTimeInterval(900))
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [clip])
        var edited = clip
        edited.endsAt = edited.endsAt.addingTimeInterval(1_800)
        coordinator.updateClip(edited)
        coordinator.draft.isEnabled = true
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [clip])
        XCTAssertTrue(coordinator.draft.isEnabled)
        coordinator.redoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [edited])
        coordinator.draft.clips = []
        XCTAssertFalse(coordinator.canUndoTimelineEdit)
        XCTAssertFalse(coordinator.canRedoTimelineEdit)
    }

    func testUndoGroupMoveIsOneOperation() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let first = MetadataScheduleClip(photographerID: UUID(), name: "First", startsAt: day, endsAt: day.addingTimeInterval(900))
        let second = MetadataScheduleClip(photographerID: UUID(), name: "Second", startsAt: day.addingTimeInterval(900), endsAt: day.addingTimeInterval(1_800))
        coordinator.draft = MetadataAutomation(clips: [first, second])
        coordinator.selectedClipIDs = [first.id, second.id]
        coordinator.moveClip(first, by: 900, duplicating: false)
        let moved = coordinator.draft.clips
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, [first, second])
        XCTAssertFalse(coordinator.canUndoTimelineEdit)
        coordinator.redoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips, moved)
    }

    func testTimelineUndoAndRedoPreserveMapWindowPositionChanges() {
        let calendar = utcCalendar
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        let jobID = UUID()
        coordinator.loadedJobID = jobID
        let clip = MetadataScheduleClip(photographerID: UUID(), name: "Move me", startsAt: day, endsAt: day.addingTimeInterval(900))
        coordinator.draft = MetadataAutomation(clips: [clip])
        coordinator.placePlayhead(on: clip.photographerID, at: day)
        coordinator.moveClipAtPlayhead(bySnapIntervals: 1)
        let newPosition = ScheduledGPSPosition(latitude: 59.92, longitude: 10.76)
        coordinator.applyExternalGPSPosition(newPosition, to: clip.id, jobID: jobID)
        XCTAssertTrue(coordinator.canUndoTimelineEdit)
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips.first?.startsAt, day)
        XCTAssertEqual(coordinator.draft.clips.first?.gpsPosition, newPosition)
        let redoneMapPosition = ScheduledGPSPosition(latitude: 59.91, longitude: 10.75)
        coordinator.applyExternalGPSPosition(redoneMapPosition, to: clip.id, jobID: jobID)
        XCTAssertTrue(coordinator.canRedoTimelineEdit)
        coordinator.redoTimelineEdit()
        XCTAssertEqual(coordinator.draft.clips.first?.startsAt, day.addingTimeInterval(900))
        XCTAssertEqual(coordinator.draft.clips.first?.gpsPosition, redoneMapPosition)
    }

    func testCopyAndPasteDayProgrammingPreservesTracksAndVisibleTimes() throws {
        let calendar = utcCalendar
        let firstPhotographerID = UUID()
        let secondPhotographerID = UUID()
        let sourceDay = date(2026, 8, 29, 0, 0, calendar: calendar)
        let targetDay = date(2026, 9, 1, 0, 0, calendar: calendar)
        let sourceClips = [
            MetadataScheduleClip(
                photographerID: firstPhotographerID,
                name: "Morning",
                startsAt: date(2026, 8, 29, 9, 0, calendar: calendar),
                endsAt: date(2026, 8, 29, 10, 0, calendar: calendar)
            ),
            MetadataScheduleClip(
                photographerID: secondPhotographerID,
                name: "From previous day",
                startsAt: date(2026, 8, 28, 23, 0, calendar: calendar),
                endsAt: date(2026, 8, 29, 1, 0, calendar: calendar)
            ),
            MetadataScheduleClip(
                photographerID: secondPhotographerID,
                name: "Into next day",
                startsAt: date(2026, 8, 29, 23, 30, calendar: calendar),
                endsAt: date(2026, 8, 30, 1, 0, calendar: calendar)
            ),
            MetadataScheduleClip(
                photographerID: firstPhotographerID,
                name: "Different day",
                startsAt: date(2026, 8, 30, 12, 0, calendar: calendar),
                endsAt: date(2026, 8, 30, 13, 0, calendar: calendar)
            ),
            MetadataScheduleClip(
                photographerID: firstPhotographerID,
                name: "Existing destination programming",
                startsAt: date(2026, 9, 1, 15, 0, calendar: calendar),
                endsAt: date(2026, 9, 1, 16, 0, calendar: calendar)
            ),
        ]
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)
        coordinator.draft.clips = sourceClips

        coordinator.copyAllProgramming(on: sourceDay)
        coordinator.pasteDayProgramming(to: targetDay)

        XCTAssertEqual(Array(coordinator.draft.clips.prefix(sourceClips.count)), sourceClips)
        let pasted = coordinator.draft.clips.filter { coordinator.selectedClipIDs.contains($0.id) }
            .sorted { $0.startsAt < $1.startsAt }
        XCTAssertEqual(pasted.count, 3)
        XCTAssertEqual(pasted.map(\.photographerID), [secondPhotographerID, firstPhotographerID, secondPhotographerID])
        XCTAssertEqual(pasted[0].startsAt, date(2026, 9, 1, 0, 0, calendar: calendar))
        XCTAssertEqual(pasted[0].endsAt, date(2026, 9, 1, 1, 0, calendar: calendar))
        XCTAssertEqual(pasted[1].startsAt, date(2026, 9, 1, 9, 0, calendar: calendar))
        XCTAssertEqual(pasted[1].endsAt, date(2026, 9, 1, 10, 0, calendar: calendar))
        XCTAssertEqual(pasted[2].startsAt, date(2026, 9, 1, 23, 30, calendar: calendar))
        XCTAssertEqual(pasted[2].endsAt, date(2026, 9, 2, 0, 0, calendar: calendar))
        XCTAssertTrue(Set(pasted.map(\.id)).isDisjoint(with: Set(sourceClips.map(\.id))))
        XCTAssertEqual(coordinator.selectedDate, targetDay)
        XCTAssertTrue(coordinator.programmedDays.contains(targetDay))
        XCTAssertNil(coordinator.playhead)
    }

    private func switchFixture(clipCount: Int = 2, realFolders: Bool = false, concurrencyController: SyncConcurrencyController = SyncConcurrencyController(), beforeSave: @escaping @Sendable () throws -> Void = {}) throws -> (URL, AppStore, JobRepository, MetadataProgrammingCoordinator, UUID, UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-switch-\(UUID())")
        let photographer = PhotographerProfile(name: "Example", filenamePrefix: "EX", creator: "Example", copyrightNotice: "")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var source = SyncJob(name: "Source job")
        source.isEnabled = false
        source.startsOnAppLaunch = false
        source.left = Endpoint(kind: .local, localPath: root.appendingPathComponent("input").path, bookmark: Data([1]))
        source.right = Endpoint(kind: .local, localPath: root.appendingPathComponent("output").path, bookmark: Data([1]))
        if realFolders {
            for path in [source.left.localPath, source.right.localPath] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            source.left.bookmark = try URL(fileURLWithPath: source.left.localPath).bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            source.right.bookmark = try URL(fileURLWithPath: source.right.localPath).bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        source.metadataAutomation = MetadataAutomation(isEnabled: true, photographers: [photographer], clips: (0..<clipCount).map {
            MetadataScheduleClip(photographerID: photographer.id, name: "Clip \($0)",
                startsAt: start.addingTimeInterval(Double($0 * 200)), endsAt: start.addingTimeInterval(Double($0 * 200 + 100)))
        })
        var target = source
        target.id = UUID()
        target.name = "Target job"
        target.metadataAutomation = nil
        let repository = JobRepository(fileURL: root.appendingPathComponent("jobs.json"), beforeSave: beforeSave)
        try repository.save([source, target])
        let store = AppStore(repository: repository,
            metadataPresetRepository: MetadataPresetRepository(fileURL: root.appendingPathComponent("presets.json")),
            photographerProfileRepository: PhotographerProfileRepository(fileURL: root.appendingPathComponent("photographers.json")),
            serverProfileRepository: ServerProfileRepository(fileURL: root.appendingPathComponent("servers.json")),
            metadataAuditRepository: MetadataAuditRepository(fileURL: root.appendingPathComponent("audit.json")),
            syncFailureRepository: SyncFailureRepository(fileURL: root.appendingPathComponent("failures.json")),
            sourceSignatureRepository: SourceSignatureRepository(fileURL: root.appendingPathComponent("signatures.json")),
            downloadManifestRepository: DownloadManifestRepository(fileURL: root.appendingPathComponent("manifest.json")),
            syncConcurrencyController: concurrencyController)
        let coordinator = MetadataProgrammingCoordinator()
        store.selectedJobID = source.id
        coordinator.loadSelectedJob(from: store)
        return (root, store, repository, coordinator, source.id, target.id)
    }

    func testDeletingClipsThenImmediatelySwitchingJobsPersistsTheOriginalJob() throws {
        for deleteAll in [false, true] {
            let (root, store, repository, coordinator, source, target) = try switchFixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let removed = deleteAll ? Set(coordinator.draft.clips.map(\.id)) : [coordinator.draft.clips[0].id]
            coordinator.selectedClipIDs = removed
            coordinator.deleteSelectedClips()
            coordinator.scheduleAutosave(in: store)
            // No delay: switch before the 600 ms autosave can execute.
            store.selectedJobID = target
            coordinator.loadSelectedJob(from: store)
            let saved = try XCTUnwrap(repository.load().first { $0.id == source }?.metadataAutomation)
            XCTAssertTrue(Set(saved.clips.map(\.id)).isDisjoint(with: removed))
            XCTAssertEqual(saved.clips.count, deleteAll ? 0 : 1)
            XCTAssertEqual(saved.isEnabled, !deleteAll)
            XCTAssertNil(saved.validationMessage)
            XCTAssertEqual(coordinator.loadedJobID, target)
            XCTAssertNil(try repository.load().first { $0.id == target }?.metadataAutomation)
            XCTAssertFalse(store.metadataDraftsBeingEdited.contains(source))
        }
    }

    func testDeletingLastClipAtPlayheadSavesBeforeAutosaveNotificationArrives() throws {
        let (root, store, repository, coordinator, source, target) = try switchFixture(clipCount: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = coordinator.draft.clips[0]
        coordinator.playhead = TimelinePlayhead(photographerID: clip.photographerID, date: clip.startsAt)
        coordinator.deleteClipAtPlayhead()
        // SwiftUI has not called scheduleAutosave yet.
        store.selectedJobID = target
        coordinator.loadSelectedJob(from: store)
        let saved = try XCTUnwrap(repository.load().first { $0.id == source }?.metadataAutomation)
        XCTAssertTrue(saved.clips.isEmpty)
        XCTAssertFalse(saved.isEnabled)
        XCTAssertEqual(coordinator.loadedJobID, target)
    }

    func testJobSwitchRetainsInvalidDraftInsteadOfDiscardingItsDeletion() throws {
        let (root, store, repository, coordinator, source, target) = try switchFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        coordinator.selectedClipIDs = [coordinator.draft.clips[0].id]
        coordinator.deleteSelectedClips()
        coordinator.draft.clips[0].name = ""
        let pending = coordinator.draft
        store.selectedJobID = target
        coordinator.loadSelectedJob(from: store)
        XCTAssertEqual(coordinator.loadedJobID, source)
        XCTAssertEqual(store.selectedJobID, source)
        XCTAssertEqual(coordinator.draft, pending)
        XCTAssertTrue(store.metadataDraftsBeingEdited.contains(source))
        XCTAssertNotNil(store.alertMessage)
        XCTAssertEqual(try repository.load().first { $0.id == source }?.metadataAutomation?.clips.count, 2)
        // A callback caused by restoring the selection must also retain the draft.
        coordinator.loadSelectedJob(from: store)
        XCTAssertEqual(coordinator.draft, pending)
    }

    func testWriteFailureKeepsDeletionOpenAndAllowsRetryBeforeSwitching() throws {
        let gate = MetadataDraftWriteFailure()
        let (root, store, repository, coordinator, source, target) = try switchFixture(beforeSave: { try gate.check() })
        defer { try? FileManager.default.removeItem(at: root) }
        coordinator.selectedClipIDs = [coordinator.draft.clips[0].id]
        coordinator.deleteSelectedClips()
        let pending = coordinator.draft
        gate.setFailing(true)
        store.selectedJobID = target
        coordinator.loadSelectedJob(from: store)
        XCTAssertEqual(store.selectedJobID, source)
        XCTAssertEqual(coordinator.loadedJobID, source)
        XCTAssertEqual(coordinator.draft, pending)
        XCTAssertTrue(store.metadataDraftsBeingEdited.contains(source))
        XCTAssertEqual(try repository.load().first { $0.id == source }?.metadataAutomation?.clips.count, 2)
        XCTAssertNotNil(store.alertMessage)
        gate.setFailing(false)
        store.selectedJobID = target
        coordinator.loadSelectedJob(from: store)
        XCTAssertEqual(coordinator.loadedJobID, target)
        XCTAssertEqual(try repository.load().first { $0.id == source }?.metadataAutomation?.clips, pending.clips)
        XCTAssertFalse(store.metadataDraftsBeingEdited.contains(source))
    }

    func testUndoLastClipDeletionRestoresAutomaticMetadataSetting() throws {
        let (root, _, _, coordinator, _, _) = try switchFixture(clipCount: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = coordinator.draft
        coordinator.selectedClipIDs = [before.clips[0].id]
        coordinator.deleteSelectedClips()
        XCTAssertFalse(coordinator.draft.isEnabled)
        coordinator.undoTimelineEdit()
        XCTAssertEqual(coordinator.draft, before)
        coordinator.redoTimelineEdit()
        XCTAssertTrue(coordinator.draft.clips.isEmpty)
        XCTAssertFalse(coordinator.draft.isEnabled)
    }

    func testCopiedDaySurvivesJobSwitchAndAddsItsMissingPhotographerTrack() throws {
        let calendar = utcCalendar
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("metadata-day-job-switch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let photographer = PhotographerProfile(
            name: "News desk",
            filenamePrefix: "ND",
            creator: "News desk",
            copyrightNotice: "Newsroom"
        )
        let sourceDay = date(2026, 9, 3, 0, 0, calendar: calendar)
        let targetDay = date(2026, 9, 4, 0, 0, calendar: calendar)
        let sourceClip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Morning assignment",
            startsAt: date(2026, 9, 3, 8, 30, calendar: calendar),
            endsAt: date(2026, 9, 3, 10, 0, calendar: calendar)
        )
        var sourceJob = SyncJob(name: "Source job")
        sourceJob.metadataAutomation = MetadataAutomation(
            photographers: [photographer],
            clips: [sourceClip]
        )
        let targetJob = SyncJob(name: "Target job")
        let repository = JobRepository(fileURL: root.appendingPathComponent("jobs.json"))
        try repository.save([sourceJob, targetJob])
        let store = AppStore(
            repository: repository,
            metadataPresetRepository: MetadataPresetRepository(
                fileURL: root.appendingPathComponent("presets.json")
            ),
            photographerProfileRepository: PhotographerProfileRepository(
                fileURL: root.appendingPathComponent("photographers.json")
            ),
            serverProfileRepository: ServerProfileRepository(
                fileURL: root.appendingPathComponent("servers.json")
            ),
            metadataAuditRepository: MetadataAuditRepository(
                fileURL: root.appendingPathComponent("audit.json")
            ),
            syncFailureRepository: SyncFailureRepository(
                fileURL: root.appendingPathComponent("failures.json")
            ),
            sourceSignatureRepository: SourceSignatureRepository(
                fileURL: root.appendingPathComponent("signatures.json")
            )
        )
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)

        store.selectedJobID = sourceJob.id
        coordinator.loadSelectedJob(from: store)
        coordinator.copyAllProgramming(on: sourceDay)

        store.selectedJobID = targetJob.id
        coordinator.loadSelectedJob(from: store)

        XCTAssertNotNil(coordinator.copiedDayProgramming)
        coordinator.pasteDayProgramming(to: targetDay)

        XCTAssertEqual(coordinator.draft.photographers, [photographer])
        let pasted = try XCTUnwrap(coordinator.draft.clips.first)
        XCTAssertEqual(pasted.photographerID, photographer.id)
        XCTAssertEqual(pasted.name, sourceClip.name)
        XCTAssertEqual(pasted.startsAt, date(2026, 9, 4, 8, 30, calendar: calendar))
        XCTAssertEqual(pasted.endsAt, date(2026, 9, 4, 10, 0, calendar: calendar))
        XCTAssertNil(coordinator.draft.validationMessage)
    }

    func testResizeCrossingMidnightWaitsForConfirmation() {
        let calendar = utcCalendar
        let photographerID = UUID()
        let clip = MetadataScheduleClip(
            photographerID: photographerID,
            name: "Late",
            startsAt: date(2026, 8, 29, 22, 0, calendar: calendar),
            endsAt: date(2026, 8, 29, 23, 30, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)
        coordinator.draft.clips = [clip]
        coordinator.snapMinutes = 15

        coordinator.resizeClip(clip, edge: .end, by: 60 * 60)

        XCTAssertEqual(coordinator.draft.clips, [clip])
        let pending = coordinator.pendingClipChange?.clip
        XCTAssertEqual(pending?.endsAt, date(2026, 8, 30, 0, 30, calendar: calendar))

        if let pending {
            coordinator.applyClipChange(pending)
        }
        XCTAssertEqual(coordinator.draft.clips.first?.endsAt, pending?.endsAt)
        XCTAssertEqual(coordinator.selectedClipIDs, [clip.id])
    }

    func testApplyingResizeIntoNextDayAddsPhotographerTrackThere() throws {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(
            name: "Night", filenamePrefix: "NGT", creator: "Night", copyrightNotice: ""
        )
        let firstDay = date(2026, 8, 29, 0, 0, calendar: calendar)
        let nextDay = date(2026, 8, 30, 0, 0, calendar: calendar)
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Late",
            startsAt: date(2026, 8, 29, 22, 0, calendar: calendar),
            endsAt: date(2026, 8, 29, 23, 30, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: firstDay, calendar: calendar)
        coordinator.draft = MetadataAutomation(photographers: [photographer], clips: [clip])

        coordinator.resizeClip(clip, edge: .end, by: 60 * 60)
        coordinator.applyClipChange(try XCTUnwrap(coordinator.pendingClipChange?.clip))

        XCTAssertEqual(coordinator.draft.photographerIDs(on: firstDay, calendar: calendar), [photographer.id])
        XCTAssertEqual(coordinator.draft.photographerIDs(on: nextDay, calendar: calendar), [photographer.id])
        coordinator.selectedDate = nextDay
        XCTAssertEqual(coordinator.timelinePhotographers.map(\.id), [photographer.id])
    }

    func testVerticalClipMoveChangesTrackAndKeepsTime() throws {
        let calendar = utcCalendar
        let first = PhotographerProfile(
            name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: ""
        )
        let second = PhotographerProfile(
            name: "Second", filenamePrefix: "TWO", creator: "Second", copyrightNotice: ""
        )
        let start = date(2026, 8, 29, 9, 0, calendar: calendar)
        let clip = MetadataScheduleClip(
            photographerID: first.id,
            name: "Assignment",
            startsAt: start,
            endsAt: start.addingTimeInterval(3_600)
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: start, calendar: calendar)
        coordinator.draft = MetadataAutomation(photographers: [first, second], clips: [clip])
        coordinator.draft.addPhotographerTrack(second.id, on: start, calendar: calendar)

        coordinator.moveClip(clip, by: 0, trackOffset: 1, duplicating: false)

        let moved = try XCTUnwrap(coordinator.draft.clips.first)
        XCTAssertEqual(moved.photographerID, second.id)
        XCTAssertEqual(moved.startsAt, clip.startsAt)
        XCTAssertEqual(moved.endsAt, clip.endsAt)
        XCTAssertEqual(coordinator.selectedPhotographerID, second.id)
    }

    func testDraggingSelectedClipMovesWholeGroupAndClampsTrackOffset() throws {
        let calendar = utcCalendar
        let first = PhotographerProfile(
            name: "First", filenamePrefix: "ONE", creator: "First", copyrightNotice: ""
        )
        let second = PhotographerProfile(
            name: "Second", filenamePrefix: "TWO", creator: "Second", copyrightNotice: ""
        )
        let third = PhotographerProfile(
            name: "Third", filenamePrefix: "THR", creator: "Third", copyrightNotice: ""
        )
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let firstClip = MetadataScheduleClip(
            photographerID: first.id,
            name: "First assignment",
            startsAt: date(2026, 8, 29, 9, 0, calendar: calendar),
            endsAt: date(2026, 8, 29, 10, 0, calendar: calendar)
        )
        let secondClip = MetadataScheduleClip(
            photographerID: second.id,
            name: "Second assignment",
            startsAt: date(2026, 8, 29, 11, 30, calendar: calendar),
            endsAt: date(2026, 8, 29, 12, 0, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft = MetadataAutomation(
            photographers: [first, second, third],
            clips: [firstClip, secondClip]
        )
        coordinator.draft.addPhotographerTrack(third.id, on: day, calendar: calendar)
        coordinator.selectedClipIDs = [firstClip.id, secondClip.id]
        coordinator.snapMinutes = 15

        coordinator.moveClip(firstClip, by: 22 * 60, trackOffset: 2, duplicating: false)

        let movedFirst = try XCTUnwrap(coordinator.draft.clips.first(where: { $0.id == firstClip.id }))
        let movedSecond = try XCTUnwrap(coordinator.draft.clips.first(where: { $0.id == secondClip.id }))
        XCTAssertEqual(movedFirst.startsAt, date(2026, 8, 29, 9, 15, calendar: calendar))
        XCTAssertEqual(movedSecond.startsAt, date(2026, 8, 29, 11, 45, calendar: calendar))
        XCTAssertEqual(movedFirst.photographerID, second.id)
        XCTAssertEqual(movedSecond.photographerID, third.id)
        XCTAssertEqual(coordinator.selectedClipIDs, [firstClip.id, secondClip.id])
        XCTAssertEqual(coordinator.selectedPhotographerID, second.id)
        XCTAssertEqual(coordinator.selectedPhotographerIDs, [second.id, third.id])
    }

    func testLinkedBoundaryResizeUpdatesBothClipsAtomically() throws {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(
            name: "Photographer", filenamePrefix: "PHT", creator: "Photographer", copyrightNotice: ""
        )
        let day = date(2026, 8, 29, 0, 0, calendar: calendar)
        let leading = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Leading",
            startsAt: date(2026, 8, 29, 9, 0, calendar: calendar),
            endsAt: date(2026, 8, 29, 10, 0, calendar: calendar)
        )
        let trailing = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Trailing",
            startsAt: leading.endsAt,
            endsAt: date(2026, 8, 29, 11, 0, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: day, calendar: calendar)
        coordinator.draft = MetadataAutomation(
            photographers: [photographer],
            clips: [leading, trailing]
        )
        coordinator.snapMinutes = 15

        coordinator.resizeBoundary(between: leading, and: trailing, by: -18 * 60)

        let changedLeading = try XCTUnwrap(coordinator.draft.clips.first(where: { $0.id == leading.id }))
        let changedTrailing = try XCTUnwrap(coordinator.draft.clips.first(where: { $0.id == trailing.id }))
        let expectedBoundary = date(2026, 8, 29, 9, 45, calendar: calendar)
        XCTAssertEqual(changedLeading.endsAt, expectedBoundary)
        XCTAssertEqual(changedTrailing.startsAt, expectedBoundary)
        XCTAssertEqual(coordinator.selectedClipIDs, [leading.id])
    }

    func testRemovingTrackFromOneDayPreservesSpanningClipOnOtherDays() {
        let calendar = utcCalendar
        let photographer = PhotographerProfile(
            name: "Travel", filenamePrefix: "TRV", creator: "Travel", copyrightNotice: ""
        )
        let selectedDay = date(2026, 8, 30, 0, 0, calendar: calendar)
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Multi-day",
            startsAt: date(2026, 8, 29, 23, 0, calendar: calendar),
            endsAt: date(2026, 8, 31, 1, 0, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(selectedDate: selectedDay, calendar: calendar)
        coordinator.draft = MetadataAutomation(photographers: [photographer], clips: [clip])

        coordinator.removePhotographer(photographer)

        let remaining = coordinator.draft.clips.sorted { $0.startsAt < $1.startsAt }
        XCTAssertEqual(remaining.count, 2)
        XCTAssertEqual(remaining[0].startsAt, clip.startsAt)
        XCTAssertEqual(remaining[0].endsAt, selectedDay)
        XCTAssertEqual(remaining[1].startsAt, date(2026, 8, 31, 0, 0, calendar: calendar))
        XCTAssertEqual(remaining[1].endsAt, clip.endsAt)
        XCTAssertTrue(coordinator.draft.photographerIDs(on: selectedDay, calendar: calendar).isEmpty)
        XCTAssertEqual(
            coordinator.draft.photographerIDs(on: clip.startsAt, calendar: calendar),
            [photographer.id]
        )
    }

    func testOptionMoveDuplicatesClipAndKeepsOriginal() throws {
        let calendar = utcCalendar
        let photographerID = UUID()
        let clip = MetadataScheduleClip(
            photographerID: photographerID,
            name: "Original",
            startsAt: date(2026, 8, 29, 9, 0, calendar: calendar),
            endsAt: date(2026, 8, 29, 10, 0, calendar: calendar)
        )
        let coordinator = MetadataProgrammingCoordinator(calendar: calendar)
        coordinator.draft.clips = [clip]
        coordinator.snapMinutes = 15

        coordinator.moveClip(clip, by: 90 * 60, duplicating: true)

        XCTAssertEqual(coordinator.draft.clips.count, 2)
        XCTAssertEqual(coordinator.draft.clips.first, clip)
        let duplicate = try XCTUnwrap(coordinator.draft.clips.last)
        XCTAssertNotEqual(duplicate.id, clip.id)
        XCTAssertEqual(duplicate.startsAt, date(2026, 8, 29, 10, 30, calendar: calendar))
        XCTAssertEqual(duplicate.endsAt, date(2026, 8, 29, 11, 30, calendar: calendar))
        XCTAssertEqual(coordinator.selectedClipIDs, [duplicate.id])
    }

    func testPreviewPublishesInjectedResultAndClearsLoadingState() async {
        let expected = MetadataPreviewResult(items: [])
        let coordinator = MetadataProgrammingCoordinator { _, _, _, _ in
            MetadataProgrammingPreview(folderName: "Synced Files", result: expected)
        }
        coordinator.draft = previewAutomation()
        let job = previewJob()
        coordinator.loadedJobID = job.id

        coordinator.previewConfiguredLocalFolder(for: job)
        await waitForPreview(coordinator)

        XCTAssertFalse(coordinator.isPreviewingMetadata)
        XCTAssertEqual(coordinator.metadataPreviewFolderName, "Synced Files")
        XCTAssertEqual(coordinator.metadataPreview, expected)
        XCTAssertNil(coordinator.metadataPreviewError)
    }

    func testPreviewFailurePublishesErrorAndClearsLoadingState() async {
        let coordinator = MetadataProgrammingCoordinator { _, _, _, _ in
            throw PreviewFailure.expected
        }
        coordinator.draft = previewAutomation()
        let job = previewJob()
        coordinator.loadedJobID = job.id

        coordinator.previewConfiguredLocalFolder(for: job)
        await waitForPreview(coordinator)

        XCTAssertFalse(coordinator.isPreviewingMetadata)
        XCTAssertNil(coordinator.metadataPreview)
        XCTAssertNotNil(coordinator.metadataPreviewError)
    }

    func testPreviewRejectsUnavailableSavedRecognitionWithoutInvokingOperation() async {
        let calls = PreviewCallCounter()
        let coordinator = MetadataProgrammingCoordinator { _, _, _, _ in
            await calls.increment()
            return MetadataProgrammingPreview(folderName: "Unexpected", result: .init(items: []))
        }
        var job = previewJob()
        job.metadataFaceRecognition = .init()
        coordinator.loadedJobID = job.id

        XCTAssertFalse(coordinator.canPreviewMetadata(for: job))
        XCTAssertTrue(coordinator.previewHelp(for: job).contains("cannot run"))
        coordinator.previewConfiguredLocalFolder(for: job)
        await Task.yield()

        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
        XCTAssertFalse(coordinator.isPreviewingMetadata)
        XCTAssertNil(coordinator.metadataPreview)
    }

    func testPreviewPassesAdmittedRecognitionContextToOperation() async throws {
        let expectedContext = try previewFaceContext()
        let received = PreviewContextCapture()
        let coordinator = MetadataProgrammingCoordinator { _, _, _, context in
            await received.set(context)
            return MetadataProgrammingPreview(folderName: "Recognized", result: .init(items: []))
        }
        coordinator.draft = previewAutomation()
        var job = previewJob()
        job.metadataFaceRecognition = .init()
        coordinator.loadedJobID = job.id

        XCTAssertTrue(coordinator.canPreviewMetadata(
            for: job,
            faceRecognitionRuntimeAvailable: true
        ))
        coordinator.previewConfiguredLocalFolder(
            for: job,
            faceRecognitionContext: expectedContext
        )
        await waitForPreview(coordinator)

        let capturedContext = await received.value
        XCTAssertNotNil(capturedContext)
        XCTAssertEqual(coordinator.metadataPreviewFolderName, "Recognized")
    }

    func testReplacementPreviewIgnoresCancelledRequest() async {
        let previews = PreviewSequence()
        let coordinator = MetadataProgrammingCoordinator { _, _, _, _ in
            try await previews.next()
        }
        coordinator.draft = previewAutomation()
        let job = previewJob()
        coordinator.loadedJobID = job.id

        coordinator.previewConfiguredLocalFolder(for: job)
        await previews.waitUntilStarted()
        coordinator.previewConfiguredLocalFolder(for: job)
        await waitForPreview(coordinator)

        XCTAssertFalse(coordinator.isPreviewingMetadata)
        XCTAssertEqual(coordinator.metadataPreviewFolderName, "Current")
        XCTAssertNil(coordinator.metadataPreviewError)
    }

    func testReprocessPresentationDescribesSelectedClip() {
        let photographerID = UUID()
        let clip = MetadataScheduleClip(
            photographerID: photographerID,
            name: "Morning desk",
            startsAt: Date(),
            endsAt: Date().addingTimeInterval(3_600)
        )
        let coordinator = MetadataProgrammingCoordinator()
        coordinator.draft.clips = [clip]
        coordinator.pendingReprocessScope = .clip(clip.id)

        XCTAssertEqual(coordinator.reprocessActionTitle, "Reprocess Clip’s Files")
        XCTAssertTrue(coordinator.reprocessConfirmationMessage(for: nil).contains("“Morning desk” clip"))
        XCTAssertTrue(coordinator.reprocessConfirmationMessage(for: nil).contains("stale or incomplete files"))

        coordinator.reprocessFilter = .all
        XCTAssertTrue(coordinator.reprocessConfirmationMessage(for: nil).contains("all matching files"))

        let preflight = MetadataReprocessPreflight(
            scanned: 8,
            ready: 3,
            skipped: 4,
            failed: 1,
            conflicts: ["edited.jpg"]
        )
        let message = coordinator.reprocessConfirmationMessage(for: nil, preflight: preflight)
        XCTAssertTrue(message.contains("Preflight checked 8 files"))
        XCTAssertTrue(message.contains("3 ready to update"))
        XCTAssertTrue(message.contains("1 edited output was found"))
    }

    private func waitForPreview(_ coordinator: MetadataProgrammingCoordinator) async {
        for _ in 0..<100 where coordinator.isPreviewingMetadata {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func previewJob() -> SyncJob {
        var job = SyncJob()
        job.right = Endpoint(
            kind: .local,
            localPath: "/tmp/preview",
            bookmark: Data([1])
        )
        job.direction = .leftToRight
        return job
    }

    private func previewAutomation() -> MetadataAutomation {
        let photographer = PhotographerProfile(
            name: "Preview",
            filenamePrefix: "PRE",
            creator: "Preview",
            copyrightNotice: ""
        )
        return MetadataAutomation(
            photographers: [photographer],
            clips: [MetadataScheduleClip(
                photographerID: photographer.id,
                name: "Preview",
                startsAt: Date(timeIntervalSince1970: 1_700_000_000),
                endsAt: Date(timeIntervalSince1970: 1_700_003_600)
            )]
        )
    }

    private func previewFaceContext() throws -> MetadataFaceRecognitionContext {
        var values = [Float](repeating: 0, count: FaceRecognitionEmbedding.dimension)
        values[0] = 1
        let embedding = try FaceRecognitionEmbedding(validatingNormalized: values)
        let gallery = try FaceRecognitionGallery(people: [
            try FaceRecognitionPerson(id: UUID(), name: "Preview", examples: [embedding]),
        ])
        let service = FaceRecognitionAnalysisService { _, _ in [] }
        return try MetadataFaceRecognitionContext(
            service: service,
            gallery: gallery,
            libraryRevision: String(repeating: "a", count: 64),
            runtimeRevision: String(repeating: "b", count: 64),
            acceptancePolicy: .init(
                maximumCosineDistance: 0.5,
                minimumRunnerUpGap: 0.1,
                minimumCaptureQuality: 0.5,
                unavailableQualityPolicy: .reject
            )
        )
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        calendar: Calendar
    ) -> Date {
        calendar.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        ))!
    }
}

private enum PreviewFailure: Error {
    case expected
}

private actor PreviewCallCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor PreviewContextCapture {
    private(set) var value: MetadataFaceRecognitionContext?
    func set(_ value: MetadataFaceRecognitionContext?) { self.value = value }
}

private actor PreviewSequence {
    private var invocation = 0

    func waitUntilStarted() async {
        while invocation == 0 {
            await Task.yield()
        }
    }

    func next() async throws -> MetadataProgrammingPreview {
        invocation += 1
        if invocation == 1 {
            try await Task.sleep(for: .seconds(10))
            return MetadataProgrammingPreview(
                folderName: "Stale",
                result: MetadataPreviewResult(items: [])
            )
        }
        return MetadataProgrammingPreview(
            folderName: "Current",
            result: MetadataPreviewResult(items: [])
        )
    }
}

private final class MetadataDraftWriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }
    func check() throws {
        if lock.withLock({ failing }) { throw CocoaError(.fileWriteUnknown) }
    }
}
