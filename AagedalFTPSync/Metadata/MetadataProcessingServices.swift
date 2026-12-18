import Foundation

/// Application-lifetime queue/cache ownership shared by jobs and previews.
/// Constructing the service performs no lookup or database loading. Tests inject
/// separate services so fixture outcomes cannot enter the application's cache.
struct MetadataProcessingServices: Sendable {
    static let shared = MetadataProcessingServices()
    let transcribeVoiceMemo: @Sendable (URL) async throws -> VoiceMemoTranscript
    let analyzeAutoDraft: @Sendable (URL, String, MetadataAutoDraftSettings) async throws -> ResolvedAutoDraftChanges?
    let renderAutoDraft: @Sendable (AutoDraftRenderRequest) async throws -> Int64
    let offlineGeocoding: MetadataGeocodingService
    private let appleGeocoding: MetadataGeocodingService?

    init(transcribeVoiceMemo: @escaping @Sendable (URL) async throws -> VoiceMemoTranscript = {
             try await VoiceMemoTranscriptionService.shared.transcribe($0)
         },
         analyzeAutoDraft: @escaping @Sendable (URL, String, MetadataAutoDraftSettings) async throws -> ResolvedAutoDraftChanges? = {
             try await AutoDevelopImageAnalyzer.shared.analyze(fileURL: $0, relativePath: $1, settings: $2)
         },
         renderAutoDraft: @escaping @Sendable (AutoDraftRenderRequest) async throws -> Int64 = {
             try await AutoDevelopImageRenderer.shared.renderJPEG($0)
         },
         offlineGeocoding: MetadataGeocodingService = OfflineMetadataGeocodingProvider.makeService(),
         appleGeocoding: MetadataGeocodingService? = AppleMetadataGeocodingProvider.makeService(allowSendingCoordinatesToApple: true)) {
        self.transcribeVoiceMemo = transcribeVoiceMemo
        self.analyzeAutoDraft = analyzeAutoDraft
        self.renderAutoDraft = renderAutoDraft
        self.offlineGeocoding = offlineGeocoding
        // Both factories are inert. Constructing the shared queue is not consent:
        // every operation must pass the persisted selection check below before use.
        self.appleGeocoding = appleGeocoding
    }

    func geocoding(for settings: MetadataGeocodingSettings) throws -> MetadataGeocodingService {
        try settings.validate()
        switch settings.provider {
        case .offline: return offlineGeocoding
        case .apple:
            guard settings.allowSendingCoordinatesToApple, let appleGeocoding else {
                throw MetadataGeocodingSettingsError.invalidSettings
            }
            return appleGeocoding
        }
    }

    static func geocodingApplies(to relativePath: String, settings: MetadataGeocodingSettings?) -> Bool {
        settings?.isEnabled == true
            && FilterPreset.photos.extensions?.contains(URL(fileURLWithPath: relativePath).pathExtension.lowercased()) == true
    }

    static func faceRecognitionApplies(
        to relativePath: String,
        settings: MetadataFaceRecognitionSettings?
    ) -> Bool {
        settings != nil
            && FilterPreset.photos.extensions?.contains(
                URL(fileURLWithPath: relativePath).pathExtension.lowercased()
            ) == true
    }

    static func autoDraftApplies(
        to relativePath: String,
        settings: MetadataAutoDraftSettings?,
        matchedPhotographer: PhotographerProfile? = nil
    ) -> Bool {
        guard let settings, !settings.isExcluded(photographer: matchedPhotographer) else { return false }
        return FilterPreset.photos.extensions?.contains(
            URL(fileURLWithPath: relativePath).pathExtension.lowercased()
        ) == true
    }
}

extension SyncJob {
    var metadataOperationTimeZone: TimeZone? {
        get throws {
            if metadataGeocoding?.isEnabled == true { return try requiredMetadataProcessingTimeZone() }
            return try validatedMetadataProcessingTimeZone
        }
    }
}
