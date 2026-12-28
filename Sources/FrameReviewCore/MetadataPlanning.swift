import Foundation
import FrameReviewMetadata

/// The same user choice drives both editors. Only an untouched field follows the editor's default.
/// A manual draft can stay behind an unchecked box or a globe without becoming a write.
public enum LocationFieldState: Equatable, Sendable {
    case followDefault
    case unchanged(String = "")
    case automatic(String = "")
    case manual(String)
    case clear

    public static let fields: [IPTCField] = [.city, .stateOrProvince, .country]

    public enum Edit: Sendable {
        case include(Bool), automatic(Bool), text(String), clear, keepIncoming
    }

    public var text: String {
        switch self {
        case .unchanged(let text), .automatic(let text), .manual(let text): text
        case .followDefault, .clear: ""
        }
    }

    public var inputText: String { requestsGPS ? "" : text }

    public var requestsGPS: Bool {
        if case .automatic = self { return true }
        return false
    }

    public var allowsGPS: Bool { self == .followDefault || requestsGPS }

    public var change: XMPChange<String> {
        switch self {
        case .manual(let value): .set(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .clear: .clear
        case .followDefault, .unchanged, .automatic: .unchanged
        }
    }

    public func editing(_ edit: Edit) -> Self {
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch edit {
        case .automatic(true): return .automatic(text)
        case .automatic(false): return blank ? .unchanged() : .manual(text)
        case .include(true): return blank ? .automatic() : .manual(text)
        case .include(false), .keepIncoming: return .unchanged(text)
        case .text(let value):
            // A field editor can echo its displayed string when the prompt or focus changes.
            guard value != inputText else { return self }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .unchanged(value) : .manual(value)
        case .clear: return .clear
        }
    }
}

public struct TemplateLocations: Equatable, Sendable {
    private var states: [IPTCField: LocationFieldState] = [:]

    public init(city: String = "", stateOrProvince: String = "", country: String = "") {
        update(.city, .text(city))
        update(.stateOrProvince, .text(stateOrProvince))
        update(.country, .text(country))
    }

    public subscript(field: IPTCField) -> LocationFieldState {
        get { states[field] ?? .followDefault }
        set {
            guard LocationFieldState.fields.contains(field) else { return }
            states[field] = newValue == .followDefault ? nil : newValue
        }
    }

    public var trimmed: Self {
        var copy = self
        for (field, state) in states {
            if case .set(let value) = state.change { copy[field] = .manual(value) }
        }
        return copy
    }

    public var requestedGPS: Set<IPTCField> { Set(states.compactMap { $1.requestsGPS ? $0 : nil }) }
    public var gpsFields: Set<IPTCField> { Set(LocationFieldState.fields.filter { self[$0].allowsGPS }) }
    public var explicitFields: Set<IPTCField> { Set(states.keys) }
    public var authoredFields: Set<IPTCField> {
        Set(states.compactMap { $1.requestsGPS || $1.change != .unchanged ? $0 : nil })
    }

    public func templatePatch(style: XMPTemplateVariableStyle?) -> XMPPatch {
        let values = states.compactMapValues { state -> XMPChange<IPTCValue>? in
            switch state.change {
            case .set(let text): .set(.text(text))
            case .clear: .clear
            case .unchanged: nil
            }
        }
        var patch = XMPPatch(iptc: values, templateVariableStyle: style == .photoMechanic ? .photoMechanicExtended : style ?? .frameReview)
        if !patch.hasTemplateVariables, (try? patch.validateTemplateVariables()) != nil { patch.templateVariableStyle = nil }
        return patch
    }

    public mutating func update(_ field: IPTCField, _ action: LocationFieldState.Edit) {
        self[field] = self[field].editing(action)
    }
}

public struct IngestLocationSummary: Equatable, Sendable {
    public var unresolved = 0
    public var firstUnresolvedPath: String?
    public var lookupError: String?
    public var onlineLookupError: String?
    public var templateWarning: String?

