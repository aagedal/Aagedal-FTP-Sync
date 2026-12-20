import Foundation

enum SyncDirection: String, Codable, CaseIterable, Identifiable, Sendable {
    case leftToRight
    case rightToLeft
    case bidirectional

    var id: String { rawValue }
    var title: String {
        switch self {
        case .leftToRight: "Left → Right"
        case .rightToLeft: "Right → Left"
        case .bidirectional: "Two-way"
        }
    }
    var symbol: String {
        switch self {
        case .leftToRight: "arrow.right"
        case .rightToLeft: "arrow.left"
        case .bidirectional: "arrow.left.arrow.right"
        }
    }
}

enum FilterPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case all
    case allMedia
    case jpeg
    case raw
    case photos
    case video
    case audio
    case custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All files"
        case .allMedia: "All Media"
        case .jpeg: "JPEG"
        case .raw: "Camera RAW"
        case .photos: "All photos"
        case .video: "Video"
        case .audio: "Audio"
        case .custom: "Custom extensions"
        }
    }

    var extensions: Set<String>? {
        switch self {
        case .all: return nil
        case .allMedia:
            return (FilterPreset.photos.extensions ?? [])
                .union(FilterPreset.video.extensions ?? [])
                .union(FilterPreset.audio.extensions ?? [])
        case .jpeg: return ["jpg", "jpeg"]
        case .raw: return ["3fr", "arw", "cr2", "cr3", "dng", "erf", "fff", "iiq", "kdc", "mef", "mos", "mrw", "nef", "nrw", "orf", "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "x3f"]
        case .photos:
            return Set(["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff"] + Array(FilterPreset.raw.extensions ?? []))
        case .video: return ["3gp", "avi", "m2ts", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "mxf", "webm"]
        case .audio: return ["aac", "aif", "aiff", "alac", "bwf", "caf", "flac", "m4a", "mp3", "oga", "ogg", "opus", "wav", "wave", "wma"]
        case .custom: return []
        }
    }
}

struct FileFilter: Codable, Hashable, Sendable {
    var preset: FilterPreset = .photos
    var customExtensions = "jpg, jpeg, png, heic, dng, cr2, cr3, nef, arw, raf"
    var includeHiddenFiles = false
    var recentHours: Int? = nil
    // Optional to preserve jobs and export packages saved before filename filtering.
    var photographerInitials: String? = nil
    // Existing jobs retain their fixed initials unless the user explicitly opts in.
    var useMetadataProgrammingPhotographers: Bool? = nil
    // Run-local snapshot; never persist a list derived from mutable programming.
    var resolvedProgrammingPrefixes: [String]? = nil
    var excludedFilenamePrefixes: String? = nil
    var excludedFilenameSuffixes: String? = nil
    var ignoreAFTPSyncUploads: Bool? = nil
    // Optional so jobs and export packages saved earlier keep syncing _aftp_edited files unless enabled.
    var ignoreAFTPEditedFiles: Bool? = nil
    // Optional opt-in: skip downloading originals when a matching _aftp_edited JPEG already exists on source.
    var skipOriginalsWithAFTPEditedSibling: Bool? = nil
    // Optional so jobs and export packages saved earlier keep syncing sub-folders.
    var ignoreSubfolders: Bool? = nil

    var ignoresAFTPSyncUploads: Bool {
        get { ignoreAFTPSyncUploads ?? false }
        set { ignoreAFTPSyncUploads = newValue }
    }

    var ignoresAFTPEditedFiles: Bool {
        get { ignoreAFTPEditedFiles ?? false }
        set { ignoreAFTPEditedFiles = newValue ? true : nil }
    }

    var skipsOriginalsWithAFTPEditedSibling: Bool {
        get { skipOriginalsWithAFTPEditedSibling ?? false }
        set { skipOriginalsWithAFTPEditedSibling = newValue ? true : nil }
    }

    var ignoresSubfolders: Bool {
        get { ignoreSubfolders ?? false }
        set { ignoreSubfolders = newValue ? true : nil }
    }

    var usesMetadataProgrammingPhotographers: Bool {
        get { useMetadataProgrammingPhotographers ?? false }
        set { useMetadataProgrammingPhotographers = newValue ? true : nil }
    }

    func filenameFilterValues(_ value: String?) -> [String] {
        (value ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }.filter { !$0.isEmpty }
    }

    func includesFilename(path: String) -> Bool {
        if ignoresSubfolders, path.contains("/") { return false }
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.uppercased()
        let syncSuffix = UploadNaming.standardSuffix.uppercased()
        let editedSuffix = MetadataAutoDraftSettings.standardEditedSuffix.uppercased()
        if ignoresAFTPSyncUploads, stem.hasSuffix(syncSuffix) { return false }
        if ignoresAFTPEditedFiles,
           (stem.hasSuffix(editedSuffix) || stem.hasSuffix(editedSuffix + syncSuffix)) {
            return false
        }
        if filenameFilterValues(excludedFilenamePrefixes).contains(where: { stem.hasPrefix($0) }) { return false }
        if filenameFilterValues(excludedFilenameSuffixes).contains(where: { stem.hasSuffix($0) }) { return false }
        if usesMetadataProgrammingPhotographers {
            // An unresolved or empty programmed day must never become "all files".
            guard let prefixes = resolvedProgrammingPrefixes else { return false }
            return prefixes.contains { stem.hasPrefix($0) }
        }
        let initials = filenameFilterValues(photographerInitials)
        // Match the photographer library's camera-prefix convention.
        return initials.isEmpty || initials.contains { stem.hasPrefix($0) }
    }

    var allowedExtensions: Set<String>? {
        if preset != .custom { return preset.extensions }
        let values = customExtensions
            .components(separatedBy: CharacterSet(charactersIn: ",; \n\t"))
            .map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }
        return Set(values)
    }

    func includesFileType(path: String) -> Bool {
        guard includesFilename(path: path) else { return false }
        if !includeHiddenFiles, path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return false }
        guard let allowedExtensions else { return true }
        let lexicalPath = path as NSString
        let ext: String
        switch lexicalPath.lastPathComponent {
        case "", ".", "..":
            // Preserve the old current-directory resolution for directory-only
            // inputs. Valid scanner filenames never take this fallback.
            ext = URL(fileURLWithPath: path).pathExtension
        default:
            // A file extension is lexical: constructing a relative file URL asks
            // Foundation to resolve the working directory for every scanned file.
            ext = lexicalPath.pathExtension
        }
        return allowedExtensions.contains(ext.lowercased())
    }

    func includes(path: String, modifiedAt: Date, now: Date = Date()) -> Bool {
        guard includesFileType(path: path) else { return false }
        if let recentHours, modifiedAt < now.addingTimeInterval(-Double(recentHours) * 3_600) {
            return false
        }
        return true
    }
}

