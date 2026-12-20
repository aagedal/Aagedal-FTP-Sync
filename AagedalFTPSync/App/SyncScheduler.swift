import Foundation
import UserNotifications

struct SyncFailureNotification: Equatable, Sendable {
    let jobID: UUID
    let jobName: String

    var identifier: String {
        "sync-failure-\(jobID.uuidString.lowercased())"
    }
}

@MainActor
protocol SyncFailureNotificationDelivering: AnyObject {
    func deliver(_ notification: SyncFailureNotification)
}

@MainActor
final class SystemSyncFailureNotificationDelivery: SyncFailureNotificationDelivering {
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func deliver(_ notification: SyncFailureNotification) {
        Task { [center] in
            let settings = await center.notificationSettings()
            let isAuthorized: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                isAuthorized = true
            case .notDetermined:
                isAuthorized = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            case .denied:
                isAuthorized = false
            @unknown default:
                isAuthorized = false
            }
            guard isAuthorized else { return }

            let content = UNMutableNotificationContent()
            content.title = "Sync job needs attention"
            content.subtitle = notification.jobName
            content.body = "Open Aagedal FTP Sync to review the error and retry the job."
            content.sound = .default
            content.userInfo = ["jobID": notification.jobID.uuidString]
            let request = UNNotificationRequest(
                identifier: notification.identifier,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }
}

/// Converts run results into privacy-safe, per-job notifications without
/// repeating the same failure on every scheduled retry.
@MainActor
final class SyncFailureNotificationCoordinator {
    private struct FailureState {
        var message: String
        var lastNotificationAt: Date
    }

    private let delivery: any SyncFailureNotificationDelivering
    private let minimumNotificationInterval: TimeInterval
    private let now: @MainActor () -> Date
    private var failureStates: [UUID: FailureState] = [:]

    init(
        delivery: any SyncFailureNotificationDelivering = SystemSyncFailureNotificationDelivery(),
        minimumNotificationInterval: TimeInterval = 15 * 60,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        precondition(minimumNotificationInterval >= 0)
        self.delivery = delivery
        self.minimumNotificationInterval = minimumNotificationInterval
        self.now = now
    }

    func recordFailure(jobID: UUID, jobName: String, message: String) {
        let timestamp = now()
        if let state = failureStates[jobID] {
            guard state.message != message,
                  timestamp.timeIntervalSince(state.lastNotificationAt) >= minimumNotificationInterval else {
                return
            }
        }

        failureStates[jobID] = FailureState(message: message, lastNotificationAt: timestamp)
        let normalizedName = jobName.trimmingCharacters(in: .whitespacesAndNewlines)
        delivery.deliver(SyncFailureNotification(
            jobID: jobID,
            jobName: normalizedName.isEmpty ? "Unnamed job" : normalizedName
        ))
    }

    func recordSuccess(jobID: UUID) {
        failureStates[jobID] = nil
    }

    func removeJob(_ jobID: UUID) {
        failureStates[jobID] = nil
    }
}

enum SyncAttempt {
    case succeeded
    case failed(String)
    case sourceFilesFailed(String)
    case recoveryRequired(String)
    case cancelled
    case skipped
}

enum SyncRetryPolicy {
    static func delay(baseInterval: Double, consecutiveFailures: Int) -> Double {
        var delay = min(max(baseInterval, 2), 300)
        for _ in 1..<max(consecutiveFailures, 1) {
            delay = min(delay * 2, 300)
        }
        return delay
    }
}

@MainActor
protocol SyncSchedulerDelegate: AnyObject {
    func syncSchedulerJob(_ jobID: UUID) -> SyncJob?
    func syncSchedulerPerformSync(_ jobID: UUID) async -> SyncAttempt
    func syncSchedulerDidStop(_ jobID: UUID)
    func syncSchedulerDidFinishManualSync(_ jobID: UUID)
    func syncSchedulerDidPauseForRecovery(_ jobID: UUID)
    func syncSchedulerDidChangeBusyState(_ jobID: UUID?)
    func syncScheduler(
        _ jobID: UUID,
        scheduledNextRunAt date: Date,
        after attempt: SyncAttempt
    )
}

extension SyncSchedulerDelegate {
    func syncSchedulerDidFinishManualSync(_ jobID: UUID) {}
    func syncSchedulerDidPauseForRecovery(_ jobID: UUID) {}
    func syncSchedulerDidChangeBusyState(_ jobID: UUID?) {}
}

@MainActor
final class SyncScheduler {
    weak var delegate: (any SyncSchedulerDelegate)?

