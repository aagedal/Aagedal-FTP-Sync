import CryptoKit
import Foundation

enum MetadataReprocessScope: Equatable, Sendable {
    case all
    case photographer(UUID)
    case clip(UUID)

    var isClip: Bool {
        if case .clip = self { return true }
        return false
    }

    func includes(_ assignment: MetadataAssignment) -> Bool {
        switch self {
        case .all:
            true
        case .photographer(let photographerID):
            assignment.photographer.id == photographerID
        case .clip(let clipID):
            assignment.clip.id == clipID
        }
    }
}

enum MetadataReprocessFilter: String, CaseIterable, Identifiable, Sendable {
    case staleOrIncomplete
    case all

    var id: Self { self }

    var title: String {
        switch self {
        case .staleOrIncomplete: "Stale or incomplete files"
        case .all: "All matching files"
        }
    }

    var explanation: String {
        switch self {
        case .staleOrIncomplete:
            "Skip files whose latest complete processing receipt still matches the source, settings, dependencies, and output."
        case .all:
            "Re-evaluate every matching file, while still protecting outputs edited since their latest complete receipt."
        }
    }
}

enum MetadataReprocessConflictPolicy: Equatable, Sendable {
    case preserveEditedOutputs
    case processEditedOutputs([String: String])

    func protectsEditedOutput(at relativePath: String, outputRevision: String) -> Bool {
        switch self {
        case .preserveEditedOutputs:
            true
        case .processEditedOutputs(let approvedRevisions):
            approvedRevisions[relativePath] != outputRevision
        }
    }
}

struct MetadataReprocessPreflight: Equatable, Sendable {
    let scanned: Int
    let ready: Int
    let skipped: Int
    let failed: Int
    let conflicts: [String]
    let conflictOutputRevisions: [String: String]

    init(scanned: Int, ready: Int, skipped: Int, failed: Int, conflicts: [String],
         conflictOutputRevisions: [String: String] = [:]) {
        self.scanned = scanned
        self.ready = ready
        self.skipped = skipped
        self.failed = failed
        self.conflicts = conflicts
        self.conflictOutputRevisions = conflictOutputRevisions
    }
}

/// Preserve receipts for files completed before a stopped batch.
struct MetadataReprocessCancellation: Error {
    let metadataReport: MetadataRunReport
}

/// A later input failure must not discard receipts for already published files.
struct MetadataReprocessFailure: LocalizedError {
    let underlyingError: Error
    let metadataReport: MetadataRunReport

    var errorDescription: String? { underlyingError.localizedDescription }
}

struct MetadataReprocessResult: Equatable, Sendable {
    let scanned: Int
    let applied: Int
    let skipped: Int
    let failed: Int
    let conflicts: [String]
    let conflictOutputRevisions: [String: String]
    let metadataReport: MetadataRunReport

    init(
        scanned: Int,
        applied: Int,
        skipped: Int,
        failed: Int = 0,
        conflicts: [String] = [],
        conflictOutputRevisions: [String: String] = [:],
        metadataReport: MetadataRunReport = .empty
    ) {
        self.scanned = scanned
        self.applied = applied
        self.skipped = skipped
        self.failed = failed
        self.conflicts = conflicts
        self.conflictOutputRevisions = conflictOutputRevisions
        self.metadataReport = metadataReport
    }
}

private struct TransferMetadataOutcome: Sendable {
    let auditEntry: MetadataAuditEntry?
    let embeddedMetadataApplied: Bool
    let movedToProcessed: Bool
    let publishedProcessedPaths: Set<String>
    let publishedDestinationFiles: [String: SyncFile]
    var publishedAutoEditedFile: SyncFile? = nil
}

private struct TransferStepFailure: LocalizedError, Sendable {
    let failureDescription: String
    let requiresRecovery: Bool
    let outcome: TransferMetadataOutcome

    init(_ error: any Error, outcome: TransferMetadataOutcome) {
        failureDescription = error.localizedDescription
        requiresRecovery = AppError.requiresRecovery(error)
        self.outcome = outcome
    }

    var errorDescription: String? { failureDescription }
}

// Only raised while reading a source, before publishing any part of its group.
private struct UnavailableSourceFile: LocalizedError {
    let failure: FTPFileNoLongerListed
    var errorDescription: String? { failure.localizedDescription }
}

private struct RetryableSourceFile: LocalizedError {
    let failure: FTPDownloadFailure
    var errorDescription: String? { failure.localizedDescription }
}

private struct ChangingSourceFile: LocalizedError {
    let relativePath: String
    var errorDescription: String? { "The source file changed during download: \(relativePath). Waiting for the next sync." }
}

private struct EarlyTransferSnapshot: Sendable {
    var processingDates: [String: Date] = [:]
    let signatures: [String: SourceFileSignature]
    let result: SyncResult
    let sourceSignaturesToPersist: [SyncFile]
    let destinationFiles: [String: SyncFile]
    let unavailableFiles: [String: String]
    let deferredFiles: [String: FTPDownloadFailure]
    let changingFiles: [String: String]

    static let empty = EarlyTransferSnapshot(
        signatures: [:],
        result: SyncResult(transferred: 0, deleted: 0),
        sourceSignaturesToPersist: [],
        destinationFiles: [:],
        unavailableFiles: [:],
        deferredFiles: [:],
        changingFiles: [:]
    )
}

private actor EarlyTransferState {
    private var processingDates: [String: Date] = [:]
    func processingDate(for path: String, proposed: Date) -> Date {
        if let saved = processingDates[path] { return saved }
        processingDates[path] = proposed
        return proposed
    }
    private let maximumTransfers: Int
    private var signatures: [String: SourceFileSignature] = [:]
    private var transferred = 0
    private var unavailableFiles: [String: String] = [:]
    private var deferredFiles: [String: FTPDownloadFailure] = [:]
    private var changingFiles: [String: String] = [:]
    private var metadataReport = MetadataRunReport.empty
    private var sourceSignaturesToPersist: [SyncFile] = []
    private var destinationFiles: [String: SyncFile] = [:]

    init(maximumTransfers: Int = 4) {
        self.maximumTransfers = maximumTransfers
    }

    func claim(_ candidates: [SyncFile]) -> [SyncFile] {
        let remaining = max(0, maximumTransfers - signatures.count - unavailableFiles.count - deferredFiles.count - changingFiles.count)
        return Array(candidates.prefix(remaining))
    }

    func recordUnavailable(_ file: SyncFile, failure: UnavailableSourceFile) {
        unavailableFiles[file.relativePath] = failure.failure.relativePath
    }

    func recordDeferred(_ file: SyncFile, failure: RetryableSourceFile) {
        deferredFiles[file.relativePath] = failure.failure
    }

    func recordChanging(_ file: SyncFile, failure: ChangingSourceFile) {
        changingFiles[file.relativePath] = failure.relativePath
    }

    func record(
        _ file: SyncFile, outcome: TransferMetadataOutcome, sourceSidecar: SyncFile?,
        trackSourceSignature: Bool
    ) {
        signatures[file.relativePath] = SourceFileSignature(file: file)
        transferred += 1
        if let auditEntry = outcome.auditEntry { metadataReport.append(auditEntry) }
        if outcome.embeddedMetadataApplied || trackSourceSignature { sourceSignaturesToPersist.append(file) }
        if let sourceSidecar { sourceSignaturesToPersist.append(sourceSidecar) }
        destinationFiles.merge(outcome.publishedDestinationFiles) { _, newest in newest }
    }

    func snapshot() -> EarlyTransferSnapshot {
        EarlyTransferSnapshot(
            processingDates: processingDates,
            signatures: signatures,
            result: SyncResult(
                transferred: transferred,
                deleted: 0,
                metadataReport: metadataReport,
                pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
            ),
            sourceSignaturesToPersist: sourceSignaturesToPersist,
            destinationFiles: destinationFiles,
            unavailableFiles: unavailableFiles,
            deferredFiles: deferredFiles,
            changingFiles: changingFiles
        )
    }
}

struct SyncEngine: Sendable {
    private let tolerance: TimeInterval = 1.5
    private let geocodingService: MetadataGeocodingService?
    private let metadataServices: MetadataProcessingServices
    private let faceRecognitionContext: MetadataFaceRecognitionContext?
    private let sourceSignatureRepository: SourceSignatureRepository
    private let downloadManifestRepository: DownloadManifestRepository
    private let now: @Sendable () -> Date
    private let localReprocessSessionFactory: @Sendable (Endpoint, ManagedOutputFolder?) throws -> LocalEndpointSession
    private let eventLogger: any SyncEventLogging
    private let sessionFactory: @Sendable (
        Endpoint,
        String?,
        ManagedOutputFolder?
    ) throws -> any EndpointSession

    init(
        geocodingService: MetadataGeocodingService? = nil,
        metadataServices: MetadataProcessingServices = .shared,
        faceRecognitionContext: MetadataFaceRecognitionContext? = nil,
        sourceSignatureRepository: SourceSignatureRepository = SourceSignatureRepository(),
        downloadManifestRepository: DownloadManifestRepository = DownloadManifestRepository(),
        eventLogger: any SyncEventLogging = SystemSyncEventLogger(),
        sessionFactory: @escaping @Sendable (
            Endpoint,
            String?,
            ManagedOutputFolder?
        ) throws -> any EndpointSession = { endpoint, password, managedFolder in
            try EndpointSessionFactory.make(
                endpoint: endpoint,
                password: password,
                managedFolder: managedFolder
            )
        },
        now: @escaping @Sendable () -> Date = { Date() },
        localReprocessSessionFactory: @escaping @Sendable (Endpoint, ManagedOutputFolder?) throws -> LocalEndpointSession = {
            try LocalEndpointSession(endpoint: $0, managedFolder: $1)
        }
    ) {
        self.geocodingService = geocodingService
        self.metadataServices = metadataServices
        self.faceRecognitionContext = faceRecognitionContext
        self.sourceSignatureRepository = sourceSignatureRepository
        self.downloadManifestRepository = downloadManifestRepository
        self.eventLogger = eventLogger
        self.now = now
        self.sessionFactory = sessionFactory
        self.localReprocessSessionFactory = localReprocessSessionFactory
    }

