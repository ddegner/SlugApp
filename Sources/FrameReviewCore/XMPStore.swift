import CryptoKit
import Darwin
import Dispatch
import Foundation
import ImageIO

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
    fileprivate var fractionalRating: String?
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
    fileprivate let replacement: XMPPatch

    fileprivate static let fields = IPTCField.allCases.filter { $0.group != .review }

    fileprivate init(values: XMPMetadata, creators: [String]) {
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

    fileprivate static func difference(from before: Value?, to after: Value?) -> Self {
        guard before != after else { return .unchanged }
        return after.map(Self.set) ?? .clear
    }

    func apply(to value: Value?) -> Value? {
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
    /// Adds Frame Review variables and fields while retaining Photo Mechanic's date meaning.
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

    static func localDay(_ instant: Date, in timeZone: TimeZone) -> String {
        Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().dateSeparator(.dash).format(instant)
    }

    static func birthDay(seconds: Int, nanoseconds: Int, in timeZone: TimeZone) -> String? {
        guard seconds != 0 || nanoseconds != 0 else { return nil }
        return localDay(Date(timeIntervalSince1970: TimeInterval(seconds)), in: timeZone)
    }

    static func birthClock(seconds: Int, nanoseconds: Int, in timeZone: TimeZone) -> String? {
        // Some filesystems report an unavailable creation time as (0, 0).
        guard seconds != 0 || nanoseconds != 0 else { return nil }
        let instant = Date(timeIntervalSince1970: TimeInterval(seconds))
        let text = Date.ISO8601FormatStyle(timeZone: timeZone).timeZoneSeparator(.colon).format(instant)
        guard let clock = clock(in: text) else { return nil }
        return clock.hasSuffix("Z") ? String(clock.dropLast()) + "+00:00" : clock
    }

    static func shortCaptureDay(_ day: String?, locale: Locale = .current, calendar: Calendar = .current) -> String? {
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

    fileprivate static func clock(in value: String?) -> String? {
        guard let value, case .set = IPTCLegacyDate.project(value).date, let separator = value.firstIndex(of: "T") else {
            return nil
        }
        return String(value[value.index(after: separator)...])
    }
}

private extension PhotoMechanicTemplateVariables.Variable {
    var iptcField: IPTCField? {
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

    var usesEditorialDate: Bool {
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

    static let blank = " "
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
    var captureTemplateContext: CaptureTemplateContext?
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

    var templateVariableDateNeeds: (fallbackDay: Bool, shortDate: Bool) {
        let references = (try? templateVariableReferences()) ?? []
        return (references.contains(where: \.usesCalendarDay), references.contains(.captureShortDate))
    }

    private static var templateTextFields: [(String, WritableKeyPath<Self, XMPChange<String>>)] {
        [("Caption", \.caption), ("Headline", \.headline), ("Copyright", \.copyright)]
    }

    fileprivate func templateVariableReferences(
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

    fileprivate mutating func expandTemplateVariables(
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
            throw XMPStoreError.unsupportedProperty("\(AppMetadata.displayName) template variables")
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

    fileprivate init(from before: XMPMetadata, to after: XMPMetadata) {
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
    fileprivate let digest: Data?
    fileprivate let device: dev_t
    fileprivate let inode: ino_t

    public var exists: Bool { digest != nil }

    fileprivate static let missing = XMPVersion(digest: nil, device: 0, inode: 0)
}

public struct XMPSnapshot: Codable, Equatable, Sendable {
    public let metadata: XMPMetadata
    public let version: XMPVersion
    public let hasExplicitKeywords: Bool
    public let hasExplicitLabel: Bool

    fileprivate init(metadata: XMPMetadata, version: XMPVersion, hasExplicitKeywords: Bool, hasExplicitLabel: Bool = false) {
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

    fileprivate var embeddingPatch: XMPPatch {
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
    /// The portable XMP label or a review-only color from Photo Mechanic's numeric class.
    /// Empty suppresses a legacy local color. Nil leaves that color available.
    public let portableLabel: String?
    public let sidecarWriteError: XMPStoreError?
    public let blockedSidecarRevision: String?
}

public enum XMPStoreError: LocalizedError, Equatable, Sendable {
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
        case .unsupportedLegacyIPTC, .legacyIPTCRoutingFieldTooLong, .unsupportedDNG, .dngTooLarge,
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

    public var errorDescription: String? {
        switch self {
        case .invalidLocation:
            "Choose a regular metadata file in an accessible folder."
        case .readOnlyVolume:
            "\(AppMetadata.displayName) saves metadata on writable local APFS volumes."
        case .tooLarge:
            "This XMP packet exceeds the 16 MiB limit."
        case .unsupportedJPEG:
            "This JPEG layout cannot be edited safely. Save its metadata in an XMP sidecar."
        case .malformedJPEG:
            "This JPEG contains truncated or invalid image data."
        case .ambiguousJPEGXMP:
            "This JPEG has multiple standard XMP packets or a standard packet outside its primary image header."
        case .invalidStandardJPEGXMP:
            "This JPEG’s embedded standard XMP packet is unreadable."
        case .unsupportedNamedJPEGXMPSubject:
            "This JPEG’s embedded XMP identifies the image with a named RDF subject. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .ambiguousNamedJPEGXMPSubject:
            "This JPEG’s named XMP does not identify a single RDF image subject. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .invalidNamedJPEGXMPSubject:
            "This JPEG’s named XMP subject is outside the supported UUID format. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .unindexedJPEGTrailingData:
            "This JPEG contains unindexed data after the primary image."
        case .protectedJPEG:
            "This JPEG contains or refers to protected metadata that can bind to the original image."
        case .unqualifiedJPEGLayout(let layout):
            "JPEG metadata embedding for \(layout) is awaiting release qualification."
        case .invalidExtendedJPEGXMP:
            "\(AppMetadata.displayName) could not validate the JPEG’s standard and extended XMP packets."
        case .jpegXMPRepackagingChangesMetadata:
            "Repackaging this JPEG’s XMP would change unrelated metadata."
        case .unsupportedHDRJPEG:
            "\(AppMetadata.displayName) could not qualify this JPEG’s HDR gain map for metadata embedding."
        case .multiPictureJPEG:
            "This JPEG contains a Multi-Picture Format (MPF) index. \(AppMetadata.displayName) cannot safely update that index."
        case .multiPictureJPEGFixedOffsets:
            "This JPEG contains a Multi-Picture Format (MPF) index. The edit could not fit in place while preserving the camera data’s offsets."
        case .unsupportedLegacyIPTC(let field):
            "Legacy IPTC for \(field) cannot store the new value safely. Keep the saved XMP sidecar."
        case .legacyIPTCRoutingFieldTooLong(let field, let limit):
            "\(field) exceeds the \(limit)-byte UTF-8 limit for legacy IPTC. XMP can keep the full value."
        case .jpegTooLarge:
            "This JPEG exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedDNG:
            "This DNG layout cannot be edited safely. Save its metadata in an XMP sidecar."
        case .dngTooLarge:
            "This DNG exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedARW:
            "\(AppMetadata.displayName) cannot safely embed metadata in this Sony RAW layout. Keep its XMP sidecar."
        case .arwTooLarge:
            "This ARW exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedCR3:
            "This CR3 is outside the supported Canon EOS R and EOS R6 Mark III layouts. Keep its XMP sidecar."
        case .cr3TooLarge:
            "The CR3 exceeds the 128 MiB file limit or the new XMP exceeds the camera’s 64 KiB packet capacity."
        case .unsupportedNEF:
            "\(AppMetadata.displayName) couldn’t verify a writable XMP slot in this Nikon NEF. Keep its XMP sidecar."
        case .nefTooLarge:
            "The Nikon NEF exceeds the 128 MiB file limit or the new XMP exceeds the camera’s packet capacity."
        case .unsupportedRAWLayout(let detail), .rawPacketDoesNotFit(let detail):
            detail
        case .unsupportedMetadataProjection(let fileExtension):
            "\(AppMetadata.displayName) uses an XMP sidecar for \(fileExtension.uppercased()) files."
        case .requiresAuthoritativeEmbedding(let fileExtension):
            "Enable embedding for the primary \(fileExtension.uppercased()) image or turn on Write XMP Sidecars."
        case .sidecarOverridesEmbeddedMetadata:
            "The existing XMP sidecar supplies one or more fields in this edit. Turn on Write XMP Sidecars to change them."
        case .ineffectiveEmbeddedMetadata:
            "\(AppMetadata.displayName) could not verify the embedded fields in the photo’s review information. Turn on Write XMP Sidecars to change them."
        case .embeddedPacketTooLarge:
            "This XMP packet exceeds the capacity of a standard JPEG metadata segment."
        case .invalidPacket:
            "The file does not contain a supported XMP packet."
        case .unsupportedProperty(let field):
            "The XMP representation for \(field) could not be edited safely."
        case .missingTemplateVariable(let name):
            "Provide a value for “{\(name)}” to apply this metadata template."
        case .recursiveTemplateVariable:
            "Metadata fields in the template refer to each other in a loop."
        case .circularIngestFields(let fields):
            "These metadata fields refer to each other: \(fields.joined(separator: ", ")). Change one of the expressions."
        case .invalidRating:
            "An XMP rating must be between −1 and 5."
        case .invalidText:
            "The metadata contains text that cannot be saved in XML."
        case .conflict:
            "The metadata file changed. Reload it before saving your draft."
        case .sourceChanged:
            "The source image changed. Review the new frame before saving metadata."
        case .recoveryCopy(let url):
            "The file changed while saving. A displaced version was retained at \(url.path)."
        case .io(let operation, let code):
            "\(operation) failed (\(POSIXErrorCode(rawValue: code).map { String(describing: $0) } ?? String(code)))."
        }
    }
}

public struct XMPSidecarWritePreview: Sendable {
    public let before: XMPMetadata
    public let after: XMPMetadata
    public let sidecarBefore: XMPSnapshot
    public let sidecarAfter: XMPSnapshot
    public let embedded: XMPMetadata?
    public let willWrite: Bool
}

/// A read-only plan ties a patch to the file and image revisions used for review.
public struct XMPSidecarWritePlan: Sendable {
    public let sidecar: URL
    public let expectedVersion: XMPVersion
    public let preview: XMPSidecarWritePreview?
    fileprivate let folderIdentity: MetadataDirectoryIdentity
    fileprivate let patch: XMPPatch
    fileprivate let sources: [PhotoFile]
    fileprivate let image: PhotoFile?
    fileprivate let fixedDateTimeZone: TimeZone
    fileprivate let locale: Locale
    fileprivate let calendar: Calendar
    fileprivate let validatingCapture: PhotoCapture?
    fileprivate let prepared: PreparedSidecarWrite?
    fileprivate let preparesProjection: Bool
    fileprivate let preservesInheritedCreators: Bool
}

public struct XMPSidecarWriteFailure: LocalizedError, Sendable {
    public enum Publication: Equatable, Sendable {
        case notPublished
        case uncertain
    }

    public let publication: Publication
    public let underlyingError: any Error
    public let intendedVersion: XMPVersion?
    public var errorDescription: String? { underlyingError.localizedDescription }
}

/// An edit resolved against the capture once, suitable for replay against an accepted image revision.
public struct MetadataProjectionRecipe: Codable, Equatable, Sendable {
    public let patch: XMPPatch
    public let creatorSequence: [String]?
    fileprivate let readerVersion: ImageMetadataReaderVersion
    public let fractionalRating: String?
    public let localized: [SavedLanguageProperty]?

    fileprivate init(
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

public struct CaptureMetadataWritePlan: Sendable {
    public enum Mode: Equatable, Sendable {
        case sidecar(targets: [PhotoFile])
        case verifyImageOnly
        case embedImages([CaptureMetadataProjection])
    }

    fileprivate let sidecarWrite: XMPSidecarWritePlan
    public let mode: Mode

    public var sidecar: URL { sidecarWrite.sidecar }
    public var expectedVersion: XMPVersion { sidecarWrite.expectedVersion }

    @available(*, deprecated, message: "Switch on mode to distinguish sidecar writes, verification, and image embedding.")
    public var imageOnlyProjections: [CaptureMetadataProjection]? {
        switch mode {
        case .sidecar: nil
        case .verifyImageOnly: []
        case .embedImages(let projections): projections
        }
    }
}

public enum PairedJPEGMetadataImportMode: String, CaseIterable, Identifiable, Sendable {
    case fillMissing = "Fill Missing Fields"
    case overwritePopulated = "Overwrite from JPEG"

    public var id: Self { self }
}

public struct PairedJPEGMetadataImportPlan: Sendable {
    public struct Change: Sendable {
        public let field: String
        public let before: String?
        public let after: String
    }

    public let write: CaptureMetadataWritePlan
    public let patch: XMPPatch
    public let changes: [Change]
}

public struct CaptureMetadataProjection: Codable, Equatable, Sendable {
    public let image: PhotoFile
    public let sidecar: URL
    public let sidecarVersion: XMPVersion
    public let recipe: MetadataProjectionRecipe
}

public struct CaptureMetadataSidecarResult: Sendable {
    public let snapshot: XMPSnapshot
    public let previousSidecar: PhotoFile?
    public let sidecarFile: PhotoFile?
    public let projections: [CaptureMetadataProjection]
    public let imageOnlyCapture: PhotoCapture?
    public let imageFilesChanged: Bool

    public var sidecarRevision: String? { sidecarFile?.revision }
}

public struct MetadataProjectionWriteFailure: LocalizedError, Sendable {
    public let publication: XMPSidecarWriteFailure.Publication
    public let underlyingError: any Error
    public var errorDescription: String? { underlyingError.localizedDescription }
}

fileprivate struct PreparedSidecarWrite: Sendable {
    let before: XMPSnapshot
    let replacement: XMPPacketReplacement?
    let projection: MetadataProjectionRecipe?
}

fileprivate struct XMPPacketReplacement: Sendable {
    let data: Data
    let snapshot: XMPSnapshot
}

fileprivate struct MetadataDirectoryIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

public struct MetadataFileChange: Sendable {
    public struct State: Equatable, Sendable {
        public let version: XMPVersion
        public let file: PhotoFile?
    }

    public let url: URL
    public private(set) var before: State
    public private(set) var after: State
    fileprivate let kind: MetadataFileDirectory.Kind
    fileprivate let directoryIdentity: MetadataDirectoryIdentity
    fileprivate let bytes: MetadataByteChanges

    public var byteCount: Int { bytes.byteCount }

    public func source(for direction: ReviewHistoryDirection) -> State { direction == .undo ? after : before }
    public func destination(for direction: ReviewHistoryDirection) -> State { direction == .undo ? before : after }

    /// A verified replay replaces the inode while restoring the same bytes. Older entries then use the new receipt.
    public mutating func rebind(_ expected: State, to verified: State) {
        guard expected.version.exists, expected.version.digest == verified.version.digest else { return }
        if before == expected { before = verified }
        if after == expected { after = verified }
    }

    fileprivate init(url: URL, before: MetadataFileContents, after: MetadataFileContents,
                     kind: MetadataFileDirectory.Kind, identity: MetadataDirectoryIdentity, bytes: MetadataByteChanges) {
        self.url = url
        self.before = Self.state(before, at: url, kind: kind)
        self.after = Self.state(after, at: url, kind: kind)
        self.kind = kind
        directoryIdentity = identity
        self.bytes = bytes
    }

    fileprivate static func state(_ contents: MetadataFileContents, at url: URL, kind: MetadataFileDirectory.Kind) -> State {
        State(version: contents.version,
              file: contents.state.map { PhotoFile(url: url, kind: kind.imageKind ?? .xmp, fileState: $0) })
    }
}

/// Inverse deltas are saved on the Mac before publication, independently of the photo volume.
/// Only UUID directories represent open actions. A single directory rename commits the entire action.
public struct MetadataBatchJournal: Sendable {
    private struct Receipt: Codable {
        let url: URL
        let parent: MetadataDirectoryIdentity
        let kind: MetadataFileDirectory.Kind
        let before: XMPVersion
        let intended: XMPVersion
        let delta: Data
    }

    public let id: UUID
    private let folder: URL
    private let directory: URL

    public init(root: URL, folder: URL, id: UUID) {
        self.id = id
        self.folder = folder.standardizedFileURL
        directory = Self.jobs(root, folder).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private static func jobs(_ root: URL, _ folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: key, directoryHint: .isDirectory)
    }

    fileprivate static func pending(root: URL, folder: URL) throws -> [Self] {
        let location = jobs(root, folder)
        guard FileManager.default.fileExists(atPath: location.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil).compactMap {
            guard let id = UUID(uuidString: $0.lastPathComponent) else { return nil }
            return Self(root: root, folder: folder, id: id)
        }
    }

    fileprivate func checkpoint(_ url: URL, parent: MetadataDirectoryIdentity, kind: MetadataFileDirectory.Kind,
                                before: XMPVersion, intended: XMPVersion, delta: MetadataByteChanges?) throws {
        guard let delta else { throw XMPStoreError.tooLarge }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let receipt = try Receipt(url: url, parent: parent, kind: kind, before: before, intended: intended,
                                  delta: delta.archive())
        try PropertyListEncoder().encode(receipt).write(to: directory.appending(path: UUID().uuidString), options: .atomic)
    }

    fileprivate func finish() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        let closed = directory.appendingPathExtension("closed")
        try manager.moveItem(at: directory, to: closed)
        try? manager.removeItem(at: closed)
    }

    fileprivate func reverse(in store: isolated XMPStore) throws -> [MetadataFileChange] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var restored: [MetadataFileChange] = []
        var firstError: Error?
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            do {
                let receipt = try PropertyListDecoder().decode(Receipt.self, from: Data(contentsOf: entry))
                let url = receipt.url
                guard url.isFileURL, url.standardizedFileURL.pathComponents.starts(with: folder.pathComponents) else {
                    throw XMPStoreError.invalidLocation
                }
                let file = try MetadataFileDirectory(url, kind: receipt.kind)
                guard try file.identity() == receipt.parent else { throw XMPStoreError.sourceChanged }
                let current = try file.read(keepingData: false)
                // A write may have stopped before exchange or already been reversed on an earlier mount.
                if current.version.digest == receipt.before.digest { continue }
                guard current.version == receipt.intended else { throw XMPStoreError.sourceChanged }
                let change = try MetadataFileChange(
                    url: url, before: .init(data: nil, version: receipt.before, state: nil), after: current,
                    kind: receipt.kind, identity: receipt.parent, bytes: MetadataByteChanges(archive: receipt.delta)
                )
                let result = try store.restoreHistoryChange(change, direction: .undo)
                guard result.version.digest == receipt.before.digest else { throw XMPStoreError.conflict }
                let before = try file.checked(result.version, keepingData: false)
                restored.append(MetadataFileChange(url: url, before: before, after: current, kind: receipt.kind,
                                                   identity: receipt.parent, bytes: change.bytes))
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        try finish()
        return restored
    }
}

public actor XMPStore {
    public func finishBatch(_ batch: MetadataBatchJournal) throws { try batch.finish() }

    public func reverseBatch(_ batch: MetadataBatchJournal) throws -> [MetadataFileChange] {
        try batch.reverse(in: self)
    }

    public func pendingBatches(root: URL, folder: URL) throws -> [MetadataBatchJournal] {
        try MetadataBatchJournal.pending(root: root, folder: folder)
    }

    private let queue: DispatchSerialQueue
    private let beforePublish: (@Sendable () throws -> Void)?
    private let afterExchange: (@Sendable () -> Void)?
    private var selectionEditorialCache: (digest: Data, values: XMPMetadata)?
    private var emptyEditorialPasteCache: (patch: XMPPatch, creators: [String], write: PreparedSidecarWrite)?
    private var emptyLiteralSidecarCache: (patch: XMPPatch, preparesProjection: Bool, write: PreparedSidecarWrite)?

    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    public init(qos: DispatchQoS = .userInitiated) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: qos)
        beforePublish = nil
        afterExchange = nil
    }

    init(beforePublish: @escaping @Sendable () throws -> Void) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: .userInitiated)
        self.beforePublish = beforePublish
        afterExchange = nil
    }

    init(beforePublish: @escaping @Sendable () throws -> Void, afterExchange: @escaping @Sendable () -> Void) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: .userInitiated)
        self.beforePublish = beforePublish
        self.afterExchange = afterExchange
    }

    public func read(_ sidecar: URL) throws -> XMPSnapshot {
        try Task.checkCancellation()
        let directory = try MetadataFileDirectory(sidecar)
        let contents = try directory.read()
        try Task.checkCancellation()
        return try contents.snapshot()
    }

    public func readReviewSidecar(for capture: PhotoCapture) throws -> XMPSnapshot {
        try reviewSidecarContents(for: ReviewMetadataSources(capture)).snapshot()
    }

    /// Reads Camera Raw crop metadata through the capture's sidecar and image members.
    public static func readCrop(for capture: PhotoCapture) -> Bool? {
        do {
            try Task.checkCancellation()
            let sources = ReviewMetadataSources(capture)
            if let sidecar = sources.sidecar, let data = try XMPPacket.readFile(sidecar),
               let state = try PhotoCropMetadata.state(in: XMPPacket(data)) {
                return state
            }
            if let state = try PhotoCropMetadata.embeddedState(capture.primary) { return state }
            if sources.pairedRaster != nil, let raster = capture.raster,
               let state = try PhotoCropMetadata.embeddedState(raster) { return state }
            return false
        } catch {
            return nil
        }
    }

    public func readReviewMetadata(
        for capture: PhotoCapture, requiresExistingSidecar: Bool = true
    ) throws -> XMPReviewMetadata {
        ReviewTrace.record("metadata_read_begin")
        defer { ReviewTrace.record("metadata_read_end") }
        return try readReviewMetadata(for: capture, requiresExistingSidecar: requiresExistingSidecar, metadataReaderVersion: .current)
    }

    private func readReviewMetadata(
        for capture: PhotoCapture, requiresExistingSidecar: Bool = true, metadataReaderVersion: ImageMetadataReaderVersion
    ) throws -> XMPReviewMetadata {
        let sources = ReviewMetadataSources(capture, requiresExistingSidecar: requiresExistingSidecar)
        let contents = try reviewSidecarContents(for: sources)
        let (packet, snapshot, sidecarWriteError) = try parseReviewPacket(contents, version: metadataReaderVersion)
        let embedded = try Self.readEmbeddedReviewProjection(sources.primary, metadataReaderVersion: metadataReaderVersion)
        var values = packet.overlay(snapshot, on: embedded.values)
        let marks = try resolveReviewMarks(from: sources, sidecar: packet, readsLabel: true,
                                           primaryTIFFPacket: embedded.tiffPacket, primaryNativeImage: embedded.nativeImage,
                                           metadataReaderVersion: metadataReaderVersion)
        marks.apply(to: &values)
        try Task.checkCancellation()
        let blockedSidecarRevision: String?
        if sidecarWriteError != nil, let url = sources.sidecar, let state = contents.state {
            blockedSidecarRevision = PhotoFile(url: url, kind: .xmp, fileState: state).revision
        } else {
            blockedSidecarRevision = nil
        }
        return XMPReviewMetadata(
            snapshot: snapshot, values: values, portableLabel: marks.portableLabel,
            sidecarWriteError: sidecarWriteError, blockedSidecarRevision: blockedSidecarRevision
        )
    }

    public struct VerifiedInterruptedSidecar: Sendable {
        public let review: XMPReviewMetadata
        public let sidecar: PhotoFile
    }

    public func verifyInterruptedSidecar(for capture: PhotoCapture, intended: XMPVersion) throws -> VerifiedInterruptedSidecar {
        guard intended.exists else { throw XMPStoreError.conflict }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let review = try readReviewMetadata(for: capture, requiresExistingSidecar: false)
        guard review.snapshot.version == intended, review.sidecarWriteError == nil else { throw XMPStoreError.conflict }
        let directory = try MetadataFileDirectory(capture.sidecar)
        let contents = try directory.checked(intended, keepingData: false)
        guard let state = contents.state, try !PhotoLibrary.captureGroupHasChanged(capture) else {
            throw XMPStoreError.sourceChanged
        }
        _ = try MetadataFileDirectory(capture.sidecar).checked(intended, keepingData: false)
        return VerifiedInterruptedSidecar(review: review, sidecar: PhotoFile(url: capture.sidecar, kind: .xmp, fileState: state))
    }

    /// Reads editable editorial fields and the sidecar version for selection editing.
    /// The returned metadata's review marks may be incomplete.
    public func readSelectionEditorialMetadata(
        for capture: PhotoCapture
    ) throws -> (values: XMPMetadata, version: XMPVersion, sidecarWriteError: XMPStoreError?) {
        let sources = ReviewMetadataSources(capture)
        let contents = try reviewSidecarContents(for: sources)
        let digest = contents.version.digest
        if let digest, let cached = selectionEditorialCache, cached.digest == digest {
            try Self.requireReadableImage(capture.primary.url, expected: capture.primary)
            try Task.checkCancellation()
            return (cached.values, contents.version, nil)
        }
        let (packet, snapshot, sidecarWriteError) = try parseReviewPacket(contents)
        if let digest, sidecarWriteError == nil, packet.hasCompleteSelectionEditorialMetadata(snapshot) {
            try Self.requireReadableImage(capture.primary.url, expected: capture.primary)
            let values = packet.overlay(snapshot, on: XMPMetadata())
            try Task.checkCancellation()
            selectionEditorialCache = (digest: digest, values: values)
            return (values, contents.version, nil)
        }
        let embedded = try readEmbedded(sources.primary)
        try Task.checkCancellation()
        return (packet.overlay(snapshot, on: embedded), snapshot.version, sidecarWriteError)
    }

    private func parseReviewPacket(
        _ current: MetadataFileContents, version: ImageMetadataReaderVersion = .current
    ) throws -> (XMPPacket, XMPSnapshot, XMPStoreError?) {
        let packet = try XMPPacket(current.data, metadataReaderVersion: version)
        do {
            return (packet, try packet.snapshot(version: current.version), nil)
        } catch let error as XMPStoreError {
            let snapshot = XMPSnapshot(
                metadata: packet.readableAuthoritativeFields(), version: current.version,
                hasExplicitKeywords: packet.owns(.keywords), hasExplicitLabel: packet.owns(.label)
            )
            return (packet, snapshot, error)
        }
    }

    /// Copies literal editorial values. A supplied inspector patch is staged in memory against its saved version.
    public func readEditorialMetadataSnapshot(
        for capture: PhotoCapture, applying patch: XMPPatch? = nil, expectedSidecarVersion: XMPVersion? = nil
    ) throws -> EditorialMetadataSnapshot {
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let sources = ReviewMetadataSources(capture)
        let contents = try reviewSidecarContents(for: sources)
        if let expectedSidecarVersion, contents.version != expectedSidecarVersion { throw XMPStoreError.conflict }
        let packet = try XMPPacket(contents.data)
        let embedded = try Self.readEditorialEmbeddedSnapshot(sources.primary)
        var snapshot = try packet.editorialSnapshot(over: embedded)
        if let patch {
            let before = try packet.snapshot(version: contents.version)
            var creators: [String]?
            if patch.creator != .unchanged, snapshot.creators.count > 1, !packet.owns(.creator) {
                guard case .set(let first) = patch.creator, !first.isEmpty else { throw XMPProperty.creator.unsupported }
                creators = [first] + snapshot.creators.dropFirst()
            }
            _ = try Self.replacementPacket(patch, packet: packet, before: before, creatorSequence: creators)
            snapshot = try packet.editorialSnapshot(over: embedded)
        }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let version = try reviewSidecarContents(for: sources).version
        guard version == contents.version else { throw XMPStoreError.conflict }
        return snapshot
    }

    private struct ReviewMetadataSources {
        let sidecar: URL?
        let primary: URL
        let pairedRaster: URL?
        let expectsSidecar: Bool

        init(_ capture: PhotoCapture, requiresExistingSidecar: Bool = true) {
            self.init(sidecar: capture.reviewSidecar, primary: capture.primary.url,
                      pairedRaster: capture.isPair ? capture.raster?.url : nil,
                      expectsSidecar: requiresExistingSidecar && capture.files.contains { $0.kind == .xmp })
        }

        init(sidecar: URL?, primary: URL, pairedRaster: URL?, expectsSidecar: Bool = false) {
            self.sidecar = sidecar
            self.primary = primary
            self.pairedRaster = pairedRaster == primary ? nil : pairedRaster
            self.expectsSidecar = expectsSidecar
        }
    }

    private func reviewSidecarContents(for sources: ReviewMetadataSources) throws -> MetadataFileContents {
        try Task.checkCancellation()
        guard let sidecar = sources.sidecar else { return .missing }
        let contents = try MetadataFileDirectory(sidecar).read()
        try Task.checkCancellation()
        if sources.expectsSidecar, !contents.version.exists {
            throw XMPStoreError.sourceChanged
        }
        return contents
    }

    /// Looks up one rating without decoding image pixels.
    public func readRating(sidecar: URL, embedded image: URL) throws -> Int? {
        let sources = ReviewMetadataSources(sidecar: sidecar, primary: image, pairedRaster: nil)
        return try readReviewMarks(from: sources, readsLabel: false).rating
    }

    /// An empty label is explicit. A nil label was absent from all supplied sources.
    public func readReviewMarks(
        sidecar: URL, embedded image: URL, pairedJPEG: URL? = nil
    ) throws -> (rating: Int?, label: String?) {
        let sources = ReviewMetadataSources(sidecar: sidecar, primary: image, pairedRaster: pairedJPEG)
        return try readReviewMarks(from: sources, readsLabel: true)
    }

    /// An unavailable capture returns nil, so callers can retry without discarding any known marks.
    public func readReviewMarks(for captures: [PhotoCapture]) throws -> [(rating: Int?, label: String?)?] {
        let results = try captures.map { capture -> (rating: Int?, label: String?)? in
            try Task.checkCancellation()
            do {
                return try readReviewMarks(from: ReviewMetadataSources(capture), readsLabel: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }
        try Task.checkCancellation()
        return results
    }

    private func readReviewMarks(from sources: ReviewMetadataSources, readsLabel: Bool) throws -> (rating: Int?, label: String?) {
        try Task.checkCancellation()
        let data: Data?
        do {
            data = try sources.sidecar.flatMap { try MetadataFileDirectory.readSelectedXMP($0).data }
        } catch XMPStoreError.invalidLocation where !sources.expectsSidecar {
            data = nil
        }
        if data == nil, sources.expectsSidecar {
            throw XMPStoreError.sourceChanged
        }
        let packet = data.flatMap { try? XMPPacket($0) }
        let marks = try resolveReviewMarks(from: sources, sidecar: packet, readsLabel: readsLabel)
        return (marks.rating?.integer, marks.portableLabel)
    }

    private struct ReviewMarks {
        var rating: XMPPacket.ImageRating?
        var label: String?
        var classLabel: String?
        var blocksLabelFallback = false

        var portableLabel: String? { label ?? classLabel }

        func applyRating(to values: inout XMPMetadata) {
            values.rating = rating?.integer
            if case .fractional(let text) = rating {
                values.fractionalRating = text
            } else {
                values.fractionalRating = nil
            }
        }

        func apply(to values: inout XMPMetadata) {
            applyRating(to: &values)
            values.label = label.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private func resolveReviewMarks(
        from sources: ReviewMetadataSources, sidecar: XMPPacket?, readsLabel: Bool, primaryTIFFPacket: XMPPacket? = nil,
        primaryNativeImage: NativeReviewImage? = nil, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> ReviewMarks {
        try Task.checkCancellation()
        var marks = ReviewMarks(rating: try? sidecar?.imageRating())
        if readsLabel, let sidecar {
            do { marks.label = try sidecar.labelText() }
            catch { marks.label = "" }
            if marks.label == nil { marks.classLabel = sidecar.photoMechanicReviewLabel() }
        }
        let needsRating = marks.rating == nil && sidecar?.owns(.rating) != true
        let needsLabel = readsLabel && marks.label == nil
        guard needsRating || needsLabel else { return marks }

        let primary = try readEmbeddedReviewMarks(
            sources.primary, readsRating: needsRating, readsLabel: needsLabel, readsColorClass: needsLabel,
            tiffPacket: primaryTIFFPacket, nativeImage: primaryNativeImage, metadataReaderVersion: metadataReaderVersion
        )
        if needsRating { marks.rating = primary.rating }
        marks.label = marks.label ?? primary.label
        marks.classLabel = marks.classLabel ?? primary.classLabel
        if needsLabel, marks.label == nil, !primary.blocksLabelFallback, let pairedRaster = sources.pairedRaster {
            let paired = try readEmbeddedReviewMarks(
                pairedRaster, readsRating: false, readsLabel: true, readsColorClass: marks.classLabel == nil,
                metadataReaderVersion: metadataReaderVersion
            )
            marks.label = paired.label
            marks.classLabel = marks.classLabel ?? paired.classLabel
        }
        try Task.checkCancellation()
        return marks
    }

    private func readEmbeddedReviewMarks(
        _ image: URL, readsRating: Bool, readsLabel: Bool, readsColorClass: Bool, tiffPacket: XMPPacket? = nil,
        nativeImage: NativeReviewImage? = nil, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> ReviewMarks {
        try Task.checkCancellation()
        let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion)
        let jpegVersion = metadataReaderVersion.jpegHeaders
        let isJPEG = JPEGXMPLayout.hasJPEGExtension(image)
        let packet: XMPPacket?
        if let container {
            packet = try Self.storedContainerEditorial(container, image: image, includesAttribution: false,
                                                       metadataReaderVersion: metadataReaderVersion).packet
        } else if isJPEG {
            packet = try? Self.standardJPEGPacket(JPEGXMPLayout.readHeaderPacket(image, version: jpegVersion),
                                                  metadataReaderVersion: metadataReaderVersion)
        } else {
            // ImageIO can omit TIFF-based RAW marks even when their complete XMP packet is readable.
            packet = tiffPacket ?? Self.storedTIFFReviewPacket(from: image, version: metadataReaderVersion)
        }
        try Task.checkCancellation()
        var marks = ReviewMarks()
        if readsRating {
            marks.rating = try? packet?.imageRating()
            if marks.rating == nil {
                marks.rating = Self.storedRAFRating(image, nativeImage: nativeImage, version: metadataReaderVersion)
            }
        }
        if readsLabel {
            marks.label = try? packet?.labelText()
            marks.blocksLabelFallback = marks.label != nil || packet?.owns(.label) == true
            if marks.label == nil, readsColorClass { marks.classLabel = packet?.photoMechanicReviewLabel() }
        }
        let needsNativeRating = readsRating && marks.rating == nil && packet?.owns(.rating) != true
        let needsNativeLabel = readsLabel && !marks.blocksLabelFallback
            && !(isJPEG && marks.classLabel != nil)
        if container == nil, needsNativeRating || needsNativeLabel {
            try Self.fillImageIOReviewMarks(in: image, rating: &marks.rating, label: &marks.label,
                                           classLabel: &marks.classLabel, readsRating: needsNativeRating,
                                           readsLabel: needsNativeLabel, readsColorClass: readsColorClass,
                                           nativeImage: nativeImage)
        }
        try Task.checkCancellation()
        return marks
    }

    public func readEmbeddedLabel(_ image: URL) throws -> String? {
        try readEmbeddedReviewMarks(image, readsRating: false, readsLabel: true, readsColorClass: false).label
    }

    private final class NativeReviewImage {
        private let image: URL
        private let options = [kCGImageSourceShouldCache: false] as CFDictionary
        lazy var source = CGImageSourceCreateWithURL(image as CFURL, options)
        private lazy var index = source.map(CGImageSourceGetPrimaryImageIndex) ?? 0
        lazy var metadata = source.flatMap { CGImageSourceCopyMetadataAtIndex($0, index, options) }
        lazy var properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, index, options) as? [String: Any] }
        lazy var rafRatingPacket = RAFCameraJPEG.readRatingPacket(image)

        init(_ image: URL) { self.image = image }
    }

    private static func fillImageIOReviewMarks(
        in image: URL, rating: inout XMPPacket.ImageRating?, label: inout String?, classLabel: inout String?,
        readsRating: Bool, readsLabel: Bool, readsColorClass: Bool, nativeImage: NativeReviewImage?
    ) throws {
        let native = nativeImage ?? NativeReviewImage(image)
        guard let source = native.source else {
            try requireReadableImage(image)
            return
        }
        try Task.checkCancellation()
        let metadata = native.metadata
        if let metadata {
            let embedded = embeddedMarks(in: metadata, needsRating: readsRating, needsLabel: readsLabel,
                                         needsColorClass: readsLabel && readsColorClass && classLabel == nil)
            rating = rating ?? embedded.rating
            label = label ?? embedded.label
            classLabel = classLabel ?? embedded.classLabel
        }
        try Task.checkCancellation()
        let properties = readsRating && rating == nil ? native.properties : nil
        if let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
            rating = decodedRating(iptc[kCGImagePropertyIPTCStarRating as String])?.integer.map(XMPPacket.ImageRating.whole)
        }
        if metadata == nil, properties == nil, CGImageSourceGetCount(source) == 0 {
            try requireReadableImage(image)
        }
    }

    private static func storedContainerEditorial(
        _ container: BMFFCaptureMetadata, image: URL, includesAttribution: Bool,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, requiresReadablePacket: Bool = false
    ) throws -> (packet: XMPPacket?, attribution: TIFFCaptureMetadata.Attribution) {
        let stored: BMFFCaptureMetadata.StoredEditorial?
        do {
            stored = try container.storedEditorial(from: image, version: metadataReaderVersion, includesAttribution: includesAttribution,
                                                  requiresReadablePacket: requiresReadablePacket)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw XMPStoreError.invalidPacket
        }
        try Task.checkCancellation()
        guard let stored else { throw XMPStoreError.invalidLocation }
        let packet = try stored.packet.flatMap {
            if requiresReadablePacket { return try XMPPacket($0, metadataReaderVersion: metadataReaderVersion) }
            return try? XMPPacket($0, metadataReaderVersion: metadataReaderVersion)
        }
        try Task.checkCancellation()
        return (packet, stored.attribution)
    }

    private static func usesStoredTIFFReviewLabels(_ fileExtension: String) -> Bool {
        switch fileExtension {
        case "arw", "dng", "nef": true
        default: TIFFCaptureMetadata.usesStoredRAWEditorial(for: fileExtension)
        }
    }

    private static func storedTIFFReviewPacket(from image: URL, version: ImageMetadataReaderVersion) -> XMPPacket? {
        guard usesStoredTIFFReviewLabels(image.pathExtension.lowercased()),
              let data = TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true)
        else { return nil }
        return try? XMPPacket(data, metadataReaderVersion: version)
    }

    private static func standardJPEGPacket(
        _ data: Data?, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPPacket? {
        guard let data else { return nil }
        let packet = try XMPPacket(data, metadataReaderVersion: metadataReaderVersion,
                                   jpegSubjectPolicy: readsNamedJPEGSubjects(metadataReaderVersion) ? .singleUUID : .ordinary)
        guard try !packet.referencesExtendedJPEGPacket() else { return nil }
        return packet
    }

    private static func storedRAFRating(
        _ image: URL, nativeImage: NativeReviewImage?, version: ImageMetadataReaderVersion
    ) -> XMPPacket.ImageRating? {
        guard image.pathExtension.lowercased() == "raf" else { return nil }
        let data: Data?
        if let nativeImage { data = nativeImage.rafRatingPacket }
        else { data = RAFCameraJPEG.readRatingPacket(image) }
        guard let data, let packet = try? XMPPacket(data, metadataReaderVersion: version),
              (try? packet.referencesExtendedJPEGPacket()) == false else { return nil }
        return try? packet.imageRating()
    }

    private static func readsNamedJPEGSubjects(_ version: ImageMetadataReaderVersion) -> Bool {
        version == .current && JPEGXMPLayout.QualifiedWrites.enabled.contains(.namedFixedPositionMPF)
    }

    private static func readJPEGEditorialHeader(
        _ image: URL, version: ImageMetadataReaderVersion = .current,
        preservesSupplementalCategoryPositions: Bool = false, requiresUnambiguousMetadata: Bool = false
    ) throws -> JPEGXMPLayout.HeaderMetadata? {
        try JPEGXMPLayout.readHeaderMetadata(
            image, version: version.jpegHeaders, includesAllLegacyFields: version.readsAllLegacyJPEGFields,
            usesAuthoritativeLegacyFields: version.usesAuthoritativeJPEGFields,
            preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions,
            requiresUnambiguousMetadata: requiresUnambiguousMetadata
        )
    }

    private static func readStoredJPEGEditorial(
        _ image: URL
    ) throws -> (header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?) {
        guard let header = try readJPEGEditorialHeader(
            image, preservesSupplementalCategoryPositions: true, requiresUnambiguousMetadata: true
        ), !header.hasUnreadableLegacyMetadata, header.legacyUnreadableDatasets.isEmpty else {
            throw XMPStoreError.unsupportedJPEG
        }
        let packet = try standardJPEGPacket(header.packet)
        if header.packet != nil, packet == nil { throw XMPStoreError.unsupportedJPEG }
        return (header, packet)
    }

    private static func embeddedMarks(
        in metadata: CGImageMetadata, needsRating: Bool, needsLabel: Bool, needsColorClass: Bool = false
    ) -> (rating: XMPPacket.ImageRating?, label: String?, classLabel: String?) {
        var rating = needsRating
            ? decodedRating(CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString))
            : nil
        var label = needsLabel
            ? CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Label" as CFString) as String?
            : nil
        let classProperty = XMPProperty.photoMechanicColorClass
        var classLabel = needsColorClass && label == nil
            ? PhotoMechanicReviewClass.label(
                CGImageMetadataCopyStringValueWithPath(metadata, nil, classProperty.qualifiedName as CFString) as String?
            )
            : nil
        guard (needsRating && rating == nil) || (needsLabel && label == nil),
              let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return (rating, label, classLabel) }
        for tag in tags {
            let namespace = CGImageMetadataTagCopyNamespace(tag) as String?
            if namespace == XMPProperty.xmp {
                let name = CGImageMetadataTagCopyName(tag) as String?
                if needsRating, rating == nil, name == XMPProperty.rating.name {
                    rating = decodedRating(CGImageMetadataTagCopyValue(tag))
                }
                if needsLabel, label == nil, name == XMPProperty.label.name {
                    label = CGImageMetadataTagCopyValue(tag) as? String
                }
            } else if needsColorClass, label == nil, classLabel == nil,
                      namespace == classProperty.namespace, CGImageMetadataTagCopyName(tag) as String? == classProperty.name {
                classLabel = PhotoMechanicReviewClass.label(CGImageMetadataTagCopyValue(tag) as? String)
            }
            if (!needsRating || rating != nil) && (!needsLabel || label != nil) { break }
        }
        return (rating, label, classLabel)
    }

    private static func decodedRating(_ value: Any?) -> XMPPacket.ImageRating? {
        if let number = value as? NSNumber { return XMPPacket.parseRating(number.stringValue) }
        return (value as? String).flatMap(XMPPacket.parseRating)
    }

    public func readEmbedded(_ image: URL) throws -> XMPMetadata {
        try Self.readEmbeddedForReview(image)
    }

    private static func readEditorialEmbeddedSnapshot(_ image: URL) throws -> EditorialMetadataSnapshot {
        try Task.checkCancellation()
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let projected = try readStoredRAWEditorial(stored, version: .current, requiresReadablePacket: true)
            let legacyCreators = stored.legacy?.creators ?? []
            let creators = legacyCreators.isEmpty ? projected.values.creator.map { [$0] } ?? [] : legacyCreators
            let snapshot = EditorialMetadataSnapshot(values: projected.values, creators: creators)
            return try projected.packet?.editorialSnapshot(over: snapshot) ?? snapshot
        }
        let nativeImage: NativeReviewImage
        var values: XMPMetadata
        let jpeg: (header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?)?

        if JPEGXMPLayout.hasJPEGExtension(image) {
            nativeImage = NativeReviewImage(image)
            guard nativeImage.source != nil else { throw XMPStoreError.invalidLocation }
            let stored = try readStoredJPEGEditorial(image)
            jpeg = stored
            values = try readAuthoritativeJPEGValues(
                stored.header, packet: stored.packet, nativeImage: nativeImage, metadataReaderVersion: .current, inheriting: nil
            )
        } else {
            let embedded = try readEmbeddedReviewProjection(image, requiresReadableMetadata: true)
            nativeImage = embedded.nativeImage
            values = embedded.values
            jpeg = nil
        }

        let iptc = nativeImage.properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
        var creators = values.creator.map { [$0] } ?? []
        let nativeCreators = imageIOStrings(iptc[kCGImagePropertyIPTCByline as String])
        if nativeCreators.first == values.creator && !nativeCreators.isEmpty { creators = nativeCreators }

        let packet: XMPPacket?
        if let jpeg {
            packet = jpeg.packet
            if !jpeg.header.legacyCreators.isEmpty { creators = jpeg.header.legacyCreators }
            if let categories = jpeg.header.legacyEditorial[.supplementalCategories] {
                values.iptc[.supplementalCategories] = categories
            }
        } else if let container = BMFFCaptureMetadata(image: image) {
            packet = try storedContainerEditorial(
                container, image: image, includesAttribution: false, requiresReadablePacket: true
            ).packet
        } else if let data = try TIFFCaptureMetadata.readEditorialPacketForInheritance(from: image) {
            packet = try XMPPacket(data)
        } else if let metadata = nativeImage.metadata, let data = CGImageMetadataCreateXMPData(metadata, nil) {
            packet = try XMPPacket(data as Data)
        } else {
            packet = nil
        }
        let snapshot = EditorialMetadataSnapshot(values: values, creators: creators)
        return try packet?.editorialSnapshot(over: snapshot) ?? snapshot
    }

    private static func readEmbeddedForReview(
        _ image: URL, requiresReadableMetadata: Bool = false, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPMetadata {
        try readEmbeddedReviewProjection(image, requiresReadableMetadata: requiresReadableMetadata,
                                        metadataReaderVersion: metadataReaderVersion).values
    }

    private static func readEmbeddedReviewProjection(
        _ image: URL, requiresReadableMetadata: Bool = false, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> (values: XMPMetadata, tiffPacket: XMPPacket?, nativeImage: NativeReviewImage) {
        try Task.checkCancellation()
        let nativeImage = NativeReviewImage(image)
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let result = try readStoredRAWEditorial(stored, version: metadataReaderVersion,
                                                    requiresReadablePacket: requiresReadableMetadata)
            return (result.values, result.packet, nativeImage)
        }
        let fileExtension = image.pathExtension.lowercased()
        let usesStoredLabels = usesStoredTIFFReviewLabels(fileExtension)
        var storedTIFFPacket: XMPPacket?
        var storedTIFFDate: TIFFCaptureMetadata.EditorialDate?
        if BMFFCaptureMetadata(image: image, version: metadataReaderVersion) == nil,
           TIFFCaptureMetadata.mayContainClassicTIFF(image) {
            storedTIFFDate = TIFFCaptureMetadata.readEditorialDate(from: image) { data in
                let packet = try? XMPPacket(data, metadataReaderVersion: metadataReaderVersion)
                if usesStoredLabels { storedTIFFPacket = packet }
                return try? packet?.editorialValue(.dateCreated)
            }
        }
        // ImageIO can omit editorial data even when the RAW's on-disk XMP is readable.
        let storedSnapshot = storedTIFFPacket.flatMap { try? $0.snapshot(version: .missing) }
        var result = try Self.readEmbeddedIfAvailable(image, metadataReaderVersion: metadataReaderVersion, requiresStoredJPEGDate: true,
                                                       storedNikonPacket: fileExtension == "nef" ? storedTIFFPacket : nil,
                                                       requiresReadableMetadata: requiresReadableMetadata && storedSnapshot == nil,
                                                       nativeImage: nativeImage)
        if let packet = storedTIFFPacket {
            if let storedSnapshot { result = packet.overlay(storedSnapshot, on: result) }
            if let label = try? packet.labelText() { result.label = label }
            if let colorClass = try? packet.editorialValue(.photoMechanicColorClass),
               case .text(let number) = colorClass, PhotoMechanicReviewClass.label(number) != nil {
                result.iptc[.photoMechanicColorClass] = colorClass
            }
        }
        if let storedTIFFDate { result.iptc[.dateCreated] = storedTIFFDate.value }
        try Task.checkCancellation()
        return (result, storedTIFFPacket, nativeImage)
    }

    private static func readEmbeddedIfAvailable(
        _ image: URL, metadataReaderVersion: ImageMetadataReaderVersion = .current,
        requiresStoredJPEGDate: Bool = false, storedNikonPacket: XMPPacket? = nil,
        requiresReadableMetadata: Bool = false, nativeImage: NativeReviewImage? = nil
    ) throws -> XMPMetadata {
        do {
            return try Self.readEmbeddedValues(image, metadataReaderVersion: metadataReaderVersion,
                                               requiresStoredJPEGDate: requiresStoredJPEGDate,
                                               storedNikonPacket: storedNikonPacket,
                                               requiresReadableMetadata: requiresReadableMetadata, nativeImage: nativeImage)
        } catch XMPStoreError.invalidLocation {
            if requiresReadableMetadata || (metadataReaderVersion.usesStoredContainerEditorial
                && BMFFCaptureMetadata(image: image, version: metadataReaderVersion) != nil) {
                throw XMPStoreError.invalidLocation
            }
            try Self.requireReadableImage(image)
            return XMPMetadata()
        }
    }

    // A readable capture can still have useful sidecar metadata without an ImageIO decoder.
    private static func requireReadableImage(_ image: URL, expected: PhotoFile? = nil) throws {
        try Task.checkCancellation()
        guard image.isFileURL, PhotoFile.Kind.from(extension: image.pathExtension)?.isImage == true else {
            throw XMPStoreError.invalidLocation
        }
        let descriptor = image.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw XMPStoreError.invalidLocation }
        defer { close(descriptor) }
        var state = stat()
        guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFREG else {
            throw XMPStoreError.invalidLocation
        }
        if let expected, PhotoFile(url: image, kind: expected.kind, fileState: state) != expected {
            throw XMPStoreError.sourceChanged
        }
    }

    private struct EmbeddedTemplateInheritance {
        let caption: Bool
        let keywords: Bool
        let editorial: Set<IPTCField>
        let creatorIdentityAppend: IPTCValue?
        let supplementalCategoryPositions: Bool
        let protectedAppends: [IPTCField: IPTCValue]

        var requiresReadablePacket: Bool { supplementalCategoryPositions || !protectedAppends.isEmpty }
    }

    private static func readStoredRAWEditorial(
        _ stored: TIFFCaptureMetadata.StoredRAWEditorial, version: ImageMetadataReaderVersion,
        requiresReadablePacket: Bool, inheriting: EmbeddedTemplateInheritance? = nil
    ) throws -> (values: XMPMetadata, packet: XMPPacket?) {
        try Task.checkCancellation()
        let packet = stored.packet.flatMap { try? XMPPacket($0, metadataReaderVersion: version) }
        if requiresReadablePacket, stored.hasXMPTag, packet == nil { throw XMPStoreError.invalidPacket }
        if let packet, let inheriting {
            try packet.validateJPEGInheritance(caption: inheriting.caption, keywords: inheriting.keywords,
                                               editorial: inheriting.editorial)
        }
        if let inheriting {
            let neededDatasets = Set(inheriting.editorial.compactMap { field in
                packet?.ownsEditorialField(field) == true ? nil : field.descriptor.legacyDataset?.dataset
            }).union(inheriting.caption && packet?.owns(.caption) != true ? [120] : [])
                .union(inheriting.keywords && packet?.owns(.keywords) != true ? [25] : [])
            let unreadable = (stored.legacy?.unreadableDatasets ?? [])
                .union(stored.legacy?.imageIORecordCounts.keys.map { $0 } ?? [])
            if !neededDatasets.isEmpty, stored.hasUnreadableIPTC || !neededDatasets.isDisjoint(with: unreadable) {
                throw XMPStoreError.invalidPacket
            }
        }
        let legacy = stored.legacy?.fields ?? XMPMetadata()
        var values = packet?.readableAuthoritativeFields() ?? XMPMetadata()
        if packet?.owns(.caption) != true { values.caption = legacy.caption ?? stored.attribution.caption }
        if packet?.owns(.headline) != true { values.headline = legacy.headline }
        if packet?.owns(.keywords) != true { values.keywords = legacy.keywords }
        if packet?.owns(.creator) != true { values.creator = legacy.creator ?? stored.attribution.creator }
        if packet?.owns(.credit) != true { values.credit = legacy.credit }
        if packet?.owns(.copyright) != true { values.copyright = legacy.copyright ?? stored.attribution.copyright }
        for (field, value) in legacy.iptc where packet?.ownsEditorialField(field) != true {
            values.iptc[field] = value
        }
        if let packet, let inheriting {
            if let addition = inheriting.creatorIdentityAppend {
                values.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: addition)
            }
            if inheriting.supplementalCategoryPositions, packet.ownsEditorialField(.supplementalCategories) {
                values.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
            }
            values.iptc.merge(try packet.inheritedEditorialAppends(inheriting.protectedAppends, version: version)) { _, stored in stored }
        }
        try Task.checkCancellation()
        return (values, packet)
    }

    private static func readEmbeddedValues(
        _ image: URL, metadataReaderVersion: ImageMetadataReaderVersion,
        requiresStoredJPEGDate: Bool = false, storedNikonPacket: XMPPacket? = nil,
        requiresReadableMetadata: Bool = false, inheriting: EmbeddedTemplateInheritance? = nil,
        nativeImage: NativeReviewImage? = nil
    ) throws -> XMPMetadata {
        try Task.checkCancellation()
        let creatorIdentityAppend = inheriting?.creatorIdentityAppend
        let inheritsSupplemental = inheriting?.supplementalCategoryPositions == true
        let protectedAppends = inheriting?.protectedAppends ?? [:]
        let requiresReadablePacket = inheriting?.requiresReadablePacket == true
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            return try readStoredRAWEditorial(stored, version: metadataReaderVersion,
                                              requiresReadablePacket: requiresReadablePacket || requiresReadableMetadata,
                                              inheriting: inheriting).values
        }
        if metadataReaderVersion.usesStoredContainerEditorial, let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion) {
            let stored = try storedContainerEditorial(
                container, image: image, includesAttribution: true,
                metadataReaderVersion: metadataReaderVersion, requiresReadablePacket: requiresReadablePacket
            )
            var result = XMPPacket.containerMetadata(stored.packet, attribution: stored.attribution)
            if let packet = stored.packet {
                if let creatorIdentityAppend {
                    result.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: creatorIdentityAppend)
                }
                if inheritsSupplemental {
                    result.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
                }
                result.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
            return result
        }
        // ImageIO can omit fields or normalize their positions and qualifiers.
        let inheritancePacket: XMPPacket?
        if requiresReadablePacket {
            inheritancePacket = try TIFFCaptureMetadata.readEditorialPacketForInheritance(from: image).map {
                try XMPPacket($0, metadataReaderVersion: metadataReaderVersion)
            }
        } else if creatorIdentityAppend != nil,
                  let data = TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true) {
            inheritancePacket = try? XMPPacket(data, metadataReaderVersion: metadataReaderVersion)
        } else {
            inheritancePacket = nil
        }
        let tiffCreatorIdentity = try creatorIdentityAppend.flatMap { try inheritancePacket?.creatorIdentity(beforeAppending: $0) }
        let tiffSupplemental = inheritsSupplemental
            ? try inheritancePacket?.editorialValue(.supplementalCategories, forEmbedding: true) : nil
        let tiffAppends = try inheritancePacket?.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion) ?? [:]
        // A readable Nikon XMP packet survives missing or damaged image data.
        let storedNikonMetadata = try? storedNikonPacket?.metadata(normalizesEmptyLabel: false)
        let native = nativeImage ?? NativeReviewImage(image)
        let rafRating = storedRAFRating(image, nativeImage: native, version: metadataReaderVersion)
        guard let source = native.source else {
            if let storedNikonMetadata { return storedNikonMetadata }
            if let rafRating {
                var metadata = XMPMetadata()
                ReviewMarks(rating: rafRating).applyRating(to: &metadata)
                return metadata
            }
            throw XMPStoreError.invalidLocation
        }
        try Task.checkCancellation()
        var result = XMPMetadata()
        var hasStoredKeywords = false
        var hasDecodedMetadata = false
        let readsAllLegacyJPEGFields = metadataReaderVersion.readsAllLegacyJPEGFields
        let jpegHeader = try? readJPEGEditorialHeader(
            image, version: metadataReaderVersion, preservesSupplementalCategoryPositions: inheritsSupplemental,
            requiresUnambiguousMetadata: !protectedAppends.isEmpty
        )
        try Task.checkCancellation()
        if requiresReadablePacket, JPEGXMPLayout.hasJPEGExtension(image), jpegHeader == nil {
            throw XMPStoreError.unsupportedJPEG
        }
        let packet = try? standardJPEGPacket(jpegHeader?.packet, metadataReaderVersion: metadataReaderVersion)
        if metadataReaderVersion.usesAuthoritativeJPEGFields, let jpegHeader {
            return try readAuthoritativeJPEGValues(jpegHeader, packet: packet, nativeImage: native,
                                                   metadataReaderVersion: metadataReaderVersion, inheriting: inheriting)
        }
        // Prefer stored Nikon XMP because ImageIO can substitute the camera's EXIF Artist.
        let rawPacket = storedNikonPacket ?? packet
        let rawMetadata = storedNikonMetadata ?? (try? rawPacket?.metadata(normalizesEmptyLabel: false))
        let rawEditorial = rawMetadata?.iptc ?? [:]
        if let rawPacket, let values = rawMetadata {
            result = values
            hasStoredKeywords = try rawPacket.hasExplicitKeywords()
        } else if let metadata = native.metadata {
            let packet = CGImageMetadataCreateXMPData(metadata, nil).flatMap {
                try? XMPPacket($0 as Data, metadataReaderVersion: metadataReaderVersion)
            }
            if let packet, let values = try? packet.metadata(normalizesEmptyLabel: false) {
                result = values
                if let creatorIdentityAppend, tiffCreatorIdentity == nil {
                    result.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: creatorIdentityAppend)
                }
                if inheritsSupplemental, tiffSupplemental == nil {
                    result.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
                }
                hasStoredKeywords = try packet.hasExplicitKeywords()
                hasDecodedMetadata = true
            } else {
                result.label = Self.embeddedMarks(in: metadata, needsRating: false, needsLabel: true).label
            }
            if inheritancePacket == nil, let packet {
                result.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
        }
        if let tiffCreatorIdentity { result.iptc[.creatorIdentity] = tiffCreatorIdentity }
        if let tiffSupplemental { result.iptc[.supplementalCategories] = tiffSupplemental }
        result.iptc.merge(tiffAppends) { _, stored in stored }
        if result.label == nil { result.label = try? rawPacket?.labelText() }
        let storedJPEG = readsAllLegacyJPEGFields && jpegHeader != nil
            ? rawPacket?.readableJPEGFields(from: rawMetadata) : nil
        let hasStoredJPEGCreator = storedJPEG?.hasCreator == true
        let usesStoredJPEGDate = requiresStoredJPEGDate && JPEGXMPLayout.hasJPEGExtension(image)
        if usesStoredJPEGDate {
            // ImageIO merges EXIF capture time into the editorial field even when the image has no editorial date.
            result.iptc[.dateCreated] = (try? rawPacket?.editorialValue(.dateCreated)) ?? jpegHeader?.legacyEditorial[.dateCreated]
        }
        if let jpegHeader {
            if !usesStoredJPEGDate, let date = rawEditorial[.dateCreated] ?? jpegHeader.legacyEditorial[.dateCreated] {
                result.iptc[.dateCreated] = date
            }
            // Read repeated Writer/Editor records directly, including extended IIM length headers.
            if let writers = rawEditorial[.captionWriter] ?? jpegHeader.legacyEditorial[.captionWriter] {
                result.iptc[.captionWriter] = writers
            }
            let taxonomyFields: [IPTCField] = [.subjectCodes, .intellectualGenre]
            for field in taxonomyFields {
                result.iptc[field] = rawEditorial[field] ?? jpegHeader.legacyEditorial[field]
            }
            if readsAllLegacyJPEGFields {
                // ImageIO can synthesize an incomplete field from only the short IIM datasets.
                let legacy = jpegHeader.legacy
                let stored = storedJPEG?.metadata
                result.caption = stored?.caption ?? legacy.caption ?? result.caption
                result.headline = stored?.headline ?? legacy.headline ?? result.headline
                result.creator = hasStoredJPEGCreator ? stored?.creator : legacy.creator ?? result.creator
                result.credit = stored?.credit ?? legacy.credit ?? result.credit
                result.copyright = stored?.copyright ?? legacy.copyright ?? result.copyright
                if let storedJPEG, storedJPEG.hasKeywords {
                    result.keywords = storedJPEG.metadata.keywords
                    hasStoredKeywords = true
                } else if !legacy.keywords.isEmpty {
                    result.keywords = legacy.keywords
                    hasStoredKeywords = true
                }
                if let stored, rawMetadata == nil { result.iptc.merge(stored.iptc) { _, explicit in explicit } }
                for (field, value) in legacy.iptc where stored?.iptc[field] == nil {
                    result.iptc[field] = value
                }
            }
        }
        try Task.checkCancellation()
        if let rafRating {
            ReviewMarks(rating: rafRating).applyRating(to: &result)
        }
        let properties = native.properties
        if properties == nil, jpegHeader == nil, storedNikonMetadata == nil, rafRating == nil,
           requiresReadableMetadata ? !hasDecodedMetadata : CGImageSourceGetCount(source) == 0 {
            throw XMPStoreError.invalidLocation
        }
        guard let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] else {
            return result
        }
        let text = iptc.compactMapValues { value in
            return (value as? String) ?? (value as? [String])?.first
        }
        if !result.hasExplicitRating {
            let legacy = (iptc[kCGImagePropertyIPTCStarRating as String] as? Int)
                ?? text[kCGImagePropertyIPTCStarRating as String].flatMap(Int.init)
            result.rating = legacy.flatMap { (-1...5).contains($0) ? $0 : nil }
        }
        if !hasStoredKeywords {
            result.keywords = (iptc[kCGImagePropertyIPTCKeywords as String] as? [String])
                ?? text[kCGImagePropertyIPTCKeywords as String].map { [$0] }
                ?? []
        }
        result.caption = result.caption ?? text[kCGImagePropertyIPTCCaptionAbstract as String]
        result.headline = result.headline ?? text[kCGImagePropertyIPTCHeadline as String]
        if !hasStoredJPEGCreator { result.creator = result.creator ?? text[kCGImagePropertyIPTCByline as String] }
        result.credit = result.credit ?? text[kCGImagePropertyIPTCCredit as String]
        result.copyright = result.copyright ?? text[kCGImagePropertyIPTCCopyrightNotice as String]
        var editorial = result.iptc
        for (field, key, parentKey, kind) in IPTCField.imageIOFields where editorial[field] == nil {
            if usesStoredJPEGDate, field == .dateCreated { continue }
            if jpegHeader != nil, field == .subjectCodes || field == .intellectualGenre { continue }
            editorial[field] = imageIOEditorialValue(field, key: key, parentKey: parentKey, kind: kind, in: iptc)
        }
        result.iptc = editorial
        return result
    }

    private static func imageIOValue(_ key: String, parentKey: String? = nil, in iptc: [String: Any]) -> Any? {
        let source = parentKey.map { iptc[$0] as? [String: Any] ?? [:] } ?? iptc
        return source[key]
    }

    private static func imageIOStrings(_ value: Any?) -> [String] {
        (value as? [String]) ?? (value as? String).map { [$0] } ?? []
    }

    private static func imageIOEditorialValue(
        _ field: IPTCField, key: String, parentKey: String?, kind: IPTCFieldKind, in iptc: [String: Any]
    ) -> IPTCValue? {
        let value = imageIOValue(key, parentKey: parentKey, in: iptc)
        let strings = imageIOStrings(value)
        switch field {
        case .subjectCodes:
            var seen = Set<String>()
            let codes = strings.compactMap(JPEGIPTC.subjectCode(from:)).filter { seen.insert($0).inserted }
            return codes.isEmpty ? nil : .list(codes)
        case .intellectualGenre:
            let genres = Set(strings.compactMap(JPEGIPTC.intellectualGenre(from:)))
            return genres.count == 1 ? genres.first.map(IPTCValue.text) : nil
        case .captionWriter:
            return strings.isEmpty ? nil : .text(strings.joined(separator: "; "))
        default:
            break
        }
        switch kind {
        case .orderedList, .unorderedList:
            return strings.isEmpty ? nil : .list(strings)
        case .dateTime:
            let time = iptc[kCGImagePropertyIPTCTimeCreated as String] as? String
            return strings.first.flatMap { IPTCLegacyDate.xmpValue(date: $0, time: time) }.map(IPTCValue.text)
        default:
            return (strings.first ?? (value as? NSNumber)?.stringValue).map(IPTCValue.text)
        }
    }

    private static func readAuthoritativeJPEGValues(
        _ header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?, nativeImage: NativeReviewImage,
        metadataReaderVersion: ImageMetadataReaderVersion, inheriting: EmbeddedTemplateInheritance?,
        physicallyStoredOnly: Bool = false
    ) throws -> XMPMetadata {
        let inheritsSupplemental = inheriting?.supplementalCategoryPositions == true
        let protectedAppends = inheriting?.protectedAppends ?? [:]
        if inheriting?.requiresReadablePacket == true, header.packet != nil, packet == nil {
            throw XMPStoreError.unsupportedJPEG
        }
        if header.hasUnreadableLegacyMetadata, protectedAppends.keys.contains(where: {
            $0.descriptor.legacyDataset != nil && packet?.ownsEditorialField($0) != true
        }) {
            throw XMPStoreError.unsupportedJPEG
        }
        if let packet, let inheriting {
            try packet.validateJPEGInheritance(caption: inheriting.caption, keywords: inheriting.keywords,
                                               editorial: inheriting.editorial)
        }
        var stored = packet?.readableAuthoritativeFields() ?? XMPMetadata()
        if let packet {
            stored.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, value in value }
        }
        if let addition = inheriting?.creatorIdentityAppend, let packet {
            stored.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: addition)
        }
        if inheritsSupplemental, let packet {
            stored.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
        }
        var fallback = XMPMetadata()
        if !physicallyStoredOnly, packet == nil, let native = nativeImage.metadata {
            let xmp = CGImageMetadataCreateXMPData(native, nil).flatMap {
                try? XMPPacket($0 as Data, metadataReaderVersion: metadataReaderVersion)
            }
            if let xmp, let parsed = try? xmp.metadata(normalizesEmptyLabel: false) {
                fallback = parsed
                if let addition = inheriting?.creatorIdentityAppend {
                    fallback.iptc[.creatorIdentity] = try xmp.creatorIdentity(beforeAppending: addition)
                }
                if inheritsSupplemental, header.legacy.iptc[.supplementalCategories] == nil {
                    fallback.iptc[.supplementalCategories] = try xmp.editorialValue(.supplementalCategories, forEmbedding: true)
                }
            } else {
                fallback.label = embeddedMarks(in: native, needsRating: false, needsLabel: true).label
            }
            if let xmp {
                fallback.iptc.merge(try xmp.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
        }
        try Task.checkCancellation()
        let properties = physicallyStoredOnly && header.legacyImageIORecordCounts.isEmpty ? nil : nativeImage.properties
        let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]

        func permitsImageIO(_ id: UInt8, strings: [String], inheriting: Bool) throws -> Bool {
            if header.legacyOwnedDatasets.contains(id) {
                if inheriting, header.legacyUnreadableDatasets.contains(id) { throw XMPStoreError.invalidText }
                return false
            }
            guard let count = header.legacyImageIORecordCounts[id] else { return !physicallyStoredOnly }
            let values = strings.filter { !$0.isEmpty }
            let complete = values.count == count && values.allSatisfy { $0.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) }
            if inheriting, !complete { throw XMPStoreError.invalidText }
            return complete
        }

        func choose<T>(
            _ property: XMPProperty, _ id: UInt8, _ stored: T?, _ legacy: T?, _ normalized: T?,
            _ imageIOKey: CFString, inheriting: Bool = false, values: ([String]) -> T?
        ) throws -> T? {
            if packet?.owns(property) == true { return stored }
            if let legacy { return legacy }
            let strings = imageIOStrings(iptc[imageIOKey as String])
            guard try permitsImageIO(id, strings: strings, inheriting: inheriting) else { return nil }
            if header.legacyImageIORecordCounts[id] != nil { return values(strings.filter { !$0.isEmpty }) }
            // With a standard packet, a caption or creator outside XMP and physical IIM can be synthesized from EXIF.
            if packet != nil, id == 120 || id == 80 { return nil }
            return normalized ?? values(strings)
        }

        let legacy = header.legacy
        var result = stored
        if !physicallyStoredOnly, packet?.owns(.rating) != true {
            result.rating = fallback.rating ?? decodedRating(iptc[kCGImagePropertyIPTCStarRating as String])?.integer
            result.fractionalRating = fallback.fractionalRating
        }
        if packet?.owns(.label) != true { result.label = fallback.label }

        result.caption = try choose(.caption, 120, stored.caption, legacy.caption, fallback.caption,
                                    kCGImagePropertyIPTCCaptionAbstract, inheriting: inheriting?.caption == true) { $0.first }
        result.headline = try choose(.headline, 105, stored.headline, legacy.headline, fallback.headline,
                                  kCGImagePropertyIPTCHeadline) { $0.first }
        result.creator = try choose(.creator, 80, stored.creator, legacy.creator, fallback.creator,
                                 kCGImagePropertyIPTCByline) { $0.first }
        result.credit = try choose(.credit, 110, stored.credit, legacy.credit, fallback.credit,
                                kCGImagePropertyIPTCCredit) { $0.first }
        result.copyright = try choose(.copyright, 116, stored.copyright, legacy.copyright, fallback.copyright,
                                   kCGImagePropertyIPTCCopyrightNotice) { $0.first }
        let legacyKeywords = legacy.keywords.isEmpty ? nil : legacy.keywords
        let normalizedKeywords = fallback.keywords.isEmpty ? nil : fallback.keywords
        result.keywords = try choose(.keywords, 25, stored.keywords, legacyKeywords, normalizedKeywords,
                                     kCGImagePropertyIPTCKeywords, inheriting: inheriting?.keywords == true) {
            $0.filter { !$0.isEmpty }
        } ?? []

        var editorial = stored.iptc
        let legacyEditorial = legacy.iptc
        let nativeEditorial = fallback.iptc
        if physicallyStoredOnly {
            for (field, value) in legacyEditorial where packet?.ownsEditorialField(field) != true {
                editorial[field] = value
            }
        }
        for (field, key, parentKey, kind) in IPTCField.imageIOFields
            where editorial[field] == nil && packet?.ownsEditorialField(field) != true {
            if let value = legacyEditorial[field] {
                editorial[field] = value
                continue
            }
            // ImageIO can substitute the EXIF capture date for a missing editorial date.
            if field == .dateCreated { continue }
            if let id = field.descriptor.legacyDataset?.dataset {
                let strings = imageIOStrings(imageIOValue(key, parentKey: parentKey, in: iptc))
                guard try permitsImageIO(id, strings: strings, inheriting: inheriting?.editorial.contains(field) == true)
                else { continue }
                if header.legacyImageIORecordCounts[id] != nil {
                    let filtered = [key: strings.filter { !$0.isEmpty }]
                    editorial[field] = imageIOEditorialValue(field, key: key, parentKey: nil, kind: kind, in: filtered)
                    continue
                }
            }
            editorial[field] = nativeEditorial[field]
                ?? imageIOEditorialValue(field, key: key, parentKey: parentKey, kind: kind, in: iptc)
        }
        for (field, value) in nativeEditorial where editorial[field] == nil && field.descriptor.imageIOKey == nil {
            editorial[field] = value
        }
        result.iptc = editorial
        return result
    }

    static func renderCopySidecar(
        _ patch: XMPPatch, sourceSidecar: URL, sourceImage: URL, fixedDateBirthClock: String? = nil,
        variableCaptureDayFallback: String? = nil, variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current,
        includingUnchangedEmptyPacket: Bool = false
    ) throws -> Data? {
        try renderCopyMetadata(
            patch, sourceSidecar: sourceSidecar, sourceImage: sourceImage, fixedDateBirthClock: fixedDateBirthClock,
            variableCaptureDayFallback: variableCaptureDayFallback, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: metadataReaderVersion, includingUnchangedEmptyPacket: includingUnchangedEmptyPacket,
            projectsImages: false
        ).sidecar
    }

    static func renderCopyMetadata(
        _ patch: XMPPatch, sourceSidecar: URL, sourceImage: URL, fixedDateBirthClock: String? = nil,
        variableCaptureDayFallback: String? = nil, variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, includingUnchangedEmptyPacket: Bool = false,
        projectsImages: Bool = true, requiresAuthoritativeEmbedding: Bool = false
    ) throws -> (sidecar: Data?, projection: MetadataProjectionRecipe, rewritesSidecar: Bool) {
        let current = try MetadataFileDirectory(sourceSidecar).read()
        let packet = try XMPPacket(current.data, metadataReaderVersion: metadataReaderVersion)
        let before = try packet.snapshot(version: current.version)
        let resolved = try resolvingTemplateActions(
            in: metadataReaderVersion.usesCaptureMetadataWritePolicy ? captureClears(in: patch) : patch,
            packet: packet, before: before.metadata, sourceImage: sourceImage,
            fixedDateBirthClock: { fixedDateBirthClock },
            variableCaptureDayFallback: { variableCaptureDayFallback }, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: metadataReaderVersion,
            prefersNikonReviewCaption: metadataReaderVersion.usesCaptureMetadataWritePolicy
        )
        let replacement = try replacementPacket(resolved, packet: packet, before: before, metadataReaderVersion: metadataReaderVersion)
        let sidecar = replacement?.data ?? current.data
            ?? (includingUnchangedEmptyPacket ? packet.document.xmlData(options: [.nodePreserveAll]) : nil)
        let projection = if projectsImages {
            resolvedProjection(resolved, snapshot: replacement?.snapshot ?? before, creatorSequence: nil,
                               readerVersion: metadataReaderVersion)
        } else {
            MetadataProjectionRecipe(patch: XMPPatch(), creatorSequence: nil, readerVersion: metadataReaderVersion)
        }
        if requiresAuthoritativeEmbedding {
            try validateEmbeddedAuthority(projection, sidecar: XMPPacket(current.data, metadataReaderVersion: metadataReaderVersion))
        }
        return (sidecar, projection, replacement != nil)
    }

    private static func validateEmbeddedAuthority(_ recipe: MetadataProjectionRecipe, sidecar: XMPPacket) throws {
        let patch = recipe.patch
        let fields: [(Bool, XMPProperty)] = [
            (patch.rating != .unchanged || recipe.fractionalRating != nil, .rating),
            (patch.label != .unchanged, .label),
            (patch.caption != .unchanged, .caption), (patch.headline != .unchanged, .headline),
            (patch.keywords != .unchanged, .keywords),
            (patch.creator != .unchanged || recipe.creatorSequence != nil, .creator),
            (patch.credit != .unchanged, .credit), (patch.copyright != .unchanged, .copyright),
        ]
        let ownsLocalizedField = recipe.localized?.contains { property in
            switch property.field {
            case .caption: sidecar.owns(.caption)
            case .copyright: sidecar.owns(.copyright)
            case .editorial(let field): sidecar.ownsEditorialField(field)
            }
        } == true
        if fields.contains(where: { $0.0 && sidecar.owns($0.1) }) ||
            patch.iptc.keys.contains(where: sidecar.ownsEditorialField) ||
            (patch.iptc[.photoMechanicColorClass] != nil && sidecar.owns(.label)) || ownsLocalizedField {
            throw XMPStoreError.sidecarOverridesEmbeddedMetadata
        }
    }

    private static func captureClears(in patch: XMPPatch) -> XMPPatch {
        var normalized = patch
        if patch.rating == .clear { normalized.rating = .set(0) }
        if patch.keywords == .clear { normalized.keywords = .replace([]) }
        for field in [\XMPPatch.caption, \.headline, \.creator, \.credit, \.copyright] where patch[keyPath: field] == .clear {
            normalized[keyPath: field] = .set("")
        }
        return normalized
    }

    private static func resolvedProjection(
        _ authored: XMPPatch, snapshot: XMPSnapshot, creatorSequence: [String]?, readerVersion: ImageMetadataReaderVersion,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = []
    ) -> MetadataProjectionRecipe {
        let values = snapshot.metadata
        // Only project fields owned by this edit. Existing metadata elsewhere in the sidecar is
        // independent of the operation, and append must not run separately against every image.
        var literal = XMPPatch()
        if authored.rating != .unchanged { literal.rating = .set(values.rating ?? 0) }
        if authored.keywords != .unchanged, snapshot.hasExplicitKeywords { literal.keywords = .replace(values.keywords) }
        if authored.label != .unchanged { literal.label = values.label.map(XMPChange.set) ?? .clear }
        let textFields: [(WritableKeyPath<XMPPatch, XMPChange<String>>, KeyPath<XMPMetadata, String?>)] = [
            (\.caption, \.caption), (\.headline, \.headline), (\.creator, \.creator),
            (\.credit, \.credit), (\.copyright, \.copyright)
        ]
        for (edit, value) in textFields where authored[keyPath: edit] != .unchanged {
            literal[keyPath: edit] = .set(values[keyPath: value] ?? "")
        }
        for field in Set(authored.iptc.keys).union(authored.iptcAppends.keys) {
            literal.iptc[field] = values.iptc[field].map(XMPChange.set) ?? .clear
        }
        return MetadataProjectionRecipe(patch: literal, creatorSequence: creatorSequence, readerVersion: readerVersion,
                                        fractionalRating: fractionalRating, localized: localized)
    }

    private static func resolvingTemplateActions(
        in patch: XMPPatch, packet: XMPPacket, before: XMPMetadata, sourceImage: URL?,
        fixedDateBirthClock: () -> String?, variableCaptureDayFallback: () -> String?,
        variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current,
        locale: Locale = .current, calendar: Calendar = .current,
        prefersNikonReviewCaption: Bool = false
    ) throws -> XMPPatch {
        var output = patch
        output.captionPlacement = nil
        let replacements = patch.iptc
        let captureContext = metadataReaderVersion.usesSharedCaptureTemplates ? patch.captureTemplateContext : nil
        let variables = try patch.templateVariableReferences(version: metadataReaderVersion)
        let usesNativeVariables = patch.templateVariableStyle?.expandsAllMetadataFields == true
        let context = usesNativeVariables ? patch.templateVariableValues ?? [:] : [:]
        for name in variables.compactMap(\.requiredContextName).sorted() {
            guard let value = context[name], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw XMPStoreError.missingTemplateVariable(name)
            }
        }
        let usesSidecarOwnership = metadataReaderVersion.usesAuthoritativeSidecarFields
            || (metadataReaderVersion.usesAuthoritativeJPEGFields && sourceImage.map {
                JPEGXMPLayout.hasJPEGExtension($0)
            } == true)
        func canInheritEditorial(_ field: IPTCField) -> Bool {
            !usesSidecarOwnership || !packet.ownsEditorialField(field)
        }
        // A template can ask for both date modes and capture variables. Read the clock at most once.
        var cachedCaptureTime: String??
        func captureTime() -> String? {
            if let clock = captureContext?.clock { return clock.captureTime }
            if let cachedCaptureTime { return cachedCaptureTime }
            let value = sourceImage.flatMap { PhotoLibrary.captureDateCreatedText(for: $0, version: metadataReaderVersion) }
            cachedCaptureTime = .some(value)
            return value
        }
        func photoDay() -> String? {
            captureContext?.clock?.captureDay ?? captureTime().map { String($0.prefix(10)) } ?? variableCaptureDayFallback()
        }
        if let dateSource = patch.dateCreatedSource {
            let field = IPTCField.dateCreated
            guard replacements[field] == nil, patch.iptcAppends[field] == nil else {
                throw XMPProperty(field.descriptor.property).unsupported
            }
            output.dateCreatedSource = nil
            switch dateSource {
            case .captureTime:
                if let clock = captureTime() {
                    output.iptc[field] = .set(.text(clock))
                }
            case .fixedDay(let day):
                guard XMPDateCreatedSource.isValidFixedDay(day) else { throw XMPProperty(field.descriptor.property).unsupported }
                let inheritsDate = !metadataReaderVersion.usesAuthoritativeSidecarFields || canInheritEditorial(field)
                let editorial = before.iptc[field] ?? (inheritsDate ? sourceImage.flatMap {
                    Self.embeddedEditorialDate(in: $0, metadataReaderVersion: metadataReaderVersion)
                } : nil)
                let editorialText: String? = if case .text(let text)? = editorial { text } else { nil }
                let fallbackClock = if let clock = captureContext?.clock { clock.birthClock } else { fixedDateBirthClock() }
                let clock = XMPDateCreatedSource.clock(in: editorialText)
                    ?? XMPDateCreatedSource.clock(in: captureTime())
                    ?? fallbackClock
                output.iptc[field] = .set(.text(clock.map { day + "T" + $0 } ?? day))
            case .today:
                // An accepted transfer must carry a calendar day, so replay never depends on the current clock.
                throw XMPProperty(field.descriptor.property).unsupported
            }
        }
        func discardUnchangedAppends(_ template: inout XMPPatch) throws {
            var appends = template.iptcAppends
            for (field, value) in appends {
                let key = XMPProperty(field.descriptor.property)
                guard replacements[field] == nil else { throw key.unsupported }
                let previous = try before.iptc[field] ?? packet.editorialValue(field)
                let next = try XMPPacket.mergedEditorialAppend(
                    value, field: field, after: previous, metadataReaderVersion: metadataReaderVersion
                )
                if next == previous { appends[field] = nil }
            }
            template.iptcAppends = appends
        }
        if !usesNativeVariables {
            try discardUnchangedAppends(&output)
        }
        let addsCaption: Bool = if case .set(let text) = patch.caption { patch.captionPlacement != nil && !text.isEmpty }
                               else { false }
        let inheritsCaption = addsCaption && before.caption == nil && (!usesSidecarOwnership || !packet.owns(.caption))
        let inheritsNikonReviewCaption = inheritsCaption && prefersNikonReviewCaption &&
            sourceImage?.pathExtension.caseInsensitiveCompare("nef") == .orderedSame
        let inheritsKeywords: Bool
        if case .append = patch.keywords, sourceImage != nil {
            inheritsKeywords = try !packet.hasExplicitKeywords()
        } else {
            inheritsKeywords = false
        }
        let supplementalField = IPTCField.supplementalCategories
        let supplementalEdits = patch.supplementalCategoryEdits
        let currentSupplemental: IPTCValue?
        if supplementalEdits.isEmpty {
            currentSupplemental = nil
        } else {
            guard metadataReaderVersion.preservesSupplementalCategoryPositions,
                  replacements[supplementalField] == nil, patch.iptcAppends[supplementalField] == nil
            else { throw XMPProperty(supplementalField.descriptor.property).unsupported }
            currentSupplemental = try packet.editorialValue(supplementalField, forEmbedding: true)
        }
        let inheritsSupplemental = !supplementalEdits.isEmpty && currentSupplemental == nil && canInheritEditorial(supplementalField)
        let embedded: XMPMetadata?
        var inheritedIPTC = Set(output.iptcAppends.keys.filter {
            before.iptc[$0] == nil && canInheritEditorial($0)
        })
        let usesCapturePlace = captureContext == nil && patch.usesCaptureLocationForVariables == true && variables.contains {
            $0.iptcField?.capturePlaceMember != nil
        }
        if usesCapturePlace, before.iptc[.locationCreated] == nil, canInheritEditorial(.locationCreated) {
            inheritedIPTC.insert(.locationCreated)
            for field in variables.compactMap(\.iptcField) where before.iptc[field] == nil && canInheritEditorial(field) {
                inheritedIPTC.insert(field)
            }
        }
        if inheritsSupplemental { inheritedIPTC.insert(supplementalField) }
        let needsEmbeddedVariableIPTC = variables.compactMap(\.iptcField).contains {
            if captureContext?.place != nil, $0.capturePlaceMember != nil { return false }
            guard before.iptc[$0] == nil, canInheritEditorial($0) else { return false }
            if replacements[$0] == nil { return true }
            if usesNativeVariables, case .set(.text(let text)) = replacements[$0] {
                return XMPPatch.containsTemplateVariable(text)
            }
            return false
        }
        let usesExistingCredit = if usesNativeVariables, case .set(let credit) = patch.credit {
            XMPPatch.containsTemplateVariable(credit)
        } else { patch.credit == .unchanged }
        let inheritsCredit = variables.contains(.credit) && usesExistingCredit && before.credit == nil
            && (!usesSidecarOwnership || !packet.owns(.credit))
        if let sourceImage, (inheritsCaption && !inheritsNikonReviewCaption) || inheritsKeywords || !inheritedIPTC.isEmpty {
            let protectsCreatorIdentity = metadataReaderVersion.protectsInheritedCreatorIdentityAppend
            // Accepted plans using readers 11–13 keep their original Creator Identity lookup.
            let creatorIdentityAppend = metadataReaderVersion.deduplicatesCreatorIdentityAppend &&
                !protectsCreatorIdentity && inheritedIPTC.contains(.creatorIdentity) ? output.iptcAppends[.creatorIdentity] : nil
            let protectedAppends = metadataReaderVersion.protectsInheritedEditorialAppends
                ? output.iptcAppends.filter { inheritedIPTC.contains($0.key) && (protectsCreatorIdentity || $0.key != .creatorIdentity) }
                : [:]
            let inheritance = EmbeddedTemplateInheritance(
                caption: inheritsCaption, keywords: inheritsKeywords, editorial: inheritedIPTC,
                creatorIdentityAppend: creatorIdentityAppend, supplementalCategoryPositions: inheritsSupplemental,
                protectedAppends: protectedAppends
            )
            embedded = try readEmbeddedValues(sourceImage, metadataReaderVersion: metadataReaderVersion, inheriting: inheritance)
        } else if let sourceImage, needsEmbeddedVariableIPTC || inheritsCredit {
            embedded = try readEmbeddedIfAvailable(sourceImage, metadataReaderVersion: metadataReaderVersion)
        } else {
            embedded = nil
        }
        if output.templateVariableStyle != nil {
            let needsCaptureDay = variables.contains {
                switch $0 {
                case .captureDay, .captureMonth, .captureYear, .captureDate, .dateSort: true
                case .captureShortDate: variableCaptureShortDate == nil
                default: false
                }
            }
            let day = needsCaptureDay ? context["capturedate"] ?? photoDay() : nil
            let shortDate = captureContext?.clock?.shortCaptureDay ?? variableCaptureShortDate
                ?? (variables.contains(.captureShortDate) ? XMPDateCreatedSource.shortCaptureDay(day, locale: locale, calendar: calendar) : nil)
            let editorialDate: String?
            if variables.contains(where: \.usesEditorialDate) {
                let field = IPTCField.dateCreated
                let change = usesNativeVariables ? .unchanged : output.iptc[field] ?? .unchanged
                switch change {
                case .set(.text(let date)): editorialDate = date
                case .unchanged:
                    let stored = before.iptc[field] ?? (canInheritEditorial(field) ? sourceImage.flatMap {
                        embeddedEditorialDate(in: $0, metadataReaderVersion: metadataReaderVersion)
                    } : nil)
                    if case .text(let date)? = stored { editorialDate = date }
                    else { editorialDate = day ?? photoDay() }
                default: editorialDate = nil
                }
            } else {
                editorialDate = nil
            }
            let inheritedCredit = before.credit ?? (inheritsCredit ? embedded?.credit : nil)
            let existingPlace = usesCapturePlace ? before.iptc[.locationCreated] ?? (canInheritEditorial(.locationCreated)
                ? embedded?.iptc[.locationCreated] : nil) : nil
            let authoredPlace = usesCapturePlace || captureContext != nil ? output.iptc[.locationCreated] : nil
            var values = templateVariableValues(
                variables, replacements: usesNativeVariables ? [:] : replacements, sidecar: before, embedded: embedded,
                canInheritEditorial: canInheritEditorial, captureDay: day, shortCaptureDate: shortDate, editorialDate: editorialDate,
                filenameBase: captureContext?.filenameBase ?? sourceImage?.deletingPathExtension().lastPathComponent,
                credit: usesNativeVariables ? inheritedCredit : patch.credit.apply(to: inheritedCredit)
            )
            for variable in variables {
                guard let field = variable.iptcField, let member = field.capturePlaceMember else { continue }
                if let captureContext, captureContext.place != nil {
                    values[variable] = captureContext.locationValue(for: field, replacement: usesNativeVariables ? nil : replacements[field],
                                                                    replacementPlace: usesNativeVariables ? nil : authoredPlace)
                } else if usesNativeVariables {
                    if let text = existingPlace?.capturePlaceText(member) { values[variable] = text }
                } else if usesCapturePlace, replacements[field] == nil {
                    let place = (authoredPlace ?? .unchanged).apply(to: existingPlace)
                    if let text = place?.capturePlaceText(member) { values[variable] = text }
                    else if authoredPlace == .clear { values[variable] = nil }
                }
            }
            if usesNativeVariables {
                for variable in variables {
                    if let name = variable.contextName, let value = context[name] { values[variable] = value }
                }
                try expandFrameReviewTemplateVariables(
                    in: &output, variables: variables, inherited: values, capturePlace: authoredPlace,
                    capturePlaceFallback: captureContext.map { $0.place?.legacy ?? [:] }, version: metadataReaderVersion
                )
            } else {
                try output.expandTemplateVariables(values, version: metadataReaderVersion)
            }
        }
        if usesNativeVariables {
            try discardUnchangedAppends(&output)
        }
        if !supplementalEdits.isEmpty {
            let existing = currentSupplemental ?? (inheritsSupplemental ? embedded?.iptc[supplementalField] : nil)
            output.iptc[supplementalField] = try supplementalCategoryChanges(output.supplementalCategoryEdits, after: existing)
            output.supplementalCategoryEdits = [:]
        }
        if let placement = patch.captionPlacement, case .set(let text) = output.caption {
            if text.isEmpty {
                output.caption = .unchanged
            } else {
                let inheritedCaption: String? = if inheritsNikonReviewCaption, let sourceImage {
                    try readEmbeddedForReview(sourceImage, requiresReadableMetadata: true,
                                              metadataReaderVersion: metadataReaderVersion).caption
                } else if inheritsCaption {
                    embedded?.caption
                } else {
                    nil
                }
                let oldCaption = before.caption ?? inheritedCaption ?? ""
                output.caption = .set(placement == .prefix ? text + oldCaption : oldCaption + text)
            }
        }
        if inheritsKeywords, let embedded, case .append(let appendedKeywords) = output.keywords {
            output.keywords = .replace(embedded.keywords + appendedKeywords)
        }
        if let embedded, !inheritedIPTC.isEmpty {
            for (field, addition) in output.iptcAppends where inheritedIPTC.contains(field) {
                guard let inherited = embedded.iptc[field] else { continue }
                let joined = try XMPPacket.mergedEditorialAppend(
                    addition, field: field, after: inherited, metadataReaderVersion: metadataReaderVersion
                )
                if joined != inherited { output.iptcAppends[field] = joined }
                else { output.iptcAppends[field] = nil }
            }
        }
        if let captureContext {
            let withGPS = output.iptc.merging(captureContext.gps) { authored, _ in authored }
            output.iptc = CaptureTemplatePlace.projecting(withGPS, authored: Set(replacements.keys), in: captureContext)
        }
        output.captureTemplateContext = nil
        output.usesCaptureLocationForVariables = nil
        return output
    }

    private static func supplementalCategoryChanges(
        _ edits: [SupplementalCategorySlot: XMPChange<String>], after existing: IPTCValue?
    ) throws -> XMPChange<IPTCValue> {
        let field = IPTCField.supplementalCategories
        let key = XMPProperty(field.descriptor.property)
        guard case .list(let stored) = existing ?? .list([]) else { throw key.unsupported }
        // A legacy blank must keep its position when the resulting list is written to XMP.
        let original = stored.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? SupplementalCategorySlot.blank : $0
        }
        var values = original
        var newlyCleared = Set<Int>()
        for slot in SupplementalCategorySlot.allCases {
            let index = slot.rawValue - 1
            switch edits[slot] ?? .unchanged {
            case .unchanged:
                break
            case .clear:
                if values.indices.contains(index), values[index] != SupplementalCategorySlot.blank {
                    values[index] = SupplementalCategorySlot.blank
                    newlyCleared.insert(index)
                }
            case .set(let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw key.unsupported }
                if values.count <= index {
                    values.append(contentsOf: repeatElement(SupplementalCategorySlot.blank, count: index + 1 - values.count))
                }
                values[index] = text
            }
        }
        // Drop a newly cleared suffix, while preserving every slot before an untouched later value.
        while newlyCleared.contains(values.count - 1) { values.removeLast() }
        return values == original ? .unchanged : .set(.list(values))
    }

    private static func templateVariableValues(
        _ variables: Set<PhotoMechanicTemplateVariables.Variable>, replacements: [IPTCField: XMPChange<IPTCValue>],
        sidecar: XMPMetadata, embedded: XMPMetadata?, canInheritEditorial: (IPTCField) -> Bool,
        captureDay: String?, shortCaptureDate: String?,
        editorialDate: String?, filenameBase: String?, credit: String?
    ) -> [PhotoMechanicTemplateVariables.Variable: String] {
        let dayParts: [Substring] = if let day = captureDay, XMPDateCreatedSource.isValidFixedDay(day) {
            day.split(separator: "-")
        } else {
            []
        }
        return variables.reduce(into: [:]) { values, variable in
            if let field = variable.iptcField {
                let persisted = sidecar.iptc[field] ?? (canInheritEditorial(field) ? embedded?.iptc[field] : nil)
                let value = (replacements[field] ?? .unchanged).apply(to: persisted)
                if case .text(let text)? = value { values[variable] = text }
                return
            }
            switch variable {
            case .credit: values[variable] = credit
            case .captureYear where dayParts.count == 3: values[variable] = String(dayParts[0])
            case .captureMonth where dayParts.count == 3: values[variable] = String(dayParts[1])
            case .captureDay where dayParts.count == 3: values[variable] = String(dayParts[2])
            case .captureShortDate: values[variable] = shortCaptureDate
            case .captureDate: values[variable] = captureDay
            case .dateSort: values[variable] = captureDay?.replacingOccurrences(of: "-", with: "")
            case .editorialDate(let part): values[variable] = editorialComponent(part, in: editorialDate)
            case .filenameBase: values[variable] = filenameBase
            default: break
            }
        }
    }

    private static func expandFrameReviewTemplateVariables(
        in patch: inout XMPPatch, variables: Set<PhotoMechanicTemplateVariables.Variable>,
        inherited: [PhotoMechanicTemplateVariables.Variable: String], capturePlace: XMPChange<IPTCValue>? = nil,
        capturePlaceFallback: [IPTCField: String]? = nil,
        version: ImageMetadataReaderVersion
    ) throws {
        typealias Variable = PhotoMechanicTemplateVariables.Variable
        guard let style = patch.templateVariableStyle else { return }
        let authored = patch
        var resolved: [Variable: String?] = [:]
        var visiting: [Variable] = []
        var resolvedEditorialFields: [IPTCField: String] = [:]
        var resolvedCredit: String?

        func resolve(_ variable: Variable) throws -> String? {
            if let value = resolved[variable] { return value }
            if let cycle = visiting.firstIndex(of: variable) {
                if authored.usesCaptureLocationForVariables == true || capturePlaceFallback != nil {
                    let fields = visiting[cycle...].compactMap { member -> String? in
                        if member == .credit { return "Credit" }
                        if member.usesEditorialDate { return IPTCField.dateCreated.title }
                        return member.iptcField?.title
                    }
                    throw XMPStoreError.circularIngestFields(Array(Set(fields)).sorted())
                }
                throw XMPStoreError.recursiveTemplateVariable
            }
            visiting.append(variable)
            defer { visiting.removeLast() }

            func expand(_ text: String, field: String) throws -> String {
                try PhotoMechanicTemplateVariables.expand(text, field: field, style: style) { dependency in
                    // A field referring to itself uses its original value, including other parts of the same date.
                    if dependency == variable || (variable.usesEditorialDate && dependency.usesEditorialDate) {
                        return inherited[dependency]
                    }
                    return try resolve(dependency)
                }
            }

            var value = inherited[variable]
            if let field = variable.iptcField, let change = authored.iptc[field] {
                switch change {
                case .set(.text(let text)):
                    value = try expand(text, field: field.title)
                    resolvedEditorialFields[field] = value
                case .clear: value = nil
                default: break
                }
            } else if let member = variable.iptcField?.capturePlaceMember, let capturePlace {
                switch capturePlace {
                case .set(let place):
                    if let text = place.capturePlaceText(member) {
                        value = try expand(text, field: IPTCField.locationCreated.title)
                    } else if let capturePlaceFallback, let field = variable.iptcField {
                        value = capturePlaceFallback[field]
                    }
                case .clear: value = nil
                case .unchanged: break
                }
            } else if variable == .credit {
                switch authored.credit {
                case .set(let text):
                    value = try expand(text, field: "Credit")
                    resolvedCredit = value
                case .clear: value = nil
                case .unchanged: break
                }
            } else if case .editorialDate(let part) = variable, let change = authored.iptc[.dateCreated] {
                switch change {
                case .set(.text(let text)):
                    let date = try resolvedEditorialFields[.dateCreated] ?? expand(text, field: IPTCField.dateCreated.title)
                    resolvedEditorialFields[.dateCreated] = date
                    value = editorialComponent(part, in: date)
                case .clear: value = nil
                default: break
                }
            }
            resolved.updateValue(value, forKey: variable)
            return value
        }

        for variable in variables { _ = try resolve(variable) }
        try patch.expandTemplateVariables(resolved.compactMapValues { $0 }, version: version)
        // Keep the exact values used by other fields, without reinterpreting their substitutions.
        if let resolvedCredit { patch.credit = .set(resolvedCredit) }
        var replacements = patch.iptc
        for (field, value) in resolvedEditorialFields {
            replacements[field] = .set(.text(value))
        }
        patch.iptc = replacements
    }

    private static func editorialComponent(
        _ part: PhotoMechanicTemplateVariables.EditorialDatePart, in date: String?
    ) -> String? {
        guard case .set(let compact) = IPTCLegacyDate.project(date).date else { return nil }
        let year = compact.prefix(4)
        let month = compact.dropFirst(4).prefix(2)
        let day = compact.suffix(2)
        switch part {
        case .date: return month == "00" || day == "00" ? nil : compact
        case .day: return day == "00" ? nil : Int(day).map(String.init)
        case .dayPadded: return day == "00" ? nil : String(day)
        case .month: return month == "00" ? nil : Int(month).map(String.init)
        case .monthPadded: return month == "00" ? nil : String(month)
        case .monthName, .monthNameShort:
            guard let index = Int(month), (1...12).contains(index) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: "en_US_POSIX")
            return (part == .monthName ? calendar.monthSymbols : calendar.shortMonthSymbols)[index - 1]
        case .yearShort: return String(year.suffix(2))
        case .year: return String(year)
        }
    }

    private static func embeddedEditorialDate(in image: URL, metadataReaderVersion: ImageMetadataReaderVersion) -> IPTCValue? {
        if JPEGXMPLayout.hasJPEGExtension(image) {
            let usesOwnership = metadataReaderVersion.usesAuthoritativeJPEGFields
            guard let header = try? JPEGXMPLayout.readHeaderMetadata(
                image, version: metadataReaderVersion.jpegHeaders, usesAuthoritativeLegacyFields: usesOwnership
            ) else { return nil }
            let packet = try? standardJPEGPacket(header.packet, metadataReaderVersion: metadataReaderVersion)
            let date = try? packet?.editorialValue(.dateCreated)
            if usesOwnership, packet?.ownsEditorialField(.dateCreated) == true { return date }
            return date ?? header.legacyEditorial[.dateCreated]
        }
        if metadataReaderVersion != .original, let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion) {
            return packetEditorialDate(container.editorialPacket(from: image, version: metadataReaderVersion), version: metadataReaderVersion)
        }
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let projection = try? readStoredRAWEditorial(stored, version: metadataReaderVersion, requiresReadablePacket: false)
            return projection?.values.iptc[.dateCreated]
        }
        if TIFFCaptureMetadata.mayContainClassicTIFF(image) {
            // ImageIO synthesizes Photoshop DateCreated from EXIF for some RAWs and drops their original offset.
            if metadataReaderVersion.readsTIFFEditorialDate {
                return TIFFCaptureMetadata.readEditorialDate(from: image) {
                    packetEditorialDate($0, version: metadataReaderVersion)
                }?.value
            }
            return packetEditorialDate(TIFFCaptureMetadata.readEditorialPacket(from: image),
                                       version: metadataReaderVersion)
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options),
              let data = CGImageMetadataCreateXMPData(metadata, nil) else { return nil }
        return packetEditorialDate(data as Data, version: metadataReaderVersion)
    }

    private static func packetEditorialDate(_ data: Data?, version: ImageMetadataReaderVersion) -> IPTCValue? {
        guard let data, let packet = try? XMPPacket(data, metadataReaderVersion: version) else { return nil }
        return try? packet.editorialValue(.dateCreated)
    }

    private static func birthTime(in image: URL) -> timespec? {
        var state = stat()
        let result = image.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &state) } ?? -1
        }
        guard result == 0, state.st_mode & S_IFMT == S_IFREG else { return nil }
        return state.st_birthtimespec
    }

    private static func birthClock(in image: URL, timeZone: TimeZone) -> String? {
        birthTime(in: image).flatMap {
            XMPDateCreatedSource.birthClock(seconds: $0.tv_sec, nanoseconds: $0.tv_nsec, in: timeZone)
        }
    }

    private static func birthDay(in image: URL, timeZone: TimeZone) -> String? {
        birthTime(in: image).flatMap {
            XMPDateCreatedSource.birthDay(seconds: $0.tv_sec, nanoseconds: $0.tv_nsec, in: timeZone)
        }
    }

    public func save(_ metadata: XMPMetadata, to sidecar: URL, expected: XMPVersion) throws -> XMPSnapshot {
        let directory = try MetadataFileDirectory(sidecar)
        let current = try directory.checked(expected)
        let packet = try XMPPacket(current.data)
        let original = try packet.metadata()
        return try write(
            XMPPatch(from: original, to: metadata),
            packet: packet,
            before: original,
            directory: directory,
            current: current
        ).snapshot
    }

    public func apply(
        _ patch: XMPPatch, to sidecar: URL, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current
    ) throws -> XMPSnapshot {
        try applyWithSidecarRevision(
            patch, to: sidecar, expected: expected, sourceFiles: sourceFiles,
            inheritingKeywordsFrom: image, fixedDateTimeZone: fixedDateTimeZone
        ).snapshot
    }

    /// Also returns the scan revision of the file read back by the writer.
    public func applyWithSidecarRevision(
        _ patch: XMPPatch, to sidecar: URL, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current
    ) throws -> (snapshot: XMPSnapshot, sidecarRevision: String?) {
        let directory = try MetadataFileDirectory(sidecar)
        let current = try directory.checked(expected)
        let packet = try XMPPacket(current.data)
        let sources = Self.sidecarSources(sourceFiles, including: image)
        try Self.requireCurrentSources(sources)
        let before = try packet.metadata()
        let effectivePatch = try Self.resolveSidecarPatch(
            patch.resolvingToday(in: fixedDateTimeZone), packet: packet, before: before,
            image: image, timeZone: fixedDateTimeZone
        )
        let creators = try Self.inheritedJPEGCreators(
            for: effectivePatch.creator, into: packet, sidecar: sidecar, sources: sources
        )
        let saved = try write(
            effectivePatch, packet: packet, before: before, directory: directory, current: current,
            sourceFiles: sources, creatorSequence: creators
        )
        let revision = saved.state.map { PhotoFile(url: sidecar, kind: .xmp, fileState: $0).revision }
        return (saved.snapshot, revision)
    }

    public func planSidecarWrite(
        _ patch: XMPPatch, to sidecar: URL, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current,
        locale: Locale = .current, calendar: Calendar = .current, requiresExistingSidecar: Bool = false,
        validatingCapture: PhotoCapture? = nil, includePreview: Bool = false,
        prepareReplacement: Bool = false, expectedSidecarVersion: XMPVersion? = nil
    ) throws -> XMPSidecarWritePlan {
        try planSidecarWrite(
            patch, to: sidecar, sourceFiles: sourceFiles, inheritingKeywordsFrom: image,
            fixedDateTimeZone: fixedDateTimeZone, locale: locale, calendar: calendar,
            requiresExistingSidecar: requiresExistingSidecar, validatingCapture: validatingCapture,
            includePreview: includePreview, prepareReplacement: prepareReplacement, creatorSequence: nil,
            expectedSidecarVersion: expectedSidecarVersion
        )
    }

    public func planEditorialMetadataPaste(
        _ snapshot: EditorialMetadataSnapshot, to capture: PhotoCapture, expectedSidecarVersion: XMPVersion? = nil
    ) throws -> XMPSidecarWritePlan {
        try planSidecarWrite(
            snapshot.replacement, to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind.isImage },
            inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: .current, locale: .current, calendar: .current,
            requiresExistingSidecar: capture.files.contains { $0.kind == .xmp }, validatingCapture: capture,
            includePreview: false, prepareReplacement: true, creatorSequence: snapshot.creators,
            expectedSidecarVersion: expectedSidecarVersion
        )
    }

    public func planCaptureWrite(
        _ patch: XMPPatch, to capture: PhotoCapture, policy: MetadataWritePolicy,
        fixedDateTimeZone: TimeZone = .current, locale: Locale = .current, calendar: Calendar = .current,
        expectedSidecarVersion: XMPVersion? = nil
    ) throws -> CaptureMetadataWritePlan {
        try planCaptureWrite(
            patch, to: capture, policy: policy, fixedDateTimeZone: fixedDateTimeZone, locale: locale,
            calendar: calendar, creatorSequence: nil, expectedSidecarVersion: expectedSidecarVersion
        )
    }

    /// A selective paste supplies the checked fields as literal replacements, including any edits.
    /// An unchecked creator leaves the destination's entire byline alone.
    public func planCaptureEditorialPaste(
        _ snapshot: EditorialMetadataSnapshot, fields: XMPPatch? = nil, to capture: PhotoCapture, policy: MetadataWritePolicy,
        expectedSidecarVersion: XMPVersion? = nil
    ) throws -> CaptureMetadataWritePlan {
        var patch = fields ?? snapshot.replacement
        let creators: [String]?
        switch fields?.creator {
        case nil: creators = snapshot.creators
        case .unchanged: creators = nil
        case .set(let first) where !first.isEmpty: creators = [first] + snapshot.creators.dropFirst()
        case .set, .clear: creators = []
        }
        patch.creator = .unchanged
        return try planCaptureWrite(
            patch, to: capture, policy: policy, fixedDateTimeZone: .current, locale: .current,
            calendar: .current, creatorSequence: creators, expectedSidecarVersion: expectedSidecarVersion,
            literalPaste: true
        )
    }

    /// Plan an explicitly requested transfer from the stored JPEG metadata to its paired capture.
    /// This reads the bounded JPEG header and never treats ImageIO's synthesized EXIF attribution as JPEG editorial data.
    public func planPairedJPEGMetadataImport(
        _ mode: PairedJPEGMetadataImportMode, to capture: PhotoCapture, policy: MetadataWritePolicy
    ) throws -> PairedJPEGMetadataImportPlan {
        guard !capture.hasAmbiguousCompanions, capture.primary.kind == .raw,
              let jpeg = capture.raster, JPEGXMPLayout.hasJPEGExtension(jpeg.url) else {
            throw XMPStoreError.invalidLocation
        }
        try Task.checkCancellation()
        let sources = [capture.primary, jpeg]
        try Self.requireCurrentSources(sources)
        let requiresExistingSidecar = capture.files.contains { $0.kind == .xmp }
        let current = try reviewSidecarContents(for: ReviewMetadataSources(capture))
        let destination = try XMPPacket(current.data)
        let sidecar = try destination.snapshot(version: current.version)
        let raw = try Self.readEmbeddedReviewProjection(capture.primary.url)
        let rawSources = ReviewMetadataSources(sidecar: nil, primary: capture.primary.url, pairedRaster: nil)
        let rawMarks = try resolveReviewMarks(from: rawSources, sidecar: nil, readsLabel: true,
                                              primaryTIFFPacket: raw.tiffPacket, primaryNativeImage: raw.nativeImage)
        var rawValues = raw.values
        rawMarks.apply(to: &rawValues)
        let existing = destination.overlay(sidecar, on: rawValues)
        let rawPacket: XMPPacket?
        if let stored = raw.tiffPacket {
            rawPacket = stored
        } else if let container = BMFFCaptureMetadata(image: capture.primary.url) {
            rawPacket = try Self.storedContainerEditorial(container, image: capture.primary.url, includesAttribution: false).packet
        } else if let metadata = raw.nativeImage.metadata, let data = CGImageMetadataCreateXMPData(metadata, nil) {
            rawPacket = try? XMPPacket(data as Data)
        } else {
            rawPacket = nil
        }

        let (header, source) = try Self.readStoredJPEGEditorial(jpeg.url)
        let stored = try source?.metadata(normalizesEmptyLabel: false, forEmbedding: true) ?? XMPMetadata()
        let jpegImage = NativeReviewImage(jpeg.url)
        let legacy = try Self.readAuthoritativeJPEGValues(
            header, packet: source, nativeImage: jpegImage, metadataReaderVersion: .current, inheriting: nil,
            physicallyStoredOnly: true
        )
        let storedCreators = try source?.creatorSequenceForEmbedding()
        var legacyCreators = header.legacyCreators
        if storedCreators == nil, legacyCreators.isEmpty, let count = header.legacyImageIORecordCounts[80] {
            let iptc = jpegImage.properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
            let names = Self.imageIOStrings(iptc[kCGImagePropertyIPTCByline as String]).filter { !$0.isEmpty }
            if names.count == count, names.first == legacy.creator { legacyCreators = names }
        }
        let imageCreators = (storedCreators ?? legacyCreators).filter { !$0.isEmpty }
        let imageLanguages = try source?.languagesForEmbedding() ?? []
        let destinationLanguages = try destination.languagesForEmbedding()
        let primaryLanguages = (try? rawPacket?.languagesForEmbedding()) ?? []
        try Self.requireCurrentSources(sources)
        try Task.checkCancellation()

        var patch = XMPPatch()
        var changes: [PairedJPEGMetadataImportPlan.Change] = []
        var creators: [String]?
        var fractionalRating: String?
        var languages: [SavedLanguageProperty] = []

        func permits(_ key: XMPProperty, before: String?) -> Bool {
            mode == .overwritePopulated || (before == nil && !destination.owns(key) && rawPacket?.owns(key) != true)
        }
        func select<T>(_ key: XMPProperty, _ storedValue: T?, _ legacyValue: T?) -> T? {
            source?.owns(key) == true ? storedValue : legacyValue
        }
        func accept(_ field: String, before: String?, after: String?, includeEqual: Bool = false) -> Bool {
            guard let after, !after.isEmpty, includeEqual || before != after else { return false }
            changes.append(.init(field: field, before: before, after: after))
            return true
        }
        func localizedText(_ field: SavedLanguageProperty) -> String {
            field.entries.map { $0.identifier == "x-default" ? $0.value : "[\($0.language)] \($0.value)" }.joined(separator: "\n")
        }
        func importLanguages(
            _ field: SavedLanguageProperty.Field, title: String, before: String?
        ) -> Bool {
            guard let stored = imageLanguages.first(where: { $0.field == field }) else { return false }
            var entries = stored.entries.filter { !$0.value.isEmpty }
            guard !entries.isEmpty else { return true }
            let previous = destinationLanguages.first(where: { $0.field == field })
                ?? (destination.owns(field.key) ? nil : primaryLanguages.first(where: { $0.field == field }))
            var previousEntries = previous?.entries ?? []
            if let before, !previousEntries.contains(where: { $0.identifier == "x-default" }) {
                previousEntries.insert(.init(language: "x-default", value: before), at: 0)
            }
            var updatedEntries = previousEntries
            for entry in entries {
                if let index = updatedEntries.firstIndex(where: { $0.identifier == entry.identifier }) {
                    updatedEntries[index] = .init(language: updatedEntries[index].language, value: entry.value)
                } else {
                    updatedEntries.append(entry)
                }
            }
            guard previousEntries != updatedEntries else { return true }
            if !destination.owns(field.key), !entries.contains(where: { $0.identifier == "x-default" }),
               let originalDefault = previousEntries.first(where: { $0.identifier == "x-default" }) {
                // Adding an XMP language alternative takes ownership of the field. Preserve the
                // inherited default so the new sidecar does not hide it.
                entries.insert(originalDefault, at: 0)
            }
            let previousText = previousEntries.isEmpty ? before : localizedText(.init(field: field, entries: previousEntries))
            let updatedText = localizedText(.init(field: field, entries: updatedEntries))
            if accept(title, before: previousText, after: updatedText, includeEqual: true) {
                languages.append(.init(field: field, entries: entries, preservesDefault: true))
            }
            return true
        }

        if permits(.rating, before: existing.ratingText),
           accept("Rating", before: existing.ratingText, after: stored.ratingText) {
            if let rating = stored.rating { patch.rating = .set(rating) }
            fractionalRating = stored.fractionalRating
        }
        if permits(.label, before: existing.label ?? rawMarks.portableLabel),
           accept("Color Label", before: existing.label, after: stored.label), let label = stored.label {
            patch.label = .set(label)
        }
        if permits(.creator, before: existing.creator), !imageCreators.isEmpty {
            let oldCreators = try destination.creatorSequenceForEmbedding()
                ?? ((try? rawPacket?.creatorSequenceForEmbedding()) ?? existing.creator.map { [$0] })
            if oldCreators != imageCreators,
               accept("Byline", before: oldCreators?.joined(separator: ", "), after: imageCreators.joined(separator: ", "),
                      includeEqual: true) {
                creators = imageCreators
            }
        }
        if permits(.keywords, before: existing.keywords.isEmpty ? nil : existing.keywords.joined(separator: ", ")) {
            let keywords = source?.owns(.keywords) == true ? stored.keywords : legacy.keywords
            if !keywords.isEmpty, keywords != existing.keywords,
               accept("Keywords", before: existing.keywords.isEmpty ? nil : existing.keywords.joined(separator: ", "),
                      after: keywords.joined(separator: ", "), includeEqual: true) {
                patch.keywords = .replace(keywords)
            }
        }
        let textFields: [(String, XMPProperty, String?, String?, String?, WritableKeyPath<XMPPatch, XMPChange<String>>, SavedLanguageProperty.Field?)] = [
            ("Caption", .caption, existing.caption, stored.caption, legacy.caption, \.caption, .caption),
            ("Headline", .headline, existing.headline, stored.headline, legacy.headline, \.headline, nil),
            ("Credit", .credit, existing.credit, stored.credit, legacy.credit, \.credit, nil),
            ("Copyright", .copyright, existing.copyright, stored.copyright, legacy.copyright, \.copyright, .copyright)
        ]
        for (title, key, before, storedValue, legacyValue, field, languageField) in textFields where permits(key, before: before) {
            if let languageField, importLanguages(languageField, title: title, before: before) { continue }
            if let value = select(key, storedValue, legacyValue), accept(title, before: before, after: value) {
                patch[keyPath: field] = .set(value)
            }
        }
        for field in IPTCField.allCases {
            let before = existing.iptc[field]
            let owns = destination.ownsEditorialField(field) || rawPacket?.ownsEditorialField(field) == true
            guard mode == .overwritePopulated || (before == nil && !owns) else { continue }
            if field == .photoMechanicColorClass, mode == .fillMissing,
               existing.label != nil || destination.owns(.label) || rawPacket?.owns(.label) == true
                || rawMarks.portableLabel != nil { continue }
            if field.kind == .localizedText,
               importLanguages(.editorial(field), title: field.title, before: before.map(Self.pairedImportText)) { continue }
            let candidate = source?.ownsEditorialField(field) == true ? stored.iptc[field] : legacy.iptc[field]
            if let candidate, candidate != before,
               accept(field.title, before: before.map(Self.pairedImportText),
                      after: Self.pairedImportText(candidate), includeEqual: true) {
                patch.iptc[field] = .set(candidate)
            }
        }

        // The JPEG already holds the imported values. Only an opted-in RAW needs a projection.
        let targets = policy.projectionTargets(in: capture).filter { $0.kind == .raw }
        let write = try planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: sources, inheritingKeywordsFrom: capture.primary,
            fixedDateTimeZone: .current, locale: .current, calendar: .current, requiresExistingSidecar: requiresExistingSidecar,
            validatingCapture: capture, includePreview: false, prepareReplacement: true, creatorSequence: creators,
            expectedSidecarVersion: sidecar.version, preparesProjection: !targets.isEmpty || !policy.writesSidecar,
            fractionalRating: fractionalRating, localized: languages, preservesKeywordEntries: true
        )
        let plan = try captureWritePlan(write, targets: targets, capture: capture, policy: policy)
        return PairedJPEGMetadataImportPlan(write: plan, patch: patch, changes: changes)
    }

    private static func pairedImportText(_ value: IPTCValue) -> String {
        switch value {
        case .text(let text): text
        case .list(let entries): entries.filter { !$0.isEmpty }.joined(separator: ", ")
        case .records(let records):
            records.map { record in
                record.fields.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { key, value in
                    let text = pairedImportText(value)
                    return text.isEmpty ? nil : "\(key.title): \(text)"
                }.joined(separator: " · ")
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private func planCaptureWrite(
        _ patch: XMPPatch, to capture: PhotoCapture, policy: MetadataWritePolicy,
        fixedDateTimeZone: TimeZone, locale: Locale, calendar: Calendar, creatorSequence: [String]?,
        expectedSidecarVersion: XMPVersion?, literalPaste: Bool = false
    ) throws -> CaptureMetadataWritePlan {
        ReviewTrace.record("metadata_plan_begin")
        defer { ReviewTrace.record("metadata_plan_end") }
        let targets = policy.projectionTargets(in: capture)
        let plan = try planSidecarWrite(
            Self.captureClears(in: patch), to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind.isImage },
            inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: fixedDateTimeZone, locale: locale, calendar: calendar,
            requiresExistingSidecar: capture.files.contains { $0.kind == .xmp }, validatingCapture: capture,
            includePreview: false, prepareReplacement: literalPaste || !policy.writesSidecar,
            creatorSequence: creatorSequence,
            expectedSidecarVersion: expectedSidecarVersion, preparesProjection: !targets.isEmpty || !policy.writesSidecar,
            preservesInheritedCreators: !literalPaste, preservesKeywordEntries: literalPaste
        )
        return try captureWritePlan(plan, targets: targets, capture: capture, policy: policy)
    }

    private func captureWritePlan(
        _ sidecarWrite: XMPSidecarWritePlan, targets: [PhotoFile], capture: PhotoCapture, policy: MetadataWritePolicy
    ) throws -> CaptureMetadataWritePlan {
        if policy.writesSidecar {
            return CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, mode: .sidecar(targets: targets))
        }
        guard let recipe = sidecarWrite.prepared?.projection, !recipe.isEmpty else {
            return CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, mode: .verifyImageOnly)
        }
        guard targets.contains(capture.primary) else {
            throw XMPStoreError.requiresAuthoritativeEmbedding(capture.primary.url.pathExtension)
        }
        let directory = try Self.reviewedDirectory(for: sidecarWrite)
        let contents = try directory.checked(sidecarWrite.expectedVersion)
        try Self.validateEmbeddedAuthority(recipe, sidecar: XMPPacket(contents.data))
        let projections = try targets.map { image in
            _ = try Self.renderMetadataProjection(recipe, in: image.url, requiresWritableTarget: true,
                                                  verifiesAuthority: image == capture.primary)
            return CaptureMetadataProjection(image: image, sidecar: sidecarWrite.sidecar,
                                             sidecarVersion: sidecarWrite.expectedVersion, recipe: recipe)
        }
        return CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, mode: .embedImages(projections))
    }

    public func validate(_ plan: CaptureMetadataWritePlan) throws {
        try validate(plan.sidecarWrite)
        if let capture = plan.sidecarWrite.validatingCapture, try PhotoLibrary.captureGroupHasChanged(capture) {
            throw XMPStoreError.sourceChanged
        }
    }

    public func applyCaptureSidecar(
        _ plan: CaptureMetadataWritePlan, recordingChanges: MetadataChangeRecorder? = nil,
        beforeSidecarPublish: (@Sendable ([CaptureMetadataProjection]) throws -> Void)? = nil
    ) throws -> CaptureMetadataSidecarResult {
        ReviewTrace.record("sidecar_apply_begin")
        defer { ReviewTrace.record("sidecar_apply_end") }
        guard case .sidecar(let targets) = plan.mode else {
            throw XMPStoreError.requiresAuthoritativeEmbedding(plan.sidecarWrite.image?.url.pathExtension ?? "")
        }
        do {
            if let capture = plan.sidecarWrite.validatingCapture, try PhotoLibrary.captureGroupHasChanged(capture) {
                throw XMPStoreError.sourceChanged
            }
        } catch {
            throw XMPSidecarWriteFailure(publication: .notPublished, underlyingError: error, intendedVersion: nil)
        }
        func projections(for recipe: MetadataProjectionRecipe?, version: XMPVersion) -> [CaptureMetadataProjection] {
            guard let recipe, !recipe.isEmpty else { return [] }
            return targets.map {
                CaptureMetadataProjection(image: $0, sidecar: plan.sidecar, sidecarVersion: version, recipe: recipe)
            }
        }
        let result = try applySidecar(plan.sidecarWrite, recordingChanges: recordingChanges) { recipe, version in
            guard let beforeSidecarPublish else { return }
            let pending = projections(for: recipe, version: version)
            if !pending.isEmpty { try beforeSidecarPublish(pending) }
        }
        return CaptureMetadataSidecarResult(
            snapshot: result.snapshot, previousSidecar: result.previousSidecar, sidecarFile: result.sidecarFile,
            projections: projections(for: result.projection, version: result.snapshot.version),
            imageOnlyCapture: nil, imageFilesChanged: false
        )
    }

    private func planSidecarWrite(
        _ patch: XMPPatch, to sidecar: URL, sourceFiles: [PhotoFile], inheritingKeywordsFrom image: PhotoFile?,
        fixedDateTimeZone: TimeZone, locale: Locale, calendar: Calendar, requiresExistingSidecar: Bool,
        validatingCapture: PhotoCapture?, includePreview: Bool, prepareReplacement: Bool, creatorSequence: [String]?,
        expectedSidecarVersion: XMPVersion?, preparesProjection: Bool = false, preservesInheritedCreators: Bool = false,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = [], preservesKeywordEntries: Bool? = nil
    ) throws -> XMPSidecarWritePlan {
        try Task.checkCancellation()
        let sources = Self.sidecarSources(sourceFiles, including: image)
        try Self.requireCurrentSources(sources)
        let directory = try MetadataFileDirectory(sidecar)
        let folderIdentity = try directory.identity()
        if let validatingCapture {
            let reviewedSidecar = validatingCapture.sidecar
            guard !validatingCapture.hasAmbiguousCompanions, reviewedSidecar.lastPathComponent == sidecar.lastPathComponent else {
                throw XMPStoreError.sourceChanged
            }
            if reviewedSidecar != sidecar, try MetadataFileDirectory(reviewedSidecar).identity() != folderIdentity {
                throw XMPStoreError.sourceChanged
            }
        }
        let preparesReplacement = includePreview || prepareReplacement
        let current = try directory.read(keepingData: preparesReplacement)
        if requiresExistingSidecar && !current.version.exists { throw XMPStoreError.sourceChanged }
        if let expectedSidecarVersion, current.version != expectedSidecarVersion { throw XMPStoreError.conflict }
        let patch = patch.resolvingToday(in: fixedDateTimeZone)
        var prepared: PreparedSidecarWrite?
        var preview: XMPSidecarWritePreview?
        // An exact literal paste to a missing sidecar doesn't inherit from the target.
        let reusableCreators = !includePreview && !preparesProjection && !current.version.exists &&
            fractionalRating == nil && localized.isEmpty ? creatorSequence : nil
        if let reusableCreators, let cached = emptyEditorialPasteCache,
           cached.patch == patch, cached.creators == reusableCreators {
            prepared = cached.write
        } else if preparesReplacement {
            let packet = try XMPPacket(current.data)
            let before = try packet.snapshot(version: current.version)
            let embedded = try includePreview ? previewEmbeddedMetadata(before: before, image: image, sources: sources) : nil
            let base = embedded ?? XMPMetadata()
            let beforeValues = includePreview ? packet.overlay(before, on: base) : nil
            let creators = try creatorSequence ?? (preservesInheritedCreators
                ? Self.inheritedJPEGCreators(for: patch.creator, into: packet, sidecar: sidecar, sources: sources) : nil)
            let write = try Self.prepareSidecarWrite(
                patch, packet: packet, before: before, image: image, timeZone: fixedDateTimeZone,
                locale: locale, calendar: calendar, creatorSequence: creators,
                preparesProjection: preparesProjection, preservesKeywordEntries: preservesKeywordEntries ?? (creatorSequence != nil),
                fractionalRating: fractionalRating, localized: localized
            )
            if let beforeValues {
                let after = write.replacement?.snapshot ?? before
                preview = XMPSidecarWritePreview(
                    // The prepared write has updated the parsed packet used to project the after state.
                    before: beforeValues, after: packet.overlay(after, on: base),
                    sidecarBefore: before, sidecarAfter: after, embedded: embedded, willWrite: write.replacement != nil
                )
            }
            prepared = write
            if let reusableCreators { emptyEditorialPasteCache = (patch, reusableCreators, write) }
        }
        if preparesReplacement { try Self.requireCurrentSources(sources) }
        try Task.checkCancellation()
        return XMPSidecarWritePlan(
            sidecar: sidecar, expectedVersion: current.version, preview: preview, folderIdentity: folderIdentity,
            patch: patch, sources: sources, image: image, fixedDateTimeZone: fixedDateTimeZone, locale: locale,
            calendar: calendar, validatingCapture: validatingCapture, prepared: prepared,
            preparesProjection: preparesProjection, preservesInheritedCreators: preservesInheritedCreators
        )
    }

    /// Checks a reviewed target without resolving metadata or creating a file.
    public func validate(_ plan: XMPSidecarWritePlan) throws {
        try Task.checkCancellation()
        let directory = try Self.reviewedDirectory(for: plan)
        _ = try directory.checked(plan.expectedVersion, keepingData: false)
        try Self.requireCurrentSources(plan.sources)
        try Task.checkCancellation()
    }

    public func apply(_ plan: XMPSidecarWritePlan) throws -> XMPSnapshot {
        try applyWithSidecarRevision(plan).snapshot
    }

    public func applyWithSidecarRevision(_ plan: XMPSidecarWritePlan) throws -> (snapshot: XMPSnapshot, sidecarRevision: String?) {
        let result = try applySidecar(plan)
        return (result.snapshot, result.sidecarFile?.revision)
    }

    private func applySidecar(
        _ plan: XMPSidecarWritePlan, recordingChanges: MetadataChangeRecorder? = nil,
        beforePublishProjection: ((MetadataProjectionRecipe, XMPVersion) throws -> Void)? = nil
    ) throws -> (snapshot: XMPSnapshot, previousSidecar: PhotoFile?, sidecarFile: PhotoFile?,
                 projection: MetadataProjectionRecipe?) {
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        var intendedVersion: XMPVersion?
        do {
            try Task.checkCancellation()
            let directory = try Self.reviewedDirectory(for: plan)
            let current = try directory.checked(plan.expectedVersion, keepingData: plan.prepared == nil || recordingChanges != nil)
            let previous = current.state.map { PhotoFile(url: plan.sidecar, kind: .xmp, fileState: $0) }
            try Self.requireCurrentSources(plan.sources)
            let prepared: PreparedSidecarWrite
            let canReuse = !current.version.exists && Self.isSourceIndependentSidecarPatch(plan.patch)
            if let planned = plan.prepared {
                prepared = planned
            } else if canReuse, let cached = emptyLiteralSidecarCache,
                      cached.patch == plan.patch, cached.preparesProjection == plan.preparesProjection {
                prepared = cached.write
            } else {
                let packet = try XMPPacket(current.data)
                let before = try packet.snapshot(version: current.version)
                let creators = try plan.preservesInheritedCreators
                    ? Self.inheritedJPEGCreators(for: plan.patch.creator, into: packet, sidecar: plan.sidecar, sources: plan.sources)
                    : nil
                prepared = try Self.prepareSidecarWrite(
                    plan.patch, packet: packet, before: before, image: plan.image, timeZone: plan.fixedDateTimeZone,
                    locale: plan.locale, calendar: plan.calendar, creatorSequence: creators,
                    preparesProjection: plan.preparesProjection, preservesKeywordEntries: false
                )
                if canReuse { emptyLiteralSidecarCache = (plan.patch, plan.preparesProjection, prepared) }
            }
            try Task.checkCancellation()
            guard let replacement = prepared.replacement else {
                try Self.requireCurrentSources(plan.sources)
                if let projection = prepared.projection, let beforePublishProjection {
                    try beforePublishProjection(projection, current.version)
                    _ = try directory.checked(current.version, keepingData: false)
                }
                return (prepared.before, previous, previous, prepared.projection)
            }
            let history = recordingChanges?.prepare(from: current.data, to: replacement.data)
            let saved = try directory.publish(
                replacement.data, replacing: current, keepingData: false,
                didPublish: { publication = .uncertain },
                didRestoreDisplacedVersion: { publication = .notPublished }, afterExchange: afterExchange,
                beforeExchange: { version in
                    intendedVersion = version
                    try recordingChanges?.batch?.checkpoint(plan.sidecar, parent: plan.folderIdentity, kind: .sidecar,
                                                             before: current.version, intended: version, delta: history)
                    if let projection = prepared.projection { try beforePublishProjection?(projection, version) }
                }
            ) { [beforePublish] in
                try beforePublish?()
                _ = try Self.reviewedDirectory(for: plan)
                try Self.requireCurrentSources(plan.sources)
                if let capture = plan.validatingCapture, try PhotoLibrary.captureGroupHasChanged(capture) {
                    throw XMPStoreError.sourceChanged
                }
            }
            _ = try Self.reviewedDirectory(for: plan)
            try Self.requireCurrentSources(plan.sources)
            let verified = replacement.snapshot
            let snapshot = XMPSnapshot(
                metadata: verified.metadata, version: saved.version, hasExplicitKeywords: verified.hasExplicitKeywords,
                hasExplicitLabel: verified.hasExplicitLabel
            )
            let published = saved.state.map { PhotoFile(url: plan.sidecar, kind: .xmp, fileState: $0) }
            if let history, let recordingChanges {
                recordingChanges.record(MetadataFileChange(url: plan.sidecar, before: current, after: saved,
                                                            kind: .sidecar, identity: plan.folderIdentity, bytes: history))
            }
            return (snapshot, previous, published, prepared.projection)
        } catch {
            throw XMPSidecarWriteFailure(publication: publication, underlyingError: error, intendedVersion: intendedVersion)
        }
    }

    private static func reviewedDirectory(for plan: XMPSidecarWritePlan) throws -> MetadataFileDirectory {
        let directory = try MetadataFileDirectory(plan.sidecar)
        guard try directory.identity() == plan.folderIdentity else { throw XMPStoreError.conflict }
        return directory
    }

    private static func isSourceIndependentSidecarPatch(_ patch: XMPPatch) -> Bool {
        if case .append = patch.keywords { return false }
        return patch.creator == .unchanged && patch.captionPlacement == nil && patch.dateCreatedSource == nil
            && patch.templateVariableStyle == nil && patch.iptcAppends.isEmpty && patch.supplementalCategoryEdits.isEmpty
            && patch.captureTemplateContext == nil
    }

    private static func sidecarSources(_ files: [PhotoFile], including image: PhotoFile?) -> [PhotoFile] {
        guard let image, !files.contains(image) else { return files }
        return files + [image]
    }

    private static func inheritedJPEGCreators(
        for change: XMPChange<String>, into packet: XMPPacket, sidecar: URL, sources: [PhotoFile]
    ) throws -> [String]? {
        guard change != .unchanged, sources.count == 1, let image = sources.first, image.kind == .raster,
              image.url.deletingLastPathComponent().standardizedFileURL.path
                  == sidecar.deletingLastPathComponent().standardizedFileURL.path,
              image.url.deletingPathExtension().lastPathComponent.lowercased()
                  == sidecar.deletingPathExtension().lastPathComponent.lowercased(),
              try !packet.hasExplicitCreator(),
              let header = try? JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true) else {
            return nil
        }
        guard !header.hasPhotoshopXMP else { throw XMPProperty.creator.unsupported }
        if let stored = header.packet {
            guard let storedPacket = try standardJPEGPacket(stored) else { throw XMPProperty.creator.unsupported }
            if try storedPacket.hasExplicitCreator() {
                return try replacingFirstJPEGCreator(change, in: storedPacket.creatorSequenceForEmbedding() ?? [])
            }
        }
        return try replacingFirstJPEGCreator(change, in: header.legacyCreators)
    }

    private static func replacingFirstJPEGCreator(_ change: XMPChange<String>, in authors: [String]) throws -> [String]? {
        guard authors.count > 1, authors.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) }) else {
            return nil
        }
        guard case .set(let first) = change, !first.isEmpty else {
            throw XMPStoreError.unsupportedLegacyIPTC("creator")
        }
        guard first.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) else { throw XMPStoreError.invalidText }
        return [first] + authors.dropFirst()
    }

    private static func requireCurrentSources(_ files: [PhotoFile]) throws {
        guard files.allSatisfy({ $0.isCurrent() }) else { throw XMPStoreError.sourceChanged }
    }

    private static func resolveSidecarPatch(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPMetadata, image: PhotoFile?, timeZone: TimeZone,
        locale: Locale = .current, calendar: Calendar = .current
    ) throws -> XMPPatch {
        try resolvingTemplateActions(
            in: patch, packet: packet, before: before, sourceImage: image?.url,
            fixedDateBirthClock: { image.flatMap { Self.birthClock(in: $0.url, timeZone: timeZone) } },
            variableCaptureDayFallback: { image.flatMap { Self.birthDay(in: $0.url, timeZone: timeZone) } },
            locale: locale, calendar: calendar, prefersNikonReviewCaption: true
        )
    }

    private static func prepareSidecarWrite(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPSnapshot, image: PhotoFile?, timeZone: TimeZone,
        locale: Locale, calendar: Calendar, creatorSequence: [String]? = nil,
        preparesProjection: Bool = false, preservesKeywordEntries: Bool? = nil,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = []
    ) throws -> PreparedSidecarWrite {
        let resolved = try resolveSidecarPatch(
            patch, packet: packet, before: before.metadata, image: image, timeZone: timeZone, locale: locale, calendar: calendar
        )
        let replacement = try replacementPacket(
            resolved, packet: packet, before: before, fractionalRating: fractionalRating,
            creatorSequence: creatorSequence, localized: localized,
            preservesKeywordEntries: preservesKeywordEntries ?? (creatorSequence != nil)
        )
        let projection = preparesProjection
            ? resolvedProjection(resolved, snapshot: replacement?.snapshot ?? before, creatorSequence: creatorSequence,
                                 readerVersion: .current, fractionalRating: fractionalRating, localized: localized)
            : nil
        return PreparedSidecarWrite(before: before, replacement: replacement, projection: projection)
    }

    private func previewEmbeddedMetadata(
        before: XMPSnapshot, image: PhotoFile?, sources: [PhotoFile]
    ) throws -> XMPMetadata? {
        guard let image, let projection = try? Self.readEmbeddedReviewProjection(image.url) else {
            try Task.checkCancellation()
            return nil
        }
        var embedded = projection.values
        let pairedRaster = image.kind == .raw ? sources.first(where: { $0.kind == .raster })?.url : nil
        let readSources = ReviewMetadataSources(sidecar: nil, primary: image.url, pairedRaster: pairedRaster)
        if let marks = try? resolveReviewMarks(from: readSources, sidecar: nil, readsLabel: !before.hasExplicitLabel,
                                               primaryTIFFPacket: projection.tiffPacket, primaryNativeImage: projection.nativeImage) {
            marks.apply(to: &embedded)
            embedded.label = before.hasExplicitLabel ? projection.values.label : marks.label
        }
        try Task.checkCancellation()
        return embedded
    }

    /// Reads the writable XMP packet and captures the entire JPEG revision.
    public func readJPEG(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .jpeg)
    }

    /// Embeds XMP and synchronizes the same authored fields in supported legacy JPEG IPTC.
    public func embedJPEG(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .jpeg, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    /// Reads the conventional top-level XMP packet from a supported classic DNG.
    public func readDNG(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .dng)
    }

    /// Appends a new XMP packet and IFD0, keeping the existing DNG payload at its original offsets.
    public func embedDNG(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .dng, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    /// Reads the writable top-level packet and captures the entire revision of a supported Sony ARW.
    public func readARW(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .arw)
    }

    /// Embeds XMP in a supported Sony ARW while retaining the sensor and camera data at their original offsets.
    public func embedARW(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .arw, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    /// Embeds a saved sidecar into a supported image while checking the selected revision.
    /// Returns the original image revision when no metadata changes.
    public func embedSavedMetadata(
        from sidecar: URL, in image: PhotoFile, sourceFiles: [PhotoFile] = [],
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> PhotoFile {
        try embedSavedMetadata(from: sidecar, in: image, sourceFiles: sourceFiles, willExchange: willExchange,
                               validatingCapture: nil, didPublish: nil, didRestoreDisplacedVersion: nil)
    }

    public func embedSavedMetadata(
        to image: PhotoFile, capture: PhotoCapture, recordingChanges: MetadataChangeRecorder? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> PhotoFile {
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        do {
            let sources = capture.files.filter { $0.kind.isImage && $0 != image }
            return try embedSavedMetadata(from: capture.sidecar, in: image, sourceFiles: sources, willExchange: willExchange,
                                          validatingCapture: capture, didPublish: { publication = .uncertain },
                                          didRestoreDisplacedVersion: { publication = .notPublished }, recordingChanges: recordingChanges)
        } catch {
            throw MetadataProjectionWriteFailure(publication: publication, underlyingError: error)
        }
    }

    private func embedSavedMetadata(
        from sidecar: URL, in image: PhotoFile, sourceFiles: [PhotoFile],
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)?, validatingCapture: PhotoCapture?,
        didPublish: (() -> Void)?, didRestoreDisplacedVersion: (() -> Void)?,
        recordingChanges: MetadataChangeRecorder? = nil
    ) throws -> PhotoFile {
        guard let format = MetadataEmbeddingFormat(image: image) else { throw XMPStoreError.invalidLocation }
        let kind = MetadataFileDirectory.Kind(format)
        try Task.checkCancellation()
        let sidecarContents = try MetadataFileDirectory(sidecar).read()
        try Task.checkCancellation()
        guard let (patch, fields) = try Self.savedEmbedding(sidecarContents.data) else { return image }
        return try embedImageXMP(patch, in: image, kind: kind, expected: nil, sourceFiles: sourceFiles,
                                 expectedSidecar: (sidecar, sidecarContents.version), savedFields: fields,
                                 willExchange: willExchange, validatingCapture: validatingCapture,
                                 didPublish: didPublish, didRestoreDisplacedVersion: didRestoreDisplacedVersion,
                                 recordingChanges: recordingChanges).image
    }

    /// Renders a reviewed saved sidecar into a deliverable without exchanging the source JPEG.
    static func renderSavedJPEGMetadata(
        from sidecar: URL, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> Data? {
        try planSavedJPEGMetadata(from: sidecar, in: image, readerVersion: readerVersion).bytes
    }

    static func planSavedJPEGMetadata(
        from sidecar: URL, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion
    ) throws -> (bytes: Data?, projection: MetadataProjectionRecipe?) {
        let directory = try MetadataFileDirectory(sidecar)
        let contents = try directory.read()
        let output = try planSavedJPEGMetadata(packet: contents.data, in: image, readerVersion: readerVersion)
        _ = try directory.checked(contents.version, keepingData: false)
        return output
    }

    /// The packet may also be the already-reviewed output of a transfer template.
    static func planSavedJPEGMetadata(
        packet bytes: Data?, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion
    ) throws -> (bytes: Data?, projection: MetadataProjectionRecipe?) {
        guard MetadataEmbeddingFormat(image: image) == .jpeg else { throw XMPStoreError.invalidLocation }
        guard let (patch, fields) = try savedEmbedding(bytes, readerVersion: readerVersion),
              let output = try renderMetadataProjection(patch, in: image, fields: fields, readerVersion: readerVersion) else {
            return (nil, nil)
        }
        let projection = MetadataProjectionRecipe(patch: patch, creatorSequence: fields.creatorSequence, readerVersion: readerVersion,
                                                  fractionalRating: fields.fractionalRating, localized: fields.localized)
        return (output, projection)
    }

    private static func savedEmbedding(
        _ bytes: Data?, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> (XMPPatch, SavedEmbeddingFields)? {
        guard let bytes else { return nil }
        let sourcePacket = try XMPPacket(bytes, metadataReaderVersion: readerVersion)
        let saved = try sourcePacket.snapshot(version: .missing, forEmbedding: true)
        let localized = try sourcePacket.languagesForEmbedding()
        var patch = saved.embeddingPatch
        for property in localized where property.defaultText == nil {
            switch property.field {
            case .caption: patch.caption = .clear
            case .copyright: patch.copyright = .clear
            case .editorial(let field): patch.iptc[field] = .clear
            }
        }
        let fields = try SavedEmbeddingFields(fractionalRating: saved.metadata.fractionalRating,
                                              creatorSequence: sourcePacket.creatorSequenceForEmbedding(),
                                              localized: localized)
        guard patch != XMPPatch() || fields.fractionalRating != nil || fields.creatorSequence != nil else { return nil }
        return (patch, fields)
    }

    public func applyCaptureProjection(
        _ projection: CaptureMetadataProjection, capture: PhotoCapture,
        recordingChanges: MetadataChangeRecorder? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil,
        recordIntendedImageVersion: (@Sendable (XMPVersion) throws -> Void)? = nil
    ) throws -> PhotoFile {
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        do {
            let image = projection.image
            guard capture.reviewSidecar == projection.sidecar, capture.files.contains(image),
                  let format = MetadataEmbeddingFormat(image: image) else { throw XMPStoreError.sourceChanged }
            let sources = capture.files.filter { $0.kind.isImage && $0 != image }
            let recipe = projection.recipe
            try Self.validateLiteralRecipe(recipe)
            let result = try embedImageXMP(
                recipe.patch, in: image, kind: .init(format), expected: nil, sourceFiles: sources,
                expectedSidecar: (projection.sidecar, projection.sidecarVersion),
                savedFields: SavedEmbeddingFields(fractionalRating: recipe.fractionalRating,
                                                  creatorSequence: recipe.creatorSequence, localized: recipe.localized ?? []),
                willExchange: willExchange, resolvedReaderVersion: recipe.readerVersion, validatingCapture: capture,
                didPublish: { publication = .uncertain }, didRestoreDisplacedVersion: { publication = .notPublished },
                beforeExchange: recordIntendedImageVersion, verifiesOnDisk: recordIntendedImageVersion != nil,
                recordingChanges: recordingChanges
            )
            if recordIntendedImageVersion != nil, image == capture.primary {
                let updated = capture.replacingFile(image, with: result.image)
                let review = try readReviewMetadata(for: updated, metadataReaderVersion: recipe.readerVersion)
                guard review.snapshot.version == projection.sidecarVersion, review.sidecarWriteError == nil else {
                    throw XMPStoreError.conflict
                }
                try Self.verifyEffectiveEmbedding(recipe, embedded: result.snapshot.metadata, effective: review.values)
            }
            return result.image
        } catch {
            throw MetadataProjectionWriteFailure(publication: publication, underlyingError: error)
        }
    }

    public func historyState(at url: URL, matching file: PhotoFile) throws -> MetadataFileChange.State {
        guard file.url == url else { throw XMPStoreError.sourceChanged }
        let kind: MetadataFileDirectory.Kind
        if file.kind == .xmp {
            kind = .sidecar
        } else if let format = MetadataEmbeddingFormat(image: file) {
            kind = .init(format)
        } else {
            throw XMPStoreError.invalidLocation
        }
        let current = try MetadataFileDirectory(url, kind: kind).read(keepingData: false)
        let state = MetadataFileChange.state(current, at: url, kind: kind)
        guard state.file == file else { throw XMPStoreError.sourceChanged }
        return state
    }

    public func validateHistoryChange(_ change: MetadataFileChange, direction: ReviewHistoryDirection) throws {
        let directory = try historyDirectory(for: change)
        let source = change.source(for: direction)
        let current = try directory.checked(source.version, keepingData: false)
        guard MetadataFileChange.state(current, at: change.url, kind: change.kind) == source else {
            throw XMPStoreError.sourceChanged
        }
    }

    /// Replays only bytes captured from an actual verified writer. In particular, this does not
    /// derive an inverse from the merged editor metadata or synchronize independent JPEG blocks.
    public func restoreHistoryChange(
        _ change: MetadataFileChange, direction: ReviewHistoryDirection, matching capture: PhotoCapture? = nil,
        beforeExchange: (@Sendable (XMPVersion) throws -> Void)? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> MetadataFileChange.State {
        let directory = try historyDirectory(for: change)
        let source = change.source(for: direction)
        let target = change.destination(for: direction)
        let current = try directory.checked(source.version)
        guard MetadataFileChange.state(current, at: change.url, kind: change.kind) == source else {
            throw XMPStoreError.sourceChanged
        }
        let preflight: @Sendable () throws -> Void = {
            let currentPath = try MetadataFileDirectory(change.url, kind: change.kind)
            guard try currentPath.identity() == change.directoryIdentity else { throw XMPStoreError.sourceChanged }
            if change.kind.imageKind != nil { try currentPath.checkForManifestSidecars() }
            if let capture, try PhotoLibrary.captureGroupHasChanged(capture) { throw XMPStoreError.sourceChanged }
            let checked = try currentPath.checked(source.version, keepingData: false)
            guard MetadataFileChange.state(checked, at: change.url, kind: change.kind) == source else {
                throw XMPStoreError.sourceChanged
            }
        }
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        var intended: XMPVersion?
        let recordIntent: (XMPVersion) throws -> Void = { version in
            intended = version
            try beforeExchange?(version)
        }
        do {
            let saved: MetadataFileContents
            if target.version.exists {
                let replacement = try change.bytes.applying(direction, to: current.data ?? Data())
                guard target.version.digest == Data(SHA256.hash(data: replacement)) else { throw XMPStoreError.conflict }
                let observeStaged: (@Sendable (stat) -> Void)?
                if let willExchange, let file = source.file {
                    observeStaged = { willExchange(StagedMetadataEmbedding(original: file, staged: $0)) }
                } else {
                    observeStaged = nil
                }
                saved = try directory.publish(
                    replacement, replacing: current, keepingData: false, willExchange: observeStaged,
                    didPublish: { publication = .uncertain }, didRestoreDisplacedVersion: { publication = .notPublished },
                    afterExchange: afterExchange, beforeExchange: recordIntent
                ) { [beforePublish] in
                    try beforePublish?()
                    try preflight()
                }
            } else {
                guard change.kind == .sidecar else { throw XMPStoreError.conflict }
                try recordIntent(.missing)
                try directory.removeVerifiedSidecar(
                    current, didPublish: { publication = .uncertain },
                    didRestoreDisplacedVersion: { publication = .notPublished }, afterMove: afterExchange
                ) { [beforePublish] in
                    try beforePublish?()
                    try preflight()
                }
                saved = try directory.checked(.missing, keepingData: false)
            }
            let visible = try historyDirectory(for: change).checked(saved.version, keepingData: false)
            return MetadataFileChange.state(visible, at: change.url, kind: change.kind)
        } catch {
            throw XMPSidecarWriteFailure(publication: publication, underlyingError: error, intendedVersion: intended)
        }
    }

    private func historyDirectory(for change: MetadataFileChange) throws -> MetadataFileDirectory {
        let directory = try MetadataFileDirectory(change.url, kind: change.kind)
        guard try directory.identity() == change.directoryIdentity else { throw XMPStoreError.sourceChanged }
        if change.kind.imageKind != nil { try directory.checkForManifestSidecars() }
        return directory
    }

    public func publishedImageVersion(for image: PhotoFile) throws -> XMPVersion {
        guard let format = MetadataEmbeddingFormat(image: image), image.isCurrent() else { throw XMPStoreError.sourceChanged }
        let contents = try MetadataFileDirectory(image.url, kind: .init(format)).read(keepingData: false)
        guard let state = contents.state, PhotoFile(url: image.url, kind: image.kind, fileState: state) == image,
              image.isCurrent() else { throw XMPStoreError.sourceChanged }
        return contents.version
    }

    /// Checks an accepted sidecar-backed edit without rewriting the image.
    public func isCaptureProjectionApplied(_ projection: CaptureMetadataProjection, capture: PhotoCapture) throws -> Bool {
        let image = projection.image
        guard capture.files.contains(image), capture.reviewSidecar == projection.sidecar,
              let format = MetadataEmbeddingFormat(image: image),
              try !PhotoLibrary.captureGroupHasChanged(capture),
              try read(projection.sidecar).version == projection.sidecarVersion else { throw XMPStoreError.sourceChanged }
        guard try Self.renderMetadataProjection(projection.recipe, in: image.url) == nil else { return false }
        let embedded = try readImageXMP(image, kind: .init(format), readerVersion: projection.recipe.readerVersion)
        let effective = try Self.readEmbeddedForReview(image.url, metadataReaderVersion: projection.recipe.readerVersion)
        try Self.verifyEffectiveEmbedding(projection.recipe, embedded: embedded.metadata, effective: effective)
        guard try !PhotoLibrary.captureGroupHasChanged(capture),
              try read(projection.sidecar).version == projection.sidecarVersion else { throw XMPStoreError.sourceChanged }
        return true
    }

    public func verifyInterruptedImageProjection(
        _ projection: CaptureMetadataProjection, published image: PhotoFile, expected: XMPVersion, in capture: PhotoCapture
    ) throws {
        guard projection.image.url == image.url, capture.files.contains(image),
              capture.reviewSidecar == projection.sidecar, try !PhotoLibrary.captureGroupHasChanged(capture),
              try publishedImageVersion(for: image) == expected else { throw XMPStoreError.sourceChanged }
        let review = try readReviewMetadata(for: capture, metadataReaderVersion: projection.recipe.readerVersion)
        guard review.snapshot.version == projection.sidecarVersion, review.sidecarWriteError == nil else {
            throw XMPStoreError.conflict
        }
        if capture.primary == image, let format = MetadataEmbeddingFormat(image: image) {
            let embedded = try readImageXMP(image, kind: .init(format), readerVersion: projection.recipe.readerVersion)
            try Self.verifyEffectiveEmbedding(projection.recipe, embedded: embedded.metadata, effective: review.values)
        }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
    }

    public func readVerifiedImageOnlySave(
        _ plan: CaptureMetadataWritePlan, capture: PhotoCapture, original: PhotoCapture
    ) throws -> CaptureMetadataSidecarResult {
        let projections: [CaptureMetadataProjection] = switch plan.mode {
        case .sidecar: throw XMPStoreError.sourceChanged
        case .verifyImageOnly: []
        case .embedImages(let images): images
        }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let review = try readReviewMetadata(for: capture, metadataReaderVersion: projections.first?.recipe.readerVersion ?? .current)
        guard review.snapshot.version == plan.expectedVersion, review.sidecarWriteError == nil else { throw XMPStoreError.conflict }
        var embedded: XMPSnapshot?
        if let primary = projections.first(where: { $0.image.url == capture.primary.url }),
           let format = MetadataEmbeddingFormat(image: capture.primary) {
            let snapshot = try readImageXMP(capture.primary, kind: .init(format), readerVersion: primary.recipe.readerVersion)
            try Self.verifyEffectiveEmbedding(primary.recipe, embedded: snapshot.metadata, effective: review.values)
            embedded = snapshot
        }
        let snapshot = XMPSnapshot(metadata: review.values, version: review.snapshot.version,
                                  hasExplicitKeywords: review.snapshot.hasExplicitKeywords || embedded?.hasExplicitKeywords == true,
                                  hasExplicitLabel: review.snapshot.hasExplicitLabel || embedded?.hasExplicitLabel == true)
        let sidecar = capture.files.first { $0.kind == .xmp }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        return CaptureMetadataSidecarResult(snapshot: snapshot, previousSidecar: sidecar, sidecarFile: sidecar,
                                           projections: [], imageOnlyCapture: capture,
                                           imageFilesChanged: capture != original)
    }

    private static func verifyEffectiveEmbedding(
        _ recipe: MetadataProjectionRecipe, embedded: XMPMetadata, effective: XMPMetadata
    ) throws {
        let patch = recipe.patch
        let textFields: [(Bool, KeyPath<XMPMetadata, String?>)] = [
            (patch.label != .unchanged, \.label),
            (patch.caption != .unchanged, \.caption), (patch.headline != .unchanged, \.headline),
            (patch.creator != .unchanged || recipe.creatorSequence != nil, \.creator),
            (patch.credit != .unchanged, \.credit), (patch.copyright != .unchanged, \.copyright),
        ]
        let textMatches = textFields.allSatisfy { changed, path in
            !changed || (embedded[keyPath: path] ?? "") == (effective[keyPath: path] ?? "")
        }
        func normalized(_ value: IPTCValue?) -> IPTCValue? {
            switch value {
            case .text(let text) where text.isEmpty: nil
            case .list(let values) where values.isEmpty: nil
            case .records(let values) where values.isEmpty: nil
            default: value
            }
        }
        guard textMatches,
              patch.iptc.keys.allSatisfy({ normalized(embedded.iptc[$0]) == normalized(effective.iptc[$0]) }),
              patch.keywords == .unchanged || embedded.keywords == effective.keywords,
              patch.rating == .unchanged || embedded.rating == effective.rating,
              recipe.fractionalRating == nil || embedded.fractionalRating == effective.fractionalRating else {
            throw XMPStoreError.ineffectiveEmbeddedMetadata
        }
    }

    /// Renders a transfer's accepted edit into source bytes without modifying the original.
    static func renderMetadataProjection(
        _ recipe: MetadataProjectionRecipe, in url: URL, requiresWritableTarget: Bool = false,
        verifiesAuthority: Bool = false
    ) throws -> Data? {
        try validateLiteralRecipe(recipe)
        if recipe.isEmpty { return nil }
        let fileExtension = url.pathExtension
        guard let fileKind = PhotoFile.Kind.from(extension: fileExtension),
              MetadataEmbeddingFormat(fileExtension: fileExtension, kind: fileKind) != nil else {
            throw XMPStoreError.unsupportedMetadataProjection(fileExtension)
        }
        guard let image = PhotoFile(url: url, kind: fileKind) else { throw XMPStoreError.sourceChanged }
        let fields = SavedEmbeddingFields(fractionalRating: recipe.fractionalRating,
                                          creatorSequence: recipe.creatorSequence, localized: recipe.localized ?? [])
        return try renderMetadataProjection(recipe.patch, in: image, fields: fields, readerVersion: recipe.readerVersion,
                                            requiresWritableTarget: requiresWritableTarget,
                                            authorityRecipe: verifiesAuthority ? recipe : nil)
    }

    static func planSonyARWProjection(
        _ recipe: MetadataProjectionRecipe, at url: URL, reading file: CaptureMetadataFile
    ) throws -> SonyARWXMPLayout.Edit? {
        try validateLiteralRecipe(recipe)
        if recipe.isEmpty { return nil }
        let directory = try MetadataFileDirectory(url, kind: .arw)
        try directory.checkForManifestSidecars()
        let layout = try SonyARWXMPLayout(file)
        let packet = try imageXMPPacket(layout.packet(in: file), layout: .arw(layout), kind: .arw,
                                       readerVersion: recipe.readerVersion, checksManifestReferences: true)
        let before = try packet.snapshot(version: .missing)
        let replacement = try replacementPacket(
            recipe.patch, packet: packet, before: before, forTIFF: true,
            fractionalRating: recipe.fractionalRating, creatorSequence: recipe.creatorSequence,
            localized: recipe.localized ?? [], metadataReaderVersion: recipe.readerVersion, preservesKeywordEntries: true
        )
        try directory.checkForManifestSidecars()
        return try replacement.map { try layout.edit(replacingPacket: $0.data, originalByteCount: Int(file.length)) }
    }

    static func checkSonyARWProjectionAllowed(at url: URL) throws {
        try MetadataFileDirectory(url, kind: .arw).checkForManifestSidecars()
    }

    private static func renderMetadataProjection(
        _ patch: XMPPatch, in image: PhotoFile, fields: SavedEmbeddingFields,
        readerVersion: ImageMetadataReaderVersion, requiresWritableTarget: Bool = false,
        authorityRecipe: MetadataProjectionRecipe? = nil
    ) throws -> Data? {
        guard let format = MetadataEmbeddingFormat(image: image), image.isCurrent() else { throw XMPStoreError.sourceChanged }
        let url = image.url
        let kind = MetadataFileDirectory.Kind(format)
        let directory = try MetadataFileDirectory(url, kind: kind)
        try directory.checkForManifestSidecars()
        let current = try directory.read()
        if requiresWritableTarget, current.state?.st_nlink != 1 { throw kind.formatError }
        let (data, packet, layout) = try readImageXMPContents(
            current, image: image, kind: kind, readerVersion: readerVersion, checksManifestReferences: true
        )
        let before = try packet.snapshot(version: current.version)
        let output = try renderImageXMP(
            patch, data: data, packet: packet, layout: layout, before: before, kind: kind,
            inheritsJPEGCreators: true, savedFields: fields, metadataReaderVersion: readerVersion,
            preservesKeywordEntries: true
        )
        if let authorityRecipe {
            let embedded = try output.packet.snapshot(version: .missing).metadata
            let effective: XMPMetadata
            if let rendered = output.data {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let staged = directory.appendingPathComponent(url.lastPathComponent)
                try rendered.write(to: staged)
                effective = try readEmbeddedForReview(staged, metadataReaderVersion: readerVersion)
            } else {
                effective = try readEmbeddedForReview(url, metadataReaderVersion: readerVersion)
            }
            try verifyEffectiveEmbedding(authorityRecipe, embedded: embedded, effective: effective)
        }
        try directory.checkForManifestSidecars()
        try MetadataFileDirectory(url, kind: kind).checkForManifestSidecars()
        guard image.isCurrent() else { throw XMPStoreError.sourceChanged }
        return output.data
    }

    private static func validateLiteralRecipe(_ recipe: MetadataProjectionRecipe) throws {
        let patch = recipe.patch
        guard patch.captionPlacement == nil, patch.dateCreatedSource == nil, patch.templateVariableStyle == nil,
              patch.iptcAppends.isEmpty, patch.supplementalCategoryEdits.isEmpty else { throw XMPStoreError.invalidPacket }
        if case .append = patch.keywords { throw XMPStoreError.invalidPacket }
    }

    private struct SavedEmbeddingFields {
        let fractionalRating: String?
        let creatorSequence: [String]?
        let localized: [SavedLanguageProperty]
    }

    private func readImageXMP(
        _ image: PhotoFile, kind: MetadataFileDirectory.Kind, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPSnapshot {
        let directory = try MetadataFileDirectory(image.url, kind: kind)
        if kind.writesRAWPacket { try directory.checkForManifestSidecars() }
        let current = try directory.read()
        let (_, packet, _) = try Self.readImageXMPContents(current, image: image, kind: kind, readerVersion: readerVersion)
        return try packet.snapshot(version: current.version)
    }

    private func embedImageXMP(
        _ patch: XMPPatch, in image: PhotoFile, kind: MetadataFileDirectory.Kind, expected: XMPVersion?,
        sourceFiles: [PhotoFile], expectedSidecar: (url: URL, version: XMPVersion)?, savedFields: SavedEmbeddingFields? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil,
        resolvedReaderVersion: ImageMetadataReaderVersion? = nil, validatingCapture: PhotoCapture? = nil,
        didPublish: (() -> Void)? = nil, didRestoreDisplacedVersion: (() -> Void)? = nil,
        beforeExchange: ((XMPVersion) throws -> Void)? = nil, verifiesOnDisk: Bool = false,
        recordingChanges: MetadataChangeRecorder? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        let directory = try MetadataFileDirectory(image.url, kind: kind)
        let checksManifestSidecars = kind == .jpeg || kind.writesRAWPacket || resolvedReaderVersion != nil
        if expected == nil {
            guard image.isCurrent() else { throw XMPStoreError.sourceChanged }
            if checksManifestSidecars { try directory.checkForManifestSidecars() }
        }
        let current = try directory.read()
        let (data, packet, layout) = try Self.readImageXMPContents(
            current, image: image, kind: kind, readerVersion: resolvedReaderVersion ?? .current,
            checksManifestReferences: resolvedReaderVersion != nil
        )
        if let expected, current.version != expected { throw XMPStoreError.conflict }
        guard let state = current.state, state.st_nlink == 1 else { throw kind.formatError }
        let sidecar = try expectedSidecar.map { try MetadataFileDirectory($0.url) }
        let validateSources: @Sendable () throws -> Void = {
            guard image.isCurrent(), sourceFiles.allSatisfy({ $0.isCurrent() }) else { throw XMPStoreError.sourceChanged }
            if checksManifestSidecars {
                try directory.checkForManifestSidecars()
                try MetadataFileDirectory(image.url, kind: kind).checkForManifestSidecars()
            }
            if let validatingCapture, try PhotoLibrary.captureGroupHasChanged(validatingCapture) {
                throw XMPStoreError.sourceChanged
            }
            if let sidecar, let expectedSidecar {
                _ = try sidecar.checked(expectedSidecar.version, keepingData: false)
                // A parent replacement must not allow a stale descriptor to validate the current path.
                _ = try MetadataFileDirectory(expectedSidecar.url).checked(expectedSidecar.version, keepingData: false)
            }
        }
        try validateSources()
        let before = try packet.snapshot(version: current.version)
        let effectivePatch: XMPPatch
        if resolvedReaderVersion != nil {
            effectivePatch = patch
        } else {
            let fixedDateTimeZone = TimeZone.current
            effectivePatch = try Self.resolvingTemplateActions(
                in: patch.resolvingToday(in: fixedDateTimeZone), packet: packet, before: before.metadata, sourceImage: image.url,
                fixedDateBirthClock: { Self.birthClock(in: image.url, timeZone: fixedDateTimeZone) },
                variableCaptureDayFallback: { Self.birthDay(in: image.url, timeZone: fixedDateTimeZone) }
            )
        }
        let rendered = try Self.renderImageXMP(
            effectivePatch, data: data, packet: packet, layout: layout, before: before, kind: kind,
            inheritsJPEGCreators: resolvedReaderVersion != nil || !sourceFiles.contains { $0.kind == .raw },
            savedFields: savedFields, metadataReaderVersion: resolvedReaderVersion ?? .current,
            preservesKeywordEntries: resolvedReaderVersion != nil
        )
        guard let output = rendered.data else { return (before, image) }
        let observeStagedFile: (@Sendable (stat) -> Void)?
        if let willExchange {
            observeStagedFile = { willExchange(StagedMetadataEmbedding(original: image, staged: $0)) }
        } else {
            observeStagedFile = nil
        }
        let verifyStaged: ((Data) throws -> Void)?
        if case .qualifiedRAW(let format) = kind {
            let version = resolvedReaderVersion ?? .current
            verifyStaged = { staged in
                let verifiedLayout = try QualifiedRAWXMPLayout(staged, as: format)
                let verifiedPacket = try XMPPacket(verifiedLayout.packet(in: staged), metadataReaderVersion: version)
                guard try verifiedPacket.snapshot(version: .missing) == rendered.packet.snapshot(version: .missing) else {
                    throw XMPStoreError.invalidPacket
                }
            }
        } else if case .jpeg(let jpeg) = layout,
                  rendered.verifiesStagedJPEG || !["jpg", "jpeg"].contains(image.url.pathExtension.lowercased()) {
            let version = resolvedReaderVersion ?? .current
            verifyStaged = { staged in
                let verifiedLayout = try JPEGXMPLayout(staged)
                let verifiedPacket = try rendered.packet.reparsing(verifiedLayout.packet(in: staged), metadataReaderVersion: version)
                if verifiedPacket.namedImageSubject != nil {
                    try jpeg.verifyNamedFixedPositionRewrite(in: staged, replacing: data, layout: verifiedLayout)
                }
                guard try verifiedPacket.snapshot(version: .missing) == rendered.packet.snapshot(version: .missing),
                      try JPEGExtendedXMP.equivalent(verifiedPacket, rendered.packet) else {
                    throw XMPStoreError.invalidPacket
                }
            }
        } else {
            verifyStaged = nil
        }
        let history = recordingChanges?.prepare(from: data, to: output)
        let saved = try directory.publish(
            output, replacing: current, keepingData: verifiesOnDisk, willExchange: observeStagedFile, didPublish: didPublish,
            didRestoreDisplacedVersion: didRestoreDisplacedVersion, afterExchange: afterExchange,
            beforeExchange: { version in
                try recordingChanges?.batch?.checkpoint(image.url, parent: directory.identity(), kind: kind,
                                                         before: current.version, intended: version, delta: history)
                try beforeExchange?(version)
            }, verifyStaged: verifyStaged
        ) { [beforePublish] in
            try beforePublish?()
            try validateSources()
        }
        guard let savedState = saved.state else { throw XMPStoreError.conflict }
        let updated = PhotoFile(url: image.url, kind: image.kind, fileState: savedState)
        if let validatingCapture {
            let resultingCapture = validatingCapture.replacingFile(image, with: updated)
            guard try !PhotoLibrary.captureGroupHasChanged(resultingCapture) else { throw XMPStoreError.sourceChanged }
            if let expectedSidecar {
                _ = try MetadataFileDirectory(expectedSidecar.url).checked(expectedSidecar.version, keepingData: false)
            }
        }
        let intended = try rendered.packet.snapshot(version: saved.version)
        if verifiesOnDisk {
            let (_, publishedPacket, _) = try Self.readImageXMPContents(
                saved, image: updated, kind: kind, readerVersion: resolvedReaderVersion ?? .current, checksManifestReferences: true
            )
            guard try publishedPacket.snapshot(version: saved.version) == intended else { throw XMPStoreError.conflict }
        }
        if let history, let recordingChanges {
            recordingChanges.record(MetadataFileChange(url: image.url, before: current, after: saved,
                                                        kind: kind, identity: try directory.identity(), bytes: history))
        }
        return (intended, updated)
    }

    private static func renderImageXMP(
        _ patch: XMPPatch, data: Data, packet: XMPPacket, layout: ImageXMPLayout, before: XMPSnapshot,
        kind: MetadataFileDirectory.Kind, inheritsJPEGCreators: Bool, savedFields: SavedEmbeddingFields?,
        metadataReaderVersion: ImageMetadataReaderVersion, preservesKeywordEntries: Bool
    ) throws -> (data: Data?, packet: XMPPacket, verifiesStagedJPEG: Bool) {
        var creatorSequence = savedFields?.creatorSequence
        if case .jpeg(let jpeg) = layout, creatorSequence == nil, patch.creator != .unchanged,
           inheritsJPEGCreators, try !packet.hasExplicitCreator() {
            creatorSequence = try replacingFirstJPEGCreator(patch.creator, in: jpeg.legacyCreators(in: data))
        }
        var legacyCreatorSequence = creatorSequence
        if case .jpeg = layout, let creatorSequence, !creatorSequence.isEmpty {
            let recorded = try packet.creatorNames()
            if recorded.count == creatorSequence.count, recorded.dropFirst().elementsEqual(creatorSequence.dropFirst()) {
                // A preserved XMP tail leaves independently stored legacy coauthors and titles in place.
                legacyCreatorSequence = nil
            }
        }
        let updatedXMP = try replacementPacket(
            patch, packet: packet, before: before, forTIFF: kind.writesRAWPacket,
            fractionalRating: savedFields?.fractionalRating, creatorSequence: creatorSequence,
            localized: savedFields?.localized ?? [], metadataReaderVersion: metadataReaderVersion,
            preservesKeywordEntries: preservesKeywordEntries
        )
        let replacement = updatedXMP?.data
        let output: Data?
        var verifiesStagedJPEG = false
        switch layout {
        case .jpeg(let jpeg):
            let legacyFields = try packet.legacyJPEGFields(authoredBy: patch, creatorSequence: legacyCreatorSequence)
            let reconcilesStoredFields = savedFields != nil || !legacyFields.isEmpty
                || (replacement != nil && !jpeg.containsMultiplePictures)
            let storedFields: [UInt8: JPEGIPTC.FieldEdit]?
            if !metadataReaderVersion.writesMissingJPEGLegacyFields {
                storedFields = nil
            } else if packet.namedImageSubject == nil, reconcilesStoredFields {
                let stored = (updatedXMP?.snapshot ?? before).embeddingPatch
                let creators = try packet.creatorNames()
                storedFields = try packet.legacyJPEGFields(authoredBy: stored, creatorSequence: creators.isEmpty ? nil : creators)
            } else {
                storedFields = [:]
            }
            output = try jpeg.replacingMetadata(replacement, legacyFields: legacyFields, storedLegacyFields: storedFields, in: data,
                                                namedImageSubject: packet.namedImageSubject)
            verifiesStagedJPEG = packet.namedImageSubject != nil || jpeg.requiresStagedVerification(replacingWith: replacement)
        case .dng(let dng):
            output = try replacement.map { try dng.replacingPacket($0, in: data) }
        case .arw(let arw):
            output = try replacement.map { try arw.replacingPacket($0, in: data) }
        case .cr3(let cr3):
            output = try replacement.map { try cr3.replacingPacket($0, in: data) }
        case .nef(let nef):
            output = try replacement.map { try nef.replacingPacket($0, in: data) }
        case .qualifiedRAW(let raw):
            output = try replacement.map { try raw.replacingPacket($0, in: data) }
        }
        let renderedPacket = try replacement.map { try packet.reparsing($0, metadataReaderVersion: metadataReaderVersion) } ?? packet
        return (output, renderedPacket, verifiesStagedJPEG)
    }

    private enum ImageXMPLayout {
        case jpeg(JPEGXMPLayout)
        case dng(DNGXMPLayout)
        case arw(SonyARWXMPLayout)
        case cr3(CanonRAWXMPLayout)
        case nef(NikonRAWXMPLayout)
        case qualifiedRAW(QualifiedRAWXMPLayout)
    }

    private static func readImageXMPContents(
        _ contents: MetadataFileContents, image: PhotoFile, kind: MetadataFileDirectory.Kind,
        readerVersion: ImageMetadataReaderVersion = .current, checksManifestReferences: Bool = false
    ) throws -> (Data, XMPPacket, ImageXMPLayout) {
        guard image.kind == kind.imageKind, let data = contents.data, let state = contents.state,
              PhotoFile(url: image.url, kind: image.kind, fileState: state).revision == image.revision,
              image.isCurrent() else { throw XMPStoreError.sourceChanged }
        let layout: ImageXMPLayout
        let embeddedPacket: Data?
        switch kind {
        case .jpeg:
            guard PhotoFile.Kind.isJPEGExtension(image.url.pathExtension) else { throw XMPStoreError.unsupportedJPEG }
            let jpeg = try JPEGXMPLayout(data)
            layout = .jpeg(jpeg)
            embeddedPacket = jpeg.packet(in: data)
        case .dng:
            let dng = try DNGXMPLayout(data)
            layout = .dng(dng)
            embeddedPacket = dng.packet(in: data)
        case .arw:
            let arw = try SonyARWXMPLayout(data)
            layout = .arw(arw)
            embeddedPacket = arw.packet(in: data)
        case .cr3:
            let cr3 = try CanonRAWXMPLayout(data)
            layout = .cr3(cr3)
            embeddedPacket = cr3.packet(in: data)
        case .nef:
            let nef = try NikonRAWXMPLayout(data)
            layout = .nef(nef)
            embeddedPacket = nef.packet(in: data)
        case .qualifiedRAW(let format):
            let raw = try QualifiedRAWXMPLayout(data, as: format)
            layout = .qualifiedRAW(raw)
            embeddedPacket = raw.packet(in: data)
        case .sidecar:
            throw XMPStoreError.invalidLocation
        }
        let packet = try imageXMPPacket(embeddedPacket, layout: layout, kind: kind, readerVersion: readerVersion,
                                        checksManifestReferences: checksManifestReferences)
        return (data, packet, layout)
    }

    private static func imageXMPPacket(
        _ embeddedPacket: Data?, layout: ImageXMPLayout, kind: MetadataFileDirectory.Kind,
        readerVersion: ImageMetadataReaderVersion, checksManifestReferences: Bool
    ) throws -> XMPPacket {
        let packet: XMPPacket
        let subjectPolicy: XMPPacket.JPEGSubjectPolicy
        if case .jpeg = layout {
            subjectPolicy = readsNamedJPEGSubjects(readerVersion) ? .singleUUID : .reportUnsupported
        } else {
            subjectPolicy = .ordinary
        }
        do {
            packet = try XMPPacket(embeddedPacket, metadataReaderVersion: readerVersion,
                                   jpegSubjectPolicy: subjectPolicy)
        } catch XMPStoreError.invalidPacket where kind == .jpeg {
            throw XMPStoreError.invalidStandardJPEGXMP
        } catch {
            if case .qualifiedRAW(let format) = kind { throw format.unsupported }
            throw error
        }
        if case .jpeg(let jpeg) = layout, packet.namedImageSubject != nil, !jpeg.allowsNamedFixedPositionWrite {
            throw XMPStoreError.unsupportedNamedJPEGXMPSubject
        }
        guard try !packet.referencesExtendedJPEGPacket() else { throw kind.formatError }
        if kind == .jpeg, try packet.referencesC2PAManifest() { throw XMPStoreError.protectedJPEG }
        if kind.writesRAWPacket || checksManifestReferences, try packet.referencesC2PAManifest() { throw kind.formatError }
        return packet
    }

    private func write(
        _ patch: XMPPatch,
        packet: XMPPacket,
        before: XMPMetadata,
        directory: MetadataFileDirectory,
        current: MetadataFileContents,
        sourceFiles: [PhotoFile] = [],
        creatorSequence: [String]? = nil
    ) throws -> (snapshot: XMPSnapshot, state: stat?) {
        let previous = try XMPSnapshot(
            metadata: before, version: current.version,
            hasExplicitKeywords: packet.hasExplicitKeywords(), hasExplicitLabel: packet.hasExplicitLabel()
        )
        guard let replacement = try Self.replacementPacket(
            patch, packet: packet, before: previous, creatorSequence: creatorSequence
        ) else { return (previous, current.state) }

        let saved = try directory.publish(replacement.data, replacing: current) { [beforePublish] in
            try beforePublish?()
            guard sourceFiles.allSatisfy({ $0.isCurrent() }) else { throw XMPStoreError.sourceChanged }
        }
        return (try saved.snapshot(), saved.state)
    }

    private static func replacementPacket(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPSnapshot, forTIFF: Bool = false,
        fractionalRating: String? = nil, creatorSequence: [String]? = nil, localized: [SavedLanguageProperty] = [],
        metadataReaderVersion: ImageMetadataReaderVersion = .current, preservesKeywordEntries: Bool = false
    ) throws -> XMPPacketReplacement? {
        var edits = patch
        if creatorSequence != nil { edits.creator = .unchanged }
        for property in localized {
            switch property.field {
            case .caption: edits.caption = .unchanged
            case .copyright: edits.copyright = .unchanged
            case .editorial(let field): edits.iptc.removeValue(forKey: field)
            }
        }
        var after = try packet.apply(
            edits, to: before.metadata, fractionalRating: fractionalRating,
            metadataReaderVersion: metadataReaderVersion, preservesKeywordEntries: preservesKeywordEntries
        )
        let changedByline: Bool
        if let creatorSequence {
            changedByline = try packet.replaceCreatorSequence(creatorSequence)
            after.creator = creatorSequence.first
        } else {
            changedByline = false
        }
        var changedLanguages = false
        var expectedLanguages: [SavedLanguageProperty] = []
        for property in localized {
            let result = try packet.mergeEmbeddingLanguages(property)
            changedLanguages = changedLanguages || result.changed
            expectedLanguages.append(result.property)
            switch property.field {
            case .caption: after.caption = result.property.defaultText
            case .copyright: after.copyright = result.property.defaultText
            case .editorial(let field): after.iptc[field] = result.property.defaultText.map(IPTCValue.text)
            }
        }
        let intended = try XMPSnapshot(
            metadata: after, version: before.version,
            hasExplicitKeywords: packet.hasExplicitKeywords(), hasExplicitLabel: packet.hasExplicitLabel()
        )
        let routingFields = metadataReaderVersion.writesMissingJPEGLegacyFields ? IPTCField.jpegRoutingIdentifiers : []
        func matchesRoutingIdentifiers(_ snapshot: XMPSnapshot) -> Bool {
            routingFields.allSatisfy { $0.hasSameLiteralValue(snapshot.metadata.iptc[$0], after.iptc[$0]) }
        }
        guard before != intended || changedByline || changedLanguages || !matchesRoutingIdentifiers(before) else { return nil }
        if metadataReaderVersion.preservesSupplementalCategoryPositions,
           case .list(let categories) = after.iptc[.supplementalCategories], categories.contains(SupplementalCategorySlot.blank) {
            packet.preserveSupplementalCategorySpaces()
        }
        let data = forTIFF ? packet.tiffData() : packet.document.xmlData(options: [.nodePreserveAll])
        let verified = try packet.reparsing(data, metadataReaderVersion: metadataReaderVersion)
        let readback = try verified.snapshot(version: before.version)
        guard readback == intended, matchesRoutingIdentifiers(readback) else {
            throw XMPStoreError.invalidPacket
        }
        if packet.namedImageSubject != nil, try !JPEGExtendedXMP.equivalent(packet, verified) {
            throw XMPStoreError.jpegXMPRepackagingChangesMetadata
        }
        if let creatorSequence {
            guard try verified.hasExplicitCreator(), try verified.creatorNames() == creatorSequence else {
                throw XMPStoreError.invalidPacket
            }
        }
        try verified.verifyEmbeddingLanguages(expectedLanguages)
        return XMPPacketReplacement(data: data, snapshot: intended)
    }
}

struct XMPProperty {
    let prefix: String
    let namespace: String
    let name: String

    private static let dc = "http://purl.org/dc/elements/1.1/"
    private static let photoshop = "http://ns.adobe.com/photoshop/1.0/"

    static let xmp = "http://ns.adobe.com/xap/1.0/"
    static let rating = Self(prefix: "xmp", namespace: xmp, name: "Rating")
    static let label = Self(prefix: "xmp", namespace: xmp, name: "Label")
    static let photoMechanicColorClass = Self(IPTCField.photoMechanicColorClass.descriptor.property)
    static let caption = Self(prefix: "dc", namespace: dc, name: "description")
    static let headline = Self(prefix: "photoshop", namespace: photoshop, name: "Headline")
    static let keywords = Self(prefix: "dc", namespace: dc, name: "subject")
    static let creator = Self(prefix: "dc", namespace: dc, name: "creator")
    static let credit = Self(prefix: "photoshop", namespace: photoshop, name: "Credit")
    static let copyright = Self(prefix: "dc", namespace: dc, name: "rights")
    static let supplementalCategories = Self(IPTCField.supplementalCategories.descriptor.property)

    var qualifiedName: String { "\(prefix):\(name)" }
    var unsupported: XMPStoreError { .unsupportedProperty(qualifiedName) }
}

private enum PhotoMechanicReviewClass {
    static let labels = ["", "Red", "Orange", "Yellow", "Green", "Blue", "Pink", "Purple", "Trash"]

    static func label(_ text: String?) -> String? {
        guard let text, let number = Int(text), labels.indices.contains(number) else { return nil }
        return labels[number]
    }

}

extension XMPProperty {
    init(_ name: IPTCXMPName) {
        self.init(prefix: name.prefix, namespace: name.namespace, name: name.name)
    }
}

public struct SavedLanguageProperty: Codable, Equatable, Sendable {
    public enum Field: Codable, Equatable, Sendable {
        case caption
        case copyright
        case editorial(IPTCField)

        var key: XMPProperty {
            switch self {
            case .caption: .caption
            case .copyright: .copyright
            case .editorial(let field): XMPProperty(field.descriptor.property)
            }
        }
    }

    public struct Text: Codable, Equatable, Sendable {
        public let language: String
        public let value: String

        var identifier: String { language.lowercased() }
    }

    public let field: Field
    public let entries: [Text]
    let preservesDefault: Bool?

    var defaultText: String? { entries.first { $0.identifier == "x-default" }?.value }

    init(field: Field, entries: [Text], preservesDefault: Bool? = nil) {
        self.field = field
        self.entries = entries
        self.preservesDefault = preservesDefault
    }
}

struct XMPPacket {
    private static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"
    private static let maxSize = 16 * 1024 * 1024
    private static let editorialFieldsByRoot: [String: [String: [IPTCField]]] = {
        var fields: [String: [String: [IPTCField]]] = [:]
        for field in IPTCField.allCases {
            let descriptor = field.descriptor
            let root = descriptor.parent ?? descriptor.property
            fields[root.namespace, default: [:]][root.name, default: []].append(field)
        }
        return fields
    }()
    private static let embeddingLanguageFields: [SavedLanguageProperty.Field] = [.caption, .copyright] +
        IPTCField.allCases.filter { $0.kind == .localizedText }.map(SavedLanguageProperty.Field.editorial)
    private static let packetStart = "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"
    private static let packetEnd = "<?xpacket end=\"w\"?>"

    private static let empty = Data("""
        \(packetStart)
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""/>
          </rdf:RDF>
        </x:xmpmeta>
        \(packetEnd)
        """.utf8)

    let document: XMLDocument
    private let rdf: XMLElement
    private let preservesSupplementalCategoryPositions: Bool
    let namedImageSubject: String?

    enum JPEGSubjectPolicy {
        case ordinary
        case reportUnsupported
        case singleUUID
    }

    static func readFile(_ url: URL) throws -> Data? {
        try MetadataFileDirectory.readSelectedXMP(url).data
    }

    init(_ bytes: Data?, metadataReaderVersion: ImageMetadataReaderVersion = .current,
         jpegSubjectPolicy: JPEGSubjectPolicy = .ordinary) throws {
        let bytes = bytes ?? Self.empty
        preservesSupplementalCategoryPositions = metadataReaderVersion.preservesSupplementalCategoryPositions
        guard bytes.count <= Self.maxSize else { throw XMPStoreError.tooLarge }
        // Reject any declared document type before handing the packet to the XML parser.
        // The NUL-insensitive check also detects the marker in UTF-16 and UTF-32 packets.
        let doctype = Array("<!DOCTYPE".utf8)
        var matched = 0
        for byte in bytes where byte != 0 {
            matched = byte == doctype[matched] ? matched + 1 : (byte == doctype[0] ? 1 : 0)
            if matched == doctype.count { throw XMPStoreError.invalidPacket }
        }
        do {
            document = try XMLDocument(data: bytes, options: [.nodePreserveAll, .nodeLoadExternalEntitiesNever])
        } catch {
            throw XMPStoreError.invalidPacket
        }
        guard document.dtd == nil, let root = document.rootElement() else {
            throw XMPStoreError.invalidPacket
        }
        if Self.matches(root, name: "RDF", uri: Self.rdfNamespace) {
            rdf = root
        } else if root.uri == "adobe:ns:meta/", ["xmpmeta", "xapmeta"].contains(root.localName) {
            let packets = Self.elements(root).filter { Self.matches($0, name: "RDF", uri: Self.rdfNamespace) }
            guard packets.count == 1, let packet = packets.first else { throw XMPStoreError.invalidPacket }
            rdf = packet
        } else {
            throw XMPStoreError.invalidPacket
        }
        let rdfChildren = Self.elements(rdf)
        let hasOrdinarySubject = rdfChildren.contains { Self.imageSubjectURI($0) == "" }
        let hasNamedDescription = jpegSubjectPolicy != .ordinary && rdfChildren.contains {
            !($0.attribute(forLocalName: "about", uri: Self.rdfNamespace)?.stringValue ?? "").isEmpty
        }
        if jpegSubjectPolicy == .singleUUID, !hasOrdinarySubject, hasNamedDescription {
            guard rdfChildren.count == 1, let description = rdfChildren.first,
                  let soleSubject = Self.imageSubjectURI(description) else {
                throw XMPStoreError.ambiguousNamedJPEGXMPSubject
            }
            guard Self.isNamedImageUUID(soleSubject) else { throw XMPStoreError.invalidNamedJPEGXMPSubject }
            guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { throw XMPStoreError.invalidPacket }
            namedImageSubject = soleSubject
        } else {
            namedImageSubject = nil
        }
        guard rdfChildren.isEmpty || hasOrdinarySubject || namedImageSubject != nil else {
            if hasNamedDescription { throw XMPStoreError.unsupportedNamedJPEGXMPSubject }
            throw XMPStoreError.invalidPacket
        }
        document.characterEncoding = "UTF-8"
    }

    func reparsing(_ bytes: Data?, metadataReaderVersion: ImageMetadataReaderVersion) throws -> Self {
        let packet = try Self(bytes, metadataReaderVersion: metadataReaderVersion,
                              jpegSubjectPolicy: namedImageSubject == nil ? .ordinary : .singleUUID)
        guard packet.namedImageSubject == namedImageSubject else { throw XMPStoreError.invalidPacket }
        return packet
    }

    enum ImageRating {
        case whole(Int)
        case fractional(String)

        var integer: Int? {
            guard case .whole(let value) = self else { return nil }
            return value
        }
    }

    func imageRating() throws -> ImageRating? {
        guard let text = try literal(.rating) else { return nil }
        guard let rating = Self.parseRating(text) else { throw XMPProperty.rating.unsupported }
        return rating
    }

    static func parseRating(_ text: String) -> ImageRating? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let integer = Int(value) { return (-1...5).contains(integer) ? .whole(integer) : nil }
        guard let parts = value.wholeMatch(of: /([+-]?)([0-9]*)\.([0-9]+)/),
              let whole = parts.2.isEmpty ? 0 : Int(parts.2) else { return nil }
        let isNegative = parts.1 == "-"
        if parts.3.allSatisfy({ $0 == "0" }) {
            let integer = isNegative ? -whole : whole
            return (-1...5).contains(integer) ? .whole(integer) : nil
        }
        guard !isNegative, whole < 5 else { return nil }
        return .fractional(text)
    }

    func labelText() throws -> String? { try literal(.label) }

    func photoMechanicReviewLabel() -> String? {
        PhotoMechanicReviewClass.label(try? literal(.photoMechanicColorClass))
    }

    func metadata(normalizesEmptyLabel: Bool = true, forEmbedding: Bool = false) throws -> XMPMetadata {
        let label = try labelText()
        let rating = try imageRating()
        if forEmbedding {
            for key in [XMPProperty.rating, .label, .headline, .credit] {
                if let node = try property(key) { try validateDetachableLiteral(node, key: key) }
            }
            if let node = try property(.keywords) {
                try validateReplaceableArray(node, key: .keywords, kind: .unorderedList, listUsesResources: false)
                guard try !values(.keywords, as: "Bag").contains(where: \.isEmpty) else {
                    throw XMPProperty.keywords.unsupported
                }
            }
        }
        var metadata = try XMPMetadata(
            rating: rating?.integer,
            label: normalizesEmptyLabel && label == "" ? nil : label,
            caption: languageDefault(.caption),
            headline: literal(.headline),
            keywords: values(.keywords, as: "Bag").filter { !$0.isEmpty },
            creator: creatorNames().first,
            credit: literal(.credit),
            copyright: languageDefault(.copyright),
            iptc: forEmbedding ? editorialMetadataForEmbedding() : editorialMetadata()
        )
        if case .fractional(let text) = rating { metadata.fractionalRating = text }
        return metadata
    }

    fileprivate static func containerMetadata(
        _ packet: Self?, attribution: TIFFCaptureMetadata.Attribution
    ) -> XMPMetadata {
        var metadata: XMPMetadata
        if let parsed = try? packet?.metadata(normalizesEmptyLabel: false) {
            metadata = parsed
        } else {
            metadata = XMPMetadata(label: try? packet?.labelText())
            if let rating = try? packet?.imageRating() {
                metadata.rating = rating.integer
                if case .fractional(let text) = rating { metadata.fractionalRating = text }
            }
            metadata.iptc[.dateCreated] = try? packet?.editorialValue(.dateCreated)
        }
        func lacksXMP(_ key: XMPProperty) -> Bool {
            guard let packet else { return true }
            return (try? packet.property(key) == nil) == true
        }
        if metadata.caption == nil, lacksXMP(.caption) { metadata.caption = attribution.caption }
        if metadata.creator == nil, lacksXMP(.creator) { metadata.creator = attribution.creator }
        if metadata.copyright == nil, lacksXMP(.copyright) { metadata.copyright = attribution.copyright }
        return metadata
    }

    fileprivate func owns(_ key: XMPProperty, in owner: XMLElement? = nil) -> Bool {
        // A duplicate is still stored metadata, even though it cannot be read unambiguously.
        (try? property(key, in: owner) == nil) != true
    }

    fileprivate func ownsEditorialField(_ field: IPTCField) -> Bool {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        guard let parent = descriptor.parent else { return owns(key) }
        let parentKey = XMPProperty(parent)
        do {
            guard let container = try property(parentKey) else { return false }
            return owns(key, in: try recordOwner(container, key: parentKey))
        } catch {
            return true
        }
    }

    fileprivate func validateJPEGInheritance(caption: Bool, keywords: Bool, editorial: Set<IPTCField>) throws {
        if caption { _ = try languageDefault(.caption) }
        if keywords { _ = try values(.keywords, as: "Bag") }
        for field in editorial { _ = try editorialValue(field) }
    }

    fileprivate func readableAuthoritativeFields() -> XMPMetadata {
        let rating = try? imageRating()
        var metadata = XMPMetadata(
            rating: rating?.integer, label: try? labelText(),
            caption: try? languageDefault(.caption), headline: try? literal(.headline),
            keywords: (try? values(.keywords, as: "Bag").filter { !$0.isEmpty }) ?? [],
            creator: try? creatorNames().first, credit: try? literal(.credit),
            copyright: try? languageDefault(.copyright), iptc: editorialMetadata()
        )
        if case .fractional(let text) = rating { metadata.fractionalRating = text }
        return metadata
    }

    fileprivate func overlay(_ snapshot: XMPSnapshot, on embedded: XMPMetadata) -> XMPMetadata {
        let sidecar = snapshot.metadata
        func text(_ key: XMPProperty, _ saved: String?, _ fallback: String?) -> String? {
            if let saved { return saved }
            return fallback.flatMap { owns(key) ? nil : $0 }
        }
        let inheritsRating = !sidecar.hasExplicitRating && embedded.hasExplicitRating && !owns(.rating)
        let label = snapshot.hasExplicitLabel ? sidecar.label : embedded.label
        var editorial = sidecar.iptc
        for (field, value) in embedded.iptc where editorial[field] == nil && !ownsEditorialField(field) {
            editorial[field] = value
        }
        var result = XMPMetadata(
            rating: inheritsRating ? embedded.rating : sidecar.rating,
            label: label.flatMap { $0.isEmpty ? nil : $0 },
            caption: text(.caption, sidecar.caption, embedded.caption),
            headline: text(.headline, sidecar.headline, embedded.headline),
            keywords: snapshot.hasExplicitKeywords ? sidecar.keywords : embedded.keywords,
            creator: text(.creator, sidecar.creator, embedded.creator),
            credit: text(.credit, sidecar.credit, embedded.credit),
            copyright: text(.copyright, sidecar.copyright, embedded.copyright),
            iptc: editorial.filter { entry in
                switch entry.value {
                case .text(let text): !text.isEmpty
                case .list(let items): !items.isEmpty
                case .records(let records): !records.isEmpty
                }
            }
        )
        result.fractionalRating = inheritsRating ? embedded.fractionalRating : sidecar.fractionalRating
        return result
    }

    func hasCompleteSelectionEditorialMetadata(_ snapshot: XMPSnapshot) -> Bool {
        let values = snapshot.metadata
        // Check decoded values before empty fields are normalized away. The empty Creator
        // sequence is the exception because only its first entry is exposed in XMPMetadata.
        return snapshot.version.exists
            && values.caption != nil && values.headline != nil && values.credit != nil && values.copyright != nil
            && snapshot.hasExplicitKeywords && (try? hasExplicitCreator()) == true
            && EditorialMetadataSnapshot.fields.allSatisfy { values.iptc[$0] != nil }
    }

    fileprivate func editorialSnapshot(over fallback: EditorialMetadataSnapshot) throws -> EditorialMetadataSnapshot {
        var values = fallback.values
        if owns(.caption) { values.caption = try languageDefault(.caption) }
        if owns(.headline) { values.headline = try literal(.headline) }
        if owns(.credit) { values.credit = try literal(.credit) }
        if owns(.copyright) { values.copyright = try languageDefault(.copyright) }
        if let keywords = try property(.keywords) {
            try validateReplaceableArray(keywords, key: .keywords, kind: .unorderedList, listUsesResources: false)
            values.keywords = try self.values(.keywords, as: "Bag").filter { !$0.isEmpty }
        }
        let creators: [String]
        if let creator = try property(.creator) {
            try validateReplaceableArray(creator, key: .creator, kind: .orderedList, listUsesResources: false)
            creators = try creatorNames()
        } else {
            creators = fallback.creators
        }
        for field in EditorialMetadataSnapshot.fields where ownsEditorialField(field) {
            values.iptc[field] = try editorialValue(field, forEmbedding: true)
        }
        return EditorialMetadataSnapshot(values: values, creators: creators)
    }

    func hasExplicitKeywords() throws -> Bool { try property(.keywords) != nil }
    func hasExplicitLabel() throws -> Bool { try property(.label) != nil }
    fileprivate func hasExplicitCreator() throws -> Bool { try property(.creator) != nil }

    fileprivate func readableJPEGFields(from parsed: XMPMetadata?) -> (metadata: XMPMetadata, hasKeywords: Bool, hasCreator: Bool) {
        let hasKeywords = (try? hasExplicitKeywords()) == true
        let hasCreator = (try? property(.creator)) != nil
        if let parsed { return (parsed, hasKeywords, hasCreator) }

        // An unsupported rating or property can prevent a full XMP read. Keep independently valid fields.
        let keywords = hasKeywords ? (try? values(.keywords, as: "Bag").filter { !$0.isEmpty }) : nil
        let creators = hasCreator ? (try? creatorNames()) : nil
        let metadata = XMPMetadata(
            caption: try? languageDefault(.caption), headline: try? literal(.headline),
            keywords: keywords ?? [], creator: creators?.first,
            credit: try? literal(.credit), copyright: try? languageDefault(.copyright), iptc: editorialMetadata()
        )
        return (metadata, keywords != nil, creators != nil)
    }

    func templateValues(_ key: XMPProperty, array kind: String? = nil, requiresArray: Bool = false,
                        in owner: XMLElement? = nil) throws -> [String]? {
        guard let node = try property(key, in: owner) else { return nil }
        func validate(_ node: XMLNode, language: Bool = false) throws {
            guard let element = node as? XMLElement else { return }
            let attributes = element.attributes ?? []
            if language {
                guard attributes.count == 1, let lang = attributes.first,
                      Self.matches(lang, name: "lang", uri: Self.xmlNamespace),
                      lang.stringValue?.caseInsensitiveCompare("x-default") == .orderedSame else {
                    throw key.unsupported
                }
            } else if !attributes.isEmpty {
                throw key.unsupported
            }
        }
        try validate(node)
        guard let kind, let list = try propertyArray(node, key: key, kind: kind) else {
            if requiresArray { throw key.unsupported }
            return [try value(node, key: key)]
        }
        try validate(list)
        let entries = Self.elements(list)
        if kind == "Alt", entries.count > 1 { throw key.unsupported }
        return try entries.map {
            try validate($0, language: kind == "Alt")
            return try value($0, key: key)
        }
    }

    func setTemplateValues(_ key: XMPProperty, values: [String], array kind: String? = nil) {
        if let kind {
            let list = newArray(key, kind: kind)
            for value in values { list.addChild(kind == "Alt" ? languageItem(value) : item(value)) }
        } else {
            newProperty(key).stringValue = values.first ?? ""
        }
    }

    func setTemplateLiteralAttribute(_ key: XMPProperty, value: String, in owner: XMLElement? = nil) throws {
        guard let description = owner ?? subjects.first else { throw XMPStoreError.invalidPacket }
        try property(key, in: description)?.detach()
        if description.namespace(forPrefix: key.prefix) == nil {
            description.addNamespace(XMLNode.namespace(withName: key.prefix, stringValue: key.namespace) as! XMLNode)
        }
        description.addAttribute(XMLNode.attribute(withName: key.qualifiedName, uri: key.namespace, stringValue: value) as! XMLNode)
    }

    func templateFieldValues(_ field: IPTCField, array: String?) throws -> [String]? {
        let descriptor = field.descriptor
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let key = XMPProperty(parent)
            guard let container = try property(key) else { return nil }
            owner = try recordOwner(container, key: key)
        }
        let key = XMPProperty(descriptor.property)
        if field.kind == .resource {
            guard let node = try property(key, in: owner) else { return nil }
            if let attributes = (node as? XMLElement)?.attributes, !attributes.isEmpty {
                guard attributes.count == 1, let attribute = attributes.first,
                      Self.matches(attribute, name: "resource", uri: Self.rdfNamespace) else {
                    throw key.unsupported
                }
                try validateTemplateContainer(node, key: key)
            }
            return [try resourceValue(node, key: key)]
        }
        return try templateValues(key, array: array, in: owner)
    }

    func setTemplateContactValue(_ value: String, field: IPTCField) throws {
        _ = try setEditorialValue(.set(.text(value)), field: field)
    }

    func templateRecords(_ field: IPTCField, forEmbedding: Bool = false) throws -> [IPTCRecord]? {
        let key = XMPProperty(field.descriptor.property)
        guard field.kind == .orderedRecords || field.kind == .unorderedRecords else { throw key.unsupported }
        guard let node = try property(key) else { return nil }
        let items = try recordItems(node, key: key)
        guard let array = Self.elements(node).first,
              ((node as? XMLElement)?.attributes ?? []).isEmpty, (array.attributes ?? []).isEmpty else {
            throw key.unsupported
        }
        try validateTemplateContainer(node, key: key)
        try validateTemplateContainer(array, key: key)
        var records: [IPTCRecord] = []
        for item in items {
            let owner = try recordOwner(item, key: key)
            try validateRemovedRecord(item, key: key, field: field)
            try validateTemplateContainer(item, key: key)
            if owner !== item {
                guard owner.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else { throw key.unsupported }
                try validateTemplateContainer(owner, key: key)
            }
            for member in Self.elements(owner) {
                if let collection = Self.elements(member).first {
                    try validateTemplateContainer(member, key: key)
                    try validateTemplateContainer(collection, key: key)
                }
            }
            let decoded = try readRecord(item, key: key, field: field, forEmbedding: forEmbedding)
            let record = forEmbedding ? decoded : Self.populatedTemplateRecord(decoded)
            if forEmbedding, record.fields.isEmpty { throw key.unsupported }
            if !record.fields.isEmpty { records.append(record) }
        }
        guard records.count <= (field.maximumRecordCount ?? .max) else { throw key.unsupported }
        return records
    }

    func setTemplateRecords(_ field: IPTCField, records: [IPTCRecord]) throws {
        let key = XMPProperty(field.descriptor.property)
        _ = try templateRecords(field)
        guard records.allSatisfy({ Set($0.fields.keys).isSubset(of: field.recordFields) }) else { throw key.unsupported }
        let populated = records.map(Self.populatedTemplateRecord).filter { !$0.fields.isEmpty }
        if field == .artworkOrObjects, !populated.isEmpty {
            // Standalone Photo Mechanic templates use literal attributes and nested RDF descriptions for Artwork.
            try property(key)?.detach()
            let list = newArray(key, kind: "Bag")
            for record in populated {
                let row = rdfElement("li")
                let description = rdfElement("Description")
                row.addChild(description)
                list.addChild(row)
                for member in field.recordFields {
                    guard let value = record.fields[member] else { continue }
                    let memberKey = XMPProperty(member.property)
                    switch (member.kind, value) {
                    case (.text, .text(let text)), (.dateTime, .text(let text)), (.resource, .text(let text)):
                        try setTemplateLiteralAttribute(memberKey, value: text, in: description)
                    default:
                        try setScalar(value, key: memberKey, kind: member.kind, owner: description)
                    }
                }
            }
            return
        }
        try setRecords(populated, for: field, key: key)
        if populated.isEmpty {
            guard let node = try property(key), let array = Self.elements(node).first else { throw key.unsupported }
            let placeholder = rdfElement("li")
            markResource(placeholder)
            array.addChild(placeholder)
        }
    }

    private func validateTemplateContainer(_ node: XMLNode, key: XMPProperty) throws {
        guard (node.children ?? []).allSatisfy({
            $0 is XMLElement || ($0.kind == .text && ($0.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }) else { throw key.unsupported }
    }

    private static func populatedTemplateRecord(_ record: IPTCRecord) -> IPTCRecord {
        IPTCRecord(fields: record.fields.compactMapValues { value in
            switch value {
            case .text(let text): text.isEmpty ? nil : value
            case .list(let entries):
                entries.contains(where: { !$0.isEmpty }) ? .list(entries.filter { !$0.isEmpty }) : nil
            case .records: value
            }
        })
    }

    func legacyJPEGFields(authoredBy patch: XMPPatch, creatorSequence: [String]?) throws -> [UInt8: JPEGIPTC.FieldEdit] {
        func text(_ value: String?) -> JPEGIPTC.FieldEdit {
            .values(value.flatMap { $0.isEmpty ? nil : [$0] } ?? [])
        }
        func datePart(_ projection: IPTCLegacyDate.Projection) -> JPEGIPTC.FieldEdit {
            switch projection {
            case .clear: .values([])
            case .set(let value): .values([value])
            case .unrepresentable: .unrepresentable
            }
        }
        var fields: [UInt8: JPEGIPTC.FieldEdit] = [:]
        if patch.keywords != .unchanged { fields[25] = .values(try values(.keywords, as: "Bag").filter { !$0.isEmpty }) }
        if let creatorSequence {
            fields[80] = .creatorSequence(creatorSequence)
        } else if patch.creator != .unchanged {
            fields[80] = try text(creatorNames().first)
        }
        if patch.headline != .unchanged { fields[105] = try text(literal(.headline)) }
        if patch.credit != .unchanged { fields[110] = try text(literal(.credit)) }
        if patch.copyright != .unchanged { fields[116] = try text(languageDefault(.copyright)) }
        if patch.caption != .unchanged { fields[120] = try text(languageDefault(.caption)) }
        for field in Set(patch.iptc.keys).union(patch.iptcAppends.keys) {
            let descriptor = field.descriptor
            guard let legacy = descriptor.legacyDataset else { continue }
            if legacy.format == .date, let time = descriptor.secondaryLegacyDataset {
                let value = try editorialValue(field)
                let authored: String?
                switch value {
                case .text(let value): authored = value
                case nil: authored = nil
                default: throw XMPProperty(descriptor.property).unsupported
                }
                let projection = IPTCLegacyDate.project(authored)
                fields[legacy.dataset] = datePart(projection.date)
                fields[time.dataset] = datePart(projection.time)
                continue
            }
            switch try editorialValue(field) {
            case .text(let value):
                fields[legacy.dataset] = field == .captionWriter ? .captionWriters(value) : text(value)
            case .list(let values): fields[legacy.dataset] = .values(values)
            case nil: fields[legacy.dataset] = .values([])
            case .records: throw XMPProperty(descriptor.property).unsupported
            }
        }
        return fields
    }

    func snapshot(version: XMPVersion, forEmbedding: Bool = false) throws -> XMPSnapshot {
        try XMPSnapshot(
            metadata: metadata(forEmbedding: forEmbedding), version: version,
            hasExplicitKeywords: hasExplicitKeywords(), hasExplicitLabel: hasExplicitLabel()
        )
    }

    func referencesExtendedJPEGPacket() throws -> Bool {
        try referencesProperty("HasExtendedXMP", namespace: "http://ns.adobe.com/xmp/note/")
    }

    func referencesC2PAManifest() throws -> Bool {
        try referencesProperty("provenance", namespace: "http://purl.org/dc/terms/")
    }

    private func referencesProperty(_ name: String, namespace: String) throws -> Bool {
        let property = "*[local-name()='\(name)']"
        return try document.nodes(forXPath: "//\(property) | //@\(property)").contains {
            $0.uri == namespace
        }
    }

    func tiffData() -> Data {
        // TIFF readers look for the packet wrapper at byte zero. Serialize the XML nodes
        // separately so Foundation cannot prepend an XML declaration before the wrapper.
        let nodes = (document.children ?? []).filter { $0.kind != .processingInstruction || $0.name != "xpacket" }
        let content = nodes.map { $0.xmlString(options: [.nodePreserveAll]) }.joined(separator: "\n")
        return Data("\(Self.packetStart)\n\(content)\n\(Self.packetEnd)".utf8)
    }

    func apply(
        _ patch: XMPPatch, to before: XMPMetadata, fractionalRating: String?,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, preservesKeywordEntries: Bool = false
    ) throws -> XMPMetadata {
        var after = before
        if let fractionalRating {
            after.rating = nil
            after.fractionalRating = fractionalRating
        } else if patch.rating != .unchanged {
            after.rating = patch.rating.apply(to: before.rating)
            after.fractionalRating = nil
        }
        after.label = patch.label.apply(to: before.label).flatMap { $0.isEmpty ? nil : $0 }
        after.caption = patch.caption.apply(to: before.caption)
        after.headline = patch.headline.apply(to: before.headline)
        after.creator = patch.creator.apply(to: before.creator)
        after.credit = patch.credit.apply(to: before.credit)
        after.copyright = patch.copyright.apply(to: before.copyright)
        switch patch.keywords {
        case .unchanged: break
        case .clear: after.keywords = []
        case .replace(let list):
            after.keywords = list.filter { !$0.isEmpty }
            if !preservesKeywordEntries {
                var seen = Set<String>()
                after.keywords = after.keywords.filter { seen.insert($0).inserted }
            }
        case .append(let list):
            var seen = Set(before.keywords)
            after.keywords += list.filter { !$0.isEmpty && seen.insert($0).inserted }
        }

        if let rating = after.rating, !(-1...5).contains(rating) { throw XMPStoreError.invalidRating }
        for value in [after.label, after.caption, after.headline, after.creator, after.credit, after.copyright].compactMap({ $0 })
            + after.keywords {
            guard value.unicodeScalars.allSatisfy(Self.isXMLCharacter) else { throw XMPStoreError.invalidText }
        }

        if before.rating != after.rating || before.fractionalRating != after.fractionalRating {
            try setLiteral(.rating, after.ratingText)
        }
        if patch.label != .unchanged, try before.label != after.label || !hasExplicitLabel() {
            // A present empty label suppresses any label in the original image.
            try setLiteral(.label, after.label ?? "")
        }
        if before.caption != after.caption { try setLanguageDefault(.caption, after.caption) }
        if before.headline != after.headline { try setLiteral(.headline, after.headline) }
        if before.credit != after.credit { try setLiteral(.credit, after.credit) }
        if before.copyright != after.copyright { try setLanguageDefault(.copyright, after.copyright) }
        if before.creator != after.creator { try setCreator(after.creator) }
        switch patch.keywords {
        case .unchanged: break
        case .clear:
            try removeKeywords()
        case .replace:
            if try before.keywords != after.keywords || !hasExplicitKeywords() {
                try replaceKeywords(after.keywords)
            }
        case .append:
            if before.keywords != after.keywords {
                try appendKeywords(Array(after.keywords.dropFirst(before.keywords.count)))
            }
        }
        let iptcChanges = patch.iptc
        let iptcAppends = patch.iptcAppends
        if !iptcChanges.isEmpty || !iptcAppends.isEmpty {
            var editorial = before.iptc
            for field in IPTCField.allCases {
                if let addition = iptcAppends[field] {
                    editorial[field] = try appendEditorialValue(addition, field: field, metadataReaderVersion: metadataReaderVersion)
                } else if let change = iptcChanges[field] {
                    editorial[field] = try setEditorialValue(change, field: field, metadataReaderVersion: metadataReaderVersion)
                }
            }
            after.iptc = editorial
        }
        return after
    }

    private var subjects: [XMLElement] {
        Self.elements(rdf).filter { Self.imageSubjectURI($0) == (namedImageSubject ?? "") }
    }

    private static func imageSubjectURI(_ node: XMLElement) -> String? {
        guard matches(node, name: "Description", uri: rdfNamespace),
              node.attribute(forLocalName: "nodeID", uri: rdfNamespace) == nil,
              node.attribute(forLocalName: "ID", uri: rdfNamespace) == nil else { return nil }
        return node.attribute(forLocalName: "about", uri: rdfNamespace)?.stringValue ?? ""
    }

    private static func isNamedImageUUID(_ value: String) -> Bool {
        value.wholeMatch(of: /(?i:urn:uuid:|uuid:)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/) != nil
    }

    private static func elements(_ node: XMLNode) -> [XMLElement] {
        (node.children ?? []).compactMap { $0 as? XMLElement }
    }

    private static func matches(_ node: XMLNode, name: String, uri: String) -> Bool {
        node.localName == name && node.uri == uri
    }

    static func isXMLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        let code = scalar.value
        return code == 9 || code == 10 || code == 13
            || (0x20...0xD7FF).contains(code)
            || (0xE000...0xFFFD).contains(code)
            || (0x10000...0x10FFFF).contains(code)
    }

    private func storedEditorialCandidates() -> Set<IPTCField> {
        var candidates: Set<IPTCField> = []
        for subject in subjects {
            for node in (subject.attributes ?? []) + Self.elements(subject) {
                if let uri = node.uri, let name = node.localName, let fields = Self.editorialFieldsByRoot[uri]?[name] {
                    candidates.formUnion(fields)
                }
            }
        }
        return candidates
    }

    private func editorialMetadata() -> [IPTCField: IPTCValue] {
        var result: [IPTCField: IPTCValue] = [:]
        for field in storedEditorialCandidates() {
            result[field] = try? editorialValue(field)
        }
        return result
    }

    private func editorialMetadataForEmbedding() throws -> [IPTCField: IPTCValue] {
        let candidates = storedEditorialCandidates()
        var result: [IPTCField: IPTCValue] = [:]
        var validatedGroups: Set<String> = []
        for field in IPTCField.allCases where candidates.contains(field) {
            if let parent = field.descriptor.parent, validatedGroups.insert(parent.qualifiedName).inserted {
                try validateEditorialGroupForEmbedding(parent, fields: candidates)
            }
            result[field] = try editorialValue(field, forEmbedding: true)
        }
        return result
    }

    private func validateEditorialGroupForEmbedding(_ parent: IPTCXMPName, fields: Set<IPTCField>) throws {
        let key = XMPProperty(parent)
        guard let container = try property(key) else { return }
        let owner = try recordOwner(container, key: key)
        if container !== owner {
            try validateDetachableContainer(container, key: key)
            guard owner.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else { throw key.unsupported }
        }
        try validateTemplateContainer(owner, key: key)
        let members = fields.map(\.descriptor).filter { $0.parent == parent }.map(\.property)
        for node in (owner.attributes ?? []) + Self.elements(owner) {
            if Self.matches(node, name: "parseType", uri: Self.rdfNamespace) { continue }
            guard members.contains(where: { Self.matches(node, name: $0.name, uri: $0.namespace) }) else {
                throw key.unsupported
            }
        }
    }

    fileprivate func editorialValue(_ field: IPTCField, forEmbedding: Bool = false) throws -> IPTCValue? {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let parentKey = XMPProperty(parent)
            guard let container = try property(parentKey) else { return nil }
            owner = try recordOwner(container, key: parentKey)
        }
        guard let node = try property(key, in: owner) else { return nil }
        switch field.kind {
        case .orderedRecords, .unorderedRecords:
            if forEmbedding {
                // A typed record projects only its known members and default-language values.
                return try templateRecords(field, forEmbedding: true).map(IPTCValue.records)
            }
            let items = try recordItems(node, key: key)
            return .records(try items.map { try readRecord($0, key: key, field: field) })
        default:
            if forEmbedding {
                switch field.kind {
                case .localizedText:
                    break // Validated and merged with the full language alternatives.
                case .orderedList, .unorderedList:
                    try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: false)
                case .resource:
                    try validateDetachableLiteral(node, key: key) {
                        Self.matches($0, name: "resource", uri: Self.rdfNamespace)
                    }
                default:
                    try validateDetachableLiteral(node, key: key)
                }
            }
            let decoded = try scalarValue(node, key: key, kind: field.kind)
            if forEmbedding, case .list(let entries) = decoded,
               entries.contains(where: { !Self.canKeepEditorialListEntry($0, field: field, allowsSupplementalBlanks: true) }) {
                throw key.unsupported
            }
            return decoded
        }
    }

    fileprivate func preserveSupplementalCategorySpaces() {
        let key = XMPProperty.supplementalCategories
        guard let node = try? property(key), let list = try? propertyArray(node, key: key, kind: "Bag") else { return }
        for (index, node) in (list.children ?? []).enumerated() {
            guard let member = node as? XMLElement, let name = member.name,
                  Self.isLiteralSupplementalCategorySpace(member) else { continue }
            // A fresh node avoids doubling Foundation's retained whitespace during serialization.
            let restored = XMLElement(name: name, stringValue: SupplementalCategorySlot.blank)
            restored.namespaces = member.namespaces?.compactMap { $0.copy() as? XMLNode }
            restored.attributes = member.attributes?.compactMap { $0.copy() as? XMLNode }
            list.replaceChild(at: index, with: restored)
        }
    }

    private static func isLiteralSupplementalCategorySpace(_ member: XMLNode) -> Bool {
        guard matches(member, name: "li", uri: rdfNamespace), let name = member.name,
              (member.children ?? []).isEmpty else { return false }
        // Foundation discards the text node but retains its original spacing for this serialization option.
        return member.xmlString(options: [.nodePreserveWhitespace]).hasSuffix("> </\(name)>")
    }

    private func scalarValue(_ node: XMLNode, key: XMPProperty, kind: IPTCFieldKind, listUsesResources: Bool = false) throws -> IPTCValue? {
        switch kind {
        case .localizedText:
            return try languageDefault(node, key: key).map(IPTCValue.text)
        case .resource:
            return .text(try resourceValue(node, key: key))
        case .orderedList, .unorderedList:
            let tag = kind == .orderedList ? "Seq" : "Bag"
            let items: [XMLNode]
            if let list = try propertyArray(node, key: key, kind: tag) { items = Self.elements(list) }
            else { items = [node] }
            let preservesSpaces = preservesSupplementalCategoryPositions
                && key.name == XMPProperty.supplementalCategories.name && key.namespace == XMPProperty.supplementalCategories.namespace
            return .list(try items.map {
                if listUsesResources { return try resourceValue($0, key: key) }
                let text = try value($0, key: key)
                if preservesSpaces, text.isEmpty, Self.isLiteralSupplementalCategorySpace($0) { return SupplementalCategorySlot.blank }
                return text
            })
        case .text, .multilineText, .dateTime, .integer:
            return .text(try value(node, key: key))
        case .orderedRecords, .unorderedRecords:
            throw key.unsupported
        }
    }

    private func resourceValue(_ node: XMLNode, key: XMPProperty) throws -> String {
        if let uri = (node as? XMLElement)?.attribute(forLocalName: "resource", uri: Self.rdfNamespace) {
            guard Self.elements(node).isEmpty, (node.stringValue ?? "").isEmpty else { throw key.unsupported }
            return uri.stringValue ?? ""
        }
        return try value(node, key: key)
    }

    fileprivate func creatorIdentity(beforeAppending addition: IPTCValue) throws -> IPTCValue? {
        let field = IPTCField.creatorIdentity
        let key = XMPProperty(field.descriptor.property)
        guard let node = try property(key) else { return nil }
        let existing = try scalarValue(node, key: key, kind: field.kind)
        // A duplicate-only append can leave the original qualified property where it is.
        if try Self.mergedEditorialAppend(addition, field: field, after: existing,
                                         metadataReaderVersion: .creatorIdentityTemplateAppend) != existing {
            try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: false)
        }
        return existing
    }

    fileprivate func inheritedEditorialAppends(
        _ additions: [IPTCField: IPTCValue], version: ImageMetadataReaderVersion
    ) throws -> [IPTCField: IPTCValue] {
        var inherited: [IPTCField: IPTCValue] = [:]
        for (field, addition) in additions.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard let existing = try editorialValue(field) else { continue }
            // A no-op can leave the original packet authoritative. Writing a new property must preserve its contents.
            if try Self.mergedEditorialAppend(addition, field: field, after: existing, metadataReaderVersion: version) != existing {
                _ = try editorialValue(field, forEmbedding: true)
            }
            inherited[field] = existing
        }
        return inherited
    }

    fileprivate static func mergedEditorialAppend(
        _ addition: IPTCValue, field: IPTCField, after existing: IPTCValue?, metadataReaderVersion: ImageMetadataReaderVersion
    ) throws -> IPTCValue? {
        let key = XMPProperty(field.descriptor.property)
        switch (field.kind, addition) {
        case (.text, .text(let text)) where field == .captionWriter:
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return existing }
            if let existing {
                guard case .text(let prior) = existing else { throw key.unsupported }
                if !prior.isEmpty { return .text(prior + "; " + text) }
            }
            return .text(text)
        case (.orderedList, .list(let entries)), (.unorderedList, .list(let entries)):
            let existingValues: [String]
            if let existing {
                guard case .list(let values) = existing else { throw key.unsupported }
                existingValues = values
            } else {
                existingValues = []
            }
            let populated = entries.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if field == .creatorIdentity, metadataReaderVersion.deduplicatesCreatorIdentityAppend, !populated.isEmpty {
                var seen = Set<String>()
                return .list((existingValues + populated).filter { seen.insert($0).inserted })
            }
            var seen = Set(existingValues)
            let added = field.kind == .unorderedList ? populated.filter { seen.insert($0).inserted } : populated
            return added.isEmpty ? existing : .list(existingValues + added)
        case (.orderedRecords, .records(let rows)), (.unorderedRecords, .records(let rows)):
            let added = rows.filter { !$0.fields.isEmpty }
            guard !added.isEmpty else { return existing }
            if let existing {
                guard case .records(let prior) = existing else { throw key.unsupported }
                return .records(prior + added)
            }
            return .records(added)
        default:
            throw key.unsupported
        }
    }

    private func appendEditorialValue(
        _ addition: IPTCValue, field: IPTCField, metadataReaderVersion: ImageMetadataReaderVersion
    ) throws -> IPTCValue? {
        let current = try editorialValue(field)
        guard let merged = try Self.mergedEditorialAppend(
            addition, field: field, after: current, metadataReaderVersion: metadataReaderVersion
        ), merged != current else {
            return current
        }
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        // Append to a real array in place to preserve qualifiers and attributes on every original item.
        if descriptor.parent == nil, case .list(let values) = merged, case .list(let original)? = current,
           values.starts(with: original), let node = try property(key), let list = try propertyArray(node, key: key, kind: field.kind == .orderedList ? "Seq" : "Bag") {
            for entry in values.dropFirst(original.count) {
                try validateEditorialText(entry)
                list.addChild(item(entry))
            }
            guard try editorialValue(field) == merged else { throw key.unsupported }
            return merged
        }
        return try setEditorialValue(.set(merged), field: field, metadataReaderVersion: metadataReaderVersion)
    }

    private static func canKeepEditorialListEntry(_ value: String, field: IPTCField, allowsSupplementalBlanks: Bool) -> Bool {
        if field == .supplementalCategories, allowsSupplementalBlanks, value == SupplementalCategorySlot.blank { return true }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func setEditorialValue(
        _ change: XMPChange<IPTCValue>, field: IPTCField, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> IPTCValue? {
        let descriptor = field.descriptor
        let key = XMPProperty(descriptor.property)
        let current = try editorialValue(field)
        var replacement: IPTCValue
        switch change {
        case .unchanged: return current
        case .set(let value): replacement = value
        case .clear:
            switch field.kind {
            case .orderedList, .unorderedList: replacement = .list([])
            case .orderedRecords, .unorderedRecords: replacement = .records([])
            default: replacement = .text("")
            }
        }
        if case .list(let entries) = replacement {
            replacement = .list(entries.filter {
                Self.canKeepEditorialListEntry($0, field: field,
                                               allowsSupplementalBlanks: metadataReaderVersion.preservesSupplementalCategoryPositions)
            })
        }
        if case .records(let rows) = replacement {
            replacement = .records(rows.filter { !$0.fields.isEmpty })
        }
        if case .text(let text) = replacement, !text.isEmpty {
            if field == .photoMechanicColorClass, Int(text).map({ (0...8).contains($0) }) != true { throw key.unsupported }
            if field == .photoMechanicTag, !["true", "false"].contains(text.lowercased()) { throw key.unsupported }
        }
        let literalComparison = metadataReaderVersion.writesMissingJPEGLegacyFields
        guard literalComparison ? !field.hasSameLiteralValue(current, replacement) : current != replacement else { return current }
        var owner: XMLElement?
        if let parent = descriptor.parent {
            let parentKey = XMPProperty(parent)
            if let container = try property(parentKey) {
                owner = try recordOwner(container, key: parentKey, forWriting: true)
            } else {
                let container = newProperty(parentKey)
                markResource(container)
                owner = container
            }
        }
        switch field.kind {
        case .orderedRecords, .unorderedRecords:
            guard case .records(let records) = replacement else { throw key.unsupported }
            try setRecords(records, for: field, key: key)
        default:
            try setScalar(replacement, key: key, kind: field.kind, owner: owner)
        }
        guard let saved = try editorialValue(field),
              literalComparison ? field.hasSameLiteralValue(saved, replacement) : saved == replacement else { throw key.unsupported }
        return saved
    }

    private func setScalar(_ replacement: IPTCValue, key: XMPProperty, kind: IPTCFieldKind, owner: XMLElement?, listUsesResources: Bool = false) throws {
        let existing = try property(key, in: owner)
        switch (kind, replacement) {
        case (.orderedList, .list(let entries)), (.unorderedList, .list(let entries)):
            for entry in entries { try validateEditorialText(entry) }
            if let existing { try validateReplaceableArray(existing, key: key, kind: kind, listUsesResources: listUsesResources) }
            existing?.detach()
            let list = newArray(key, kind: kind == .orderedList ? "Seq" : "Bag", in: owner)
            for entry in entries {
                if listUsesResources {
                    let member = rdfElement("li")
                    addResource(entry, to: member)
                    list.addChild(member)
                } else {
                    list.addChild(item(entry))
                }
            }
        case (.localizedText, .text(let text)):
            try validateEditorialText(text)
            try setLanguageDefault(key, text, in: owner)
        case (.resource, .text(let text)):
            try validateEditorialText(text)
            if let existing = existing as? XMLElement,
               let uri = existing.attribute(forLocalName: "resource", uri: Self.rdfNamespace) {
                uri.stringValue = text
            } else if let existing {
                existing.stringValue = text
            } else {
                addResource(text, to: newProperty(key, in: owner))
            }
        case (.text, .text(let text)), (.multilineText, .text(let text)), (.dateTime, .text(let text)), (.integer, .text(let text)):
            try validateEditorialText(text)
            if kind == .integer, !text.isEmpty, Int(text) == nil { throw key.unsupported }
            (existing ?? newProperty(key, in: owner)).stringValue = text
        default:
            throw key.unsupported
        }
    }

    private func validateEditorialText(_ text: String) throws {
        guard text.unicodeScalars.allSatisfy(Self.isXMLCharacter) else { throw XMPStoreError.invalidText }
    }

    private func validateReplaceableArray(_ node: XMLNode, key: XMPProperty, kind: IPTCFieldKind, listUsesResources: Bool) throws {
        let tag = kind == .orderedList ? "Seq" : "Bag"
        let members: [XMLNode]
        if let list = try propertyArray(node, key: key, kind: tag) {
            try validateDetachableContainer(node, key: key)
            try validateDetachableContainer(list, key: key)
            members = Self.elements(list)
        } else {
            members = [node]
        }
        for member in members {
            try validateDetachableLiteral(member, key: key) {
                listUsesResources && Self.matches($0, name: "resource", uri: Self.rdfNamespace)
            }
        }
    }

    private func validateDetachableContainer(_ node: XMLNode, key: XMPProperty) throws {
        guard ((node as? XMLElement)?.attributes ?? []).isEmpty else { throw key.unsupported }
        try validateTemplateContainer(node, key: key)
    }

    private func validateDetachableLiteral(
        _ node: XMLNode, key: XMPProperty, allowingAttribute: (XMLNode) -> Bool = { _ in false }
    ) throws {
        guard ((node as? XMLElement)?.attributes ?? []).allSatisfy(allowingAttribute),
              (node.children ?? []).allSatisfy({ $0.kind == .text }) else { throw key.unsupported }
    }

    private func recordOwner(_ node: XMLNode, key: XMPProperty, forWriting: Bool = false) throws -> XMLElement {
        guard let element = node as? XMLElement else { throw key.unsupported }
        let children = Self.elements(element)
        if let resource = element.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) {
            guard resource.stringValue == "Resource" else { throw key.unsupported }
            return element
        }
        if children.count == 1, let description = children.first,
           Self.matches(description, name: "Description", uri: Self.rdfNamespace) { return description }
        guard children.allSatisfy({ $0.uri != Self.rdfNamespace }) else { throw key.unsupported }
        guard forWriting else { return element }

        // Property attributes on an empty element describe an implicit resource. Adding
        // children requires an explicit resource so the original properties remain valid RDF.
        let attributes = element.attributes ?? []
        guard children.isEmpty, (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              attributes.allSatisfy({ attribute in
                  if attribute.uri == Self.rdfNamespace { return attribute.localName == "ID" }
                  return attribute.uri != nil
              }) else { throw key.unsupported }
        let description = rdfElement("Description")
        for attribute in attributes where attribute.uri != Self.xmlNamespace && attribute.uri != Self.rdfNamespace {
            attribute.detach()
            description.addAttribute(attribute)
        }
        element.addChild(description)
        return description
    }

    private func recordItems(_ node: XMLNode, key: XMPProperty) throws -> [XMLElement] {
        let children = Self.elements(node)
        guard let tag = children.first?.localName, ["Seq", "Bag"].contains(tag),
              let list = try propertyArray(node, key: key, kind: tag) else { throw key.unsupported }
        return Self.elements(list)
    }

    private func readRecord(
        _ node: XMLElement, key: XMPProperty, field: IPTCField, forEmbedding: Bool = false
    ) throws -> IPTCRecord {
        let owner = try recordOwner(node, key: key)
        var result = IPTCRecord()
        for member in field.recordFields {
            let memberKey = XMPProperty(member.property)
            if let value = try property(memberKey, in: owner) {
                if forEmbedding {
                    switch member.kind {
                    case .localizedText:
                        _ = try languageTexts(value, key: memberKey, isSource: true)
                    case .orderedList, .unorderedList:
                        break // Validated when checking the structure.
                    default:
                        try validateDetachableLiteral(value, key: memberKey) {
                            member.kind == .resource && Self.matches($0, name: "resource", uri: Self.rdfNamespace)
                        }
                    }
                }
                let decoded = try scalarValue(value, key: memberKey, kind: member.kind, listUsesResources: member.listContainsResources)
                if forEmbedding, member.kind == .localizedText, decoded == nil { throw memberKey.unsupported }
                result.fields[member] = decoded
            }
        }
        return result
    }

    private func setRecords(_ records: [IPTCRecord], for field: IPTCField, key: XMPProperty) throws {
        guard records.count <= (field.maximumRecordCount ?? .max),
              records.allSatisfy({ Set($0.fields.keys).isSubset(of: field.recordFields) }) else { throw key.unsupported }
        if field == .registryEntries {
            let requiredFields: [IPTCRecordField] = [.registryOrganizationID, .registryItemID]
            guard records.allSatisfy({ record in
                requiredFields.allSatisfy {
                    if case .text(let text) = record.fields[$0] { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return false
                }
            }) else { throw key.unsupported }
        }
        let existing = try property(key)
        let oldList = existing.flatMap { Self.elements($0).first }
        guard ((existing as? XMLElement)?.attributes ?? []).isEmpty, (oldList?.attributes ?? []).isEmpty else {
            throw key.unsupported
        }
        let originals = try existing.map { try recordItems($0, key: key) } ?? []
        let values = try originals.map { try readRecord($0, key: key, field: field) }
        let matches = matchRecords(records, to: values)
        let retained = Set(matches.compactMap(\.self))
        for index in values.indices where !retained.contains(index) {
            try validateRemovedRecord(originals[index], key: key, field: field)
            // A removal cannot identify which indistinguishable row the editor selected.
            for duplicate in retained where values[duplicate] == values[index] {
                try validateRemovedRecord(originals[duplicate], key: key, field: field)
            }
        }
        let list = oldList ?? newArray(key, kind: field.kind == .orderedRecords ? "Seq" : "Bag")
        for original in originals { original.detach() }
        for (record, match) in zip(records, matches) {
            let node = match.map { originals[$0] } ?? rdfElement("li")
            if match == nil { markResource(node) }
            list.addChild(node)
            if let match, record == values[match] { continue }
            let owner = try recordOwner(node, key: key, forWriting: true)
            for member in field.recordFields {
                let previous = match.flatMap { values[$0].fields[member] }
                let replacement = record.fields[member]
                guard previous != replacement else { continue }
                let memberKey = XMPProperty(member.property)
                if let replacement {
                    try setScalar(replacement, key: memberKey, kind: member.kind, owner: owner, listUsesResources: member.listContainsResources)
                } else if let current = try property(memberKey, in: owner) {
                    try validateRemovedMember(current, key: memberKey, field: member)
                    current.detach()
                }
            }
        }
    }

    private func matchRecords(_ records: [IPTCRecord], to originals: [IPTCRecord]) -> [Int?] {
        var matches = records.indices.map { index -> Int? in
            originals.indices.contains(index) && originals[index] == records[index] ? index : nil
        }
        let sameIndex = Set(matches.compactMap(\.self))
        let otherOriginals = originals.indices.filter { !sameIndex.contains($0) }
        let otherRecords = records.indices.filter { matches[$0] == nil }
        for index in otherRecords {
            let candidates = otherOriginals.filter { originals[$0] == records[index] }
            if candidates.count == 1, otherRecords.count(where: { records[$0] == records[index] }) == 1 {
                matches[index] = candidates.first
            }
        }

        // A changed row may keep opaque RDF only when its position and a retained modeled
        // value still identify it. Avoid transferring qualifiers to a removed or new row.
        guard records.count == originals.count else { return matches }
        let moved = Set(matches.compactMap(\.self))
        let remainingOriginals = otherOriginals.filter { !moved.contains($0) }
        let remainingRecords = otherRecords.filter { matches[$0] == nil }
        for index in remainingRecords where remainingOriginals.contains(index) {
            let anchor = originals[index].fields.contains { member, value in
                guard records[index].fields[member] == value else { return false }
                switch value {
                case .text(let text): guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                case .list(let list): guard !list.isEmpty else { return false }
                case .records: return false
                }
                return remainingOriginals.count(where: { originals[$0].fields[member] == value }) == 1
                    && remainingRecords.count(where: { records[$0].fields[member] == value }) == 1
            }
            if anchor { matches[index] = index }
        }
        return matches
    }

    private func validateRemovedRecord(_ node: XMLElement, key: XMPProperty, field: IPTCField) throws {
        let owner = try recordOwner(node, key: key)
        if owner !== node, !(node.attributes ?? []).isEmpty { throw key.unsupported }
        for element in (owner.attributes ?? []) + Self.elements(owner) {
            if Self.matches(element, name: "parseType", uri: Self.rdfNamespace) { continue }
            guard let member = field.recordFields.first(where: { Self.matches(element, name: $0.property.name, uri: $0.property.namespace) })
            else { throw key.unsupported }
            try validateRemovedMember(element, key: XMPProperty(member.property), field: member)
        }
    }

    private func validateRemovedMember(_ node: XMLNode, key: XMPProperty, field: IPTCRecordField) throws {
        let attributes = (node as? XMLElement)?.attributes ?? []
        guard attributes.allSatisfy({ field.kind == .resource && Self.matches($0, name: "resource", uri: Self.rdfNamespace) })
        else { throw key.unsupported }
        if field.kind == .localizedText, let alt = try propertyArray(node, key: key, kind: "Alt") {
            let original = try defaultEntry(in: alt, key: key)
            guard (alt.attributes ?? []).isEmpty,
                  Self.elements(alt).allSatisfy({ member in
                      original === member && (member.attributes ?? []).allSatisfy {
                          Self.matches($0, name: "lang", uri: Self.xmlNamespace)
                      }
                  }) else { throw key.unsupported }
        }
        if field.kind == .orderedList || field.kind == .unorderedList {
            try validateReplaceableArray(node, key: key, kind: field.kind, listUsesResources: field.listContainsResources)
        }
    }

    private func markResource(_ element: XMLElement) {
        element.addAttribute(XMLNode.attribute(withName: "rdf:parseType", stringValue: "Resource") as! XMLNode)
    }

    private func addResource(_ uri: String, to element: XMLElement) {
        element.addAttribute(XMLNode.attribute(withName: "rdf:resource", stringValue: uri) as! XMLNode)
    }

    private func property(_ key: XMPProperty, in owner: XMLElement? = nil) throws -> XMLNode? {
        let nodes = (owner.map { [$0] } ?? subjects).flatMap { description in
            (description.attributes ?? []).filter { Self.matches($0, name: key.name, uri: key.namespace) }
                + Self.elements(description).filter { Self.matches($0, name: key.name, uri: key.namespace) }
        }
        guard nodes.count <= 1 else { throw key.unsupported }
        return nodes.first
    }

    private func value(_ node: XMLNode, key: XMPProperty) throws -> String {
        guard Self.elements(node).isEmpty,
              (node as? XMLElement)?.attribute(forLocalName: "resource", uri: Self.rdfNamespace) == nil,
              (node as? XMLElement)?.attribute(forLocalName: "parseType", uri: Self.rdfNamespace) == nil else {
            throw key.unsupported
        }
        return node.stringValue ?? ""
    }

    private func literal(_ key: XMPProperty) throws -> String? {
        guard let node = try property(key) else { return nil }
        return try value(node, key: key)
    }

    private func setLiteral(_ key: XMPProperty, _ replacement: String?) throws {
        let current = try property(key)
        if let replacement {
            if let current {
                _ = try value(current, key: key)
                current.stringValue = replacement
            } else {
                newProperty(key).stringValue = replacement
            }
        } else if let current {
            try validateDetachableLiteral(current, key: key)
            current.detach()
        }
    }

    private func propertyArray(_ node: XMLNode, key: XMPProperty, kind: String) throws -> XMLElement? {
        let children = Self.elements(node)
        guard !children.isEmpty else { return nil }
        guard children.count == 1, let list = children.first,
              Self.matches(list, name: kind, uri: Self.rdfNamespace),
              Self.elements(list).allSatisfy({ Self.matches($0, name: "li", uri: Self.rdfNamespace) }) else {
            throw key.unsupported
        }
        return list
    }

    private func languageDefault(_ key: XMPProperty) throws -> String? {
        guard let node = try property(key) else { return nil }
        return try languageDefault(node, key: key)
    }

    private func languageDefault(_ node: XMLNode, key: XMPProperty) throws -> String? {
        guard let list = try propertyArray(node, key: key, kind: "Alt") else {
            return try value(node, key: key)
        }
        guard let entry = try defaultEntry(in: list, key: key) else { return nil }
        return try value(entry, key: key)
    }

    private func defaultEntry(in list: XMLElement, key: XMPProperty) throws -> XMLElement? {
        let entries = Self.elements(list).filter {
            let lang = $0.attribute(forLocalName: "lang", uri: Self.xmlNamespace) ?? $0.attribute(forName: "xml:lang")
            return lang?.stringValue?.caseInsensitiveCompare("x-default") == .orderedSame
        }
        guard entries.count <= 1 else { throw key.unsupported }
        return entries.first
    }

    fileprivate func languagesForEmbedding() throws -> [SavedLanguageProperty] {
        try Self.embeddingLanguageFields.compactMap { field in
            guard let node = try property(field.key) else { return nil }
            var entries = try languageTexts(node, key: field.key, isSource: true)
            if let defaultIndex = entries.firstIndex(where: { $0.identifier == "x-default" }) {
                let entry = entries.remove(at: defaultIndex)
                entries.insert(.init(language: "x-default", value: entry.value), at: 0)
            }
            return SavedLanguageProperty(field: field, entries: entries)
        }
    }

    fileprivate func verifyEmbeddingLanguages(_ expected: [SavedLanguageProperty]) throws {
        for item in expected {
            let key = item.field.key
            guard let stored = try property(key), try languageTexts(stored, key: key) == item.entries else {
                throw XMPStoreError.invalidPacket
            }
        }
    }

    fileprivate func mergeEmbeddingLanguages(
        _ saved: SavedLanguageProperty
    ) throws -> (property: SavedLanguageProperty, changed: Bool) {
        let key = saved.field.key
        var entries = saved.entries
        if let existing = try property(key) {
            if let list = try propertyArray(existing, key: key, kind: "Alt") {
                let result = try mergeEmbeddingLanguageList(list, entries: entries, key: key,
                                                            preservesDefault: saved.preservesDefault == true)
                return (SavedLanguageProperty(field: saved.field, entries: result.entries), result.changed)
            }
            let previous = try languageTexts(existing, key: key)
            if saved.preservesDefault == true, saved.defaultText == nil,
               let previousDefault = previous.first(where: { $0.identifier == "x-default" }) {
                entries.insert(previousDefault, at: 0)
            }
            if previous == entries { return (.init(field: saved.field, entries: entries), false) }
            try validateDetachableLiteral(existing, key: key)
            existing.detach()
        }
        let list = newArray(key, kind: "Alt")
        for entry in entries {
            list.addChild(languageItem(entry.value, language: entry.language))
        }
        return (.init(field: saved.field, entries: entries), true)
    }

    private func mergeEmbeddingLanguageList(
        _ list: XMLElement, entries: [SavedLanguageProperty.Text], key: XMPProperty, preservesDefault: Bool
    ) throws -> (entries: [SavedLanguageProperty.Text], changed: Bool) {
        let current = try languageNodes(in: list, key: key, isSource: false)
        var incoming = Dictionary(uniqueKeysWithValues: entries.map { ($0.identifier, $0.value) })
        var merged: [SavedLanguageProperty.Text] = []
        var existingDefault: XMLElement?
        var changed = false
        for (node, original) in current {
            if let value = incoming.removeValue(forKey: original.identifier) {
                if value != original.value {
                    try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute)
                    node.stringValue = value
                    changed = true
                }
                merged.append(.init(language: original.language, value: value))
                if original.identifier == "x-default" { existingDefault = node }
            } else if original.identifier == "x-default" && !preservesDefault {
                try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute)
                node.detach()
                changed = true
            } else {
                merged.append(original)
            }
        }
        for entry in entries where incoming[entry.identifier] != nil {
            let member = languageItem(entry.value, language: entry.language)
            if entry.identifier == "x-default" {
                list.insertChild(member, at: 0)
                merged.insert(entry, at: 0)
            } else {
                list.addChild(member)
                merged.append(entry)
            }
            changed = true
        }
        if let existingDefault, let index = merged.firstIndex(where: { $0.identifier == "x-default" }), index != 0 {
            existingDefault.detach()
            list.insertChild(existingDefault, at: 0)
            let entry = merged.remove(at: index)
            merged.insert(entry, at: 0)
            changed = true
        }
        return (merged, changed)
    }

    private func languageTexts(
        _ node: XMLNode, key: XMPProperty, isSource: Bool = false
    ) throws -> [SavedLanguageProperty.Text] {
        guard let list = try propertyArray(node, key: key, kind: "Alt") else {
            if isSource { try validateDetachableLiteral(node, key: key) }
            return [.init(language: "x-default", value: try value(node, key: key))]
        }
        if isSource {
            try validateDetachableContainer(node, key: key)
            try validateDetachableContainer(list, key: key)
        }
        return try languageNodes(in: list, key: key, isSource: isSource).map(\.1)
    }

    private func languageNodes(
        in list: XMLElement, key: XMPProperty, isSource: Bool
    ) throws -> [(XMLElement, SavedLanguageProperty.Text)] {
        var seen: Set<String> = []
        return try Self.elements(list).map { node in
            let attribute = node.attribute(forLocalName: "lang", uri: Self.xmlNamespace) ?? node.attribute(forName: "xml:lang")
            guard let language = attribute?.stringValue, !language.isEmpty,
                  !language.contains(where: \.isWhitespace), seen.insert(language.lowercased()).inserted else {
                throw key.unsupported
            }
            if isSource { try validateDetachableLiteral(node, key: key, allowingAttribute: Self.isLanguageAttribute) }
            return (node, .init(language: language, value: try value(node, key: key)))
        }
    }

    private static func isLanguageAttribute(_ attribute: XMLNode) -> Bool {
        Self.matches(attribute, name: "lang", uri: Self.xmlNamespace) || attribute.name == "xml:lang"
    }

    private func setLanguageDefault(_ key: XMPProperty, _ replacement: String?, in owner: XMLElement? = nil) throws {
        let existing = try property(key, in: owner)
        if let existing, let list = try propertyArray(existing, key: key, kind: "Alt") {
            let entry = try defaultEntry(in: list, key: key)
            if let replacement {
                if let entry {
                    _ = try value(entry, key: key)
                    entry.stringValue = replacement
                } else {
                    list.insertChild(languageItem(replacement), at: 0)
                }
            } else if let entry {
                try validateDetachableLiteral(entry, key: key) {
                    Self.matches($0, name: "lang", uri: Self.xmlNamespace) || $0.name == "xml:lang"
                }
                if Self.elements(list).count == 1 {
                    try validateDetachableContainer(existing, key: key)
                    try validateDetachableContainer(list, key: key)
                    existing.detach()
                } else {
                    entry.detach()
                }
            }
            return
        }
        if let existing {
            try validateDetachableLiteral(existing, key: key)
            existing.detach()
        }
        guard let replacement else { return }
        newArray(key, kind: "Alt", in: owner).addChild(languageItem(replacement))
    }

    private func values(_ key: XMPProperty, as kind: String) throws -> [String] {
        guard let node = try property(key) else { return [] }
        guard let list = try propertyArray(node, key: key, kind: kind) else {
            return [try value(node, key: key)]
        }
        return try Self.elements(list).map { try value($0, key: key) }
    }

    fileprivate func creatorNames() throws -> [String] {
        try values(.creator, as: "Seq")
    }

    fileprivate func creatorSequenceForEmbedding() throws -> [String]? {
        guard let node = try property(.creator) else { return nil }
        let names = try creatorNames()
        try validateReplaceableArray(node, key: .creator, kind: .orderedList, listUsesResources: false)
        guard names.count != 1 else { return nil }
        guard names.allSatisfy({ !$0.isEmpty }) else { throw XMPProperty.creator.unsupported }
        return names
    }

    fileprivate func replaceCreatorSequence(_ names: [String]) throws -> Bool {
        let original = try property(.creator)
        if let node = original {
            guard try creatorNames() != names else { return false }
            try validateReplaceableArray(node, key: .creator, kind: .orderedList, listUsesResources: false)
            node.detach()
        }
        setTemplateValues(.creator, values: names, array: "Seq")
        return true
    }

    private func setCreator(_ replacement: String?) throws {
        let existing = try property(.creator)
        let list = try existing.flatMap { try propertyArray($0, key: .creator, kind: "Seq") }
        let entries = list.map(Self.elements) ?? []
        if entries.count > 1, replacement?.isEmpty ?? true {
            throw XMPProperty.creator.unsupported
        }
        guard let replacement else {
            if let existing {
                try validateReplaceableArray(existing, key: .creator, kind: .orderedList, listUsesResources: false)
                existing.detach()
            }
            return
        }
        if let list {
            if let first = entries.first {
                first.stringValue = replacement
            } else {
                list.addChild(item(replacement))
            }
        } else {
            if let existing {
                try validateDetachableLiteral(existing, key: .creator)
                existing.detach()
            }
            newArray(.creator, kind: "Seq").addChild(item(replacement))
        }
    }

    private func removeKeywords() throws {
        guard let existing = try property(.keywords) else { return }
        try validateReplaceableArray(existing, key: .keywords, kind: .unorderedList, listUsesResources: false)
        existing.detach()
    }

    private func replaceKeywords(_ entries: [String]) throws {
        try removeKeywords()
        let list = newArray(.keywords, kind: "Bag")
        entries.forEach { list.addChild(item($0)) }
    }

    private func appendKeywords(_ entries: [String]) throws {
        if let existing = try property(.keywords),
           let list = try propertyArray(existing, key: .keywords, kind: "Bag") {
            entries.forEach { list.addChild(item($0)) }
        } else {
            try replaceKeywords(values(.keywords, as: "Bag").filter { !$0.isEmpty } + entries)
        }
    }

    private func newProperty(_ key: XMPProperty, in owner: XMLElement? = nil) -> XMLElement {
        let description: XMLElement
        if let owner {
            description = owner
        } else if let subject = subjects.first {
            description = subject
        } else {
            description = rdfElement("Description")
            description.addAttribute(XMLNode.attribute(withName: "rdf:about", stringValue: "") as! XMLNode)
            rdf.addChild(description)
        }
        let element = XMLElement(name: key.qualifiedName, uri: key.namespace)
        element.addNamespace(XMLNode.namespace(withName: key.prefix, stringValue: key.namespace) as! XMLNode)
        description.addChild(element)
        return element
    }

    private func newArray(_ key: XMPProperty, kind: String, in owner: XMLElement? = nil) -> XMLElement {
        let list = rdfElement(kind)
        newProperty(key, in: owner).addChild(list)
        return list
    }

    private func rdfElement(_ name: String) -> XMLElement {
        let element = XMLElement(name: "rdf:\(name)", uri: Self.rdfNamespace)
        element.addNamespace(XMLNode.namespace(withName: "rdf", stringValue: Self.rdfNamespace) as! XMLNode)
        return element
    }

    private func item(_ content: String) -> XMLElement {
        let element = rdfElement("li")
        element.stringValue = content
        return element
    }

    private func languageItem(_ content: String, language: String = "x-default") -> XMLElement {
        let element = item(content)
        element.addAttribute(XMLNode.attribute(withName: "xml:lang", stringValue: language) as! XMLNode)
        return element
    }
}

