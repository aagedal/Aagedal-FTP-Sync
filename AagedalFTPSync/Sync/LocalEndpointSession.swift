import Darwin
import Foundation

struct LocalEndpointSession: EndpointSession, EndpointFileLookupSession, @unchecked Sendable {
    private let access: BookmarkAccess
    private let rootURL: URL
    private let excludedTopLevelDirectories: Set<String>
    private let fileManager = FileManager.default
    private let holdingURLFactory: @Sendable (URL) -> URL
    private let holdingRemoval: @Sendable (URL) throws -> Void
    private let matchingRecoveryRemoval: @Sendable (URL) throws -> Void
    enum MatchingImportPhase: Sendable { case prepared, originalsHeld, published(Int), beforeCommit }
    private let matchingImportHook: @Sendable (MatchingImportPhase) throws -> Void

    enum MeasuredOperation: String, CaseIterable, Sendable {
        case listing, recoveryAdmission, fileLookup, snapshotExport, snapshotValidation, matchingPublication
    }
    /// Opt-in diagnostics for the benchmark harness. No filenames or file contents
    /// are reported, and ordinary sessions do not read the measurement clock.
    private let operationMeasurement: (@Sendable (MeasuredOperation, Duration) -> Void)?

    /// Immutable path map, written before moving originals. File presence must be
    /// inspected during recovery: this is not a commit marker or an automatic replay log.
    struct MatchingRecoveryManifest: Codable {
        struct Original: Codable {
            let relativePath: String
            let snapshotFilename: String
            let heldFilename: String
            let isReplaced: Bool
        }
        struct Output: Codable {
            let relativePath: String
            let stagedFilename: String
            let snapshotFilename: String
            let rollbackFilename: String
        }
        let schemaVersion: Int
        let originals: [Original]
        let outputs: [Output]
    }

