import Foundation
import FrameReviewCore

enum IngestGPSAvailability: Equatable {
    case noSources, unchecked, checking, available, unavailable
}

/// What loading a template changes, so the load can be undone.
struct IngestTemplateState: Equatable {
    var choice: IngestTemplateChoice?
    var metadata: CaptionTemplate
    var layout: MetadataTemplateLayout
    var locations: TemplateLocations
    var creatorDetails: CaptionTemplate? = nil
}

extension IngestDraft {
    var ingestTemplateState: IngestTemplateState {
        .init(choice: ingestOptions.template, metadata: ingestOptions.metadata,
              layout: ingestOptions.metadataLayout, locations: ingestLocationOverrides, creatorDetails: creatorDetails)
    }
}

struct IngestLocationExamples: Equatable, Sendable {
    var values: [IPTCField: [String]] = [:]
    var matches: [IPTCField: Int] = [:]
    var total = 0

    var city: [String] { values[.city] ?? [] }
    var stateOrProvince: [String] { values[.stateOrProvince] ?? [] }
    var country: [String] { values[.country] ?? [] }
}

extension Workspace {
    func wantsIngestLocationLookup(_ draft: IngestDraft) -> Bool {
        preferences.automaticLocationLookupEnabled && !ingestMetadataRules(for: draft).gpsFields.isEmpty
    }

    func setAutomaticLocationLookup(_ enabled: Bool) {
        guard preferences.automaticLocationLookupEnabled != enabled else { return }
        preferences.automaticLocationLookupEnabled = enabled
        savePreferences()
        if !enabled { geoapifySession = nil }
        guard let draft = dialog, !draft.committing else { return }
        if let draft = draft as? CopyDraft, draft.copyOptions.applyTemplate {
            let template = try? copyMetadataTemplate(for: draft.copyOptions)
            if draft.review?.gpsFields.isEmpty == false || template.map({ !MetadataTemplatePreparation($0).requestedGPSFields.isEmpty }) == true {
                draft.invalidatePlan()
            }
        }
        guard let draft = draft as? IngestDraft else { return }
        draft.invalidateMetadataPlan()
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func editIngestLocation(_ field: IPTCField, _ action: LocationFieldState.Edit, in draft: IngestDraft) {
        guard canEditTransferDraft(draft) else { return }
        var overrides = draft.ingestLocationOverrides
        overrides.update(field, action)
        if case .text = action, overrides == draft.ingestLocationOverrides { return }
        var options = draft.ingestOptions
        // Default GPS rows are implicit. Keep their current order when switching one off.
        if !options.metadataLayout.assignment.contains(.iptc(field)) {
            let visible = ingestMetadataRules(for: draft).assignmentRows(in: options.metadataLayout)
            options.metadataLayout = .init(assignment: visible, savedDefaults: options.metadataLayout.savedDefaults)
        }
        let keepIncoming = if case .keepIncoming = action { true } else { false }
        options.metadata.keepIncomingInIngest(keepIncoming, for: .iptc(field))
        setIngestLocationOverrides(overrides, in: draft, options: options)
    }

    func setIngestLocationOverrides(_ overrides: TemplateLocations, in draft: IngestDraft, options: IngestOptions? = nil) {
        let options = options ?? draft.ingestOptions
        guard canEditTransferDraft(draft), overrides != draft.ingestLocationOverrides || options != draft.ingestOptions else { return }
        editIngestDraft(draft) {
            draft.ingestOptions = options
            draft.ingestLocationOverrides = overrides
        }
    }

    func updateIngestGPSLocations(_ draft: IngestDraft, previous: LocationFillRules) {
        let metadata = ingestMetadataRules(for: draft).preparation
        guard preferences.automaticLocationLookupEnabled, metadata.locationFill != previous else { return }
        let fields = metadata.gpsFields
        guard !fields.isEmpty else {
            draft.cancelIngestGPSLookup()
            draft.ingestLocationExamples = IngestLocationExamples()
            return
        }
        // Region and country use the same offline results. Only City can require an online request.
        let city = fields.contains(.city)
        if let result = draft.ingestGPSResult, result.isCurrent, !city || result.includesCityLookup {
            draft.ingestLocationExamples = result.examples(from: draft.incomingIngestSources, metadata: metadata)
        } else if draft.ingestGPSLookup == nil || city != previous.fields.contains(.city) {
            // An edit changes the requested components, never the underlying coordinates.
            refreshIngestGPSLocations(draft, reusing: draft.ingestGPSResult)
        } else {
            // The pending lookup will publish against the latest rules.
            draft.ingestLocationExamples = IngestLocationExamples()
        }
    }

    func refreshIngestGPSLocations(
        _ draft: IngestDraft, reusing offline: IngestPlaceResults? = nil,
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() }
    ) {
        draft.cancelIngestGPSLookup()
        draft.ingestGPSResult = nil
        draft.ingestLocationExamples = IngestLocationExamples()
        guard wantsIngestLocationLookup(draft), dialog === draft, draft.reverseGeocodesGPS, !draft.preparing, !draft.committing,
              !draft.checkingIngestHistory,
              draft.ingestSources.allSatisfy({ !$0.scanning && !$0.readingLocation && $0.problem == nil }) else { return }
        let sources = draft.incomingIngestSources
        let onlineCity = ingestMetadataRules(for: draft).gpsFields.contains(.city)
        draft.ingestGPSLookup = Task { [weak self, weak draft] in
            guard let self, let draft else { return }
            let result = await self.resolveIngestLocations(
                sources, onlineCity: onlineCity, reusing: offline, configuredOnlineKey: configuredOnlineKey,
                didResolveOffline: { result in
                    guard !Task.isCancelled, self.preferences.automaticLocationLookupEnabled, self.dialog === draft else { return }
                    draft.ingestLocationExamples = result.examples(from: sources, metadata: self.ingestMetadataRules(for: draft).preparation)
                }
            )
            guard !Task.isCancelled, self.preferences.automaticLocationLookupEnabled, self.dialog === draft else { return }
            draft.ingestGPSResult = result
            draft.ingestLocationExamples = result.examples(from: sources, metadata: self.ingestMetadataRules(for: draft).preparation)
            draft.ingestGPSLookup = nil
        }
    }

