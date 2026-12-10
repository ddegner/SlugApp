import Foundation
import FrameReviewCore

struct MetadataTemplateRun: Sendable {
    let date: Date
    let timeZone: TimeZone
    let locale: Locale
    let calendar: Calendar
    let slug: String
    let ingestSequence: String?

    init(date: Date = Date(), timeZone: TimeZone = .current, slug: String, ingestSequence: String? = nil) {
        self.date = date
        self.timeZone = timeZone
        locale = .current
        calendar = .current
        self.slug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ingestSequence = ingestSequence
    }

    func values(for required: Set<String>, sequence: String?) -> [String: String] {
        let day = IngestOptions.day(date, in: timeZone)
        let available = ["slug": slug, "date": day, "todaysort": day.replacingOccurrences(of: "-", with: ""),
                         "sequence": sequence, "ingestdate": day, "ingestsequence": ingestSequence]
        return available.compactMapValues { $0 }.filter { required.contains($0.key) }
    }
}

struct MetadataTemplatePreparation: Sendable {
    let patch: XMPPatch
    let gpsFields: Set<IPTCField>
    let requestedGPSFields: Set<IPTCField>
    let preservedFields: Set<IPTCField>
    let legacyGPSProjection: Bool
    let requiredVariables: Set<String>
    let referencedVariables: Set<String>
    let needsCaptureDate: Bool
    let needsPlace: Bool
    private let usesVariables: Bool

    init(_ template: CaptionTemplate) {
        let preserved = template.ingestPreservedFields ?? []
        self.init(patch: template.excludingFields(preserved).xmpPatch,
                  gpsFields: template.requestedGPSFields, requestedGPSFields: template.requestedGPSFields,
                  preserved: preserved, legacyGPSProjection: template.geocodesPhotoMechanicLocations == true)
    }

    init(
        patch: XMPPatch?, locationOverrides: IngestLocationOverrides = .init(), gpsFields: Set<IPTCField> = [],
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
        self.gpsFields = editsLocation || kept.contains(.locationCreated) ? [] : gpsFields
            .subtracting(kept).subtracting(authored.iptc.keys)
        self.requestedGPSFields = requestedGPSFields.intersection(self.gpsFields)
        preservedFields = kept
        self.legacyGPSProjection = legacyGPSProjection
        requiredVariables = authored.requiredTemplateVariables
        referencedVariables = authored.referencedTemplateVariables
        needsCaptureDate = authored.needsTemplateCaptureDate
        needsPlace = authored.needsTemplateCapturePlace || !self.requestedGPSFields.isEmpty
        usesVariables = authored.hasTemplateVariables
    }

    var hasWork: Bool { patch != XMPPatch() || !requestedGPSFields.isEmpty }

    var compatibilityIssue: String? {
        let ingestOnly = requiredVariables.intersection(["ingestdate", "ingestsequence"])
        guard !ingestOnly.isEmpty else { return nil }
        let tokens = ingestOnly.sorted().map { "{\($0)}" }.joined(separator: ", ")
        return "Use \(tokens) in Ingest, where Frame Review can fill them in."
    }