    public init(unresolved: Int = 0, firstUnresolvedPath: String? = nil,
                lookupError: String? = nil, onlineLookupError: String? = nil, templateWarning: String? = nil) {
        self.unresolved = unresolved
        self.firstUnresolvedPath = firstUnresolvedPath
        self.lookupError = lookupError
        self.onlineLookupError = onlineLookupError
        self.templateWarning = templateWarning
    }

    public mutating func requiresLocation(_ url: URL) {
        unresolved += 1
        if firstUnresolvedPath == nil { firstUnresolvedPath = url.path }
    }
}

public struct IngestPlaceResults: Sendable {
    public var includesCityLookup = false
    public var places: [GPSCoordinate: OfflinePlace] = [:]
    public var error: String?
    public var onlineSuggestions: [GPSCoordinate: GeoapifyCitySuggestion] = [:]
    public var onlineLookupError: String?
    public let startedAt = ContinuousClock.now

    public init(includesCityLookup: Bool = false, places: [GPSCoordinate: OfflinePlace] = [:],
                error: String? = nil, onlineSuggestions: [GPSCoordinate: GeoapifyCitySuggestion] = [:],
                onlineLookupError: String? = nil) {
        self.includesCityLookup = includesCityLookup
        self.places = places
        self.error = error
        self.onlineSuggestions = onlineSuggestions
        self.onlineLookupError = onlineLookupError
    }

    public var isCurrent: Bool { startedAt.duration(to: .now) < .seconds(30 * 60) }

    public func resolution(for report: CaptureGPSReport?) -> (place: OfflinePlace?, attribution: String?) {
        guard let report, let coordinate = report.coordinate else { return (nil, nil) }
        let offline = places[coordinate]
        guard offline?.city == nil, report.coordinateForOnlineCityLookup != nil,
              let online = onlineSuggestions[coordinate], online.isHighConfidence else { return (offline, nil) }
        return (OfflinePlace(country: offline?.country ?? online.country, countryCode: offline?.countryCode ?? online.countryCode,
                             region: offline?.region ?? online.region, city: online.city), online.attribution)
    }
}

extension CaptureGPSReport {
    public var coordinateForOnlineCityLookup: GPSCoordinate? {
        guard canReadExistingLocation, !hasExistingCity, !hasConflictingLocations,
              !preservesLocationClear(for: .city) else { return nil }
        return coordinate
    }
}

/// Everything that affects which missing values GPS can supply. The values of a
/// manual override don't matter, but removing that override can expose a conflict.
public struct LocationFillRules: Equatable, Sendable {
    public let fields: Set<IPTCField>
    public let legacy: Bool
    private let authored: Set<IPTCField>
    private let preserved: Set<IPTCField>

    public init(fields: Set<IPTCField>, patch: XMPPatch, preserved: Set<IPTCField>, legacy: Bool) {
        let components: Set<IPTCField> = [.city, .stateOrProvince, .country, .countryCode]
        self.authored = components.intersection(patch.iptc.keys)
        self.preserved = components.intersection(preserved)
        self.fields = fields.subtracting(authored).subtracting(preserved)
        self.legacy = legacy
    }

    public var projectedFields: Set<IPTCField> {
        guard !fields.isEmpty else { return [] }
        var output: Set<IPTCField> = legacy ? fields : [.locationCreated]
        if legacy, fields.contains(.country) { output.insert(.countryCode) }
        if fields.contains(.city) { output.insert(.locationAttribution) }
        return output
    }

    /// Both the preview and the write use this exact set of per-photo additions.
    public func additions(for place: OfflinePlace, report: CaptureGPSReport) -> [IPTCField: String] {
        guard report.canReadExistingLocation, !report.hasConflictingLocations,
              legacy || (report.existingLocationCreated?.count ?? 0) <= 1 else { return [:] }
        let components: [(IPTCField, String?)] = [(.city, place.city), (.stateOrProvince, place.region),
                                                  (.country, place.country), (.countryCode, place.countryCode)]
        var additions: [IPTCField: String] = [:]
        for (field, candidate) in components {
            guard !authored.contains(field), let candidate else { continue }
            if let saved = report.savedPlaceValue(for: field) {
                if !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   saved.localizedCaseInsensitiveCompare(candidate) != .orderedSame { return [:] }
                continue
            }
            guard fields.contains(field == .countryCode ? .country : field), !candidate.isEmpty,
                  !preserved.contains(field), !report.preservesLocationClear(for: field) else { continue }
            additions[field] = candidate
        }
        return additions
    }

