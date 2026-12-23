import Foundation

public struct XMPMetadata: Codable, Equatable, Sendable {
    public var rating: Int?
    public var label: String?
    public var caption: String?
    public var headline: String?
    public var keywords: [String]
    public var creator: String?
    public var credit: String?
    public var copyright: String?
    // Keep the wire text for verification without rounding it into an integer review mark.
    package var fractionalRating: String?
    private var storedIPTC: [IPTCField: IPTCValue]?

    public var hasExplicitRating: Bool { rating != nil || fractionalRating != nil }

    /// Preserves the stored precision of a fractional XMP rating.
    public var ratingText: String? { fractionalRating ?? rating.map(String.init) }

    public var iptc: [IPTCField: IPTCValue] {
        get { storedIPTC ?? [:] }
        set { storedIPTC = newValue.isEmpty ? nil : newValue }
    }

    public init(
        rating: Int? = nil,
        label: String? = nil,
        caption: String? = nil,
        headline: String? = nil,
        keywords: [String] = [],
        creator: String? = nil,
        credit: String? = nil,
        copyright: String? = nil,
        iptc: [IPTCField: IPTCValue] = [:]
    ) {
        self.rating = rating
        self.label = label
        self.caption = caption
        self.headline = headline
        self.keywords = keywords
        self.creator = creator
        self.credit = credit
        self.copyright = copyright
        self.iptc = iptc
    }
}

/// The editable editorial values of one frame, including its complete ordered byline.
public struct EditorialMetadataSnapshot: Equatable, Sendable {
    public let values: XMPMetadata
    public let creators: [String]
    package let replacement: XMPPatch

    package static let fields = IPTCField.allCases.filter { $0.group != .review }

    package init(values: XMPMetadata, creators: [String]) {
        func populated(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }
        let editorial = XMPMetadata(
            caption: populated(values.caption), headline: populated(values.headline), keywords: values.keywords,
            creator: creators.first, credit: populated(values.credit), copyright: populated(values.copyright),
            iptc: values.iptc.filter { field, value in
                guard field.group != .review else { return false }
                switch value {
                case .text(let text): return !text.isEmpty
                case .list(let entries): return !entries.isEmpty
                case .records(let records): return !records.isEmpty
                }
            }
        )
        self.values = editorial
        self.creators = creators
        replacement = XMPPatch(
            caption: .set(editorial.caption ?? ""), headline: .set(editorial.headline ?? ""),
            keywords: .replace(editorial.keywords), credit: .set(editorial.credit ?? ""),
            copyright: .set(editorial.copyright ?? ""),
            iptc: Dictionary(uniqueKeysWithValues: Self.fields.map { field in
                (field, editorial.iptc[field].map(XMPChange.set) ?? .clear)
            })
        )
    }
}

public enum XMPChange<Value: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case set(Value)
    case clear

    static func difference(from before: Value?, to after: Value?) -> Self {
        guard before != after else { return .unchanged }
        return after.map(Self.set) ?? .clear
    }

    package func apply(to value: Value?) -> Value? {
        switch self {
        case .unchanged: value
        case .set(let replacement): replacement
        case .clear: nil
        }
    }
}

extension XMPChange: Codable where Value: Codable {}

public enum XMPKeywordsChange: Codable, Equatable, Sendable {
    case unchanged
    case replace([String])
    case append([String])
    case clear
}

public enum XMPCaptionPlacement: String, Codable, Sendable {
    case prefix
    case append
}

public enum XMPTemplateVariableStyle: String, Codable, Sendable {
    case photoMechanic
    /// Adds Slug: variables and fields while retaining the imported template's date semantics.
    case photoMechanicExtended
    case frameReview

    public var expandsAllMetadataFields: Bool { self != .photoMechanic }
}

public enum XMPDateCreatedSource: Codable, Equatable, Sendable {
    case captureTime
    case fixedDay(String)
    case today