// Keep the per-run prefix snapshot out of job/configuration packages. The optional
// opt-in key also preserves the fixed-initials behavior of older saved filters.
extension FileFilter {
    private enum CodingKeys: String, CodingKey {
        case preset, customExtensions, includeHiddenFiles, recentHours
        case photographerInitials, useMetadataProgrammingPhotographers
        case excludedFilenamePrefixes, excludedFilenameSuffixes, ignoreAFTPSyncUploads
        case ignoreAFTPEditedFiles, skipOriginalsWithAFTPEditedSibling
        case ignoreSubfolders
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        preset = try container.decode(FilterPreset.self, forKey: .preset)
        customExtensions = try container.decode(String.self, forKey: .customExtensions)
        includeHiddenFiles = try container.decode(Bool.self, forKey: .includeHiddenFiles)
        recentHours = try container.decodeIfPresent(Int.self, forKey: .recentHours)
        photographerInitials = try container.decodeIfPresent(String.self, forKey: .photographerInitials)
        useMetadataProgrammingPhotographers = try container.decodeIfPresent(Bool.self, forKey: .useMetadataProgrammingPhotographers)
        excludedFilenamePrefixes = try container.decodeIfPresent(String.self, forKey: .excludedFilenamePrefixes)
        excludedFilenameSuffixes = try container.decodeIfPresent(String.self, forKey: .excludedFilenameSuffixes)
        ignoreAFTPSyncUploads = try container.decodeIfPresent(Bool.self, forKey: .ignoreAFTPSyncUploads)
        ignoreAFTPEditedFiles = try container.decodeIfPresent(Bool.self, forKey: .ignoreAFTPEditedFiles)
        skipOriginalsWithAFTPEditedSibling = try container.decodeIfPresent(Bool.self, forKey: .skipOriginalsWithAFTPEditedSibling)
        ignoreSubfolders = try container.decodeIfPresent(Bool.self, forKey: .ignoreSubfolders)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(preset, forKey: .preset)
        try container.encode(customExtensions, forKey: .customExtensions)
        try container.encode(includeHiddenFiles, forKey: .includeHiddenFiles)
        try container.encodeIfPresent(recentHours, forKey: .recentHours)
        try container.encodeIfPresent(photographerInitials, forKey: .photographerInitials)
        try container.encodeIfPresent(useMetadataProgrammingPhotographers, forKey: .useMetadataProgrammingPhotographers)
        try container.encodeIfPresent(excludedFilenamePrefixes, forKey: .excludedFilenamePrefixes)
        try container.encodeIfPresent(excludedFilenameSuffixes, forKey: .excludedFilenameSuffixes)
        try container.encodeIfPresent(ignoreAFTPSyncUploads, forKey: .ignoreAFTPSyncUploads)
        try container.encodeIfPresent(ignoreAFTPEditedFiles, forKey: .ignoreAFTPEditedFiles)
        try container.encodeIfPresent(skipOriginalsWithAFTPEditedSibling, forKey: .skipOriginalsWithAFTPEditedSibling)
        try container.encodeIfPresent(ignoreSubfolders, forKey: .ignoreSubfolders)
    }
}

/// Fast lookup of source directories that already contain `_aftp_edited` JPEG outputs,
/// used when `FileFilter.skipsOriginalsWithAFTPEditedSibling` is enabled.
struct AFTPEditedSiblingIndex: Sendable {
    private static let jpegExtensions: Set<String> = ["jpg", "jpeg"]
    private static let photoOrSidecarExtensions: Set<String> =
        (FilterPreset.photos.extensions ?? []).union(["xmp"])
    private static let editedSuffixUpper = MetadataAutoDraftSettings.standardEditedSuffix.uppercased()
    private static let syncSuffixUpper = UploadNaming.standardSuffix.uppercased()

    private let editedTargets: Set<String>

    init(sourcePaths: some Sequence<String>) {
        var targets: Set<String> = []
        for path in sourcePaths {
            let nsPath = path as NSString
            let filename = nsPath.lastPathComponent as NSString
            let ext = filename.pathExtension.lowercased()
            guard Self.jpegExtensions.contains(ext) else { continue }
            var stem = filename.deletingPathExtension.precomposedStringWithCanonicalMapping.uppercased()
            if stem.hasSuffix(Self.syncSuffixUpper) {
                stem = String(stem.dropLast(Self.syncSuffixUpper.count))
            }
            guard stem.hasSuffix(Self.editedSuffixUpper) else { continue }
            let baseStem = String(stem.dropLast(Self.editedSuffixUpper.count))
            guard !baseStem.isEmpty else { continue }
            let dir = nsPath.deletingLastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
            targets.insert("\(dir)/\(baseStem)")
        }
        self.editedTargets = targets
    }

    var isEmpty: Bool { editedTargets.isEmpty }

    func hasEditedSibling(for relativePath: String) -> Bool {
        guard !editedTargets.isEmpty else { return false }
        let nsPath = relativePath as NSString
        let filename = nsPath.lastPathComponent as NSString
        let extLower = filename.pathExtension.lowercased()
        guard Self.photoOrSidecarExtensions.contains(extLower) else { return false }
        let stem = filename.deletingPathExtension.precomposedStringWithCanonicalMapping.uppercased()
        if stem.hasSuffix(Self.editedSuffixUpper)
            || stem.hasSuffix(Self.editedSuffixUpper + Self.syncSuffixUpper) {
            return false
        }
        let dir = nsPath.deletingLastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
        if editedTargets.contains("\(dir)/\(stem)") {
            return true
        }
        if !extLower.isEmpty, editedTargets.contains("\(dir)/\(stem)_\(extLower.uppercased())") {
            return true
        }
        return false
    }
}

struct UploadNaming: Codable, Hashable, Sendable {
    static let standardSuffix = "_aftpsync"
    static let standardSyncKeyword = "aftp_sync"

    var prefix = ""
    var suffix = ""
    // Missing in older jobs: keep the shared markers off.
    var addStandardSuffix: Bool? = nil
    var addSyncKeyword: Bool? = nil

    var addsStandardSuffix: Bool {
        get { addStandardSuffix ?? false }
        set { addStandardSuffix = newValue }
    }

    var addsSyncKeyword: Bool {
        get { addSyncKeyword ?? false }
        set { addSyncKeyword = newValue ? true : nil }
    }

    var hasFilenameChanges: Bool { !prefix.isEmpty || !suffix.isEmpty || addsStandardSuffix }

    var isEnabled: Bool { hasFilenameChanges || addsSyncKeyword }

    var validationMessage: String? {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        if (prefix + suffix).unicodeScalars.contains(where: { forbidden.contains($0) }) {
            return "Upload prefixes and suffixes cannot contain slashes, colons, or control characters."
        }
        if prefix != prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            || suffix != suffix.trimmingCharacters(in: .whitespacesAndNewlines) {
            return "Remove spaces at the start or end of the upload prefix and suffix."
        }
        return nil
    }

    func relativePath(for original: String) throws -> String {
        if let validationMessage { throw AppError.invalidConfiguration(validationMessage) }
        guard PathSafety.isSafeRelativePath(original) else {
            throw AppError.transferFailed("The upload source has an unsafe filename.")
        }
        let path = original as NSString
        let filename = path.lastPathComponent as NSString
        let ext = filename.pathExtension
        var stem = prefix + filename.deletingPathExtension + suffix
        if addsStandardSuffix, !stem.lowercased().hasSuffix(Self.standardSuffix) {
            stem += Self.standardSuffix
        }
        let renamed = stem + (ext.isEmpty ? "" : "." + ext)
        let directory = path.deletingLastPathComponent
        let result = directory.isEmpty ? renamed : directory + "/" + renamed
        guard PathSafety.isSafeServerName(renamed), renamed.utf8.count <= 255,
              !PathSafety.isInternalStagingPath(result) else {
            throw AppError.transferFailed("The upload filename is reserved, unsafe, or longer than 255 bytes: \(renamed)")
        }
        return result
    }
}

struct TargetCleanup: Codable, Hashable, Sendable {
    var olderThanHours: Int = 2
}

enum ProcessedFilesLocation: String, Codable, CaseIterable, Identifiable, Sendable {
    case customFolder
    case processedSubfolder

    var id: Self { self }

    var title: String {
        switch self {
        case .customFolder: "Custom Folder"
        case .processedSubfolder: "Processed sub-folder"
        }
    }
}

enum ManagedOutputFolder: Sendable {
    case syncedFiles
    case processedFiles
    case autoEdited

