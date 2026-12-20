import Foundation

enum MetadataAutoDraftSettingsError: LocalizedError, Equatable {
    case invalidSettings
    case requiresOneWayJob
    case requiresLocalDestination
    case requiresRenderedFolder
    case renderedFolderMustBeLocal
    case renderedFolderOverlapsOtherFolders
    case tooManyRenderedKeywords
    case renderedKeywordTooLong
    case renderedDescriptionSuffixTooLong
    case invalidRenderedMetadataText
    case invalidRenderedFilenameSuffix

    var errorDescription: String? {
        switch self {
        case .invalidSettings:
            "The saved automatic draft-editing settings are malformed or unsupported. Choose supported settings in version 3."
        case .requiresOneWayJob:
            "Automatic draft editing is only available for one-way jobs."
        case .requiresLocalDestination:
            "Automatic draft editing requires a local destination folder."
        case .requiresRenderedFolder:
            "Choose a custom folder for Auto Edited photos."
        case .renderedFolderMustBeLocal:
            "The Auto Edited folder must be a local folder."
        case .renderedFolderOverlapsOtherFolders:
            "The Auto Edited folder must be separate from the source, destination, and processed folders."
        case .tooManyRenderedKeywords:
            "Auto Edited output supports at most \(MetadataAutoDraftSettings.maximumRenderedKeywordCount) custom keywords."
        case .renderedKeywordTooLong:
            "Each Auto Edited keyword must be \(MetadataAutoDraftSettings.maximumRenderedKeywordUTF8Bytes) UTF-8 bytes or fewer."
        case .renderedDescriptionSuffixTooLong:
            "The Auto Edited description text must be \(MetadataAutoDraftSettings.maximumRenderedDescriptionSuffixUTF8Bytes) UTF-8 bytes or fewer."
        case .invalidRenderedMetadataText:
            "Auto Edited keywords and description text cannot contain unsupported control characters."
        case .invalidRenderedFilenameSuffix:
            "The Auto Edited filename suffix cannot start or end with spaces, exceed \(MetadataAutoDraftSettings.maximumRenderedFilenameSuffixUTF8Bytes) UTF-8 bytes, or contain slashes, colons, or control characters."
        }
    }
}

/// Controls whether Auto Draft writes non-destructive Camera Raw XMP, renders baked
/// JPEG copies using the Photo Agent renderer, or both.
enum AutoDraftOutputMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case xmpOnly
    case xmpAndRendered
    case renderedOnly

    var id: Self { self }

    var title: String {
        switch self {
        case .xmpOnly: "XMP only"
        case .xmpAndRendered: "XMP + Rendered JPEG"
        case .renderedOnly: "Rendered JPEG only"
        }
    }

    var summary: String {
        switch self {
        case .xmpOnly:
            "Writes non-destructive Camera Raw (XMP) draft edits onto synced photos or RAW sidecars. Existing Camera Raw edits are preserved."
        case .xmpAndRendered:
            "Writes non-destructive Camera Raw (XMP) draft edits onto synced originals and saves rendered edited JPEG copies to the Auto Edited folder."
        case .renderedOnly:
            "Leaves synced originals without Camera Raw XMP edits and saves rendered edited JPEG copies to the Auto Edited folder."
        }
    }

    var writesXMP: Bool {
        self == .xmpOnly || self == .xmpAndRendered
    }

    var rendersEditedCopies: Bool {
        self == .xmpAndRendered || self == .renderedOnly
    }
}

/// Where rendered Auto Edited JPEG copies are stored.
enum AutoDraftRenderedLocation: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case autoEditedSubfolder
    case customFolder

    var id: Self { self }

    var title: String {
        switch self {
        case .autoEditedSubfolder: "Auto Edited sub-folder"
        case .customFolder: "Custom Folder"
        }
    }
}