    init(
        endpoint: Endpoint,
        managedFolder: ManagedOutputFolder? = nil,
        excludedTopLevelDirectories: Set<String> = [],
        holdingURLFactory: @escaping @Sendable (URL) -> URL = { source in
            source.deletingLastPathComponent().appendingPathComponent(
                ".aagedal-sync-\(UUID().uuidString).hold"
            )
        },
        holdingRemoval: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.removeItem(at: $0)
        },
        matchingRecoveryRemoval: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.removeItem(at: $0)
        },
        matchingImportHook: @escaping @Sendable (MatchingImportPhase) throws -> Void = { _ in },
        operationMeasurement: (@Sendable (MeasuredOperation, Duration) -> Void)? = nil
    ) throws {
        access = try BookmarkAccess(endpoint: endpoint)
        self.excludedTopLevelDirectories = Set(excludedTopLevelDirectories.map {
            $0.precomposedStringWithCanonicalMapping.lowercased()
        })
        self.holdingURLFactory = holdingURLFactory
        self.holdingRemoval = holdingRemoval
        self.matchingImportHook = matchingImportHook
        self.matchingRecoveryRemoval = matchingRecoveryRemoval
        self.operationMeasurement = operationMeasurement
        if let managedFolder {
            rootURL = try managedFolder.url(inside: access.url, createIfNeeded: true)
        } else {
            rootURL = access.url.standardizedFileURL.resolvingSymlinksInPath()
        }
    }

    func listFiles() async throws -> [String: SyncFile] {
        try await listFiles(includeSubdirectories: true)
    }

    func listFiles(includeSubdirectories: Bool) async throws -> [String: SyncFile] {
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.listing, measurementStart.duration(to: .now))
            }
        }
        try Task.checkCancellation()
        // Foundation may expose the admitted root as /var while the enumerator
        // returns /private/var. Resolve that spelling once, not once per file.
        let rootPath = try rootURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? rootURL.path
        let root = URL(fileURLWithPath: rootPath)
        guard root.resolvingSymlinksInPath().path == rootURL.path else {
            throw AppError.folderPermissionLost("The selected folder changed through a symbolic link: \(rootURL.path).")
        }
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !includeSubdirectories {
            options.insert(.skipsSubdirectoryDescendants)
        }
        var enumerationError: Error?
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: options,
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw AppError.folderPermissionLost("Could not read \(root.path).")
        }

        var files: [String: SyncFile] = [:]
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            let path = url.path
            guard path.hasPrefix(rootPrefix) else { continue }
            let relative = String(path.dropFirst(rootPrefix.count))
            if !excludedTopLevelDirectories.isEmpty,
               let firstComponent = relative.split(separator: "/", maxSplits: 1).first,
               excludedTopLevelDirectories.contains(String(firstComponent).precomposedStringWithCanonicalMapping.lowercased()) {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            // The root is canonicalized at admission and DirectoryEnumerator does
            // not descend through symbolic links. Keep its lexical path instead of
            // resolving every ancestor again for every file in a large folder.
            // Actual reads/writes still revalidate all ancestors through safeURL.
            guard !relative.isEmpty,
                  includeSubdirectories || !relative.contains("/"),
                  !PathSafety.isInternalStagingPath(relative) else { continue }
            if let existing = files[relative],
               !PathSafety.hasIdenticalRepresentation(existing.relativePath, relative) {
                throw AppError.transferFailed(
                    "Two file paths differ only by Unicode representation: \(existing.relativePath) and \(relative)."
                )
            }
            files[relative] = SyncFile(
                relativePath: relative,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? .distantPast
            )
        }
        try Task.checkCancellation()
        if let enumerationError { throw enumerationError }
        return files
    }

    func fileInfo(relativePath: String) async throws -> SyncFile? {
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.fileLookup, measurementStart.duration(to: .now))
            }
        }
        guard PathSafety.isSafeRelativePath(relativePath) else {
            throw AppError.transferFailed("A file contained an unsafe relative path and was skipped.")
        }
        var currentURL = rootURL
        let components = relativePath.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            let names = try fileManager.contentsOfDirectory(atPath: currentURL.path)
            if names.contains(where: { PathSafety.hasIdenticalRepresentation($0, component) }) {
                currentURL.appendPathComponent(component)
                let componentValues = try currentURL.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                )
                if componentValues.isSymbolicLink == true {
                    throw AppError.transferFailed(
                        "A file path contained a symbolic link and was rejected: \(relativePath)"
                    )
                }
                if index < components.count - 1, componentValues.isDirectory != true { return nil }
                continue
            }
            if let collision = names.first(where: {
                PathSafety.localPathCollision(in: [$0, component]) != nil
            }) {
                throw AppError.transferFailed(
                    "Two file paths cannot safely coexist on the local destination: \(collision) and \(component). Rename one before syncing."
                )
            }
            return nil
        }

        let values = try currentURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        )
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        return SyncFile(
            relativePath: relativePath,
            size: Int64(values.fileSize ?? 0),
            modifiedAt: values.contentModificationDate ?? .distantPast
        )
    }

    func exportFile(_ file: SyncFile, to temporaryURL: URL) async throws {
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.snapshotExport, measurementStart.duration(to: .now))
            }
        }
        let source = try safeURL(for: file.relativePath)
        try fileManager.copyItem(at: source, to: temporaryURL)
    }

    func importFile(
        from localURL: URL,
        as file: SyncFile,
        preserveDate: Bool,
        verifySize: Bool
    ) async throws {
        try importFile(
            from: localURL,
            as: file,
            preserveDate: preserveDate,
            verifySize: verifySize,
            replaceExisting: true
        )
    }

    func importFileIfAbsent(
        from localURL: URL,
        as file: SyncFile,
        preserveDate: Bool,
        verifySize: Bool
    ) async throws {
        try importFile(
            from: localURL,
            as: file,
            preserveDate: preserveDate,
            verifySize: verifySize,
            replaceExisting: false
        )
    }

    /// Ordinary local output groups use the same durable path map and guarded
    /// rollback as explicit reprocessing. Snapshot only listed destinations;
    /// an unlisted path that appears meanwhile is an exclusive-rename conflict.
    func importFilesTransactionally(
        _ imports: [EndpointFileImport],
        replacing existingFiles: [String: SyncFile],
        preserveDate: Bool,
        verifySize: Bool
    ) async throws {
        guard !imports.isEmpty else { return }
        let originals = try imports.compactMap { item -> EndpointFileImport? in
            guard let existing = existingFiles[item.file.relativePath] else { return nil }
            return EndpointFileImport(localURL: try safeURL(for: existing.relativePath), file: existing)
        }
        // The shared publisher snapshots every current original directly into
        // recovery and validates its bytes before and after holding the group.
        try await publishFilesTransactionally(imports, replacing: originals,
                                              preserveDate: preserveDate, verifySize: verifySize)
    }

    func importFilesTransactionallyIfAbsent(
        _ imports: [EndpointFileImport],
        preserveDate: Bool,
        verifySize: Bool
    ) async throws {
        guard !imports.isEmpty else { return }
        try await publishFilesTransactionally(imports, replacing: [],
                                              preserveDate: preserveDate, verifySize: verifySize)
    }

    static func isRecoveryArtifact(named name: String) -> Bool {
        return (name.hasPrefix(".aagedal-sync-reset-") && name.hasSuffix(".trash"))
            || (name.hasPrefix(".aagedal-sync-") && name.hasSuffix(".transaction"))
    }

    /// A retained transaction may contain files absent from the visible listing.
    /// Require reconciliation before treating that listing as a complete batch.
    func validateMetadataRecoveryIsResolved() throws {
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.recoveryAdmission, measurementStart.duration(to: .now))
            }
        }
        try Task.checkCancellation()
        // Recheck every boundary without retaining an array of every child name.
        // Do not cache this result: another operation can leave recovery behind
        // while metadata resolution is suspended. Include hidden names and links.
        guard let directory = opendir(rootURL.path) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { closedir(directory) }
        var entriesUntilCancellationCheck = 0
        while true {
            // A cancellation check for every ordinary filename dominates repeated
            // scans of large folders. Check once per small batch, including before
            // the first read and after EOF; every admission still reads the entire
            // directory and inspects every hidden name.
            if entriesUntilCancellationCheck == 0 {
                try Task.checkCancellation()
                entriesUntilCancellationCheck = 256
            }
            errno = 0
            guard let entry = readdir(directory) else {
                let error = errno
                guard error == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
                }
                break
            }
            entriesUntilCancellationCheck -= 1
            // All recovery artifacts start with ".aagedal-sync-" and have at
            // least 26 UTF-8 bytes. Reject ordinary and unrelated hidden names
            // before constructing a Swift String at each admission boundary.
            guard entry.pointee.d_namlen >= 26,
                  entry.pointee.d_name.0 == 46 else { continue } // ASCII "."
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { bytes -> String? in
                    guard bytes[1] == 97, bytes[2] == 97 else { return nil } // ASCII "aa"
                    return String(cString: bytes)
                }
            }) else { continue }
            if Self.isRecoveryArtifact(named: name) {
                let recovery = rootURL.appendingPathComponent(name)
                throw AppError.recoveryRequired(
                    "A recovery folder from an earlier operation remains at \(recovery.path). Recover the retained files and remove the resolved hidden folder before retrying sync or metadata reprocessing."
                )
            }
        }
        try Task.checkCancellation()
    }

    /// Check the snapshot used by metadata resolution without changing the destination.
    func validateMetadataSnapshot(primary: EndpointFileImport, sidecar: EndpointFileImport?,
                                  absentSidecarPath: String?) throws {
        try validateMetadataRecoveryIsResolved()
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.snapshotValidation, measurementStart.duration(to: .now))
            }
        }
        for original in [primary, sidecar].compactMap({ $0 }) {
            try Task.checkCancellation()
            let destination = try safeURL(for: original.file.relativePath)
            _ = try regularIdentity(destination)
            guard fileManager.contentsEqual(atPath: destination.path, andPath: original.localURL.path) else {
                throw AppError.transferFailed("The destination changed during metadata processing. Review it and retry.")
            }
        }
        if let absentSidecarPath {
            let destination = try safeURL(for: absentSidecarPath)
            var info = stat()
            guard lstat(destination.path, &info) != 0, errno == ENOENT else {
                throw AppError.transferFailed("A sidecar appeared during metadata processing. Review the destination and retry.")
            }
        }
    }

    /// Per-image publication (image and optional sidecar). Originals are held by
    /// exclusive rename, then compared by bytes, never just size/date. Conflicting
    /// edits and originals that cannot be restored are retained in the recovery
    /// directory. This is not filesystem isolation from already-open writer FDs.
    func importFilesTransactionallyMatching(
        _ imports: [EndpointFileImport], replacing originals: [EndpointFileImport],
        preserveDate: Bool, verifySize: Bool
    ) async throws {
        guard !originals.isEmpty else {
            throw AppError.transferFailed("Byte-matched publication requires an original image.")
        }
        try await publishFilesTransactionally(imports, replacing: originals,
                                              preserveDate: preserveDate, verifySize: verifySize)
    }

    private func validatePublicationGroup(_ imports: [EndpointFileImport], originals: [EndpointFileImport]) throws {
        guard !imports.isEmpty, imports.count <= 2, originals.count <= 2,
              Set(imports.map(\.file.relativePath)).count == imports.count,
              Set(originals.map(\.file.relativePath)).count == originals.count else {
            throw AppError.transferFailed("Publication requires one image and at most one sidecar, with unique paths.")
        }
    }

    private func publishFilesTransactionally(
        _ imports: [EndpointFileImport], replacing originals: [EndpointFileImport],
        preserveDate: Bool, verifySize: Bool
    ) async throws {
        try validatePublicationGroup(imports, originals: originals)
        try validateMetadataRecoveryIsResolved()
        let measurementStart = operationMeasurement.map { _ in ContinuousClock.now }
        defer {
            if let measurementStart {
                operationMeasurement?(.matchingPublication, measurementStart.duration(to: .now))
            }
        }
        struct Original { let destination: URL; let held: URL; let expected: URL; let replaced: Bool }
        struct Output { let destination: URL; let staged: URL; let expected: URL; let identity: FileIdentity }
        let recovery = rootURL.appendingPathComponent(".aagedal-sync-\(UUID().uuidString).transaction", isDirectory: true)
        try fileManager.createDirectory(at: recovery, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        var originalsPrepared: [Original] = [], outputs: [Output] = []
        var heldIndices: [Int] = [], publishedIndices: [Int] = []
        var retainRecovery = false
        do {
            // Snapshot every original before altering any destination.
            for (index, original) in originals.enumerated() {
                try Task.checkCancellation()
                let destination = try safeURL(for: original.file.relativePath)
                _ = try regularIdentity(destination)
                _ = try regularIdentity(original.localURL)
                let expected = recovery.appendingPathComponent("original-copy-\(index)")
                try fileManager.copyItem(at: original.localURL, to: expected)
                try SourceRemovalVerification.validate(expected, matches: original.localURL)
                originalsPrepared.append(Original(destination: destination,
                    held: recovery.appendingPathComponent("original-held-\(index)"), expected: expected,
                    replaced: imports.contains { $0.file.relativePath == original.file.relativePath }))
            }
            for (index, item) in imports.enumerated() {
                try Task.checkCancellation()
                let destination = try safeURL(for: item.file.relativePath)
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try regularIdentity(item.localURL)
                let staged = recovery.appendingPathComponent("output-stage-\(index)")
                let expected = recovery.appendingPathComponent("output-copy-\(index)")
                try fileManager.copyItem(at: item.localURL, to: staged)
                if verifySize {
                    let size = try fileManager.attributesOfItem(atPath: staged.path)[.size] as? NSNumber
                    guard size?.int64Value == item.file.size else { throw AppError.transferFailed("The staged replacement size did not match its expected size.") }
                }
                try SourceRemovalVerification.validate(staged, matches: item.localURL)
                try fileManager.setAttributes([.modificationDate: preserveDate ? item.file.modifiedAt : Date()], ofItemAtPath: staged.path)
                try fileManager.copyItem(at: staged, to: expected)
                outputs.append(Output(destination: destination, staged: staged, expected: expected,
                                      identity: try regularIdentity(staged)))
            }
            // Keep the map beside the backups so a process interruption cannot
            // leave numbered holdings with no record of their nested destination.
            let manifest = MatchingRecoveryManifest(
                schemaVersion: 1,
                originals: originals.enumerated().map { index, item in
                    .init(relativePath: item.file.relativePath,
                          snapshotFilename: originalsPrepared[index].expected.lastPathComponent,
                          heldFilename: originalsPrepared[index].held.lastPathComponent,
                          isReplaced: originalsPrepared[index].replaced)
                },
                outputs: imports.enumerated().map { index, item in
                    .init(relativePath: item.file.relativePath,
                          stagedFilename: outputs[index].staged.lastPathComponent,
                          snapshotFilename: outputs[index].expected.lastPathComponent,
                          rollbackFilename: "rollback-output-\(index)")
                })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: recovery.appendingPathComponent("recovery.json"), options: .atomic)
            try matchingImportHook(.prepared)
            for (index, original) in originalsPrepared.enumerated() {
                try Task.checkCancellation()
                try moveExclusively(from: original.destination, to: original.held)
                heldIndices.append(index)
            }
            try matchingImportHook(.originalsHeld)
            for original in originalsPrepared { try SourceRemovalVerification.validate(original.held, matches: original.expected) }
            for (index, output) in outputs.enumerated() {
                try Task.checkCancellation()
                do {
                    try moveExclusively(from: output.staged, to: output.destination)
                } catch {
                    if fileManager.fileExists(atPath: output.destination.path) {
                        throw AppError.transferFailed("A file appeared at \(imports[index].file.relativePath) before publication. Nothing there was overwritten.")
                    }
                    throw error
                }
                publishedIndices.append(index)
                try matchingImportHook(.published(index))
            }
            try matchingImportHook(.beforeCommit)
            try Task.checkCancellation()
            for original in originalsPrepared { try SourceRemovalVerification.validate(original.held, matches: original.expected) }
            for output in outputs {
                guard try regularIdentity(output.destination) == output.identity else {
                    throw AppError.transferFailed("A published replacement changed before commit.")
                }
                try SourceRemovalVerification.validate(output.destination, matches: output.expected)
            }
            // Guard-only RAW inputs return via rename: bytes, inode and date survive.
            for index in heldIndices.reversed() where !originalsPrepared[index].replaced {
                let original = originalsPrepared[index]
                try moveExclusively(from: original.held, to: original.destination)
                heldIndices.removeAll { $0 == index }
            }
        } catch {
            let failure = error
            // Revoke only our unchanged output. A replacement or edited inode is
            // restored exclusively or retained; never unlink a concurrently edited path.
            for index in publishedIndices.reversed() {
                let output = outputs[index]
                let quarantine = recovery.appendingPathComponent("rollback-output-\(index)")
                do {
                    try moveExclusively(from: output.destination, to: quarantine)
                    if try regularIdentity(quarantine) == output.identity,
                       fileManager.contentsEqual(atPath: quarantine.path, andPath: output.expected.path) {
                        try fileManager.removeItem(at: quarantine)
                    } else {
                        retainRecovery = true
                        try moveExclusively(from: quarantine, to: output.destination)
                    }
                } catch { retainRecovery = true }
            }
            for index in heldIndices.reversed() {
                let original = originalsPrepared[index]
                do { try moveExclusively(from: original.held, to: original.destination) }
                catch { retainRecovery = true }
            }
            if retainRecovery {
                throw AppError.recoveryRequired("Replacement stopped; concurrent edits were not overwritten. Recover retained files at \(recovery.path). Cause: \(failure.localizedDescription)")
            }
            do { try matchingRecoveryRemoval(recovery) }
            catch {
                throw AppError.recoveryRequired("Replacement stopped and originals were preserved or restored, but recovery folder cleanup failed. Inspect retained files at \(recovery.path) before retrying. Cause: \(failure.localizedDescription). Cleanup: \(error.localizedDescription)")
            }
            throw failure
        }
        // Publication has committed. A cleanup failure retains the remaining old
        // originals; do not attempt a partial rollback after deleting any backup.
        for index in heldIndices {
            do { try fileManager.removeItem(at: originalsPrepared[index].held) }
            catch {
                throw AppError.recoveryRequired("Replacement was published, but original backup cleanup failed. Retained files: \(recovery.path)")
            }
        }
        do { try matchingRecoveryRemoval(recovery) }
        catch {
            throw AppError.recoveryRequired("Replacement was published, but recovery folder cleanup failed. Inspect retained files at \(recovery.path) before retrying. Cause: \(error.localizedDescription)")
        }
    }

    private struct FileIdentity: Equatable { let device: dev_t; let inode: ino_t }
    private func regularIdentity(_ url: URL) throws -> FileIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw AppError.transferFailed("Byte-matched replacement requires regular files without symbolic or hard links.")
        }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private func moveExclusively(from source: URL, to destination: URL) throws {
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        guard result != 0 else { return }
        let errorCode = errno
        if let code = POSIXErrorCode(rawValue: errorCode) {
            throw POSIXError(code)
        }
        throw CocoaError(.fileWriteUnknown)
    }

    private func importFile(
        from localURL: URL,
        as file: SyncFile,
        preserveDate: Bool,
        verifySize: Bool,
        replaceExisting: Bool
    ) throws {
        let destination = try safeURL(for: file.relativePath)
        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if !replaceExisting, fileManager.fileExists(atPath: destination.path) {
            throw AppError.transferFailed("A file already exists at \(file.relativePath).")
        }
        let staging = directory.appendingPathComponent(".aagedal-sync-\(UUID().uuidString).part")
        do {
            try fileManager.copyItem(at: localURL, to: staging)
            let localArrivalTime = Date()
            if verifySize {
                let attributes = try fileManager.attributesOfItem(atPath: staging.path)
                let copiedSize = (attributes[.size] as? NSNumber)?.int64Value ?? -1
                guard copiedSize == file.size else {
                    throw AppError.transferFailed(
                        "Size verification failed for \(file.relativePath): expected \(file.size) bytes, copied \(copiedSize) bytes."
                    )
                }
            }
            // Keep this on the hidden staging file, before either move or replacement.
            // Touching the visible file later can leave a watcher's sort order stale.
            try fileManager.setAttributes(
                [.modificationDate: preserveDate ? file.modifiedAt : localArrivalTime],
                ofItemAtPath: staging.path
            )
            if replaceExisting, fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fileManager.moveItem(at: staging, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            if !replaceExisting, fileManager.fileExists(atPath: destination.path) {
                throw AppError.transferFailed("A file already exists at \(file.relativePath).")
            }
            throw error
        }
    }

    func deleteFile(_ file: SyncFile, ifOlderThan cutoff: Date) async throws -> Bool {
        try await deleteFilesTransactionally(
            [file],
            ifOlderThan: cutoff,
            matching: FileFilter(preset: .all, includeHiddenFiles: true)
        ) == 1
    }

    func deleteFilesTransactionally(
        _ files: [SyncFile],
        ifOlderThan cutoff: Date,
        matching filter: FileFilter
    ) async throws -> Int {
        guard let primary = files.first else { return 0 }
        guard filter.includesFileType(path: primary.relativePath) else { return 0 }
        if files.count > 1 {
            guard files.count == 2,
                  MetadataWriter.usesXMPSidecar(for: primary.relativePath),
                  files[1].relativePath == MetadataWriter.sidecarRelativePath(for: primary.relativePath) else {
                throw AppError.transferFailed("A cleanup output group contained an invalid companion path.")
            }
        }

        var targets: [URL] = []
        for file in files {
            let target = try safeURL(for: file.relativePath)
            guard fileManager.fileExists(atPath: target.path) else { return 0 }
            let resolvedTarget = target.resolvingSymlinksInPath()
            guard resolvedTarget.path.hasPrefix(rootURL.path + "/") else {
                throw AppError.transferFailed("A target path attempted to leave its selected folder.")
            }
            let values = try target.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            )
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let modifiedAt = values.contentModificationDate,
                  modifiedAt < cutoff else { return 0 }
            targets.append(target)
        }

        try deleteCleanupGroup(
            sources: targets,
            holdings: targets.map(holdingURLFactory),
            labels: files.map(\.relativePath)
        )
        return files.count
    }

    private func deleteCleanupGroup(
        sources: [URL],
        holdings: [URL],
        labels: [String]
    ) throws {
        var stagedCount = 0
        do {
            for index in sources.indices {
                try fileManager.moveItem(at: sources[index], to: holdings[index])
                stagedCount += 1
            }
        } catch {
            var restoreFailures: [String] = []
            for index in (0..<stagedCount).reversed() {
                do { try fileManager.moveItem(at: holdings[index], to: sources[index]) }
                catch { restoreFailures.append(labels[index]) }
            }
            if !restoreFailures.isEmpty {
                throw AppError.transferFailed(
                    "Cleanup staging failed, and rollback could not restore: \(restoreFailures.joined(separator: ", "))."
                )
            }
            throw error
        }

        guard sources.count == 2 else {
            do {
                try holdingRemoval(holdings[0])
            } catch {
                do { try fileManager.moveItem(at: holdings[0], to: sources[0]) }
                catch {
                    throw AppError.transferFailed(
                        "Cleanup deletion failed, and \(labels[0]) could not be restored. Deletion error: \(error.localizedDescription)"
                    )
                }
                throw error
            }
            return
        }

        // Remove the small companion first and retain a temporary copy until
        // the primary has also been removed. This lets a later primary failure
        // restore the complete group without duplicating a potentially large RAW.
        let companionBackup = fileManager.temporaryDirectory.appendingPathComponent(
            ".aagedal-sync-\(UUID().uuidString).rollback"
        )
        defer { try? fileManager.removeItem(at: companionBackup) }
        do {
            try fileManager.copyItem(at: holdings[1], to: companionBackup)
        } catch {
            var restoreFailures: [String] = []
            for index in holdings.indices.reversed() {
                do { try fileManager.moveItem(at: holdings[index], to: sources[index]) }
                catch { restoreFailures.append(labels[index]) }
            }
            if !restoreFailures.isEmpty {
                throw AppError.transferFailed(
                    "Cleanup preparation failed, and rollback could not restore: \(restoreFailures.joined(separator: ", "))."
                )
            }
            throw error
        }

        do {
            try holdingRemoval(holdings[1])
            try holdingRemoval(holdings[0])
        } catch {
            let deletionError = error
            var restoreFailures: [String] = []
            if fileManager.fileExists(atPath: holdings[0].path) {
                do { try fileManager.moveItem(at: holdings[0], to: sources[0]) }
                catch { restoreFailures.append(labels[0]) }
            }
            if fileManager.fileExists(atPath: holdings[1].path) {
                do { try fileManager.moveItem(at: holdings[1], to: sources[1]) }
                catch { restoreFailures.append(labels[1]) }
            } else {
                do { try fileManager.copyItem(at: companionBackup, to: sources[1]) }
                catch { restoreFailures.append(labels[1]) }
            }
            if !restoreFailures.isEmpty {
                throw AppError.transferFailed(
                    "Cleanup deletion failed, and rollback could not restore: \(restoreFailures.joined(separator: ", ")). Deletion error: \(deletionError.localizedDescription)"
                )
            }
            throw AppError.transferFailed(
                "Cleanup deletion failed, so the complete output group was restored. Deletion error: \(deletionError.localizedDescription)"
            )
        }
    }

    func removeFile(_ file: SyncFile) async throws {
        let source = try safeURL(for: file.relativePath)
        guard fileManager.fileExists(atPath: source.path) else { return }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AppError.transferFailed("Only regular source files can be moved to the processed folder.")
        }
        try fileManager.removeItem(at: source)
    }

    func removeFilesTransactionally(_ files: [SyncFile]) async throws {
        try await removeFilesTransactionally(files, expectedContents: nil)
    }

    func removeFilesTransactionally(_ files: [SyncFile], matching contents: [URL]) async throws {
        try await removeFilesTransactionally(files, expectedContents: contents)
    }

    private func removeFilesTransactionally(_ files: [SyncFile], expectedContents: [URL]?) async throws {
        precondition(expectedContents == nil || expectedContents?.count == files.count)
        let sources = try files.map { file -> URL in
            let source = try safeURL(for: file.relativePath)
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw AppError.transferFailed("Only regular source files can be moved to the processed folder.")
            }
            return source
        }
        let staged = sources.map(holdingURLFactory)
        try await TransactionalRemoval.stageAndDelete(
            sources: sources,
            holdings: staged,
            labels: files.map(\.relativePath),
            move: { source, destination in
                try fileManager.moveItem(at: source, to: destination)
            },
            delete: { holding in try fileManager.removeItem(at: holding) },
            validateStaged: { holdings in
                guard let expectedContents else { return }
                for (holding, expected) in zip(holdings, expectedContents) {
                    try SourceRemovalVerification.validate(holding, matches: expected)
                }
            }
        )
    }

    private func safeURL(for relativePath: String) throws -> URL {
        guard PathSafety.isSafeRelativePath(relativePath) else {
            throw AppError.transferFailed("A file contained an unsafe relative path and was skipped.")
        }
        let root = rootURL
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            throw AppError.transferFailed("A file path attempted to leave its selected folder.")
        }

        var existingComponent = root
        for component in relativePath.split(separator: "/") {
            existingComponent.appendPathComponent(String(component))
            if (try? fileManager.destinationOfSymbolicLink(atPath: existingComponent.path)) != nil {
                throw AppError.transferFailed(
                    "A file path contained a symbolic link and was rejected: \(relativePath)"
                )
            }
            if !fileManager.fileExists(atPath: existingComponent.path) { break }
        }

        let resolvedParent = candidate.deletingLastPathComponent().resolvingSymlinksInPath()
        guard resolvedParent == root || resolvedParent.path.hasPrefix(root.path + "/") else {
            throw AppError.transferFailed("A file path attempted to leave its selected folder through a symbolic link.")
        }
        return candidate
    }
}

