import Combine
import Foundation

struct MetadataProgrammingPreview: Equatable, Sendable {
    let folderName: String
    let result: MetadataPreviewResult
}

typealias MetadataPreviewOperation = @Sendable (
    _ job: SyncJob,
    _ endpoint: Endpoint,
    _ automation: MetadataAutomation,
    _ faceRecognitionContext: MetadataFaceRecognitionContext?
) async throws -> MetadataProgrammingPreview

struct PendingClipChange: Identifiable {
    let id = UUID()
    let clip: MetadataScheduleClip
}

struct TimelinePlayhead: Equatable {
    let photographerID: UUID
    let date: Date
}

struct CopiedMetadataDay: Equatable {
    let sourceDay: Date
    let photographers: [PhotographerProfile]
    let clips: [MetadataScheduleClip]
}

@MainActor
final class MetadataProgrammingCoordinator: ObservableObject {
    @Published var selectedDate: Date {
        didSet { rangeSelectionAnchor = nil }
    }
    @Published var draft = MetadataAutomation() {
        didSet {
            // External replacements and track edits must not leave stale clip history.
            if timelineEditDepth == 0, !isRestoringTimelineEdit,
               oldValue.clips != draft.clips || oldValue.photographerTracks != draft.photographerTracks {
                undoTimelineEdits = []
                redoTimelineEdits = []
            }
        }
    }
    @Published var loadedJobID: UUID?
    @Published var selectedPhotographerID: UUID? {
        didSet {
            if oldValue != selectedPhotographerID { rangeSelectionAnchor = nil }
        }
    }
    @Published var selectedPhotographerIDs: Set<UUID> = []
    @Published var editingPhotographerID: UUID?
    @Published var draggedPhotographerID: UUID?
    @Published var editingClipID: UUID?
    @Published var photographerPendingDeletion: PhotographerProfile?
    @Published var saveConfirmation = false
    @Published var lastSavedDraft: MetadataAutomation?
    @Published var selectedClipIDs: Set<UUID> = []
    @Published var copiedClips: [MetadataScheduleClip] = []
    @Published private(set) var copiedDayProgramming: CopiedMetadataDay?
    @Published var playhead: TimelinePlayhead? {
        didSet { rangeSelectionAnchor = nil }
    }
    @Published var rangeSelectionAnchor: Date?

    var selectedTimeRange: DateInterval? {
        guard let anchor = rangeSelectionAnchor, let playhead, anchor != playhead.date else { return nil }
        return DateInterval(start: min(anchor, playhead.date), end: max(anchor, playhead.date))
    }
    @Published var snapMinutes = 15
    @Published var pendingClipChange: PendingClipChange?
    @Published var pendingReprocessScope: MetadataReprocessScope?
    @Published var reprocessFilter: MetadataReprocessFilter = .staleOrIncomplete
    @Published var metadataPreview: MetadataPreviewResult?
    @Published var metadataPreviewFolderName = ""
    @Published var metadataPreviewError: String?
    @Published var isPreviewingMetadata = false

    let calendar: Calendar

    private let previewOperation: MetadataPreviewOperation
    private var reprocessReview: SavedMetadataReprocessReview?
    private var autosaveTask: Task<Void, Never>?
    private var previewRequestID: UUID?
    private var previewTask: Task<Void, Never>?

    init(
        selectedDate: Date = Date(),
        calendar: Calendar = .current,
        previewOperation: @escaping MetadataPreviewOperation = performMetadataPreview
    ) {
        self.selectedDate = selectedDate
        self.calendar = calendar
        self.previewOperation = previewOperation
    }

    func selectedJob(in store: AppStore) -> SyncJob? {
        guard let selectedJobID = store.selectedJobID else { return nil }
        return store.jobs.first(where: { $0.id == selectedJobID })
    }

    func canEnableMetadata(for job: SyncJob?) -> Bool {
        guard let job, job.direction != .bidirectional else { return false }
        let target = job.direction == .leftToRight ? job.right : job.left
        return target.kind == .local
    }

    func metadataLocalEndpoint(for job: SyncJob?) -> Endpoint? {
        guard let job, job.direction != .bidirectional else { return nil }
        let target = job.direction == .leftToRight ? job.right : job.left
        return target.kind == .local ? target : nil
    }

    func canAutosaveDraft(in store: AppStore) -> Bool {
        guard let loadedJobID else { return false }
        return canPersistDraft(draft, for: loadedJobID, in: store)
    }

    func canPersistDraft(
        _ automation: MetadataAutomation,
        for jobID: UUID,
        in store: AppStore
    ) -> Bool {
        guard automation.validationMessage == nil,
              let job = store.jobs.first(where: { $0.id == jobID }) else {
            return false
        }
        guard automation.isEnabled else { return true }
        return canEnableMetadata(for: job)
    }

    func canReprocessMetadata(in store: AppStore) -> Bool {
        reprocessDisabledReason(in: store) == nil
    }

    func reprocessDisabledReason(in store: AppStore) -> String? {
        guard let loadedJobID, let job = selectedJob(in: store), job.id == loadedJobID else {
            return "Select a saved job before reprocessing."
        }
        if store.isSuspendedForExternalWriter {
            return "Configuration is locked by another instance. Wait until editing resumes."
        }
        if store.isJobResetting(loadedJobID) {
            return "Wait for Reset Job to finish before reprocessing."
        }
        if isReprocessing(in: store) || store.isMetadataReprocessBlockedByActiveOperation(loadedJobID) {
            return "Reprocessing is already in progress for this job."
        }
        if !canEnableMetadata(for: job) {
            return "Automatic metadata requires a one-way job with a local destination."
        }
        if let blocker = store.metadataFaceRecognitionRuntimeBlocker(for: job) {
            return blocker
        }
        if let validationMessage = draft.validationMessage {
            return validationMessage
        }
        if draft.isEnabled && draft.timestampPolicy == .localArrival {
            return "Arrival timestamps were not recorded for existing files. Choose source modification or camera capture time."
        }
        if !(draft.isEnabled || job.metadataGeocoding?.isEnabled == true || job.metadataFaceRecognition != nil || job.metadataAutoDraft != nil) {
            return "Enable scheduled metadata, geocoding, face recognition, or Auto Draft before reprocessing."
        }
        return nil
    }

    func canReprocessMetadata(for job: SyncJob, faceRecognitionRuntimeAvailable: Bool) -> Bool {
        (draft.isEnabled || job.metadataGeocoding?.isEnabled == true || job.metadataFaceRecognition != nil || job.metadataAutoDraft != nil)
            && draft.validationMessage == nil
            && canEnableMetadata(for: job)
            && job.metadataFaceRecognitionRuntimeBlocker(runtimeAvailable: faceRecognitionRuntimeAvailable) == nil
            && (!draft.isEnabled || draft.timestampPolicy != .localArrival)
    }