/// Per-job automatic Camera Raw draft-editing and rendering policy.
/// Absence (`nil`) on a `SyncJob` means off. Individual photographers can opt out
/// either per job via `excludedPhotographerIDs` or globally on `PhotographerProfile`.
struct MetadataAutoDraftSettings: Codable, Hashable, Sendable {
    static let defaultJPEGQuality = 92
    static let minimumJPEGQuality = 50
    static let maximumJPEGQuality = 100
    static let minimumMaxLongEdge = 320
    static let maximumMaxLongEdge = 20_000
    static let maxLongEdgePresets: [Int?] = [nil, 4096, 3000, 2048, 1600, 1200]
    static let maximumRenderedKeywordCount = 64
    static let maximumRenderedKeywordUTF8Bytes = 64
    static let maximumRenderedDescriptionSuffixUTF8Bytes = 2_000
    static let standardEditedSuffix = "_aftp_edited"
    static let standardEditedKeyword = "aftp_edited"
    static let maximumRenderedFilenameSuffixUTF8Bytes = 128

    var mode: AutoDevelopDraftMode
    var useFaceDetection: Bool
    var excludedPhotographerIDs: [UUID]
    var outputMode: AutoDraftOutputMode
    var renderedLocation: AutoDraftRenderedLocation
    var renderedFolder: Endpoint?
    var jpegQuality: Int
    var maxLongEdge: Int?
    var renderedKeywords: [String]
    var addStandardEditedKeyword: Bool
    var renderedDescriptionSuffix: String
    var addStandardFilenameSuffix: Bool
    var customFilenameSuffix: String

    init(
        mode: AutoDevelopDraftMode = .fast,
        useFaceDetection: Bool = true,
        excludedPhotographerIDs: [UUID] = [],
        outputMode: AutoDraftOutputMode = .xmpOnly,
        renderedLocation: AutoDraftRenderedLocation = .autoEditedSubfolder,
        renderedFolder: Endpoint? = nil,
        jpegQuality: Int = MetadataAutoDraftSettings.defaultJPEGQuality,
        maxLongEdge: Int? = nil,
        renderedKeywords: [String] = [],
        addStandardEditedKeyword: Bool = false,
        renderedDescriptionSuffix: String = "",
        addStandardFilenameSuffix: Bool = false,
        customFilenameSuffix: String = ""
    ) {
        self.mode = mode
        self.useFaceDetection = useFaceDetection
        self.excludedPhotographerIDs = Self.normalizedIDs(excludedPhotographerIDs)
        self.outputMode = outputMode
        self.renderedLocation = renderedLocation
        self.renderedFolder = renderedFolder
        self.jpegQuality = min(max(jpegQuality, Self.minimumJPEGQuality), Self.maximumJPEGQuality)
        self.maxLongEdge = maxLongEdge
        self.renderedKeywords = Self.normalizedKeywords(renderedKeywords)
        self.addStandardEditedKeyword = addStandardEditedKeyword
        self.renderedDescriptionSuffix = renderedDescriptionSuffix
        self.addStandardFilenameSuffix = addStandardFilenameSuffix
        self.customFilenameSuffix = customFilenameSuffix
    }

