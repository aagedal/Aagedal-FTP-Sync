import AppKit
import Combine
import Foundation
import ServiceManagement

enum AppSettingsTab: Hashable {
    case general, servers, photographers, metadataSync, peopleLibrary, voiceMemos
}

enum MetadataSyncSettingsTab: Hashable {
    case calendars, members, hostingChecks
}

enum MetadataReprocessPhase: Equatable, Sendable {
    case idle
    case preflighting
    case ready(Date, MetadataReprocessScope, MetadataReprocessFilter, MetadataReprocessPreflight)
    case running
    case cancelling
    case cancelled
    case succeeded(Date, MetadataReprocessResult)
    case failed(String)
}

struct MetadataProgrammingClipRequest: Equatable, Sendable {
    let id = UUID()
    let jobID: UUID
    let clipID: UUID
    let date: Date
}

struct MetadataClipPositionUpdate: Equatable, Sendable {
    let id = UUID()
    let jobID: UUID
    let clipID: UUID
    let position: ScheduledGPSPosition
}

@MainActor
final class AppStore: ObservableObject {
    @Published var settingsTab: AppSettingsTab = .general
    @Published var metadataSyncSettingsJobID: UUID?
    @Published var metadataSyncSettingsTab: MetadataSyncSettingsTab = .calendars
    @Published var metadataDraftsBeingEdited: Set<UUID> = []
    @Published private(set) var jobs: [SyncJob]
    @Published private(set) var metadataPresets: [MetadataPreset]
    @Published private(set) var photographerLibrary: [PhotographerProfile]
    @Published private(set) var serverProfiles: [ServerProfile]
    @Published private(set) var metadataAuditEntries: [UUID: [MetadataAuditEntry]] = [:]
    @Published private(set) var syncFailureEntries: [UUID: [SyncFailureRecord]] = [:]
    @Published private(set) var phases: [UUID: JobPhase] = [:]
    @Published private(set) var metadataReprocessPhases: [UUID: MetadataReprocessPhase] = [:]
    @Published private(set) var resettingJobs: Set<UUID> = []
    @Published private(set) var launchAtLoginStatus: SMAppService.Status = .notRegistered
    @Published var selectedJobID: UUID?
    @Published var metadataMapRequestedDate: Date?
    @Published private(set) var metadataProgrammingClipRequest: MetadataProgrammingClipRequest?
    @Published private(set) var metadataClipPositionUpdate: MetadataClipPositionUpdate?
    @Published var alertMessage: String?
    @Published private(set) var newJobDraftRequestID: UUID?

    private let persistenceCoordinator: AppPersistenceCoordinator
    private let configurationTransferCoordinator = ConfigurationTransferCoordinator()
    private let metadataLibraryCoordinator: MetadataLibraryCoordinator
    private let metadataCalendarRepository: MetadataCalendarRepository?
    let peopleLibraryController: PeopleLibraryController?
    private let launchAtLoginCoordinator: any LaunchAtLoginCoordinating
    private let sourceSignatureRepository: SourceSignatureRepository
    private let downloadManifestRepository: DownloadManifestRepository
    private let jobResetService: JobResetService
    private let engine: SyncEngine
    let faceRecognitionContext: MetadataFaceRecognitionContext?
    private let syncConcurrencyController: SyncConcurrencyController
    private let failureNotificationCoordinator: SyncFailureNotificationCoordinator
    @Published private(set) var isSuspendedForExternalWriter = false

    private let scheduler: SyncScheduler
    private let jobDraftTemplate: SyncJob?
    private var metadataReprocessTasks: [UUID: Task<Void, Never>] = [:]
    private var resetTasks: [UUID: Task<Void, Never>] = [:]
    private var sourceSignatureMaintenanceTasks: [UUID: Task<Void, Never>] = [:]
    private var transferTotals = JobTransferTotals()

    init(
        repository: JobRepository = JobRepository(),
        metadataPresetRepository: MetadataPresetRepository = MetadataPresetRepository(),
        photographerProfileRepository: PhotographerProfileRepository = PhotographerProfileRepository(),
        serverProfileRepository: ServerProfileRepository = ServerProfileRepository(),
        metadataAuditRepository: MetadataAuditRepository = MetadataAuditRepository(),
        syncFailureRepository: SyncFailureRepository = SyncFailureRepository(),
        sourceSignatureRepository: SourceSignatureRepository = SourceSignatureRepository(),
        downloadManifestRepository: DownloadManifestRepository = DownloadManifestRepository(),
        jobResetService: JobResetService? = nil,
        keychain: KeychainStore = KeychainStore(),
        engine: SyncEngine? = nil,
        syncConcurrencyController: SyncConcurrencyController = SyncConcurrencyController(),
        failureNotificationCoordinator: SyncFailureNotificationCoordinator = SyncFailureNotificationCoordinator(),
        launchAtLoginCoordinator: any LaunchAtLoginCoordinating = LaunchAtLoginCoordinator(),
        jobDraftTemplate: SyncJob? = nil,
        retainedCredentialIDs: Set<String> = [],
        allowsCredentialGarbageCollection: Bool = true,
        preloadedPersistence: AppPersistenceLoadResult? = nil,
        startsJobsOnInitialization: Bool = true,
        metadataCalendarRepository: MetadataCalendarRepository? = nil,
        peopleLibraryRepository: PeopleLibraryRepository? = nil,
        peopleLibraryPackageService: PeopleLibraryPackageService = PeopleLibraryPackageService(),
        faceRecognitionContext: MetadataFaceRecognitionContext? = nil
    ) {
        let persistenceCoordinator = AppPersistenceCoordinator(
            jobRepository: repository,
            metadataPresetRepository: metadataPresetRepository,
            photographerProfileRepository: photographerProfileRepository,
            serverProfileRepository: serverProfileRepository,
            metadataAuditRepository: metadataAuditRepository,
            syncFailureRepository: syncFailureRepository,
            keychain: keychain,
            retainedCredentialIDs: retainedCredentialIDs,
            allowsCredentialGarbageCollection: allowsCredentialGarbageCollection
        )
        self.persistenceCoordinator = persistenceCoordinator
        self.metadataCalendarRepository = metadataCalendarRepository
        peopleLibraryController = peopleLibraryRepository.map {
            PeopleLibraryController(repository: $0, packageService: peopleLibraryPackageService)
        }
        metadataLibraryCoordinator = MetadataLibraryCoordinator(
            persistenceCoordinator: persistenceCoordinator,
            validateActivation: { jobs, photographers in
                try Self.validateMetadataActivation(jobs: jobs,
                    hasActivatedLibraryValues: photographers.contains(where: \.hasActivatedTemplates),
                    calendarRepository: metadataCalendarRepository)
            }
        )
        self.sourceSignatureRepository = sourceSignatureRepository
        self.downloadManifestRepository = downloadManifestRepository
        self.faceRecognitionContext = faceRecognitionContext
        self.jobResetService = jobResetService ?? JobResetService(
            downloadManifestRepository: downloadManifestRepository
        )
        self.engine = engine ?? SyncEngine(
            faceRecognitionContext: faceRecognitionContext,
            sourceSignatureRepository: sourceSignatureRepository,
            downloadManifestRepository: downloadManifestRepository
        )
        self.syncConcurrencyController = syncConcurrencyController
        self.failureNotificationCoordinator = failureNotificationCoordinator
        self.launchAtLoginCoordinator = launchAtLoginCoordinator
        self.jobDraftTemplate = jobDraftTemplate
        scheduler = SyncScheduler()
        let persistenceLoad = preloadedPersistence ?? persistenceCoordinator.load()
        jobs = persistenceLoad.state.jobs
        metadataPresets = persistenceLoad.state.metadataPresets
        photographerLibrary = persistenceLoad.state.photographerLibrary
        serverProfiles = persistenceLoad.state.serverProfiles
        metadataAuditEntries = persistenceLoad.state.metadataAuditEntries
        syncFailureEntries = persistenceLoad.state.syncFailureEntries
        for warning in persistenceLoad.warnings {
            appendAlert(warning)
        }
        refreshLaunchAtLoginStatus()
        selectedJobID = jobs.last?.id
        for index in jobs.indices {
            jobs[index].intervalSeconds = max(jobs[index].intervalSeconds, 5)
            let configuredToStart = jobs[index].startsOnAppLaunch
            let usesServerProfile = jobs[index].left.serverProfileID != nil
                || jobs[index].right.serverProfileID != nil
            let requiresRecoveredConfigurationReview = persistenceLoad.jobsRecoveredFromBackup
                || (persistenceLoad.serverProfilesRecoveredFromBackup && usesServerProfile)
            let runtimeBlocked = metadataFaceRecognitionRuntimeBlocker(for: jobs[index]) != nil
            let shouldStart = startsJobsOnInitialization && !requiresRecoveredConfigurationReview
                && !runtimeBlocked && configuredToStart
            jobs[index].startOnAppLaunch = configuredToStart
            jobs[index].isEnabled = shouldStart
            phases[jobs[index].id] = .stopped
        }
        scheduler.delegate = self
        if startsJobsOnInitialization { scheduler.restart(with: jobs) }
    }