    func previewValidationMessage(
        for job: SyncJob?,
        faceRecognitionRuntimeAvailable: Bool = false
    ) -> String? {
        if let blocker = job?.metadataFaceRecognitionRuntimeBlocker(
            runtimeAvailable: faceRecognitionRuntimeAvailable
        ) { return blocker }
        var enabledDraft = draft
        enabledDraft.isEnabled = true
        return enabledDraft.validationMessage
    }

    func canPreviewMetadata(
        for job: SyncJob?,
        faceRecognitionRuntimeAvailable: Bool = false
    ) -> Bool {
        loadedJobID != nil
            && metadataLocalEndpoint(for: job)?.bookmark != nil
            && previewValidationMessage(
                for: job,
                faceRecognitionRuntimeAvailable: faceRecognitionRuntimeAvailable
            ) == nil
            && !isPreviewingMetadata
    }

    func previewHelp(
        for job: SyncJob?,
        faceRecognitionRuntimeAvailable: Bool = false
    ) -> String {
        if let previewValidationMessage = previewValidationMessage(
            for: job,
            faceRecognitionRuntimeAvailable: faceRecognitionRuntimeAvailable
        ) {
            return previewValidationMessage
        }
        guard let metadataLocalEndpoint = metadataLocalEndpoint(for: job) else {
            return "Automatic metadata requires a one-way job with a local destination."
        }
        return "Preview the unsaved programming draft against \(job?.localDestinationDisplayPath ?? metadataLocalEndpoint.localPath). No files are changed."
    }

    func isReprocessing(in store: AppStore) -> Bool {
        guard let loadedJobID else { return false }
        switch store.metadataReprocessPhases[loadedJobID] {
        case .preflighting, .running, .cancelling:
            return true
        default:
            return false
        }
    }

    func isPreflighting(in store: AppStore) -> Bool {
        guard let loadedJobID else { return false }
        return store.metadataReprocessPhases[loadedJobID] == .preflighting
    }

    func reprocessStatusText(in store: AppStore) -> String? {
        guard let loadedJobID,
              let phase = store.metadataReprocessPhases[loadedJobID] else { return nil }
        switch phase {
        case .idle:
            return nil
        case .preflighting:
            return store.isSyncActive(loadedJobID)
                ? "Waiting for the active sync to finish before checking files…"
                : "Checking which files need reprocessing…"
        case .ready(_, _, _, let result):
            let conflicts = result.conflicts.isEmpty
                ? ""
                : ", including " + String(result.conflicts.count) + " edit conflicts"
            return "Preflight: " + String(result.ready) + " ready, "
                + String(result.skipped) + " skipped, " + String(result.failed)
                + " with errors or incomplete data" + conflicts + "."
        case .running:
            return store.isSyncActive(loadedJobID)
                ? "Waiting for the active sync to finish before reprocessing…"
                : "Reprocessing the local destination…"
        case .cancelling:
            return "Stopping reprocessing…"
        case .cancelled:
            return "Reprocessing stopped. Files already completed remain updated."
        case .succeeded(_, let result):
            let conflicts = result.conflicts.isEmpty ? "" : ", \(result.conflicts.count) edit conflicts preserved"
            return "Reprocessed \(result.applied) of \(result.scanned) files; \(result.skipped) skipped, \(result.failed) failed\(conflicts)."
        case .failed(let message):
            return "Reprocessing failed: \(message)"
        }
    }

    func reprocessHelp(in store: AppStore) -> String {
        if let reason = reprocessDisabledReason(in: store) {
            return reason
        }
        if let loadedJobID, store.isSyncActive(loadedJobID) {
            return "A sync is currently running; reprocessing will start automatically as soon as it finishes."
        }
        if !draft.isEnabled {
            return "Reprocess matching files using the saved geocoding, face recognition, and Auto Draft choices."
        }
        return "Apply the saved schedule and enabled geocoding, face recognition, and Auto Draft settings to matching files already in the local destination."
    }

    func reprocessConfirmationMessage(in store: AppStore) -> String {
        if let loadedJobID, case .failed(let message) = store.metadataReprocessPhases[loadedJobID] {
            return "Preflight failed: \(message)"
        }
        if let loadedJobID,
           store.metadataReprocessPhases[loadedJobID] == .preflighting,
           store.isSyncActive(loadedJobID) {
            return "Waiting for the active sync to finish before checking the local destination…"
        }
        return reprocessConfirmationMessage(for: selectedJob(in: store), preflight: reprocessPreflight(in: store))
    }

    func reprocessConfirmationMessage(
        for job: SyncJob?,
        preflight: MetadataReprocessPreflight? = nil
    ) -> String {
        let target = job?.localDestinationDisplayPath ?? "the local destination"
        let policyNote = draft.existingFieldPolicy.explanation
        let scope: String
        switch pendingReprocessScope {
        case .photographer(let photographerID):
            let name = draft.photographers.first(where: { $0.id == photographerID })?.photographerName
                ?? "the selected photographer"
            scope = " assigned to \(name)"
        case .clip(let clipID):
            let name = draft.clips.first(where: { $0.id == clipID })?.name
                ?? "the selected metadata clip"
            scope = " in the “\(name)” clip"
        case .all, nil:
            scope = ""
        }
        let selection = switch reprocessFilter {
        case .staleOrIncomplete: "updates stale or incomplete files\(scope)"
        case .all: "re-evaluates all matching files\(scope)"
        }
        let preflightSummary: String
        if let result = preflight {
            let conflictSummary = result.conflicts.isEmpty
                ? "No edited-output conflicts were found."
                : "\(result.conflicts.count) edited output\(result.conflicts.count == 1 ? " was" : "s were") found and will be preserved unless you explicitly include \(result.conflicts.count == 1 ? "it" : "them")."
            preflightSummary = "Preflight checked \(result.scanned) files: \(result.ready) ready to update, \(result.skipped) skipped, and \(result.failed) with errors or incomplete data. \(conflictSummary)"
        } else {
            preflightSummary = "The preflight is checking the destination without changing files."
        }
        return "In \(target), this \(selection). \(preflightSummary) The source is untouched and modification dates are retained. \(policyNote)"
    }

    var reprocessActionTitle: String {
        switch pendingReprocessScope {
        case .photographer:
            "Reprocess Photographer’s Files"
        case .clip:
            "Reprocess Clip’s Files"
        case .all, nil:
            "Reprocess Files"
        }
    }

    func reprocessPreflight(in store: AppStore) -> MetadataReprocessPreflight? {
        guard let loadedJobID, let review = reprocessReview,
              selectedJob(in: store)?.id == loadedJobID,
              pendingReprocessScope == review.scope,
              draft == review.job.metadataAutomation else { return nil }
        return review.result(currentJob: selectedJob(in: store), filter: reprocessFilter,
                             phase: store.metadataReprocessPhases[loadedJobID])
    }