    private enum CodingKeys: String, CodingKey { case fixedDay }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        switch try? value.decode(String.self) {
        case "captureTime": self = .captureTime
        case "today": self = .today
        default:
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self = .fixedDay(try fields.decode(String.self, forKey: .fixedDay))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .captureTime:
            var value = encoder.singleValueContainer()
            try value.encode("captureTime")
        case .fixedDay(let day):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(day, forKey: .fixedDay)
        case .today:
            var value = encoder.singleValueContainer()
            try value.encode("today")
        }
    }

    public static func isValidFixedDay(_ day: String) -> Bool {
        guard let parts = day.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})/) else { return false }
        return IPTCLegacyDate.validDate(year: parts.1, month: parts.2, day: parts.3)
    }

    package static func localDay(_ instant: Date, in timeZone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash).format(instant)
    }

    package static func birthDay(seconds: Int, nanoseconds: Int, in timeZone: TimeZone) -> String? {
        guard seconds != 0 || nanoseconds != 0 else { return nil }
        return localDay(Date(timeIntervalSince1970: TimeInterval(seconds)), in: timeZone)
    }

    package static func birthClock(seconds: Int, nanoseconds: Int, in timeZone: TimeZone) -> String? {
        // Some filesystems report an unavailable creation time as (0, 0).
        guard seconds != 0 || nanoseconds != 0 else { return nil }
        let instant = Date(timeIntervalSince1970: TimeInterval(seconds))
        let text = Date.ISO8601FormatStyle(timeZone: timeZone).timeZoneSeparator(.colon).format(instant)
        guard let clock = clock(in: text) else { return nil }
        return clock.hasSuffix("Z") ? String(clock.dropLast()) + "+00:00" : clock
    }

    package static func shortCaptureDay(_ day: String?, locale: Locale = .current, calendar: Calendar = .current) -> String? {
        guard let day, isValidFixedDay(day),
              let date = try? Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.dash).parse(day)
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = .gmt
        formatter.dateStyle = .short
        return formatter.string(from: date)
    }

    package static func clock(in value: String?) -> String? {
        guard let value, case .set = IPTCLegacyDate.project(value).date, let separator = value.firstIndex(of: "T") else {
            return nil
        }
        return String(value[value.index(after: separator)...])
    }
}

extension PhotoMechanicTemplateVariables.Variable {
    package var iptcField: IPTCField? {
        switch self {
        case .city: .city
        case .country: .country
        case .event: .event
        case .sublocation: .sublocation
        case .state: .stateOrProvince
        default: nil
        }
    }

    var usesCalendarDay: Bool {
        switch self {
        case .captureDay, .captureMonth, .captureYear, .captureShortDate, .captureDate, .dateSort, .editorialDate: true
        default: false
        }
    }

    package var usesEditorialDate: Bool {
        if case .editorialDate = self { return true }
        return false
    }
}

private extension IPTCValue {
    func mappingTemplateStrings(_ transform: (String) throws -> String) rethrows -> Self {
        switch self {
        case .text(let text):
            .text(try transform(text))
        case .list(let entries):
            .list(try entries.map(transform))
        case .records(let records):
            .records(try records.map { record in
                IPTCRecord(fields: try record.fields.mapValues { try $0.mappingTemplateStrings(transform) })
            })
        }
    }
}

public enum SupplementalCategorySlot: Int, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case first = 1, second, third

    public var id: Int { rawValue }

    package static let blank = " "
}

