import Foundation
import FrameReviewCore

enum IngestGPSAvailability: Equatable {
    case noSources, unchecked, checking, available, unavailable
}

struct IngestLocationOverrides: Equatable, Sendable {
    var city: String
    var stateOrProvince: String
    var country: String
    // Without an explicit choice, nonblank text applies and blank text follows the GPS setting.
    private var application: [IPTCField: Bool] = [:]
    private(set) var requestedGPS: Set<IPTCField> = []

    init(city: String = "", stateOrProvince: String = "", country: String = "") {
        self.city = city
        self.stateOrProvince = stateOrProvince
        self.country = country
    }

    /// Transfer the location actions to their dedicated Ingest controls.
    static func extract(from template: inout CaptionTemplate) -> Self {
        var overrides = Self()
        let requested = template.requestedGPSFields
        for (field, keyPath) in fields {
            let applied = template.isApplied(.iptc(field))
            if applied {
                if case .text(let text)? = template.iptcValue(for: field) {
                    overrides[keyPath: keyPath] = text
                }
                overrides.setApplied(true, for: field)
            }
            template.setIPTCAction(.leaveAsIs, for: field)
            if !applied, template.ingestDisabledGPSFields?.contains(field) == true {
                overrides.application[field] = false
            }
        }
        overrides.requestedGPS = requested
        return overrides
    }

    func storing(in assignment: CaptionTemplate) -> CaptionTemplate {
        var template = assignment
        let disabled = Set(Self.fields.map(\.0)).subtracting(gpsFields)
        template.ingestDisabledGPSFields = disabled.isEmpty ? nil : disabled
        template.ingestRequestedGPSFields = requestedGPS.isEmpty ? nil : requestedGPS
        for (field, _) in Self.fields {
            template.setIPTCAction(.leaveAsIs, for: field)
            switch change(for: field) {
            case .unchanged: continue
            case .set(let text): template.editTemplateIPTC(.text(text), for: field)
            case .clear: template.setIPTCAction(.clear, for: field)
            }
            template.setTemplateFieldChecked(true, for: .iptc(field))
        }
        return template
    }