    func resolveIngestLocations(
        _ sources: [IngestSourceEntry], onlineCity: Bool = true, reusing offline: IngestPlaceResults? = nil,
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() },
        didResolveOffline: ((IngestPlaceResults) -> Void)? = nil
    ) async -> IngestPlaceResults {
        await resolveTemplateLocations(sources.flatMap { $0.gpsReports.values }, onlineCity: onlineCity, reusing: offline,
                                       configuredOnlineKey: configuredOnlineKey, didResolveOffline: didResolveOffline)
    }

    func resolveTemplateLocations(
        _ reports: [CaptureGPSReport], onlineCity: Bool, reusing offline: IngestPlaceResults? = nil,
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() },
        didResolveOffline: ((IngestPlaceResults) -> Void)? = nil
    ) async -> IngestPlaceResults {
        guard preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
        var result = IngestPlaceResults(includesCityLookup: onlineCity)
        if let offline, offline.isCurrent, offline.error == nil {
            result.places = offline.places
        } else {
            let coordinates = Set(reports.compactMap(\.coordinate))
            guard !coordinates.isEmpty else { return result }
            do {
                result.places = try await locationPackLibrary.places(for: coordinates)
            } catch is CancellationError {
                return result
            } catch {
                result.error = "Could not read offline location data. Check Location Data in Settings."
            }
        }
        guard !Task.isCancelled, preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
        guard onlineCity else { return result }

        let onlineCandidates = Set(reports.compactMap(\.coordinateForOnlineCityLookup))
        let targets = onlineCandidates.compactMap { coordinate -> GeoapifyCityLookup.Location? in
            let place = result.places[coordinate]
            guard place?.city == nil else { return nil }
            return .init(coordinate: coordinate, countryCode: place?.countryCode, region: place?.region)
        }
        guard !targets.isEmpty else { return result }
        didResolveOffline?(result)
        do {
            try Task.checkCancellation()
            let key = try await Task.detached(operation: configuredOnlineKey).value
            try Task.checkCancellation()
            guard preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
            guard let key else {
                geoapifySession = nil
                return result
            }
            if geoapifySession?.key != key {
                geoapifySession = (key, GeoapifyCityLookup(apiKey: key))
            }
            guard let lookup = geoapifySession?.lookup else { return result }
            let online = try await lookup.suggestions(for: targets)
            try Task.checkCancellation()
            guard preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
            result.onlineSuggestions = online.suggestions.filter { $0.value.isHighConfidence }
            result.onlineLookupError = online.issue?.localizedDescription
        } catch is CancellationError {
            return result
        } catch {
            result.onlineLookupError = "Could not look up cities online. Check Geoapify in Location Data settings."
        }
        return result
    }
}

extension CaptureGPSReport {
    var coordinateForOnlineCityLookup: GPSCoordinate? {
        guard canReadExistingLocation, !hasExistingCity, !hasConflictingLocations,
              !preservesLocationClear(for: .city) else { return nil }
        return coordinate
    }
}

struct IngestPlaceResults: Sendable {
    var includesCityLookup = false
    var places: [GPSCoordinate: OfflinePlace] = [:]
    var error: String?
    var onlineSuggestions: [GPSCoordinate: GeoapifyCitySuggestion] = [:]
    var onlineLookupError: String?
    let startedAt = ContinuousClock.now

    var isCurrent: Bool { startedAt.duration(to: .now) < .seconds(30 * 60) }

    func examples(from sources: [IngestSourceEntry], metadata: MetadataTemplatePreparation) -> IngestLocationExamples {
        var examples = IngestLocationExamples()
        var seen: [IPTCField: Set<String>] = [:]
        for source in sources {
            examples.total += source.captures.count
            for capture in source.captures {
                guard let report = source.gpsReports[capture.id], let place = resolution(for: report).place else { continue }
                let values = metadata.locationFill.additions(for: place, report: report)
                for (field, value) in values where field != .countryCode {
                    examples.matches[field, default: 0] += 1
                    if seen[field, default: []].insert(value.lowercased()).inserted {
                        examples.values[field, default: []].append(value)
                    }
                }
            }
        }
        return examples
    }

    func resolution(for report: CaptureGPSReport?) -> (place: OfflinePlace?, attribution: String?) {
        guard let report, let coordinate = report.coordinate else { return (nil, nil) }
        let offline = places[coordinate]
        guard offline?.city == nil, report.coordinateForOnlineCityLookup != nil,
              let online = onlineSuggestions[coordinate], online.isHighConfidence else { return (offline, nil) }
        return (OfflinePlace(country: offline?.country ?? online.country, countryCode: offline?.countryCode ?? online.countryCode,
                             region: offline?.region ?? online.region, city: online.city), online.attribution)
    }
}

struct IngestLocationSummary: Equatable, Sendable {
    var unresolved = 0
    var firstUnresolvedPath: String?
    var lookupError: String?
    var onlineLookupError: String?
    var templateWarning: String?

    mutating func requiresLocation(_ url: URL) {
        unresolved += 1
        if firstUnresolvedPath == nil { firstUnresolvedPath = url.path }
    }
}
