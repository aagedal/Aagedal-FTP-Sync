import Foundation

/// Literal recognized names accepted for this image. Names retain their entry
/// boundaries: commas and template-like braces are ordinary name characters.
struct ResolvedFaceNameChanges: Equatable, Sendable {
    let names: [String]
    let appendToKeywords: Bool

    init(names: [String], appendToKeywords: Bool = false) {
        var seen: Set<String> = []
        self.names = names.compactMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = Self.normalizationKey(trimmed)
            guard seen.insert(key).inserted else { return nil }
            return trimmed
        }
        self.appendToKeywords = appendToKeywords
    }

    /// A fixed locale keeps deduplication stable across machines and launches.
    static func normalizationKey(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }
}

/// One immutable set of final values shared by assessment and writing. This is
/// deliberately not Codable: resolved text must never replace stored templates.
/// Empty values mean no proposed write; they never erase existing metadata.
/// The processing coordinator owns omission reasons and completion status outside
/// this value. Writers only consume final values and never expand template syntax.
struct ResolvedMetadataChanges: Equatable, Sendable {
    let headline: String
    let description: String
    let keywords: [String]
    let creator: String
    let copyright: String
    let gpsPosition: ScheduledGPSPosition?
    let existingFieldPolicy: MetadataExistingFieldPolicy
    let places: ResolvedMetadataPlaceChanges?
    let faceNames: ResolvedFaceNameChanges?
    let autoDraft: ResolvedAutoDraftChanges?
    let descriptionBaseline: String?

    /// Keywords have already been normalized by the resolver. Preserve their
    /// entry boundaries and order, including commas inside an expanded value.
    init(
        headline: String = "", description: String = "", keywords: [String] = [],
        creator: String = "", copyright: String = "",
        gpsPosition: ScheduledGPSPosition? = nil,
        existingFieldPolicy: MetadataExistingFieldPolicy = .standard,
        places: ResolvedMetadataPlaceChanges? = nil,
        faceNames: ResolvedFaceNameChanges? = nil,
        autoDraft: ResolvedAutoDraftChanges? = nil,
        descriptionBaseline: String? = nil
    ) {
        self.headline = headline.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keywords = keywords
        self.creator = creator.trimmingCharacters(in: .whitespacesAndNewlines)
        self.copyright = copyright.trimmingCharacters(in: .whitespacesAndNewlines)
        self.gpsPosition = gpsPosition
        self.existingFieldPolicy = existingFieldPolicy
        self.places = places
        self.faceNames = faceNames
        self.autoDraft = autoDraft
        self.descriptionBaseline = descriptionBaseline
    }

    /// Compatibility boundary: legacy source remains literal, including braces.
    /// Keep its existing keyword normalization and photographer-name fallback.
    static func literal(_ assignment: MetadataAssignment) throws -> Self {
        guard !assignment.clip.fields.hasActivatedTemplates,
              !assignment.photographer.hasActivatedTemplates else {
            throw AppError.invalidConfiguration("This metadata uses variables. Activated template processing is not yet available for this workflow.")
        }
        return Self(
            headline: assignment.clip.fields.headline,
            description: assignment.clip.fields.description,
            keywords: assignment.clip.fields.normalizedKeywords,
            creator: assignment.photographer.photographerName,
            copyright: assignment.photographer.copyrightNotice,
            gpsPosition: assignment.clip.gpsPosition,
            existingFieldPolicy: assignment.existingFieldPolicy
        )
    }
}
