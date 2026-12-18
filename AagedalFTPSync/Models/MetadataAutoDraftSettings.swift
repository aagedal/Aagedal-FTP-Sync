import Foundation

enum MetadataAutoDraftSettingsError: LocalizedError, Equatable {
    case invalidSettings
    case requiresOneWayJob
    case requiresLocalDestination
    case requiresRenderedFolder
    case renderedFolderMustBeLocal
    case renderedFolderOverlapsOtherFolders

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

    var mode: AutoDevelopDraftMode
    var useFaceDetection: Bool
    var excludedPhotographerIDs: [UUID]
    var outputMode: AutoDraftOutputMode
    var renderedLocation: AutoDraftRenderedLocation
    var renderedFolder: Endpoint?
    var jpegQuality: Int
    var maxLongEdge: Int?

    init(
        mode: AutoDevelopDraftMode = .fast,
        useFaceDetection: Bool = true,
        excludedPhotographerIDs: [UUID] = [],
        outputMode: AutoDraftOutputMode = .xmpOnly,
        renderedLocation: AutoDraftRenderedLocation = .autoEditedSubfolder,
        renderedFolder: Endpoint? = nil,
        jpegQuality: Int = MetadataAutoDraftSettings.defaultJPEGQuality,
        maxLongEdge: Int? = nil
    ) {
        self.mode = mode
        self.useFaceDetection = useFaceDetection
        self.excludedPhotographerIDs = Self.normalizedIDs(excludedPhotographerIDs)
        self.outputMode = outputMode
        self.renderedLocation = renderedLocation
        self.renderedFolder = renderedFolder
        self.jpegQuality = min(max(jpegQuality, Self.minimumJPEGQuality), Self.maximumJPEGQuality)
        self.maxLongEdge = maxLongEdge
    }

    var writesXMP: Bool { outputMode.writesXMP }
    var rendersEditedCopies: Bool { outputMode.rendersEditedCopies }
    var usesAutoEditedSubfolder: Bool { rendersEditedCopies && renderedLocation == .autoEditedSubfolder }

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

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case mode, useFaceDetection, excludedPhotographerIDs
        case outputMode, renderedLocation, renderedFolder, jpegQuality, maxLongEdge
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
        }
    }
}