    var directoryName: String {
        switch self {
        case .syncedFiles: "Synced Files"
        case .processedFiles: "Processed Files"
        case .autoEdited: "Auto Edited"
        }
    }

    func url(
        inside selectedRoot: URL,
        createIfNeeded: Bool,
        fileManager: FileManager = .default
    ) throws -> URL {
        let root = selectedRoot.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(directoryName, isDirectory: true).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            throw AppError.transferFailed("The managed folder structure attempted to leave its selected main folder.")
        }

        if fileManager.fileExists(atPath: candidate.path) {
            let values = try candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw AppError.transferFailed("The managed folder \(directoryName) cannot be a symbolic link.")
            }
            guard values.isDirectory == true else {
                throw AppError.transferFailed("The main folder already contains a file named \(directoryName).")
            }
        } else if createIfNeeded {
            try fileManager.createDirectory(at: candidate, withIntermediateDirectories: false)
        } else {
            throw AppError.invalidConfiguration("The managed folder \(directoryName) has not been created yet.")
        }

        let resolvedCandidate = candidate.resolvingSymlinksInPath()
        guard resolvedCandidate.path.hasPrefix(root.path + "/") else {
            throw AppError.transferFailed("The managed folder \(directoryName) attempted to leave its selected main folder.")
        }
        return resolvedCandidate
    }
}

struct SyncJob: Codable, Identifiable, Hashable, Sendable {
    var hasMetadataProgramming: Bool {
        guard let metadataAutomation else { return false }
        return !metadataAutomation.clips.isEmpty || !metadataAutomation.photographerTracks.isEmpty
            || !metadataAutomation.photographers.isEmpty
    }

    /// Freeze the selected programming day's camera prefixes for one sync or preview.
    /// Day tracks are the user's explicit selection; overlapping clips retain legacy
    /// programming whose track rows have not yet been inferred and saved.
    func fileFilterForProgrammingDay(_ day: Date, calendar: Calendar = .current) -> FileFilter {
        var result = filter
        guard result.usesMetadataProgrammingPhotographers else { return result }
        let selectedIDs = Set(metadataAutomation?.photographerIDs(on: day, calendar: calendar) ?? [])
        let prefixes = metadataAutomation?.photographers
            .filter { selectedIDs.contains($0.id) }
            .flatMap(\.normalizedPrefixes) ?? []
        result.resolvedProgrammingPrefixes = Array(Set(prefixes)).sorted()
        return result
    }

    /// Existing destination files may belong to earlier programming days. Reprocess
    /// and local cleanup consider every photographer still referenced by a track or
    /// clip, rather than only the day on which those operations are requested.
    func fileFilterForProgrammedHistory() -> FileFilter {
        var result = filter
        guard result.usesMetadataProgrammingPhotographers else { return result }
        let selectedIDs = Set(metadataAutomation?.photographerTracks.map(\.photographerID) ?? [])
            .union(metadataAutomation?.clips.map(\.photographerID) ?? [])
        let prefixes = metadataAutomation?.photographers
            .filter { selectedIDs.contains($0.id) }
            .flatMap(\.normalizedPrefixes) ?? []
        result.resolvedProgrammingPrefixes = Array(Set(prefixes)).sorted()
        return result
    }

    var id = UUID()
    var name = "Newsroom photos"
    var left = Endpoint.remote
    var right = Endpoint.local
    var direction = SyncDirection.leftToRight
    var filter = FileFilter()
    var intervalSeconds: Double = 5
    var isEnabled = true
    // Optional so jobs saved by earlier versions can inherit their previous enabled state.
    var startOnAppLaunch: Bool? = true
    // Optional so jobs saved by earlier versions keep the cumulative counter behavior.
    var latestSessionTransferCountOnly: Bool? = false
    var preserveModificationDates = true
    var verifyFileSizes = true
    // Optional so jobs saved by earlier versions retain metadata-only comparisons.
    var verifyMatchingFileContents: Bool? = false
    // Missing in older jobs: preserve case variants as separate downloads.
    var overwriteCaseVariantDownloads: Bool? = nil
    var uploadNaming: UploadNaming? = nil
    var targetCleanup: TargetCleanup? = nil
    // Optional so jobs saved by earlier versions continue to decode.
    var processedFolder: Endpoint? = nil
    // Optional so 2.5 jobs with a processed folder retain the custom-folder behavior.
    var processedFilesLocation: ProcessedFilesLocation? = nil
    // Optional so jobs saved before 2.6 retain their flat processed-folder behavior.
    var sortProcessedFilesByPhotographer: Bool? = nil
    // Optional so jobs saved by earlier versions continue to decode.
    var metadataAutomation: MetadataAutomation? = nil
    // Missing in legacy jobs means no frozen processing context has been selected.
    // Never fill this from the current time zone while decoding or reading a job.
    var metadataProcessingTimeZoneIdentifier: String? = nil
    // Optional absence stays off; an explicit persisted policy requires v3.
    var metadataGeocoding: MetadataGeocodingSettings? = nil
    // Optional absence stays off. Model, library and acceptance policy are
    // validated runtime dependencies rather than portable job settings.
    var metadataFaceRecognition: MetadataFaceRecognitionSettings? = nil
    // Optional absence stays off. Writes non-destructive Camera Raw (crs:) draft
    // adjustments when no existing develop edits are present.
    var metadataAutoDraft: MetadataAutoDraftSettings? = nil
    // Optional follow-up job triggered automatically when this job transfers or renders new files.
    var triggeredJobID: UUID? = nil

    var requiresVersion3MetadataConfiguration: Bool {
        metadataGeocoding != nil || metadataFaceRecognition != nil || metadataAutoDraft != nil
            || metadataAutomation?.hasActivatedTemplates == true
    }

    func validateMetadataGeocodingContext() throws {
        try metadataGeocoding?.validate()
        guard metadataGeocoding?.isEnabled == true else { return }
        guard direction != .bidirectional else { throw MetadataGeocodingSettingsError.requiresOneWayJob }
        let target = direction == .leftToRight ? right : left
        guard target.kind == .local else { throw MetadataGeocodingSettingsError.requiresLocalDestination }
    }

    func validateMetadataFaceRecognitionContext() throws {
        try metadataFaceRecognition?.validate()
        guard metadataFaceRecognition != nil else { return }
        guard direction != .bidirectional else {
            throw MetadataFaceRecognitionSettingsError.requiresOneWayJob
        }
        let target = direction == .leftToRight ? right : left
        guard target.kind == .local else {
            throw MetadataFaceRecognitionSettingsError.requiresLocalDestination
        }
    }

    func validateMetadataAutoDraftContext() throws {
        guard let autoDraft = metadataAutoDraft else { return }
        try autoDraft.validate()
        guard direction != .bidirectional else {
            throw MetadataAutoDraftSettingsError.requiresOneWayJob
        }
        let target = direction == .leftToRight ? right : left
        guard target.kind == .local else {
            throw MetadataAutoDraftSettingsError.requiresLocalDestination
        }
        if autoDraft.rendersEditedCopies && autoDraft.renderedLocation == .customFolder {
            guard let renderedFolder = autoDraft.renderedFolder else {
                throw MetadataAutoDraftSettingsError.requiresRenderedFolder
            }
            guard renderedFolder.kind == .local else {
                throw MetadataAutoDraftSettingsError.renderedFolderMustBeLocal
            }
            let renderedPath = renderedFolder.localPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !renderedPath.isEmpty {
                let renderedURL = URL(fileURLWithPath: renderedPath)
                    .standardizedFileURL.resolvingSymlinksInPath()
                var otherEndpoints = [left, right]
                if movesProcessedFiles, effectiveProcessedFilesLocation == .customFolder, let processedFolder {
                    otherEndpoints.append(processedFolder)
                }
                for endpoint in otherEndpoints where endpoint.kind == .local {
                    let endpointPath = endpoint.localPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !endpointPath.isEmpty else { continue }
                    let endpointURL = URL(fileURLWithPath: endpointPath)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    let foldersOverlap = renderedURL == endpointURL
                        || renderedURL.path.hasPrefix(endpointURL.path + "/")
                        || endpointURL.path.hasPrefix(renderedURL.path + "/")
                    guard !foldersOverlap else {
                        throw MetadataAutoDraftSettingsError.renderedFolderOverlapsOtherFolders
                    }
                }
            }
        }
    }