public struct XMPPatch: Codable, Equatable, Sendable {
    public var rating: XMPChange<Int>
    public var label: XMPChange<String>
    public var caption: XMPChange<String>
    /// Applies to caption text supplied with `.set`, using the existing caption as the other part.
    public var captionPlacement: XMPCaptionPlacement?
    public var headline: XMPChange<String>
    public var keywords: XMPKeywordsChange
    public var creator: XMPChange<String>
    public var credit: XMPChange<String>
    public var copyright: XMPChange<String>
    /// Derive Date Created for each photo. A template cannot also set or clear the same field.
    public var dateCreatedSource: XMPDateCreatedSource?
    /// Interpret metadata expressions using the template's variable rules.
    public var templateVariableStyle: XMPTemplateVariableStyle?
    /// Values from the accepted operation for this capture, keyed by canonical variable name.
    public var templateVariableValues: [String: String]?
    /// Resolve location variables from the same capture place that Ingest writes.
    public var usesCaptureLocationForVariables: Bool?
    package var captureTemplateContext: CaptureTemplateContext?
    private var storedIPTC: [IPTCField: XMPChange<IPTCValue>]?
    private var storedIPTCAppends: [IPTCField: IPTCValue]?
    private var storedSupplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>]?

    public var iptc: [IPTCField: XMPChange<IPTCValue>] {
        get { storedIPTC ?? [:] }
        set {
            let changes = newValue.filter { $0.value != .unchanged }
            storedIPTC = changes.isEmpty ? nil : changes
        }
    }

    /// Add to fields without replacing the existing values. A field cannot also appear in `iptc`.
    public var iptcAppends: [IPTCField: IPTCValue] {
        get { storedIPTCAppends ?? [:] }
        set { storedIPTCAppends = newValue.isEmpty ? nil : newValue }
    }

    /// Change individual positions without replacing the complete Supplemental Categories list.
    public var supplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] {
        get { storedSupplementalCategoryEdits ?? [:] }
        set {
            let changes = newValue.filter { $0.value != .unchanged }
            storedSupplementalCategoryEdits = changes.isEmpty ? nil : changes
        }
    }

    public init(
        rating: XMPChange<Int> = .unchanged,
        label: XMPChange<String> = .unchanged,
        caption: XMPChange<String> = .unchanged,
        captionPlacement: XMPCaptionPlacement? = nil,
        headline: XMPChange<String> = .unchanged,
        keywords: XMPKeywordsChange = .unchanged,
        creator: XMPChange<String> = .unchanged,
        credit: XMPChange<String> = .unchanged,
        copyright: XMPChange<String> = .unchanged,
        iptc: [IPTCField: XMPChange<IPTCValue>] = [:],
        iptcAppends: [IPTCField: IPTCValue] = [:],
        supplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] = [:],
        dateCreatedSource: XMPDateCreatedSource? = nil, templateVariableStyle: XMPTemplateVariableStyle? = nil,
        templateVariableValues: [String: String]? = nil
    ) {
        self.rating = rating
        self.label = label
        self.caption = caption
        self.captionPlacement = captionPlacement
        self.headline = headline
        self.keywords = keywords
        self.creator = creator
        self.credit = credit
        self.copyright = copyright
        self.dateCreatedSource = dateCreatedSource
        self.templateVariableStyle = templateVariableStyle
        self.templateVariableValues = templateVariableValues
        self.iptc = iptc
        self.iptcAppends = iptcAppends
        self.supplementalCategoryEdits = supplementalCategoryEdits
    }

    /// Freeze the local calendar day for an operation while leaving the saved template dynamic.
    public func resolvingToday(on date: Date = Date(), in timeZone: TimeZone = .current) -> Self {
        guard dateCreatedSource == .today else { return self }
        var resolved = self
        resolved.dateCreatedSource = .fixedDay(XMPDateCreatedSource.localDay(date, in: timeZone))
        return resolved
    }

    public var hasTemplateVariables: Bool {
        (try? templateVariableReferences().isEmpty) == false
    }

    public static func containsTemplateVariable(_ text: String) -> Bool {
        PhotoMechanicTemplateVariables.containsFrameReviewVariable(in: text)
    }

    public static func containsTemplateVariable(_ value: IPTCValue) -> Bool {
        var found = false
        _ = value.mappingTemplateStrings { text in
            found = found || containsTemplateVariable(text)
            return text
        }
        return found
    }

    /// Canonical names the operation can provide. Photo-derived variables can fall back to the source image.
    public var referencedTemplateVariables: Set<String> {
        guard templateVariableStyle?.expandsAllMetadataFields == true,
              let references = try? templateVariableReferences() else { return [] }
        return Set(references.compactMap(\.contextName))
    }

    public var requiredTemplateVariables: Set<String> {
        guard let references = try? templateVariableReferences() else { return [] }
        return Set(references.compactMap(\.requiredContextName))
    }

    public func referencesTemplateVariable(_ name: String) -> Bool {
        guard let style = templateVariableStyle, let references = try? templateVariableReferences(),
              let variable = PhotoMechanicTemplateVariables.Variable(spelling: name[...], style: style) else { return false }
        return references.contains(variable)
    }

    public func validateTemplateVariables() throws {
        _ = try templateVariableReferences()
    }

    /// A composed native template uses {date} for the operation day. Retain imported capture dates as {shot}.
    public func convertingPhotoMechanicDateAlias() -> Self {
        guard let style = templateVariableStyle, style != .frameReview else { return self }
        var converted = self
        try? converted.mapTemplateText(style: style, version: .current) { text, _ in
            text.replacing(/\{date(?=[:}])/, with: "{shot")
        }
        converted.templateVariableStyle = .frameReview
        return converted
    }

    public var needsTemplateCaptureDate: Bool { dateCreatedSource != nil || templateVariableDateNeeds.fallbackDay }

    public var needsTemplateCapturePlace: Bool {
        iptc.keys.contains { $0.capturePlaceMember != nil } ||
        ((try? templateVariableReferences()) ?? []).contains { $0.iptcField?.capturePlaceMember != nil }
    }

    package var templateVariableDateNeeds: (fallbackDay: Bool, shortDate: Bool) {
        let references = (try? templateVariableReferences()) ?? []
        return (references.contains(where: \.usesCalendarDay), references.contains(.captureShortDate))
    }

    private static var templateTextFields: [(String, WritableKeyPath<Self, XMPChange<String>>)] {
        [("Caption", \.caption), ("Headline", \.headline), ("Copyright", \.copyright)]
    }

    package func templateVariableReferences(
        version: ImageMetadataReaderVersion = .current
    ) throws -> Set<PhotoMechanicTemplateVariables.Variable> {
        guard let style = templateVariableStyle else { return [] }
        var references = Set<PhotoMechanicTemplateVariables.Variable>()
        var copy = self
        try copy.mapTemplateText(style: style, version: version) { text, field in
            references.formUnion(try PhotoMechanicTemplateVariables.references(in: text, field: field, style: style))
            return text
        }
        return references
    }

    package mutating func expandTemplateVariables(
        _ values: [PhotoMechanicTemplateVariables.Variable: String], version: ImageMetadataReaderVersion
    ) throws {
        guard let style = templateVariableStyle else { return }
        try mapTemplateText(style: style, version: version) { text, field in
            try PhotoMechanicTemplateVariables.expand(text, values: values, field: field, style: style)
        }
        templateVariableStyle = nil
        templateVariableValues = nil
    }

    private mutating func mapTemplateText(
        style: XMPTemplateVariableStyle, version: ImageMetadataReaderVersion,
        transform: (String, String) throws -> String
    ) throws {
        let expandsAllFields = style.expandsAllMetadataFields
        if expandsAllFields, !version.expandsFrameReviewTemplateVariables {
            throw XMPStoreError.unsupportedProperty("template variables")
        }
        let textFields = expandsAllFields ? Self.templateTextFields + [
            ("Label", \.label), ("Creator", \.creator), ("Credit", \.credit)
        ] : Self.templateTextFields
        for (field, key) in textFields {
            guard case .set(let text) = self[keyPath: key] else { continue }
            self[keyPath: key] = .set(try transform(text, field))
        }
        guard expandsAllFields else {
            if version.expandsInstructionsVariables, case .set(.text(let text)) = iptc[.instructions] {
                iptc[.instructions] = .set(.text(try transform(text, IPTCField.instructions.title)))
            }
            return
        }
        switch keywords {
        case .replace(let entries): keywords = .replace(try entries.map { try transform($0, "Keywords") })
        case .append(let entries): keywords = .append(try entries.map { try transform($0, "Keywords") })
        case .unchanged, .clear: break
        }
        var replacements = iptc
        for (field, change) in replacements {
            guard case .set(let value) = change else { continue }
            replacements[field] = .set(try value.mappingTemplateStrings { try transform($0, field.title) })
        }
        iptc = replacements
        var additions = iptcAppends
        for (field, value) in additions {
            additions[field] = try value.mappingTemplateStrings { try transform($0, field.title) }
        }
        iptcAppends = additions
        supplementalCategoryEdits = try supplementalCategoryEdits.mapValues { change in
            guard case .set(let text) = change else { return change }
            return .set(try transform(text, IPTCField.supplementalCategories.title))
        }
    }

    public static func iptcChanges(from before: XMPMetadata, to after: XMPMetadata) -> [IPTCField: XMPChange<IPTCValue>] {
        let original = before.iptc
        let edited = after.iptc
        var changes: [IPTCField: XMPChange<IPTCValue>] = [:]
        for field in Set(original.keys).union(edited.keys) {
            let change = XMPChange<IPTCValue>.difference(from: original[field], to: edited[field])
            if change != .unchanged { changes[field] = change }
        }
        return changes
    }

    package init(from before: XMPMetadata, to after: XMPMetadata) {
        self.init(
            rating: .difference(from: before.rating, to: after.rating),
            label: .difference(from: before.label, to: after.label),
            caption: .difference(from: before.caption, to: after.caption),
            headline: .difference(from: before.headline, to: after.headline),
            keywords: before.keywords == after.keywords ? .unchanged : .replace(after.keywords),
            creator: .difference(from: before.creator, to: after.creator),
            credit: .difference(from: before.credit, to: after.credit),
            copyright: .difference(from: before.copyright, to: after.copyright),
            iptc: Self.iptcChanges(from: before, to: after)
        )
    }
}