    public func changes(
        for report: CaptureGPSReport, place: OfflinePlace?, attribution: String?, capture: URL, summary: inout IngestLocationSummary
    ) -> [IPTCField: XMPChange<IPTCValue>] {
        let values = place.map { additions(for: $0, report: report) } ?? [:]
        let missingCity = legacy ? place?.city == nil && !report.hasExistingLocation
            : !report.hasExistingCity && (place != nil || !report.hasExistingLocation)
        if fields.contains(.city), values[.city] == nil, missingCity {
            summary.requiresLocation(capture)
        }
        guard !values.isEmpty else { return [:] }
        var changes: [IPTCField: XMPChange<IPTCValue>] = [:]
        if legacy {
            changes = values.mapValues { .set(.text($0)) }
        } else {
            var record = report.existingLocationCreated?.first ?? IPTCRecord()
            for (field, text) in values {
                if let member = field.capturePlaceMember { record.fields[member] = .text(text) }
            }
            changes[.locationCreated] = .set(.records([record]))
        }
        if values[.city] != nil, let attribution {
            changes[.locationAttribution] = .set(.text(attribution))
        }
        return changes
    }
}

public struct MetadataTemplateRun: Sendable {
    public let date: Date
    public let timeZone: TimeZone
    public let locale: Locale
    public let calendar: Calendar
    public let slug: String
    public let ingestSequence: String?

    public init(date: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current,
                calendar: Calendar = .current, slug: String, ingestSequence: String? = nil) {
        self.date = date
        self.timeZone = timeZone
        self.locale = locale
        self.calendar = calendar
        self.slug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ingestSequence = ingestSequence
    }

    public func values(for required: Set<String>, sequence: String?) -> [String: String] {
        let day = TransferNaming.day(date, in: timeZone)
        let available = ["slug": slug, "date": day, "todaysort": day.replacingOccurrences(of: "-", with: ""),
                         "sequence": sequence, "ingestdate": day, "ingestsequence": ingestSequence]
        return available.compactMapValues { $0 }.filter { required.contains($0.key) }
    }
}

public struct MetadataTemplatePreparation: Sendable {
    public var readOrder: MetadataReadOrder = .default
    public let patch: XMPPatch
    public let allowsGPS: Bool
    public let locationFill: LocationFillRules
    public var gpsFields: Set<IPTCField> { locationFill.fields }
    public let requestedGPSFields: Set<IPTCField>
    public let preservedFields: Set<IPTCField>
    public let requiredVariables: Set<String>
    public let referencedVariables: Set<String>
    public let needsCaptureDate: Bool
    public let needsPlace: Bool
    private let usesVariables: Bool

    public init(
        patch: XMPPatch?, locationOverrides: TemplateLocations = .init(), gpsFields: Set<IPTCField> = [],
        requestedGPSFields: Set<IPTCField> = [], preserved: Set<MetadataTemplateField> = [], legacyGPSProjection: Bool = false,
        locationStyle: XMPTemplateVariableStyle? = nil
    ) {
        let authored = locationOverrides.templatePatch(style: locationStyle).fillingTemplateFields(from: patch ?? XMPPatch())
        let kept = Set(preserved.compactMap { field -> IPTCField? in
            if case .iptc(let iptc) = field { return iptc }
            return nil
        })
        let editsLocation = authored.iptc[.locationCreated] != nil || authored.iptcAppends[.locationCreated] != nil
        self.patch = authored
        allowsGPS = !editsLocation && !kept.contains(.locationCreated)
        locationFill = LocationFillRules(fields: allowsGPS ? gpsFields : [], patch: authored, preserved: kept, legacy: legacyGPSProjection)
        self.requestedGPSFields = requestedGPSFields.intersection(locationFill.fields)
        preservedFields = kept
        requiredVariables = authored.requiredTemplateVariables
        referencedVariables = authored.referencedTemplateVariables
        needsCaptureDate = authored.needsTemplateCaptureDate
        needsPlace = authored.needsTemplateCapturePlace || !self.requestedGPSFields.isEmpty
        usesVariables = authored.hasTemplateVariables
    }