    /// Merges job-local metadata programming profiles and the shared photographer library by ID.
    /// Job-local fields win on conflict, while preserving a library profile's local-only
    /// `disablesAutoDraft` opt-out so a received shared calendar never silently re-enables auto draft.
    static func mergedPhotographers(
        automation: MetadataAutomation?,
        knownPhotographers: [PhotographerProfile]
    ) -> [PhotographerProfile] {
        var byID: [UUID: PhotographerProfile] = [:]
        for profile in knownPhotographers {
            byID[profile.id] = profile
        }
        for var profile in automation?.photographers ?? [] {
            if let libraryProfile = byID[profile.id], libraryProfile.disablesAutoDraft {
                profile.disablesAutoDraft = true
            }
            byID[profile.id] = profile
        }
        return Array(byID.values)
    }

    /// Resolves the longest-prefix matching photographer across job-local metadata
    /// programming profiles and the shared photographer library.
    static func matchingPhotographer(
        for relativePath: String,
        automation: MetadataAutomation?,
        knownPhotographers: [PhotographerProfile] = []
    ) -> PhotographerProfile? {
        let candidates = mergedPhotographers(
            automation: automation,
            knownPhotographers: knownPhotographers
        ).compactMap { photographer -> (PhotographerProfile, Int)? in
            guard let length = photographer.matchingPrefixLength(relativePath: relativePath) else { return nil }
            return (photographer, length)
        }
        return candidates.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }.first?.0
    }

    /// Resolves the longest-prefix matching photographer across job-local metadata
    /// programming profiles and the shared photographer library.
    func matchingPhotographer(
        for relativePath: String,
        knownPhotographers: [PhotographerProfile] = []
    ) -> PhotographerProfile? {
        Self.matchingPhotographer(
            for: relativePath,
            automation: metadataAutomation,
            knownPhotographers: knownPhotographers
        )
    }

    var validatedMetadataProcessingTimeZone: TimeZone? {
        get throws {
            guard let identifier = metadataProcessingTimeZoneIdentifier else { return nil }
            guard !identifier.isEmpty, let zone = TimeZone(identifier: identifier) else {
                throw MetadataTemplateRecordError.invalidSource
            }
            return zone
        }
    }

    func requiredMetadataProcessingTimeZone() throws -> TimeZone {
        guard let zone = try validatedMetadataProcessingTimeZone else {
            throw MetadataTemplateRecordError.invalidSource
        }
        return zone
    }

    /// Save/activation boundaries opt into this requirement; older stored jobs
    /// remain decodable without inventing a processing zone.
    func validateMetadataTemplateActivationContext() throws {
        _ = try validatedMetadataProcessingTimeZone
        if metadataAutomation?.hasActivatedTemplates == true {
            _ = try requiredMetadataProcessingTimeZone()
        }
    }

    var startsOnAppLaunch: Bool {
        get { startOnAppLaunch ?? isEnabled }
        set { startOnAppLaunch = newValue }
    }

    var showsLatestSessionTransferCountOnly: Bool {
        get { latestSessionTransferCountOnly ?? false }
        set { latestSessionTransferCountOnly = newValue }
    }

    var verifiesMatchingFileContents: Bool {
        get { verifyMatchingFileContents ?? false }
        set { verifyMatchingFileContents = newValue }
    }

    var overwritesCaseVariantDownloads: Bool {
        get { overwriteCaseVariantDownloads ?? false }
        set { overwriteCaseVariantDownloads = newValue }
    }

    var supportsCaseVariantDownloads: Bool {
        (direction == .leftToRight && left.kind.isRemote && right.kind == .local)
            || (direction == .rightToLeft && right.kind.isRemote && left.kind == .local)
    }

    var supportsUploadNaming: Bool {
        sourceEndpoint?.kind == .local && destinationEndpoint?.kind.isRemote == true
    }

    var movesProcessedFiles: Bool {
        processedFolder != nil || processedFilesLocation != nil
    }

    var effectiveProcessedFilesLocation: ProcessedFilesLocation {
        processedFilesLocation ?? .customFolder
    }

    var sortsProcessedFilesByPhotographer: Bool {
        get { sortProcessedFilesByPhotographer ?? false }
        set { sortProcessedFilesByPhotographer = newValue }
    }

    var usesManagedFolderStructure: Bool {
        movesProcessedFiles && effectiveProcessedFilesLocation == .processedSubfolder
    }

    var usesAutoEditedSubfolder: Bool {
        metadataAutoDraft?.usesAutoEditedSubfolder == true
    }

    var autoEditedDisplayPath: String? {
        guard let autoDraft = metadataAutoDraft, autoDraft.rendersEditedCopies else { return nil }
        switch autoDraft.renderedLocation {
        case .autoEditedSubfolder:
            guard let destinationEndpoint, destinationEndpoint.kind == .local,
                  !destinationEndpoint.localPath.isEmpty else { return nil }
            return URL(fileURLWithPath: destinationEndpoint.localPath)
                .appendingPathComponent(ManagedOutputFolder.autoEdited.directoryName, isDirectory: true)
                .path
        case .customFolder:
            guard let path = autoDraft.renderedFolder?.localPath, !path.isEmpty else { return nil }
            return path
        }
    }

    /// Canonical key for comparing whether two jobs write rendered Auto Edited JPEGs
    /// to the same local folder.
    var normalizedAutoEditedFolderKey: String? {
        guard let path = autoEditedDisplayPath, !path.isEmpty else { return nil }
        return Self.normalizedLocalFolderKey(path)
    }

    static func normalizedLocalFolderKey(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    /// Resolves the effective automatic deletion retention (in hours) for this job's
    /// Auto Edited folder across all jobs that write rendered files to the same folder.
    /// The longest retention rule wins (including keeping forever if any sharing job
    /// has automatic deletion disabled).
    func effectiveAutoEditedCleanupHours(considering allJobs: [SyncJob]) -> Int? {
        guard metadataAutoDraft?.rendersEditedCopies == true,
              let myCleanupHours = targetCleanup?.olderThanHours,
              let myFolderKey = normalizedAutoEditedFolderKey else {
            return nil
        }
        var maxHours = myCleanupHours
        for other in allJobs where other.id != id {
            guard other.metadataAutoDraft?.rendersEditedCopies == true,
                  other.normalizedAutoEditedFolderKey == myFolderKey else {
                continue
            }
            guard let otherHours = other.targetCleanup?.olderThanHours else {
                return nil
            }
            maxHours = max(maxHours, otherHours)
        }
        return maxHours
    }

    /// Returns `true` if setting `self.triggeredJobID = targetID` would create a trigger loop.
    func wouldCreateTriggerCycle(triggering targetID: UUID, in allJobs: [SyncJob]) -> Bool {
        if targetID == id { return true }
        let jobsByID = Dictionary(uniqueKeysWithValues: allJobs.map { ($0.id, $0) })
        var visited: Set<UUID> = [id]
        var cursor: UUID? = targetID
        while let current = cursor {
            if !visited.insert(current).inserted {
                return true
            }
            cursor = jobsByID[current]?.triggeredJobID
        }
        return false
    }

    struct LoopPreventionWarning: Equatable, Identifiable, Sendable {
        enum QuickFix: Equatable, Sendable {
            case enableIgnoreAFTPEditedFiles
            case enableEditedSuffixAndIgnore
        }
        let id: String
        let message: String
        let quickFix: QuickFix?
    }

    /// Evaluates non-blocking loop-prevention guardrails for this job against other saved jobs.
    func loopPreventionWarnings(
        against otherJobs: [SyncJob],
        serverProfiles: [ServerProfile] = []
    ) -> [LoopPreventionWarning] {
        var warnings: [LoopPreventionWarning] = []
        let resolvedSelf = (try? resolvingServerProfiles(in: serverProfiles)) ?? self
        let resolvedOthers = otherJobs
            .filter { $0.id != id }
            .map { (try? $0.resolvingServerProfiles(in: serverProfiles)) ?? $0 }

        var warnedEditedDownloadGap = false

        // 1. Check cross-job remote-to-local download ↔ local-to-remote upload pairs on the same server/path.
        if let mySource = resolvedSelf.sourceEndpoint, mySource.kind.isRemote,
           resolvedSelf.destinationEndpoint?.kind == .local {
            for other in resolvedOthers {
                guard let uploadSource = other.sourceEndpoint, uploadSource.kind == .local,
                      let uploadDest = other.destinationEndpoint, uploadDest.kind.isRemote else {
                    continue
                }
                guard Self.remoteEndpointsCanLoop(
                    uploadDestination: uploadDest,
                    downloadSource: mySource,
                    downloadIgnoresSubfolders: resolvedSelf.filter.ignoresSubfolders
                ) else { continue }

                let uploadsFromMyAutoEdited = Self.uploadReadsFromAutoEditedFolder(
                    uploadSource: uploadSource,
                    downloadJob: resolvedSelf
                )
                if !Self.hasLoopProtection(
                    downloadJob: resolvedSelf,
                    uploadJob: other,
                    uploadsFromAutoEdited: uploadsFromMyAutoEdited
                ) {
                    if uploadsFromMyAutoEdited {
                        warnedEditedDownloadGap = true
                        warnings.append(LoopPreventionWarning(
                            id: "loop-download-autoedited-\(other.id.uuidString)",
                            message: "“\(other.name)” uploads rendered Auto Edited photos back to the same server folder, which can cause a download loop. Enable the _aftp_edited filename suffix and “Ignore _aftp_edited files” (or enable _aftpsync on both jobs).",
                            quickFix: .enableEditedSuffixAndIgnore
                        ))
                    } else {
                        warnings.append(LoopPreventionWarning(
                            id: "loop-download-upload-\(other.id.uuidString)",
                            message: "“\(other.name)” uploads back to the same server folder as this download job without matching filename exclusions. Enable “Ignore _aftpsync uploads” or “Ignore _aftp_edited files” (or add matching suffix exclusions) to prevent a sync loop.",
                            quickFix: nil
                        ))
                    }
                }
            }
        } else if let mySource = resolvedSelf.sourceEndpoint, mySource.kind == .local,
                  let myDest = resolvedSelf.destinationEndpoint, myDest.kind.isRemote {
            for other in resolvedOthers {
                guard let downloadSource = other.sourceEndpoint, downloadSource.kind.isRemote,
                      other.destinationEndpoint?.kind == .local else {
                    continue
                }
                guard Self.remoteEndpointsCanLoop(
                    uploadDestination: myDest,
                    downloadSource: downloadSource,
                    downloadIgnoresSubfolders: other.filter.ignoresSubfolders
                ) else { continue }

                let uploadsFromOtherAutoEdited = Self.uploadReadsFromAutoEditedFolder(
                    uploadSource: mySource,
                    downloadJob: other
                )
                if !Self.hasLoopProtection(
                    downloadJob: other,
                    uploadJob: resolvedSelf,
                    uploadsFromAutoEdited: uploadsFromOtherAutoEdited
                ) {
                    warnings.append(LoopPreventionWarning(
                        id: "loop-upload-download-\(other.id.uuidString)",
                        message: "This upload job writes to the same server folder that “\(other.name)” downloads from, without matching loop exclusions. Add the _aftpsync or _aftp_edited suffix and enable the matching ignore toggle on “\(other.name)”.",
                        quickFix: nil
                    ))
                }
            }
        }

        // 2. Single-job check: download job appends _aftp_edited to rendered files, but ignoresAFTPEditedFiles is off.
        if !warnedEditedDownloadGap,
           resolvedSelf.sourceEndpoint?.kind.isRemote == true,
           resolvedSelf.metadataAutoDraft?.rendersEditedCopies == true,
           resolvedSelf.metadataAutoDraft?.addStandardFilenameSuffix == true,
           !resolvedSelf.filter.ignoresAFTPEditedFiles {
            warnings.append(LoopPreventionWarning(
                id: "loop-self-ignore-edited-off",
                message: "“Ignore _aftp_edited files” is off in File Filtering. Turn it on if rendered Auto Edited photos will be uploaded back to this server.",
                quickFix: .enableIgnoreAFTPEditedFiles
            ))
        }

        return warnings
    }

    private static func normalizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "/" }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func remoteEndpointsCanLoop(
        uploadDestination: Endpoint,
        downloadSource: Endpoint,
        downloadIgnoresSubfolders: Bool
    ) -> Bool {
        guard uploadDestination.kind.isRemote, downloadSource.kind.isRemote else { return false }
        let sameServer: Bool
        if let p1 = uploadDestination.serverProfileID, let p2 = downloadSource.serverProfileID {
            sameServer = p1 == p2
        } else {
            let h1 = uploadDestination.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let h2 = downloadSource.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            sameServer = !h1.isEmpty && h1 == h2
                && uploadDestination.kind == downloadSource.kind
                && uploadDestination.port == downloadSource.port
        }
        guard sameServer else { return false }
        let uploadPath = normalizeRemotePath(uploadDestination.remotePath)
        let downloadPath = normalizeRemotePath(downloadSource.remotePath)
        if uploadPath == downloadPath { return true }
        if downloadIgnoresSubfolders { return false }
        if downloadPath == "/" { return true }
        return uploadPath.hasPrefix(downloadPath + "/")
    }

    private static func uploadReadsFromAutoEditedFolder(
        uploadSource: Endpoint,
        downloadJob: SyncJob
    ) -> Bool {
        guard uploadSource.kind == .local,
              !uploadSource.localPath.isEmpty,
              let editedKey = downloadJob.normalizedAutoEditedFolderKey else {
            return false
        }
        let uploadKey = normalizedLocalFolderKey(uploadSource.localPath)
        return uploadKey == editedKey || uploadKey.hasPrefix(editedKey + "/")
    }

    private static func hasLoopProtection(
        downloadJob: SyncJob,
        uploadJob: SyncJob,
        uploadsFromAutoEdited: Bool
    ) -> Bool {
        let excludedPrefixes = downloadJob.filter.filenameFilterValues(downloadJob.filter.excludedFilenamePrefixes)
        let excludedSuffixes = downloadJob.filter.filenameFilterValues(downloadJob.filter.excludedFilenameSuffixes)
        let uploadNaming = uploadJob.uploadNaming

        if uploadNaming?.addsStandardSuffix == true && downloadJob.filter.ignoresAFTPSyncUploads {
            return true
        }
        if let uploadPrefix = uploadNaming?.prefix.uppercased(), !uploadPrefix.isEmpty,
           excludedPrefixes.contains(where: { uploadPrefix.hasPrefix($0) }) {
            return true
        }
        if let uploadSuffix = uploadNaming?.suffix.uppercased(), !uploadSuffix.isEmpty,
           !(uploadNaming?.addsStandardSuffix == true),
           excludedSuffixes.contains(where: { uploadSuffix.hasSuffix($0) }) {
            return true
        }
        if uploadsFromAutoEdited, let autoDraft = downloadJob.metadataAutoDraft {
            let uploadAddsTrailingSuffix = (uploadNaming?.addsStandardSuffix == true)
                || !(uploadNaming?.suffix.isEmpty ?? true)
            if !uploadAddsTrailingSuffix {
                if autoDraft.addStandardFilenameSuffix && downloadJob.filter.ignoresAFTPEditedFiles {
                    return true
                }
                let editedSuffix = (autoDraft.customFilenameSuffix
                    + (autoDraft.addStandardFilenameSuffix ? MetadataAutoDraftSettings.standardEditedSuffix : ""))
                    .uppercased()
                if !editedSuffix.isEmpty, excludedSuffixes.contains(where: { editedSuffix.hasSuffix($0) }) {
                    return true
                }
            } else if uploadNaming?.addsStandardSuffix == true
                        && (uploadNaming?.suffix.isEmpty ?? true)
                        && autoDraft.addStandardFilenameSuffix
                        && downloadJob.filter.ignoresAFTPEditedFiles {
                return true
            }
        }
        return false
    }

    var destinationEndpoint: Endpoint? {
        switch direction {
        case .leftToRight: right
        case .rightToLeft: left
        case .bidirectional: nil
        }
    }

    var sourceEndpoint: Endpoint? {
        switch direction {
        case .leftToRight: left
        case .rightToLeft: right
        case .bidirectional: nil
        }
    }

    var usesDownloadModificationTime: Bool {
        destinationEndpoint?.kind == .local && !preserveModificationDates
    }

    var localDestinationSubdirectory: String? {
        usesManagedFolderStructure ? ManagedOutputFolder.syncedFiles.directoryName : nil
    }

    var localDestinationDisplayPath: String? {
        guard let destinationEndpoint, destinationEndpoint.kind == .local else { return nil }
        guard let localDestinationSubdirectory else { return destinationEndpoint.localPath }
        return URL(fileURLWithPath: destinationEndpoint.localPath)
            .appendingPathComponent(localDestinationSubdirectory, isDirectory: true)
            .path
    }

    func imageOutputFolder(for photographer: PhotographerProfile) -> (
        endpoint: Endpoint, managedFolder: ManagedOutputFolder?, photographerFolder: String?
    )? {
        let endpoint: Endpoint?
        let managedFolder: ManagedOutputFolder?
        if movesProcessedFiles {
            switch effectiveProcessedFilesLocation {
            case .customFolder:
                endpoint = processedFolder
                managedFolder = nil
            case .processedSubfolder:
                endpoint = destinationEndpoint
                managedFolder = .processedFiles
            }
        } else {
            endpoint = destinationEndpoint
            managedFolder = nil
        }
        guard let endpoint, endpoint.kind == .local else { return nil }
        let photographerFolder = movesProcessedFiles && sortsProcessedFilesByPhotographer
            ? PhotographerOutputFolder.name(
                for: photographer,
                photographers: metadataAutomation?.photographers ?? [photographer]
            )
            : nil
        return (endpoint, managedFolder, photographerFolder)
    }

    var validationMessage: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give this job a name." }
        if let message = left.validationMessage { return "Left side: \(message)" }
        if let message = right.validationMessage { return "Right side: \(message)" }
        if left.kind.isRemote && right.kind.isRemote { return "Version 2.0 supports remote ↔ local and local ↔ local jobs." }
        if filter.usesMetadataProgrammingPhotographers {
            guard direction != .bidirectional,
                  sourceEndpoint?.kind.isRemote == true,
                  destinationEndpoint?.kind == .local else {
                return "Metadata Programming filename filtering requires a one-way server-to-local download job."
            }
        }
        if intervalSeconds < 5 { return "The interval must be at least 5 seconds." }
        if let uploadNaming, uploadNaming.isEnabled {
            guard supportsUploadNaming else {
                return "Upload filename and keyword options require a one-way job from a local folder to a server. Clear the upload prefix and suffix and turn off the _aftpsync suffix and aftp_sync keyword before changing direction."
            }
            if let message = uploadNaming.validationMessage { return message }
        }
        if let targetCleanup {
            guard direction != .bidirectional else { return "Automatic cleanup is only available for one-way jobs." }
            let target = direction == .leftToRight ? right : left
            guard target.kind == .local else { return "Automatic cleanup is only available when the target is a local folder." }
            guard let recentHours = filter.recentHours else {
                return "Choose a source file-age window before enabling automatic cleanup."
            }
            guard targetCleanup.olderThanHours > recentHours else {
                return "The cleanup age must be greater than the source file-age window."
            }
            if triggeredJobID == id {
            return "A sync job cannot trigger itself."
        }
        if left.kind == .local, right.kind == .local {
                let leftURL = URL(fileURLWithPath: left.localPath).standardizedFileURL.resolvingSymlinksInPath()
                let rightURL = URL(fileURLWithPath: right.localPath).standardizedFileURL.resolvingSymlinksInPath()
                let foldersOverlap = leftURL == rightURL
                    || leftURL.path.hasPrefix(rightURL.path + "/")
                    || rightURL.path.hasPrefix(leftURL.path + "/")
                guard !foldersOverlap else {
                    return "Source and target folders must not overlap when cleanup is enabled."
                }
            }
        }
        if movesProcessedFiles {
            guard direction != .bidirectional else {
                return "Moving processed files is only available for one-way jobs."
            }
            // Folder preferences can be saved before metadata is configured.
            // The engine only moves source files after metadata is applied.

            switch effectiveProcessedFilesLocation {
            case .customFolder:
                guard let processedFolder else {
                    return "Choose a custom processed folder."
                }
                guard processedFolder.kind == .local else {
                    return "The processed-files location must be a local folder."
                }
                if let message = processedFolder.validationMessage {
                    return "Processed folder: \(message)"
                }
                let processedURL = URL(fileURLWithPath: processedFolder.localPath)
                    .standardizedFileURL.resolvingSymlinksInPath()
                for endpoint in [left, right] where endpoint.kind == .local {
                    let endpointURL = URL(fileURLWithPath: endpoint.localPath)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    let foldersOverlap = processedURL == endpointURL
                        || processedURL.path.hasPrefix(endpointURL.path + "/")
                        || endpointURL.path.hasPrefix(processedURL.path + "/")
                    guard !foldersOverlap else {
                        return "The processed folder must be separate from the source and destination folders."
                    }
                }

            case .processedSubfolder:
                guard let destinationEndpoint, destinationEndpoint.kind == .local else {
                    return "The managed folder structure requires a local destination folder."
                }
                if let sourceEndpoint, sourceEndpoint.kind == .local {
                    let sourceURL = URL(fileURLWithPath: sourceEndpoint.localPath)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    let mainURL = URL(fileURLWithPath: destinationEndpoint.localPath)
                        .standardizedFileURL.resolvingSymlinksInPath()
                    let foldersOverlap = sourceURL == mainURL
                        || sourceURL.path.hasPrefix(mainURL.path + "/")
                        || mainURL.path.hasPrefix(sourceURL.path + "/")
                    guard !foldersOverlap else {
                        return "The managed main folder must be separate from the local source folder."
                    }
                }
            }
        }
        do { try validateMetadataGeocodingContext() }
        catch { return error.localizedDescription }
        do { try validateMetadataFaceRecognitionContext() }
        catch { return error.localizedDescription }
        do { try validateMetadataAutoDraftContext() }
        catch { return error.localizedDescription }
        if let autoDraft = metadataAutoDraft,
           autoDraft.rendersEditedCopies,
           autoDraft.renderedLocation == .customFolder,
           let renderedFolder = autoDraft.renderedFolder,
           let message = renderedFolder.validationMessage {
            return "Auto Edited folder: \(message)"
        }
        if let metadataAutomation, metadataAutomation.isEnabled {
            guard direction != .bidirectional else {
                return "Automatic metadata is only available for one-way jobs."
            }
            let target = direction == .leftToRight ? right : left
            guard target.kind == .local else {
                return "Automatic metadata requires a local destination folder."
            }
            if let message = metadataAutomation.validationMessage { return message }
        }
        if triggeredJobID == id {
            return "A sync job cannot trigger itself."
        }
        if left.kind == .local, right.kind == .local {
            let leftURL = URL(fileURLWithPath: left.localPath).standardizedFileURL.resolvingSymlinksInPath()
            let rightURL = URL(fileURLWithPath: right.localPath).standardizedFileURL.resolvingSymlinksInPath()
            let leftComponents = leftURL.pathComponents
            let rightComponents = rightURL.pathComponents
            if leftComponents.starts(with: rightComponents) || rightComponents.starts(with: leftComponents) {
                return "Source and destination folders must not overlap."
            }
        }
        return nil
    }
}

