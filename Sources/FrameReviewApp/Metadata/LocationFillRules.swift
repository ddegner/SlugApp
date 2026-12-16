import Foundation
import FrameReviewCore

/// Everything that affects which missing values GPS can supply. The values of a
/// manual override don't matter, but removing that override can expose a conflict.
struct LocationFillRules: Equatable, Sendable {
    let fields: Set<IPTCField>
    let legacy: Bool
    private let authored: Set<IPTCField>
    private let preserved: Set<IPTCField>

    init(fields: Set<IPTCField>, patch: XMPPatch, preserved: Set<IPTCField>, legacy: Bool) {
        let components: Set<IPTCField> = [.city, .stateOrProvince, .country, .countryCode]
        self.authored = components.intersection(patch.iptc.keys)
        self.preserved = components.intersection(preserved)
        self.fields = fields.subtracting(authored).subtracting(preserved)
        self.legacy = legacy
    }

    var projectedFields: Set<IPTCField> {
        guard !fields.isEmpty else { return [] }
        var output: Set<IPTCField> = legacy ? fields : [.locationCreated]
        if legacy, fields.contains(.country) { output.insert(.countryCode) }
        if fields.contains(.city) { output.insert(.locationAttribution) }
        return output
    }

    /// Both the preview and the write use this exact set of per-photo additions.
    func additions(for place: OfflinePlace, report: CaptureGPSReport) -> [IPTCField: String] {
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

    func changes(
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
