import Foundation

public struct CaptureTemplateDate: Sendable {
    package let cameraClock: String?
    package let birth: Date?
    package let modified: Date?
    package let readsCompanion: Bool

    public func day(on date: Date, timeZone: TimeZone) -> String {
        cameraClock.map { String($0.prefix(10)) } ?? XMPDateCreatedSource.localDay(birth ?? modified ?? date, in: timeZone)
    }

    package init(cameraClock: String?, birth: Date?, modified: Date?, readsCompanion: Bool) {
        self.cameraClock = cameraClock
        self.birth = birth
        self.modified = modified
        self.readsCompanion = readsCompanion
    }
}

package struct CaptureTemplateContext: Codable, Equatable, Sendable {
    package struct Clock: Codable, Equatable, Sendable {
        package let captureTime: String?
        package let captureDay: String
        package let shortCaptureDay: String?
        package let birthClock: String?
        package let readsCompanion: Bool
    }

    package let filenameBase: String
    package let clock: Clock?
    package let place: CaptureTemplatePlace?
    package let gps: [IPTCField: XMPChange<IPTCValue>]
    package let preservedFields: Set<IPTCField>
    package let localeIdentifier: String

    package var readsCompanion: Bool { clock?.readsCompanion == true || place != nil }

    package func locationValue(
        for field: IPTCField, replacement: XMPChange<IPTCValue>?, replacementPlace: XMPChange<IPTCValue>?
    ) -> String? {
        guard let place, let member = field.capturePlaceMember else { return nil }
        if let replacement, replacement != .unchanged {
            if case .set(.text(let text)) = replacement { return text }
            return nil
        }
        switch replacementPlace {
        case .set(let value): return value.capturePlaceText(member) ?? place.legacy[field]
        case .clear: return nil
        case .unchanged, nil: break
        }
        if case .set(let value)? = gps[.locationCreated], let text = value.capturePlaceText(member) { return text }
        if case .set(.text(let text))? = gps[field] { return text }
        return place.value(field)
    }
}

package struct CaptureTemplatePlace: Codable, Equatable, Sendable {
    package let records: [IPTCRecord]?
    package let legacy: [IPTCField: String]
    package let isEditable: Bool

    package func value(_ field: IPTCField) -> String? {
        if let member = field.capturePlaceMember, let records, let text = IPTCValue.records(records).capturePlaceText(member) {
            return text
        }
        return legacy[field]
    }

    static func projectedFields(for authored: Set<IPTCField>, preserving preserved: Set<IPTCField>) -> Set<IPTCField> {
        guard authored.contains(where: { $0.capturePlaceMember != nil }) else { return [] }
        var fields: Set<IPTCField> = [.locationCreated]
        if authored.contains(.city) { fields.insert(.locationAttribution) }
        if authored.contains(.country) { fields.insert(.countryCode) }
        return fields.subtracting(preserved)
    }

    package static func projecting(
        _ changes: [IPTCField: XMPChange<IPTCValue>], authored: Set<IPTCField>,
        in context: CaptureTemplateContext
    ) -> [IPTCField: XMPChange<IPTCValue>] {
        let flatFields = authored.filter { $0.capturePlaceMember != nil }
        guard !flatFields.isEmpty else { return changes }

        var result = changes
        let derived = Self.projectedFields(for: flatFields, preserving: context.preservedFields)
        if derived.contains(.locationAttribution), result[.locationAttribution] == nil {
            result[.locationAttribution] = .clear
        }
        var projectedFields = flatFields
        if derived.contains(.countryCode) {
            if result[.countryCode] == nil {
                if case .set(.text(let country)) = result[.country] {
                    result[.countryCode] = countryCode(country, localeIdentifier: context.localeIdentifier)
                        .map { .set(.text($0)) } ?? .clear
                } else {
                    result[.countryCode] = .clear
                }
            }
            projectedFields.insert(.countryCode)
        }

        guard derived.contains(.locationCreated) else { return result }
        let records: [IPTCRecord]
        switch result[.locationCreated] {
        case .set(.records(let authored)): records = authored
        case .clear: records = []
        case nil, .unchanged:
            guard let place = context.place, place.isEditable else { return result }
            records = place.records ?? []
        default: return result
        }
        var projected = records.isEmpty ? [IPTCRecord()] : records
        for index in projected.indices {
            for field in projectedFields {
                guard let member = field.capturePlaceMember, let change = result[field] else { continue }
                let value = change.apply(to: projected[index].fields[member])
                if case .text(let text)? = value, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    projected[index].fields[member] = nil
                } else {
                    projected[index].fields[member] = value
                }
            }
        }
        projected.removeAll { $0.fields.isEmpty }
        if projected != records {
            result[.locationCreated] = projected.isEmpty ? .clear : .set(.records(projected))
        }
        return result
    }

    private static func countryKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static let englishCountryCodes: [String: String] = {
        let english = Locale(identifier: "en_US")
        var codes = ["united states of america": "US", "uk": "GB"]
        for region in Locale.Region.isoRegions where region.identifier.utf8.count == 2 {
            let code = region.identifier
            codes[countryKey(code)] = code
            if let name = english.localizedString(forRegionCode: code) { codes[countryKey(name)] = code }
        }
        return codes
    }()

    private static func countryCode(_ name: String, localeIdentifier: String) -> String? {
        let key = countryKey(name)
        if let code = englishCountryCodes[key] { return code }
        let locale = Locale(identifier: localeIdentifier)
        return Locale.Region.isoRegions.first { region in
            guard region.identifier.utf8.count == 2,
                  let name = locale.localizedString(forRegionCode: region.identifier) else { return false }
            return countryKey(name) == key
        }?.identifier
    }

    package init(records: [IPTCRecord]?, legacy: [IPTCField: String], isEditable: Bool) {
        self.records = records
        self.legacy = legacy
        self.isEditable = isEditable
    }
}

extension XMPPatch {
    public func projectedCapturePlaceFields(preserving fields: Set<IPTCField>) -> Set<IPTCField> {
        CaptureTemplatePlace.projectedFields(for: Set(iptc.keys), preserving: fields)
    }

    package mutating func prepareTemplateValues(
        filenameBase: String, date: CaptureTemplateDate?, on instant: Date, timeZone: TimeZone,
        locale: Locale, calendar: Calendar, place: CaptureTemplatePlace?,
        gps: [IPTCField: XMPChange<IPTCValue>], preservedFields: Set<IPTCField>
    ) {
        let clock = date.map { date in
            let day = date.day(on: instant, timeZone: timeZone)
            return CaptureTemplateContext.Clock(
                captureTime: date.cameraClock, captureDay: day,
                shortCaptureDay: templateVariableDateNeeds.shortDate ? XMPDateCreatedSource.shortCaptureDay(day, locale: locale, calendar: calendar) : nil,
                birthClock: date.birth.flatMap {
                    XMPDateCreatedSource.birthClock(seconds: Int(floor($0.timeIntervalSince1970)), nanoseconds: 0, in: timeZone)
                }, readsCompanion: date.readsCompanion
            )
        }
        captureTemplateContext = CaptureTemplateContext(filenameBase: filenameBase, clock: clock, place: place,
                                                        gps: gps, preservedFields: preservedFields, localeIdentifier: locale.identifier)
    }
}