    private var scheduleTasks: [UUID: Task<Void, Never>] = [:]
    private var manualSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var scheduledSyncTasks: [UUID: Task<SyncAttempt, Never>] = [:]
    private var pendingScheduledSyncJobs: Set<UUID> = []
    private var pendingFollowUpRuns: Set<UUID> = []
    private var runningJobs: Set<UUID> = []
    private var runningFinishedWaiters: [UUID: [(id: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var manualRequestIDs: [UUID: UUID] = [:]
    private var scheduleRequestIDs: [UUID: UUID] = [:]

    func restart(with jobs: [SyncJob]) {
        for task in scheduleTasks.values { task.cancel() }
        for task in scheduledSyncTasks.values { task.cancel() }
        scheduleTasks.removeAll()
        scheduledSyncTasks.removeAll()
        pendingScheduledSyncJobs.removeAll()
        pendingFollowUpRuns.removeAll()
        scheduleRequestIDs.removeAll()
        for job in jobs where job.isEnabled {
            schedule(job.id)
        }
        delegate?.syncSchedulerDidChangeBusyState(nil)
    }

    func reschedule(_ jobID: UUID, job: SyncJob?) {
        scheduleTasks[jobID]?.cancel()
        scheduleTasks[jobID] = nil
        scheduledSyncTasks[jobID]?.cancel()
        scheduledSyncTasks[jobID] = nil
        pendingScheduledSyncJobs.remove(jobID)
        scheduleRequestIDs[jobID] = nil
        if job?.isEnabled == true {
            schedule(jobID)
        } else {
            pendingFollowUpRuns.remove(jobID)
            if !runningJobs.contains(jobID) {
                delegate?.syncSchedulerDidStop(jobID)
            }
        }
        delegate?.syncSchedulerDidChangeBusyState(jobID)
    }

    func runNow(_ job: SyncJob) {
        guard !isBusy(job.id) else { return }
        if job.isEnabled {
            scheduleTasks[job.id]?.cancel()
            scheduleTasks[job.id] = nil
            schedule(job.id)
        } else {
            let requestID = UUID()
            manualRequestIDs[job.id] = requestID
            manualSyncTasks[job.id] = Task { @MainActor [weak self] in
                guard let self else { return }
                while !Task.isCancelled, manualRequestIDs[job.id] == requestID {
                    let attempt = await delegate?.syncSchedulerPerformSync(job.id) ?? .cancelled
                    guard manualRequestIDs[job.id] == requestID else { return }
                    let shouldFollowUp: Bool
                    switch attempt {
                    case .cancelled, .recoveryRequired:
                        pendingFollowUpRuns.remove(job.id)
                        shouldFollowUp = false
                    case .succeeded, .failed, .sourceFilesFailed, .skipped:
                        shouldFollowUp = pendingFollowUpRuns.remove(job.id) != nil
                    }
                    if !shouldFollowUp {
                        break
                    }
                }
                guard manualRequestIDs[job.id] == requestID else { return }
                manualSyncTasks[job.id] = nil
                manualRequestIDs[job.id] = nil
                delegate?.syncSchedulerDidChangeBusyState(job.id)
                delegate?.syncSchedulerDidFinishManualSync(job.id)
            }
            delegate?.syncSchedulerDidChangeBusyState(job.id)
        }
    }

    /// Triggers an immediate event-driven sync for `job`. If `job` is already running,
    /// coalesces a single follow-up pass to run immediately after the active run completes.
    func triggerRun(_ job: SyncJob) {
        if isBusy(job.id) {
            pendingFollowUpRuns.insert(job.id)
            return
        }
        runNow(job)
    }

    func cancel(_ jobID: UUID) {
        scheduleTasks[jobID]?.cancel()
        scheduleTasks[jobID] = nil
        manualSyncTasks[jobID]?.cancel()
        manualSyncTasks[jobID] = nil
        scheduledSyncTasks[jobID]?.cancel()
        scheduledSyncTasks[jobID] = nil
        pendingScheduledSyncJobs.remove(jobID)
        pendingFollowUpRuns.remove(jobID)
        manualRequestIDs[jobID] = nil
        scheduleRequestIDs[jobID] = nil
        delegate?.syncSchedulerDidChangeBusyState(jobID)
    }

    func cancelAll() {
        for task in scheduleTasks.values { task.cancel() }
        for task in manualSyncTasks.values { task.cancel() }
        for task in scheduledSyncTasks.values { task.cancel() }
        scheduleTasks.removeAll()
        manualSyncTasks.removeAll()
        scheduledSyncTasks.removeAll()
        pendingScheduledSyncJobs.removeAll()
        pendingFollowUpRuns.removeAll()
        manualRequestIDs.removeAll()
        scheduleRequestIDs.removeAll()
        delegate?.syncSchedulerDidChangeBusyState(nil)
    }

    func isBusy(_ jobID: UUID) -> Bool {
        runningJobs.contains(jobID)
            || manualSyncTasks[jobID] != nil
            || scheduledSyncTasks[jobID] != nil
            || pendingScheduledSyncJobs.contains(jobID)
    }

    func isRunning(_ jobID: UUID) -> Bool {
        runningJobs.contains(jobID)
    }

    @discardableResult
    func beginRunning(_ jobID: UUID) -> Bool {
        let inserted = runningJobs.insert(jobID).inserted
        if inserted {
            delegate?.syncSchedulerDidChangeBusyState(jobID)
        }
        return inserted
    }

    func endRunning(_ jobID: UUID) {
        let removed = runningJobs.remove(jobID) != nil
        if let waiters = runningFinishedWaiters.removeValue(forKey: jobID) {
            for waiter in waiters {
                waiter.continuation.resume()
            }
        }
        if removed {
            delegate?.syncSchedulerDidChangeBusyState(jobID)
        }
    }

    /// Suspends until `jobID` is no longer in `runningJobs`, or returns early if cancelled.
    func waitUntilNotRunning(_ jobID: UUID) async {
        guard runningJobs.contains(jobID), !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !runningJobs.contains(jobID) || Task.isCancelled {
                    continuation.resume()
                    return
                }
                runningFinishedWaiters[jobID, default: []].append((waiterID, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelRunningWaiter(jobID: jobID, waiterID: waiterID)
            }
        }
    }

    private func cancelRunningWaiter(jobID: UUID, waiterID: UUID) {
        guard var waiters = runningFinishedWaiters[jobID],
              let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            runningFinishedWaiters.removeValue(forKey: jobID)
        } else {
            runningFinishedWaiters[jobID] = waiters
        }
        waiter.continuation.resume()
    }

    private func schedule(_ jobID: UUID) {
        let requestID = UUID()
        scheduleRequestIDs[jobID] = requestID
        pendingScheduledSyncJobs.insert(jobID)
        delegate?.syncSchedulerDidChangeBusyState(jobID)
        scheduleTasks[jobID] = Task { @MainActor [weak self] in
            guard let self else { return }
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard scheduleRequestIDs[jobID] == requestID,
                      let delegate else { return }
                let operation = Task { @MainActor in
                    await delegate.syncSchedulerPerformSync(jobID)
                }
                scheduledSyncTasks[jobID] = operation
                pendingScheduledSyncJobs.remove(jobID)
                delegate.syncSchedulerDidChangeBusyState(jobID)
                let attempt = await withTaskCancellationHandler {
                    await operation.value
                } onCancel: {
                    operation.cancel()
                }
                guard scheduleRequestIDs[jobID] == requestID else { return }
                scheduledSyncTasks[jobID] = nil
                delegate.syncSchedulerDidChangeBusyState(jobID)

                guard !Task.isCancelled,
                      let job = delegate.syncSchedulerJob(jobID),
                      job.isEnabled else {
                    break
                }

                let delay: Double
                switch attempt {
                case .succeeded, .sourceFilesFailed:
                    consecutiveFailures = 0
                    delay = job.intervalSeconds
                case .failed:
                    consecutiveFailures += 1
                    delay = SyncRetryPolicy.delay(
                        baseInterval: job.intervalSeconds,
                        consecutiveFailures: consecutiveFailures
                    )
                case .skipped:
                    delay = job.intervalSeconds
                case .cancelled:
                    pendingFollowUpRuns.remove(jobID)
                    return
                case .recoveryRequired:
                    // Keep the failure visible and release busy ownership. A user
                    // may explicitly retry after reconciliation; never poll retained files.
                    pendingFollowUpRuns.remove(jobID)
                    scheduleTasks[jobID] = nil
                    scheduleRequestIDs[jobID] = nil
                    delegate.syncSchedulerDidPauseForRecovery(jobID)
                    return
                }

                if pendingFollowUpRuns.remove(jobID) != nil {
                    continue
                }

                delegate.syncScheduler(
                    jobID,
                    scheduledNextRunAt: Date().addingTimeInterval(delay),
                    after: attempt
                )
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    break
                }
            }
        }
    }
}
