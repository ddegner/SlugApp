import Foundation

public enum PhotoMechanicTemplateError: LocalizedError, Equatable, Sendable {
    case missingFile
    case invalidSnapshot
    case missingApplyMask
    case invalidValue(String)
    case coupledKeywordReplacement
    case unsupported([String])

    public var errorDescription: String? {
        switch self {
        case .missingFile: "The XMP template could not be found."
        case .invalidSnapshot: "This file is not a Photo Mechanic metadata template snapshot."
        case .missingApplyMask: "This XMP file has no Photo Mechanic template apply mask. Choose a file saved from Metadata (IPTC) Template."
        case .invalidValue(let field): "The Photo Mechanic template has an invalid or missing value for \(field)."
        case .coupledKeywordReplacement:
            "Photo Mechanic replaces flat and hierarchical keywords together. Choose Replace or Clear for both keyword fields before exporting."
        case .unsupported(let fields): "The Photo Mechanic template cannot represent these operations in this app: \(fields.joined(separator: ", "))."
        }
    }
}

/// The Photo Mechanic stationery-pad format. Fields carried outside the apply mask are inactive.
public enum PhotoMechanicTemplate {
    public static func read(from url: URL) throws -> XMPPatch {
        guard let data = try XMPPacket.readFile(url) else { throw PhotoMechanicTemplateError.missingFile }
        return try decode(data)
    }

    public static func decode(_ data: Data) throws -> XMPPatch {
        try decode(XMPPacket(data), isSnapshot: false).patch
    }

    /// Snapshots embed a compact XMP packet, with no property for a checked, blank field.
    public static func decodeSnapshot(_ data: Data) throws -> (patch: XMPPatch, reverseGeocodesGPS: Bool) {
        let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        let records = document.rootElement()?.elements(forName: "XMPRecord") ?? []
        guard document.rootElement()?.name == "IPTCSettings", records.count == 1,
              let record = records.first?.stringValue else {
            throw PhotoMechanicTemplateError.invalidSnapshot
        }
        return try decode(XMPPacket(Data(record.utf8)), isSnapshot: true)
    }

