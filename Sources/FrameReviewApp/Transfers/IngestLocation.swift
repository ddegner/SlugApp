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

    init(city: String = "", stateOrProvince: String = "", country: String = "") {
        self.city = city
        self.stateOrProvince = stateOrProvince
        self.country = country
    }

    /// Transfer the location actions to their dedicated Ingest controls.
    static func extract(from template: inout CaptionTemplate) -> Self {
        var overrides = Self()
        for (field, keyPath) in fields {
            if template.isApplied(.iptc(field)) {
                if case .text(let text)? = template.iptcValue(for: field) {
                    overrides[keyPath: keyPath] = text
                }
                overrides.setApplied(true, for: field)
            }
            template.setIPTCAction(.leaveAsIs, for: field)
        }
        return overrides
    }

    var trimmed: Self {
        var copy = self
        for (_, keyPath) in Self.fields {
            copy[keyPath: keyPath] = self[keyPath: keyPath].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return copy
    }

    var hasChanges: Bool { Self.fields.contains { isApplied($0.0) } }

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
        // Only remember choices that differ from the ordinary nonblank/blank behavior.
        application[field] = applied && (reverseGeocodes || !text.isEmpty) ? nil : applied
    }

    mutating func edit(_ text: String, for field: IPTCField, reverseGeocodes: Bool = false) {
        guard let keyPath = Self.fields.first(where: { $0.0 == field })?.1 else { return }
        let wasApplied = isApplied(field)
        self[keyPath: keyPath] = text
        if wasApplied { setApplied(true, for: field, reverseGeocodes: reverseGeocodes) }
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

extension TransferDraft {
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

extension TransferDraft {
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
    func wantsIngestLocationLookup(_ draft: TransferDraft) -> Bool {
        preferences.automaticLocationLookupEnabled && draft.ingestGPSOverride != false
    }

    func setAutomaticLocationLookup(_ enabled: Bool) {
        guard preferences.automaticLocationLookupEnabled != enabled else { return }
        preferences.automaticLocationLookupEnabled = enabled
        savePreferences()
        if !enabled { geoapifySession = nil }
        guard let draft = dialog, draft.purpose == .ingest, !draft.committing else { return }
        draft.invalidatePlan()
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func ingestLocationExamples(for draft: TransferDraft) -> IngestLocationExamples {
        guard preferences.automaticLocationLookupEnabled else { return IngestLocationExamples() }
        let examples = draft.ingestLocationExamples
        guard examples != IngestLocationExamples(),
              let metadata = try? ingestCaptionTemplate(for: draft.ingestOptions, creatorOverrides: draft.ingestCreatorOverrides),
              !metadata.geocodesPhotoMechanicLocations, let patch = metadata.patch,
              patch.iptc[.locationCreated] != nil || patch.iptcAppends[.locationCreated] != nil else { return examples }
        return IngestLocationExamples()
    }

    func setIngestLocationOverrides(_ overrides: IngestLocationOverrides, in draft: TransferDraft) {
        guard canEditTransferDraft(draft), overrides != draft.ingestLocationOverrides else { return }
        draft.ingestLocationOverrides = overrides
        draft.invalidatePlan()
        prepareIngestSources(draft)
    }

    func setIngestReverseGeocoding(_ enabled: Bool, in draft: TransferDraft) {
        guard preferences.automaticLocationLookupEnabled, canEditTransferDraft(draft), draft.ingestGPSOverride != enabled else { return }
        draft.reverseGeocodesGPS = enabled
        draft.invalidatePlan()
        prepareIngestSources(draft)
        refreshIngestGPSLocations(draft)
    }

    func refreshIngestGPSLocations(
        _ draft: TransferDraft,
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
        guard preferences.automaticLocationLookupEnabled else { return IngestPlaceResults() }
        let reports = sources.flatMap { $0.gpsReports.values }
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
        if let didResolveOffline { didResolveOffline(result.examples(from: sources)) }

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
        guard canReadExistingLocation, !hasExistingCity, !hasConflictingLocations else { return nil }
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

    mutating func requiresLocation(_ url: URL) {
        unresolved += 1
        if firstUnresolvedPath == nil { firstUnresolvedPath = url.path }
    }
}

enum IngestLocationMetadata {
    static func applying(
        _ overrides: IngestLocationOverrides, to original: XMPPatch?, capture: PhotoCapture, report: CaptureGPSReport?
    ) throws -> XMPPatch? {
        guard overrides.hasChanges else { return original }
        let fields: [(IPTCField, IPTCRecordField)] = [
            (.city, .locationCity), (.stateOrProvince, .locationStateOrProvince), (.country, .locationCountry)
        ]
        let countryCode: String? = if case .set(let country) = overrides.change(for: .country) {
            countryCodes[countryKey(country)]
        } else {
            nil
        }
        var patch = original ?? XMPPatch()
        for (legacy, _) in fields {
            switch overrides.change(for: legacy) {
            case .set(let text): patch.iptc[legacy] = .set(.text(text))
            case .clear: patch.iptc[legacy] = .clear
            case .unchanged: break
            }
        }
        if overrides.isApplied(.country) { patch.iptc[.countryCode] = countryCode.map { .set(.text($0)) } ?? .clear }
        if overrides.isApplied(.city) { patch.iptc[.locationAttribution] = .clear }

        var records: [IPTCRecord]
        switch patch.iptc[.locationCreated] {
        case .set(.records(let explicit)): records = explicit
        case .clear: records = []
        case nil, .unchanged:
            let existing = if let report { report.editableLocationCreated } else {
                try CaptureGPSReport.readEditableLocationCreated(for: capture)
            }
            guard let existing else { return patch }
            records = existing
        default: return patch
        }
        let previous = records
        if records.isEmpty { records.append(IPTCRecord()) }
        for index in records.indices {
            for (legacy, member) in fields {
                switch overrides.change(for: legacy) {
                case .set(let text): records[index].fields[member] = .text(text)
                case .clear: records[index].fields[member] = nil
                case .unchanged: break
                }
            }
            if overrides.isApplied(.country) { records[index].fields[.locationCountryCode] = countryCode.map(IPTCValue.text) }
        }
        records.removeAll { $0.fields.isEmpty }
        if records != previous {
            patch.iptc[.locationCreated] = records.isEmpty ? .clear : .set(.records(records))
        }
        return patch
    }

    private static func countryKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static let countryCodes: [String: String] = {
        let english = Locale(identifier: "en_US")
        var codes = ["united states of america": "US", "uk": "GB"]
        for region in Locale.Region.isoRegions where region.identifier.utf8.count == 2 {
            let code = region.identifier
            codes[countryKey(code)] = code
            for locale in [english, Locale.current] {
                if let name = locale.localizedString(forRegionCode: code) {
                    codes[countryKey(name)] = code
                }
            }
        }
        return codes
    }()

    static func photoMechanicPatch(
        _ original: XMPPatch?, report: CaptureGPSReport?, place: OfflinePlace?, onlineAttribution: String? = nil, capture: URL,
        fields selected: Set<IPTCField>, summary: inout IngestLocationSummary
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
        guard let place else { return original }
        let fields: [(output: IPTCField, checkbox: IPTCField, value: String?)] = [
            (.city, .city, place.city), (.stateOrProvince, .stateOrProvince, place.region),
            (.country, .country, place.country), (.countryCode, .country, place.countryCode)
        ]
        var patch = original ?? XMPPatch()
        for (field, checkbox, value) in fields where selected.contains(checkbox) {
            guard let value, !value.isEmpty else { continue }
            patch.iptc[field] = .set(.text(value))
        }
        if selected.contains(.city), let onlineAttribution, place.city != nil {
            patch.iptc[.locationAttribution] = .set(.text(onlineAttribution))
        }
        return patch == XMPPatch() ? nil : patch
    }

    static func patch(
        _ original: XMPPatch?, report: CaptureGPSReport?, place: OfflinePlace?, onlineAttribution: String? = nil, capture: URL,
        fields selected: Set<IPTCField>, summary: inout IngestLocationSummary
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
        // A skipped GPS field cannot permit mixing a conflicting place into the existing record.
        for (key, _, value) in values where key != .locationCity {
            guard let old = record.fields[key], case let .text(current) = old,
                  !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let found = value else { continue }
            if current.localizedCaseInsensitiveCompare(found) != .orderedSame {
                if fillsCity, !hasCity(record) { summary.requiresLocation(capture) }
                return original
            }
        }
        for (key, checkbox, value) in values where selected.contains(checkbox) {
            guard let value, !value.isEmpty else { continue }
            if let old = record.fields[key] {
                if case let .text(text) = old, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    record.fields[key] = .text(value)
                }
            } else {
                record.fields[key] = .text(value)
            }
        }
        if fillsCity, !hasCity(record) { summary.requiresLocation(capture) }
        guard !record.fields.isEmpty, record != existing.first else { return original }
        var patched = original ?? XMPPatch()
        patched.iptc[.locationCreated] = .set(.records([record]))
        if fillsCity, let onlineAttribution, hasCity(record) {
            patched.iptc[.locationAttribution] = .set(.text(onlineAttribution))
        }
        return patched
    }

    private static func hasCity(_ record: IPTCRecord) -> Bool {
        guard case let .text(city) = record.fields[.locationCity] else { return false }
        return !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
