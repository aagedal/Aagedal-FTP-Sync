import Foundation
import XCTest
@testable import AagedalFTPSync

@MainActor
final class SyncSchedulerTests: XCTestCase {
    func testRecoveryPausesEnabledScheduleAndExplicitRetryRestartsIt() async throws {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        var job = SyncJob(name: "Recovery review")
        job.isEnabled = true
        job.intervalSeconds = 0.01
        delegate.jobs[job.id] = job
        delegate.immediateAttempts = [.recoveryRequired("Keep retained originals")]
        delegate.recoveryPause = { jobID in
            XCTAssertFalse(scheduler.isBusy(jobID))
        }
        scheduler.restart(with: [job])
        defer { scheduler.cancelAll() }

        let paused = await eventually { delegate.recoveryPausedJobIDs == [job.id] }
        XCTAssertTrue(paused)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(delegate.performCallCount, 1)
        XCTAssertTrue(delegate.nextRunEvents.isEmpty)
        XCTAssertTrue(delegate.stoppedJobIDs.isEmpty)

        delegate.immediateAttempts = [.succeeded, .recoveryRequired("Still needs review")]
        scheduler.runNow(job)
        let pausedAgain = await eventually { delegate.recoveryPausedJobIDs.count == 2 }
        XCTAssertTrue(pausedAgain)
        XCTAssertEqual(delegate.performCallCount, 3)
        XCTAssertEqual(delegate.nextRunEvents.count, 1)
        guard case .succeeded = delegate.nextRunEvents.first?.attempt else {
            return XCTFail("Explicit retry must resume normal polling after success")
        }
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testOldRecoveryCompletionCannotPauseReplacementSchedule() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        delegate.blocksAttempts = true
        var job = SyncJob(name: "Replacement")
        job.isEnabled = true
        delegate.jobs[job.id] = job
        scheduler.restart(with: [job])
        let firstStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(firstStarted)
        scheduler.restart(with: [job])
        let secondStarted = await eventually { delegate.performCallCount == 2 }
        XCTAssertTrue(secondStarted)

        delegate.resumeBlockedAttempt(returning: .recoveryRequired("Old request"))
        let oldFinished = await eventually { delegate.finishedPerformCount == 1 }
        XCTAssertTrue(oldFinished)
        XCTAssertTrue(scheduler.isBusy(job.id))
        XCTAssertTrue(delegate.recoveryPausedJobIDs.isEmpty)

        delegate.resumeBlockedAttempt(returning: .recoveryRequired("Current request"))
        let paused = await eventually { delegate.recoveryPausedJobIDs == [job.id] }
        XCTAssertTrue(paused)
        XCTAssertFalse(scheduler.isBusy(job.id))
        scheduler.cancelAll()
    }

    func testRecoveryClassificationSurvivesNestedPartialResultsWithoutParsingText() {
        let error = AppError.recoveryRequired("Retained fixture")
        let partial = SyncResult(transferred: 2, deleted: 1)
        let wrapped = SyncRunFailure(SyncRunFailure(error, partialResult: partial), partialResult: partial)
        XCTAssertTrue(AppError.requiresRecovery(wrapped))
        XCTAssertEqual(wrapped.partialResult, partial)
        XCTAssertEqual(SyncLogFailureCategory.classify(error), .transfer)
        XCTAssertFalse(AppError.requiresRecovery(AppError.transferFailed(error.localizedDescription)))
        XCTAssertFalse(AppError.requiresRecovery(CancellationError()))
    }

    func testMissingSourceFilesKeepNormalPollingInterval() async throws {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        var job = SyncJob(name: "Server cleanup")
        job.isEnabled = true
        job.intervalSeconds = 0.05
        delegate.jobs[job.id] = job
        delegate.immediateAttempts = [.sourceFilesFailed("Gone"), .sourceFilesFailed("Also gone")]
        let startedAt = Date()
        scheduler.restart(with: [job])
        defer { scheduler.cancel(job.id) }

        let scheduled = await eventually { delegate.nextRunEvents.count >= 2 }
        XCTAssertTrue(scheduled)
        for event in delegate.nextRunEvents.prefix(2) {
            guard case .sourceFilesFailed = event.attempt else {
                return XCTFail("The missed-file report must accompany the next poll")
            }
            XCTAssertLessThan(event.date.timeIntervalSince(startedAt), 1)
        }
    }

    func testDisabledRunNowStaysBusyUntilManualAttemptCompletesAndIgnoresDuplicateRequest() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        delegate.blocksAttempts = true
        scheduler.delegate = delegate
        var job = SyncJob(name: "Manual")
        job.isEnabled = false

        scheduler.runNow(job)
        scheduler.runNow(job)