    /// Dismiss stale approval even while preflight is still running.
    func invalidateReprocessingReviewIfNeeded(in store: AppStore) {
        guard let review = reprocessReview else { return }
        if selectedJob(in: store) != review.job || draft != review.job.metadataAutomation
            || reprocessFilter != review.filter || pendingReprocessScope != review.scope
            || store.isSuspendedForExternalWriter {
            cancelPendingReprocessing(in: store)
        }
    }

    @discardableResult
    func beginReprocessing(
        _ scope: MetadataReprocessScope,
        in store: AppStore
    ) -> Bool {
        guard canReprocessMetadata(in: store), save(in: store), let loadedJobID,
              let job = selectedJob(in: store) else { return false }
        guard store.preflightMetadataReprocess(
            loadedJobID,
            scope: scope,
            filter: reprocessFilter
        ) else { return false }
        reprocessReview = SavedMetadataReprocessReview(job: job, filter: reprocessFilter, scope: scope)
        pendingReprocessScope = scope
        return true
    }

    func cancelPendingReprocessing(in store: AppStore) {
        if let loadedJobID { store.cancelMetadataReprocessPreflight(loadedJobID) }
        pendingReprocessScope = nil
        reprocessReview = nil
    }

    @discardableResult
    func confirmReprocessing(
        in store: AppStore,
        conflictPolicy: MetadataReprocessConflictPolicy = .preserveEditedOutputs
    ) -> Bool {
        invalidateReprocessingReviewIfNeeded(in: store)
        guard canReprocessMetadata(in: store), let scope = pendingReprocessScope,
              let loadedJobID, reprocessPreflight(in: store) != nil else { return false }
        pendingReprocessScope = nil
        reprocessReview = nil
        store.reprocessExistingLocalFiles(
            loadedJobID,
            scope: scope,
            filter: reprocessFilter,
            conflictPolicy: conflictPolicy
        )
        return true
    }

    func previewConfiguredLocalFolder(
        for job: SyncJob?,
        faceRecognitionContext: MetadataFaceRecognitionContext? = nil
    ) {
        guard let job,
              previewValidationMessage(
                for: job,
                faceRecognitionRuntimeAvailable: faceRecognitionContext != nil
              ) == nil,
              let metadataLocalEndpoint = metadataLocalEndpoint(for: job) else { return }
        let previewDraft = draft
        var previewJob = job
        previewJob.metadataAutomation = previewDraft
        previewJob.filter = previewJob.fileFilterForProgrammingDay(selectedDate, calendar: calendar)
        let previewOperation = self.previewOperation
        previewTask?.cancel()
        let requestID = UUID()
        previewRequestID = requestID
        isPreviewingMetadata = true
        metadataPreviewError = nil
        previewTask = Task { [weak self] in
            do {
                let preview = try await previewOperation(
                    previewJob,
                    metadataLocalEndpoint,
                    previewDraft,
                    faceRecognitionContext
                )
                guard let self,
                      previewRequestID == requestID,
                      loadedJobID == job.id else { return }
                metadataPreviewFolderName = preview.folderName
                metadataPreview = preview.result
                isPreviewingMetadata = false
                previewRequestID = nil
                previewTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      previewRequestID == requestID,
                      loadedJobID == job.id else { return }
                metadataPreviewError = error.localizedDescription
                isPreviewingMetadata = false
                previewRequestID = nil
                previewTask = nil
            }
        }
    }

    var selectedPhotographer: PhotographerProfile? {
        guard let selectedPhotographerID else { return nil }
        return draft.photographers.first(where: { $0.id == selectedPhotographerID })
    }

    var selectedPasteTargetIDs: [UUID] {
        let selected = selectedPhotographerIDs.isEmpty
            ? Set([playhead?.photographerID, selectedPhotographerID].compactMap { $0 })
            : selectedPhotographerIDs
        return timelinePhotographers.compactMap { photographer in
            selected.contains(photographer.id) ? photographer.id : nil
        }
    }

    var playheadSummary: String? {
        guard let playhead,
              let photographer = draft.photographers.first(where: { $0.id == playhead.photographerID }) else {
            return nil
        }
        return "\(photographer.photographerName) · \(playhead.date.formatted(date: .omitted, time: .shortened))"
    }

    var pasteHelp: String {
        if let playheadSummary, let playhead {
            if selectedPasteTargetIDs.count > 1, Set(copiedClips.map(\.photographerID)).count == 1 {
                return "Paste at \(playhead.date.formatted(date: .omitted, time: .shortened)) on \(selectedPasteTargetIDs.count) tracks (Command-V)"
            }
            return "Paste at \(playheadSummary) (Command-V)"
        }
        return "Click a track to place the playhead, then paste (Command-V)"
    }

    var timelinePhotographers: [PhotographerProfile] {
        let profilesByID = Dictionary(uniqueKeysWithValues: draft.photographers.map { ($0.id, $0) })
        return draft.photographerIDs(on: selectedDate, calendar: calendar).compactMap { profilesByID[$0] }
    }