    private static func decode(_ packet: XMPPacket, isSnapshot: Bool) throws -> (
        patch: XMPPatch, reverseGeocodesGPS: Bool
    ) {
        guard let included = try mask("FieldsToApply", in: packet) else {
            throw PhotoMechanicTemplateError.missingApplyMask
        }
        let merged = try (mask("FieldsToMerge", in: packet) ?? []).intersection(included)
        let entries = fields.filter { included.contains($0.id) }
        let supplementalEntries = supplementalCategoryFields.filter { included.contains($0.id) }
        let supportedIDs = entries.map(\.id) + supplementalEntries.map(\.id)
        let dateMode = try included.contains(dateCreatedFieldID)
            ? scalar(vendor("ApplyDateType"), in: packet).flatMap(DateMode.init(rawValue:)) : nil
        var unavailable: [String] = included.subtracting(supportedIDs).sorted().compactMap { id in
            guard id == dateCreatedFieldID else { return String(format: "0x%x", id) }
            guard dateMode != nil else { return "Date Created" }
            return merged.contains(id) ? "Append Date Created" : nil
        }
        unavailable += entries.filter { merged.contains($0.id) && !$0.field.supportsAppend }.map { "Append \($0.field.title)" }
        unavailable += supplementalEntries.filter { merged.contains($0.id) }.map {
            "Append Supplemental Category \($0.slot.rawValue)"
        }
        if try scalar(vendor("ApplyAPCustom"), in: packet).map({ $0 != "0" && $0.lowercased() != "false" }) == true {
            unavailable.append("AP custom fields")
        }
        var reverseGeocodesGPS = false
        if entries.contains(where: { $0.field.isGeocodable }) {
            let geocoding = try packet.templateValues(vendor("ApplyReverseGeocoding"), array: "Bag") ?? []
            if !geocoding.isEmpty {
                reverseGeocodesGPS = isSnapshot && Set(geocoding) == ["0x0", "0x1", "0x2", "0x3"]
                    && geocodableSnapshotFieldIDs.isSubset(of: included)
                if !reverseGeocodesGPS { unavailable.append("Reverse Geocoding") }
            }
        }
        guard unavailable.isEmpty else { throw PhotoMechanicTemplateError.unsupported(unavailable) }

        let dateSource: XMPDateCreatedSource?
        switch dateMode {
        case .captureTime: dateSource = .captureTime
        case .today: dateSource = .today
        case .fixedDay:
            guard let day = try scalar(dateCreated, in: packet), XMPDateCreatedSource.isValidFixedDay(day) else {
                throw PhotoMechanicTemplateError.invalidValue(IPTCField.dateCreated.title)
            }
            dateSource = .fixedDay(day)
        case nil: dateSource = nil
        }
        var patch = XMPPatch(dateCreatedSource: dateSource)
        if let last = supplementalEntries.last {
            let stored = try packet.templateValues(supplementalCategories, array: "Bag", requiresArray: true)
            let categories = stored ?? (isSnapshot ? Array(repeating: "", count: last.slot.rawValue) : [])
            guard categories.count >= last.slot.rawValue else {
                throw PhotoMechanicTemplateError.invalidValue("Supplemental Category \(last.slot.rawValue)")
            }
            for entry in supplementalEntries {
                let value = categories[entry.slot.rawValue - 1]
                patch.supplementalCategoryEdits[entry.slot] = try supplementalCategoryChange(value)
            }
        }
        for mark in ReviewMark.allCases {
            guard try isEnabled(mark.rawValue + "Apply", in: packet) else { continue }
            guard let evaluation = try scalar(vendor(mark.rawValue + "Eval"), in: packet),
                  let value = Int(evaluation), mark.range.contains(value) else {
                throw PhotoMechanicTemplateError.invalidValue(mark.rawValue)
            }
            mark.set(value, in: &patch)
        }
        for entry in entries {
            let field = entry.field
            if case .iptc(let iptc) = field {
                let (value, usesVariables) = try readIPTC(iptc, in: packet, permitsOmittedValue: isSnapshot)
                if usesVariables { patch.templateVariableStyle = .photoMechanic }
                if merged.contains(entry.id) {
                    if !isEmpty(value) { patch.iptcAppends[iptc] = value }
                } else {
                    patch.iptc[iptc] = isEmpty(value) ? .clear : .set(value)
                }
                continue
            }
            let values = try readValues(field, in: packet, permitsOmittedValue: isSnapshot)
            if try validate(values, for: field, allowingVariables: true) {
                patch.templateVariableStyle = .photoMechanic
            }
            if field == .keywords {
                let hierarchy = try packet.templateValues(hierarchicalKeywords, array: "Bag") ?? []
                let keywords = try KeywordTemplate(flat: values, hierarchical: hierarchy, appends: merged.contains(entry.id))
                keywords.set(in: &patch)
            } else {
                let value = values.first ?? ""
                if field == .caption {
                    let placement = try captionPlacement(in: packet)
                    if let placement {
                        if value.isEmpty { continue }
                        patch.captionPlacement = placement
                    }
                }
                field.set(value.isEmpty ? .clear : .set(value), in: &patch)
            }
        }
        return (patch, reverseGeocodesGPS)
    }