// Keeping Codable's implementation outside the type preserves its memberwise
// initializer. The old required and optional keys retain their original behavior.
extension SyncJob {
    private enum CodingKeys: String, CodingKey {
        case id, name, left, right, direction, filter, intervalSeconds, isEnabled
        case startOnAppLaunch, latestSessionTransferCountOnly, preserveModificationDates
        case verifyFileSizes, verifyMatchingFileContents, overwriteCaseVariantDownloads
        case uploadNaming, targetCleanup, processedFolder, processedFilesLocation
        case sortProcessedFilesByPhotographer, metadataAutomation, metadataProcessingTimeZoneIdentifier, metadataGeocoding
        case metadataFaceRecognition, metadataAutoDraft, triggeredJobID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Validate the new configuration before decoding any nested automation.
        if container.contains(.metadataGeocoding) {
            do { metadataGeocoding = try container.decode(MetadataGeocodingSettings.self, forKey: .metadataGeocoding) }
            catch { throw MetadataGeocodingSettingsError.invalidSettings }
        }
        if container.contains(.metadataFaceRecognition) {
            do {
                metadataFaceRecognition = try container.decode(
                    MetadataFaceRecognitionSettings.self,
                    forKey: .metadataFaceRecognition
                )
            } catch {
                throw MetadataFaceRecognitionSettingsError.invalidSettings
            }
        }
        if container.contains(.metadataAutoDraft) {
            do {
                metadataAutoDraft = try container.decode(
                    MetadataAutoDraftSettings.self,
                    forKey: .metadataAutoDraft
                )
            } catch {
                throw MetadataAutoDraftSettingsError.invalidSettings
            }
        }
        if container.contains(.metadataProcessingTimeZoneIdentifier) {
            do {
                metadataProcessingTimeZoneIdentifier = try container.decode(String.self, forKey: .metadataProcessingTimeZoneIdentifier)
                _ = try validatedMetadataProcessingTimeZone
            } catch {
                throw MetadataTemplateRecordError.invalidSource
            }
        }
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        left = try container.decode(Endpoint.self, forKey: .left)
        right = try container.decode(Endpoint.self, forKey: .right)
        direction = try container.decode(SyncDirection.self, forKey: .direction)
        filter = try container.decode(FileFilter.self, forKey: .filter)
        intervalSeconds = try container.decode(Double.self, forKey: .intervalSeconds)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        startOnAppLaunch = try container.decodeIfPresent(Bool.self, forKey: .startOnAppLaunch)
        latestSessionTransferCountOnly = try container.decodeIfPresent(Bool.self, forKey: .latestSessionTransferCountOnly)
        preserveModificationDates = try container.decode(Bool.self, forKey: .preserveModificationDates)
        verifyFileSizes = try container.decode(Bool.self, forKey: .verifyFileSizes)
        verifyMatchingFileContents = try container.decodeIfPresent(Bool.self, forKey: .verifyMatchingFileContents)
        overwriteCaseVariantDownloads = try container.decodeIfPresent(Bool.self, forKey: .overwriteCaseVariantDownloads)
        uploadNaming = try container.decodeIfPresent(UploadNaming.self, forKey: .uploadNaming)
        targetCleanup = try container.decodeIfPresent(TargetCleanup.self, forKey: .targetCleanup)
        processedFolder = try container.decodeIfPresent(Endpoint.self, forKey: .processedFolder)
        processedFilesLocation = try container.decodeIfPresent(ProcessedFilesLocation.self, forKey: .processedFilesLocation)
        sortProcessedFilesByPhotographer = try container.decodeIfPresent(Bool.self, forKey: .sortProcessedFilesByPhotographer)
        metadataAutomation = try container.decodeIfPresent(MetadataAutomation.self, forKey: .metadataAutomation)
        triggeredJobID = try container.decodeIfPresent(UUID.self, forKey: .triggeredJobID)
        try validateMetadataGeocodingContext()
        try validateMetadataFaceRecognitionContext()
        try validateMetadataAutoDraftContext()
    }