    var writesXMP: Bool { outputMode.writesXMP }
    var rendersEditedCopies: Bool { outputMode.rendersEditedCopies }
    var usesAutoEditedSubfolder: Bool { rendersEditedCopies && renderedLocation == .autoEditedSubfolder }
    var normalizedRenderedKeywords: [String] { Self.normalizedKeywords(renderedKeywords) }
    var effectiveRenderedKeywords: [String] {
        var combined = renderedKeywords
        if addStandardEditedKeyword {
            combined.append(Self.standardEditedKeyword)
        }
        return Self.normalizedKeywords(combined)
    }
    var normalizedRenderedDescriptionSuffix: String {
        renderedDescriptionSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func validate() throws {
        guard (Self.minimumJPEGQuality...Self.maximumJPEGQuality).contains(jpegQuality) else {
            throw MetadataAutoDraftSettingsError.invalidSettings
        }
        if let maxLongEdge, !(Self.minimumMaxLongEdge...Self.maximumMaxLongEdge).contains(maxLongEdge) {
            throw MetadataAutoDraftSettingsError.invalidSettings
        }
        if let renderedFolder, renderedFolder.kind != .local {
            throw MetadataAutoDraftSettingsError.renderedFolderMustBeLocal
        }
        let keywords = normalizedRenderedKeywords
        guard keywords.count <= Self.maximumRenderedKeywordCount else {
            throw MetadataAutoDraftSettingsError.tooManyRenderedKeywords
        }
        for keyword in keywords {
            guard keyword.utf8.count <= Self.maximumRenderedKeywordUTF8Bytes else {
                throw MetadataAutoDraftSettingsError.renderedKeywordTooLong
            }
            guard Self.isValidXMLText(keyword) else {
                throw MetadataAutoDraftSettingsError.invalidRenderedMetadataText
            }
        }
        let suffix = normalizedRenderedDescriptionSuffix
        guard suffix.utf8.count <= Self.maximumRenderedDescriptionSuffixUTF8Bytes else {
            throw MetadataAutoDraftSettingsError.renderedDescriptionSuffixTooLong
        }
        guard Self.isValidXMLText(suffix) else {
            throw MetadataAutoDraftSettingsError.invalidRenderedMetadataText
        }
        if !customFilenameSuffix.isEmpty {
            let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
            guard customFilenameSuffix == customFilenameSuffix.trimmingCharacters(in: .whitespacesAndNewlines),
                  customFilenameSuffix.utf8.count <= Self.maximumRenderedFilenameSuffixUTF8Bytes,
                  !customFilenameSuffix.unicodeScalars.contains(where: { forbidden.contains($0) }) else {
                throw MetadataAutoDraftSettingsError.invalidRenderedFilenameSuffix
            }
        }
    }

    func isExcluded(photographer: PhotographerProfile?) -> Bool {
        guard let photographer else { return false }
        return photographer.disablesAutoDraft || excludedPhotographerIDs.contains(photographer.id)
    }

    func isExcludedInJob(photographerID: UUID) -> Bool {
        excludedPhotographerIDs.contains(photographerID)
    }

    mutating func setExcludedInJob(_ excluded: Bool, photographerID: UUID) {
        var ids = Set(excludedPhotographerIDs)
        if excluded {
            ids.insert(photographerID)
        } else {
            ids.remove(photographerID)
        }
        excludedPhotographerIDs = Self.normalizedIDs(Array(ids))
    }

    func portableCopy() -> MetadataAutoDraftSettings {
        var copy = self
        copy.renderedFolder = renderedFolder?.portableCopy()
        return copy
    }

    func preparedForImport() -> MetadataAutoDraftSettings {
        var copy = self
        copy.renderedFolder = renderedFolder?.preparedForImport()
        return copy
    }

    private static func normalizedIDs(_ ids: [UUID]) -> [UUID] {
        Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
    }

    static func normalizedKeywords(_ keywords: [String]) -> [String] {
        var seen = Set<String>()
        return keywords.compactMap { keyword in
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = ResolvedFaceNameChanges.normalizationKey(trimmed)
            guard seen.insert(key).inserted else { return nil }
            return trimmed
        }
    }

    static func isValidXMLText(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return v == 9 || v == 10 || v == 13 || (0x20...0xD7FF).contains(v)
                || (0xE000...0xFFFD).contains(v) || (0x10000...0x10FFFF).contains(v)
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case mode, useFaceDetection, excludedPhotographerIDs
        case outputMode, renderedLocation, renderedFolder, jpegQuality, maxLongEdge
        case renderedKeywords, addStandardEditedKeyword, renderedDescriptionSuffix
        case addStandardFilenameSuffix, customFilenameSuffix
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        do {
            let keys = try decoder.container(keyedBy: Key.self)
            let allowed = Set(CodingKeys.allCases.map(\.rawValue))
            guard Set(keys.allKeys.map(\.stringValue)).isSubset(of: allowed) else {
                throw MetadataAutoDraftSettingsError.invalidSettings
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            mode = try container.decode(AutoDevelopDraftMode.self, forKey: .mode)
            useFaceDetection = try container.decode(Bool.self, forKey: .useFaceDetection)
            if container.contains(.excludedPhotographerIDs) {
                let decodedIDs = try container.decode([UUID].self, forKey: .excludedPhotographerIDs)
                excludedPhotographerIDs = Self.normalizedIDs(decodedIDs)
            } else {
                excludedPhotographerIDs = []
            }
            if container.contains(.outputMode) {
                outputMode = try container.decode(AutoDraftOutputMode.self, forKey: .outputMode)
            } else {
                outputMode = .xmpOnly
            }
            if container.contains(.renderedLocation) {
                renderedLocation = try container.decode(AutoDraftRenderedLocation.self, forKey: .renderedLocation)
            } else {
                renderedLocation = .autoEditedSubfolder
            }
            if container.contains(.renderedFolder) {
                renderedFolder = try container.decode(Endpoint.self, forKey: .renderedFolder)
            } else {
                renderedFolder = nil
            }
            if container.contains(.jpegQuality) {
                let decodedQuality = try container.decode(Int.self, forKey: .jpegQuality)
                guard (Self.minimumJPEGQuality...Self.maximumJPEGQuality).contains(decodedQuality) else {
                    throw MetadataAutoDraftSettingsError.invalidSettings
                }
                jpegQuality = decodedQuality
            } else {
                jpegQuality = Self.defaultJPEGQuality
            }
            if container.contains(.maxLongEdge) {
                let decodedEdge = try container.decode(Int.self, forKey: .maxLongEdge)
                guard (Self.minimumMaxLongEdge...Self.maximumMaxLongEdge).contains(decodedEdge) else {
                    throw MetadataAutoDraftSettingsError.invalidSettings
                }
                maxLongEdge = decodedEdge
            } else {
                maxLongEdge = nil
            }
            if container.contains(.renderedKeywords) {
                let decodedKeywords = try container.decode([String].self, forKey: .renderedKeywords)
                guard decodedKeywords.count <= Self.maximumRenderedKeywordCount else {
                    throw MetadataAutoDraftSettingsError.tooManyRenderedKeywords
                }
                renderedKeywords = Self.normalizedKeywords(decodedKeywords)
            } else {
                renderedKeywords = []
            }
            if container.contains(.addStandardEditedKeyword) {
                addStandardEditedKeyword = try container.decode(Bool.self, forKey: .addStandardEditedKeyword)
            } else {
                addStandardEditedKeyword = false
            }
            if container.contains(.renderedDescriptionSuffix) {
                let decodedSuffix = try container.decode(String.self, forKey: .renderedDescriptionSuffix)
                renderedDescriptionSuffix = decodedSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                renderedDescriptionSuffix = ""
            }
            if container.contains(.addStandardFilenameSuffix) {
                addStandardFilenameSuffix = try container.decode(Bool.self, forKey: .addStandardFilenameSuffix)
            } else {
                addStandardFilenameSuffix = false
            }
            if container.contains(.customFilenameSuffix) {
                customFilenameSuffix = try container.decode(String.self, forKey: .customFilenameSuffix)
            } else {
                customFilenameSuffix = ""
            }
            try validate()
        } catch {
            throw MetadataAutoDraftSettingsError.invalidSettings
        }
    }

    func encode(to encoder: Encoder) throws {
        try validate()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(useFaceDetection, forKey: .useFaceDetection)
        let normalized = Self.normalizedIDs(excludedPhotographerIDs)
        if !normalized.isEmpty {
            try container.encode(normalized, forKey: .excludedPhotographerIDs)
        }
        if outputMode != .xmpOnly {
            try container.encode(outputMode, forKey: .outputMode)
            try container.encode(renderedLocation, forKey: .renderedLocation)
            if let renderedFolder, renderedLocation == .customFolder {
                try container.encode(renderedFolder, forKey: .renderedFolder)
            }
            if jpegQuality != Self.defaultJPEGQuality {
                try container.encode(jpegQuality, forKey: .jpegQuality)
            }
            if let maxLongEdge {
                try container.encode(maxLongEdge, forKey: .maxLongEdge)
            }
            let keywords = normalizedRenderedKeywords
            if !keywords.isEmpty {
                try container.encode(keywords, forKey: .renderedKeywords)
            }
            if addStandardEditedKeyword {
                try container.encode(true, forKey: .addStandardEditedKeyword)
            }
            let suffix = normalizedRenderedDescriptionSuffix
            if !suffix.isEmpty {
                try container.encode(suffix, forKey: .renderedDescriptionSuffix)
            }
            if addStandardFilenameSuffix {
                try container.encode(true, forKey: .addStandardFilenameSuffix)
            }
            if !customFilenameSuffix.isEmpty {
                try container.encode(customFilenameSuffix, forKey: .customFilenameSuffix)
            }
        }
    }
}