    public static func encode(_ patch: XMPPatch) throws -> Data {
        var unavailable: [String] = []
        unavailable += patch.requiredTemplateVariables.sorted().map { "\(AppMetadata.displayName) variable {\($0)}" }
        if patch.label != .unchanged { unavailable.append("XMP Label") }
        let supported = Set(fields.map(\.field))
        let replaceFields = Set(patch.iptc.keys).subtracting([.photoMechanicColorClass, .photoMechanicTag, .hierarchicalKeywords])
        unavailable += replaceFields.filter { !supported.contains(.iptc($0)) }.map(\.title).sorted()
        unavailable += patch.iptcAppends.keys.filter { $0 != .hierarchicalKeywords }.filter {
            !supported.contains(.iptc($0)) || !Field.iptc($0).supportsAppend || patch.iptc[$0] != nil
        }.map { "Append \($0.title)" }.sorted()
        if patch.captionPlacement != nil {
            if case .set(let caption) = patch.caption, !caption.isEmpty {
                // Placement only has a meaning for a nonempty caption addition.
            } else {
                unavailable.append("Caption placement without caption text")
            }
        }
        guard unavailable.isEmpty else { throw PhotoMechanicTemplateError.unsupported(unavailable) }

        let packet = try XMPPacket(nil)
        var expected = XMPPatch()
        var included = ["0x00"]
        var merged = ["0x00"]
        let dateMode: DateMode
        let carriedDay: String?
        switch patch.dateCreatedSource {
        case .fixedDay(let day):
            dateMode = .fixedDay
            carriedDay = day
        case .today:
            dateMode = .today
            carriedDay = XMPDateCreatedSource.localDay(Date(), in: .current)
        case nil, .captureTime:
            dateMode = .captureTime
            carriedDay = nil
        }
        if let carriedDay {
            guard XMPDateCreatedSource.isValidFixedDay(carriedDay) else {
                throw PhotoMechanicTemplateError.invalidValue(IPTCField.dateCreated.title)
            }
            packet.setTemplateValues(dateCreated, values: [carriedDay])
            packet.setTemplateValues(createDate, values: [carriedDay])
        }
        if let dateSource = patch.dateCreatedSource {
            expected.dateCreatedSource = dateSource
            included.append(String(format: "0x%x", dateCreatedFieldID))
        }
        let keywords = try KeywordTemplate.project(patch)
        for entry in fields {
            let field = entry.field
            if field == .keywords {
                guard let keywords else { continue }
                keywords.set(in: &expected)
                packet.setTemplateValues(.keywords, values: keywords.flat.isEmpty ? [""] : keywords.flat, array: "Bag")
                packet.setTemplateValues(hierarchicalKeywords,
                                         values: keywords.hierarchical.isEmpty ? [""] : keywords.hierarchical, array: "Bag")
                if keywords.appends { merged.append(entry.wireID) }
                included.append(entry.wireID)
                continue
            }
            if case .iptc(let iptc) = field {
                if let addition = patch.iptcAppends[iptc] {
                    let value = addition.removingBlankTemplateEntries()
                    guard !isEmpty(value) else { continue }
                    try writeIPTC(value, for: iptc, in: packet)
                    expected.iptcAppends[iptc] = value
                    merged.append(entry.wireID)
                } else if let change = patch.iptc[iptc] {
                    let value: IPTCValue
                    switch change {
                    case .unchanged: continue
                    case .set(let replacement): value = replacement.removingBlankTemplateEntries()
                    case .clear: value = emptyValue(for: iptc)
                    }
                    if try writeIPTC(value, for: iptc, in: packet,
                                     allowingVariables: patch.templateVariableStyle != nil) {
                        expected.templateVariableStyle = .photoMechanic
                    }
                    expected.iptc[iptc] = isEmpty(value) ? .clear : .set(value)
                } else {
                    continue
                }
                included.append(entry.wireID)
                continue
            }
            guard let change = field.change(in: patch) else { continue }
            let value: String
            switch change {
            case .unchanged: continue
            case .set(let text): value = text
            case .clear: value = ""
            }
            if field == .caption, let placement = patch.captionPlacement {
                expected.captionPlacement = placement
            }
            field.set(value.isEmpty ? .clear : .set(value), in: &expected)
            if try validate([value], for: field, allowingVariables: patch.templateVariableStyle != nil) {
                expected.templateVariableStyle = .photoMechanic
            }
            packet.setTemplateValues(field.property, values: [value], array: field.array)
            included.append(entry.wireID)
        }
        var categories: [String] = []
        for entry in supplementalCategoryFields {
            let change = patch.supplementalCategoryEdits[entry.slot] ?? .unchanged
            let text: String
            switch change {
            case .unchanged: continue
            case .clear: text = ""
            case .set(let value):
                guard case .set = try supplementalCategoryChange(value) else {
                    throw PhotoMechanicTemplateError.invalidValue("Supplemental Category \(entry.slot.rawValue)")
                }
                text = value
            }
            // Photo Mechanic leaves a space for unchecked positions before the last checked slot.
            categories.append(contentsOf: repeatElement(" ", count: entry.slot.rawValue - categories.count - 1))
            categories.append(text)
            expected.supplementalCategoryEdits[entry.slot] = change
            included.append(String(format: "0x%x", entry.id))
        }
        if !categories.isEmpty {
            packet.setTemplateValues(supplementalCategories, values: categories, array: "Bag")
        }
        let style = switch expected.captionPlacement {
        case .prefix: "0"
        case nil: "1"
        case .append: "2"
        }
        packet.setTemplateValues(vendor("CaptionMergeStyle"), values: [style])
        packet.setTemplateValues(vendor("ApplyDateType"), values: [dateMode.rawValue])
        for mark in ReviewMark.allCases {
            let value = try mark.value(in: patch)
            packet.setTemplateValues(vendor(mark.rawValue + "Apply"), values: [value == nil ? "False" : "True"])
            packet.setTemplateValues(vendor(mark.rawValue + "Eval"), values: [String(value ?? 0)])
            if let value { mark.set(value, in: &expected) }
        }
        packet.setTemplateValues(vendor("FieldsToApply"), values: included, array: "Bag")
        packet.setTemplateValues(vendor("FieldsToMerge"), values: merged, array: "Bag")
        guard let root = packet.document.rootElement() else { throw XMPStoreError.invalidPacket }
        let output = Data(root.xmlString(options: [.nodePrettyPrint]).utf8)
        guard try decode(output) == expected else { throw XMPStoreError.invalidPacket }
        return output
    }