    var trimmed: Self {
        var copy = self
        for (_, keyPath) in Self.fields {
            copy[keyPath: keyPath] = self[keyPath: keyPath].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return copy
    }

    var hasChanges: Bool { Self.fields.contains { isApplied($0.0) } }

    var authoredFields: Set<IPTCField> {
        Set(Self.fields.map(\.0).filter { isApplied($0) }).union(requestedGPS)
    }

    func templatePatch(style: XMPTemplateVariableStyle?) -> XMPPatch {
        let values = Self.fields.reduce(into: [IPTCField: XMPChange<IPTCValue>]()) { values, pair in
            let field = pair.0
            switch change(for: field) {
            case .set(let text): values[field] = .set(.text(text))
            case .clear: values[field] = .clear
            case .unchanged: break
            }
        }
        var patch = XMPPatch(iptc: values, templateVariableStyle: style == .photoMechanic ? .photoMechanicExtended : style ?? .frameReview)
        if !patch.hasTemplateVariables, (try? patch.validateTemplateVariables()) != nil { patch.templateVariableStyle = nil }
        return patch
    }

    var gpsFields: Set<IPTCField> {
        Set(Self.fields.map(\.0).filter { application[$0] != false })
    }

    func isApplied(_ field: IPTCField, reverseGeocodes: Bool = false) -> Bool {
        guard let text = trimmedValue(for: field) else { return false }
        return application[field] ?? (reverseGeocodes || !text.isEmpty)
    }

    func change(for field: IPTCField) -> XMPChange<String> {
        guard isApplied(field), let text = trimmedValue(for: field) else { return .unchanged }
        return text.isEmpty ? .clear : .set(text)
    }

    mutating func setApplied(_ applied: Bool, for field: IPTCField, reverseGeocodes: Bool = false) {
        guard let text = trimmedValue(for: field) else { return }
        if !applied { requestedGPS.remove(field) }
        // Only remember choices that differ from the ordinary nonblank/blank behavior.
        application[field] = applied && (reverseGeocodes || !text.isEmpty) ? nil : applied
    }

    mutating func edit(_ text: String, for field: IPTCField, reverseGeocodes: Bool = false) {
        guard let keyPath = Self.fields.first(where: { $0.0 == field })?.1 else { return }
        let wasApplied = isApplied(field)
        self[keyPath: keyPath] = text
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { requestedGPS.remove(field) }
        if wasApplied { setApplied(true, for: field, reverseGeocodes: reverseGeocodes) }
    }

    mutating func useGPS(for field: IPTCField) {
        edit("", for: field, reverseGeocodes: true)
        setApplied(true, for: field, reverseGeocodes: true)
        requestedGPS.insert(field)
    }

    mutating func remove(_ field: IPTCField) {
        edit("", for: field)
        setApplied(false, for: field)
    }

    mutating func enableAutomatic(for field: IPTCField) {
        application[field] = nil
    }

    private func trimmedValue(for field: IPTCField) -> String? {
        guard let keyPath = Self.fields.first(where: { $0.0 == field })?.1 else { return nil }
        return self[keyPath: keyPath].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var fields: [(IPTCField, WritableKeyPath<Self, String>)] {
        [(.city, \.city), (.stateOrProvince, \.stateOrProvince), (.country, \.country)]
    }
}

/// What loading a template changes, so the load can be undone.
struct IngestTemplateState: Equatable {
    var choice: IngestTemplateChoice?
    var metadata: CaptionTemplate
    var layout: MetadataTemplateLayout
    var locations: IngestLocationOverrides
}

extension IngestDraft {
    var ingestTemplateState: IngestTemplateState {
        .init(choice: ingestOptions.template, metadata: ingestOptions.metadata,
              layout: ingestOptions.metadataLayout, locations: ingestLocationOverrides)
    }
}

struct IngestLocationExamples: Equatable, Sendable {
    var city: [String] = []
    var stateOrProvince: [String] = []
    var country: [String] = []
}

extension IngestDraft {
    var ingestGPSAvailability: IngestGPSAvailability {
        if ingestSources.isEmpty { return .noSources }
        let incoming = incomingIngestSources
        if incoming.contains(where: { source in
            source.gpsReports.values.contains { $0.coordinate != nil }
        }) {
            return .available
        }
        if checkingIngestHistory || incoming.contains(where: { $0.scanning || $0.readingLocation }) { return .checking }
        return incoming.contains(where: { $0.gpsReports.count < $0.captures.count }) ? .unchecked : .unavailable
    }
}

extension Workspace {
    func wantsIngestLocationLookup(_ draft: IngestDraft) -> Bool {
        preferences.automaticLocationLookupEnabled && draft.ingestGPSOverride != false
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
        draft.invalidatePlan()
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func ingestLocationExamples(for draft: IngestDraft) -> IngestLocationExamples {
        guard preferences.automaticLocationLookupEnabled else { return IngestLocationExamples() }
        let examples = draft.ingestLocationExamples
        guard examples != IngestLocationExamples(),
              draft.ingestOptions.metadata.geocodesPhotoMechanicLocations != true,
              let patch = ingestMetadataRules(for: draft).patch,
              patch.iptc[.locationCreated] != nil || patch.iptcAppends[.locationCreated] != nil else { return examples }
        return IngestLocationExamples()
    }

    func setIngestLocationOverrides(_ overrides: IngestLocationOverrides, in draft: IngestDraft) {
        guard canEditTransferDraft(draft), overrides != draft.ingestLocationOverrides else { return }
        draft.ingestLocationOverrides = overrides
        draft.invalidatePlan()
        prepareIngestSources(draft)
    }

    func setIngestReverseGeocoding(_ enabled: Bool, in draft: IngestDraft) {
        guard preferences.automaticLocationLookupEnabled, canEditTransferDraft(draft), draft.ingestGPSOverride != enabled else { return }
        draft.reverseGeocodesGPS = enabled
        draft.invalidatePlan()
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func refreshIngestGPSLocations(
        _ draft: IngestDraft,
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() }
    ) {
        draft.cancelIngestGPSLookup()
        draft.ingestGPSResult = nil
        draft.ingestLocationExamples = IngestLocationExamples()
        guard wantsIngestLocationLookup(draft), dialog === draft, draft.reverseGeocodesGPS, !draft.preparing, !draft.committing,
              !draft.checkingIngestHistory,
              draft.ingestSources.allSatisfy({ !$0.scanning && !$0.readingLocation && $0.problem == nil }) else { return }
        let sources = draft.incomingIngestSources
        draft.ingestGPSLookup = Task { [weak self, weak draft] in
            guard let self, let draft else { return }
            let result = await self.resolveIngestLocations(
                sources, configuredOnlineKey: configuredOnlineKey,
                didResolveOffline: { examples in
                    guard !Task.isCancelled, self.preferences.automaticLocationLookupEnabled, self.dialog === draft else { return }
                    draft.ingestLocationExamples = examples
                }
            )
            guard !Task.isCancelled, self.preferences.automaticLocationLookupEnabled, self.dialog === draft else { return }
            draft.ingestGPSResult = result
            draft.ingestLocationExamples = result.examples(from: sources)
            draft.ingestGPSLookup = nil
        }
    }

    func resolveIngestLocations(
        _ sources: [IngestSourceEntry],
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() },
        didResolveOffline: ((IngestLocationExamples) -> Void)? = nil
    ) async -> IngestPlaceResults {
        await resolveTemplateLocations(sources.flatMap { $0.gpsReports.values }, onlineCity: true,
                                       configuredOnlineKey: configuredOnlineKey) { result in
            didResolveOffline?(result.examples(from: sources))
        }
    }

    func resolveTemplateLocations(
        _ reports: [CaptureGPSReport], onlineCity: Bool,
        configuredOnlineKey: @escaping @Sendable () throws -> String? = { try GeoapifySettings.configuredAPIKey() },
        didResolveOffline: ((IngestPlaceResults) -> Void)? = nil
    ) async -> IngestPlaceResults {
        guard preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
        let coordinates = Set(reports.compactMap(\.coordinate))
        var result = IngestPlaceResults()
        guard !coordinates.isEmpty else { return result }
        do {
            result.places = try await locationPackLibrary.places(for: coordinates)
        } catch is CancellationError {
            return result
        } catch {
            result.error = "Could not read offline location data. Check Location Data in Settings."
        }
        guard !Task.isCancelled, preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
        didResolveOffline?(result)
        guard onlineCity else { return result }

        let onlineCandidates = Set(reports.compactMap(\.coordinateForOnlineCityLookup))
        let targets = onlineCandidates.compactMap { coordinate -> GeoapifyCityLookup.Location? in
            let place = result.places[coordinate]
            guard place?.city == nil else { return nil }
            return .init(coordinate: coordinate, countryCode: place?.countryCode, region: place?.region)
        }
        guard !targets.isEmpty else { return result }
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
    var places: [GPSCoordinate: OfflinePlace] = [:]
    var error: String?
    var onlineSuggestions: [GPSCoordinate: GeoapifyCitySuggestion] = [:]
    var onlineLookupError: String?
    let startedAt = ContinuousClock.now

    var isCurrent: Bool { startedAt.duration(to: .now) < .seconds(30 * 60) }

    func examples(from sources: [IngestSourceEntry]) -> IngestLocationExamples {
        let resolved = sources.flatMap { source in
            source.captures.compactMap { resolution(for: source.gpsReports[$0.id]).place }
        }
        func unique(_ field: KeyPath<OfflinePlace, String?>) -> [String] {
            var seen = Set<String>()
            return resolved.compactMap { $0[keyPath: field] }.filter { seen.insert($0.lowercased()).inserted }
        }
        return .init(city: unique(\.city), stateOrProvince: unique(\.region), country: unique(\.country))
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

enum IngestLocationMetadata {
    static func projectedFields(for selected: Set<IPTCField>, legacy: Bool) -> Set<IPTCField> {
        guard !selected.isEmpty else { return [] }
        var fields: Set<IPTCField> = legacy ? selected : [.locationCreated]
        if legacy, selected.contains(.country) { fields.insert(.countryCode) }
        if selected.contains(.city) { fields.insert(.locationAttribution) }
        return fields
    }

    static func photoMechanicPatch(
        _ original: XMPPatch?, report: CaptureGPSReport?, place: OfflinePlace?, onlineAttribution: String? = nil, capture: URL,
        fields selected: Set<IPTCField>, blockedFields: Set<IPTCField> = [], summary: inout IngestLocationSummary
    ) -> XMPPatch? {
        let hasTemplateCity: Bool
        if case .set(.text(let city)) = original?.iptc[.city] {
            hasTemplateCity = !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            hasTemplateCity = false
        }
        if selected.contains(.city), place?.city == nil, !hasTemplateCity, report?.hasExistingLocation != true {
            summary.requiresLocation(capture)
        }
        guard let place, report?.canReadExistingLocation != false, report?.hasConflictingLocations != true,
              placeAgreesWithSavedLocation(place, report: report, applying: original) else { return original }
        let fields: [(output: IPTCField, checkbox: IPTCField, value: String?)] = [
            (.city, .city, place.city), (.stateOrProvince, .stateOrProvince, place.region),
            (.country, .country, place.country), (.countryCode, .country, place.countryCode)
        ]
        var patch = original ?? XMPPatch()
        for (field, checkbox, value) in fields where selected.contains(checkbox) {
            guard let value, !value.isEmpty, patch.iptc[field] == nil, !blockedFields.contains(field),
                  report?.savedPlaceValue(for: field) == nil, report?.preservesLocationClear(for: field) != true else { continue }
            patch.iptc[field] = .set(.text(value))
        }
        if selected.contains(.city), let onlineAttribution, patch.iptc[.city] != original?.iptc[.city] {
            patch.iptc[.locationAttribution] = .set(.text(onlineAttribution))
        }
        return patch == XMPPatch() ? nil : patch
    }

    static func patch(
        _ original: XMPPatch?, report: CaptureGPSReport?, place: OfflinePlace?, onlineAttribution: String? = nil, capture: URL,
        fields selected: Set<IPTCField>, blockedFields: Set<IPTCField> = [], summary: inout IngestLocationSummary
    ) -> XMPPatch? {
        let fillsCity = selected.contains(.city)
        if let write = original?.iptc[.locationCreated], write != .unchanged { return original }
        guard original?.iptcAppends[.locationCreated] == nil else { return original }
        if report?.hasConflictingLocations == true || (place != nil && report?.canReadExistingLocation == false) {
            if fillsCity { summary.requiresLocation(capture) }
            return original
        }
        let existing = report?.existingLocationCreated ?? []
        guard existing.count <= 1 else { return original }
        var record = existing.first ?? IPTCRecord()
        guard let place else {
            if fillsCity, report?.hasExistingLocation != true, !hasCity(record) { summary.requiresLocation(capture) }
            return original
        }
        let values: [(output: IPTCRecordField, checkbox: IPTCField, value: String?)] = [
            (.locationCity, .city, place.city), (.locationStateOrProvince, .stateOrProvince, place.region),
            (.locationCountry, .country, place.country), (.locationCountryCode, .country, place.countryCode)
        ]
        guard placeAgreesWithSavedLocation(place, report: report, applying: original) else {
            if fillsCity, !hasCity(record), report?.hasExistingCity != true { summary.requiresLocation(capture) }
            return original
        }
        let hadCity = hasCity(record)
        for (key, checkbox, value) in values where selected.contains(checkbox) {
            guard let value, !value.isEmpty else { continue }
            let field: IPTCField = key == .locationCountryCode ? .countryCode : checkbox
            guard original?.iptc[field] == nil, !blockedFields.contains(field), report?.savedPlaceValue(for: field) == nil,
                  report?.preservesLocationClear(for: field) != true else { continue }
            record.fields[key] = .text(value)
        }
        if fillsCity, !hasCity(record), report?.hasExistingCity != true { summary.requiresLocation(capture) }
        guard !record.fields.isEmpty, record != existing.first else { return original }
        var patched = original ?? XMPPatch()
        patched.iptc[.locationCreated] = .set(.records([record]))
        if fillsCity, let onlineAttribution, !hadCity, hasCity(record) {
            patched.iptc[.locationAttribution] = .set(.text(onlineAttribution))
        }
        return patched
    }

    private static func hasCity(_ record: IPTCRecord) -> Bool {
        guard case let .text(city) = record.fields[.locationCity] else { return false }
        return !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func placeAgreesWithSavedLocation(_ place: OfflinePlace, report: CaptureGPSReport?, applying patch: XMPPatch?) -> Bool {
        let components: [(IPTCField, String?)] = [(.city, place.city), (.stateOrProvince, place.region),
                                                   (.country, place.country), (.countryCode, place.countryCode)]
        return components.allSatisfy { field, candidate in
            guard patch?.iptc[field] == nil, let candidate, let saved = report?.savedPlaceValue(for: field),
                  !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
            return saved.localizedCaseInsensitiveCompare(candidate) == .orderedSame
        }
    }
}