    func encode(to encoder: Encoder) throws {
        try validateMetadataGeocodingContext()
        try validateMetadataFaceRecognitionContext()
        try validateMetadataAutoDraftContext()
        _ = try validatedMetadataProcessingTimeZone
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(left, forKey: .left)
        try container.encode(right, forKey: .right)
        try container.encode(direction, forKey: .direction)
        try container.encode(filter, forKey: .filter)
        try container.encode(intervalSeconds, forKey: .intervalSeconds)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(startOnAppLaunch, forKey: .startOnAppLaunch)
        try container.encodeIfPresent(latestSessionTransferCountOnly, forKey: .latestSessionTransferCountOnly)
        try container.encode(preserveModificationDates, forKey: .preserveModificationDates)
        try container.encode(verifyFileSizes, forKey: .verifyFileSizes)
        try container.encodeIfPresent(verifyMatchingFileContents, forKey: .verifyMatchingFileContents)
        try container.encodeIfPresent(overwriteCaseVariantDownloads, forKey: .overwriteCaseVariantDownloads)
        try container.encodeIfPresent(uploadNaming, forKey: .uploadNaming)
        try container.encodeIfPresent(targetCleanup, forKey: .targetCleanup)
        try container.encodeIfPresent(processedFolder, forKey: .processedFolder)
        try container.encodeIfPresent(processedFilesLocation, forKey: .processedFilesLocation)
        try container.encodeIfPresent(sortProcessedFilesByPhotographer, forKey: .sortProcessedFilesByPhotographer)
        try container.encodeIfPresent(metadataAutomation, forKey: .metadataAutomation)
        try container.encodeIfPresent(metadataProcessingTimeZoneIdentifier, forKey: .metadataProcessingTimeZoneIdentifier)
        try container.encodeIfPresent(metadataGeocoding, forKey: .metadataGeocoding)
        try container.encodeIfPresent(metadataFaceRecognition, forKey: .metadataFaceRecognition)
        try container.encodeIfPresent(metadataAutoDraft, forKey: .metadataAutoDraft)
        try container.encodeIfPresent(triggeredJobID, forKey: .triggeredJobID)
    }
}