    private struct Entry {
        let id: UInt16
        let field: Field
        var wireID: String { String(format: "0x%x", id) }

        init(_ id: UInt16, _ field: Field) {
            self.id = id
            self.field = field
        }
    }

    private static let dateCreatedFieldID: UInt16 = 0x237
    private static let geocodableSnapshotFieldIDs: Set<UInt16> = [0x25a, 0x25f, 0x264, 0x265]
    private enum DateMode: String {
        case fixedDay = "0"
        case today = "1"
        case captureTime = "2"
    }

    private static let dateCreated = XMPProperty(IPTCField.dateCreated.descriptor.property)
    private static let createDate = XMPProperty(prefix: "xmp", namespace: XMPProperty.xmp, name: "CreateDate")
    private static let supplementalCategories = XMPProperty(IPTCField.supplementalCategories.descriptor.property)
    private static let supplementalCategoryFields: [(id: UInt16, slot: SupplementalCategorySlot)] = [
        (0x1214, .first), (0x2214, .second), (0x3214, .third)
    ]

    private static func supplementalCategoryChange(_ value: String) throws -> XMPChange<String> {
        try validate([value], for: .iptc(.supplementalCategories))
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .clear : .set(value)
    }

    private static let fields: [Entry] = [
        .init(0x205, .iptc(.objectTitle)),
        .init(0x207, .iptc(.editStatus)),
        .init(0x20a, .iptc(.urgency)),
        .init(0x20f, .iptc(.category)),
        .init(0x219, .keywords),
        .init(0x228, .iptc(.instructions)),
        .init(0x250, .creator),
        .init(0x255, .iptc(.creatorJobTitle)),
        .init(0x25a, .iptc(.city)),
        .init(0x25c, .iptc(.sublocation)),
        .init(0x25f, .iptc(.stateOrProvince)),
        .init(0x264, .iptc(.countryCode)),
        .init(0x265, .iptc(.country)),
        .init(0x267, .iptc(.jobIdentifier)),
        .init(0x269, .headline),
        .init(0x26e, .credit),
        .init(0x273, .iptc(.source)),
        .init(0x274, .copyright),
        .init(0x278, .caption),
        .init(0x27a, .iptc(.captionWriter)),
        .init(0x8002, .iptc(.subjectCodes)),
        .init(0x8003, .iptc(.intellectualGenre)),
        .init(0x8004, .iptc(.rightsUsageTerms)),
        .init(0x8005, .iptc(.contactAddress)),
        .init(0x8006, .iptc(.contactCity)),
        .init(0x8007, .iptc(.contactStateOrProvince)),
        .init(0x8008, .iptc(.contactPostalCode)),
        .init(0x8009, .iptc(.contactCountry)),
        .init(0x800a, .iptc(.contactEmail)),
        .init(0x800b, .iptc(.contactPhone)),
        .init(0x800c, .iptc(.contactWebsite)),
        .init(0x800d, .iptc(.copyrightURL)),
        .init(0x800e, .iptc(.personsShown)),
        .init(0x800f, .iptc(.locationCreated)),
        .init(0x8010, .iptc(.locationsShown)),
        .init(0x8011, .iptc(.featuredOrganizationNames)),
        .init(0x8012, .iptc(.featuredOrganizationCodes)),
        .init(0x8013, .iptc(.event)),
        .init(0x8019, .iptc(.imageCreators)),
        .init(0x801a, .iptc(.copyrightOwners)),
        .init(0x801b, .iptc(.licensors)),
        .init(0x8024, .iptc(.artworkOrObjects)),
        .init(0x802c, .iptc(.callForImage)),
        .init(0x802f, .iptc(.creatorIdentity)),
        .init(0x8031, .iptc(.altText)),
        .init(0x8032, .iptc(.extendedDescription)),
        .init(0x8033, .iptc(.dataMining))
    ]