    /// Construct a paused runtime only AFTER the complete v3 root has passed
    /// migration/current-store admission under writer exclusion. Calendar
    /// construction, lifetime ownership and explicit start/recovery policy remain
    /// the bootstrap coordinator and startup controller's job.
    /// The strict load throws before any AppStore or scheduler exists; all eight
    /// repositories, the default engine and reset service use this one layout.
    static func makePausedForValidatedStorage(
        _ storage: AppStorageLayout,
        retainedCredentialIDs: Set<String>,
        allowsCredentialGarbageCollection: Bool,
        keychain: KeychainStore = KeychainStore(),
        launchAtLoginCoordinator: any LaunchAtLoginCoordinating = LaunchAtLoginCoordinator(),
        faceRecognitionContext: MetadataFaceRecognitionContext? = nil
    ) throws -> AppStore {
        guard storage.storageFormat == .version3 else { throw AppPersistenceStartupError.unsupportedStorage }
        let jobs = JobRepository(storage: storage)
        let presets = MetadataPresetRepository(storage: storage)
        let photographers = PhotographerProfileRepository(storage: storage)
        let profiles = ServerProfileRepository(storage: storage)
        let audits = MetadataAuditRepository(storage: storage)
        let failures = SyncFailureRepository(storage: storage)
        let coordinator = AppPersistenceCoordinator(
            jobRepository: jobs, metadataPresetRepository: presets,
            photographerProfileRepository: photographers, serverProfileRepository: profiles,
            metadataAuditRepository: audits, syncFailureRepository: failures, keychain: keychain,
            retainedCredentialIDs: retainedCredentialIDs,
            allowsCredentialGarbageCollection: allowsCredentialGarbageCollection)
        let loaded = try coordinator.loadForValidatedStartup()
        return AppStore(repository: jobs, metadataPresetRepository: presets,
            photographerProfileRepository: photographers, serverProfileRepository: profiles,
            metadataAuditRepository: audits, syncFailureRepository: failures,
            sourceSignatureRepository: SourceSignatureRepository(storage: storage),
            downloadManifestRepository: DownloadManifestRepository(storage: storage),
            keychain: keychain, launchAtLoginCoordinator: launchAtLoginCoordinator,
            retainedCredentialIDs: retainedCredentialIDs,
            allowsCredentialGarbageCollection: allowsCredentialGarbageCollection,
            preloadedPersistence: loaded, startsJobsOnInitialization: false,
            metadataCalendarRepository: MetadataCalendarRepository(storage: storage),
            peopleLibraryRepository: PeopleLibraryRepository(root: storage.peopleLibraryDirectory),
            faceRecognitionContext: faceRecognitionContext)
    }

    deinit {
        for task in metadataReprocessTasks.values { task.cancel() }
        for task in resetTasks.values { task.cancel() }
        for task in sourceSignatureMaintenanceTasks.values { task.cancel() }
    }

    func addJob() -> SyncJob {
        let job = makeJobDraft()
        let updatedJobs = jobs + [job]
        guard persistAndPublishJobs(updatedJobs) else { return job }
        selectedJobID = job.id
        phases[job.id] = .stopped
        return job
    }

    func makeJobDraft() -> SyncJob {
        var job = jobDraftTemplate ?? SyncJob()
        job.id = UUID()
        job.name = uniqueName()
        job.isEnabled = false
        job.startsOnAppLaunch = false
        return job
    }

    func requestNewJobDraft() {
        newJobDraftRequestID = UUID()
    }