        XCTAssertTrue(scheduler.isBusy(job.id))
        let attemptStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(attemptStarted)
        XCTAssertEqual(delegate.performedJobIDs, [job.id])

        delegate.resumeBlockedAttempt(returning: .succeeded)

        let attemptFinished = await eventually { !scheduler.isBusy(job.id) }
        XCTAssertTrue(attemptFinished)
        XCTAssertFalse(scheduler.isRunning(job.id))
    }

    func testEnabledFailurePublishesRetryDateWithoutWaitingForRetryInterval() async throws {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        var job = SyncJob(name: "Scheduled retry")
        job.isEnabled = true
        job.intervalSeconds = 2
        delegate.jobs[job.id] = job
        delegate.immediateAttempts = [.failed("Offline")]
        let startedAt = Date()

        scheduler.restart(with: [job])

        XCTAssertTrue(scheduler.isBusy(job.id))
        let retryWasScheduled = await eventually { delegate.nextRunEvents.count == 1 }
        XCTAssertTrue(retryWasScheduled)
        let event = try XCTUnwrap(delegate.nextRunEvents.first)
        XCTAssertEqual(event.jobID, job.id)
        guard case .failed(let message) = event.attempt else {
            return XCTFail("Expected a failed attempt to schedule the retry.")
        }
        XCTAssertEqual(message, "Offline")
        XCTAssertGreaterThanOrEqual(event.date.timeIntervalSince(startedAt), 1.8)
        XCTAssertLessThan(event.date.timeIntervalSince(startedAt), 2.5)
        XCTAssertEqual(delegate.performCallCount, 1)

        scheduler.cancel(job.id)

        XCTAssertFalse(scheduler.isBusy(job.id))
        XCTAssertEqual(delegate.performCallCount, 1)
    }

    func testRejectedManualAttemptNotifiesDelegateAfterBusyStateClears() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        delegate.immediateAttempts = [.failed("Retained recovery requires reconciliation")]
        delegate.manualCompletion = { jobID in
            XCTAssertFalse(scheduler.isBusy(jobID))
        }
        var job = SyncJob(name: "Rejected manual sync")
        job.isEnabled = false

        scheduler.runNow(job)
        let finished = await eventually { delegate.finishedManualJobIDs == [job.id] }
        XCTAssertTrue(finished)
        XCTAssertFalse(scheduler.isBusy(job.id))
        scheduler.runNow(job)
        let retried = await eventually { delegate.finishedManualJobIDs.count == 2 }
        XCTAssertTrue(retried)
        XCTAssertEqual(delegate.performedJobIDs, [job.id, job.id])
    }

    func testCancelledManualAttemptCannotNotifyCompletionForItsReplacement() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        delegate.blocksAttempts = true
        delegate.manualCompletion = { jobID in
            XCTAssertFalse(scheduler.isBusy(jobID))
        }
        var job = SyncJob(name: "Replaced manual sync")
        job.isEnabled = false
        scheduler.runNow(job)
        let firstStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(firstStarted)
        scheduler.cancel(job.id)
        scheduler.runNow(job)
        let secondStarted = await eventually { delegate.performCallCount == 2 }
        XCTAssertTrue(secondStarted)

        delegate.resumeBlockedAttempt(returning: .cancelled)
        let oldFinished = await eventually { delegate.finishedPerformCount == 1 }
        XCTAssertTrue(oldFinished)
        XCTAssertTrue(scheduler.isBusy(job.id))
        XCTAssertTrue(delegate.finishedManualJobIDs.isEmpty)

        delegate.resumeBlockedAttempt(returning: .succeeded)
        let replacementFinished = await eventually { delegate.finishedManualJobIDs == [job.id] }
        XCTAssertTrue(replacementFinished)
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testRestartAndExplicitCancelReleaseScheduledBusyState() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        delegate.blocksAttempts = true
        scheduler.delegate = delegate
        var job = SyncJob(name: "Restart cleanup")
        job.isEnabled = true
        delegate.jobs[job.id] = job

        scheduler.restart(with: [job])
        let firstAttemptStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(firstAttemptStarted)
        XCTAssertTrue(scheduler.isBusy(job.id))

        scheduler.restart(with: [])
        delegate.resumeBlockedAttempt(returning: .cancelled)

        let restartFinished = await eventually { !scheduler.isBusy(job.id) }
        XCTAssertTrue(restartFinished)

        scheduler.restart(with: [job])
        let secondAttemptStarted = await eventually { delegate.performCallCount == 2 }
        XCTAssertTrue(secondAttemptStarted)
        XCTAssertTrue(scheduler.isBusy(job.id))

        scheduler.cancel(job.id)

        XCTAssertFalse(scheduler.isBusy(job.id))
        delegate.resumeBlockedAttempt(returning: .cancelled)
        await Task.yield()
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testBeginRunningRejectsDuplicateOwnershipAndPreventsRunNow() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        var job = SyncJob(name: "Already running")
        job.isEnabled = false

        XCTAssertTrue(scheduler.beginRunning(job.id))
        XCTAssertFalse(scheduler.beginRunning(job.id))
        XCTAssertTrue(scheduler.isRunning(job.id))
        XCTAssertTrue(scheduler.isBusy(job.id))

        scheduler.runNow(job)
        await Task.yield()

        XCTAssertEqual(delegate.performCallCount, 0)
        scheduler.endRunning(job.id)
        XCTAssertFalse(scheduler.isRunning(job.id))
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testCancellingManualRequestBeforeItStartsDoesNotInvokeDelegate() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        scheduler.delegate = delegate
        var job = SyncJob(name: "Cancelled manual request")
        job.isEnabled = false

        scheduler.runNow(job)
        scheduler.cancel(job.id)
        await Task.yield()

        XCTAssertEqual(delegate.performCallCount, 0)
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testTriggerRunRunsDisabledJobImmediatelyAndCoalescesFollowUpWhileBusy() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        delegate.blocksAttempts = true
        scheduler.delegate = delegate
        var job = SyncJob(name: "Chained upload")
        job.isEnabled = false

        scheduler.triggerRun(job)
        let firstStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(firstStarted)
        XCTAssertTrue(scheduler.isBusy(job.id))

        // Trigger multiple times while busy — should coalesce into a single follow-up pass.
        scheduler.triggerRun(job)
        scheduler.triggerRun(job)

        delegate.resumeBlockedAttempt(returning: .succeeded)
        let secondStarted = await eventually { delegate.performCallCount == 2 }
        XCTAssertTrue(secondStarted)

        delegate.resumeBlockedAttempt(returning: .succeeded)
        let finished = await eventually { delegate.finishedManualJobIDs == [job.id] }
        XCTAssertTrue(finished)
        XCTAssertEqual(delegate.performCallCount, 2)
        XCTAssertFalse(scheduler.isBusy(job.id))
    }

    func testTriggerRunCoalescesFollowUpOnScheduledJobWithoutWaitingForInterval() async {
        let scheduler = SyncScheduler()
        let delegate = SyncSchedulerDelegateSpy()
        delegate.blocksAttempts = true
        scheduler.delegate = delegate
        var job = SyncJob(name: "Scheduled chained upload")
        job.isEnabled = true
        job.intervalSeconds = 300
        delegate.jobs[job.id] = job

        scheduler.restart(with: [job])
        let firstStarted = await eventually { delegate.performCallCount == 1 }
        XCTAssertTrue(firstStarted)

        // Trigger while active run is in progress -> should run a second pass immediately instead of sleeping 300s.
        scheduler.triggerRun(job)
        delegate.resumeBlockedAttempt(returning: .succeeded)

        let secondStarted = await eventually { delegate.performCallCount == 2 }
        XCTAssertTrue(secondStarted)

        scheduler.cancelAll()
        delegate.resumeBlockedAttempt(returning: .cancelled)
        let stopped = await eventually { !scheduler.isBusy(job.id) }
        XCTAssertTrue(stopped)
    }

    private func eventually(
        attempts: Int = 100,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }
}

