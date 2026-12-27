import Foundation
import FrameReviewCore

extension MetadataTemplatePreparation {
    init(_ template: CaptionTemplate) {
        let preserved = template.ingestPreservedFields ?? []
        var assignment = template
        let locations = TemplateLocations.extract(from: &assignment)
        // Batch and Copy require an explicit GPS request. Ingest also supplies untouched fields.
        let requested = locations.requestedGPS
        self.init(patch: assignment.excludingFields(preserved).xmpPatch, locationOverrides: locations,
                  gpsFields: requested, requestedGPSFields: requested, preserved: preserved,
                  legacyGPSProjection: template.geocodesPhotoMechanicLocations == true,
                  locationStyle: template.templateVariableStyle)
    }
}

extension Workspace {
    func makeMetadataLocationResolver() -> MetadataLocationResolver {
        if let override = metadataLocationResolverOverride { return override }
        let packs = locationPackLibrary
        return MetadataLocationResolver(
            offlinePlaces: { coordinates, stop in
                try await packs.places(for: coordinates, stop: stop)
            },
            onlineCities: { [weak self] targets, stop in
                if stop() { throw CancellationError() }
                try Task.checkCancellation()
                let key = try await Task.detached { try GeoapifySettings.configuredAPIKey() }.value
                if stop() { throw CancellationError() }
                try Task.checkCancellation()
                let lookup: GeoapifyCityLookup? = await MainActor.run {
                    guard let self, self.preferences.automaticLocationLookupEnabled else { return nil }
                    guard let key else {
                        self.geoapifySession = nil
                        return nil
                    }
                    if self.geoapifySession?.key != key {
                        self.geoapifySession = (key, GeoapifyCityLookup(apiKey: key))
                    }
                    return self.geoapifySession?.lookup
                }
                guard let lookup else { return nil }
                return try await lookup.suggestions(for: targets)
            }
        )
    }

    func prepareMetadataTemplatePlaces(
        _ metadata: MetadataTemplatePreparation, for captures: [PhotoCapture],
        readOrder: MetadataReadOrder? = nil, lookupAllowed requested: Bool = true,
        stop: @escaping @Sendable () -> Bool = { false }
    ) async throws -> MetadataTemplatePlaces {
        let lookupAllowed = requested && preferences.automaticLocationLookupEnabled
        return try await metadata.resolvePlaces(
            for: captures, readOrder: readOrder, lookupAllowed: lookupAllowed,
            resolver: makeMetadataLocationResolver(), stop: stop
        )
    }
}