    @discardableResult
    func saveJob(_ job: SyncJob, leftPassword: String, rightPassword: String) -> Bool {
        guard admitConfigurationChange() else { return false }
        guard !isJobResetting(job.id) else {
            alertMessage = "Wait for Reset Job to finish before saving changes to this job."
            return false
        }
        var resolvedJob: SyncJob
        do {
            resolvedJob = try job.resolvingServerProfiles(in: serverProfiles)
            if resolvedJob.metadataAutomation?.hasActivatedTemplates == true || resolvedJob.metadataGeocoding?.isEnabled == true,
               resolvedJob.metadataProcessingTimeZoneIdentifier == nil {
                resolvedJob.metadataProcessingTimeZoneIdentifier = TimeZone.current.identifier
            }
            try resolvedJob.validateMetadataTemplateActivationContext()
            try Self.validateMetadataActivation(jobs: [resolvedJob], calendarRepository: metadataCalendarRepository)
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
        if let message = resolvedJob.validationMessage {
            alertMessage = message
            return false
        }
        if let targetID = resolvedJob.triggeredJobID,
           resolvedJob.wouldCreateTriggerCycle(triggering: targetID, in: jobs) {
            alertMessage = "Chained sync jobs cannot form a trigger cycle."
            return false
        }
        if let message = metadataFaceRecognitionSchedulingBlocker(for: resolvedJob) {
            alertMessage = message
            return false
        }
        let previousJob = jobs.first(where: { $0.id == job.id })
        let wasEnabled = previousJob?.isEnabled ?? false
        do {
            let result = try persistenceCoordinator.saveJob(
                previousJobs: jobs,
                serverProfiles: serverProfiles,
                draftJob: resolvedJob,
                leftPassword: leftPassword,
                rightPassword: rightPassword
            )
            jobs = result.jobs
            scheduleSourceSignatureMaintenance(jobID: result.savedJob.id)
            for warning in result.cleanupWarnings {
                appendAlert("An obsolete saved password could not be removed: \(warning)")
            }
            if result.savedJob.isEnabled, !wasEnabled { transferTotals.reset(jobID: result.savedJob.id) }
            scheduler.reschedule(result.savedJob.id, job: result.savedJob)
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func saveServerProfile(_ profile: ServerProfile, password: String) -> Bool {
        guard admitConfigurationChange() else { return false }
        if let message = profile.validationMessage {
            alertMessage = message
            return false
        }
        let affectedJobIDs = Set(jobs.compactMap { job in
            job.left.serverProfileID == profile.id || job.right.serverProfileID == profile.id
                ? job.id
                : nil
        })
        do {
            let result = try persistenceCoordinator.saveServerProfile(
                previousJobs: jobs,
                previousProfiles: serverProfiles,
                draftProfile: profile,
                password: password
            )
            jobs = result.jobs
            serverProfiles = result.profiles
            for warning in result.cleanupWarnings {
                appendAlert("An obsolete saved password could not be removed: \(warning)")
            }
            for jobID in affectedJobIDs {
                scheduleSourceSignatureMaintenance(jobID: jobID)
                scheduler.reschedule(jobID, job: jobs.first(where: { $0.id == jobID }))
            }
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    func serverProfileUsages(for profileID: UUID) -> [ServerProfileUsage] {
        jobs.compactMap { $0.serverProfileUsage(for: profileID) }.sorted {
            let comparison = $0.jobName.localizedCaseInsensitiveCompare($1.jobName)
            return comparison == .orderedSame
                ? $0.jobID.uuidString < $1.jobID.uuidString
                : comparison == .orderedAscending
        }
    }

    @discardableResult
    func duplicateServerProfile(_ profileID: UUID) -> ServerProfile? {
        guard admitConfigurationChange() else { return nil }
        do {
            let result = try persistenceCoordinator.duplicateServerProfile(
                profileID: profileID,
                jobs: jobs,
                previousProfiles: serverProfiles
            )
            jobs = result.jobs
            serverProfiles = result.profiles
            for warning in result.cleanupWarnings {
                appendAlert("An obsolete saved password could not be removed: \(warning)")
            }
            return result.savedProfile
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func removeServerProfile(_ profileID: UUID) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            let result = try persistenceCoordinator.removeServerProfile(
                profileID: profileID,
                jobs: jobs,
                previousProfiles: serverProfiles
            )
            serverProfiles = result.profiles
            for warning in result.cleanupWarnings {
                appendAlert("The removed server password could not be deleted: \(warning)")
            }
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    func updateFilter(jobID: UUID, preset: FilterPreset) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        var updatedJobs = jobs
        updatedJobs[index].filter.preset = preset
        _ = persistAndPublishJobs(updatedJobs)
    }

    func updateInterval(jobID: UUID, seconds: Double) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        var updatedJobs = jobs
        updatedJobs[index].intervalSeconds = min(max(seconds, 5), 300)
        guard persistAndPublishJobs(updatedJobs) else { return }
        scheduler.reschedule(jobID, job: jobs.first(where: { $0.id == jobID }))
    }

    func updateFileAge(jobID: UUID, recentHours: Int?) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard recentHours != nil || jobs[index].targetCleanup == nil else {
            alertMessage = "Turn off automatic cleanup in Job Settings before choosing Any age."
            return
        }
        var updatedJobs = jobs
        updatedJobs[index].filter.recentHours = recentHours
        if let recentHours,
           let cleanup = updatedJobs[index].targetCleanup,
           cleanup.olderThanHours <= recentHours {
            updatedJobs[index].targetCleanup?.olderThanHours = recentHours + 1
        }
        _ = persistAndPublishJobs(updatedJobs)
    }

    @discardableResult
    func saveMetadataAutomation(_ automation: MetadataAutomation, for jobID: UUID) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            guard let updated = try metadataLibraryCoordinator.saveAutomation(
                automation,
                for: jobID,
                state: metadataLibraryState
            ) else { return false }
            jobs = updated.jobs
            photographerLibrary = updated.photographers
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    /// A received calendar only updates its linked job, not the global photographer library.
    @discardableResult
    func applySyncedMetadataAutomation(_ automation: MetadataAutomation, for jobID: UUID,
                                      protocolVersion: MetadataCalendarProtocol = .legacy) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            try MetadataCalendarNamespaceGate.validate(automation, for: protocolVersion)
            if let metadataCalendarRepository {
                if protocolVersion == .templates, metadataCalendarRepository.storageFormat != .version3 {
                    throw MetadataTemplateRecordError.invalidSource
                }
                let state = try metadataCalendarRepository.load()
                let bindings = state.bindings.filter { $0.jobID == jobID }
                guard bindings.count <= 1,
                      bindings.allSatisfy({ $0.snapshot.compatibility.protocolVersion == protocolVersion }),
                      protocolVersion != .templates || bindings.count == 1,
                      !state.pendingMigrations.contains(where: { $0.source.jobID == jobID && $0.isPending }) else {
                    throw MetadataTemplateRecordError.invalidSource
                }
            } else if protocolVersion == .templates {
                throw MetadataTemplateRecordError.invalidSource
            }
        }
        catch { alertMessage = error.localizedDescription; return false }
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), automation.validationMessage == nil else { return false }
        var updated = jobs
        updated[index].metadataAutomation = automation
        if automation.hasActivatedTemplates, updated[index].metadataProcessingTimeZoneIdentifier == nil {
            updated[index].metadataProcessingTimeZoneIdentifier = TimeZone.current.identifier
        }
        do { try updated[index].validateMetadataTemplateActivationContext() }
        catch { alertMessage = error.localizedDescription; return false }
        if jobs[index] == updated[index] { return true }
        return persistAndPublishJobs(updated, errorPrefix: "Synced metadata could not be saved")
    }

    @discardableResult
    func updateMetadataClipPosition(
        _ position: ScheduledGPSPosition,
        clipID: UUID,
        jobID: UUID
    ) -> Bool {
        guard let job = jobs.first(where: { $0.id == jobID }),
              var automation = job.metadataAutomation,
              let clipIndex = automation.clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        automation.clips[clipIndex].gpsPosition = position
        guard saveMetadataAutomation(automation, for: jobID) else { return false }
        metadataClipPositionUpdate = MetadataClipPositionUpdate(
            jobID: jobID,
            clipID: clipID,
            position: position
        )
        return true
    }

    func requestMetadataProgramming(for clipID: UUID, jobID: UUID, at date: Date) {
        selectedJobID = jobID
        metadataProgrammingClipRequest = MetadataProgrammingClipRequest(
            jobID: jobID,
            clipID: clipID,
            date: date
        )
    }

    func consumeMetadataProgrammingClipRequest(_ requestID: UUID) {
        guard metadataProgrammingClipRequest?.id == requestID else { return }
        metadataProgrammingClipRequest = nil
    }

    func photographerUsageCount(_ photographerID: UUID) -> Int {
        metadataLibraryCoordinator.usageCount(for: photographerID, in: jobs)
    }

    func photographerLibraryExportData() -> Data? {
        do {
            return try metadataLibraryCoordinator.exportData(for: photographerLibrary)
        } catch {
            alertMessage = "The photographer list could not be exported: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func importPhotographerLibrary(from data: Data) -> PhotographerLibraryImportResult? {
        guard admitConfigurationChange() else { return nil }
        do {
            let importResult = try metadataLibraryCoordinator.importLibrary(
                from: data,
                state: metadataLibraryState
            )
            jobs = importResult.state.jobs
            photographerLibrary = importResult.state.photographers
            return importResult.result
        } catch {
            alertMessage = "The photographers could not be imported: \(error.localizedDescription)"
            return nil
        }
    }

    func configurationExportData(
        scope: ConfigurationTransferScope,
        password: String?
    ) -> Data? {
        do {
            return try configurationTransferCoordinator.exportData(
                scope: scope,
                password: password,
                state: currentConfigurationTransferState
            )
        } catch {
            alertMessage = "The configuration could not be exported: \(error.localizedDescription)"
            return nil
        }
    }

    func metadataProgrammingExportData(
        for job: SyncJob,
        automation: MetadataAutomation,
        on days: Set<Date>,
        calendar: Calendar,
        password: String?
    ) -> Data? {
        var restrictedAutomation = automation.restricted(to: days, calendar: calendar)
        // A shared clip keeps its identity and full interval, including overnight work.
        restrictedAutomation.clips = automation.clips.filter { clip in
            days.contains { clip.overlaps(dayContaining: $0, calendar: calendar) }
        }
        guard !restrictedAutomation.clips.isEmpty else {
            alertMessage = "The selected days do not contain any metadata programming to export."
            return nil
        }

        var restrictedJob = job
        restrictedJob.metadataAutomation = restrictedAutomation
        do {
            return try configurationTransferCoordinator.exportData(
                scope: .metadata,
                password: password,
                state: ConfigurationTransferState(
                    jobs: [restrictedJob],
                    metadataPresets: [],
                    photographers: restrictedAutomation.photographers
                )
            )
        } catch {
            alertMessage = "The metadata programming could not be exported: \(error.localizedDescription)"
            return nil
        }
    }

    func supportBundleData(
        bundle: Bundle = .main,
        processInfo: ProcessInfo = .processInfo
    ) -> Data? {
        do {
            return try SupportBundleCodec.encode(
                jobs: jobs,
                metadataPresetCount: metadataPresets.count,
                photographerCount: photographerLibrary.count,
                failures: syncFailureEntries,
                applicationVersion: bundle.object(
                    forInfoDictionaryKey: "CFBundleShortVersionString"
                ) as? String ?? "unknown",
                build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                operatingSystem: processInfo.operatingSystemVersionString
            )
        } catch {
            alertMessage = "The support bundle could not be created: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func importConfiguration(
        from data: Data,
        password: String?,
        expectedScope: ConfigurationTransferScope? = nil,
        metadataTargetJobID: UUID? = nil,
        allowImportedAppleCoordinates: Bool = false
    ) -> ConfigurationImportResult? {
        guard admitConfigurationChange() else { return nil }
        do {
            let prepared = try configurationTransferCoordinator.prepareImport(
                from: data,
                password: password,
                currentState: currentConfigurationTransferState,
                expectedScope: expectedScope,
                metadataTargetJobID: metadataTargetJobID
            )
            // Consent recorded on another installation does not authorize this receiving user.
            // Metadata-only imports never create job IDs or replace job-local provider settings.
            let newJobIDs = Set(prepared.importedJobIDs.values)
            if !allowImportedAppleCoordinates,
               prepared.state.jobs.contains(where: {
                   newJobIDs.contains($0.id) && $0.metadataGeocoding?.provider == .apple
               }) {
                throw AppError.invalidConfiguration(
                    "This package includes Apple online geocoding. Confirm that image coordinates may be sent to Apple before importing these jobs. Network access is required; device location is not requested."
                )
            }
            var importedJobs = prepared.state.jobs
            let previousJobs = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
            for index in importedJobs.indices where previousJobs[importedJobs[index].id] != importedJobs[index] {
                if importedJobs[index].metadataAutomation?.hasActivatedTemplates == true || importedJobs[index].metadataGeocoding?.isEnabled == true,
                   importedJobs[index].metadataProcessingTimeZoneIdentifier == nil {
                    importedJobs[index].metadataProcessingTimeZoneIdentifier = TimeZone.current.identifier
                }
                try importedJobs[index].validateMetadataTemplateActivationContext()
            }
            try Self.validateMetadataActivation(
                jobs: importedJobs.filter { previousJobs[$0.id] != $0 },
                hasActivatedLibraryValues: prepared.state.photographers.contains(where: \.hasActivatedTemplates)
                    || prepared.state.metadataPresets.contains(where: \.hasActivatedTemplates),
                calendarRepository: metadataCalendarRepository)
            try persistenceCoordinator.saveConfiguration(
                previous: currentPersistentState,
                updated: AppPersistentState(
                    jobs: importedJobs,
                    metadataPresets: prepared.state.metadataPresets,
                    photographerLibrary: prepared.state.photographers,
                    serverProfiles: prepared.state.serverProfiles,
                    metadataAuditEntries: metadataAuditEntries,
                    syncFailureEntries: syncFailureEntries
                )
            )
            serverProfiles = prepared.state.serverProfiles
            jobs = importedJobs
            metadataPresets = prepared.state.metadataPresets
            photographerLibrary = prepared.state.photographers
            for importedID in prepared.importedJobIDs.values {
                phases[importedID] = .stopped
            }
            if let selectedJobID = prepared.selectedJobID {
                self.selectedJobID = selectedJobID
            }
            return prepared.result
        } catch {
            alertMessage = "The configuration could not be imported: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func savePhotographerProfile(_ profile: PhotographerProfile) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            let updated = try metadataLibraryCoordinator.saveProfile(
                profile,
                state: metadataLibraryState
            )
            jobs = updated.jobs
            photographerLibrary = updated.photographers
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func removePhotographerProfile(_ photographerID: UUID) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            let updated = try metadataLibraryCoordinator.removeProfile(
                photographerID,
                state: metadataLibraryState
            )
            jobs = updated.jobs
            photographerLibrary = updated.photographers
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func saveMetadataPreset(_ preset: MetadataPreset) -> Bool {
        guard admitConfigurationChange() else { return false }
        let normalized = preset.normalized()
        do {
            try Self.validateMetadataActivation(jobs: [], hasActivatedLibraryValues: normalized.hasActivatedTemplates,
                calendarRepository: metadataCalendarRepository)
        } catch { alertMessage = error.localizedDescription; return false }
        if let message = normalized.validationMessage {
            alertMessage = message
            return false
        }

        var updatedPresets = metadataPresets
        if let index = updatedPresets.firstIndex(where: { $0.id == normalized.id }) {
            updatedPresets[index] = normalized
        } else {
            updatedPresets.append(normalized)
        }
        updatedPresets.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        do {
            try persistenceCoordinator.saveMetadataPresets(updatedPresets)
            metadataPresets = updatedPresets
            return true
        } catch {
            alertMessage = "The metadata preset could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func removeMetadataPreset(_ presetID: UUID) -> Bool {
        guard admitConfigurationChange() else { return false }
        let updatedPresets = metadataPresets.filter { $0.id != presetID }
        guard updatedPresets.count != metadataPresets.count else { return true }
        do {
            try persistenceCoordinator.saveMetadataPresets(updatedPresets)
            metadataPresets = updatedPresets
            return true
        } catch {
            alertMessage = "The metadata preset could not be removed: \(error.localizedDescription)"
            return false
        }
    }

    func validateCalendarReceiveCopy(source: SyncJob, duplicate: SyncJob) throws {
        guard source.id != duplicate.id, !jobs.contains(where: { $0.id == duplicate.id }),
              jobs.first(where: { $0.id == source.id }) == source else {
            throw MetadataSyncFailure(message: "The original job changed. Select Receive again to review a fresh copy.")
        }
        guard !metadataDraftsBeingEdited.contains(source.id) else {
            throw MetadataSyncFailure(message: "Save or close the open metadata draft before creating the copy.")
        }
        guard !resettingJobs.contains(source.id), metadataReprocessTasks[source.id] == nil,
              resetTasks[source.id] == nil else {
            throw MetadataSyncFailure(message: "Wait for the original job's reset or metadata reprocessing to finish, then try again.")
        }
        guard !duplicate.isEnabled, !duplicate.startsOnAppLaunch else {
            throw MetadataSyncFailure(message: "The receiving copy must start with automatic running disabled.")
        }
        if let message = duplicate.metadataAutomation?.validationMessage {
            throw MetadataSyncFailure(message: message)
        }
    }

    /// Both job changes share one atomic jobs-file write. Endpoint credential references
    /// are retained; password editing/removal already accounts for references from other jobs.
    @discardableResult
    func installCalendarReceiveCopy(source: SyncJob, duplicate: SyncJob) throws -> SyncJob {
        guard admitConfigurationChange() else {
            throw AppError.invalidConfiguration(Self.externalWriterSuspensionMessage)
        }
        // The receipt journal may replay after jobs were saved but the link was not.
        if let existing = jobs.first(where: { $0.id == duplicate.id }) { return existing }
        try validateCalendarReceiveCopy(source: source, duplicate: duplicate)
        guard let index = jobs.firstIndex(where: { $0.id == source.id }) else {
            throw MetadataSyncFailure(message: "The original job no longer exists.")
        }
        var updated = jobs
        updated[index].isEnabled = false
        updated[index].startsOnAppLaunch = false
        updated.insert(duplicate, at: index + 1)
        try persistenceCoordinator.saveJobs(updated)
        jobs = updated
        scheduler.cancel(source.id)
        phases[source.id] = .stopped
        phases[duplicate.id] = .stopped
        return duplicate
    }

    func setEnabled(_ enabled: Bool, for jobID: UUID) {
        guard !isSuspendedForExternalWriter else { return }
        guard !enabled || !isJobResetting(jobID) else {
            alertMessage = "Wait for Reset Job to finish before starting this job."
            return
        }
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        if enabled, let message = metadataFaceRecognitionRuntimeBlocker(for: jobs[index]) {
            alertMessage = message
            return
        }
        let wasEnabled = jobs[index].isEnabled
        var updatedJobs = jobs
        updatedJobs[index].isEnabled = enabled
        guard persistAndPublishJobs(updatedJobs) else { return }
        if enabled, !wasEnabled { transferTotals.reset(jobID: jobID) }
        scheduler.reschedule(jobID, job: jobs.first(where: { $0.id == jobID }))
    }

    func removeJob(_ jobID: UUID) {
        guard !isJobBusy(jobID) else {
            alertMessage = "Wait for the current operation to finish before deleting this job."
            return
        }
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        let updatedJobs = jobs
            .filter { $0.id != jobID }
            .map { existing -> SyncJob in
                guard existing.triggeredJobID == jobID else { return existing }
                var copy = existing
                copy.triggeredJobID = nil
                return copy
            }
        guard persistAndPublishJobs(updatedJobs, errorPrefix: "The job could not be deleted") else { return }

        scheduler.cancel(jobID)
        scheduleSourceSignatureMaintenance(jobID: jobID)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await downloadManifestRepository.removeAll(jobID: jobID)
            } catch {
                appendAlert("The deleted job's download manifest could not be cleaned up: \(error.localizedDescription)")
            }
        }
        for warning in persistenceCoordinator.removeCredentials(for: job, retainedJobs: updatedJobs, serverProfiles: serverProfiles) {
            appendAlert("A saved password for the deleted job could not be removed: \(warning)")
        }
        if selectedJobID == jobID { selectedJobID = jobs.last?.id }
        phases[jobID] = nil
        metadataReprocessPhases[jobID] = nil
        failureNotificationCoordinator.removeJob(jobID)
        syncFailureEntries[jobID] = nil
        transferTotals.remove(jobID: jobID)
        do {
            let retained = try persistenceCoordinator.removeMetadataAudit(jobID: jobID)
            metadataAuditEntries = Dictionary(grouping: retained, by: \.jobID)
        } catch {
            appendAlert("The metadata audit trail for this job could not be removed: \(error.localizedDescription)")
        }
        do {
            let retained = try persistenceCoordinator.removeSyncFailures(jobID: jobID)
            syncFailureEntries = Dictionary(grouping: retained, by: \.jobID)
        } catch {
            appendAlert("The sync error log for this job could not be removed: \(error.localizedDescription)")
        }
    }

    func runNow(_ jobID: UUID) {
        guard !isSuspendedForExternalWriter else { return }
        guard !isJobBusy(jobID),
              let job = jobs.first(where: { $0.id == jobID }) else { return }
        scheduler.runNow(job)
    }

    func reprocessExistingLocalFiles(
        _ jobID: UUID,
        scope: MetadataReprocessScope = .all,
        filter: MetadataReprocessFilter = .staleOrIncomplete,
        conflictPolicy: MetadataReprocessConflictPolicy = .preserveEditedOutputs
    ) {
        guard !isSuspendedForExternalWriter, !isMetadataReprocessBlockedByActiveOperation(jobID) else { return }
        metadataReprocessPhases[jobID] = .running
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performMetadataReprocess(
                jobID,
                scope: scope,
                filter: filter,
                conflictPolicy: conflictPolicy
            )
            // Busy-state consumers must refresh after the final lease has drained.
            self.objectWillChange.send()
            self.metadataReprocessTasks[jobID] = nil
        }
        metadataReprocessTasks[jobID] = task
    }

    @discardableResult
    func preflightMetadataReprocess(
        _ jobID: UUID,
        scope: MetadataReprocessScope = .all,
        filter: MetadataReprocessFilter = .staleOrIncomplete
    ) -> Bool {
        guard !isSuspendedForExternalWriter, !isMetadataReprocessBlockedByActiveOperation(jobID) else { return false }
        metadataReprocessPhases[jobID] = .preflighting
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performMetadataReprocessPreflight(jobID, scope: scope, filter: filter)
            // Busy-state consumers must refresh after the final lease has drained.
            self.objectWillChange.send()
            self.metadataReprocessTasks[jobID] = nil
        }
        metadataReprocessTasks[jobID] = task
        return true
    }

    func cancelMetadataReprocessPreflight(_ jobID: UUID) {
        guard metadataReprocessPhases[jobID] == .preflighting else { return }
        metadataReprocessTasks[jobID]?.cancel()
        metadataReprocessPhases[jobID] = .idle
    }

    /// Keep the operation registered until its task and concurrency lease drain.
    func cancelMetadataReprocess(_ jobID: UUID) {
        guard metadataReprocessPhases[jobID] == .running,
              let task = metadataReprocessTasks[jobID] else { return }
        metadataReprocessPhases[jobID] = .cancelling
        task.cancel()
    }

    func isJobBusy(_ jobID: UUID) -> Bool {
        scheduler.isBusy(jobID)
            || resettingJobs.contains(jobID)
            || metadataReprocessTasks[jobID] != nil
            || resetTasks[jobID] != nil
    }

    /// Reprocessing queues behind an active sync tick instead of disabling the UI,
    /// so only an active Reset Job or another in-flight reprocess/preflight blocks it.
    func isMetadataReprocessBlockedByActiveOperation(_ jobID: UUID) -> Bool {
        isJobResetting(jobID) || metadataReprocessTasks[jobID] != nil
    }

    func isSyncActive(_ jobID: UUID) -> Bool {
        phases[jobID] == .syncing
    }

    func isJobResetting(_ jobID: UUID) -> Bool {
        resettingJobs.contains(jobID) || resetTasks[jobID] != nil
    }

    @discardableResult
    func resetJob(_ review: JobResetReview) -> Bool {
        let jobID = review.job.id
        guard !isSuspendedForExternalWriter else { return false }
        guard !isJobBusy(jobID),
              let index = jobs.firstIndex(where: { $0.id == jobID }) else { return false }
        let job = jobs[index]
        guard job == review.job else {
            alertMessage = "This job changed after the reset preview. Review Reset Job again before deleting any downloads."
            return false
        }
        if let message = JobResetService.validationMessage(for: job) {
            alertMessage = message
            return false
        }

        var updatedJobs = jobs
        updatedJobs[index].isEnabled = false
        updatedJobs[index].startsOnAppLaunch = false
        guard persistAndPublishJobs(updatedJobs, errorPrefix: "The job could not be disabled for reset") else {
            return false
        }

        scheduler.cancel(jobID)
        phases[jobID] = .stopped
        failureNotificationCoordinator.recordSuccess(jobID: jobID)
        resettingJobs.insert(jobID)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                resettingJobs.remove(jobID)
                resetTasks[jobID] = nil
            }
            guard !isSuspendedForExternalWriter, !Task.isCancelled else { return }
            do {
                let result = try await jobResetService.resetDownloads(for: job)
                try await sourceSignatureRepository.removeSignatures(jobID: jobID)
                let retainedAuditEntries = try persistenceCoordinator.removeMetadataAudit(jobID: jobID)
                let retainedFailures = try persistenceCoordinator.removeSyncFailures(jobID: jobID)

                metadataAuditEntries = Dictionary(grouping: retainedAuditEntries, by: \.jobID)
                syncFailureEntries = Dictionary(grouping: retainedFailures, by: \.jobID)
                metadataReprocessPhases[jobID] = nil
                transferTotals.reset(jobID: jobID)
                let fileDescription = result.deletedFiles == 1
                    ? "1 downloaded file"
                    : "\(result.deletedFiles) downloaded files"
                alertMessage = "“\(job.name)” was reset. Deleted \(fileDescription) from \(result.downloadFolderPath) and cleared its download history. The source and processed files were not changed."
            } catch {
                appendAlert("“\(job.name)” could not be fully reset: \(error.localizedDescription)")
            }
        }
        resetTasks[jobID] = task
        return true
    }

    func resetPreview(for jobID: UUID) async -> JobResetReview? {
        guard !isSuspendedForExternalWriter, !isJobBusy(jobID),
              let job = jobs.first(where: { $0.id == jobID }) else { return nil }
        do {
            let preview = try await jobResetService.preview(for: job)
            guard !Task.isCancelled, !isSuspendedForExternalWriter else { return nil }
            guard jobs.first(where: { $0.id == jobID }) == job, !isJobBusy(jobID) else {
                alertMessage = "This job changed while preparing the reset preview. Review Reset Job again before deleting any downloads."
                return nil
            }
            return JobResetReview(job: job, preview: preview)
        } catch is CancellationError {
            return nil
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    func openLocalFolder(_ endpoint: Endpoint) {
        guard endpoint.kind == .local else { return }
        do {
            let access = try BookmarkAccess(endpoint: endpoint)
            guard NSWorkspace.shared.open(access.url) else {
                throw AppError.folderPermissionLost("Finder could not open the folder.")
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func openImageOutputFolder(for photographer: PhotographerProfile, in job: SyncJob) {
        // Use the saved profile, whose name and prefixes were used by the sync engine.
        let savedPhotographer = job.metadataAutomation?.photographers.first { $0.id == photographer.id }
            ?? photographer
        guard let folder = job.imageOutputFolder(for: savedPhotographer) else {
            alertMessage = "This job does not have a local images folder."
            return
        }
        do {
            let access = try BookmarkAccess(endpoint: folder.endpoint)
            try withExtendedLifetime(access) {
                let root = try folder.managedFolder?.url(inside: access.url, createIfNeeded: false)
                    ?? access.url
                var target = root
                if let photographerFolder = folder.photographerFolder {
                    let subfolder = root.appendingPathComponent(photographerFolder, isDirectory: true)
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: subfolder.path, isDirectory: &isDirectory),
                       isDirectory.boolValue {
                        target = subfolder
                    }
                }
                guard NSWorkspace.shared.open(target) else {
                    throw AppError.folderPermissionLost("Finder could not open the images folder.")
                }
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func revealDownloadFolder(for job: SyncJob) {
        guard let destination = job.destinationEndpoint, destination.kind == .local else {
            alertMessage = "This job does not have a local download folder."
            return
        }

        do {
            let access = try BookmarkAccess(endpoint: destination)
            let downloadURL = if job.usesManagedFolderStructure {
                try ManagedOutputFolder.syncedFiles.url(
                    inside: access.url,
                    createIfNeeded: false
                )
            } else {
                access.url
            }
            NSWorkspace.shared.activateFileViewerSelecting([downloadURL])
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func scheduleSourceSignatureMaintenance(jobID: UUID) {
        guard !isSuspendedForExternalWriter else { return }
        sourceSignatureMaintenanceTasks[jobID]?.cancel()
        sourceSignatureMaintenanceTasks[jobID] = Task { [weak self] in
            guard let self else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            do {
                if let job = jobs.first(where: { $0.id == jobID }) {
                    try await sourceSignatureRepository.pruneSignatures(
                        jobID: jobID,
                        retainingSourceEndpoints: Self.sourceEndpoints(for: job)
                    )
                } else {
                    try await sourceSignatureRepository.removeSignatures(jobID: jobID)
                }
            } catch {
                appendAlert("Saved source signatures could not be cleaned up: \(error.localizedDescription)")
            }
            sourceSignatureMaintenanceTasks[jobID] = nil
        }
    }

    private static func sourceEndpoints(for job: SyncJob) -> [Endpoint] {
        switch job.direction {
        case .leftToRight: [job.left]
        case .rightToLeft: [job.right]
        case .bidirectional: [job.left, job.right]
        }
    }

    var launchAtLoginEnabled: Bool {
        launchAtLoginStatus == .enabled || launchAtLoginStatus == .requiresApproval
    }

    var launchAtLoginRequiresApproval: Bool {
        launchAtLoginStatus == .requiresApproval
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        do {
            try launchAtLoginCoordinator.setEnabled(enabled)
        } catch {
            alertMessage = "Launch at Login could not be \(enabled ? "enabled" : "disabled"): \(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginStatus = launchAtLoginCoordinator.status
    }

    func openLoginItemsSettings() {
        launchAtLoginCoordinator.openSettings()
    }

    /// Stop admitting work after another app copy is observed. Cancellation is
    /// cooperative: in-flight file I/O may still finish, so this is not a drain
    /// barrier and never authorizes releasing the storage lease. No saved launch
    /// choices are changed; the suspension lasts until this process is closed.
    func suspendForExternalWriter() {
        guard !isSuspendedForExternalWriter else { return }
        isSuspendedForExternalWriter = true
        peopleLibraryController?.suspend()
        scheduler.cancelAll()
        for task in metadataReprocessTasks.values { task.cancel() }
        for task in resetTasks.values { task.cancel() }
        for task in sourceSignatureMaintenanceTasks.values { task.cancel() }
        alertMessage = Self.externalWriterSuspensionMessage
    }

    struct LaunchRestoration: Equatable {
        let startedJobNames: [String]
        let blockedJobNames: [String]
    }

    /// Restore the normal per-job launch policy only after the caller has admitted
    /// the complete v3 runtime and revalidated writer exclusion. The paused v3
    /// constructor deliberately leaves every job disabled, so first migration and
    /// prepared-copy recovery can remain review-only while later committed opens
    /// regain unattended operation. This is a runtime decision and does not rewrite
    /// the saved jobs merely because the app launched.
    @discardableResult
    func restoreConfiguredLaunchJobs() -> LaunchRestoration {
        guard !isSuspendedForExternalWriter else {
            return LaunchRestoration(startedJobNames: [], blockedJobNames: [])
        }
        var started: [String] = []
        var blocked: [String] = []
        for index in jobs.indices {
            let configuredToStart = jobs[index].startsOnAppLaunch
            let runtimeBlocked = metadataFaceRecognitionRuntimeBlocker(for: jobs[index]) != nil
            jobs[index].isEnabled = configuredToStart && !runtimeBlocked
            if configuredToStart {
                if runtimeBlocked { blocked.append(jobs[index].name) }
                else { started.append(jobs[index].name) }
            }
        }
        scheduler.restart(with: jobs)
        if !blocked.isEmpty {
            alertMessage = "Face recognition is not ready, so these launch jobs remain stopped: \(blocked.joined(separator: ", ")). Disable face recognition to run them without it."
        }
        return LaunchRestoration(startedJobNames: started, blockedJobNames: blocked)
    }

    func startAll() {
        guard !isSuspendedForExternalWriter else { return }
        var updatedJobs = jobs
        let blockedJobs = updatedJobs.filter { metadataFaceRecognitionRuntimeBlocker(for: $0) != nil }
        let newlyEnabledJobIDs = updatedJobs.compactMap {
            $0.isEnabled || isJobResetting($0.id) || metadataFaceRecognitionRuntimeBlocker(for: $0) != nil ? nil : $0.id
        }
        for index in updatedJobs.indices {
            if !isJobResetting(updatedJobs[index].id), metadataFaceRecognitionRuntimeBlocker(for: updatedJobs[index]) == nil {
                updatedJobs[index].isEnabled = true
            }
        }
        guard persistAndPublishJobs(updatedJobs) else { return }
        for jobID in newlyEnabledJobIDs { transferTotals.reset(jobID: jobID) }
        scheduler.restart(with: jobs)
        if !blockedJobs.isEmpty {
            let names = blockedJobs.map(\.name).joined(separator: ", ")
            alertMessage = "Face recognition is not ready, so these jobs remain stopped: \(names). Disable face recognition to run them without it."
        }
        let resettingNames = jobs.filter { isJobResetting($0.id) }.map(\.name)
        if !resettingNames.isEmpty {
            appendAlert("Reset Job is still running, so these jobs remain stopped: \(resettingNames.joined(separator: ", ")).")
        }
    }

    func stopAll() {
        var updatedJobs = jobs
        for index in updatedJobs.indices { updatedJobs[index].isEnabled = false }
        guard persistAndPublishJobs(updatedJobs) else { return }
        scheduler.restart(with: jobs)
    }

    func password(for endpoint: Endpoint) throws -> String {
        try persistenceCoordinator.password(for: endpoint) ?? ""
    }

    func password(for serverProfile: ServerProfile) throws -> String {
        try persistenceCoordinator.password(for: serverProfile.endpoint()) ?? ""
    }

    var activeCount: Int { jobs.filter(\.isEnabled).count }
    var isSyncing: Bool { phases.values.contains(.syncing) }

    var isFaceRecognitionRuntimeReady: Bool { faceRecognitionContext != nil }

    func metadataFaceRecognitionRuntimeBlocker(for job: SyncJob) -> String? {
        job.metadataFaceRecognitionRuntimeBlocker(runtimeAvailable: isFaceRecognitionRuntimeReady)
    }

    func metadataFaceRecognitionSchedulingBlocker(for job: SyncJob) -> String? {
        job.metadataFaceRecognitionSchedulingBlocker(runtimeAvailable: isFaceRecognitionRuntimeReady)
    }

    func transferredFileCount(for jobID: UUID? = nil) -> Int {
        if let jobID {
            guard let job = jobs.first(where: { $0.id == jobID }) else { return 0 }
            return transferTotals.fileCount(
                jobID: jobID,
                latestSessionOnly: job.showsLatestSessionTransferCountOnly
            )
        }

        return jobs.reduce(into: 0) { count, job in
            count += transferTotals.fileCount(
                jobID: job.id,
                latestSessionOnly: job.showsLatestSessionTransferCountOnly
            )
        }
    }

    func metadataAuditTrail(for jobID: UUID) -> [MetadataAuditEntry] {
        metadataAuditEntries[jobID, default: []]
    }

    func syncFailureHistory(for jobID: UUID) -> [SyncFailureRecord] {
        syncFailureEntries[jobID, default: []].sorted {
            if $0.occurredAt != $1.occurredAt { return $0.occurredAt > $1.occurredAt }
            return $0.id.uuidString > $1.id.uuidString
        }
    }

    func clearSyncFailureHistory(for jobID: UUID) {
        guard admitConfigurationChange() else { return }
        do {
            let retained = try persistenceCoordinator.removeSyncFailures(jobID: jobID)
            syncFailureEntries = Dictionary(grouping: retained, by: \.jobID)
        } catch {
            alertMessage = "The sync error log could not be cleared: \(error.localizedDescription)"
        }
    }

    /// Persists a completed run's per-file metadata decisions. Engine callers
    /// should invoke this independently from transfer-total accounting.
    func recordMetadataAudit(_ report: MetadataRunReport, jobID: UUID) {
        let scopedReport = MetadataRunReport(entries: report.entries.filter { $0.jobID == jobID })
        guard scopedReport.hasActivity else { return }
        do {
            let retained = try persistenceCoordinator.appendMetadataAudit(scopedReport)
            metadataAuditEntries = Dictionary(grouping: retained, by: \.jobID)
        } catch {
            appendAlert("The metadata audit trail could not be saved: \(error.localizedDescription)")
        }
    }

    private func performSync(_ jobID: UUID) async -> SyncAttempt {
        guard !isSuspendedForExternalWriter, !isJobResetting(jobID), metadataReprocessTasks[jobID] == nil,
              !scheduler.isRunning(jobID),
              let savedJob = jobs.first(where: { $0.id == jobID }) else { return .skipped }
        let job: SyncJob
        do {
            job = try savedJob.resolvingServerProfiles(in: serverProfiles)
        } catch {
            let message = error.localizedDescription
            recordSyncFailure(message, jobID: jobID)
            phases[jobID] = .failed(message, retryAt: nil)
            return .failed(message)
        }
        let leaseID: UUID
        do {
            leaseID = try await syncConcurrencyController.acquire(
                hosts: SyncRemoteHost.hosts(for: job)
            )
        } catch is CancellationError {
            phases[jobID] = .stopped
            return .cancelled
        } catch {
            let message = error.localizedDescription
            recordSyncFailure(message, jobID: jobID)
            phases[jobID] = .failed(message, retryAt: nil)
            return .failed(message)
        }
        if Task.isCancelled {
            await syncConcurrencyController.release(leaseID)
            phases[jobID] = .stopped
            return .cancelled
        }
        guard !isJobResetting(jobID), metadataReprocessTasks[jobID] == nil, scheduler.beginRunning(jobID) else {
            await syncConcurrencyController.release(leaseID)
            return .skipped
        }

        phases[jobID] = .syncing
        let attempt: SyncAttempt
        var shouldTriggerChainedJob = false
        do {
            let leftPassword = try persistenceCoordinator.password(for: job.left)
            let rightPassword = try persistenceCoordinator.password(for: job.right)
            let result = try await engine.run(
                job: job,
                leftPassword: leftPassword,
                rightPassword: rightPassword,
                knownPhotographers: photographerLibrary,
                allJobs: jobs
            )
            let completedAt = Date()
            transferTotals.record(jobID: jobID, fileCount: result.transferred)
            recordMetadataAudit(result.metadataReport, jobID: jobID)
            phases[jobID] = .succeeded(
                completedAt,
                transferred: result.transferred,
                deleted: result.deleted,
                processed: result.processed,
                conflicts: result.conflicts,
                metadataReport: result.metadataReport,
                nextRun: nil,
                pendingSourceFiles: result.pendingSourceFiles
            )
            failureNotificationCoordinator.recordSuccess(jobID: jobID)
            shouldTriggerChainedJob = result.transferred > 0 || result.renderedAutoEdited > 0
            attempt = .succeeded
        } catch is CancellationError {
            phases[jobID] = .stopped
            attempt = .cancelled
        } catch let failure as SyncRunFailure {
            let partialResult = failure.partialResult
            transferTotals.record(jobID: jobID, fileCount: partialResult.transferred)
            recordMetadataAudit(partialResult.metadataReport, jobID: jobID)
            let message: String
            if let summary = partialResult.summary {
                let prefix = failure.completedWithSourceFailures ? "Sync finished with" : "Sync stopped after"
                message = "\(prefix) \(summary). \(failure.failureDescription)"
            } else {
                message = failure.failureDescription
            }
            recordSyncFailure(message, jobID: jobID)
            phases[jobID] = .failed(message, retryAt: nil)
            if failure.requiresRecovery {
                attempt = .recoveryRequired(message)
            } else {
                shouldTriggerChainedJob = partialResult.transferred > 0 || partialResult.renderedAutoEdited > 0
                attempt = failure.completedWithSourceFailures ? .sourceFilesFailed(message) : .failed(message)
            }
        } catch {
            let message = error.localizedDescription
            recordSyncFailure(message, jobID: jobID)
            phases[jobID] = .failed(message, retryAt: nil)
            attempt = AppError.requiresRecovery(error) ? .recoveryRequired(message) : .failed(message)
        }
        scheduler.endRunning(jobID)
        await syncConcurrencyController.release(leaseID)
        if shouldTriggerChainedJob {
            triggerChainedJobIfNeeded(from: jobID)
        }
        return attempt
    }

    private func triggerChainedJobIfNeeded(from sourceJobID: UUID) {
        guard !isSuspendedForExternalWriter,
              let sourceJob = jobs.first(where: { $0.id == sourceJobID }),
              let targetID = sourceJob.triggeredJobID,
              targetID != sourceJobID,
              !sourceJob.wouldCreateTriggerCycle(triggering: targetID, in: jobs),
              let targetJob = jobs.first(where: { $0.id == targetID }),
              !isJobResetting(targetID),
              metadataReprocessTasks[targetID] == nil,
              targetJob.validationMessage == nil,
              metadataFaceRecognitionRuntimeBlocker(for: targetJob) == nil else {
            return
        }
        scheduler.triggerRun(targetJob)
    }

    private func performMetadataReprocess(
        _ jobID: UUID,
        scope: MetadataReprocessScope,
        filter: MetadataReprocessFilter,
        conflictPolicy: MetadataReprocessConflictPolicy
    ) async {
        while scheduler.isRunning(jobID) {
            if Task.isCancelled {
                metadataReprocessPhases[jobID] = .cancelled
                return
            }
            await scheduler.waitUntilNotRunning(jobID)
        }
        if Task.isCancelled {
            metadataReprocessPhases[jobID] = .cancelled
            return
        }
        guard !isSuspendedForExternalWriter, !isJobResetting(jobID),
              let savedJob = jobs.first(where: { $0.id == jobID }) else {
            metadataReprocessPhases[jobID] = .idle
            return
        }
        let job: SyncJob
        do {
            job = try savedJob.resolvingServerProfiles(in: serverProfiles)
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            alertMessage = message
            return
        }
        let leaseID: UUID
        do {
            leaseID = try await syncConcurrencyController.acquire(
                hosts: SyncRemoteHost.hosts(for: job)
            )
        } catch is CancellationError {
            metadataReprocessPhases[jobID] = .cancelled
            return
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            alertMessage = message
            return
        }
        if Task.isCancelled {
            await syncConcurrencyController.release(leaseID)
            metadataReprocessPhases[jobID] = .cancelled
            return
        }
        guard !isSuspendedForExternalWriter, !isJobResetting(jobID), scheduler.beginRunning(jobID) else {
            metadataReprocessPhases[jobID] = .idle
            await syncConcurrencyController.release(leaseID)
            return
        }

        metadataReprocessPhases[jobID] = .running
        var shouldTriggerChainedJob = false

        do {
            let needsSource = job.metadataAutomation?.isEnabled == true
                && job.metadataAutomation?.timestampPolicy == .sourceModification
            let leftPassword = needsSource ? try persistenceCoordinator.password(for: job.left) : nil
            let rightPassword = needsSource ? try persistenceCoordinator.password(for: job.right) : nil
            let result = try await engine.reprocessExistingLocalFiles(
                job: job,
                scope: scope,
                filter: filter,
                conflictPolicy: conflictPolicy,
                latestOutcomes: latestMetadataAuditOutcomes(for: jobID),
                leftPassword: leftPassword,
                rightPassword: rightPassword,
                knownPhotographers: photographerLibrary
            )
            recordMetadataAudit(result.metadataReport, jobID: jobID)
            if !Task.isCancelled {
                metadataReprocessPhases[jobID] = .succeeded(Date(), result)
                shouldTriggerChainedJob = result.applied > 0 && job.metadataAutoDraft?.rendersEditedCopies == true
            } else {
                metadataReprocessPhases[jobID] = .cancelled
            }
        } catch let cancellation as MetadataReprocessCancellation {
            recordMetadataAudit(cancellation.metadataReport, jobID: jobID)
            metadataReprocessPhases[jobID] = .cancelled
        } catch let failure as MetadataReprocessFailure {
            recordMetadataAudit(failure.metadataReport, jobID: jobID)
            let message = failure.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            appendAlert(message)
        } catch is CancellationError {
            metadataReprocessPhases[jobID] = .cancelled
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            alertMessage = message
        }
        scheduler.endRunning(jobID)
        await syncConcurrencyController.release(leaseID)
        if shouldTriggerChainedJob {
            triggerChainedJobIfNeeded(from: jobID)
        }
    }

    private func performMetadataReprocessPreflight(
        _ jobID: UUID,
        scope: MetadataReprocessScope,
        filter: MetadataReprocessFilter
    ) async {
        while scheduler.isRunning(jobID) {
            if Task.isCancelled {
                metadataReprocessPhases[jobID] = .idle
                return
            }
            await scheduler.waitUntilNotRunning(jobID)
        }
        if Task.isCancelled {
            metadataReprocessPhases[jobID] = .idle
            return
        }
        guard !isSuspendedForExternalWriter, !isJobResetting(jobID),
              let savedJob = jobs.first(where: { $0.id == jobID }) else {
            metadataReprocessPhases[jobID] = .idle
            return
        }
        let job: SyncJob
        do {
            job = try savedJob.resolvingServerProfiles(in: serverProfiles)
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            return
        }
        let leaseID: UUID
        do {
            leaseID = try await syncConcurrencyController.acquire(hosts: SyncRemoteHost.hosts(for: job))
        } catch is CancellationError {
            metadataReprocessPhases[jobID] = .idle
            return
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
            return
        }
        if Task.isCancelled {
            await syncConcurrencyController.release(leaseID)
            metadataReprocessPhases[jobID] = .idle
            return
        }
        guard !isSuspendedForExternalWriter, !isJobResetting(jobID), scheduler.beginRunning(jobID) else {
            await syncConcurrencyController.release(leaseID)
            metadataReprocessPhases[jobID] = .idle
            return
        }

        do {
            let needsSource = job.metadataAutomation?.isEnabled == true
                && job.metadataAutomation?.timestampPolicy == .sourceModification
            let leftPassword = needsSource ? try persistenceCoordinator.password(for: job.left) : nil
            let rightPassword = needsSource ? try persistenceCoordinator.password(for: job.right) : nil
            let result = try await engine.preflightExistingLocalFiles(
                job: job,
                scope: scope,
                filter: filter,
                latestOutcomes: latestMetadataAuditOutcomes(for: jobID),
                leftPassword: leftPassword,
                rightPassword: rightPassword,
                knownPhotographers: photographerLibrary
            )
            try Task.checkCancellation()
            metadataReprocessPhases[jobID] = .ready(Date(), scope, filter, result)
        } catch is CancellationError {
            metadataReprocessPhases[jobID] = .idle
        } catch {
            let message = error.localizedDescription
            metadataReprocessPhases[jobID] = .failed(message)
        }
        scheduler.endRunning(jobID)
        await syncConcurrencyController.release(leaseID)
    }

    private func latestMetadataAuditOutcomes(for jobID: UUID) -> [String: MetadataAuditEntry] {
        MetadataRunReport(entries: metadataAuditEntries[jobID, default: []]).latestOutcomes
    }

    private var currentPersistentState: AppPersistentState {
        AppPersistentState(
            jobs: jobs,
            metadataPresets: metadataPresets,
            photographerLibrary: photographerLibrary,
            serverProfiles: serverProfiles,
            metadataAuditEntries: metadataAuditEntries,
            syncFailureEntries: syncFailureEntries
        )
    }

    /// Admission reads the durable calendar state even while its coordinator is
    /// paused. It does not alter bindings or start sync, and never guesses a root.
    private static func validateMetadataActivation(
        jobs: [SyncJob], hasActivatedLibraryValues: Bool = false,
        calendarRepository: MetadataCalendarRepository?
    ) throws {
        let activeJobs = jobs.filter { $0.metadataAutomation?.hasActivatedTemplates == true }
        guard hasActivatedLibraryValues || !activeJobs.isEmpty else { return }
        guard let calendarRepository, calendarRepository.storageFormat == .version3 else {
            throw AppError.invalidConfiguration("Open version 3 storage before saving metadata variables. Your draft has not been saved.")
        }
        guard !activeJobs.isEmpty else { return }
        let state: MetadataCalendarState
        do { state = try calendarRepository.load() }
        catch {
            throw AppError.invalidConfiguration("Calendar links could not be checked. Resolve calendar storage recovery before saving metadata variables. Your draft has not been saved.")
        }
        for job in activeJobs {
            if state.pendingMigrations.contains(where: { $0.source.jobID == job.id && $0.isPending }) {
                throw AppError.invalidConfiguration("Finish calendar migration recovery before changing metadata variables. Your draft has not been saved.")
            }
            if let pending = state.pendingReceive, pending.source.id == job.id || pending.duplicate.id == job.id {
                throw AppError.invalidConfiguration("Finish or cancel the pending calendar link before changing metadata variables. Your draft has not been saved.")
            }
            let bindings = state.bindings.filter { $0.jobID == job.id }
            if bindings.contains(where: { $0.snapshot.compatibility != .templates }) {
                throw AppError.invalidConfiguration("Metadata variables require a newer calendar sharing protocol. Detach the linked calendar and keep the programming in a local copy, then create a template-enabled calendar on an upgraded server. Your draft has not been saved.")
            }
            if bindings.contains(where: { $0.snapshot.revision <= 0 }) {
                throw AppError.invalidConfiguration("Wait for the server to confirm the new template-enabled calendar before changing metadata variables. Your draft has not been saved.")
            }
        }
    }

    private var metadataLibraryState: MetadataLibraryState {
        MetadataLibraryState(jobs: jobs, photographers: photographerLibrary)
    }

    private var currentConfigurationTransferState: ConfigurationTransferState {
        ConfigurationTransferState(
            jobs: jobs,
            metadataPresets: metadataPresets,
            photographers: photographerLibrary,
            serverProfiles: serverProfiles
        )
    }

    @discardableResult
    private func persistAndPublishJobs(
        _ updatedJobs: [SyncJob],
        errorPrefix: String = "Changes could not be saved"
    ) -> Bool {
        guard admitConfigurationChange() else { return false }
        do {
            try persistenceCoordinator.saveJobs(updatedJobs)
            jobs = updatedJobs
            return true
        } catch {
            alertMessage = "\(errorPrefix): \(error.localizedDescription)"
            return false
        }
    }

    private static let externalWriterSuspensionMessage = "Another copy of Aagedal FTP Sync was detected. New work and settings changes are blocked and active operations are being cancelled. Quit every copy, then reopen this app before continuing."

    /// A disabled view cannot stop callbacks that were already queued, including
    /// quick-control commits on disappearance. Admit settings writes here as well.
    /// Completion audit/failure writes remain available for operations draining.
    private func admitConfigurationChange() -> Bool {
        guard !isSuspendedForExternalWriter else {
            alertMessage = Self.externalWriterSuspensionMessage
            return false
        }
        return true
    }

    private func appendAlert(_ message: String) {
        if let alertMessage, !alertMessage.isEmpty {
            self.alertMessage = alertMessage + "\n\n" + message
        } else {
            alertMessage = message
        }
    }

    private func recordSyncFailure(_ message: String, jobID: UUID) {
        let entry = SyncFailureRecord(jobID: jobID, message: message)
        syncFailureEntries[jobID, default: []].append(entry)
        if let jobName = jobs.first(where: { $0.id == jobID })?.name {
            failureNotificationCoordinator.recordFailure(
                jobID: jobID,
                jobName: jobName,
                message: message
            )
        }
        do {
            let retained = try persistenceCoordinator.appendSyncFailure(entry)
            syncFailureEntries = Dictionary(grouping: retained, by: \.jobID)
        } catch {
            appendAlert("The sync error could not be added to the error log: \(error.localizedDescription)")
        }
    }

    private func uniqueName() -> String {
        let base = "Photo sync"
        var candidate = base
        var suffix = 2
        let names = Set(jobs.map(\.name))
        while names.contains(candidate) {
            candidate = "\(base) \(suffix)"
            suffix += 1
        }
        return candidate
    }
}

extension AppStore: SyncSchedulerDelegate {
    func syncSchedulerJob(_ jobID: UUID) -> SyncJob? {
        guard !isSuspendedForExternalWriter else { return nil }
        return jobs.first(where: { $0.id == jobID })
    }

    func syncSchedulerPerformSync(_ jobID: UUID) async -> SyncAttempt {
        await performSync(jobID)
    }

    func syncSchedulerDidStop(_ jobID: UUID) {
        phases[jobID] = .stopped
    }

    func syncSchedulerDidFinishManualSync(_ jobID: UUID) {
        // The final phase is published while the manual request is still busy.
        // Refresh actions once the scheduler has released that request as well.
        objectWillChange.send()
    }

    func syncSchedulerDidPauseForRecovery(_ jobID: UUID) {
        objectWillChange.send()
    }

    func syncSchedulerDidChangeBusyState(_ jobID: UUID?) {
        objectWillChange.send()
    }

    func syncScheduler(
        _ jobID: UUID,
        scheduledNextRunAt date: Date,
        after attempt: SyncAttempt
    ) {
        switch attempt {
        case .succeeded:
            if case .succeeded(
                let completedAt,
                let transferred,
                let deleted,
                let processed,
                let conflicts,
                let metadataReport,
                _,
                let pendingSourceFiles
            ) = phases[jobID] {
                phases[jobID] = .succeeded(
                    completedAt,
                    transferred: transferred,
                    deleted: deleted,
                    processed: processed,
                    conflicts: conflicts,
                    metadataReport: metadataReport,
                    nextRun: date,
                    pendingSourceFiles: pendingSourceFiles
                )
            }
        case .failed(let message), .sourceFilesFailed(let message):
            phases[jobID] = .failed(message, retryAt: date)
        case .cancelled, .skipped, .recoveryRequired:
            break
        }
    }
}