    private static let hierarchicalKeywords = XMPProperty(
        prefix: "lr", namespace: "http://ns.adobe.com/lightroom/1.0/", name: "hierarchicalSubject"
    )

    private struct KeywordTemplate {
        let flat: [String]
        let hierarchical: [String]
        let appends: Bool

        init(flat: [String], hierarchical: [String], appends: Bool) throws {
            try validate(flat, for: .keywords)
            try validate(hierarchical, for: .iptc(.hierarchicalKeywords))
            self.flat = flat.filter { !$0.isEmpty }
            self.hierarchical = hierarchical.filter { !$0.isEmpty }
            self.appends = appends
        }

        static func project(_ patch: XMPPatch) throws -> Self? {
            let replace = patch.iptc[.hierarchicalKeywords] ?? .unchanged
            let append = patch.iptcAppends[.hierarchicalKeywords]
            let later: [String]
            switch append {
            case nil: later = []
            case .list(let values): later = values
            default: throw PhotoMechanicTemplateError.invalidValue(IPTCField.hierarchicalKeywords.title)
            }
            let flat: [String]
            switch patch.keywords {
            case .unchanged: flat = []
            case .append(let values): flat = values
            case .replace(let values): flat = values
            case .clear: flat = []
            }
            switch patch.keywords {
            case .unchanged, .append:
                guard replace == .unchanged else { throw PhotoMechanicTemplateError.coupledKeywordReplacement }
                guard !flat.isEmpty || !later.isEmpty else { return nil }
                return try Self(flat: flat, hierarchical: later, appends: true)
            case .replace, .clear:
                guard append == nil else { throw PhotoMechanicTemplateError.coupledKeywordReplacement }
                switch replace {
                case .set(.list(let hierarchical)):
                    return try Self(flat: flat, hierarchical: hierarchical, appends: false)
                case .clear: return try Self(flat: flat, hierarchical: [], appends: false)
                case .unchanged: throw PhotoMechanicTemplateError.coupledKeywordReplacement
                default: throw PhotoMechanicTemplateError.invalidValue(IPTCField.hierarchicalKeywords.title)
                }
            }
        }