public struct XMPVersion: Codable, Equatable, Sendable {
    package let digest: Data?
    package let device: Int32
    package let inode: UInt64

    public var exists: Bool { digest != nil }

    package static let missing = XMPVersion(digest: nil, device: 0, inode: 0)

    package init(digest: Data?, device: Int32, inode: UInt64) {
        self.digest = digest
        self.device = device
        self.inode = inode
    }
}

public struct XMPSnapshot: Codable, Equatable, Sendable {
    public let metadata: XMPMetadata
    public let version: XMPVersion
    public let hasExplicitKeywords: Bool
    public let hasExplicitLabel: Bool

    package init(metadata: XMPMetadata, version: XMPVersion, hasExplicitKeywords: Bool, hasExplicitLabel: Bool = false) {
        self.metadata = metadata
        self.version = version
        self.hasExplicitKeywords = hasExplicitKeywords
        self.hasExplicitLabel = hasExplicitLabel
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        metadata = try values.decode(XMPMetadata.self, forKey: .metadata)
        version = try values.decode(XMPVersion.self, forKey: .version)
        hasExplicitKeywords = try values.decode(Bool.self, forKey: .hasExplicitKeywords)
        hasExplicitLabel = try values.decodeIfPresent(Bool.self, forKey: .hasExplicitLabel) ?? (metadata.label != nil)
    }