    var programmedDays: Set<Date> {
        var days = Set(draft.photographerTracks.compactMap { $0.date.date(calendar: calendar) }
            .map { calendar.startOfDay(for: $0) })
        for clip in draft.clips {
            var day = calendar.startOfDay(for: clip.startsAt)
            while clip.endsAt > day {
                if clip.overlaps(dayContaining: day, calendar: calendar) {
                    days.insert(day)
                }
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day),
                      nextDay > day else {
                    break
                }
                day = nextDay
            }
        }
        return days
    }

    func knownPhotographers(in store: AppStore) -> [PhotographerProfile] {
        let assignedToday = Set(timelinePhotographers.map(\.id))
        var profilesByID = Dictionary(uniqueKeysWithValues: store.photographerLibrary.map { ($0.id, $0) })
        for photographer in draft.photographers {
            profilesByID[photographer.id] = photographer
        }
        return profilesByID.values
            .filter { !assignedToday.contains($0.id) }
            .sorted { $0.photographerName.localizedStandardCompare($1.photographerName) == .orderedAscending }
    }

    func clips(for photographer: PhotographerProfile) -> [MetadataScheduleClip] {
        draft.clips
            .filter {
                $0.photographerID == photographer.id
                    && $0.overlaps(dayContaining: selectedDate, calendar: calendar)
            }
            .sorted { $0.startsAt < $1.startsAt }
    }

    func processedFileCount(for photographer: PhotographerProfile, in store: AppStore) -> Int {
        guard let loadedJobID else { return 0 }
        let processedPaths = store.metadataAuditTrail(for: loadedJobID).lazy
            .filter { entry in
                guard entry.status == .applied,
                      entry.photographerID == photographer.id,
                      let scheduledAt = entry.scheduledAt else { return false }
                return self.calendar.isDate(scheduledAt, inSameDayAs: self.selectedDate)
            }
            .map(\.relativePath)
        return Set(processedPaths).count
    }

    private struct TimelineEditState {
        var metadataEnabled: Bool
        var clips: [MetadataScheduleClip]
        let tracks: [MetadataPhotographerTrack]
        let day: Date
        let playhead: TimelinePlayhead?
        let selectedIDs: Set<UUID>
        let photographerID: UUID?
        let photographerIDs: Set<UUID>
        let rangeAnchor: Date?
    }

    private struct TimelineEdit {
        var before: TimelineEditState
        var after: TimelineEditState
    }

    @Published private var undoTimelineEdits: [TimelineEdit] = []
    @Published private var redoTimelineEdits: [TimelineEdit] = []
    private var timelineEditDepth = 0
    private var timelineEditStart: TimelineEditState?
    private var isRestoringTimelineEdit = false

    var canUndoTimelineEdit: Bool { !undoTimelineEdits.isEmpty }
    var canRedoTimelineEdit: Bool { !redoTimelineEdits.isEmpty }

    private var timelineEditState: TimelineEditState {
        TimelineEditState(
            metadataEnabled: draft.isEnabled,
            clips: draft.clips, tracks: draft.photographerTracks,
            day: selectedDate, playhead: playhead, selectedIDs: selectedClipIDs,
            photographerID: selectedPhotographerID, photographerIDs: selectedPhotographerIDs,
            rangeAnchor: rangeSelectionAnchor
        )
    }

    private func beginTimelineEdit() {
        if timelineEditDepth == 0 { timelineEditStart = timelineEditState }
        timelineEditDepth += 1
    }

    private func endTimelineEdit() {
        timelineEditDepth -= 1
        guard timelineEditDepth == 0, let before = timelineEditStart else { return }
        timelineEditStart = nil
        let after = timelineEditState
        guard before.clips != after.clips || before.tracks != after.tracks else { return }
        undoTimelineEdits.append(TimelineEdit(before: before, after: after))
        if undoTimelineEdits.count > 100 { undoTimelineEdits.removeFirst() }
        redoTimelineEdits = []
    }

    func undoTimelineEdit() {
        guard let edit = undoTimelineEdits.popLast() else { return }
        restoreTimelineEdit(edit.before, restoreEnabled: edit.before.metadataEnabled != edit.after.metadataEnabled)
        redoTimelineEdits.append(edit)
    }

    func redoTimelineEdit() {
        guard let edit = redoTimelineEdits.popLast() else { return }
        restoreTimelineEdit(edit.after, restoreEnabled: edit.before.metadataEnabled != edit.after.metadataEnabled)
        undoTimelineEdits.append(edit)
    }

    private func restoreTimelineEdit(_ state: TimelineEditState, restoreEnabled: Bool) {
        isRestoringTimelineEdit = true
        defer { isRestoringTimelineEdit = false }
        var restored = draft
        if restoreEnabled { restored.isEnabled = state.metadataEnabled }
        restored.clips = state.clips
        restored.photographerTracks = state.tracks
        draft = restored
        selectedDate = state.day
        selectedPhotographerID = state.photographerID
        selectedPhotographerIDs = state.photographerIDs
        selectedClipIDs = state.selectedIDs
        playhead = state.playhead
        rangeSelectionAnchor = state.rangeAnchor
        editingClipID = nil
        pendingClipChange = nil
    }

    func loadSelectedJob(from store: AppStore) {
        cancelPendingReprocessing(in: store)
        // Save the loaded job before replacing its draft, even if selection already
        // changed elsewhere or SwiftUI has not scheduled the debounce yet.
        if let loadedJobID {
            if store.jobs.contains(where: { $0.id == loadedJobID }), !flushAutosave(in: store) {
                if store.selectedJobID != loadedJobID { store.selectedJobID = loadedJobID }
                return
            }
            store.metadataDraftsBeingEdited.remove(loadedJobID)
        }
        undoTimelineEdits = []
        redoTimelineEdits = []
        autosaveTask?.cancel()
        autosaveTask = nil
        previewTask?.cancel()
        previewTask = nil
        previewRequestID = nil
        isPreviewingMetadata = false
        saveConfirmation = false
        guard let job = selectedJob(in: store) else {
            loadedJobID = nil
            draft = MetadataAutomation()
            lastSavedDraft = nil
            selectedPhotographerID = nil
            selectedPhotographerIDs = []
            editingPhotographerID = nil
            selectedClipIDs = []
            copiedClips = []
            playhead = nil
            return
        }
        loadedJobID = job.id
        draft = job.metadataAutomation ?? MetadataAutomation()
        lastSavedDraft = draft
        selectedPhotographerID = timelinePhotographers.first?.id
        selectedPhotographerIDs = Set([selectedPhotographerID].compactMap { $0 })
        editingPhotographerID = nil
        selectedClipIDs = []
        copiedClips = []
        playhead = nil
    }

    func scheduleAutosave(in store: AppStore) {
        if let loadedJobID {
            if draft != lastSavedDraft { store.metadataDraftsBeingEdited.insert(loadedJobID) }
            else { store.metadataDraftsBeingEdited.remove(loadedJobID) }
        }
        autosaveTask?.cancel()
        saveConfirmation = false
        guard draft != lastSavedDraft, canAutosaveDraft(in: store) else { return }

        autosaveTask = Task { @MainActor [weak self, weak store] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, let store else { return }
            _ = save(in: store)
            autosaveTask = nil
        }
    }

    @discardableResult
    func flushAutosave(in store: AppStore) -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard draft != lastSavedDraft else { return true }
        guard save(in: store) else {
            if let loadedJobID { store.metadataDraftsBeingEdited.insert(loadedJobID) }
            if let validation = draft.validationMessage {
                store.alertMessage = "Your metadata edits have been kept open because they could not be saved. " + validation
            } else if store.alertMessage == nil {
                store.alertMessage = "Your metadata edits could not be saved and have been kept open. Review the job’s metadata settings before switching jobs."
            }
            return false
        }
        return true
    }

    func refreshDraftPhotographers(from store: AppStore) {
        let libraryByID = Dictionary(uniqueKeysWithValues: store.photographerLibrary.map { ($0.id, $0) })
        for index in draft.photographers.indices {
            if let updatedProfile = libraryByID[draft.photographers[index].id] {
                draft.photographers[index] = updatedProfile
            }
        }
    }

    func addPhotographer() {
        let photographer = PhotographerProfile(
            name: "Photographer",
            filenamePrefix: uniquePrefix(),
            creator: "Photographer",
            copyrightNotice: ""
        )
        draft.photographers.append(photographer)
        draft.addPhotographerTrack(photographer.id, on: selectedDate, calendar: calendar)
        setSingleSelectedPhotographer(photographer.id)
    }

    func addKnownPhotographer(_ photographer: PhotographerProfile) {
        if !draft.photographers.contains(where: { $0.id == photographer.id }) {
            draft.photographers.append(photographer)
        }
        draft.addPhotographerTrack(photographer.id, on: selectedDate, calendar: calendar)
        setSingleSelectedPhotographer(photographer.id)
    }

    func selectPhotographer(_ photographerID: UUID, extendingSelection: Bool) {
        guard draft.photographers.contains(where: { $0.id == photographerID }) else { return }
        if extendingSelection {
            if selectedPhotographerIDs.contains(photographerID), selectedPhotographerIDs.count > 1 {
                selectedPhotographerIDs.remove(photographerID)
                if selectedPhotographerID == photographerID {
                    selectedPhotographerID = draft.photographers.first {
                        selectedPhotographerIDs.contains($0.id)
                    }?.id
                }
            } else {
                selectedPhotographerIDs.insert(photographerID)
                selectedPhotographerID = photographerID
            }
        } else {
            setSingleSelectedPhotographer(photographerID)
        }
        selectedClipIDs = []
        if let playhead, let selectedPhotographerID {
            self.playhead = TimelinePlayhead(photographerID: selectedPhotographerID, date: playhead.date)
        }
    }

    func removePhotographer(_ photographer: PhotographerProfile) {
        let dayStart = calendar.startOfDay(for: selectedDate)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        draft.removePhotographerTrack(photographer.id, on: selectedDate, calendar: calendar)
        draft.clips = draft.clips.flatMap { clip -> [MetadataScheduleClip] in
            guard clip.photographerID == photographer.id,
                  clip.overlaps(dayContaining: selectedDate, calendar: calendar) else {
                return [clip]
            }
            if clip.startsAt < dayStart, clip.endsAt > nextDay {
                var before = clip
                before.endsAt = dayStart
                var after = clip
                after.id = UUID()
                after.startsAt = nextDay
                return [before, after]
            }
            if clip.startsAt < dayStart {
                var before = clip
                before.endsAt = dayStart
                return [before]
            }
            if clip.endsAt > nextDay {
                var after = clip
                after.startsAt = nextDay
                return [after]
            }
            return []
        }
        if !draft.photographerTracks.contains(where: { $0.photographerID == photographer.id }),
           !draft.clips.contains(where: { $0.photographerID == photographer.id }) {
            draft.photographers.removeAll { $0.id == photographer.id }
        }
        selectedClipIDs = selectedClipIDs.filter { id in draft.clips.contains(where: { $0.id == id }) }
        selectedPhotographerID = timelinePhotographers.first?.id
        selectedPhotographerIDs = Set([selectedPhotographerID].compactMap { $0 })
        if playhead?.photographerID == photographer.id { playhead = nil }
        photographerPendingDeletion = nil
    }

    func addClip() {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard let photographer = selectedPhotographer else { return }
        let dayStart = calendar.startOfDay(for: selectedDate)
        let defaultStartHour = calendar.isDateInToday(selectedDate)
            ? min(max(calendar.component(.hour, from: Date()), 0), 22)
            : 9
        let defaultStart = calendar.date(byAdding: .hour, value: defaultStartHour, to: dayStart) ?? dayStart
        let range = playhead?.photographerID == photographer.id ? selectedTimeRange : nil
        let start = range?.start ?? (playhead?.photographerID == photographer.id ? playhead?.date ?? defaultStart : defaultStart)
        let end = range?.end ?? calendar.date(byAdding: .hour, value: 1, to: start) ?? start.addingTimeInterval(3_600)
        rangeSelectionAnchor = nil
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Metadata clip",
            startsAt: start,
            endsAt: end,
            fields: ScheduledMetadataFields(headline: "Metadata clip")
        )
        draft.clips.append(clip)
        draft.ensurePhotographerTracks(for: clip, calendar: calendar)
        selectedClipIDs = [clip.id]
        editingClipID = clip.id
    }

    func updateClip(_ clip: MetadataScheduleClip) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard let index = draft.clips.firstIndex(where: { $0.id == clip.id }) else { return }
        draft.clips[index] = clip
        draft.ensurePhotographerTracks(for: clip, calendar: calendar)
        selectedPhotographerID = clip.photographerID
        selectedPhotographerIDs = [clip.photographerID]
        editingClipID = nil
    }

    func selectClip(_ clip: MetadataScheduleClip, extendingSelection: Bool) {
        if extendingSelection {
            if selectedClipIDs.contains(clip.id) {
                selectedClipIDs.remove(clip.id)
            } else {
                selectedClipIDs.insert(clip.id)
            }
        } else {
            selectedClipIDs = [clip.id]
        }
        selectedPhotographerID = clip.photographerID
        selectedPhotographerIDs = [clip.photographerID]
        retargetPlayhead(to: clip.photographerID)
    }

    var clipAtPlayhead: MetadataScheduleClip? {
        guard let playhead else { return nil }
        let candidates = draft.clips.filter {
            $0.photographerID == playhead.photographerID
                && $0.startsAt <= playhead.date && playhead.date < $0.endsAt
        }
        // Prefer an already selected clip when clips overlap.
        return candidates.first(where: { selectedClipIDs.contains($0.id) }) ?? candidates.first
    }

    func editClipAtPlayhead() {
        guard let clip = clipAtPlayhead else { return }
        editClip(clip)
    }

    func moveClipAtPlayhead(bySnapIntervals intervalCount: Int) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard intervalCount != 0, let playhead, var clip = clipAtPlayhead else { return }
        let interval = TimeInterval(intervalCount) * TimeInterval(max(snapMinutes, 1) * 60)
        clip.startsAt = clip.startsAt.addingTimeInterval(interval)
        clip.endsAt = clip.endsAt.addingTimeInterval(interval)
        let movedDate = playhead.date.addingTimeInterval(interval)
        if !calendar.isDate(movedDate, inSameDayAs: selectedDate) {
            selectedDate = calendar.startOfDay(for: movedDate)
        }
        applyClipChange(clip)
        self.playhead = TimelinePlayhead(photographerID: clip.photographerID, date: movedDate)
    }

    func editSelectedClip() {
        guard selectedClipIDs.count == 1, let id = selectedClipIDs.first else { return }
        editingClipID = id
    }

    func editClip(_ clip: MetadataScheduleClip) {
        selectedClipIDs = [clip.id]
        selectedPhotographerID = clip.photographerID
        selectedPhotographerIDs = [clip.photographerID]
        retargetPlayhead(to: clip.photographerID)
        editingClipID = clip.id
    }

    @discardableResult
    func openClip(_ clipID: UUID, at date: Date) -> Bool {
        guard let clip = draft.clips.first(where: { $0.id == clipID }) else { return false }
        selectedDate = calendar.startOfDay(for: date)
        editClip(clip)
        playhead = TimelinePlayhead(photographerID: clip.photographerID, date: date)
        return true
    }

    func applyExternalGPSPosition(
        _ position: ScheduledGPSPosition,
        to clipID: UUID,
        jobID: UUID
    ) {
        guard loadedJobID == jobID,
              let clipIndex = draft.clips.firstIndex(where: { $0.id == clipID }) else { return }
        let wasClean = draft == lastSavedDraft
        // Map changes belong to the map window. Keep them in every timeline
        // snapshot so undoing a time edit never rolls back a later map move.
        func updatingPosition(in edits: [TimelineEdit]) -> [TimelineEdit] {
            edits.map { edit in
                var updated = edit
                if let index = updated.before.clips.firstIndex(where: { $0.id == clipID }) {
                    updated.before.clips[index].gpsPosition = position
                }
                if let index = updated.after.clips.firstIndex(where: { $0.id == clipID }) {
                    updated.after.clips[index].gpsPosition = position
                }
                return updated
            }
        }
        undoTimelineEdits = updatingPosition(in: undoTimelineEdits)
        redoTimelineEdits = updatingPosition(in: redoTimelineEdits)
        isRestoringTimelineEdit = true
        draft.clips[clipIndex].gpsPosition = position
        isRestoringTimelineEdit = false
        if wasClean {
            lastSavedDraft = draft
        }
    }

    func createClip(for photographer: PhotographerProfile, from start: Date, to end: Date) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        let clip = MetadataScheduleClip(
            photographerID: photographer.id,
            name: "Metadata clip",
            startsAt: start,
            endsAt: end,
            fields: ScheduledMetadataFields(headline: "Metadata clip")
        )
        draft.clips.append(clip)
        draft.ensurePhotographerTracks(for: clip, calendar: calendar)
        selectedClipIDs = [clip.id]
        selectedPhotographerID = photographer.id
        selectedPhotographerIDs = [photographer.id]
        playhead = TimelinePlayhead(photographerID: photographer.id, date: start)
    }

    func copySelectedClips() {
        copiedClips = draft.clips
            .filter { selectedClipIDs.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.startsAt != rhs.startsAt { return lhs.startsAt < rhs.startsAt }
                return lhs.photographerID.uuidString < rhs.photographerID.uuidString
            }
    }

    func pasteClips() {
        guard let playhead else { return }
        let sourcePhotographerIDs = Set(copiedClips.map(\.photographerID))
        let targetIDs = selectedPasteTargetIDs
        guard sourcePhotographerIDs.count == 1, targetIDs.count > 1 else {
            pasteClips(to: playhead.date, on: targetIDs.first ?? playhead.photographerID)
            return
        }
        let pasted = targetIDs.flatMap { photographerID in
            MetadataTimelineEditing.copies(
                of: copiedClips,
                anchoredAt: playhead.date,
                on: photographerID
            )
        }
        finishPasting(pasted)
    }

    func pasteClips(to date: Date, on photographerID: UUID) {
        guard !copiedClips.isEmpty else { return }
        let pasted = MetadataTimelineEditing.copies(
            of: copiedClips,
            anchoredAt: date,
            on: photographerID
        )
        finishPasting(pasted, playhead: TimelinePlayhead(photographerID: photographerID, date: date))
    }

    func deleteClipAtPlayhead() {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard let clip = clipAtPlayhead else { return }
        draft.clips.removeAll { $0.id == clip.id }
        if draft.clips.isEmpty { draft.isEnabled = false }
        selectedClipIDs.remove(clip.id)
        if editingClipID == clip.id { editingClipID = nil }
        rangeSelectionAnchor = nil
    }

    func deleteSelectedClips() {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard !selectedClipIDs.isEmpty else { return }
        draft.clips.removeAll { selectedClipIDs.contains($0.id) }
        if draft.clips.isEmpty { draft.isEnabled = false }
        selectedClipIDs = []
    }

    func selectAllClipsForDay() {
        selectedClipIDs = Set(draft.clips.filter {
            $0.overlaps(dayContaining: selectedDate, calendar: calendar)
        }.map(\.id))
    }

    func copyAllProgramming(on day: Date) {
        let sourceDay = calendar.startOfDay(for: day)
        let clips = MetadataTimelineEditing.clips(
            from: draft.clips,
            restrictedTo: sourceDay,
            calendar: calendar
        )
        let assignedPhotographerIDs = draft.photographerIDs(on: sourceDay, calendar: calendar)
        let profilesByID = Dictionary(uniqueKeysWithValues: draft.photographers.map { ($0.id, $0) })
        let photographers = assignedPhotographerIDs.compactMap { profilesByID[$0] }
        copiedDayProgramming = clips.isEmpty && photographers.isEmpty
            ? nil
            : CopiedMetadataDay(
                sourceDay: sourceDay,
                photographers: photographers,
                clips: clips
            )
    }

    func pasteDayProgramming(to day: Date) {
        guard let copiedDayProgramming else { return }
        let targetDay = calendar.startOfDay(for: day)
        let pasted = MetadataTimelineEditing.copies(
            of: copiedDayProgramming.clips,
            fromDay: copiedDayProgramming.sourceDay,
            toDay: targetDay,
            calendar: calendar
        )
        guard !pasted.isEmpty || !copiedDayProgramming.photographers.isEmpty else { return }
        let existingPhotographerIDs = Set(draft.photographers.map(\.id))
        draft.photographers.append(contentsOf: copiedDayProgramming.photographers.filter {
            !existingPhotographerIDs.contains($0.id)
        })
        for photographer in copiedDayProgramming.photographers {
            draft.addPhotographerTrack(photographer.id, on: targetDay, calendar: calendar)
        }
        draft.clips.append(contentsOf: pasted)
        for clip in pasted {
            draft.ensurePhotographerTracks(for: clip, calendar: calendar)
        }
        selectedDate = targetDay
        selectedClipIDs = Set(pasted.map(\.id))
        selectedPhotographerID = pasted.first?.photographerID ?? copiedDayProgramming.photographers.first?.id
        selectedPhotographerIDs = Set(pasted.map(\.photographerID))
        if selectedPhotographerIDs.isEmpty, let selectedPhotographerID {
            selectedPhotographerIDs = [selectedPhotographerID]
        }
        playhead = nil
    }

    func moveClip(
        _ clip: MetadataScheduleClip,
        by interval: TimeInterval,
        trackOffset: Int = 0,
        duplicating: Bool
    ) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        if selectedClipIDs.contains(clip.id), selectedClipIDs.count > 1 {
            moveSelectedClips(anchoredBy: clip, by: interval, trackOffset: trackOffset)
            return
        }

        var changed = MetadataTimelineEditing.moving(
            clip,
            by: interval,
            snapMinutes: snapMinutes,
            calendar: calendar
        )
        if trackOffset != 0,
           let sourceIndex = timelinePhotographers.firstIndex(where: { $0.id == clip.photographerID }) {
            let targetIndex = min(max(sourceIndex + trackOffset, 0), timelinePhotographers.count - 1)
            changed.photographerID = timelinePhotographers[targetIndex].id
        }
        if duplicating {
            changed.id = UUID()
            draft.clips.append(changed)
            draft.ensurePhotographerTracks(for: changed, calendar: calendar)
            selectedClipIDs = [changed.id]
            selectedPhotographerID = changed.photographerID
            selectedPhotographerIDs = [changed.photographerID]
            retargetPlayhead(to: changed.photographerID)
        } else {
            applyClipChange(changed)
        }
    }

    private func moveSelectedClips(
        anchoredBy anchor: MetadataScheduleClip,
        by interval: TimeInterval,
        trackOffset requestedTrackOffset: Int
    ) {
        let selected = draft.clips.filter { selectedClipIDs.contains($0.id) }
        guard selected.count > 1 else { return }

        let movedAnchor = MetadataTimelineEditing.moving(
            anchor,
            by: interval,
            snapMinutes: snapMinutes,
            calendar: calendar
        )
        let snappedInterval = movedAnchor.startsAt.timeIntervalSince(anchor.startsAt)
        let photographers = timelinePhotographers
        let trackIndices = selected.compactMap { clip in
            photographers.firstIndex(where: { $0.id == clip.photographerID })
        }
        let trackOffset: Int
        if trackIndices.count == selected.count,
           let firstTrackIndex = trackIndices.min(),
           let lastTrackIndex = trackIndices.max() {
            trackOffset = min(
                max(requestedTrackOffset, -firstTrackIndex),
                photographers.count - 1 - lastTrackIndex
            )
        } else {
            trackOffset = 0
        }

        let changed = selected.map { clip in
            var moved = clip
            moved.startsAt = clip.startsAt.addingTimeInterval(snappedInterval)
            moved.endsAt = clip.endsAt.addingTimeInterval(snappedInterval)
            if trackOffset != 0,
               let sourceIndex = photographers.firstIndex(where: { $0.id == clip.photographerID }) {
                moved.photographerID = photographers[sourceIndex + trackOffset].id
            }
            return moved
        }
        let anchorPhotographerID = changed.first(where: { $0.id == anchor.id })?.photographerID
            ?? anchor.photographerID
        applyClipChanges(
            changed,
            selecting: Set(changed.map(\.id)),
            primaryPhotographerID: anchorPhotographerID
        )
    }

    func placePlayhead(on photographerID: UUID, at date: Date) {
        playhead = TimelinePlayhead(photographerID: photographerID, date: date)
        if selectedPhotographerIDs.contains(photographerID) {
            selectedPhotographerID = photographerID
        } else {
            setSingleSelectedPhotographer(photographerID)
        }
        selectedClipIDs = []
    }

    func resizeClip(_ clip: MetadataScheduleClip, edge: MetadataClipResizeEdge, by interval: TimeInterval) {
        let changed = MetadataTimelineEditing.resizing(
            clip,
            edge: edge,
            by: interval,
            snapMinutes: snapMinutes,
            calendar: calendar
        )
        let originallyCrossedMidnight = !calendar.isDate(clip.startsAt, inSameDayAs: clip.endsAt)
        let nowCrossesMidnight = !calendar.isDate(changed.startsAt, inSameDayAs: changed.endsAt)
        if nowCrossesMidnight && !originallyCrossedMidnight {
            pendingClipChange = PendingClipChange(clip: changed)
        } else {
            applyClipChange(changed)
        }
    }

    func resizeBoundary(
        between leading: MetadataScheduleClip,
        and trailing: MetadataScheduleClip,
        by interval: TimeInterval
    ) {
        let changed = MetadataTimelineEditing.resizingBoundary(
            between: leading,
            and: trailing,
            by: interval,
            snapMinutes: snapMinutes,
            calendar: calendar
        )
        guard changed.leading != leading || changed.trailing != trailing else { return }
        applyClipChanges(
            [changed.leading, changed.trailing],
            selecting: [leading.id],
            primaryPhotographerID: leading.photographerID
        )
    }

    func applyClipChange(_ clip: MetadataScheduleClip) {
        applyClipChanges(
            [clip],
            selecting: [clip.id],
            primaryPhotographerID: clip.photographerID
        )
    }

    private func applyClipChanges(
        _ clips: [MetadataScheduleClip],
        selecting selectedIDs: Set<UUID>,
        primaryPhotographerID: UUID
    ) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        let clipsByID = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0) })
        let existingIDs = Set(draft.clips.map(\.id))
        guard Set(clipsByID.keys).isSubset(of: existingIDs) else { return }

        var changedDraft = draft
        for index in changedDraft.clips.indices {
            guard let changed = clipsByID[changedDraft.clips[index].id] else { continue }
            changedDraft.clips[index] = changed
        }
        for clip in clips {
            changedDraft.ensurePhotographerTracks(for: clip, calendar: calendar)
        }
        draft = changedDraft
        selectedClipIDs = selectedIDs
        selectedPhotographerID = primaryPhotographerID
        selectedPhotographerIDs = Set(clips.map(\.photographerID))
        retargetPlayhead(to: primaryPhotographerID)
    }

    func selectAdjacentTrack(offset: Int) {
        guard !timelinePhotographers.isEmpty else { return }
        let selected = selectedClipIDs.count == 1
            ? draft.clips.first(where: { $0.id == selectedClipIDs.first })
            : nil
        let currentPhotographerID = selected?.photographerID ?? selectedPhotographerID
        let currentIndex = timelinePhotographers.firstIndex(where: { $0.id == currentPhotographerID }) ?? 0
        let targetIndex = min(max(currentIndex + offset, 0), timelinePhotographers.count - 1)
        let targetPhotographer = timelinePhotographers[targetIndex]
        let referenceDate = playhead?.date ?? selected?.startsAt
        setSingleSelectedPhotographer(targetPhotographer.id)
        if let referenceDate {
            playhead = TimelinePlayhead(photographerID: targetPhotographer.id, date: referenceDate)
        }
        selectedClipIDs = clipAtPlayhead.map { [$0.id] } ?? []
    }

    func movePlayhead(bySnapIntervals intervalCount: Int, extendingSelection: Bool = false) {
        guard intervalCount != 0,
              let photographerID = selectedPhotographerID ?? timelinePhotographers.first?.id else { return }
        let dayStart = calendar.startOfDay(for: selectedDate)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        let step = TimeInterval(max(snapMinutes, 1) * 60)
        let latest = extendingSelection ? nextDay : nextDay.addingTimeInterval(-step)
        let origin = playhead?.date
            ?? selectedClipIDs.compactMap { id in draft.clips.first(where: { $0.id == id })?.startsAt }.min()
            ?? dayStart
        let snappedOrigin = MetadataTimelineEditing.snapped(origin, toMinutes: snapMinutes, calendar: calendar)
        let target = snappedOrigin.addingTimeInterval(TimeInterval(intervalCount) * step)
        let clamped = min(max(target, dayStart), latest)
        let anchor = extendingSelection ? (rangeSelectionAnchor ?? min(max(origin, dayStart), nextDay)) : nil
        selectedPhotographerID = photographerID
        playhead = TimelinePlayhead(photographerID: photographerID, date: clamped)
        rangeSelectionAnchor = anchor
        selectedClipIDs = extendingSelection ? [] : (clipAtPlayhead.map { [$0.id] } ?? [])
        if selectedPhotographerIDs.isEmpty {
            selectedPhotographerIDs = [photographerID]
        }
    }

    func moveDay(by value: Int) {
        selectedDate = calendar.date(byAdding: .day, value: value, to: selectedDate) ?? selectedDate
        playhead = nil
        reconcileSelectionWithSelectedDay()
    }

    func movePhotographerTrack(_ photographerID: UUID, before destinationID: UUID) {
        draft.movePhotographerTrack(
            photographerID,
            before: destinationID,
            on: selectedDate,
            calendar: calendar
        )
    }

    func clearPlayheadIfOutsideSelectedDay() {
        if let playhead, !calendar.isDate(playhead.date, inSameDayAs: selectedDate) {
            self.playhead = nil
        }
        reconcileSelectionWithSelectedDay()
    }

    private func reconcileSelectionWithSelectedDay() {
        selectedClipIDs = selectedClipIDs.filter { id in
            draft.clips.first(where: { $0.id == id })?.overlaps(dayContaining: selectedDate, calendar: calendar) == true
        }
        let selectedClips = draft.clips.filter { selectedClipIDs.contains($0.id) }
        if let selected = selectedClips.first {
            selectedPhotographerID = selected.photographerID
            selectedPhotographerIDs = Set(selectedClips.map(\.photographerID))
            return
        }

        let visibleIDs = Set(timelinePhotographers.map(\.id))
        selectedPhotographerIDs.formIntersection(visibleIDs)
        if selectedPhotographerID.map({ visibleIDs.contains($0) }) != true {
            selectedPhotographerID = timelinePhotographers.first?.id
        }
        if selectedPhotographerIDs.isEmpty, let selectedPhotographerID {
            selectedPhotographerIDs = [selectedPhotographerID]
        }
    }

    func refreshSavedMetadata(in store: AppStore) {
        guard let loadedJobID, draft == lastSavedDraft,
              let latest = store.jobs.first(where: { $0.id == loadedJobID })?.metadataAutomation,
              latest != draft else { return }
        draft = latest
        lastSavedDraft = latest
        store.metadataDraftsBeingEdited.remove(loadedJobID)
    }

    @discardableResult
    func save(in store: AppStore) -> Bool {
        // Also protect the short interval before SwiftUI publishes the draft's dirty flag.
        if let loadedJobID, let base = lastSavedDraft,
           let latest = store.jobs.first(where: { $0.id == loadedJobID })?.metadataAutomation,
           latest != base {
            do {
                let merged = try SharedMetadataDocument.merge(base: SharedMetadataDocument(base),
                    local: SharedMetadataDocument(draft), remote: SharedMetadataDocument(latest))
                draft = try merged.applying(to: draft, replacing: SharedMetadataDocument(base), range: nil, timeZone: TimeZone.current.identifier)
            } catch {
                store.alertMessage = "The calendar changed while this draft was open. Your draft is retained; the newer saved version has not been overwritten. " + error.localizedDescription
                saveConfirmation = false
                return false
            }
        }
        guard canAutosaveDraft(in: store),
              let loadedJobID,
              store.saveMetadataAutomation(draft, for: loadedJobID) else {
            saveConfirmation = false
            return false
        }
        lastSavedDraft = draft
        store.metadataDraftsBeingEdited.remove(loadedJobID)
        saveConfirmation = true
        return true
    }

    private func uniquePrefix() -> String {
        let used = Set(draft.photographers.flatMap(\.normalizedPrefixes))
        for prefix in ["AAA", "BBB", "CCC", "DDD", "EEE", "FFF", "GGG"] where !used.contains(prefix) {
            return prefix
        }
        var number = draft.photographers.count + 1
        while used.contains("P\(number)") { number += 1 }
        return "P\(number)"
    }

    private func setSingleSelectedPhotographer(_ photographerID: UUID?) {
        selectedPhotographerID = photographerID
        selectedPhotographerIDs = Set([photographerID].compactMap { $0 })
        if let photographerID {
            retargetPlayhead(to: photographerID)
        }
    }

    private func retargetPlayhead(to photographerID: UUID) {
        guard let playhead else { return }
        self.playhead = TimelinePlayhead(photographerID: photographerID, date: playhead.date)
    }

    private func finishPasting(
        _ pasted: [MetadataScheduleClip],
        playhead newPlayhead: TimelinePlayhead? = nil
    ) {
        beginTimelineEdit()
        defer { endTimelineEdit() }
        guard !pasted.isEmpty else { return }
        draft.clips.append(contentsOf: pasted)
        for clip in pasted {
            draft.ensurePhotographerTracks(for: clip, calendar: calendar)
        }
        selectedClipIDs = Set(pasted.map(\.id))
        if let newPlayhead {
            playhead = newPlayhead
            selectedPhotographerID = newPlayhead.photographerID
            selectedPhotographerIDs = [newPlayhead.photographerID]
        }
    }
}