    func run(
        job: SyncJob,
        leftPassword: String?,
        rightPassword: String?,
        knownPhotographers: [PhotographerProfile] = [],
        allJobs: [SyncJob] = []
    ) async throws -> SyncResult {
        let runID = UUID()
        eventLogger.record(SyncLogEvent(
            runID: runID,
            jobID: job.id,
            stage: .run,
            operation: .sync,
            outcome: .started
        ))
        do {
            let result = try await performRun(
                job: job,
                leftPassword: leftPassword,
                rightPassword: rightPassword,
                knownPhotographers: knownPhotographers,
                allJobs: allJobs,
                runID: runID
            )
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: job.id,
                stage: .run,
                operation: .sync,
                outcome: .succeeded,
                transferred: result.transferred,
                deleted: result.deleted,
                processed: result.processed,
                conflictCount: result.conflicts.count
            ))
            return result
        } catch is CancellationError {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: job.id,
                stage: .run,
                operation: .sync,
                outcome: .cancelled
            ))
            throw CancellationError()
        } catch {
            let partialResult = (error as? SyncRunFailure)?.partialResult ?? SyncResult(transferred: 0, deleted: 0)
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: job.id,
                stage: .run,
                operation: .sync,
                outcome: .failed,
                transferred: partialResult.transferred,
                deleted: partialResult.deleted,
                processed: partialResult.processed,
                conflictCount: partialResult.conflicts.count,
                failureCategory: SyncLogFailureCategory.classify(error)
            ))
            throw error
        }
    }

    private struct DownloadNamingConfiguration {
        let mappingURL: URL
        let storageFormat: AppStorageFormat
    }

    /// Admit receipts before opening endpoint sessions. A lost committed map or
    /// interrupted registry requires recovery, never an implicit empty replacement.
    private func prepareDownloadNaming(job: SyncJob) async throws -> DownloadNamingConfiguration? {
        guard job.direction != .bidirectional,
              let source = job.sourceEndpoint, let destination = job.destinationEndpoint,
              source.kind.isRemote, destination.kind == .local else { return nil }
        try Task.checkCancellation()
        let directory = await downloadManifestRepository.nameMappingsDirectory
        let format = await downloadManifestRepository.nameMappingsStorageFormat
        let url = DownloadNamingSession.mappingURL(directory: directory, job: job, source: source, destination: destination)
        if format == .version3 {
            let storage = AppStorageLayout(root: directory.deletingLastPathComponent(), storageFormat: .version3)
            let registry = try DownloadNameMappingRegistry(storage: storage)
            let name = job.overwritesCaseVariantDownloads ? url.lastPathComponent + ".replace" : url.lastPathComponent
            _ = try await registry.admitOrProvision(fileName: name, allowPreparedRecovery: false)
        }
        try Task.checkCancellation()
        return DownloadNamingConfiguration(mappingURL: url, storageFormat: format)
    }

    private func downloadNamingSession(source: any EndpointSession, destination: any EndpointSession,
                                       job: SyncJob, configuration: DownloadNamingConfiguration) -> any EndpointSession {
        DownloadNamingSession(source: source, destination: destination, overwriteCaseVariants: job.overwritesCaseVariantDownloads,
            mappingURL: configuration.mappingURL, filter: job.filter, storageFormat: configuration.storageFormat)
    }

    private func performRun(
        job: SyncJob,
        leftPassword: String?,
        rightPassword: String?,
        knownPhotographers: [PhotographerProfile] = [],
        allJobs: [SyncJob] = [],
        runID: UUID
    ) async throws -> SyncResult {
        var jobSnapshot = job
        // Freeze the programmed day before either completed-directory delivery or
        // the full listing can select and name a server file.
        jobSnapshot.filter = jobSnapshot.fileFilterForProgrammingDay(Date())
        let job = jobSnapshot
        try job.validateMetadataTemplateActivationContext()
        _ = try job.metadataOperationTimeZone
        if let message = job.validationMessage { throw AppError.invalidConfiguration(message) }
        if faceRecognitionContext == nil, let message = job.metadataFaceRecognitionRuntimeBlocker {
            throw AppError.invalidConfiguration(message)
        }
        let leftManagedFolder: ManagedOutputFolder? = job.usesManagedFolderStructure && job.direction == .rightToLeft
            ? .syncedFiles
            : nil
        let rightManagedFolder: ManagedOutputFolder? = job.usesManagedFolderStructure && job.direction == .leftToRight
            ? .syncedFiles
            : nil
        let naming = try await prepareDownloadNaming(job: job)
        let rawLeft = try sessionFactory(job.left, leftPassword, leftManagedFolder)
        let rawRight = try sessionFactory(job.right, rightPassword, rightManagedFolder)
        let left: any EndpointSession
        let right: any EndpointSession
        if job.direction == .leftToRight, let naming {
            left = downloadNamingSession(source: rawLeft, destination: rawRight, job: job, configuration: naming)
            right = rawRight
        } else if job.direction == .rightToLeft, let naming {
            right = downloadNamingSession(source: rawRight, destination: rawLeft, job: job, configuration: naming)
            left = rawLeft
        } else if job.supportsUploadNaming, let naming = job.uploadNaming, naming.hasFilenameChanges {
            if job.direction == .leftToRight {
                left = UploadNamingSession(source: rawLeft, naming: naming, filter: job.filter)
                right = rawRight
            } else {
                right = UploadNamingSession(source: rawRight, naming: naming, filter: job.filter)
                left = rawLeft
            }
        } else {
            left = rawLeft; right = rawRight
        }
        let processedDestination: (any EndpointSession)?
        let processedDestinationKind: EndpointKind?
        switch job.movesProcessedFiles ? job.effectiveProcessedFilesLocation : nil {
        case .customFolder:
            processedDestination = try job.processedFolder.map {
                try sessionFactory($0, nil, nil)
            }
            processedDestinationKind = job.processedFolder?.kind
        case .processedSubfolder:
            guard let destinationEndpoint = job.destinationEndpoint else {
                throw AppError.invalidConfiguration("Managed output folders require a one-way job.")
            }
            processedDestination = try sessionFactory(destinationEndpoint, nil, .processedFiles)
            processedDestinationKind = destinationEndpoint.kind
        case nil:
            processedDestination = nil
            processedDestinationKind = nil
        }
        let autoEditedDestination: (any EndpointSession)?
        if let autoDraft = job.metadataAutoDraft, autoDraft.rendersEditedCopies {
            switch autoDraft.renderedLocation {
            case .autoEditedSubfolder:
                guard let destinationEndpoint = job.destinationEndpoint else {
                    throw AppError.invalidConfiguration("Auto Edited output requires a one-way job with a local destination.")
                }
                autoEditedDestination = try sessionFactory(destinationEndpoint, nil, .autoEdited)
            case .customFolder:
                guard let renderedFolder = autoDraft.renderedFolder else {
                    throw AppError.invalidConfiguration(MetadataAutoDraftSettingsError.requiresRenderedFolder.localizedDescription)
                }
                autoEditedDestination = try sessionFactory(renderedFolder, nil, nil)
            }
        } else {
            autoEditedDestination = nil
        }
        let earlyTransferState = EarlyTransferState()
        do {
            // A retained transaction can leave an original absent or a partial
            // output visible. Admit every local root before starting any listing
            // task: completed-directory delivery can publish during listing.
            // Use the raw sessions so naming wrappers cannot hide local recovery.
            for session in [rawLeft, rawRight] + [processedDestination, autoEditedDestination].compactMap({ $0 }) {
                try (session as? LocalEndpointSession)?.validateMetadataRecoveryIsResolved()
            }
            let processedListingTask = Task {
                try await loggedListingIfPresent(
                    from: processedDestination,
                    endpointKind: processedDestinationKind,
                    role: .processed,
                    runID: runID,
                    jobID: job.id
                )
            }
            let autoEditedListingTask = Task {
                if let autoEditedDestination {
                    return try await autoEditedDestination.listFiles(includeSubdirectories: true)
                }
                return [String: SyncFile]()
            }
            let includeSubdirectories = !job.filter.ignoresSubfolders
            let leftListingTask: Task<[String: SyncFile], any Error>
            let rightListingTask: Task<[String: SyncFile], any Error>
            switch job.direction {
            case .leftToRight where supportsEarlyDelivery(job: job, source: left):
                rightListingTask = Task {
                    try await loggedListing(
                        from: right,
                        endpointKind: job.right.kind,
                        role: .right,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories
                    )
                }
                leftListingTask = Task {
                    try await loggedListing(
                        from: left,
                        endpointKind: job.left.kind,
                        role: .left,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories,
                        onCompletedDirectory: { listing in
                            let destinationFiles = try await rightListingTask.value
                            try await publishEarlyFiles(
                                listing,
                                from: left,
                                sourceEndpoint: job.left,
                                to: right,
                                destinationFiles: destinationFiles,
                                job: job,
                                knownPhotographers: knownPhotographers,
                                runID: runID,
                                state: earlyTransferState
                            )
                        }
                    )
                }
            case .rightToLeft where supportsEarlyDelivery(job: job, source: right):
                leftListingTask = Task {
                    try await loggedListing(
                        from: left,
                        endpointKind: job.left.kind,
                        role: .left,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories
                    )
                }
                rightListingTask = Task {
                    try await loggedListing(
                        from: right,
                        endpointKind: job.right.kind,
                        role: .right,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories,
                        onCompletedDirectory: { listing in
                            let destinationFiles = try await leftListingTask.value
                            try await publishEarlyFiles(
                                listing,
                                from: right,
                                sourceEndpoint: job.right,
                                to: left,
                                destinationFiles: destinationFiles,
                                job: job,
                                knownPhotographers: knownPhotographers,
                                runID: runID,
                                state: earlyTransferState
                            )
                        }
                    )
                }
            default:
                leftListingTask = Task {
                    try await loggedListing(
                        from: left,
                        endpointKind: job.left.kind,
                        role: .left,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories
                    )
                }
                rightListingTask = Task {
                    try await loggedListing(
                        from: right,
                        endpointKind: job.right.kind,
                        role: .right,
                        runID: runID,
                        jobID: job.id,
                        includeSubdirectories: includeSubdirectories
                    )
                }
            }
            let rawLeftFiles: [String: SyncFile]
            let rawRightFiles: [String: SyncFile]
            let processedFiles: [String: SyncFile]
            let autoEditedFiles: [String: SyncFile]
            do {
                (rawLeftFiles, rawRightFiles, processedFiles, autoEditedFiles) = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await (
                        leftListingTask.value,
                        rightListingTask.value,
                        processedListingTask.value,
                        autoEditedListingTask.value
                    )
                } onCancel: {
                    leftListingTask.cancel()
                    rightListingTask.cancel()
                    processedListingTask.cancel()
                    autoEditedListingTask.cancel()
                }
            } catch {
                leftListingTask.cancel()
                rightListingTask.cancel()
                processedListingTask.cancel()
                autoEditedListingTask.cancel()
                // Cancellation is cooperative. Drain every task before closing
                // its session or releasing the job's concurrency lease.
                _ = await leftListingTask.result
                _ = await rightListingTask.result
                _ = await processedListingTask.result
                _ = await autoEditedListingTask.result
                throw error
            }
            let leftFiles = job.direction == .rightToLeft
                ? filteringAutoEditedSubfolder(rawLeftFiles, job: job)
                : rawLeftFiles
            let rightFiles = job.direction == .leftToRight
                ? filteringAutoEditedSubfolder(rawRightFiles, job: job)
                : rawRightFiles
            try validateLocalDestinationPaths(job: job, leftFiles: leftFiles, rightFiles: rightFiles)
            switch job.direction {
            case .leftToRight:
                try validateCompleteOutputNamespace(
                    sourceFiles: leftFiles,
                    destinationFiles: rightFiles,
                    job: job,
                    knownPhotographers: knownPhotographers
                )
            case .rightToLeft:
                try validateCompleteOutputNamespace(
                    sourceFiles: rightFiles,
                    destinationFiles: leftFiles,
                    job: job,
                    knownPhotographers: knownPhotographers
                )
            case .bidirectional:
                break
            }
            let transferResult: (transferred: Int, processed: Int, renderedAutoEdited: Int, updatedAutoEditedFiles: [String: SyncFile], metadataReport: MetadataRunReport, pendingSourceFiles: [String])
            let conflicts: [String]
            let earlySnapshot = await earlyTransferState.snapshot()
            switch job.direction {
            case .leftToRight:
                transferResult = try await transferNewer(
                    from: left,
                    sourceEndpoint: job.left,
                    files: leftFiles,
                    to: right,
                    files: rightFiles,
                    processedDestination: processedDestination,
                    processedFiles: processedFiles,
                    autoEditedDestination: autoEditedDestination,
                    autoEditedFiles: autoEditedFiles,
                    job: job,
                    knownPhotographers: knownPhotographers,
                    runID: runID,
                    earlySnapshot: earlySnapshot
                )
                conflicts = []
            case .rightToLeft:
                transferResult = try await transferNewer(
                    from: right,
                    sourceEndpoint: job.right,
                    files: rightFiles,
                    to: left,
                    files: leftFiles,
                    processedDestination: processedDestination,
                    processedFiles: processedFiles,
                    autoEditedDestination: autoEditedDestination,
                    autoEditedFiles: autoEditedFiles,
                    job: job,
                    knownPhotographers: knownPhotographers,
                    runID: runID,
                    earlySnapshot: earlySnapshot
                )
                conflicts = []
            case .bidirectional:
                let result = try await transferBothWays(
                    left: left,
                    leftFiles: leftFiles,
                    right: right,
                    rightFiles: rightFiles,
                    job: job,
                    runID: runID
                )
                transferResult = (result.transferred, 0, 0, autoEditedFiles, .empty, result.pendingSourceFiles)
                conflicts = result.conflicts
            }
            let completedTransfers = SyncResult(
                transferred: transferResult.transferred,
                deleted: 0,
                processed: transferResult.processed,
                renderedAutoEdited: transferResult.renderedAutoEdited,
                conflicts: conflicts,
                metadataReport: transferResult.metadataReport,
                pendingSourceFiles: transferResult.pendingSourceFiles
            )
            let deleted: Int
            do {
                deleted = try await cleanupTargetIfNeeded(
                    job: job,
                    allJobs: allJobs,
                    left: left,
                    leftFiles: leftFiles,
                    right: right,
                    rightFiles: rightFiles,
                    autoEditedDestination: autoEditedDestination,
                    autoEditedFiles: transferResult.updatedAutoEditedFiles
                )
            } catch let failure as SyncRunFailure {
                throw SyncRunFailure(
                    failureDescription: failure.failureDescription,
                    partialResult: completedTransfers.adding(failure.partialResult),
                    requiresRecovery: failure.requiresRecovery
                )
            }
            let completedResult = completedTransfers.adding(SyncResult(transferred: 0, deleted: deleted))
            do {
                switch job.direction {
                case .leftToRight:
                    try await sourceSignatureRepository.reconcile(
                        jobID: job.id,
                        sourceEndpoint: job.left,
                        sourceRelativePaths: Array(leftFiles.keys) + (Self.usesVoiceMemos(job.metadataAutomation) ? VoiceMemoCompanion.receipts(in: leftFiles).map(\.relativePath) : []),
                        destinationRelativePaths: rightFiles.keys,
                        includeSubdirectories: includeSubdirectories
                    )
                case .rightToLeft:
                    try await sourceSignatureRepository.reconcile(
                        jobID: job.id,
                        sourceEndpoint: job.right,
                        sourceRelativePaths: Array(rightFiles.keys) + (Self.usesVoiceMemos(job.metadataAutomation) ? VoiceMemoCompanion.receipts(in: rightFiles).map(\.relativePath) : []),
                        destinationRelativePaths: leftFiles.keys,
                        includeSubdirectories: includeSubdirectories
                    )
                case .bidirectional:
                    break
                }
            } catch {
                throw SyncRunFailure(error, partialResult: completedResult)
            }
            await left.close()
            await right.close()
            await processedDestination?.close()
            await autoEditedDestination?.close()
            return completedResult
        } catch is CancellationError {
            let earlySnapshot = await earlyTransferState.snapshot()
            try? await persistEarlySourceSignatures(earlySnapshot, job: job)
            await left.close()
            await right.close()
            await processedDestination?.close()
            await autoEditedDestination?.close()
            throw CancellationError()
        } catch let failure as SyncRunFailure {
            let earlySnapshot = await earlyTransferState.snapshot()
            let persistenceError: (any Error)?
            do {
                try await persistEarlySourceSignatures(earlySnapshot, job: job)
                persistenceError = nil
            } catch {
                persistenceError = error
            }
            await left.close()
            await right.close()
            await processedDestination?.close()
            await autoEditedDestination?.close()
            if let persistenceError {
                throw SyncRunFailure(
                    failureDescription: failure.failureDescription
                        + " Source signature persistence also failed: \(persistenceError.localizedDescription)",
                    partialResult: failure.partialResult,
                    requiresRecovery: failure.requiresRecovery
                )
            }
            throw failure
        } catch {
            let earlySnapshot = await earlyTransferState.snapshot()
            let earlyResult = earlySnapshot.result
            let persistenceError: (any Error)?
            do {
                try await persistEarlySourceSignatures(earlySnapshot, job: job)
                persistenceError = nil
            } catch {
                persistenceError = error
            }
            await left.close()
            await right.close()
            await processedDestination?.close()
            await autoEditedDestination?.close()
            if earlyResult.hasActivity {
                if let persistenceError {
                    throw SyncRunFailure(
                        failureDescription: error.localizedDescription
                            + " Source signature persistence also failed: \(persistenceError.localizedDescription)",
                        partialResult: earlyResult,
                        requiresRecovery: AppError.requiresRecovery(error)
                    )
                }
                throw SyncRunFailure(error, partialResult: earlyResult)
            }
            throw error
        }
    }

    private func persistEarlySourceSignatures(
        _ snapshot: EarlyTransferSnapshot,
        job: SyncJob
    ) async throws {
        guard !snapshot.sourceSignaturesToPersist.isEmpty,
              let sourceEndpoint = job.sourceEndpoint else { return }
        try await sourceSignatureRepository.record(
            snapshot.sourceSignaturesToPersist,
            jobID: job.id,
            sourceEndpoint: sourceEndpoint
        )
    }

    private func loggedListing(
        from session: any EndpointSession,
        endpointKind: EndpointKind,
        role: SyncLogEndpointRole,
        runID: UUID,
        jobID: UUID,
        includeSubdirectories: Bool = true,
        onCompletedDirectory: (@Sendable (CompletedDirectoryListing) async throws -> Void)? = nil
    ) async throws -> [String: SyncFile] {
        eventLogger.record(SyncLogEvent(
            runID: runID,
            jobID: jobID,
            stage: .protocolOperation,
            operation: .listing,
            outcome: .started,
            endpointRole: role,
            endpointKind: endpointKind
        ))
        do {
            let files: [String: SyncFile]
            if let onCompletedDirectory {
                files = try await session.listFilesIncrementally(
                    includeSubdirectories: includeSubdirectories,
                    onCompletedDirectory: onCompletedDirectory
                )
            } else {
                files = try await session.listFiles(includeSubdirectories: includeSubdirectories)
            }
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .listing,
                outcome: .succeeded,
                endpointRole: role,
                endpointKind: endpointKind,
                itemCount: files.count
            ))
            return files
        } catch is CancellationError {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .listing,
                outcome: .cancelled,
                endpointRole: role,
                endpointKind: endpointKind
            ))
            throw CancellationError()
        } catch {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .listing,
                outcome: .failed,
                endpointRole: role,
                endpointKind: endpointKind,
                failureCategory: SyncLogFailureCategory.classify(error)
            ))
            throw error
        }
    }

    private func loggedListingIfPresent(
        from session: (any EndpointSession)?,
        endpointKind: EndpointKind?,
        role: SyncLogEndpointRole,
        runID: UUID,
        jobID: UUID
    ) async throws -> [String: SyncFile] {
        guard let session, let endpointKind else { return [:] }
        return try await loggedListing(
            from: session,
            endpointKind: endpointKind,
            role: role,
            runID: runID,
            jobID: jobID
        )
    }

    func reprocessExistingLocalFiles(
        job: SyncJob,
        scope: MetadataReprocessScope = .all,
        filter: MetadataReprocessFilter = .all,
        conflictPolicy: MetadataReprocessConflictPolicy = .preserveEditedOutputs,
        latestOutcomes: [String: MetadataAuditEntry] = [:],
        leftPassword: String? = nil,
        rightPassword: String? = nil,
        knownPhotographers: [PhotographerProfile] = [],
        isPreflight: Bool = false
    ) async throws -> MetadataReprocessResult {
        try Task.checkCancellation()
        var jobSnapshot = job
        jobSnapshot.filter = jobSnapshot.fileFilterForProgrammedHistory()
        let job = jobSnapshot
        try job.validateMetadataTemplateActivationContext()
        _ = try job.metadataOperationTimeZone
        if faceRecognitionContext == nil, let message = job.metadataFaceRecognitionRuntimeBlocker {
            throw AppError.invalidConfiguration(message)
        }
        let automation = job.metadataAutomation?.isEnabled == true ? job.metadataAutomation : nil
        let geocodingEnabled = job.metadataGeocoding?.isEnabled == true
        let autoDraftEnabled = job.metadataAutoDraft != nil
        guard automation != nil || geocodingEnabled || job.metadataFaceRecognition != nil || autoDraftEnabled else {
            throw AppError.invalidConfiguration("Enable and save automatic metadata, geocoding, face recognition, or auto draft editing before reprocessing files.")
        }
        if let message = job.validationMessage { throw AppError.invalidConfiguration(message) }
        if let message = automation?.validationMessage {
            throw AppError.invalidConfiguration(message)
        }
        let scopedPhotographerID: UUID?
        switch scope {
        case .all:
            scopedPhotographerID = nil
        case .photographer(let photographerID):
            guard automation?.photographers.contains(where: { $0.id == photographerID }) == true else {
                throw AppError.invalidConfiguration("The selected photographer is no longer part of this metadata program.")
            }
            scopedPhotographerID = photographerID
        case .clip(let clipID):
            guard let clip = automation?.clips.first(where: { $0.id == clipID }) else {
                throw AppError.invalidConfiguration("The selected metadata clip is no longer part of this metadata program.")
            }
            scopedPhotographerID = clip.photographerID
        }
        guard automation?.timestampPolicy != .localArrival else {
            throw AppError.invalidConfiguration(
                "Existing files cannot be reprocessed by local arrival time because their original arrival times were not recorded. Choose source modification time or camera capture time."
            )
        }

        let destinationEndpoint: Endpoint
        switch job.direction {
        case .leftToRight:
            destinationEndpoint = job.right
        case .rightToLeft:
            destinationEndpoint = job.left
        case .bidirectional:
            throw AppError.invalidConfiguration("Metadata reprocessing is only available for one-way jobs.")
        }
        guard destinationEndpoint.kind == .local else {
            throw AppError.invalidConfiguration("Metadata reprocessing requires a local destination folder.")
        }

        let destination = try localReprocessSessionFactory(
            destinationEndpoint, job.usesManagedFolderStructure ? .syncedFiles : nil
        )
        try destination.validateMetadataRecoveryIsResolved()
        let autoEditedDestination: LocalEndpointSession?
        if let autoDraft = job.metadataAutoDraft, autoDraft.rendersEditedCopies {
            switch autoDraft.renderedLocation {
            case .autoEditedSubfolder:
                autoEditedDestination = try localReprocessSessionFactory(destinationEndpoint, .autoEdited)
            case .customFolder:
                guard let renderedFolder = autoDraft.renderedFolder else {
                    throw AppError.invalidConfiguration(MetadataAutoDraftSettingsError.requiresRenderedFolder.localizedDescription)
                }
                autoEditedDestination = try localReprocessSessionFactory(renderedFolder, nil)
            }
            try autoEditedDestination?.validateMetadataRecoveryIsResolved()
        } else {
            autoEditedDestination = nil
        }
        let rawDestinationFiles = try await destination.listFiles(
            includeSubdirectories: !job.filter.ignoresSubfolders
        )
        let destinationFiles = filteringAutoEditedSubfolder(rawDestinationFiles, job: job)
        var autoEditedFiles = try await autoEditedDestination?.listFiles(includeSubdirectories: true) ?? [:]
        // Reprocessing never contacts the source: times and source evidence come
        // from what was recorded at download, plus the local files themselves.
        let files = destinationFiles.values
            .filter { job.filter.includesFileType(path: $0.relativePath) }
            .filter {
                automation != nil
                    || MetadataProcessingServices.geocodingApplies(to: $0.relativePath, settings: job.metadataGeocoding)
                    || MetadataProcessingServices.faceRecognitionApplies(to: $0.relativePath, settings: job.metadataFaceRecognition)
                    || MetadataProcessingServices.autoDraftApplies(
                        to: $0.relativePath,
                        settings: job.metadataAutoDraft,
                        matchedPhotographer: job.matchingPhotographer(for: $0.relativePath, knownPhotographers: knownPhotographers)
                    )
            }
            .filter { file in
                guard let scopedPhotographerID else { return true }
                return automation?.matchingPhotographer(for: file.relativePath)?.id == scopedPhotographerID
            }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        let savedSourceSignatures: [String: SourceFileSignature]
        if let sourceEndpoint = job.sourceEndpoint {
            // Only candidate primaries and their existing companions can contribute
            // source evidence below. Keep companions even when the file-type filter
            // excludes XMP, without loading history for unrelated destination files.
            var signaturePaths = Set(files.map(\.relativePath))
            for file in files {
                try Task.checkCancellation()
                let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
                if destinationFiles[sidecarPath] != nil { signaturePaths.insert(sidecarPath) }
            }
            savedSourceSignatures = try await sourceSignatureRepository.signatures(
                jobID: job.id,
                sourceEndpoint: sourceEndpoint,
                relativePaths: signaturePaths
            )
        } else {
            savedSourceSignatures = [:]
        }
        // Reserve the complete batch before processing any image. Scheduled
        // metadata can generate RAW companions even without geocoding or faces.
        // Two primaries must never compete for the same existing or new sidecar.
        try validateGeneratedSidecarOutputPaths(
            candidates: files,
            sourceFiles: destinationFiles, automation: automation, geocoding: job.metadataGeocoding,
            faceRecognition: job.metadataFaceRecognition,
            autoDraft: job.metadataAutoDraft,
            knownPhotographers: knownPhotographers,
            enforceLocalPathRules: true, occupiedDestinationPaths: Set(destinationFiles.keys))
        // Each download records the source time. Without it, a destination date
        // is only usable when the job preserved source dates; a download date
        // would place the file in the wrong clip, so such files are skipped.
        let requiresRecordedSourceTime = automation?.timestampPolicy == .sourceModification
            && !job.preserveModificationDates
        func sourceModificationDate(for path: String) -> Date? {
            savedSourceSignatures[path]?.modifiedAt
        }
        var scanned = scope.isClip ? 0 : files.count
        var applied = 0
        var skipped = 0
        var failed = 0
        var conflicts: [String] = []
        var conflictOutputRevisions: [String: String] = [:]
        var metadataReport = MetadataRunReport.empty
        let runID = UUID()
        let allCandidatePaths = files.map(\.relativePath)

        do {
        for file in files {
            try Task.checkCancellation()
            if requiresRecordedSourceTime, sourceModificationDate(for: file.relativePath) == nil {
                // Without a time the clip is unknown, so a clip run cannot claim it.
                if scope.isClip { continue }
                skipped += 1
                metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .skipped,
                    timestampPolicy: .sourceModification, scheduledAt: nil,
                    matchedPhotographer: automation?.matchingPhotographer(for: file.relativePath),
                    detail: "The source modification time is unknown: no source time was recorded when this file was downloaded. Use camera capture time to reprocess it."))
                continue
            }
            let processingDate = now()
            try Task.checkCancellation()
            let temporaryURL = try makeTemporaryURL(for: file)
            let temporarySidecarURL = temporaryURL.deletingPathExtension().appendingPathExtension("xmp")
            defer {
                try? FileManager.default.removeItem(at: temporaryURL)
                try? FileManager.default.removeItem(at: temporarySidecarURL)
            }
            try await destination.exportFile(
                file,
                to: temporaryURL,
                maximumSize: job.verifyFileSizes ? file.size : nil
            )
            if MetadataWriter.usesXMPSidecar(for: file.relativePath),
               let existingSidecar = destinationFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)] {
                try await destination.exportFile(
                    existingSidecar,
                    to: temporarySidecarURL,
                    maximumSize: job.verifyFileSizes ? existingSidecar.size : nil
                )
            }

            let scheduledAt = automation.flatMap { automation in
                MetadataWriter.schedulingDate(for: automation.timestampPolicy,
                    sourceModifiedAt: sourceModificationDate(for: file.relativePath) ?? file.modifiedAt,
                    localArrivalAt: file.modifiedAt, fileURL: temporaryURL)
            }
            let assignment = scheduledAt.flatMap { automation?.assignment(for: file.relativePath, scheduledAt: $0) }
            // Resolve clip membership before collecting conflicts or receipts.
            // Other clips can share this photographer's filename prefix.
            if scope.isClip {
                guard let assignment, scope.includes(assignment) else { continue }
                scanned += 1
            }
            let savedPrimarySignature = savedSourceSignatures[file.relativePath]
            let sourceEvidence = savedPrimarySignature.map {
                    SyncFile(relativePath: file.relativePath, size: $0.size, modifiedAt: $0.modifiedAt)
                }
                ?? file
            let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
            let sourceSidecarEvidence = savedSourceSignatures[sidecarPath].map {
                SyncFile(relativePath: sidecarPath, size: $0.size, modifiedAt: $0.modifiedAt)
            }
            let existingOutputSidecarURL = FileManager.default.fileExists(atPath: temporarySidecarURL.path)
                ? temporarySidecarURL : nil

            // A no-write receipt bootstrap needs evidence that this job
            // previously observed the source. Source signatures are written only
            // after a successful publication, so they provide that ownership link.
            let hasDurableLegacySourceEvidence = savedPrimarySignature != nil

            // A receipt's output hash is ownership evidence independent of its
            // source revision. A source resend must not hide a destination edit.
            let previousOutcome = latestOutcomes[file.relativePath]
            // Failed/partial outcomes are not complete receipts, even if an
            // earlier development build happened to serialize a fingerprint.
            let previousFingerprint = previousOutcome?.status == .failed
                ? nil
                : previousOutcome?.processingFingerprint
            if let previousFingerprint {
                var currentArtifacts = [MetadataProcessingFingerprint.OutputArtifact(
                    role: "primary", relativePath: file.relativePath, fileURL: temporaryURL
                )]
                if let existingOutputSidecarURL {
                    currentArtifacts.append(.init(
                        role: "sidecar", relativePath: sidecarPath, fileURL: existingOutputSidecarURL
                    ))
                }
                let currentOutputRevision = try MetadataProcessingFingerprint.outputRevision(currentArtifacts)
                if previousFingerprint.outputRevision != currentOutputRevision,
                   conflictPolicy.protectsEditedOutput(at: file.relativePath,
                                                      outputRevision: currentOutputRevision) {
                    conflicts.append(file.relativePath)
                    if isPreflight { conflictOutputRevisions[file.relativePath] = currentOutputRevision }
                    skipped += 1
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .skipped,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt, assignment: assignment,
                        detail: "The destination changed after its latest complete processing receipt. It was preserved for manual review.",
                        processingFingerprint: previousFingerprint
                    ))
                    continue
                }
            }
            let matchedPhotographer = job.matchingPhotographer(
                for: file.relativePath,
                knownPhotographers: knownPhotographers
            )
            let fileAutoDraftApplies = MetadataProcessingServices.autoDraftApplies(
                to: file.relativePath,
                settings: job.metadataAutoDraft,
                matchedPhotographer: matchedPhotographer
            )
            let effectiveAutoDraft = fileAutoDraftApplies ? job.metadataAutoDraft : nil
            let independentProcessing = MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: job.metadataGeocoding)
                || MetadataProcessingServices.faceRecognitionApplies(to: file.relativePath, settings: job.metadataFaceRecognition)
                || fileAutoDraftApplies
            if assignment == nil && !independentProcessing {
                if scope.isClip { continue }
                skipped += 1
                metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .skipped,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt,
                    matchedPhotographer: automation?.matchingPhotographer(for: file.relativePath),
                    detail: scheduledAt == nil ? "No valid camera capture timestamp was available."
                        : automation.map { metadataSkipDetail(automation: $0, relativePath: file.relativePath) }))
                continue
            }
            guard assignment.map({ scope.includes($0) }) ?? (scope == .all) else { continue }

            let processing: MetadataProcessingResult
            let temporaryMemoURL = temporaryURL.deletingPathExtension().appendingPathExtension("wav")
            defer { try? FileManager.default.removeItem(at: temporaryMemoURL) }
            do {
                var memoURL: URL?
                var memoIssue: String?
                if try Self.needsVoiceMemo(assignment, at: temporaryURL, path: file.relativePath) {
                    do {
                        // Only a WAV already downloaded beside the image is used.
                        memoURL = try await stageVoiceMemo(for: file.relativePath, files: destinationFiles,
                                                          from: destination, to: temporaryMemoURL)
                    } catch is CancellationError { throw CancellationError() }
                    catch { memoIssue = error.localizedDescription }
                }
                processing = try await MetadataProcessingCoordinator.prepare(
                    assignment: assignment, geocoding: job.metadataGeocoding,
                    service: geocodingService, services: metadataServices,
                    faceRecognition: job.metadataFaceRecognition,
                    faceRecognitionContext: faceRecognitionContext,
                    autoDraft: effectiveAutoDraft,
                    matchedPhotographer: matchedPhotographer,
                    voiceMemoURL: memoURL, voiceMemoIssue: memoIssue,
                    fileURL: temporaryURL, relativePath: file.relativePath,
                    processingDate: processingDate,
                    processingTimeZone: try job.metadataOperationTimeZone ?? TimeZone(secondsFromGMT: 0)!)
            } catch is CancellationError { throw CancellationError() }
            catch {
                failed += 1
                metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .failed, timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt, assignment: assignment, detail: error.localizedDescription))
                continue
            }
            // Resolution can suspend for providers. Validate even no-write paths:
            // a receipt must describe the destination actually inspected.
            do {
                let usesSidecar = MetadataWriter.usesXMPSidecar(for: file.relativePath)
                let sidecar = existingOutputSidecarURL.flatMap { url in
                    destinationFiles[sidecarPath].map { EndpointFileImport(localURL: url, file: $0) }
                }
                try destination.validateMetadataSnapshot(
                    primary: EndpointFileImport(localURL: temporaryURL, file: file),
                    sidecar: sidecar,
                    absentSidecarPath: usesSidecar && sidecar == nil ? sidecarPath : nil)
            } catch is CancellationError { throw CancellationError() }
            catch {
                failed += 1
                metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .failed,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt, assignment: assignment,
                    detail: "The destination changed during metadata processing; no changes or receipt were published. \(error.localizedDescription)"))
                continue
            }
            try Task.checkCancellation()
            let renderedRelativePath = processing.autoDraftRenderPlan != nil
                ? AutoDevelopImageRenderer.renderedRelativePath(
                    for: file.relativePath,
                    allCandidatePaths: allCandidatePaths,
                    settings: job.metadataAutoDraft
                )
                : nil
            let renderedOutputPresent = renderedRelativePath.map { autoEditedFiles[$0] != nil } ?? true
            if filter == .staleOrIncomplete,
               renderedOutputPresent,
               let previousFingerprint,
               let currentFingerprint = try makeProcessingFingerprint(
                    sourceFile: sourceEvidence, sourceSidecar: sourceSidecarEvidence,
                    assignment: assignment, geocoding: job.metadataGeocoding,
                    faceRecognition: job.metadataFaceRecognition,
                    autoDraft: effectiveAutoDraft,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    processingTimeZone: try job.metadataOperationTimeZone ?? TimeZone(secondsFromGMT: 0)!,
                    processing: processing, primaryURL: temporaryURL,
                    relativePath: file.relativePath, sidecarURL: existingOutputSidecarURL
               ),
               currentFingerprint == previousFingerprint {
                skipped += 1
                metadataReport.append(MetadataAuditEntry(
                    runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .skipped,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt, assignment: assignment,
                    detail: "The latest complete processing receipt is current; the destination was not rewritten.",
                    processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                    processingFingerprint: currentFingerprint,
                    recognitionEvidence: processing.recognitionEvidence
                ))
                continue
            }
            let activated = processing.context != nil
                || job.metadataGeocoding?.isEnabled == true
                || job.metadataFaceRecognition != nil
                || fileAutoDraftApplies
            let needsRenderOnly = processing.autoDraftRenderPlan != nil
            if activated && !processing.hasProposedChanges && !needsRenderOnly {
                guard processing.resolutionComplete else {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt,
                        assignment: assignment,
                        detail: "Requested metadata could not resolve; the original file was retained unchanged.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence))
                    continue
                }
                guard previousFingerprint != nil || hasDurableLegacySourceEvidence else {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt,
                        assignment: assignment,
                        detail: "The metadata is already complete, but no durable source receipt proves this destination belongs to the source. It was preserved and remains incomplete for receipt tracking.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence))
                    continue
                }
                do {
                    let fingerprint = try makeProcessingFingerprint(
                        sourceFile: sourceEvidence, sourceSidecar: sourceSidecarEvidence,
                        assignment: assignment, geocoding: job.metadataGeocoding,
                        faceRecognition: job.metadataFaceRecognition,
                        autoDraft: effectiveAutoDraft,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        processingTimeZone: try job.metadataOperationTimeZone ?? TimeZone(secondsFromGMT: 0)!,
                        processing: processing, primaryURL: temporaryURL,
                        relativePath: file.relativePath, sidecarURL: existingOutputSidecarURL)
                    skipped += 1
                    metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .skipped,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt, assignment: assignment,
                        detail: previousFingerprint == nil
                            ? (processing.autoDraftNote.map { "\($0) A complete processing receipt was bootstrapped from durable source evidence." }
                                ?? "Existing metadata was preserved; a complete processing receipt was bootstrapped from durable source evidence.")
                            : (processing.autoDraftNote ?? "Existing metadata was preserved; no fields were proposed."),
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        processingFingerprint: fingerprint,
                        recognitionEvidence: processing.recognitionEvidence))
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt,
                        assignment: assignment,
                        detail: "Processing provenance could not be recorded; the original file was retained unchanged. \(error.localizedDescription)",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence))
                }
                continue
            }
            var shouldWriteMetadata = processing.hasProposedChanges
            if shouldWriteMetadata,
               let assessment = try? MetadataWriter.assess(
                processing.changes,
                at: temporaryURL,
                relativePath: file.relativePath
            ), assessment != .willApply {
                if needsRenderOnly {
                    shouldWriteMetadata = false
                } else {
                guard processing.resolutionComplete else {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt, assignment: assignment,
                        detail: "Some requested metadata could not resolve; existing affected fields were preserved.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence
                    ))
                    continue
                }
                guard previousFingerprint != nil || hasDurableLegacySourceEvidence else {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt, assignment: assignment,
                        detail: "The metadata is already complete, but no durable source receipt proves this destination belongs to the source. It was preserved and remains incomplete for receipt tracking.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence
                    ))
                    continue
                }
                do {
                    let fingerprint = try makeProcessingFingerprint(
                        sourceFile: sourceEvidence, sourceSidecar: sourceSidecarEvidence,
                        assignment: assignment, geocoding: job.metadataGeocoding,
                        faceRecognition: job.metadataFaceRecognition,
                        autoDraft: effectiveAutoDraft,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        processingTimeZone: try job.metadataOperationTimeZone ?? TimeZone(secondsFromGMT: 0)!,
                        processing: processing, primaryURL: temporaryURL,
                        relativePath: file.relativePath, sidecarURL: existingOutputSidecarURL)
                    skipped += 1
                    let detail = assessment == .alreadyApplied
                        ? "The programmed metadata is already applied."
                        : "Existing non-empty metadata was preserved; no programmed fields needed changing."
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath,
                        status: .skipped,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt, assignment: assignment,
                        detail: previousFingerprint == nil
                            ? "\(detail) A complete processing receipt was bootstrapped from durable source evidence."
                            : detail,
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        processingFingerprint: fingerprint,
                        recognitionEvidence: processing.recognitionEvidence
                    ))
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                        relativePath: file.relativePath, status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification, scheduledAt: scheduledAt,
                        assignment: assignment,
                        detail: "Processing provenance could not be recorded; the original file was retained unchanged. \(error.localizedDescription)",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence))
                }
                continue
                }
            }

            var writeResult: MetadataWriter.WriteResult?
            var immutableOriginals: [EndpointFileImport] = []
            defer { for original in immutableOriginals { try? FileManager.default.removeItem(at: original.localURL) } }
            if shouldWriteMetadata {
                do {
                    // Literal and activated templates share the same edit protection.
                    let originalURL = try makeTemporaryURL(for: file)
                    try FileManager.default.copyItem(at: temporaryURL, to: originalURL)
                    immutableOriginals.append(EndpointFileImport(localURL: originalURL, file: file))
                    if MetadataWriter.usesXMPSidecar(for: file.relativePath),
                       let sidecar = destinationFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)] {
                        let snapshot = try makeTemporaryURL(for: sidecar)
                        try FileManager.default.copyItem(at: temporarySidecarURL, to: snapshot)
                        immutableOriginals.append(EndpointFileImport(localURL: snapshot, file: sidecar))
                    }
                    writeResult = try MetadataWriter.apply(
                        processing.changes,
                        to: temporaryURL,
                        relativePath: file.relativePath
                    )
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed += 1
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID,
                        jobID: job.id,
                        operation: .reprocess,
                        relativePath: file.relativePath,
                        status: .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt,
                        assignment: assignment,
                        detail: error.localizedDescription,
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        recognitionEvidence: processing.recognitionEvidence
                    ))
                    continue
                }
            }

            // Hash before publication: a provenance failure must not leave a
            // changed destination without a receipt describing the exact output.
            let processingFingerprint: MetadataProcessingFingerprint?
            let outputSidecarURL: URL?
            switch writeResult {
            case .sidecar(let localURL, _, _):
                outputSidecarURL = localURL
            case .embedded, .none:
                outputSidecarURL = existingOutputSidecarURL
            }
            do {
                processingFingerprint = try makeProcessingFingerprint(
                    sourceFile: sourceEvidence, sourceSidecar: sourceSidecarEvidence,
                    assignment: assignment, geocoding: job.metadataGeocoding,
                    faceRecognition: job.metadataFaceRecognition,
                    autoDraft: effectiveAutoDraft,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    processingTimeZone: try job.metadataOperationTimeZone ?? TimeZone(secondsFromGMT: 0)!,
                    processing: processing, primaryURL: temporaryURL,
                    relativePath: file.relativePath, sidecarURL: outputSidecarURL)
            } catch is CancellationError { throw CancellationError() }
            catch {
                failed += 1
                metadataReport.append(MetadataAuditEntry(
                    runID: runID,
                    jobID: job.id,
                    operation: .reprocess,
                    relativePath: file.relativePath,
                    status: .failed,
                    timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt,
                    assignment: assignment,
                    detail: "Processing provenance could not be recorded; the original file was retained unchanged. \(error.localizedDescription)",
                    processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                    recognitionEvidence: processing.recognitionEvidence
                ))
                continue
            }

            do {
                try Task.checkCancellation()
                if isPreflight {
                    applied += 1
                    if !processing.resolutionComplete { failed += 1 }
                    metadataReport.append(MetadataAuditEntry(
                        runID: runID,
                        jobID: job.id,
                        operation: .reprocess,
                        relativePath: file.relativePath,
                        status: processing.resolutionComplete ? .applied : .failed,
                        timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt,
                        assignment: assignment,
                        swiftExifWarnings: writeResult?.warnings ?? [],
                        detail: processing.resolutionComplete
                            ? "Preflight found metadata changes ready to apply."
                            : "Preflight found partial changes with unresolved metadata.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        processingFingerprint: processingFingerprint,
                        recognitionEvidence: processing.recognitionEvidence
                    ))
                    continue
                }
                if let writeResult {
                    switch writeResult {
                    case .embedded(let rewrittenSize, _):
                        let output = EndpointFileImport(localURL: temporaryURL, file: SyncFile(relativePath: file.relativePath,
                            size: rewrittenSize, modifiedAt: file.modifiedAt))
                        try await destination.importFilesTransactionallyMatching([output], replacing: immutableOriginals,
                            preserveDate: true, verifySize: true)
                        try await downloadManifestRepository.record(
                            relativePaths: [file.relativePath],
                            jobID: job.id,
                            destinationEndpoint: destinationEndpoint
                        )
                    case .sidecar(let localURL, let sidecarSize, _):
                        let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
                        let output = EndpointFileImport(localURL: localURL, file: SyncFile(relativePath: sidecarPath,
                            size: sidecarSize, modifiedAt: file.modifiedAt))
                        try await destination.importFilesTransactionallyMatching([output], replacing: immutableOriginals,
                            preserveDate: true, verifySize: true)
                        try await downloadManifestRepository.record(
                            relativePaths: [sidecarPath],
                            jobID: job.id,
                            destinationEndpoint: destinationEndpoint
                        )
                    }
                }
                if let renderPlan = processing.autoDraftRenderPlan,
                   let effectiveAutoDraft,
                   let autoEditedDestination,
                   let renderedRelativePath {
                    let publishedRendered = try await renderAndPublishAutoEditedCopy(
                        sourceImageURL: temporaryURL,
                        metadataSourceURL: temporaryURL,
                        sidecarURL: outputSidecarURL,
                        relativePath: file.relativePath,
                        renderedRelativePath: renderedRelativePath,
                        modifiedAt: file.modifiedAt,
                        draft: renderPlan,
                        settings: effectiveAutoDraft,
                        to: autoEditedDestination,
                        existingFiles: autoEditedFiles,
                        preserveDate: job.preserveModificationDates
                    )
                    autoEditedFiles[publishedRendered.relativePath] = publishedRendered
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                failed += 1
                metadataReport.append(MetadataAuditEntry(runID: runID, jobID: job.id, operation: .reprocess,
                    relativePath: file.relativePath, status: .failed, timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt, assignment: assignment, detail: error.localizedDescription,
                    processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                    recognitionEvidence: processing.recognitionEvidence))
                continue
            }
            if processing.resolutionComplete { applied += 1 } else { failed += 1 }
            metadataReport.append(MetadataAuditEntry(
                runID: runID,
                jobID: job.id,
                operation: .reprocess,
                relativePath: file.relativePath,
                status: processing.resolutionComplete ? .applied : .failed,
                timestampPolicy: automation?.timestampPolicy ?? .sourceModification,
                scheduledAt: scheduledAt,
                assignment: assignment,
                swiftExifWarnings: writeResult?.warnings ?? [],
                detail: processing.resolutionComplete ? processing.autoDraftNote : "Partial metadata was applied; unresolved fields were preserved.",
                processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                processingFingerprint: processingFingerprint,
                recognitionEvidence: processing.recognitionEvidence
            ))
        }

        try Task.checkCancellation()
        } catch is CancellationError {
            if isPreflight { throw CancellationError() }
            throw MetadataReprocessCancellation(metadataReport: metadataReport)
        } catch {
            guard !isPreflight, metadataReport.hasActivity else { throw error }
            throw MetadataReprocessFailure(underlyingError: error, metadataReport: metadataReport)
        }

        return MetadataReprocessResult(
            scanned: scanned,
            applied: applied,
            skipped: skipped,
            failed: failed,
            conflicts: conflicts,
            conflictOutputRevisions: conflictOutputRevisions,
            metadataReport: metadataReport
        )
    }

    func preflightExistingLocalFiles(
        job: SyncJob,
        scope: MetadataReprocessScope = .all,
        filter: MetadataReprocessFilter = .staleOrIncomplete,
        latestOutcomes: [String: MetadataAuditEntry] = [:],
        leftPassword: String? = nil,
        rightPassword: String? = nil,
        knownPhotographers: [PhotographerProfile] = []
    ) async throws -> MetadataReprocessPreflight {
        let result = try await reprocessExistingLocalFiles(
            job: job,
            scope: scope,
            filter: filter,
            conflictPolicy: .preserveEditedOutputs,
            latestOutcomes: latestOutcomes,
            leftPassword: leftPassword,
            rightPassword: rightPassword,
            knownPhotographers: knownPhotographers,
            isPreflight: true
        )
        return MetadataReprocessPreflight(
            scanned: result.scanned,
            ready: result.applied,
            skipped: result.skipped,
            failed: result.failed,
            conflicts: result.conflicts,
            conflictOutputRevisions: result.conflictOutputRevisions
        )
    }

    private func filteringAutoEditedSubfolder(
        _ files: [String: SyncFile],
        job: SyncJob
    ) -> [String: SyncFile] {
        guard job.usesAutoEditedSubfolder && !job.usesManagedFolderStructure else {
            return files
        }
        let managedName = ManagedOutputFolder.autoEdited.directoryName
            .precomposedStringWithCanonicalMapping
            .lowercased()
        return files.filter { path, _ in
            guard let first = path.split(separator: "/", maxSplits: 1).first else { return true }
            return String(first).precomposedStringWithCanonicalMapping.lowercased() != managedName
        }
    }

    private func validateLocalDestinationPaths(
        job: SyncJob,
        leftFiles: [String: SyncFile],
        rightFiles: [String: SyncFile]
    ) throws {
        let paths: Set<String>
        switch job.direction {
        case .leftToRight where job.right.kind == .local:
            paths = Set(leftFiles.keys).union(rightFiles.keys)
        case .rightToLeft where job.left.kind == .local:
            paths = Set(leftFiles.keys).union(rightFiles.keys)
        case .bidirectional where job.left.kind == .local || job.right.kind == .local:
            paths = Set(leftFiles.keys).union(rightFiles.keys)
        default:
            return
        }

        if job.usesAutoEditedSubfolder && !job.usesManagedFolderStructure {
            let sourceKeys: [String] = job.direction == .leftToRight ? Array(leftFiles.keys) : Array(rightFiles.keys)
            let reserved = ManagedOutputFolder.autoEdited.directoryName
                .precomposedStringWithCanonicalMapping
                .lowercased()
            if let conflicting = sourceKeys.first(where: { path in
                guard let first = path.split(separator: "/", maxSplits: 1).first else { return false }
                return String(first).precomposedStringWithCanonicalMapping.lowercased() == reserved
            }) {
                throw AppError.transferFailed(
                    "The source path \(conflicting) conflicts with the managed “\(ManagedOutputFolder.autoEdited.directoryName)” sub-folder. Choose a custom Auto Edited folder or rename the source item."
                )
            }
        }

        if let collision = PathSafety.localPathCollision(in: Array(paths)) {
            throw AppError.transferFailed(
                "Two paths cannot safely coexist on the local destination: \(collision[0]) and \(collision[1]). Rename one of them before syncing."
            )
        }
    }

    private func validateCompleteOutputNamespace(
        sourceFiles: [String: SyncFile],
        destinationFiles: [String: SyncFile],
        job: SyncJob,
        knownPhotographers: [PhotographerProfile] = []
    ) throws {
        let eligible = sourceFiles.values.filter {
            job.filter.includes(path: $0.filterPath, modifiedAt: $0.modifiedAt)
        }
        let handledSidecars = Set(eligible.compactMap { file -> String? in
            guard MetadataWriter.usesXMPSidecar(for: file.relativePath) else { return nil }
            let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
            return sourceFiles[sidecarPath] == nil ? nil : sidecarPath
        })
        try validateGeneratedSidecarOutputPaths(
            candidates: eligible.filter { !handledSidecars.contains($0.relativePath) },
            sourceFiles: sourceFiles,
            automation: job.metadataAutomation,
            geocoding: job.metadataGeocoding,
            faceRecognition: job.metadataFaceRecognition,
            autoDraft: job.metadataAutoDraft,
            knownPhotographers: knownPhotographers,
            enforceLocalPathRules: job.destinationEndpoint?.kind == .local,
            occupiedDestinationPaths: Set(destinationFiles.keys)
        )
    }

    private func cleanupTargetIfNeeded(
        job: SyncJob,
        allJobs: [SyncJob] = [],
        left: any EndpointSession,
        leftFiles: [String: SyncFile],
        right: any EndpointSession,
        rightFiles: [String: SyncFile],
        autoEditedDestination: (any EndpointSession)? = nil,
        autoEditedFiles: [String: SyncFile] = [:]
    ) async throws -> Int {
        guard let cleanup = job.targetCleanup else { return 0 }
        let cleanupFilter = job.fileFilterForProgrammedHistory()
        let target: any EndpointSession
        let targetFiles: [String: SyncFile]
        switch job.direction {
        case .leftToRight:
            target = right
            targetFiles = rightFiles
        case .rightToLeft:
            target = left
            targetFiles = leftFiles
        case .bidirectional:
            throw AppError.invalidConfiguration("Automatic cleanup cannot run for a two-way job.")
        }

        let cutoff = now().addingTimeInterval(-Double(cleanup.olderThanHours) * 3_600)
        let groups = cleanupOutputGroups(
            targetFiles: targetFiles,
            filter: cleanupFilter,
            cutoff: cutoff
        )
        var deleted = 0
        for group in groups {
            try Task.checkCancellation()
            do {
                deleted += try await target.deleteFilesTransactionally(
                    group,
                    ifOlderThan: cutoff,
                    matching: cleanupFilter
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw SyncRunFailure(
                    error,
                    partialResult: SyncResult(transferred: 0, deleted: deleted)
                )
            }
        }

        if let autoEditedDestination,
           let autoEditedHours = job.effectiveAutoEditedCleanupHours(considering: allJobs) {
            let autoEditedCutoff = now().addingTimeInterval(-Double(autoEditedHours) * 3_600)
            let autoEditedFilter = FileFilter(
                preset: .jpeg,
                includeHiddenFiles: false
            )
            let expiredRendered = autoEditedFiles.values
                .filter {
                    autoEditedFilter.includesFileType(path: $0.relativePath)
                        && $0.modifiedAt < autoEditedCutoff
                }
                .sorted { $0.modifiedAt < $1.modifiedAt }
            for file in expiredRendered {
                try Task.checkCancellation()
                do {
                    deleted += try await autoEditedDestination.deleteFilesTransactionally(
                        [file],
                        ifOlderThan: autoEditedCutoff,
                        matching: autoEditedFilter
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw SyncRunFailure(
                        error,
                        partialResult: SyncResult(transferred: 0, deleted: deleted)
                    )
                }
            }
        }
        return deleted
    }

    private func cleanupOutputGroups(
        targetFiles: [String: SyncFile],
        filter: FileFilter,
        cutoff: Date
    ) -> [[SyncFile]] {
        let eligiblePrimaries = targetFiles.values.filter {
            filter.includesFileType(path: $0.relativePath)
        }
        let rawPrimariesBySidecar = Dictionary(grouping: eligiblePrimaries.filter {
            MetadataWriter.usesXMPSidecar(for: $0.relativePath)
        }) {
            MetadataWriter.sidecarRelativePath(for: $0.relativePath)
        }
        let unambiguousCompanionPaths = Set(rawPrimariesBySidecar.compactMap { path, primaries in
            primaries.count == 1 && targetFiles[path] != nil ? path : nil
        })
        let ambiguousRawPaths = Set(rawPrimariesBySidecar.values.compactMap { primaries -> [String]? in
            guard primaries.count > 1,
                  targetFiles[MetadataWriter.sidecarRelativePath(for: primaries[0].relativePath)] != nil else {
                return nil
            }
            return primaries.map(\.relativePath)
        }.flatMap { $0 })

        return eligiblePrimaries
            .filter { !unambiguousCompanionPaths.contains($0.relativePath) }
            .filter { !ambiguousRawPaths.contains($0.relativePath) }
            .compactMap { primary -> [SyncFile]? in
                var group = [primary]
                if MetadataWriter.usesXMPSidecar(for: primary.relativePath) {
                    let sidecarPath = MetadataWriter.sidecarRelativePath(for: primary.relativePath)
                    if unambiguousCompanionPaths.contains(sidecarPath),
                       let sidecar = targetFiles[sidecarPath] {
                        group.append(sidecar)
                    }
                }
                return group.allSatisfy { $0.modifiedAt < cutoff } ? group : nil
            }
            .sorted { first, second in
                let firstDate = first.map(\.modifiedAt).max() ?? .distantFuture
                let secondDate = second.map(\.modifiedAt).max() ?? .distantFuture
                return firstDate < secondDate
            }
    }

    private func supportsEarlyDelivery(job: SyncJob, source: any EndpointSession) -> Bool {
        guard !job.movesProcessedFiles,
              !(job.metadataAutoDraft?.rendersEditedCopies == true),
              !Self.usesVoiceMemos(job.metadataAutomation),
              source.supportsCompletedDirectoryListings else { return false }
        switch job.direction {
        case .leftToRight:
            return job.left.kind.isRemote && job.right.kind == .local
        case .rightToLeft:
            return job.right.kind.isRemote && job.left.kind == .local
        case .bidirectional:
            return false
        }
    }

    private func publishEarlyFiles(
        _ listing: CompletedDirectoryListing,
        from source: any EndpointSession,
        sourceEndpoint: Endpoint,
        to destination: any EndpointSession,
        destinationFiles: [String: SyncFile],
        job: SyncJob,
        knownPhotographers: [PhotographerProfile] = [],
        runID: UUID,
        state: EarlyTransferState
    ) async throws {
        var directoryFiles: [String: SyncFile] = [:]
        for entry in listing.entries {
            guard let file = entry.file else { continue }
            guard directoryFiles.updateValue(file, forKey: file.relativePath) == nil else {
                throw AppError.transferFailed(
                    "The server returned a duplicate directory entry: \(file.relativePath)."
                )
            }
        }
        let authoritativePaths = Set(listing.entries.compactMap { entry in
            entry.file != nil && entry.hasAuthoritativeTimestamp ? entry.relativePath : nil
        })
        let requiresAuthoritativeTimestamp = sourceEndpoint.kind == .ftp || sourceEndpoint.kind == .ftps
            ? job.filter.recentHours != nil
                || (job.metadataAutomation?.isEnabled == true
                    && job.metadataAutomation?.timestampPolicy == .sourceModification)
            : false
        let editedSiblingIndex = job.filter.skipsOriginalsWithAFTPEditedSibling
            ? AFTPEditedSiblingIndex(sourcePaths: directoryFiles.values.map(\.filterPath))
            : nil
        let eligible = directoryFiles.values.filter { file in
            job.filter.includes(path: file.filterPath, modifiedAt: file.modifiedAt)
                && !(editedSiblingIndex?.hasEditedSibling(for: file.filterPath) ?? false)
                && (!requiresAuthoritativeTimestamp || authoritativePaths.contains(file.relativePath))
        }
        let handledSourceSidecars = Set(eligible.compactMap { file -> String? in
            guard MetadataWriter.usesXMPSidecar(for: file.relativePath) else { return nil }
            let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
            return directoryFiles[sidecarPath] == nil ? nil : sidecarPath
        })
        let candidates = eligible
            .filter { !handledSourceSidecars.contains($0.relativePath) }
            .sorted { $0.modifiedAt > $1.modifiedAt }

        try validateGeneratedSidecarOutputPaths(
            candidates: candidates,
            sourceFiles: directoryFiles,
            automation: job.metadataAutomation,
            geocoding: job.metadataGeocoding,
            faceRecognition: job.metadataFaceRecognition,
            autoDraft: job.metadataAutoDraft,
            knownPhotographers: knownPhotographers,
            enforceLocalPathRules: true,
            occupiedDestinationPaths: Set(destinationFiles.keys)
        )

        let absentCandidates = candidates.filter { file in
            potentialOutputPaths(
                for: file,
                sourceFiles: directoryFiles,
                automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                faceRecognition: job.metadataFaceRecognition,
                autoDraft: job.metadataAutoDraft,
                knownPhotographers: knownPhotographers
            ).allSatisfy { destinationFiles[$0] == nil }
        }
        let claimed = await state.claim(absentCandidates)
        for file in claimed {
            let processingDate = await state.processingDate(for: file.relativePath, proposed: now())
            let matchedPhotographer = job.matchingPhotographer(
                for: file.relativePath,
                knownPhotographers: knownPhotographers
            )
            do {
                try Task.checkCancellation()
                let outcome = try await transfer(
                    file,
                    from: source,
                    to: destination,
                    existingDestinationFiles: [:],
                    processedDestination: nil,
                    occupiedProcessedPaths: [],
                    existingProcessedFiles: [:],
                    preserveDate: job.preserveModificationDates,
                    verifySize: job.verifyFileSizes,
                    metadataAutomation: job.metadataAutomation,
                    metadataGeocoding: job.metadataGeocoding,
                    metadataFaceRecognition: job.metadataFaceRecognition,
                    metadataAutoDraft: job.metadataAutoDraft,
                    matchedPhotographer: matchedPhotographer,
                    processingDate: processingDate,
                    processingTimeZone: try job.metadataOperationTimeZone,
                    sortProcessedFilesByPhotographer: false,
                    sourceSidecar: MetadataWriter.usesXMPSidecar(for: file.relativePath)
                        ? directoryFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)]
                        : nil,
                    voiceMemoSourceFiles: directoryFiles,
                    sourceRole: job.direction == .leftToRight ? .left : .right,
                    sourceKind: sourceEndpoint.kind,
                    destinationRole: job.direction == .leftToRight ? .right : .left,
                    destinationKind: .local,
                    jobID: job.id,
                    runID: runID,
                    publishOnlyIfAbsent: true
                )
                try await recordPublishedLocalDownloads(outcome, job: job)
                await state.record(
                    file, outcome: outcome,
                    sourceSidecar: MetadataWriter.usesXMPSidecar(for: file.relativePath)
                        ? directoryFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)] : nil,
                    trackSourceSignature: job.usesDownloadModificationTime
                        || MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: job.metadataGeocoding)
                        || MetadataProcessingServices.autoDraftApplies(
                            to: file.relativePath,
                            settings: job.metadataAutoDraft,
                            matchedPhotographer: matchedPhotographer
                        )
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as UnavailableSourceFile {
                await state.recordUnavailable(file, failure: failure)
            } catch let failure as ChangingSourceFile {
                await state.recordChanging(file, failure: failure)
            } catch let failure as RetryableSourceFile {
                await state.recordDeferred(file, failure: failure)
            } catch {
                let partialResult = (await state.snapshot()).result
                throw SyncRunFailure(error, partialResult: partialResult)
            }
        }
    }

    private func potentialOutputPaths(
        for file: SyncFile,
        sourceFiles: [String: SyncFile],
        automation: MetadataAutomation?,
        geocoding: MetadataGeocodingSettings? = nil,
        faceRecognition: MetadataFaceRecognitionSettings? = nil,
        autoDraft: MetadataAutoDraftSettings? = nil,
        knownPhotographers: [PhotographerProfile] = []
    ) -> [String] {
        var paths = [file.relativePath]
        guard MetadataWriter.usesXMPSidecar(for: file.relativePath) else { return paths }
        let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
        if sourceFiles[sidecarPath] != nil || mayGenerateSidecar(
            file, automation: automation, geocoding: geocoding,
            faceRecognition: faceRecognition, autoDraft: autoDraft,
            knownPhotographers: knownPhotographers
        ) {
            paths.append(sidecarPath)
        }
        return paths
    }

    private func transferNewer(
        from source: any EndpointSession,
        sourceEndpoint: Endpoint,
        files sourceFiles: [String: SyncFile],
        to destination: any EndpointSession,
        files destinationFiles: [String: SyncFile],
        processedDestination: (any EndpointSession)?,
        processedFiles: [String: SyncFile],
        autoEditedDestination: (any EndpointSession)? = nil,
        autoEditedFiles: [String: SyncFile] = [:],
        job: SyncJob,
        knownPhotographers: [PhotographerProfile] = [],
        runID: UUID,
        earlySnapshot: EarlyTransferSnapshot = .empty
    ) async throws -> (transferred: Int, processed: Int, renderedAutoEdited: Int, updatedAutoEditedFiles: [String: SyncFile], metadataReport: MetadataRunReport, pendingSourceFiles: [String]) {
        let memoIndex = Self.usesVoiceMemos(job.metadataAutomation) ? VoiceMemoCompanion.index(sourceFiles) : [:]
        let editedSiblingIndex = job.filter.skipsOriginalsWithAFTPEditedSibling
            ? AFTPEditedSiblingIndex(sourcePaths: sourceFiles.values.map(\.filterPath))
            : nil
        let memoReceipts = memoIndex.isEmpty ? [] : VoiceMemoCompanion.receipts(in: sourceFiles)
        let savedSignatures = try await sourceSignatureRepository.signatures(
            jobID: job.id,
            sourceEndpoint: sourceEndpoint,
            relativePaths: Array(sourceFiles.keys) + memoReceipts.map(\.relativePath)
        )
        let effectiveDestinationFiles = destinationFiles.merging(earlySnapshot.destinationFiles) {
            _, earlyFile in earlyFile
        }
        var preliminaryCandidates: [SyncFile] = []
        var ownedRewrittenSidecars: Set<String> = []
        var unavailableFiles = earlySnapshot.unavailableFiles
        var deferredFiles = earlySnapshot.deferredFiles
        var changingFiles = earlySnapshot.changingFiles
        let earlyChangingPaths = Set(changingFiles.keys.flatMap { path in
            sourceFiles[path].map { potentialOutputPaths(
                for: $0, sourceFiles: sourceFiles,
                automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                faceRecognition: job.metadataFaceRecognition,
                autoDraft: job.metadataAutoDraft,
                knownPhotographers: knownPhotographers
            ) } ?? [path]
        })
        var deferredComparisons: Set<String> = []
        for path in deferredFiles.keys where sourceFiles[path] == nil {
            unavailableFiles[path] = path
        }
        let addsUploadSyncKeyword = job.supportsUploadNaming && job.uploadNaming?.addsSyncKeyword == true
        for file in sourceFiles.values {
            guard unavailableFiles[file.relativePath] == nil, !earlyChangingPaths.contains(file.relativePath) else { continue }
            guard job.filter.includes(path: file.filterPath, modifiedAt: file.modifiedAt) else { continue }
            if let editedSiblingIndex, editedSiblingIndex.hasEditedSibling(for: file.filterPath) {
                continue
            }
            if let earlySignature = earlySnapshot.signatures[file.relativePath],
               earlySignature.matches(file, timestampTolerance: tolerance) {
                continue
            }
            let matchedPhotographer = job.matchingPhotographer(
                for: file.relativePath,
                knownPhotographers: knownPhotographers
            )
            let willRewriteMetadata = (job.metadataAutomation?
                .matchesPhotographer(relativePath: file.relativePath) == true
                || MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: job.metadataGeocoding)
                || ((job.metadataAutoDraft?.writesXMP == true) && MetadataProcessingServices.autoDraftApplies(
                    to: file.relativePath,
                    settings: job.metadataAutoDraft,
                    matchedPhotographer: matchedPhotographer
                ))
                || (addsUploadSyncKeyword && MetadataWriter.supportsKeywordAppending(for: file.relativePath)))
                && !MetadataWriter.usesXMPSidecar(for: file.relativePath)
            let destinationFile = effectiveDestinationFiles[file.relativePath]
            let sourceSidecar = MetadataWriter.usesXMPSidecar(for: file.relativePath)
                ? sourceFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)] : nil
            let destinationSidecar = sourceSidecar.flatMap { effectiveDestinationFiles[$0.relativePath] }
            let mayRewriteSidecar = mayGenerateSidecar(
                file, automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                faceRecognition: job.metadataFaceRecognition,
                autoDraft: job.metadataAutoDraft,
                knownPhotographers: knownPhotographers,
                addsUploadSyncKeyword: addsUploadSyncKeyword
            )
            if mayRewriteSidecar, let sourceSidecar {
                ownedRewrittenSidecars.insert(sourceSidecar.relativePath)
            }
            var destinationNeedsTransfer = needsTransfer(
                file,
                destinationFile,
                verifySize: job.verifyFileSizes,
                metadataMayRewriteDestination: willRewriteMetadata,
                savedSourceSignature: savedSignatures[file.relativePath],
                compareSourceSignature: file.tracksRepeatedDownload || job.usesDownloadModificationTime
            )
            if !destinationNeedsTransfer, let sourceSidecar {
                if (mayRewriteSidecar || job.usesDownloadModificationTime), destinationSidecar != nil {
                    // Rewritten XMP and download-time copies can differ in size or date.
                    // Compare the source receipt, including one bootstrap for older jobs.
                    destinationNeedsTransfer = savedSignatures[sourceSidecar.relativePath]
                        .map { !$0.matches(sourceSidecar, timestampTolerance: job.usesDownloadModificationTime ? 0 : tolerance) } ?? true
                } else {
                    destinationNeedsTransfer = needsTransfer(sourceSidecar, destinationSidecar, verifySize: job.verifyFileSizes)
                }
            }
            if !destinationNeedsTransfer, Self.usesVoiceMemos(job.metadataAutomation),
               job.metadataAutomation?.matchesPhotographer(relativePath: file.relativePath) == true,
               let memo = try? VoiceMemoCompanion.file(for: file, index: memoIndex) {
                let receipt = VoiceMemoCompanion.receipt(image: file, memo: memo)
                destinationNeedsTransfer = !(savedSignatures[receipt.relativePath]?.matches(receipt, timestampTolerance: 0) ?? false)
            }
            if !destinationNeedsTransfer,
               job.verifiesMatchingFileContents,
               !willRewriteMetadata,
               let destinationFile,
               hasMatchingSizeAndTimestamp(file, destinationFile) {
                if deferredFiles[file.relativePath] != nil {
                    if sourceSidecar == nil { deferredComparisons.insert(file.relativePath) }
                    destinationNeedsTransfer = true
                } else {
                    do {
                        destinationNeedsTransfer = !(try await contentsMatch(
                            file,
                            in: source,
                            destinationFile,
                            in: destination
                        ))
                    } catch let failure as UnavailableSourceFile {
                        unavailableFiles[file.relativePath] = failure.failure.relativePath
                        continue
                    } catch let failure as ChangingSourceFile {
                        changingFiles[file.relativePath] = failure.relativePath
                        continue
                    } catch let failure as RetryableSourceFile {
                        deferredFiles[file.relativePath] = failure.failure
                        if sourceSidecar == nil { deferredComparisons.insert(file.relativePath) }
                        destinationNeedsTransfer = true
                    }
                }
            }
            if !destinationNeedsTransfer, job.verifiesMatchingFileContents, !mayRewriteSidecar,
               let sourceSidecar, let destinationSidecar,
               hasMatchingSizeAndTimestamp(sourceSidecar, destinationSidecar) {
                do {
                    destinationNeedsTransfer = !(try await contentsMatch(sourceSidecar, in: source, destinationSidecar, in: destination))
                } catch let failure as UnavailableSourceFile {
                    unavailableFiles[file.relativePath] = failure.failure.relativePath
                    continue
                } catch let failure as ChangingSourceFile {
                    changingFiles[file.relativePath] = failure.relativePath
                    continue
                } catch let failure as RetryableSourceFile {
                    // Retry the whole pair even if the unchanged RAW matches.
                    deferredFiles[file.relativePath] = failure.failure
                    destinationNeedsTransfer = true
                }
            }
            if destinationNeedsTransfer
                || (processedDestination != nil && shouldAttemptProcessedMove(
                    file, automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                    faceRecognition: job.metadataFaceRecognition,
                    autoDraft: job.metadataAutoDraft,
                    knownPhotographers: knownPhotographers,
                    savedSignature: savedSignatures[file.relativePath]
                )) {
                preliminaryCandidates.append(file)
            }
        }
        let handledSourceSidecars = ownedRewrittenSidecars.union(preliminaryCandidates.compactMap { file -> String? in
            guard MetadataWriter.usesXMPSidecar(for: file.relativePath) else { return nil }
            let sidecarPath = MetadataWriter.sidecarRelativePath(for: file.relativePath)
            return sourceFiles[sidecarPath] == nil ? nil : sidecarPath
        })
        let changingPaths = Set(changingFiles.keys.flatMap { path in
            sourceFiles[path].map { potentialOutputPaths(
                for: $0, sourceFiles: sourceFiles,
                automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                faceRecognition: job.metadataFaceRecognition,
                autoDraft: job.metadataAutoDraft,
                knownPhotographers: knownPhotographers
            ) } ?? [path]
        })
        let candidates = preliminaryCandidates
            .filter { !handledSourceSidecars.contains($0.relativePath) && !changingPaths.contains($0.relativePath) }
            .sorted { $0.modifiedAt > $1.modifiedAt }
        try validateGeneratedSidecarOutputPaths(
            candidates: candidates,
            sourceFiles: sourceFiles,
            automation: job.metadataAutomation,
            geocoding: job.metadataGeocoding,
            faceRecognition: job.metadataFaceRecognition,
            autoDraft: job.metadataAutoDraft,
            knownPhotographers: knownPhotographers,
            enforceLocalPathRules: job.destinationEndpoint?.kind == .local,
            occupiedDestinationPaths: Set(effectiveDestinationFiles.keys)
        )
        let changedEarlyPaths = Set(candidates.compactMap { file in
            earlySnapshot.signatures[file.relativePath] == nil ? nil : file.relativePath
        })
        var transferred = earlySnapshot.result.transferred
        var processed = earlySnapshot.result.processed
        var renderedAutoEdited = earlySnapshot.result.renderedAutoEdited
        var occupiedProcessedPaths = Set(processedFiles.keys)
        var currentAutoEditedFiles = autoEditedFiles
        let allBatchPhotoPaths = Array(
            Set(sourceFiles.keys)
                .union(effectiveDestinationFiles.keys)
                .union(candidates.map(\.relativePath))
        )
        var metadataReport = MetadataRunReport(entries: earlySnapshot.result.metadataReport.entries.filter {
            !changedEarlyPaths.contains($0.relativePath)
        })
        var pendingSourceSignatures = earlySnapshot.sourceSignaturesToPersist.filter {
            !changedEarlyPaths.contains($0.relativePath)
        }
        // Early-download and comparison failures have already used their first
        // attempt. Put their single retry behind every unattempted candidate.
        var queue = candidates.filter { deferredFiles[$0.relativePath] == nil }.map { (file: $0, isRetry: false) }
            + candidates.filter { deferredFiles[$0.relativePath] != nil }.map { (file: $0, isRetry: true) }
        var processingDates = earlySnapshot.processingDates.filter { !changedEarlyPaths.contains($0.key) }
        var queueIndex = 0
        var exhaustedFiles: [String: String] = [:]
        while queueIndex < queue.count {
            let (file, isRetry) = queue[queueIndex]
            let processingDate = processingDates[file.relativePath] ?? now()
            processingDates[file.relativePath] = processingDate
            queueIndex += 1
            do {
                try Task.checkCancellation()
            } catch is CancellationError {
                try? await sourceSignatureRepository.record(
                    pendingSourceSignatures,
                    jobID: job.id,
                    sourceEndpoint: sourceEndpoint
                )
                throw CancellationError()
            }
            let outcome: TransferMetadataOutcome
            var deferredFailureDescription: String?
            var deferredRequiresRecovery = false
            do {
                if isRetry {
                    await source.close()
                    try Task.checkCancellation()
                }
                if deferredComparisons.contains(file.relativePath),
                   let destinationFile = effectiveDestinationFiles[file.relativePath],
                   try await contentsMatch(file, in: source, destinationFile, in: destination),
                   !(processedDestination != nil && shouldAttemptProcessedMove(
                       file, automation: job.metadataAutomation, geocoding: job.metadataGeocoding,
                       faceRecognition: job.metadataFaceRecognition,
                       autoDraft: job.metadataAutoDraft,
                       knownPhotographers: knownPhotographers,
                       savedSignature: savedSignatures[file.relativePath]
                   )) {
                    continue
                }
                let matchedPhotographer = job.matchingPhotographer(
                    for: file.relativePath,
                    knownPhotographers: knownPhotographers
                )
                let renderedRelativePath = autoEditedDestination != nil
                    ? AutoDevelopImageRenderer.renderedRelativePath(
                        for: file.relativePath,
                        allCandidatePaths: allBatchPhotoPaths,
                        settings: job.metadataAutoDraft
                    )
                    : nil
                outcome = try await transfer(
                    file,
                    from: source,
                    to: destination,
                    existingDestinationFiles: effectiveDestinationFiles,
                    processedDestination: processedDestination,
                    occupiedProcessedPaths: occupiedProcessedPaths,
                    existingProcessedFiles: processedFiles,
                    autoEditedDestination: autoEditedDestination,
                    existingAutoEditedFiles: currentAutoEditedFiles,
                    renderedRelativePath: renderedRelativePath,
                    preserveDate: job.preserveModificationDates,
                    verifySize: job.verifyFileSizes,
                    metadataAutomation: job.metadataAutomation,
                    metadataGeocoding: job.metadataGeocoding,
                    metadataFaceRecognition: job.metadataFaceRecognition,
                    metadataAutoDraft: job.metadataAutoDraft,
                    matchedPhotographer: matchedPhotographer,
                    addsUploadSyncKeyword: addsUploadSyncKeyword,
                    processingDate: processingDate,
                    processingTimeZone: try job.metadataOperationTimeZone,
                    sortProcessedFilesByPhotographer: job.sortsProcessedFilesByPhotographer,
                    sourceSidecar: MetadataWriter.usesXMPSidecar(for: file.relativePath)
                        ? sourceFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)]
                        : nil,
                    voiceMemoSourceFiles: sourceFiles,
                    sourceRole: job.direction == .leftToRight ? .left : .right,
                    sourceKind: sourceEndpoint.kind,
                    destinationRole: job.direction == .leftToRight ? .right : .left,
                    destinationKind: job.destinationEndpoint?.kind,
                    jobID: job.id,
                    runID: runID
                )
            } catch is CancellationError {
                try? await sourceSignatureRepository.record(
                    pendingSourceSignatures,
                    jobID: job.id,
                    sourceEndpoint: sourceEndpoint
                )
                throw CancellationError()
            } catch let failure as UnavailableSourceFile {
                unavailableFiles[file.relativePath] = failure.failure.relativePath
                continue
            } catch let failure as ChangingSourceFile {
                changingFiles[file.relativePath] = failure.relativePath
                continue
            } catch let failure as RetryableSourceFile {
                if isRetry {
                    exhaustedFiles[file.relativePath] = failure.localizedDescription
                } else {
                    queue.append((file: file, isRetry: true))
                }
                continue
            } catch let failure as TransferStepFailure {
                outcome = failure.outcome
                deferredFailureDescription = failure.failureDescription
                deferredRequiresRecovery = failure.requiresRecovery
            } catch {
                let transferError = error
                do {
                    try await sourceSignatureRepository.record(
                        pendingSourceSignatures,
                        jobID: job.id,
                        sourceEndpoint: sourceEndpoint
                    )
                } catch {
                    throw SyncRunFailure(
                        failureDescription: transferError.localizedDescription
                            + " Source signature persistence also failed: \(error.localizedDescription)",
                        partialResult: SyncResult(
                            transferred: transferred,
                            deleted: 0,
                            processed: processed,
                            metadataReport: metadataReport,
                            pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                        ),
                        requiresRecovery: AppError.requiresRecovery(transferError)
                    )
                }
                throw SyncRunFailure(
                    transferError,
                    partialResult: SyncResult(
                        transferred: transferred,
                        deleted: 0,
                        processed: processed,
                        metadataReport: metadataReport,
                        pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                    )
                )
            }
            try await recordPublishedLocalDownloads(outcome, job: job)
            if let auditEntry = outcome.auditEntry {
                metadataReport.append(auditEntry)
            }
            if outcome.movedToProcessed { processed += 1 }
            occupiedProcessedPaths.formUnion(outcome.publishedProcessedPaths)
            if let rendered = outcome.publishedAutoEditedFile {
                currentAutoEditedFiles[rendered.relativePath] = rendered
                renderedAutoEdited += 1
            }
            if earlySnapshot.signatures[file.relativePath] == nil {
                transferred += 1
            }
            let matchedPhotographer = job.matchingPhotographer(
                for: file.relativePath,
                knownPhotographers: knownPhotographers
            )
            let independentProcessing = MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: job.metadataGeocoding)
                || MetadataProcessingServices.autoDraftApplies(
                    to: file.relativePath,
                    settings: job.metadataAutoDraft,
                    matchedPhotographer: matchedPhotographer
                )
            let uploadKeywordApplied = addsUploadSyncKeyword && MetadataWriter.supportsKeywordAppending(for: file.relativePath)
            if !(independentProcessing && deferredFailureDescription != nil),
               independentProcessing || uploadKeywordApplied || outcome.embeddedMetadataApplied || file.tracksRepeatedDownload || job.usesDownloadModificationTime {
                pendingSourceSignatures.append(file)
            }
            if !(independentProcessing && deferredFailureDescription != nil),
               MetadataWriter.usesXMPSidecar(for: file.relativePath),
               let sidecar = sourceFiles[MetadataWriter.sidecarRelativePath(for: file.relativePath)] {
                pendingSourceSignatures.append(sidecar)
            }
            if outcome.auditEntry?.status != .failed,
               outcome.auditEntry?.processingEvidence?.resolutionComplete != false,
               let memo = try? VoiceMemoCompanion.file(for: file, index: memoIndex) {
                pendingSourceSignatures.append(VoiceMemoCompanion.receipt(image: file, memo: memo))
            }
            if let deferredFailureDescription {
                do {
                    try await sourceSignatureRepository.record(
                        pendingSourceSignatures,
                        jobID: job.id,
                        sourceEndpoint: sourceEndpoint
                    )
                } catch {
                    throw SyncRunFailure(
                        failureDescription: deferredFailureDescription
                            + " Source signature persistence also failed: \(error.localizedDescription)",
                        partialResult: SyncResult(
                            transferred: transferred,
                            deleted: 0,
                            processed: processed,
                            metadataReport: metadataReport,
                            pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                        ),
                        requiresRecovery: deferredRequiresRecovery
                    )
                }
                throw SyncRunFailure(
                    failureDescription: deferredFailureDescription,
                    partialResult: SyncResult(
                        transferred: transferred,
                        deleted: 0,
                        processed: processed,
                        metadataReport: metadataReport,
                        pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                    ),
                    requiresRecovery: deferredRequiresRecovery
                )
            }
        }
        do {
            try await sourceSignatureRepository.record(
                pendingSourceSignatures,
                jobID: job.id,
                sourceEndpoint: sourceEndpoint
            )
        } catch {
            throw SyncRunFailure(
                error,
                partialResult: SyncResult(
                    transferred: transferred,
                    deleted: 0,
                    processed: processed,
                    metadataReport: metadataReport,
                    pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                )
            )
        }
        if !unavailableFiles.isEmpty || !exhaustedFiles.isEmpty {
            var details = ["Continued with the remaining files."]
            if !unavailableFiles.isEmpty {
                let paths = Set(unavailableFiles.values).sorted()
                details.append("\(paths.count) FTP source file(s) were no longer listed after a failed download and may have been removed by server cleanup: \(paths.joined(separator: ", ")).")
            }
            if !exhaustedFiles.isEmpty {
                details.append("\(exhaustedFiles.count) FTP source file(s) still failed after retrying at the end of the queue: "
                    + exhaustedFiles.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
            }
            throw SyncRunFailure(
                failureDescription: details.joined(separator: " "),
                partialResult: SyncResult(
                    transferred: transferred,
                    deleted: 0,
                    processed: processed,
                    renderedAutoEdited: renderedAutoEdited,
                    metadataReport: metadataReport,
                    pendingSourceFiles: Array(Set(changingFiles.values)).sorted()
                ),
                completedWithSourceFailures: true
            )
        }
        return (transferred, processed, renderedAutoEdited, currentAutoEditedFiles, metadataReport, Array(Set(changingFiles.values)).sorted())
    }

    private func recordPublishedLocalDownloads(
        _ outcome: TransferMetadataOutcome,
        job: SyncJob
    ) async throws {
        guard let destinationEndpoint = job.destinationEndpoint,
              destinationEndpoint.kind == .local else { return }
        try await downloadManifestRepository.record(
            relativePaths: outcome.publishedDestinationFiles.keys,
            jobID: job.id,
            destinationEndpoint: destinationEndpoint
        )
    }

    private func transferBothWays(
        left: any EndpointSession,
        leftFiles: [String: SyncFile],
        right: any EndpointSession,
        rightFiles: [String: SyncFile],
        job: SyncJob,
        runID: UUID
    ) async throws -> (transferred: Int, conflicts: [String], pendingSourceFiles: [String]) {
        let paths = Set(leftFiles.keys).union(rightFiles.keys)
        var actions: [(
            file: SyncFile,
            source: any EndpointSession,
            destination: any EndpointSession,
            sourceRole: SyncLogEndpointRole,
            sourceKind: EndpointKind,
            destinationRole: SyncLogEndpointRole,
            destinationKind: EndpointKind
        )] = []
        var conflicts: [String] = []
        var changingFiles: [String] = []
        for path in paths {
            let leftFile = leftFiles[path]
            let rightFile = rightFiles[path]
            switch (leftFile, rightFile) {
            case let (file?, nil) where job.filter.includes(path: path, modifiedAt: file.modifiedAt):
                actions.append((file, left, right, .left, job.left.kind, .right, job.right.kind))
            case let (nil, file?) where job.filter.includes(path: path, modifiedAt: file.modifiedAt):
                actions.append((file, right, left, .right, job.right.kind, .left, job.left.kind))
            case let (leftFile?, rightFile?):
                guard job.filter.includes(path: path, modifiedAt: max(leftFile.modifiedAt, rightFile.modifiedAt)) else { continue }
                if leftFile.modifiedAt > rightFile.modifiedAt.addingTimeInterval(tolerance) {
                    actions.append((leftFile, left, right, .left, job.left.kind, .right, job.right.kind))
                } else if rightFile.modifiedAt > leftFile.modifiedAt.addingTimeInterval(tolerance) {
                    actions.append((rightFile, right, left, .right, job.right.kind, .left, job.left.kind))
                } else if job.verifyFileSizes, leftFile.size != rightFile.size {
                    // Equal timestamps with different sizes are ambiguous. Keep both by refusing to overwrite.
                    conflicts.append(path)
                    continue
                } else if job.verifiesMatchingFileContents, hasMatchingSizeAndTimestamp(leftFile, rightFile) {
                    do {
                        if !(try await contentsMatch(leftFile, in: left, rightFile, in: right, secondIsSource: true)) {
                            conflicts.append(path)
                        }
                    } catch let failure as ChangingSourceFile {
                        changingFiles.append(failure.relativePath)
                    }
                    continue
                }
            default:
                continue
            }
        }
        actions.sort { $0.file.modifiedAt > $1.file.modifiedAt }
        var transferred = 0
        for action in actions {
            try Task.checkCancellation()
            do {
                _ = try await transfer(
                    action.file,
                    from: action.source,
                    to: action.destination,
                    existingDestinationFiles: [:],
                    processedDestination: nil,
                    occupiedProcessedPaths: [],
                    existingProcessedFiles: [:],
                    preserveDate: job.preserveModificationDates,
                    verifySize: job.verifyFileSizes,
                    metadataAutomation: nil,
                    sortProcessedFilesByPhotographer: false,
                    sourceSidecar: nil,
                    sourceRole: action.sourceRole,
                    sourceKind: action.sourceKind,
                    destinationRole: action.destinationRole,
                    destinationKind: action.destinationKind,
                    jobID: job.id,
                    runID: runID
                )
                transferred += 1
            } catch let failure as ChangingSourceFile {
                changingFiles.append(failure.relativePath)
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw SyncRunFailure(
                    error,
                    partialResult: SyncResult(
                        transferred: transferred,
                        deleted: 0,
                        conflicts: conflicts.sorted(),
                        pendingSourceFiles: Array(Set(changingFiles)).sorted()
                    )
                )
            }
        }
        return (transferred, conflicts.sorted(), Array(Set(changingFiles)).sorted())
    }

    private func needsTransfer(
        _ source: SyncFile,
        _ destination: SyncFile?,
        verifySize: Bool,
        metadataMayRewriteDestination: Bool = false,
        savedSourceSignature: SourceFileSignature? = nil,
        compareSourceSignature: Bool = false
    ) -> Bool {
        guard let destination else { return true }
        if compareSourceSignature {
            // Successful source receipts distinguish newer resends even when the
            // local copy uses arrival time or metadata rewrites its size.
            return savedSourceSignature.map { !$0.matches(source, timestampTolerance: 0) } ?? true
        }
        if source.modifiedAt > destination.modifiedAt.addingTimeInterval(tolerance) { return true }
        guard verifySize else { return false }
        if metadataMayRewriteDestination, let savedSourceSignature {
            // The persisted source signature remains authoritative when the job
            // does not preserve dates and the destination therefore looks newer.
            return !savedSourceSignature.matches(source, timestampTolerance: tolerance)
        }
        guard source.modifiedAt >= destination.modifiedAt.addingTimeInterval(-tolerance) else { return false }
        guard metadataMayRewriteDestination else { return source.size != destination.size }
        // Existing jobs have no saved signatures yet. A single safe bootstrap
        // transfer records the original source size before future comparisons.
        return source.size != destination.size
    }

    private func hasMatchingSizeAndTimestamp(_ first: SyncFile, _ second: SyncFile) -> Bool {
        first.size == second.size
            && abs(first.modifiedAt.timeIntervalSince(second.modifiedAt)) <= tolerance
    }

    private func downloadSource(_ file: SyncFile, from source: any EndpointSession, to url: URL, verifySize: Bool) async throws {
        do {
            try await source.exportFile(file, to: url, maximumSize: verifySize ? file.size : nil)
            if verifySize {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                if let actual = (attributes[.size] as? NSNumber)?.int64Value, actual != file.size {
                    throw DownloadSizeMismatch(expectedBytes: file.size, actualBytes: actual)
                }
            }
        } catch is DownloadSizeMismatch {
            throw ChangingSourceFile(relativePath: file.filterPath)
        }
    }

    private func contentsMatch(
        _ first: SyncFile,
        in firstSession: any EndpointSession,
        _ second: SyncFile,
        in secondSession: any EndpointSession,
        secondIsSource: Bool = false
    ) async throws -> Bool {
        let firstURL = try makeTemporaryURL(for: first)
        let secondURL = try makeTemporaryURL(for: second)
        defer { try? FileManager.default.removeItem(at: firstURL) }
        defer { try? FileManager.default.removeItem(at: secondURL) }

        do {
            try Task.checkCancellation()
            do {
                try await downloadSource(first, from: firstSession, to: firstURL, verifySize: true)
            } catch let failure as FTPFileNoLongerListed {
                throw UnavailableSourceFile(failure: failure)
            } catch let failure as FTPDownloadFailure {
                throw RetryableSourceFile(failure: failure)
            }
            let firstDigest = try contentDigest(at: firstURL)
            try? FileManager.default.removeItem(at: firstURL)
            try Task.checkCancellation()
            if secondIsSource { try await downloadSource(second, from: secondSession, to: secondURL, verifySize: true) }
            else { try await secondSession.exportFile(second, to: secondURL, maximumSize: second.size) }
            let secondDigest = try contentDigest(at: secondURL)
            return firstDigest == secondDigest
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as UnavailableSourceFile {
            throw failure
        } catch let failure as ChangingSourceFile {
            throw failure
        } catch let failure as RetryableSourceFile {
            throw failure
        } catch {
            throw AppError.transferFailed(
                "Content verification failed for \(first.relativePath): \(error.localizedDescription)"
            )
        }
    }

    private func contentDigest(at url: URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize()
    }

    private func makeProcessingFingerprint(
        sourceFile: SyncFile,
        sourceSidecar: SyncFile?,
        assignment: MetadataAssignment?,
        geocoding: MetadataGeocodingSettings?,
        faceRecognition: MetadataFaceRecognitionSettings?,
        autoDraft: MetadataAutoDraftSettings? = nil,
        timestampPolicy: MetadataTimestampPolicy,
        processingTimeZone: TimeZone,
        processing: MetadataProcessingResult,
        primaryURL: URL,
        relativePath: String,
        sidecarURL: URL?
    ) throws -> MetadataProcessingFingerprint? {
        guard processing.resolutionComplete else { return nil }
        var dependencies = ["metadata-writer": MetadataWriter.dependencyRevision]
        if let identity = processing.geocodingProviderIdentity {
            dependencies["geocoder-provider"] = identity.provider
            dependencies["geocoder-version"] = identity.version
            dependencies["geocoder-dataset"] = identity.dataset
        }
        dependencies.merge(processing.recognitionDependencyRevisions) { _, newest in newest }
        dependencies.merge(processing.voiceMemoDependencyRevisions) { _, newest in newest }
        dependencies.merge(processing.autoDraftDependencyRevisions) { _, newest in newest }
        var outputs = [MetadataProcessingFingerprint.OutputArtifact(
            role: "primary",
            relativePath: relativePath,
            fileURL: primaryURL
        )]
        if let sidecarURL {
            outputs.append(.init(
                role: "sidecar",
                relativePath: MetadataWriter.sidecarRelativePath(for: relativePath),
                fileURL: sidecarURL
            ))
        }
        return try MetadataProcessingFingerprint(
            sourceFile: sourceFile,
            sourceSidecar: sourceSidecar,
            assignment: assignment,
            geocoding: geocoding,
            faceRecognition: faceRecognition,
            autoDraft: autoDraft,
            timestampPolicy: timestampPolicy,
            processingTimeZone: processingTimeZone,
            dependencyRevisions: dependencies,
            outputArtifacts: outputs
        )
    }

    private static func usesVoiceMemos(_ automation: MetadataAutomation?) -> Bool {
        guard let automation, automation.isEnabled else { return false }
        return automation.clips.contains { clip in
            (try? clip.fields.validatedDescription.requiredVariables.contains(.voiceMemoTranscript)) == true
                || (try? clip.fields.validatedHeadline.requiredVariables.contains(.voiceMemoTranscript)) == true
                || (try? clip.fields.validatedKeywords.requiredVariables.contains(.voiceMemoTranscript)) == true
        } || automation.photographers.contains {
            (try? $0.validatedCopyright.requiredVariables.contains(.voiceMemoTranscript)) == true
        }
    }

    private static func needsVoiceMemo(_ assignment: MetadataAssignment?, at url: URL, path: String) throws -> Bool {
        guard let assignment else { return false }
        let request = try MetadataProcessingRequest(assignment: assignment)
        guard request.requiredVariables(for: Set(MetadataWritableField.allCases)).contains(.voiceMemoTranscript) else { return false }
        let writable = try MetadataWriter.writableFields(at: url, relativePath: path, policy: request.existingFieldPolicy)
        return request.requiredVariables(for: writable).contains(.voiceMemoTranscript)
    }

    private func stageVoiceMemo(for imagePath: String, files: [String: SyncFile],
                                from session: any EndpointSession, to destination: URL) async throws -> URL? {
        let image = files[imagePath] ?? SyncFile(relativePath: imagePath, size: 0, modifiedAt: .distantPast)
        guard let memo = try VoiceMemoCompanion.file(for: image, in: files) else { return nil }
        try VoiceMemoCompanion.validateSize(memo.size)
        try await session.exportFile(memo, to: destination, maximumSize: memo.size)
        let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == Int(memo.size) else {
            throw VoiceMemoError.unavailable("The WAV changed during transfer. Retry after recording has finished.")
        }
        return destination
    }

    private func transfer(
        _ file: SyncFile,
        from source: any EndpointSession,
        to destination: any EndpointSession,
        existingDestinationFiles: [String: SyncFile],
        processedDestination: (any EndpointSession)?,
        occupiedProcessedPaths: Set<String>,
        existingProcessedFiles: [String: SyncFile],
        autoEditedDestination: (any EndpointSession)? = nil,
        existingAutoEditedFiles: [String: SyncFile] = [:],
        renderedRelativePath: String? = nil,
        preserveDate: Bool,
        verifySize: Bool,
        metadataAutomation: MetadataAutomation?,
        metadataGeocoding: MetadataGeocodingSettings? = nil,
        metadataFaceRecognition: MetadataFaceRecognitionSettings? = nil,
        metadataAutoDraft: MetadataAutoDraftSettings? = nil,
        matchedPhotographer: PhotographerProfile? = nil,
        addsUploadSyncKeyword: Bool = false,
        processingDate: Date = Date(),
        processingTimeZone: TimeZone? = nil,
        sortProcessedFilesByPhotographer: Bool,
        sourceSidecar: SyncFile?,
        voiceMemoSourceFiles: [String: SyncFile] = [:],
        sourceRole: SyncLogEndpointRole,
        sourceKind: EndpointKind,
        destinationRole: SyncLogEndpointRole,
        destinationKind: EndpointKind?,
        jobID: UUID,
        runID: UUID,
        publishOnlyIfAbsent: Bool = false
    ) async throws -> TransferMetadataOutcome {
        let temporaryURL = try makeTemporaryURL(for: file)
        let temporarySidecarURL = temporaryURL.deletingPathExtension().appendingPathExtension("xmp")
        let temporaryMemoURL = temporaryURL.deletingPathExtension().appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: temporaryMemoURL) }
        var metadataTemporaryURL: URL?
        var metadataTemporarySidecarURL: URL?
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        defer { try? FileManager.default.removeItem(at: temporarySidecarURL) }
        defer {
            if let metadataTemporaryURL { try? FileManager.default.removeItem(at: metadataTemporaryURL) }
            if let metadataTemporarySidecarURL { try? FileManager.default.removeItem(at: metadataTemporarySidecarURL) }
        }
        let sourceItemCount = sourceSidecar == nil ? 1 : 2
        eventLogger.record(SyncLogEvent(
            runID: runID,
            jobID: jobID,
            stage: .protocolOperation,
            operation: .sourceRead,
            outcome: .started,
            endpointRole: sourceRole,
            endpointKind: sourceKind,
            itemCount: sourceItemCount
        ))
        do {
            try await downloadSource(file, from: source, to: temporaryURL, verifySize: verifySize)
            if let sourceSidecar {
                try await downloadSource(sourceSidecar, from: source, to: temporarySidecarURL, verifySize: verifySize)
            }
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .sourceRead,
                outcome: .succeeded,
                endpointRole: sourceRole,
                endpointKind: sourceKind,
                itemCount: sourceItemCount
            ))
        } catch is CancellationError {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .sourceRead,
                outcome: .cancelled,
                endpointRole: sourceRole,
                endpointKind: sourceKind,
                itemCount: sourceItemCount
            ))
            throw CancellationError()
        } catch {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .protocolOperation,
                operation: .sourceRead,
                outcome: .failed,
                endpointRole: sourceRole,
                endpointKind: sourceKind,
                itemCount: sourceItemCount,
                failureCategory: SyncLogFailureCategory.classify(error)
            ))
            if let failure = error as? FTPFileNoLongerListed {
                throw UnavailableSourceFile(failure: failure)
            }
            if let failure = error as? FTPDownloadFailure {
                throw RetryableSourceFile(failure: failure)
            }
            throw error
        }

        let activeAutomation = metadataAutomation?.isEnabled == true ? metadataAutomation : nil
        let scheduledAt: Date?
        let metadataAssignment: MetadataAssignment?
        if let activeAutomation {
            scheduledAt = MetadataWriter.schedulingDate(
                for: activeAutomation.timestampPolicy,
                sourceModifiedAt: file.modifiedAt,
                localArrivalAt: Date(),
                fileURL: temporaryURL
            )
            metadataAssignment = scheduledAt.flatMap {
                activeAutomation.assignment(for: file.relativePath, scheduledAt: $0)
            }
        } else {
            scheduledAt = nil
            metadataAssignment = nil
        }

        var importedURL = temporaryURL
        var importedFile = file
        var sidecarImport: (url: URL, file: SyncFile)?
        var auditEntry: MetadataAuditEntry?
        var embeddedMetadataApplied = false
        var capturedProcessingResult: MetadataProcessingResult?
        let fileAutoDraftApplies = MetadataProcessingServices.autoDraftApplies(
            to: file.relativePath,
            settings: metadataAutoDraft,
            matchedPhotographer: matchedPhotographer
        )
        let effectiveAutoDraft = fileAutoDraftApplies ? metadataAutoDraft : nil
        if metadataAssignment != nil
            || MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: metadataGeocoding)
            || MetadataProcessingServices.faceRecognitionApplies(to: file.relativePath, settings: metadataFaceRecognition)
            || fileAutoDraftApplies {
            var processingResult: MetadataProcessingResult?
            do {
                let effectiveProcessingTimeZone = processingTimeZone ?? TimeZone(secondsFromGMT: 0)!
                var memoURL: URL?
                var memoIssue: String?
                if try Self.needsVoiceMemo(metadataAssignment, at: temporaryURL, path: file.relativePath) {
                    do {
                        memoURL = try await stageVoiceMemo(for: file.relativePath, files: voiceMemoSourceFiles,
                                                          from: source, to: temporaryMemoURL)
                    } catch is CancellationError { throw CancellationError() }
                    catch { memoIssue = error.localizedDescription }
                }
                let processing = try await MetadataProcessingCoordinator.prepare(
                    assignment: metadataAssignment, geocoding: metadataGeocoding,
                    service: geocodingService, services: metadataServices,
                    faceRecognition: metadataFaceRecognition,
                    faceRecognitionContext: faceRecognitionContext,
                    autoDraft: effectiveAutoDraft,
                    matchedPhotographer: matchedPhotographer,
                    voiceMemoURL: memoURL, voiceMemoIssue: memoIssue,
                    fileURL: temporaryURL, relativePath: file.relativePath,
                    processingDate: processingDate, processingTimeZone: effectiveProcessingTimeZone)
                processingResult = processing
                capturedProcessingResult = processing
                if !processing.hasProposedChanges {
                    importedFile = file
                    if let sourceSidecar { sidecarImport = (temporarySidecarURL, sourceSidecar) }
                    let fingerprint = try makeProcessingFingerprint(
                        sourceFile: file, sourceSidecar: sourceSidecar,
                        assignment: metadataAssignment, geocoding: metadataGeocoding,
                        faceRecognition: metadataFaceRecognition,
                        autoDraft: effectiveAutoDraft,
                        timestampPolicy: activeAutomation?.timestampPolicy ?? .sourceModification,
                        processingTimeZone: effectiveProcessingTimeZone,
                        processing: processing, primaryURL: temporaryURL,
                        relativePath: file.relativePath,
                        sidecarURL: sourceSidecar == nil ? nil : temporarySidecarURL)
                    auditEntry = MetadataAuditEntry(runID: runID, jobID: jobID, operation: .transfer,
                        relativePath: file.relativePath, status: processing.resolutionComplete ? .skipped : .failed,
                        timestampPolicy: activeAutomation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt, assignment: metadataAssignment,
                        detail: processing.resolutionComplete
                            ? (processing.autoDraftNote ?? "Existing metadata was preserved; no fields were proposed.")
                            : "Requested metadata could not resolve; the original file was transferred unchanged.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        processingFingerprint: fingerprint,
                        recognitionEvidence: processing.recognitionEvidence)
                } else {
                    let workURL = try makeTemporaryURL(for: file)
                    let workSidecarURL = workURL.deletingPathExtension().appendingPathExtension("xmp")
                    metadataTemporaryURL = workURL
                    metadataTemporarySidecarURL = workSidecarURL
                    try FileManager.default.copyItem(at: temporaryURL, to: workURL)
                    if sourceSidecar != nil {
                        try FileManager.default.copyItem(at: temporarySidecarURL, to: workSidecarURL)
                    }

                    let writeResult = try MetadataWriter.apply(
                        processing.changes,
                        to: workURL,
                        relativePath: file.relativePath
                    )
                    importedURL = workURL
                    switch writeResult {
                    case .embedded(let rewrittenSize, _):
                        importedFile = SyncFile(
                            relativePath: file.relativePath,
                            size: rewrittenSize,
                            modifiedAt: file.modifiedAt
                        )
                        embeddedMetadataApplied = true
                    case .sidecar(let localURL, let sidecarSize, _):
                        importedFile = file
                        sidecarImport = (
                            localURL,
                            SyncFile(
                                relativePath: MetadataWriter.sidecarRelativePath(for: file.relativePath),
                                size: sidecarSize,
                                modifiedAt: file.modifiedAt
                            )
                        )
                    }
                    let fingerprint = try makeProcessingFingerprint(
                        sourceFile: file, sourceSidecar: sourceSidecar,
                        assignment: metadataAssignment, geocoding: metadataGeocoding,
                        faceRecognition: metadataFaceRecognition,
                        autoDraft: effectiveAutoDraft,
                        timestampPolicy: activeAutomation?.timestampPolicy ?? .sourceModification,
                        processingTimeZone: effectiveProcessingTimeZone,
                        processing: processing, primaryURL: importedURL,
                        relativePath: file.relativePath, sidecarURL: sidecarImport?.url)
                    auditEntry = MetadataAuditEntry(
                        runID: runID,
                        jobID: jobID,
                        operation: .transfer,
                        relativePath: file.relativePath,
                        status: processing.resolutionComplete ? .applied : .failed,
                        timestampPolicy: activeAutomation?.timestampPolicy ?? .sourceModification,
                        scheduledAt: scheduledAt,
                        assignment: metadataAssignment,
                        swiftExifWarnings: writeResult.warnings,
                        detail: processing.resolutionComplete ? processing.autoDraftNote : "Partial metadata was applied; unresolved fields were preserved and the source was retained.",
                        processingEvidence: MetadataProcessingAuditEvidence(result: processing),
                        processingFingerprint: fingerprint,
                        recognitionEvidence: processing.recognitionEvidence
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                importedURL = temporaryURL
                importedFile = file
                sidecarImport = sourceSidecar.map { (temporarySidecarURL, $0) }
                auditEntry = MetadataAuditEntry(
                    runID: runID,
                    jobID: jobID,
                    operation: .transfer,
                    relativePath: file.relativePath,
                    status: .failed,
                    timestampPolicy: activeAutomation?.timestampPolicy ?? .sourceModification,
                    scheduledAt: scheduledAt,
                    assignment: metadataAssignment,
                    detail: error.localizedDescription,
                    processingEvidence: processingResult.flatMap(MetadataProcessingAuditEvidence.init(result:)),
                    recognitionEvidence: processingResult?.recognitionEvidence
                )
            }
        } else {
            importedFile = file
            if let sourceSidecar {
                sidecarImport = (temporarySidecarURL, sourceSidecar)
            }
            if addsUploadSyncKeyword && MetadataWriter.supportsKeywordAppending(for: file.relativePath) {
                let workURL = try makeTemporaryURL(for: file)
                let workSidecarURL = workURL.deletingPathExtension().appendingPathExtension("xmp")
                metadataTemporaryURL = workURL
                metadataTemporarySidecarURL = workSidecarURL
                try FileManager.default.copyItem(at: temporaryURL, to: workURL)
                if sourceSidecar != nil {
                    try FileManager.default.copyItem(at: temporarySidecarURL, to: workSidecarURL)
                }
                if let writeResult = try? MetadataWriter.appendKeywords(
                    [UploadNaming.standardSyncKeyword],
                    to: workURL,
                    relativePath: file.relativePath
                ) {
                    switch writeResult {
                    case .embedded(let rewrittenSize, _):
                        importedURL = workURL
                        importedFile = SyncFile(
                            relativePath: file.relativePath,
                            size: rewrittenSize,
                            modifiedAt: file.modifiedAt
                        )
                        embeddedMetadataApplied = true
                    case .sidecar(let localURL, let sidecarSize, _):
                        importedURL = workURL
                        importedFile = file
                        sidecarImport = (
                            localURL,
                            SyncFile(
                                relativePath: MetadataWriter.sidecarRelativePath(for: file.relativePath),
                                size: sidecarSize,
                                modifiedAt: file.modifiedAt
                            )
                        )
                    }
                }
            }
            if let activeAutomation {
                let matchedPhotographer = activeAutomation.matchingPhotographer(for: file.relativePath)
                auditEntry = MetadataAuditEntry(
                    runID: runID,
                    jobID: jobID,
                    operation: .transfer,
                    relativePath: file.relativePath,
                    status: .skipped,
                    timestampPolicy: activeAutomation.timestampPolicy,
                    scheduledAt: scheduledAt,
                    matchedPhotographer: matchedPhotographer,
                    detail: scheduledAt == nil
                        ? "No valid camera capture timestamp was available."
                        : metadataSkipDetail(
                            automation: activeAutomation,
                            relativePath: file.relativePath
                        )
                )
            }
        }

        var destinationImports = [EndpointFileImport(localURL: importedURL, file: importedFile)]
        if let sidecarImport {
            destinationImports.append(
                EndpointFileImport(localURL: sidecarImport.url, file: sidecarImport.file)
            )
        }
        eventLogger.record(SyncLogEvent(
            runID: runID,
            jobID: jobID,
            stage: .publication,
            operation: .destinationOutput,
            outcome: .started,
            endpointRole: destinationRole,
            endpointKind: destinationKind,
            itemCount: destinationImports.count
        ))
        do {
            if publishOnlyIfAbsent {
                try await destination.importFilesTransactionallyIfAbsent(
                    destinationImports,
                    preserveDate: preserveDate,
                    verifySize: verifySize
                )
            } else {
                try await destination.importFilesTransactionally(
                    destinationImports,
                    replacing: existingDestinationFiles,
                    preserveDate: preserveDate,
                    verifySize: verifySize
                )
            }
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .publication,
                operation: .destinationOutput,
                outcome: .succeeded,
                endpointRole: destinationRole,
                endpointKind: destinationKind,
                itemCount: destinationImports.count
            ))
        } catch is CancellationError {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .publication,
                operation: .destinationOutput,
                outcome: .cancelled,
                endpointRole: destinationRole,
                endpointKind: destinationKind,
                itemCount: destinationImports.count
            ))
            throw CancellationError()
        } catch {
            eventLogger.record(SyncLogEvent(
                runID: runID,
                jobID: jobID,
                stage: .publication,
                operation: .destinationOutput,
                outcome: .failed,
                endpointRole: destinationRole,
                endpointKind: destinationKind,
                itemCount: destinationImports.count,
                failureCategory: SyncLogFailureCategory.classify(error)
            ))
            throw error
        }
        var publishedAutoEditedFile: SyncFile? = nil
        if let renderPlan = capturedProcessingResult?.autoDraftRenderPlan,
           let effectiveAutoDraft,
           let autoEditedDestination,
           let renderedRelativePath,
           auditEntry?.status != .failed,
           auditEntry?.processingEvidence?.resolutionComplete != false {
            do {
                let published = try await renderAndPublishAutoEditedCopy(
                    sourceImageURL: importedURL,
                    metadataSourceURL: importedURL,
                    sidecarURL: sidecarImport?.url,
                    relativePath: file.relativePath,
                    renderedRelativePath: renderedRelativePath,
                    modifiedAt: file.modifiedAt,
                    draft: renderPlan,
                    settings: effectiveAutoDraft,
                    to: autoEditedDestination,
                    existingFiles: existingAutoEditedFiles,
                    preserveDate: preserveDate
                )
                publishedAutoEditedFile = published
                if let existingAudit = auditEntry, existingAudit.status == .skipped {
                    auditEntry = MetadataAuditEntry(
                        runID: existingAudit.runID,
                        jobID: existingAudit.jobID,
                        operation: existingAudit.operation,
                        relativePath: existingAudit.relativePath,
                        status: .applied,
                        timestampPolicy: existingAudit.timestampPolicy,
                        scheduledAt: existingAudit.scheduledAt,
                        assignment: metadataAssignment,
                        swiftExifWarnings: existingAudit.swiftExifWarnings,
                        detail: capturedProcessingResult?.autoDraftNote ?? existingAudit.detail,
                        processingEvidence: existingAudit.processingEvidence,
                        processingFingerprint: existingAudit.processingFingerprint,
                        recognitionEvidence: existingAudit.recognitionEvidence
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TransferStepFailure(
                    error,
                    outcome: TransferMetadataOutcome(
                        auditEntry: auditEntry,
                        embeddedMetadataApplied: embeddedMetadataApplied,
                        movedToProcessed: false,
                        publishedProcessedPaths: [],
                        publishedDestinationFiles: Dictionary(
                            uniqueKeysWithValues: destinationImports.map { ($0.file.relativePath, $0.file) }
                        ),
                        publishedAutoEditedFile: publishedAutoEditedFile
                    )
                )
            }
        }
        var movedToProcessed = false
        var publishedProcessedPaths = Set<String>()
        if auditEntry?.status == .applied,
           auditEntry?.processingEvidence?.resolutionComplete != false,
           let processedDestination {
            do {
                let processedFile = processedCopy(
                    of: importedFile,
                    assignment: metadataAssignment,
                    automation: activeAutomation,
                    sortedByPhotographer: sortProcessedFilesByPhotographer
                )
                var processedOutputs = [(localURL: importedURL, file: processedFile)]
                if let sidecarImport {
                    let processedSidecar = processedCopy(
                        of: sidecarImport.file,
                        assignment: metadataAssignment,
                        automation: activeAutomation,
                        sortedByPhotographer: sortProcessedFilesByPhotographer
                    )
                    processedOutputs.append((sidecarImport.url, processedSidecar))
                }
                // Processing can await a geocoder or face model after the source
                // snapshot is read. Reject a changed source before publishing its
                // processed copy; the removal check below still guards the race
                // between this verification and final source removal.
                for (sourceFile, snapshot) in zip(
                    [file] + (sourceSidecar.map { [$0] } ?? []),
                    [temporaryURL] + (sourceSidecar == nil ? [] : [temporarySidecarURL])
                ) {
                    try await SourceRemovalVerification.validateRemote(matches: snapshot) {
                        comparison, maximumSize in
                        try await source.exportFile(sourceFile, to: comparison,
                            maximumSize: maximumSize)
                    }
                }
                let outputPaths = processedOutputs.map { $0.file.relativePath }
                let exactCollisions = outputPaths.filter(occupiedProcessedPaths.contains)
                var outputsWereAlreadyPublished = false
                if exactCollisions.count == outputPaths.count, !outputPaths.isEmpty {
                    outputsWereAlreadyPublished = try await processedOutputsMatch(
                        processedOutputs,
                        existingFiles: existingProcessedFiles,
                        in: processedDestination
                    )
                }

                if !outputsWereAlreadyPublished {
                    try validateProcessedOutputPaths(
                        outputPaths,
                        occupiedPaths: occupiedProcessedPaths
                    )

                    // Keep RAW/XMP publication recoverable as one group. Local
                    // rollback revokes only unchanged outputs, preserving edits
                    // made after publication and retaining recovery evidence.
                    try await processedDestination.importFilesTransactionallyIfAbsent(
                        processedOutputs.map { EndpointFileImport(localURL: $0.localURL, file: $0.file) },
                        preserveDate: preserveDate,
                        verifySize: true
                    )
                }
                publishedProcessedPaths = Set(outputPaths)
                try await source.removeFilesTransactionally(
                    [file] + (sourceSidecar.map { [$0] } ?? []),
                    matching: [temporaryURL] + (sourceSidecar == nil ? [] : [temporarySidecarURL])
                )
                movedToProcessed = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TransferStepFailure(
                    error,
                    outcome: TransferMetadataOutcome(
                        auditEntry: auditEntry,
                        embeddedMetadataApplied: embeddedMetadataApplied,
                        movedToProcessed: movedToProcessed,
                        publishedProcessedPaths: publishedProcessedPaths,
                        publishedDestinationFiles: Dictionary(
                            uniqueKeysWithValues: destinationImports.map { ($0.file.relativePath, $0.file) }
                        ),
                        publishedAutoEditedFile: publishedAutoEditedFile
                    )
                )
            }
        }
        return TransferMetadataOutcome(
            auditEntry: auditEntry,
            embeddedMetadataApplied: embeddedMetadataApplied,
            movedToProcessed: movedToProcessed,
            publishedProcessedPaths: publishedProcessedPaths,
            publishedDestinationFiles: Dictionary(
                uniqueKeysWithValues: destinationImports.map { ($0.file.relativePath, $0.file) }
            ),
            publishedAutoEditedFile: publishedAutoEditedFile
        )
    }

    private func renderAndPublishAutoEditedCopy(
        sourceImageURL: URL,
        metadataSourceURL: URL,
        sidecarURL: URL?,
        relativePath: String,
        renderedRelativePath: String,
        modifiedAt: Date,
        draft: ResolvedAutoDraftChanges,
        settings: MetadataAutoDraftSettings,
        to destination: any EndpointSession,
        existingFiles: [String: SyncFile],
        preserveDate: Bool
    ) async throws -> SyncFile {
        let renderedFilename = (renderedRelativePath as NSString).lastPathComponent
        guard PathSafety.isSafeRelativePath(renderedRelativePath),
              PathSafety.isSafeServerName(renderedFilename),
              renderedFilename.utf8.count <= 255,
              !PathSafety.isInternalStagingPath(renderedRelativePath) else {
            throw AppError.transferFailed(
                "The Auto Edited filename is reserved, unsafe, or longer than 255 bytes: \(renderedFilename)"
            )
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AagedalFTPSync", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let temporaryRenderedURL = temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: temporaryRenderedURL) }

        let request = AutoDraftRenderRequest(
            sourceImageURL: sourceImageURL,
            metadataSourceURL: metadataSourceURL,
            sidecarURL: sidecarURL,
            relativePath: relativePath,
            draft: draft,
            settings: settings,
            destinationURL: temporaryRenderedURL
        )
        let renderedSize = try await metadataServices.renderAutoDraft(request)
        let renderedAt = now()
        let renderedFile = SyncFile(
            relativePath: renderedRelativePath,
            size: renderedSize,
            modifiedAt: renderedAt
        )
        try await destination.importFilesTransactionally(
            [EndpointFileImport(localURL: temporaryRenderedURL, file: renderedFile)],
            replacing: existingFiles,
            preserveDate: true,
            verifySize: true
        )
        return renderedFile
    }

    private func processedCopy(
        of file: SyncFile,
        assignment: MetadataAssignment?,
        automation: MetadataAutomation?,
        sortedByPhotographer: Bool
    ) -> SyncFile {
        guard sortedByPhotographer, let assignment else { return file }
        let folder = PhotographerOutputFolder.name(
            for: assignment.photographer,
            photographers: automation?.photographers ?? [assignment.photographer]
        )
        return SyncFile(
            relativePath: folder + "/" + file.relativePath,
            size: file.size,
            modifiedAt: file.modifiedAt
        )
    }

    private func processedOutputsMatch(
        _ outputs: [(localURL: URL, file: SyncFile)],
        existingFiles: [String: SyncFile],
        in processedDestination: any EndpointSession
    ) async throws -> Bool {
        for output in outputs {
            guard let existing = existingFiles[output.file.relativePath],
                  existing.size == output.file.size else { return false }
            let comparisonURL = try makeTemporaryURL(for: existing)
            defer { try? FileManager.default.removeItem(at: comparisonURL) }
            try await processedDestination.exportFile(
                existing,
                to: comparisonURL,
                maximumSize: existing.size
            )
            guard FileManager.default.contentsEqual(
                atPath: output.localURL.path,
                andPath: comparisonURL.path
            ) else { return false }
        }
        return true
    }

    private func validateProcessedOutputPaths(
        _ outputPaths: [String],
        occupiedPaths: Set<String>
    ) throws {
        if let collision = outputPaths.first(where: occupiedPaths.contains) {
            throw AppError.transferFailed(
                "The processed folder already contains a file at \(collision). Nothing there was overwritten, and the source was left untouched."
            )
        }
        if let collision = PathSafety.localPathCollision(in: Array(occupiedPaths) + outputPaths) {
            throw AppError.transferFailed(
                "Two processed paths cannot safely coexist: \(collision[0]) and \(collision[1]). Nothing was overwritten, and the source was left untouched."
            )
        }
        if Set(outputPaths).count != outputPaths.count {
            throw AppError.transferFailed(
                "Two processed outputs would use the same path. Nothing was overwritten, and the source was left untouched."
            )
        }
    }

    private func validateGeneratedSidecarOutputPaths(
        candidates: [SyncFile],
        sourceFiles: [String: SyncFile],
        automation: MetadataAutomation?,
        geocoding: MetadataGeocodingSettings? = nil,
        faceRecognition: MetadataFaceRecognitionSettings? = nil,
        autoDraft: MetadataAutoDraftSettings? = nil,
        knownPhotographers: [PhotographerProfile] = [],
        enforceLocalPathRules: Bool,
        occupiedDestinationPaths: Set<String> = []
    ) throws {
        var ownerByPath: [String: String] = [:]
        var outputPaths: [String] = []

        func register(_ outputPath: String, owner: String) throws {
            if let existingOwner = ownerByPath[outputPath], existingOwner != owner {
                throw AppError.transferFailed(
                    "The source files \(existingOwner) and \(owner) would both write \(outputPath). Rename one before syncing so no XMP sidecar can be overwritten."
                )
            }
            ownerByPath[outputPath] = owner
            outputPaths.append(outputPath)
        }

        for candidate in candidates {
            try register(candidate.relativePath, owner: candidate.relativePath)
            guard MetadataWriter.usesXMPSidecar(for: candidate.relativePath) else { continue }
            let sidecarPath = MetadataWriter.sidecarRelativePath(for: candidate.relativePath)
            let willPublishSidecar = sourceFiles[sidecarPath] != nil
                || mayGenerateSidecar(
                    candidate, automation: automation, geocoding: geocoding,
                    faceRecognition: faceRecognition, autoDraft: autoDraft,
                    knownPhotographers: knownPhotographers
                )
            if willPublishSidecar {
                try register(sidecarPath, owner: candidate.relativePath)
            }
        }

        if enforceLocalPathRules,
           let collision = PathSafety.localPathCollision(
               in: Array(occupiedDestinationPaths) + outputPaths
           ) {
            throw AppError.transferFailed(
                "Two transfer outputs cannot safely coexist on the local destination: \(collision[0]) and \(collision[1]). Rename one before syncing."
            )
        }
    }

    private func matchedPhotographer(
        for relativePath: String,
        automation: MetadataAutomation?,
        knownPhotographers: [PhotographerProfile]
    ) -> PhotographerProfile? {
        SyncJob.matchingPhotographer(
            for: relativePath,
            automation: automation,
            knownPhotographers: knownPhotographers
        )
    }

    private func shouldAttemptProcessedMove(
        _ file: SyncFile,
        automation: MetadataAutomation?,
        geocoding: MetadataGeocodingSettings? = nil,
        faceRecognition: MetadataFaceRecognitionSettings? = nil,
        autoDraft: MetadataAutoDraftSettings? = nil,
        knownPhotographers: [PhotographerProfile] = [],
        savedSignature: SourceFileSignature? = nil
    ) -> Bool {
        let matched = matchedPhotographer(
            for: file.relativePath,
            automation: automation,
            knownPhotographers: knownPhotographers
        )
        if MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: geocoding)
            || MetadataProcessingServices.faceRecognitionApplies(to: file.relativePath, settings: faceRecognition)
            || MetadataProcessingServices.autoDraftApplies(
                to: file.relativePath,
                settings: autoDraft,
                matchedPhotographer: matched
            ) {
            return savedSignature?.matches(file, timestampTolerance: tolerance) != true
        }
        guard let automation, automation.isEnabled,
              automation.matchesPhotographer(relativePath: file.relativePath) else {
            return false
        }
        switch automation.timestampPolicy {
        case .sourceModification:
            return automation.assignment(for: file.relativePath, scheduledAt: file.modifiedAt) != nil
        case .localArrival:
            return automation.assignment(for: file.relativePath, scheduledAt: Date()) != nil
        case .cameraCapture:
            return true
        }
    }

    private func mayGenerateSidecar(
        _ file: SyncFile,
        automation: MetadataAutomation?,
        geocoding: MetadataGeocodingSettings? = nil,
        faceRecognition: MetadataFaceRecognitionSettings? = nil,
        autoDraft: MetadataAutoDraftSettings? = nil,
        knownPhotographers: [PhotographerProfile] = [],
        addsUploadSyncKeyword: Bool = false
    ) -> Bool {
        if addsUploadSyncKeyword && MetadataWriter.supportsKeywordAppending(for: file.relativePath) { return true }
        if MetadataProcessingServices.geocodingApplies(to: file.relativePath, settings: geocoding) { return true }
        if MetadataProcessingServices.faceRecognitionApplies(to: file.relativePath, settings: faceRecognition) { return true }
        let matched = matchedPhotographer(
            for: file.relativePath,
            automation: automation,
            knownPhotographers: knownPhotographers
        )
        if autoDraft?.writesXMP == true,
           MetadataProcessingServices.autoDraftApplies(
            to: file.relativePath,
            settings: autoDraft,
            matchedPhotographer: matched
        ) { return true }
        guard let automation, automation.isEnabled else { return false }
        return automation.matchesPhotographer(relativePath: file.relativePath)
    }

    private func metadataSkipDetail(
        automation: MetadataAutomation,
        relativePath: String
    ) -> String {
        if automation.matchingPhotographer(for: relativePath) == nil {
            return "No photographer filename initials matched."
        }
        return "No scheduled metadata clip covered the selected timestamp."
    }

    private func makeTemporaryURL(for file: SyncFile) throws -> URL {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AagedalFTPSync", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let temporaryBaseURL = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sourceExtension = URL(fileURLWithPath: file.relativePath).pathExtension
        return sourceExtension.isEmpty
            ? temporaryBaseURL
            : temporaryBaseURL.appendingPathExtension(sourceExtension)
    }
}