    package var embeddingPatch: XMPPatch {
        XMPPatch(
            rating: metadata.rating.map(XMPChange.set) ?? .unchanged,
            label: hasExplicitLabel ? metadata.label.map(XMPChange.set) ?? .clear : .unchanged,
            caption: metadata.caption.map(XMPChange.set) ?? .unchanged,
            headline: metadata.headline.map(XMPChange.set) ?? .unchanged,
            keywords: hasExplicitKeywords ? .replace(metadata.keywords) : .unchanged,
            creator: metadata.creator.map(XMPChange.set) ?? .unchanged,
            credit: metadata.credit.map(XMPChange.set) ?? .unchanged,
            copyright: metadata.copyright.map(XMPChange.set) ?? .unchanged,
            iptc: metadata.iptc.mapValues(XMPChange.set)
        )
    }
}

public struct XMPReviewMetadata: Sendable {
    public let snapshot: XMPSnapshot
    public let values: XMPMetadata
    /// The portable XMP label or a review-only color from the Camera Bits numeric class.
    /// Empty suppresses a legacy local color. Nil leaves that color available.
    public let portableLabel: String?
    public let sidecarWriteError: XMPStoreError?
    public let blockedSidecarRevision: String?

    public var tagged: Bool? {
        switch values.iptc[.photoMechanicTag] {
        case .text("True"): true
        case .text("False"): false
        default: nil
        }
    }