    func inputIssue(slug: String) -> String? {
        if let compatibilityIssue { return compatibilityIssue }
        if requiredVariables.contains("slug"), slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CopyPhotoPatternError.missingSlug.localizedDescription
        }
        return nil
    }

    static func readReports(_ captures: [PhotoCapture], includesGPS: Bool) async throws -> [String: CaptureGPSReport] {
        let worker = Task.detached(priority: .utility) {
            var reports: [String: CaptureGPSReport] = [:]
            for capture in captures {
                reports[capture.id] = try CaptureGPSReport.read(for: capture, includesGPS: includesGPS)
            }
            return reports
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func lookupCandidates(_ reports: [String: CaptureGPSReport]) -> [CaptureGPSReport] {
        reports.values.filter { report in
            report.coordinate != nil && report.canReadExistingLocation && !report.hasConflictingLocations
                && gpsFields.contains { field in
                    report.savedPlaceValue(for: field) == nil && !report.preservesLocationClear(for: field)
                }
        }
    }

    func prepare(
        _ capture: PhotoCapture, run: MetadataTemplateRun, sequence: String?, date: CaptureTemplateDate? = nil,
        report: CaptureGPSReport?, locations: IngestPlaceResults?, summary: inout IngestLocationSummary
    ) throws -> (patch: XMPPatch?, unresolved: Set<IPTCField>) {
        var authored = patch.resolvingToday(on: run.date, in: run.timeZone)
        let readsPlace = needsPlace || (locations != nil && !gpsFields.isEmpty)
        let place = readsPlace ? try report ?? CaptureGPSReport.read(for: capture, includesGPS: false) : nil
        var gps: [IPTCField: XMPChange<IPTCValue>] = [:]
        if let locations, !gpsFields.isEmpty {
            let resolution = locations.resolution(for: place)
            let enriched = legacyGPSProjection ? IngestLocationMetadata.photoMechanicPatch : IngestLocationMetadata.patch
            let result = enriched(authored, place, resolution.place, resolution.attribution, capture.primary.url,
                                  gpsFields, preservedFields, &summary)
            gps = result?.iptc.filter { field, _ in authored.iptc[field] == nil && !preservedFields.contains(field) } ?? [:]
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
}

struct MetadataTemplatePlaces: Sendable {
    let reports: [String: CaptureGPSReport]
    let lookupAllowed: Bool
    let results: IngestPlaceResults?
}

extension Workspace {
    func prepareMetadataTemplatePlaces(
        _ metadata: MetadataTemplatePreparation, for captures: [PhotoCapture], retaining prior: MetadataTemplatePlaces? = nil
    ) async throws -> MetadataTemplatePlaces {
        let lookupAllowed = prior?.lookupAllowed ?? preferences.automaticLocationLookupEnabled
        let looksUpGPS = lookupAllowed && !metadata.requestedGPSFields.isEmpty
        let reports = metadata.needsPlace ? try await MetadataTemplatePreparation.readReports(captures, includesGPS: looksUpGPS) : [:]
        if let prior {
            if looksUpGPS, captures.contains(where: { reports[$0.id] != prior.reports[$0.id] }) {
                throw BatchTemplateReviewError("A source location changed. Open Batch Template again to review the current locations.")
            }
            return MetadataTemplatePlaces(reports: reports, lookupAllowed: lookupAllowed, results: prior.results)
        }
        let candidates = looksUpGPS ? metadata.lookupCandidates(reports) : []
        let results = candidates.isEmpty ? nil : await resolveTemplateLocations(candidates, onlineCity: metadata.gpsFields.contains(.city))
        try Task.checkCancellation()
        if !metadata.requestedGPSFields.isEmpty, lookupAllowed != preferences.automaticLocationLookupEnabled {
            throw BatchTemplateReviewError("Location lookup settings changed. Review the template again.")
        }
        return MetadataTemplatePlaces(reports: reports, lookupAllowed: lookupAllowed, results: results)
    }
}

struct TemplateLocationWarnings: Sendable {
    private var missing: [IPTCField: Int] = [:]

    mutating func record(_ fields: Set<IPTCField>) {
        for field in fields { missing[field, default: 0] += 1 }
    }

    func message(lookupAllowed: Bool, results: IngestPlaceResults?) -> String? {
        guard !missing.isEmpty else { return nil }
        let fields = IngestLocationOverrides.fields.compactMap { field, _ in missing[field].map { "\(field.title) (\($0))" } }
        let summary = "GPS location unresolved for \(fields.joined(separator: ", ")). Existing location metadata was kept where available."
        if !lookupAllowed { return "Location lookup is off in Settings. " + summary }
        return [results?.error, results?.onlineLookupError, summary].compactMap { $0 }.joined(separator: " ")
    }
}