struct JobResetResult: Equatable, Sendable {
    let deletedFiles: Int
    let downloadFolderPath: String
}

struct JobResetPreview: Equatable, Sendable {
    let filesToDelete: Int
    let downloadFolderPath: String
    let deletesWholeManagedFolder: Bool
}

struct JobResetReview: Equatable, Sendable {
    let job: SyncJob
    let preview: JobResetPreview
}

struct JobResetFileOperations: Sendable {
    let createDirectory: @Sendable (URL, Bool) throws -> Void
    let moveItem: @Sendable (URL, URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void

    static let live = JobResetFileOperations(
        createDirectory: { url, intermediate in
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: intermediate
            )
        },
        moveItem: { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        },
        removeItem: { url in
            try FileManager.default.removeItem(at: url)
        }
    )
}

actor JobResetService {
    private struct ResetPlan {
        let rootURL: URL
        let items: [URL]
        let fileCount: Int
        let manifestPaths: Set<String>
    }

    private let downloadManifestRepository: DownloadManifestRepository
    private let fileOperations: JobResetFileOperations
    private let planningHook: (@Sendable (SyncJob) async throws -> Void)?

    init(
        downloadManifestRepository: DownloadManifestRepository = DownloadManifestRepository(),
        fileOperations: JobResetFileOperations = .live,
        planningHook: (@Sendable (SyncJob) async throws -> Void)? = nil
    ) {
        self.downloadManifestRepository = downloadManifestRepository
        self.fileOperations = fileOperations
        self.planningHook = planningHook
    }

    static func validationMessage(for job: SyncJob) -> String? {
        guard job.direction != .bidirectional else {
            return "Reset Job is unavailable for two-way jobs because there is no single download folder."
        }
        guard let destination = job.destinationEndpoint, destination.kind == .local else {
            return "Reset Job requires a local download destination."
        }

        let destinationURL = URL(fileURLWithPath: destination.localPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let downloadURL = job.usesManagedFolderStructure
            ? destinationURL.appendingPathComponent(ManagedOutputFolder.syncedFiles.directoryName, isDirectory: true)
            : destinationURL
        guard isAcceptableResetRoot(downloadURL) else {
            return "Reset Job refuses to clear a filesystem root or the current user's home folder. Choose a dedicated download folder instead."
        }

        if let source = job.sourceEndpoint, source.kind == .local {
            let sourceURL = URL(fileURLWithPath: source.localPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            if foldersOverlap(sourceURL, downloadURL) {
                return "Reset Job is unavailable because the local source and download folders overlap."
            }
        }
        return nil
    }

    func preview(for job: SyncJob) async throws -> JobResetPreview {
        let plan = try await makeResetPlan(for: job)
        return JobResetPreview(
            filesToDelete: plan.fileCount,
            downloadFolderPath: plan.rootURL.path,
            deletesWholeManagedFolder: job.usesManagedFolderStructure
        )
    }

    func resetDownloads(for job: SyncJob) async throws -> JobResetResult {
        let plan = try await makeResetPlan(for: job)
        let rootURL = plan.rootURL
        guard let destinationEndpoint = job.destinationEndpoint else {
            throw AppError.invalidConfiguration("Reset Job requires a one-way job.")
        }
        guard !plan.items.isEmpty else {
            try await downloadManifestRepository.remove(
                relativePaths: plan.manifestPaths,
                jobID: job.id,
                destinationEndpoint: destinationEndpoint
            )
            return JobResetResult(deletedFiles: 0, downloadFolderPath: rootURL.path)
        }

        let holdingURL = rootURL.appendingPathComponent(
            ".aagedal-sync-reset-\(UUID().uuidString).trash",
            isDirectory: true
        )
        try fileOperations.createDirectory(holdingURL, false)
        var movedItems: [(original: URL, held: URL)] = []
        do {
            for item in plan.items {
                let relativePath = String(item.path.dropFirst(rootURL.path.count + 1))
                let held = holdingURL.appendingPathComponent(relativePath)
                try fileOperations.createDirectory(held.deletingLastPathComponent(), true)
                try fileOperations.moveItem(item, held)
                movedItems.append((item, held))
            }
        } catch {
            var rollbackFailures: [String] = []
            for item in movedItems.reversed() {
                do {
                    try fileOperations.moveItem(item.held, item.original)
                } catch {
                    rollbackFailures.append(item.original.lastPathComponent)
                }
            }
            if !rollbackFailures.isEmpty {
                throw AppError.recoveryRequired(
                    "The download reset failed, and rollback could not restore: \(rollbackFailures.joined(separator: ", ")). Recovery files were retained at: \(holdingURL.path)."
                )
            }
            try? fileOperations.removeItem(holdingURL)
            throw error
        }

        do {
            try fileOperations.removeItem(holdingURL)
        } catch {
            throw AppError.recoveryRequired(
                "The downloads were isolated but could not be fully deleted. A hidden reset folder remains inside \(rootURL.path). \(error.localizedDescription)"
            )
        }
        try await downloadManifestRepository.remove(
            relativePaths: plan.manifestPaths,
            jobID: job.id,
            destinationEndpoint: destinationEndpoint
        )
        return JobResetResult(deletedFiles: plan.fileCount, downloadFolderPath: rootURL.path)
    }

    private func makeResetPlan(for job: SyncJob) async throws -> ResetPlan {
        try await planningHook?(job)
        try Task.checkCancellation()
        if let message = Self.validationMessage(for: job) {
            throw AppError.invalidConfiguration(message)
        }
        guard let destination = job.destinationEndpoint else {
            throw AppError.invalidConfiguration("Reset Job requires a one-way job.")
        }

        let access = try BookmarkAccess(endpoint: destination)
        let rootURL: URL
        if job.usesManagedFolderStructure {
            let candidate = access.url.appendingPathComponent(
                ManagedOutputFolder.syncedFiles.directoryName,
                isDirectory: true
            )
            if FileManager.default.fileExists(atPath: candidate.path) {
                rootURL = try ManagedOutputFolder.syncedFiles.url(inside: access.url, createIfNeeded: false)
            } else {
                rootURL = candidate.standardizedFileURL
            }
        } else {
            rootURL = access.url.standardizedFileURL.resolvingSymlinksInPath()
        }
        guard Self.isAcceptableResetRoot(rootURL) else {
            throw AppError.invalidConfiguration(
                "Reset Job refuses to clear a filesystem root or the current user's home folder."
            )
        }

        let fileManager = FileManager.default
        let manifestPaths = try await downloadManifestRepository.relativePaths(
            jobID: job.id,
            destinationEndpoint: destination
        )
        if job.usesManagedFolderStructure, !fileManager.fileExists(atPath: rootURL.path) {
            return ResetPlan(rootURL: rootURL, items: [], fileCount: 0, manifestPaths: manifestPaths)
        }
        let children = try fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        )
        // A managed folder is wholly owned by the job, but retained originals
        // still require recovery. Neither reset mode may delete them or clear
        // their download history before the user resolves the failed operation.
        if let recovery = children.first(where: { LocalEndpointSession.isRecoveryArtifact(named: $0.lastPathComponent) }) {
            throw AppError.recoveryRequired(
                "A recovery folder from an earlier operation remains at \(recovery.path). Reconcile the retained files before retrying Reset Job so retained files and download history are preserved."
            )
        }
        if job.usesManagedFolderStructure {
            let fileCount = children.reduce(into: 0) { count, child in
                count += Self.fileCount(at: child, fileManager: fileManager)
            }
            return ResetPlan(
                rootURL: rootURL,
                items: children,
                fileCount: fileCount,
                manifestPaths: manifestPaths
            )
        }

        guard !manifestPaths.isEmpty || children.isEmpty else {
            throw AppError.invalidConfiguration(
                "This ordinary download folder has no ownership manifest. Reset Job will not delete its contents. Move the job to the managed Synced Files structure, or remove the files manually."
            )
        }
        let items = try manifestPaths.sorted().compactMap { relativePath -> URL? in
            let url = try Self.safeManifestURL(for: relativePath, rootURL: rootURL, fileManager: fileManager)
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, values.isDirectory != true else {
                throw AppError.transferFailed(
                    "The owned download path is no longer a regular file and was not deleted: \(relativePath)"
                )
            }
            return url
        }
        return ResetPlan(
            rootURL: rootURL,
            items: items,
            fileCount: items.count,
            manifestPaths: manifestPaths
        )
    }

    private static func safeManifestURL(
        for relativePath: String,
        rootURL: URL,
        fileManager: FileManager
    ) throws -> URL {
        guard PathSafety.isSafeRelativePath(relativePath) else {
            throw AppError.transferFailed("The download manifest contained an unsafe path.")
        }
        let candidate = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.path.hasPrefix(rootURL.path + "/") else {
            throw AppError.transferFailed("The download manifest attempted to leave its selected folder.")
        }
        var componentURL = rootURL
        for component in relativePath.split(separator: "/") {
            componentURL.appendPathComponent(String(component))
            if (try? fileManager.destinationOfSymbolicLink(atPath: componentURL.path)) != nil {
                throw AppError.transferFailed(
                    "The owned download path now contains a symbolic link and was not deleted: \(relativePath)"
                )
            }
            if !fileManager.fileExists(atPath: componentURL.path) { break }
        }
        return candidate
    }

    private static func isAcceptableResetRoot(_ url: URL) -> Bool {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let home = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL
            .resolvingSymlinksInPath()
        return resolved.path != "/" && resolved != home
    }

    private static func foldersOverlap(_ first: URL, _ second: URL) -> Bool {
        first == second
            || first.path.hasPrefix(second.path + "/")
            || second.path.hasPrefix(first.path + "/")
    }

    private static func fileCount(at url: URL, fileManager: FileManager) -> Int {
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           values.isRegularFile == true || values.isSymbolicLink == true {
            return 1
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { return 0 }
        var count = 0
        while let child = enumerator.nextObject() as? URL {
            guard let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
                continue
            }
            if values.isRegularFile == true || values.isSymbolicLink == true { count += 1 }
        }
        return count
    }
}