@MainActor
final class SyncFailureNotificationCoordinatorTests: XCTestCase {
    func testFirstFailureNotifiesAndIdenticalRetriesStayQuiet() {
        let delivery = SyncFailureNotificationDeliverySpy()
        let clock = SyncFailureNotificationClock()
        let coordinator = SyncFailureNotificationCoordinator(
            delivery: delivery,
            minimumNotificationInterval: 15 * 60,
            now: { clock.now }
        )
        let jobID = UUID()

        coordinator.recordFailure(jobID: jobID, jobName: "  Newsroom  ", message: "Offline")
        clock.now = clock.now.addingTimeInterval(60 * 60)
        coordinator.recordFailure(jobID: jobID, jobName: "Newsroom", message: "Offline")

        XCTAssertEqual(delivery.notifications, [
            SyncFailureNotification(jobID: jobID, jobName: "Newsroom")
        ])
    }

    func testChangedFailureIsThrottledUntilMinimumIntervalPasses() {
        let delivery = SyncFailureNotificationDeliverySpy()
        let clock = SyncFailureNotificationClock()
        let coordinator = SyncFailureNotificationCoordinator(
            delivery: delivery,
            minimumNotificationInterval: 15 * 60,
            now: { clock.now }
        )
        let jobID = UUID()

        coordinator.recordFailure(jobID: jobID, jobName: "Wire", message: "Offline")
        clock.now = clock.now.addingTimeInterval(14 * 60)
        coordinator.recordFailure(jobID: jobID, jobName: "Wire", message: "Login failed")
        clock.now = clock.now.addingTimeInterval(60)
        coordinator.recordFailure(jobID: jobID, jobName: "Wire", message: "Login failed")

        XCTAssertEqual(delivery.notifications.count, 2)
    }