    public var hasWork: Bool { patch != XMPPatch() || !requestedGPSFields.isEmpty }

    public var compatibilityIssue: String? {
        let ingestOnly = requiredVariables.intersection(["ingestdate", "ingestsequence"])
        guard !ingestOnly.isEmpty else { return nil }
        let tokens = ingestOnly.sorted().map { "{\($0)}" }.joined(separator: ", ")
        return "Use \(tokens) in Ingest, where the app can fill them in."
    }

    public func inputIssue(slug: String) -> String? {
        if let compatibilityIssue { return compatibilityIssue }
        if requiredVariables.contains("slug"), slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return TransferNamingError.missingSlug.localizedDescription
        }
        return nil
    }

    public static func readReports(
        _ captures: [PhotoCapture], includesGPS: Bool, readOrder: MetadataReadOrder = .default,
        stop: @escaping @Sendable () -> Bool = { false },
        reader: @escaping @Sendable (PhotoCapture, Bool, MetadataReadOrder) throws -> CaptureGPSReport = {
            try CaptureGPSReport.read(for: $0, includesGPS: $1, readOrder: $2)
        }
    ) async throws -> [String: CaptureGPSReport] {
        let worker = Task.detached(priority: .utility) {
            var reports: [String: CaptureGPSReport] = [:]
            for capture in captures {
                if stop() { throw CancellationError() }
                try Task.checkCancellation()
                reports[capture.id] = try reader(capture, includesGPS, readOrder)
            }
            return reports
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    public func lookupCandidates(_ reports: [String: CaptureGPSReport]) -> [CaptureGPSReport] {
        reports.values.filter { report in
            report.coordinate != nil && report.canReadExistingLocation && !report.hasConflictingLocations
                && gpsFields.contains { field in
                    report.savedPlaceValue(for: field) == nil && !report.preservesLocationClear(for: field)
                }
        }
    }

    public func prepare(
        _ capture: PhotoCapture, run: MetadataTemplateRun, sequence: String?, date: CaptureTemplateDate? = nil,
        report: CaptureGPSReport?, locations: IngestPlaceResults?, summary: inout IngestLocationSummary
    ) throws -> (patch: XMPPatch?, unresolved: Set<IPTCField>) {
        var authored = patch.resolvingToday(on: run.date, in: run.timeZone)
        let readsPlace = needsPlace || (locations != nil && !gpsFields.isEmpty)
        let place = readsPlace ? try report ?? CaptureGPSReport.read(for: capture, includesGPS: false, readOrder: readOrder) : nil
        var gps: [IPTCField: XMPChange<IPTCValue>] = [:]
        if let locations, let place, !gpsFields.isEmpty {
            let resolution = locations.resolution(for: place)
            gps = locationFill.changes(for: place, place: resolution.place, attribution: resolution.attribution,
                                       capture: capture.primary.url, summary: &summary)
                .filter { authored.iptc[$0.key] == nil && !preservedFields.contains($0.key) }
        }
        let unresolved = requestedGPSFields.filter { field in
            if let saved = place?.savedPlaceValue(for: field), !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            if gps[field] != nil { return false }
            guard let member = field.capturePlaceMember, case .set(let value)? = gps[.locationCreated] else { return true }
            return value.capturePlaceText(member) == nil
        }
        guard authored != XMPPatch() || !gps.isEmpty else { return (nil, unresolved) }
        let values = run.values(for: requiredVariables, sequence: sequence)
        if !values.isEmpty { authored.templateVariableValues = values }
        if usesVariables || needsCaptureDate || place != nil || !gps.isEmpty {
            let clock = needsCaptureDate ? date ?? CaptureTemplateDate(capture) : nil
            authored.prepareCaptureTemplate(filenameBase: capture.storageStem, date: clock, on: run.date, timeZone: run.timeZone,
                                            locale: run.locale, calendar: run.calendar, place: place, gps: gps,
                                            preservedFields: preservedFields)
        }
        return (authored, unresolved)
    }

    public func resolvePlaces(
        for captures: [PhotoCapture], readOrder: MetadataReadOrder? = nil, lookupAllowed: Bool,
        resolver: MetadataLocationResolver, stop: @escaping @Sendable () -> Bool = { false }
    ) async throws -> MetadataTemplatePlaces {
        if stop() { throw CancellationError() }
        try Task.checkCancellation()
        let looksUpGPS = lookupAllowed && !requestedGPSFields.isEmpty
        let reports = needsPlace ? try await Self.readReports(
            captures, includesGPS: looksUpGPS, readOrder: readOrder ?? self.readOrder,
            stop: stop, reader: resolver.readGPSReport
        ) : [:]
        return try await resolvePlaces(reports: reports, lookupAllowed: lookupAllowed, resolver: resolver, stop: stop)
    }

    public func resolvePlaces(
        reports: [String: CaptureGPSReport], lookupAllowed: Bool, resolver: MetadataLocationResolver,
        stop: @escaping @Sendable () -> Bool = { false }
    ) async throws -> MetadataTemplatePlaces {
        if stop() { throw CancellationError() }
        try Task.checkCancellation()
        let looksUpGPS = lookupAllowed && !requestedGPSFields.isEmpty
        let candidates = looksUpGPS ? lookupCandidates(reports) : []
        var results: IngestPlaceResults?
        if !candidates.isEmpty {
            var placeResults = IngestPlaceResults(includesCityLookup: gpsFields.contains(.city))
            let coordinates = Set(candidates.compactMap(\.coordinate))
            if !coordinates.isEmpty {
                do {
                    placeResults.places = try await resolver.offlinePlaces(coordinates, stop)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    placeResults.error = "Could not read offline location data. Check Location Data in Settings."
                }
            }
            if stop() { throw CancellationError() }
            try Task.checkCancellation()
            if gpsFields.contains(.city) {
                let onlineTargets = Set(candidates.compactMap(\.coordinateForOnlineCityLookup)).compactMap { coordinate -> GeoapifyCityLookup.Location? in
                    let place = placeResults.places[coordinate]
                    guard place?.city == nil else { return nil }
                    return .init(coordinate: coordinate, countryCode: place?.countryCode, region: place?.region)
                }
                if !onlineTargets.isEmpty {
                    do {
                        if let online = try await resolver.onlineCities(onlineTargets, stop) {
                            placeResults.onlineSuggestions = online.suggestions.filter { $0.value.isHighConfidence }
                            placeResults.onlineLookupError = online.issue?.localizedDescription
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        placeResults.onlineLookupError = "Could not look up cities online. Check Geoapify in Location Data settings."
                    }
                }
            }
            if stop() { throw CancellationError() }
            try Task.checkCancellation()
            results = placeResults
        }
        return MetadataTemplatePlaces(reports: reports, lookupAllowed: lookupAllowed, results: results)
    }
}

public struct MetadataTemplatePlaces: Sendable {
    public let reports: [String: CaptureGPSReport]
    public let lookupAllowed: Bool
    public let results: IngestPlaceResults?

    public init(reports: [String: CaptureGPSReport], lookupAllowed: Bool, results: IngestPlaceResults?) {
        self.reports = reports
        self.lookupAllowed = lookupAllowed
        self.results = results
    }
}

public struct TemplateLocationWarnings: Sendable {
    private var missing: [IPTCField: Int] = [:]

    public init() {}

    public mutating func record(_ fields: Set<IPTCField>) {
        for field in fields { missing[field, default: 0] += 1 }
    }

    public func message(lookupAllowed: Bool, results: IngestPlaceResults?) -> String? {
        guard !missing.isEmpty else { return nil }
        let fields = LocationFieldState.fields.compactMap { field in missing[field].map { "\(field.title) (\($0))" } }
        let summary = "GPS location unresolved for \(fields.joined(separator: ", ")). Existing location metadata was kept where available."
        if !lookupAllowed { return "Location lookup is off in Settings. " + summary }
        return [results?.error, results?.onlineLookupError, summary].compactMap { $0 }.joined(separator: " ")
    }
}

public struct MetadataBaselineTarget: Sendable {
    public let capture: PhotoCapture
    public let snapshot: XMPSnapshot

    public init(capture: PhotoCapture, snapshot: XMPSnapshot) {
        self.capture = capture
        self.snapshot = snapshot
    }
}

public struct MetadataPlanningError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum MetadataBatchEdit: Sendable {
    case template(MetadataTemplatePreparation, MetadataTemplateRun, sequenceStart: Int)
    case fields(XMPPatch)
    case editorialPaste(EditorialMetadataSnapshot, fields: XMPPatch)
    case pairedJPEGImport(PairedJPEGMetadataImportMode)

    public var hasChanges: Bool {
        switch self {
        case .pairedJPEGImport: true
        case .template(let preparation, _, _): preparation.hasWork
        case .fields(let patch), .editorialPaste(_, let patch): patch != XMPPatch()
        }
    }

    public func plan(
        captures: [PhotoCapture], policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder, timeZone: TimeZone, locale: Locale, calendar: Calendar,
        baseline: [String: MetadataBaselineTarget]? = nil, sequence: FilenameSequence? = nil,
        templatePlaces: MetadataTemplatePlaces? = nil, stop: @Sendable () -> Bool = { false }
    ) async throws -> (targets: [MetadataBatchTarget], warning: String?) {
        let planner = XMPStore(qos: .utility)
        var targets: [MetadataBatchTarget] = []
        var locationSummary = IngestLocationSummary()
        var locationWarnings = TemplateLocationWarnings()
        targets.reserveCapacity(captures.count)
        for (offset, capture) in captures.enumerated() {
            try Task.checkCancellation()
            if stop() { throw CancellationError() }
            do {
                // Refresh can replace a photo without changing its ID. The writer
                // checks its XMP separately, allowing unrelated sidecar edits.
                let expected: XMPSnapshot?
                if let baseline {
                    guard let original = baseline[capture.id], original.capture.matchesEditTarget(capture) else {
                        throw XMPStoreError.sourceChanged
                    }
                    expected = original.snapshot
                } else { expected = nil }
                let patch: XMPPatch
                switch self {
                case .editorialPaste(let snapshot, let fields):
                    let write = try await planner.planCaptureEditorialPaste(
                        snapshot, fields: fields, to: capture, policy: policy, baseline: expected, readOrder: readOrder
                    )
                    targets.append(.init(capture: capture, write: write, patch: fields))
                    continue
                case .pairedJPEGImport(let mode):
                    let result = try await planner.planPairedJPEGMetadataImport(mode, to: capture, policy: policy, readOrder: readOrder)
                    targets.append(.init(capture: capture, jpegImport: result))
                    continue
                case .template(var preparation, let run, _):
                    preparation.readOrder = readOrder
                    let prepared = try preparation.prepare(capture, run: run, sequence: sequence?.number(at: offset),
                                                           report: templatePlaces?.reports[capture.id], locations: templatePlaces?.results,
                                                           summary: &locationSummary)
                    patch = prepared.patch ?? XMPPatch()
                    locationWarnings.record(prepared.unresolved)
                case .fields(let fields):
                    patch = fields
                }
                let write = try await planner.planCaptureWrite(
                    patch, to: capture, policy: policy, fixedDateTimeZone: timeZone,
                    locale: locale, calendar: calendar, baseline: expected, readOrder: readOrder
                )
                targets.append(.init(capture: capture, write: write, patch: patch))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MetadataPlanningError("\(capture.filename). \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        return (targets, locationWarnings.message(lookupAllowed: templatePlaces?.lookupAllowed == true,
                                                  results: templatePlaces?.results))
    }
}