        func set(in patch: inout XMPPatch) {
            if appends {
                if !flat.isEmpty { patch.keywords = .append(flat) }
                if !hierarchical.isEmpty { patch.iptcAppends[.hierarchicalKeywords] = .list(hierarchical) }
            } else {
                patch.keywords = flat.isEmpty ? .clear : .replace(flat)
                // A blank or omitted hierarchy in a native replacement clears existing paths.
                patch.iptc[.hierarchicalKeywords] = hierarchical.isEmpty ? .clear : .set(.list(hierarchical))
            }
        }
    }

    private static func vendor(_ name: String) -> XMPProperty {
        XMPProperty(prefix: "photomechanic", namespace: "http://ns.camerabits.com/photomechanic/1.0/", name: name)
    }

    private static func mask(_ name: String, in packet: XMPPacket) throws -> Set<UInt16>? {
        guard let entries = try packet.templateValues(vendor(name), array: "Bag", requiresArray: true) else { return nil }
        var ids: Set<UInt16> = []
        for entry in entries {
            let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.lowercased().hasPrefix("0x"), let id = UInt16(value.dropFirst(2), radix: 16) else {
                throw PhotoMechanicTemplateError.invalidValue(name)
            }
            if id != 0 { ids.insert(id) }
        }
        return ids
    }

    private static func scalar(_ key: XMPProperty, in packet: XMPPacket) throws -> String? {
        try packet.templateValues(key)?.first
    }

    private static func isEnabled(_ name: String, in packet: XMPPacket) throws -> Bool {
        switch try scalar(vendor(name), in: packet)?.lowercased() {
        case nil, "false", "0": false
        case "true", "1": true
        default: throw PhotoMechanicTemplateError.invalidValue(name)
        }
    }

    private static func captionPlacement(in packet: XMPPacket) throws -> XMPCaptionPlacement? {
        switch try scalar(vendor("CaptionMergeStyle"), in: packet) {
        case "0": .prefix
        case "1": nil
        case "2": .append
        default: throw PhotoMechanicTemplateError.invalidValue("CaptionMergeStyle")
        }
    }

    private static func readValues(_ field: Field, in packet: XMPPacket, permitsOmittedValue: Bool) throws -> [String] {
        guard let values = try packet.templateValues(field.property, array: field.array) else {
            if permitsOmittedValue { return [] }
            throw PhotoMechanicTemplateError.invalidValue(field.title)
        }
        return values
    }

    private static func readIPTC(_ field: IPTCField, in packet: XMPPacket, permitsOmittedValue: Bool) throws -> (
        IPTCValue, usesVariables: Bool
    ) {
        let value: IPTCValue
        switch field.kind {
        case .orderedRecords, .unorderedRecords:
            guard let records = try packet.templateRecords(field) else {
                if permitsOmittedValue { return (emptyValue(for: field), false) }
                throw PhotoMechanicTemplateError.invalidValue(field.title)
            }
            value = IPTCValue.records(records).removingBlankTemplateEntries()
        default:
            guard let values = try packet.templateFieldValues(field, array: Field.iptc(field).array) else {
                if permitsOmittedValue { return (emptyValue(for: field), false) }
                throw PhotoMechanicTemplateError.invalidValue(field.title)
            }
            switch field.kind {
            case .orderedList, .unorderedList:
                let words = values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !words.isEmpty, words.count != values.count { throw PhotoMechanicTemplateError.invalidValue(field.title) }
                value = .list(words)
            default:
                value = .text(values.first ?? "")
            }
        }
        return (value, try validateIPTC(value, for: field, allowingVariables: true))
    }