    package init(
        snapshot: XMPSnapshot,
        values: XMPMetadata,
        portableLabel: String?,
        sidecarWriteError: XMPStoreError?,
        blockedSidecarRevision: String?
    ) {
        self.snapshot = snapshot
        self.values = values
        self.portableLabel = portableLabel
        self.sidecarWriteError = sidecarWriteError
        self.blockedSidecarRevision = blockedSidecarRevision
    }
}

public struct XMPReviewMarks: Sendable {
    public let rating: Int?
    public let label: String?
    public let tagged: Bool?

    public init(rating: Int?, label: String?, tagged: Bool? = nil) {
        self.rating = rating
        self.label = label
        self.tagged = tagged
    }
}

public enum XMPStoreError: Error, Equatable, Sendable {
    case invalidLocation
    case readOnlyVolume
    case tooLarge
    case unsupportedJPEG
    case malformedJPEG
    case ambiguousJPEGXMP
    case invalidStandardJPEGXMP
    case unsupportedNamedJPEGXMPSubject
    case ambiguousNamedJPEGXMPSubject
    case invalidNamedJPEGXMPSubject
    case unindexedJPEGTrailingData
    case protectedJPEG
    case unqualifiedJPEGLayout(String)
    case invalidExtendedJPEGXMP
    case jpegXMPRepackagingChangesMetadata
    case unsupportedHDRJPEG
    case multiPictureJPEG
    case multiPictureJPEGFixedOffsets
    case unsupportedLegacyIPTC(String)
    case legacyIPTCRoutingFieldTooLong(String, limit: Int)
    case jpegTooLarge
    case unsupportedTIFF
    case protectedTIFF
    case independentImageRequiresEmbedding
    case tiffTooLarge
    case unsupportedDNG
    case dngTooLarge
    case unsupportedARW
    case arwTooLarge
    case unsupportedCR3
    case cr3TooLarge
    case unsupportedNEF
    case nefTooLarge
    case unsupportedRAWLayout(String)
    case rawPacketDoesNotFit(String)
    case unsupportedMetadataProjection(String)
    case requiresAuthoritativeEmbedding(String)
    case sidecarOverridesEmbeddedMetadata
    case metadataSourceOverridesSave(String)
    case ineffectiveEmbeddedMetadata
    case embeddedPacketTooLarge
    case invalidPacket
    case unsupportedProperty(String)
    case missingTemplateVariable(String)
    case recursiveTemplateVariable
    case circularIngestFields([String])
    case invalidRating
    case invalidText
    case conflict
    case sourceChanged
    case recoveryCopy(URL)
    case io(String, Int32)

