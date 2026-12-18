import Foundation

enum MetadataAutoDraftSettingsError: LocalizedError, Equatable {
    case requiresOneWayJob
    case requiresLocalDestination

    var errorDescription: String? {
        switch self {
        case .requiresOneWayJob:
            "Automatic draft editing is only available for one-way jobs."
        case .requiresLocalDestination:
            "Automatic draft editing requires a local destination folder."
        }
    }
}

/// Per-job automatic Camera Raw draft-editing policy.
/// Absence (`nil`) on a `SyncJob` means off. Individual photographers can opt out
/// either per job via `excludedPhotographerIDs` or globally on `PhotographerProfile`.
struct MetadataAutoDraftSettings: Codable, Hashable, Sendable {
    var mode: AutoDevelopDraftMode
    var useFaceDetection: Bool
    var excludedPhotographerIDs: [UUID]

    init(
        mode: AutoDevelopDraftMode = .fast,
        useFaceDetection: Bool = true,
        excludedPhotographerIDs: [UUID] = []
    ) {
        self.mode = mode
        self.useFaceDetection = useFaceDetection
        self.excludedPhotographerIDs = Self.normalizedIDs(excludedPhotographerIDs)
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

    private static func normalizedIDs(_ ids: [UUID]) -> [UUID] {
        Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
    }

    private enum CodingKeys: String, CodingKey {
        case mode, useFaceDetection, excludedPhotographerIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(AutoDevelopDraftMode.self, forKey: .mode) ?? .fast
        useFaceDetection = try container.decodeIfPresent(Bool.self, forKey: .useFaceDetection) ?? true
        let decodedIDs = try container.decodeIfPresent([UUID].self, forKey: .excludedPhotographerIDs) ?? []
        excludedPhotographerIDs = Self.normalizedIDs(decodedIDs)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(useFaceDetection, forKey: .useFaceDetection)
        let normalized = Self.normalizedIDs(excludedPhotographerIDs)
        if !normalized.isEmpty {
            try container.encode(normalized, forKey: .excludedPhotographerIDs)
        }
    }
}