private func performMetadataPreview(
    job: SyncJob,
    endpoint: Endpoint,
    automation: MetadataAutomation,
    faceRecognitionContext: MetadataFaceRecognitionContext?
) async throws -> MetadataProgrammingPreview {
    if let message = job.metadataFaceRecognitionRuntimeBlocker(
        runtimeAvailable: faceRecognitionContext != nil
    ) {
        throw AppError.invalidConfiguration(message)
    }
    let folderAccess = try BookmarkAccess(endpoint: endpoint)
    let folderURL = try MetadataPreviewService.localFolderURL(
        selectedRoot: folderAccess.url,
        usesManagedFolderStructure: job.usesManagedFolderStructure
    )
    let filter = job.filter
    let task = Task.detached(priority: .userInitiated) {
        _ = folderAccess
        var enabledDraft = automation
        enabledDraft.isEnabled = true
        return try await MetadataPreviewService.previewLocalFolder(
            at: folderURL,
            automation: enabledDraft,
            geocoding: job.metadataGeocoding,
            faceRecognition: job.metadataFaceRecognition,
            faceRecognitionContext: faceRecognitionContext,
            autoDraft: job.metadataAutoDraft,
            filter: filter,
            processingTimeZone: try job.validatedMetadataProcessingTimeZone
        )
    }
    let result = try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
    return MetadataProgrammingPreview(folderName: folderURL.lastPathComponent, result: result)
}