    @discardableResult
    private static func writeIPTC(
        _ value: IPTCValue, for field: IPTCField, in packet: XMPPacket, allowingVariables: Bool = false
    ) throws -> Bool {
        if field == .dataMining, isEmpty(value) {
            throw PhotoMechanicTemplateError.unsupported(["Data Mining removal"])
        }
        let usesVariables = try validateIPTC(value, for: field, allowingVariables: allowingVariables)
        let entry = Field.iptc(field)
        switch (field.kind, value) {
        case (.orderedRecords, .records(let records)), (.unorderedRecords, .records(let records)):
            try packet.setTemplateRecords(field, records: records)
        case (.orderedList, .list(let members)), (.unorderedList, .list(let members)):
            packet.setTemplateValues(entry.property, values: members.isEmpty ? [""] : members, array: entry.array)
        case (.resource, .text(let text)) where field == .dataMining:
            try packet.setTemplateLiteralAttribute(entry.property, value: text)
        case (.resource, .text(let text)):
            // Photo Mechanic stores Copyright URL as a literal, including bare host names.
            packet.setTemplateValues(entry.property, values: [text])
        case (.text, .text(let text)), (.multilineText, .text(let text)),
             (.localizedText, .text(let text)), (.integer, .text(let text)):
            if field.descriptor.parent != nil {
                try packet.setTemplateContactValue(text, field: field)
            } else {
                packet.setTemplateValues(entry.property, values: [text], array: entry.array)
            }
        default:
            throw PhotoMechanicTemplateError.invalidValue(field.title)
        }
        return usesVariables
    }