struct SyncFile: Hashable, Sendable {
    let relativePath: String
    let size: Int64
    let modifiedAt: Date
    var originalRelativePath: String? = nil
    var tracksRepeatedDownload = false
    var filterPath: String { originalRelativePath ?? relativePath }
}

enum JobPhase: Equatable, Sendable {
    case stopped
    case waiting(Date)
    case syncing
    case succeeded(
        Date,
        transferred: Int,
        deleted: Int,
        processed: Int,
        conflicts: [String],
        metadataReport: MetadataRunReport,
        nextRun: Date?,
        pendingSourceFiles: [String] = []
    )
    case failed(String, retryAt: Date?)

    var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .waiting: return "Waiting"
        case .syncing: return "Syncing…"
        case .succeeded(_, let transferred, let deleted, let processed, let conflicts, let metadataReport, _, let pendingSourceFiles):
            let transferText = transferred == 1 ? "1 file transferred" : "\(transferred) files transferred"
            var parts = [transferText]
            if deleted > 0 { parts.append("\(deleted) deleted") }
            if processed > 0 {
                parts.append(processed == 1 ? "1 moved to processed" : "\(processed) moved to processed")
            }
            if conflicts.count == 1 { parts.append("1 conflict skipped: \(conflicts[0])") }
            else if conflicts.count > 1 { parts.append("\(conflicts.count) conflicts skipped") }
            if metadataReport.hasActivity {
                parts.append(
                    "metadata: \(metadataReport.applied) applied, \(metadataReport.skipped) skipped, \(metadataReport.failed) failed"
                )
            }
            if !pendingSourceFiles.isEmpty {
                parts.append(pendingSourceFiles.count == 1
                    ? "1 changing source file deferred until next sync"
                    : "\(pendingSourceFiles.count) changing source files deferred until next sync")
            }
            return parts.joined(separator: ", ")
        case .failed(let message, let retryAt):
            guard let retryAt else { return message }
            return "\(message) Retry at \(retryAt.formatted(date: .omitted, time: .shortened))."
        }
    }
}