    public var isUnsupportedMetadataEmbedding: Bool {
        if usesMetadataSidecarFallback { return true }
        return switch self {
        case .unsupportedLegacyIPTC, .legacyIPTCRoutingFieldTooLong, .unsupportedTIFF, .protectedTIFF, .tiffTooLarge, .unsupportedDNG, .dngTooLarge,
             .unsupportedARW, .arwTooLarge, .unsupportedCR3, .cr3TooLarge, .unsupportedNEF, .nefTooLarge,
             .unsupportedMetadataProjection, .unsupportedProperty: true
        default: false
        }
    }

    public var usesJPEGSidecarFallback: Bool {
        switch self {
        case .unsupportedJPEG, .malformedJPEG, .ambiguousJPEGXMP, .invalidStandardJPEGXMP, .unsupportedNamedJPEGXMPSubject,
             .ambiguousNamedJPEGXMPSubject, .invalidNamedJPEGXMPSubject, .unindexedJPEGTrailingData,
             .protectedJPEG, .unqualifiedJPEGLayout, .invalidExtendedJPEGXMP, .jpegXMPRepackagingChangesMetadata, .unsupportedHDRJPEG,
             .multiPictureJPEG, .multiPictureJPEGFixedOffsets, .jpegTooLarge, .embeddedPacketTooLarge: true
        default: false
        }
    }

    public var usesMetadataSidecarFallback: Bool {
        switch self {
        case .unsupportedRAWLayout, .rawPacketDoesNotFit: true
        default: usesJPEGSidecarFallback
        }
    }

    public var canCacheJPEGEmbeddingRejection: Bool {
        switch self {
        case .unsupportedJPEG, .malformedJPEG, .ambiguousJPEGXMP, .invalidStandardJPEGXMP, .unsupportedNamedJPEGXMPSubject,
             .ambiguousNamedJPEGXMPSubject, .invalidNamedJPEGXMPSubject, .unindexedJPEGTrailingData,
             .unsupportedHDRJPEG, .multiPictureJPEG, .jpegTooLarge: true
        default: false
        }
    }

}

/// An edit resolved against the capture once, suitable for replay against an accepted image revision.
public struct MetadataProjectionRecipe: Codable, Equatable, Sendable {
    public let patch: XMPPatch
    public let creatorSequence: [String]?
    package let readerVersion: ImageMetadataReaderVersion
    public let fractionalRating: String?
    public let localized: [SavedLanguageProperty]?

    package init(
        patch: XMPPatch, creatorSequence: [String]?, readerVersion: ImageMetadataReaderVersion,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = []
    ) {
        self.patch = patch
        self.creatorSequence = creatorSequence
        self.readerVersion = readerVersion
        self.fractionalRating = fractionalRating
        self.localized = localized.isEmpty ? nil : localized
    }

    public var isEmpty: Bool {
        patch == XMPPatch() && creatorSequence == nil && fractionalRating == nil && localized?.isEmpty != false
    }

    /// A newer receipt may replace an older one only if it writes all of the older edit's fields.
    public func supersedes(_ earlier: Self) -> Bool {
        guard readerVersion == earlier.readerVersion,
              earlier.creatorSequence == nil || creatorSequence != nil,
              earlier.fractionalRating == nil || fractionalRating != nil || patch.rating != .unchanged,
              earlier.localized == nil || localized == earlier.localized,
              earlier.patch.rating == .unchanged || patch.rating != .unchanged,
              earlier.patch.label == .unchanged || patch.label != .unchanged,
              earlier.patch.keywords == .unchanged || patch.keywords != .unchanged,
              Set(earlier.patch.iptc.keys).isSubset(of: Set(patch.iptc.keys)) else { return false }
        for field in [\XMPPatch.caption, \.headline, \.creator, \.credit, \.copyright]
            where earlier.patch[keyPath: field] != .unchanged {
            guard patch[keyPath: field] != .unchanged else { return false }
        }
        return true
    }
}

package struct XMPPacketReplacement: Sendable {
    package let data: Data
    package let snapshot: XMPSnapshot

    package init(data: Data, snapshot: XMPSnapshot) {
        self.data = data
        self.snapshot = snapshot
    }
}