    private static func validateIPTC(_ value: IPTCValue, for field: IPTCField, allowingVariables: Bool) throws -> Bool {
        let entry = Field.iptc(field)
        if field == .dataMining, case .text(let text) = value,
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PhotoMechanicTemplateError.invalidValue(field.title)
        }
        switch value {
        case .text(let text):
            return try validate([text], for: entry, allowingVariables: allowingVariables)
        case .list(let members): try validate(members, for: entry)
        case .records(let records):
            for record in records {
                let literals = record.fields.values.flatMap { member -> [String] in
                    switch member {
                    case .text(let text): [text]
                    case .list(let values): values
                    case .records: []
                    }
                }
                try validate(literals, for: entry)
            }
        }
        return false
    }

    private static func emptyValue(for field: IPTCField) -> IPTCValue {
        switch field.kind {
        case .orderedList, .unorderedList: .list([])
        case .orderedRecords, .unorderedRecords: .records([])
        default: .text("")
        }
    }

    private static func isEmpty(_ value: IPTCValue) -> Bool {
        switch value {
        case .text(let text): text.isEmpty
        case .list(let list): list.isEmpty
        case .records(let records): records.isEmpty
        }
    }

    @discardableResult
    private static func validate(
        _ values: [String], for field: Field, allowingVariables: Bool = false
    ) throws -> Bool {
        if field == .creator, values.count > 1 {
            throw PhotoMechanicTemplateError.unsupported(["Multiple Creators"])
        }
        if field == .keywords || field == .iptc(.hierarchicalKeywords) {
            let words = values.filter { !$0.isEmpty }
            if Set(words).count != words.count || (!words.isEmpty && words.count != values.count) {
                throw PhotoMechanicTemplateError.invalidValue(field.title)
            }
        }
        var usesVariables = false
        for value in values {
            guard value.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) else { throw XMPStoreError.invalidText }
            if allowingVariables && field.supportsVariables {
                if try !PhotoMechanicTemplateVariables.references(in: value, field: field.title).isEmpty {
                    usesVariables = true
                }
            } else if PhotoMechanicTemplateVariables.containsSyntax(in: value) {
                throw PhotoMechanicTemplateVariables.unsupported(field.title)
            }
            if case .iptc(let iptc) = field, iptc.kind == .integer, !value.isEmpty, Int(value) == nil {
                throw PhotoMechanicTemplateError.invalidValue(field.title)
            }
        }
        return usesVariables
    }

    private enum Field: Hashable, Sendable {
        case caption, headline, keywords, creator, credit, copyright
        case iptc(IPTCField)

        var property: XMPProperty {
            switch self {
            case .caption: .caption
            case .headline: .headline
            case .keywords: .keywords
            case .creator: .creator
            case .credit: .credit
            case .copyright: .copyright
            case .iptc(let field): XMPProperty(field.descriptor.property)
            }
        }

        var title: String {
            if case .iptc(let field) = self { return field.title }
            return String(describing: self).capitalized
        }

        var array: String? {
            switch self {
            case .caption, .copyright: "Alt"
            case .keywords: "Bag"
            case .creator: "Seq"
            case .iptc(let field) where field.kind == .localizedText: "Alt"
            case .iptc(let field) where field.kind == .unorderedList: "Bag"
            case .iptc(let field) where field.kind == .orderedList: "Seq"
            default: nil
            }
        }

        var supportsAppend: Bool {
            switch self {
            case .keywords: true
            case .iptc(let field): field.supportsTemplateAppend
            default: false
            }
        }

        var supportsVariables: Bool {
            switch self {
            case .caption, .headline, .copyright, .iptc(.instructions): true
            default: false
            }
        }

        var isGeocodable: Bool {
            switch self {
            case .iptc(.city), .iptc(.sublocation), .iptc(.stateOrProvince), .iptc(.country), .iptc(.countryCode),
                 .iptc(.locationCreated), .iptc(.locationsShown): true
            default: false
            }
        }

        func change(in patch: XMPPatch) -> XMPChange<String>? {
            switch self {
            case .caption: patch.caption
            case .headline: patch.headline
            case .creator: patch.creator
            case .credit: patch.credit
            case .copyright: patch.copyright
            case .keywords, .iptc: nil
            }
        }

        func set(_ change: XMPChange<String>, in patch: inout XMPPatch) {
            switch self {
            case .caption: patch.caption = change
            case .headline: patch.headline = change
            case .creator: patch.creator = change
            case .credit: patch.credit = change
            case .copyright: patch.copyright = change
            case .keywords, .iptc: break
            }
        }
    }

    private enum ReviewMark: String, CaseIterable {
        case rating = "Rating"
        case colorClass = "ColorClass"
        case tag = "Tag"

        var range: ClosedRange<Int> {
            switch self {
            case .rating: 0...5
            case .colorClass: 0...8
            case .tag: 0...1
            }
        }

        func value(in patch: XMPPatch) throws -> Int? {
            let value: Int?
            switch self {
            case .rating:
                switch patch.rating {
                case .unchanged: return nil
                case .clear: throw PhotoMechanicTemplateError.unsupported(["Rating removal"])
                case .set(let rating): value = rating
                }
            case .colorClass, .tag:
                let field: IPTCField = self == .colorClass ? .photoMechanicColorClass : .photoMechanicTag
                guard let change = patch.iptc[field], change != .unchanged else { return nil }
                guard case .set(.text(let text)) = change, !text.isEmpty else {
                    throw PhotoMechanicTemplateError.unsupported(["\(field.title) removal"])
                }
                if self == .tag {
                    switch text.lowercased() {
                    case "true": value = 1
                    case "false": value = 0
                    default: value = nil
                    }
                } else {
                    value = Int(text)
                }
            }
            guard let value, range.contains(value) else { throw PhotoMechanicTemplateError.invalidValue(rawValue) }
            return value
        }

        func set(_ value: Int, in patch: inout XMPPatch) {
            switch self {
            case .rating: patch.rating = .set(value)
            case .colorClass: patch.iptc[.photoMechanicColorClass] = .set(.text(String(value)))
            case .tag: patch.iptc[.photoMechanicTag] = .set(.text(value == 0 ? "False" : "True"))
            }
        }
    }
}