private struct MetadataFileContents {
    let data: Data?
    let version: XMPVersion
    let state: stat?

    static let missing = MetadataFileContents(data: nil, version: .missing, state: nil)

    func snapshot() throws -> XMPSnapshot {
        try XMPPacket(data).snapshot(version: version)
    }
}

private final class MetadataFileDirectory: Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case sidecar
        case jpeg
        case dng
        case arw
        case cr3
        case nef
        case qualifiedRAW(QualifiedRAWXMPLayout.Format)

        init(_ format: MetadataEmbeddingFormat) {
            self = switch format {
            case .jpeg: .jpeg
            case .dng: .dng
            case .arw: .arw
            case .cr3: .cr3
            case .nef: .nef
            case .cr2: .qualifiedRAW(.cr2)
            case .orf: .qualifiedRAW(.orf)
            case .pef: .qualifiedRAW(.pef)
            }
        }

        var writesRAWPacket: Bool { imageKind == .raw }

        var imageKind: PhotoFile.Kind? {
            switch self {
            case .sidecar: nil
            case .jpeg: .raster
            case .dng, .arw, .cr3, .nef, .qualifiedRAW: .raw
            }
        }

        var formatError: XMPStoreError {
            switch self {
            case .sidecar: .invalidLocation
            case .jpeg: .unsupportedJPEG
            case .dng: .unsupportedDNG
            case .arw: .unsupportedARW
            case .cr3: .unsupportedCR3
            case .nef: .unsupportedNEF
            case .qualifiedRAW(let format): format.unsupported
            }
        }

        var limit: Int {
            switch self {
            case .sidecar: 16 * 1024 * 1024
            case .jpeg: JPEGXMPLayout.fileLimit
            case .dng: DNGXMPLayout.fileLimit
            case .arw: SonyARWXMPLayout.fileLimit
            case .cr3: TIFFXMPDirectory.fileLimit
            case .nef: NikonRAWXMPLayout.fileLimit
            case .qualifiedRAW: QualifiedRAWXMPLayout.fileLimit
            }
        }

        var sizeError: XMPStoreError {
            switch self {
            case .sidecar: .tooLarge
            case .jpeg: .jpegTooLarge
            case .dng: .dngTooLarge
            case .arw: .arwTooLarge
            case .cr3: .cr3TooLarge
            case .nef: .nefTooLarge
            case .qualifiedRAW(let format): format.fileTooLarge
            }
        }
    }

    private let descriptor: Int32
    private let parent: URL
    private let name: String
    private let kind: Kind

    init(_ url: URL, kind: Kind = .sidecar) throws {
        let supported = switch kind {
        case .sidecar: url.pathExtension.caseInsensitiveCompare("xmp") == .orderedSame
        case .jpeg: PhotoFile.Kind.isJPEGExtension(url.pathExtension)
        case .dng: url.pathExtension.caseInsensitiveCompare("dng") == .orderedSame
        case .arw: url.pathExtension.caseInsensitiveCompare("arw") == .orderedSame
        case .cr3: url.pathExtension.caseInsensitiveCompare("cr3") == .orderedSame
        case .nef: url.pathExtension.caseInsensitiveCompare("nef") == .orderedSame
        case .qualifiedRAW(let format): url.pathExtension.lowercased() == format.rawValue
        }
        guard url.isFileURL, supported else { throw kind.formatError }
        self.kind = kind
        parent = url.deletingLastPathComponent()
        name = url.lastPathComponent
        guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0) else {
            throw XMPStoreError.invalidLocation
        }
        descriptor = parent.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw XMPStoreError.io("Open metadata folder", errno) }
    }

    deinit { close(descriptor) }

    func identity() throws -> MetadataDirectoryIdentity {
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw XMPStoreError.io("Inspect metadata folder", errno) }
        return MetadataDirectoryIdentity(device: state.st_dev, inode: state.st_ino)
    }

    func read(keepingData: Bool = true) throws -> MetadataFileContents {
        try read(name, keepingData: keepingData)
    }

    func checked(_ expected: XMPVersion, keepingData: Bool = true) throws -> MetadataFileContents {
        let current = try read(keepingData: keepingData)
        guard current.version == expected else { throw XMPStoreError.conflict }
        return current
    }

    func checkForManifestSidecars() throws {
        // The validator may locate an external manifest beside either the full name or the stem.
        let stem = (name as NSString).deletingPathExtension
        for basename in [name, stem] {
            for suffix in [".c2pa", ".C2PA"] {
                var state = stat()
                if fstatat(descriptor, basename + suffix, &state, AT_SYMLINK_NOFOLLOW) == 0 {
                    throw kind == .jpeg ? XMPStoreError.protectedJPEG : kind.formatError
                }
                let code = errno
                // An overlong leaf cannot exist. The alternate filename may still fit.
                if code != ENOENT, code != ENAMETOOLONG { throw XMPStoreError.io("Check content credentials", code) }
            }
        }
    }

    func publish(
        _ data: Data,
        replacing current: MetadataFileContents,
        keepingData: Bool = true,
        willExchange: (@Sendable (stat) -> Void)? = nil,
        didPublish: (() -> Void)? = nil,
        didRestoreDisplacedVersion: (() -> Void)? = nil,
        afterExchange: (@Sendable () -> Void)? = nil,
        beforeExchange: ((XMPVersion) throws -> Void)? = nil,
        verifyStaged: ((Data) throws -> Void)? = nil,
        beforePublish: (@Sendable () throws -> Void)?
    ) throws -> MetadataFileContents {
        try requireWritableAPFS()
        let temporary = ".frame-review-xmp-\(UUID().uuidString).tmp"
        let stage = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard stage >= 0 else { throw XMPStoreError.io("Create XMP staging file", errno) }
        var cleanup = true
        defer {
            close(stage)
            if cleanup { unlinkat(descriptor, temporary, 0) }
        }
        if current.version.exists, kind == .sidecar { try copyPermissionsAndAttributes(to: stage, expected: current.version) }
        try write(data, to: stage)
        if kind.imageKind != nil { try copyPermissionsAndAttributes(to: stage, expected: current.version) }
        guard fsync(stage) == 0 else { throw XMPStoreError.io("Sync XMP staging file", errno) }
        let staged = try read(temporary, keepingData: verifyStaged != nil)
        let newVersion = staged.version
        guard let stagedState = staged.state, newVersion.digest == Data(SHA256.hash(data: data)) else {
            throw XMPStoreError.conflict
        }
        if let verifyStaged {
            guard let data = staged.data else { throw XMPStoreError.conflict }
            try verifyStaged(data)
        }
        try beforeExchange?(newVersion)
        let checked = try checked(current.version, keepingData: false)
        if kind.imageKind != nil, checked.state?.st_nlink != 1 { throw kind.formatError }
        try beforePublish?()
        try Task.checkCancellation()
        let flags = current.version.exists ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        willExchange?(stagedState)
        guard renameatx_np(descriptor, temporary, descriptor, name, flags) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOENT { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Publish metadata file", code)
        }
        didPublish?()
        // The staging name now contains the previous revision after an exchange.
        // Keep it if validation fails so another writer's data stays recoverable.
        cleanup = !current.version.exists
        afterExchange?()
        if current.version.exists {
            let displaced = try recoveryRead(temporary)
            guard displaced.version == current.version else {
                do {
                    try restoreDisplacedVersion(displaced.version, published: newVersion, using: temporary)
                } catch {
                    throw recoveryError(temporary)
                }
                cleanup = true
                didRestoreDisplacedVersion?()
                throw XMPStoreError.conflict
            }
        }
        let saved: MetadataFileContents
        do {
            saved = try read(keepingData: keepingData)
            guard saved.version == newVersion else { throw XMPStoreError.conflict }
            if let imageKind = kind.imageKind, let state = saved.state {
                let url = parent.appendingPathComponent(name)
                guard PhotoFile(url: url, kind: imageKind, fileState: state).isCurrent() else {
                    throw XMPStoreError.conflict
                }
            }
            if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
        } catch {
            if current.version.exists { throw recoveryError(temporary) }
            throw error
        }
        cleanup = true
        return saved
    }

    func removeVerifiedSidecar(
        _ current: MetadataFileContents,
        didPublish: () -> Void,
        didRestoreDisplacedVersion: () -> Void,
        afterMove: (@Sendable () -> Void)?,
        beforeRemove: @Sendable () throws -> Void
    ) throws {
        try requireWritableAPFS()
        guard current.version.exists else { throw XMPStoreError.conflict }
        _ = try checked(current.version, keepingData: false)
        try beforeRemove()
        try Task.checkCancellation()
        let temporary = ".frame-review-xmp-\(UUID().uuidString).tmp"
        guard renameatx_np(descriptor, name, descriptor, temporary, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOENT { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Move sidecar for removal", code)
        }
        didPublish()
        afterMove?()
        let displaced = try recoveryRead(temporary)
        guard displaced.version.exists else { throw XMPStoreError.conflict }
        if displaced.version != current.version {
            var restoredName = false
            do {
                try requireCurrentDirectory()
                _ = try checked(.missing, keepingData: false)
                guard try read(temporary, keepingData: false).version == displaced.version,
                      renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw XMPStoreError.conflict
                }
                restoredName = true
                if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
                _ = try checked(displaced.version, keepingData: false)
                try requireCurrentDirectory()
            } catch {
                if restoredName { throw error }
                throw recoveryError(temporary)
            }
            didRestoreDisplacedVersion()
            throw XMPStoreError.conflict
        }

        do {
            try requireCurrentDirectory()
            _ = try checked(.missing, keepingData: false)
            if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
            guard try read(temporary, keepingData: false).version == current.version,
                  unlinkat(descriptor, temporary, 0) == 0 else { throw XMPStoreError.conflict }
        } catch {
            throw recoveryError(temporary)
        }
        _ = try checked(.missing, keepingData: false)
    }

    private func restoreDisplacedVersion(_ displaced: XMPVersion, published: XMPVersion, using temporary: String) throws {
        try requireCurrentDirectory()
        guard displaced.exists, try read(temporary, keepingData: false).version == displaced,
              try read(keepingData: false).version == published else {
            throw XMPStoreError.conflict
        }
        guard renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_SWAP)) == 0 else {
            throw XMPStoreError.io("Restore displaced metadata file", errno)
        }
        if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
        guard try read(temporary, keepingData: false).version == published,
              try read(keepingData: false).version == displaced else {
            throw XMPStoreError.conflict
        }
        try requireCurrentDirectory()
    }

    private func requireCurrentDirectory() throws {
        let visible = try MetadataFileDirectory(parent.appendingPathComponent(name), kind: kind)
        guard try visible.identity() == identity() else { throw XMPStoreError.conflict }
    }

    private func requireWritableAPFS() throws {
        var information = statfs()
        guard fstatfs(descriptor, &information) == 0 else {
            throw XMPStoreError.io("Inspect metadata volume", errno)
        }
        let fileSystem = withUnsafeBytes(of: &information.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard fileSystem == "apfs", information.f_flags & UInt32(MNT_LOCAL) != 0,
              information.f_flags & UInt32(MNT_RDONLY) == 0 else {
            throw XMPStoreError.readOnlyVolume
        }
    }

    private func recoveryRead(_ name: String) throws -> MetadataFileContents {
        do { return try read(name, keepingData: false) }
        catch { throw recoveryError(name) }
    }

    private func recoveryError(_ name: String) -> XMPStoreError {
        .recoveryCopy(parent.appendingPathComponent(name))
    }

    private func read(_ name: String, keepingData: Bool) throws -> MetadataFileContents {
        let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        return try Self.readContents(from: file, kind: kind, keepingData: keepingData)
    }

    static func readSelectedXMP(_ url: URL) throws -> MetadataFileContents {
        // Read-only callers need no directory descriptor for sibling lookup or publication.
        guard url.isFileURL, url.pathExtension.caseInsensitiveCompare("xmp") == .orderedSame else {
            throw XMPStoreError.invalidLocation
        }
        return try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw XMPStoreError.invalidLocation }
            let file = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            return try readContents(from: file, kind: .sidecar, keepingData: true)
        }
    }

    private static func readContents(from file: Int32, kind: Kind, keepingData: Bool) throws -> MetadataFileContents {
        guard file >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            if code == ELOOP { throw XMPStoreError.invalidLocation }
            throw XMPStoreError.io("Open metadata file", code)
        }
        defer { close(file) }

        let before = try fileState(file)
        let limit = kind.limit
        guard before.st_size <= limit else { throw kind.sizeError }
        var data = Data()
        if keepingData { data.reserveCapacity(Int(before.st_size)) }
        var hash = SHA256()
        var bytesRead = 0
        let bufferSize = Int(min(1_048_576, max(4_096, before.st_size)))
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while true {
            let count = Darwin.read(file, buffer, bufferSize)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw XMPStoreError.io("Read metadata file", errno)
            }
            bytesRead += count
            guard bytesRead <= limit else { throw kind.sizeError }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            if keepingData { data.append(buffer, count: count) }
        }
        let after = try fileState(file)
        guard before.st_size == after.st_size, bytesRead == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw XMPStoreError.conflict
        }
        return MetadataFileContents(data: keepingData ? data : nil, version: XMPVersion(
            digest: Data(hash.finalize()),
            device: after.st_dev,
            inode: after.st_ino
        ), state: after)
    }

    private static func fileState(_ file: Int32) throws -> stat {
        var information = stat()
        guard fstat(file, &information) == 0 else { throw XMPStoreError.io("Inspect metadata file", errno) }
        guard information.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
            throw XMPStoreError.invalidLocation
        }
        return information
    }

    private func copyPermissionsAndAttributes(to stage: Int32, expected: XMPVersion) throws {
        if kind.imageKind != nil, faccessat(descriptor, name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) != 0 {
            throw XMPStoreError.io("Check permission to edit image metadata", errno)
        }
        // A write-open can update the original's quarantine attributes in the app sandbox.
        let accessMode = kind.imageKind == nil ? O_RDWR : O_RDONLY
        let file = openat(descriptor, name, accessMode | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            let code = errno
            if code == ENOENT || code == ELOOP { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Open existing metadata file", code)
        }
        defer { close(file) }
        let information = try Self.fileState(file)
        guard information.st_dev == expected.device, information.st_ino == expected.inode else {
            throw XMPStoreError.conflict
        }
        if kind.imageKind != nil {
            guard fcopyfile(file, stage, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw XMPStoreError.io("Preserve image file attributes", errno)
            }
            // COPYFILE_STAT preserves the modification time but leaves creation time at staging.
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
            var creationTime = information.st_birthtimespec
            guard fsetattrlist(stage, &attributes, &creationTime, MemoryLayout<timespec>.size, 0) == 0 else {
                throw XMPStoreError.io("Preserve image creation time", errno)
            }
            let copy = try Self.fileState(stage)
            guard copy.st_mode == information.st_mode, copy.st_uid == information.st_uid,
                  copy.st_gid == information.st_gid, copy.st_flags == information.st_flags,
                  copy.st_mtimespec.tv_sec == information.st_mtimespec.tv_sec,
                  copy.st_mtimespec.tv_nsec == information.st_mtimespec.tv_nsec,
                  copy.st_birthtimespec.tv_sec == information.st_birthtimespec.tv_sec,
                  copy.st_birthtimespec.tv_nsec == information.st_birthtimespec.tv_nsec else {
                throw XMPStoreError.io("Verify preserved image file attributes", EPERM)
            }
            return
        }
        guard fchmod(stage, information.st_mode & UInt16(0o777)) == 0,
              fcopyfile(file, stage, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else {
            throw XMPStoreError.io("Preserve XMP file attributes", errno)
        }
    }

    private func write(_ bytes: Data, to file: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let position = start.advanced(by: buffer.count - remaining)
                let count = Darwin.write(file, position, remaining)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw XMPStoreError.io("Write XMP staging file", count == 0 ? EIO : errno) }
                remaining -= count
            }
        }
    }
}