    func testSuccessRearmsFailureTransition() {
        let delivery = SyncFailureNotificationDeliverySpy()
        let clock = SyncFailureNotificationClock()
        let coordinator = SyncFailureNotificationCoordinator(
            delivery: delivery,
            minimumNotificationInterval: 15 * 60,
            now: { clock.now }
        )
        let jobID = UUID()

        coordinator.recordFailure(jobID: jobID, jobName: "Archive", message: "Offline")
        coordinator.recordSuccess(jobID: jobID)
        coordinator.recordFailure(jobID: jobID, jobName: "Archive", message: "Offline")

        XCTAssertEqual(delivery.notifications.count, 2)
    }

    func testFailuresAreThrottledIndependentlyPerJobAndBlankNamesAreSafe() {
        let delivery = SyncFailureNotificationDeliverySpy()
        let coordinator = SyncFailureNotificationCoordinator(delivery: delivery)
        let firstJobID = UUID()
        let secondJobID = UUID()

        coordinator.recordFailure(jobID: firstJobID, jobName: "First", message: "Offline")
        coordinator.recordFailure(jobID: secondJobID, jobName: "   ", message: "Offline")

        XCTAssertEqual(delivery.notifications, [
            SyncFailureNotification(jobID: firstJobID, jobName: "First"),
            SyncFailureNotification(jobID: secondJobID, jobName: "Unnamed job"),
        ])
        XCTAssertTrue(delivery.notifications.allSatisfy { !$0.identifier.contains("Offline") })
    }
}

@MainActor
private final class SyncSchedulerDelegateSpy: SyncSchedulerDelegate {
    struct NextRunEvent {
        let jobID: UUID
        let date: Date
        let attempt: SyncAttempt
    }

    var jobs: [UUID: SyncJob] = [:]
    var immediateAttempts: [SyncAttempt] = []
    var blocksAttempts = false
    private(set) var performedJobIDs: [UUID] = []
    private(set) var stoppedJobIDs: [UUID] = []
    private(set) var nextRunEvents: [NextRunEvent] = []
    private(set) var finishedManualJobIDs: [UUID] = []
    private(set) var recoveryPausedJobIDs: [UUID] = []
    private(set) var finishedPerformCount = 0
    var manualCompletion: ((UUID) -> Void)?
    var recoveryPause: ((UUID) -> Void)?
    private var blockedContinuations: [CheckedContinuation<SyncAttempt, Never>] = []

    var performCallCount: Int { performedJobIDs.count }

    func syncSchedulerJob(_ jobID: UUID) -> SyncJob? {
        jobs[jobID]
    }

    func syncSchedulerPerformSync(_ jobID: UUID) async -> SyncAttempt {
        performedJobIDs.append(jobID)
        defer { finishedPerformCount += 1 }
        if !immediateAttempts.isEmpty {
            return immediateAttempts.removeFirst()
        }
        guard blocksAttempts else { return .skipped }
        return await withCheckedContinuation { continuation in
            blockedContinuations.append(continuation)
        }
    }

    func syncSchedulerDidFinishManualSync(_ jobID: UUID) {
        finishedManualJobIDs.append(jobID)
        manualCompletion?(jobID)
    }

    func syncSchedulerDidStop(_ jobID: UUID) {
        stoppedJobIDs.append(jobID)
    }

    func syncSchedulerDidPauseForRecovery(_ jobID: UUID) {
        recoveryPausedJobIDs.append(jobID)
        recoveryPause?(jobID)
    }

    func syncScheduler(
        _ jobID: UUID,
        scheduledNextRunAt date: Date,
        after attempt: SyncAttempt
    ) {
        nextRunEvents.append(NextRunEvent(jobID: jobID, date: date, attempt: attempt))
    }

    func resumeBlockedAttempt(returning attempt: SyncAttempt) {
        guard !blockedContinuations.isEmpty else { return }
        blockedContinuations.removeFirst().resume(returning: attempt)
    }
}

@MainActor
private final class SyncFailureNotificationDeliverySpy: SyncFailureNotificationDelivering {
    private(set) var notifications: [SyncFailureNotification] = []

    func deliver(_ notification: SyncFailureNotification) {
        notifications.append(notification)
    }
}

@MainActor
private final class SyncFailureNotificationClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}