struct SyncResult: Equatable, Sendable {
    let transferred: Int
    let deleted: Int
    let processed: Int
    let renderedAutoEdited: Int
    let conflicts: [String]
    let metadataReport: MetadataRunReport
    let pendingSourceFiles: [String]

    init(
        transferred: Int,
        deleted: Int,
        processed: Int = 0,
        renderedAutoEdited: Int = 0,
        conflicts: [String] = [],
        metadataReport: MetadataRunReport = .empty,
        pendingSourceFiles: [String] = []
    ) {
        self.transferred = transferred
        self.deleted = deleted
        self.processed = processed
        self.renderedAutoEdited = renderedAutoEdited
        self.conflicts = conflicts
        self.metadataReport = metadataReport
        self.pendingSourceFiles = pendingSourceFiles
    }

    var hasActivity: Bool {
        transferred > 0
            || deleted > 0
            || processed > 0
            || renderedAutoEdited > 0
            || !conflicts.isEmpty
            || metadataReport.hasActivity
            || !pendingSourceFiles.isEmpty
    }

    var summary: String? {
        guard hasActivity else { return nil }
        var parts: [String] = []
        if transferred > 0 {
            parts.append(transferred == 1 ? "1 file transferred" : "\(transferred) files transferred")
        }
        if deleted > 0 {
            parts.append(deleted == 1 ? "1 target file deleted" : "\(deleted) target files deleted")
        }
        if processed > 0 {
            parts.append(processed == 1 ? "1 source moved to processed" : "\(processed) sources moved to processed")
        }
        if conflicts.count == 1 {
            parts.append("1 conflict skipped")
        } else if conflicts.count > 1 {
            parts.append("\(conflicts.count) conflicts skipped")
        }
        if metadataReport.hasActivity, transferred == 0 {
            parts.append(metadataReport.entries.count == 1
                ? "1 metadata decision recorded"
                : "\(metadataReport.entries.count) metadata decisions recorded")
        }
        if !pendingSourceFiles.isEmpty {
            parts.append("\(pendingSourceFiles.count) changing source file(s) deferred until next sync")
        }
        return parts.joined(separator: ", ")
    }

    func adding(_ other: SyncResult) -> SyncResult {
        var combinedMetadataReport = metadataReport
        combinedMetadataReport.append(contentsOf: other.metadataReport)
        return SyncResult(
            transferred: transferred + other.transferred,
            deleted: deleted + other.deleted,
            processed: processed + other.processed,
            renderedAutoEdited: renderedAutoEdited + other.renderedAutoEdited,
            conflicts: Array(Set(conflicts).union(other.conflicts)).sorted(),
            metadataReport: combinedMetadataReport,
            pendingSourceFiles: Array(Set(pendingSourceFiles).union(other.pendingSourceFiles)).sorted()
        )
    }
}

struct SyncRunFailure: LocalizedError, Sendable {
    let failureDescription: String
    let partialResult: SyncResult
    let completedWithSourceFailures: Bool
    let requiresRecovery: Bool

    init(_ error: any Error, partialResult: SyncResult) {
        failureDescription = error.localizedDescription
        self.partialResult = partialResult
        completedWithSourceFailures = false
        requiresRecovery = AppError.requiresRecovery(error)
    }

    init(failureDescription: String, partialResult: SyncResult, completedWithSourceFailures: Bool = false,
         requiresRecovery: Bool = false) {
        self.failureDescription = failureDescription
        self.partialResult = partialResult
        self.completedWithSourceFailures = completedWithSourceFailures
        self.requiresRecovery = requiresRecovery
    }

    var errorDescription: String? { failureDescription }
}

/// Shared with file publishing so Finder opens the exact photographer directory.
enum PhotographerOutputFolder {
    static func name(
        for photographer: PhotographerProfile,
        photographers: [PhotographerProfile]
    ) -> String {
        let readableName = readablePhotographerFolderName(for: photographer)
        let comparisonKey = folderComparisonKey(readableName)
        let matchingFolders = photographers.filter {
            folderComparisonKey(readablePhotographerFolderName(for: $0)) == comparisonKey
        }
        guard matchingFolders.contains(where: { $0.id != photographer.id }) else {
            return readableName
        }

        let shortIdentifier = String(photographer.id.uuidString.prefix(8)).lowercased()
        let shortIdentifierIsUnique = !matchingFolders.contains {
            $0.id != photographer.id
                && $0.id.uuidString.prefix(8).lowercased() == shortIdentifier
        }
        let identifier = shortIdentifierIsUnique
            ? shortIdentifier
            : photographer.id.uuidString.lowercased()
        return "\(readableName) [\(identifier)]"
    }

    private static func readablePhotographerFolderName(for photographer: PhotographerProfile) -> String {
        let base = safeFolderComponent(
            photographer.photographerName,
            fallback: "Photographer",
            maximumScalars: 36
        )
        let identifier = photographer.normalizedPrefixes.first
            ?? "ID-\(photographer.id.uuidString.prefix(8))"
        let readableIdentifier = safeFolderComponent(
            identifier,
            fallback: "ID-\(photographer.id.uuidString.prefix(8))",
            maximumScalars: 12
        )
        return "\(base) (\(readableIdentifier))"
    }

    private static func safeFolderComponent(
        _ value: String,
        fallback: String,
        maximumScalars: Int = 60
    ) -> String {
        let replacedScalars = value.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return " "
            }
            return Character(String(scalar))
        }
        let collapsed = String(replacedScalars)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .precomposedStringWithCanonicalMapping
        var limited = String(collapsed.unicodeScalars.prefix(maximumScalars))
        if limited.isEmpty || limited == "." || limited == ".." {
            return fallback
        }
        if PathSafety.isInternalStagingPath(limited) {
            let visibleName = limited.drop(while: { $0 == "." })
            limited = String("Photographer \(visibleName)".unicodeScalars.prefix(maximumScalars))
        }
        return limited
    }

    private static func folderComparisonKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

}
