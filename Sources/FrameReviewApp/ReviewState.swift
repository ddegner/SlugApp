import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum ReviewSort: String, Codable, CaseIterable, Identifiable {
    case filename = "Filename"
    case captured = "Capture time"
    case modified = "Modification time"
    case colorClass = "Color Class"
    case rating = "Rating"
    case arrangement = "Arrangement"
    case custom = "Custom"
    static let builtInChoices = allCases.filter { $0 != .custom }
    var id: String { rawValue }
}

enum LocalLabel: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case red = "Red"
    case orange = "Orange"
    case amber = "Amber"
    case green = "Green"
    case blue = "Blue"
    case pink = "Pink"
    case violet = "Violet"
    case trash = "Trash"

    private static let classOrder: [Self] = [.none, .red, .orange, .amber, .green, .blue, .pink, .violet, .trash]
    private static let portableLabels: [String: Self] = {
        var labels: [String: Self] = [:]
        labels[""] = Self.none
        for label in classOrder where label != .none {
            labels[label.title.lowercased()] = label
            labels[label.rawValue.lowercased()] = label
        }
        return labels
    }()

    var id: String { rawValue }
    var photoMechanicClass: Int { Self.classOrder.firstIndex(of: self) ?? 0 }

    init?(photoMechanicClass number: Int) {
        guard Self.classOrder.indices.contains(number) else { return nil }
        self = Self.classOrder[number]
    }

    var title: String {
        switch self {
        case .amber: "Yellow"
        case .violet: "Purple"
        default: rawValue
        }
    }

    func matches(_ portable: String) -> Bool {
        if self == .none { return portable.isEmpty }
        return portable.caseInsensitiveCompare(title) == .orderedSame ||
            portable.caseInsensitiveCompare(rawValue) == .orderedSame
    }

    static func matchingPortableLabel(_ text: String) -> Self? {
        if let label = portableLabels[text.lowercased()] { return label }
        guard text.utf8.contains(where: { $0 >= 128 }) else { return nil }
        return classOrder.first { $0.matches(text) }
    }

    static func effectiveClass(portable: String?, local: Self) -> Self {
        guard let portable else { return local }
        return matchingPortableLabel(portable) ?? .none
    }

    static func capturesByClass(
        _ filenameOrder: [PhotoCapture], labels: [String: String], marks: [String: LocalMark]
    ) -> [PhotoCapture] {
        var classes = Array(repeating: [PhotoCapture](), count: classOrder.count)
        for capture in filenameOrder {
            let label = effectiveClass(portable: labels[capture.id], local: marks[capture.id]?.label ?? .none)
            classes[label.photoMechanicClass].append(capture)
        }
        // Each group retains filename order. The unclassified group follows the numbered classes.
        var result: [PhotoCapture] = []
        result.reserveCapacity(filenameOrder.count)
        for group in classes.dropFirst() { result.append(contentsOf: group) }
        result.append(contentsOf: classes[0])
        return result
    }

    var swatchColor: NSColor? {
        switch self {
        case .none: nil
        case .red: .systemRed
        case .orange: .systemOrange
        case .amber: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .pink: .systemPink
        case .violet: .systemPurple
        case .trash: .black
        }
    }

    static func swatchColor(for label: String) -> NSColor? {
        guard !label.isEmpty else { return nil }
        return allCases.first(where: { $0.matches(label) })?.swatchColor ?? .systemGray
    }
}

struct LocalMark: Codable, Equatable, Sendable {
    var picked = false
    var label: LocalLabel = .none
    var usesStemID: Bool?
}

enum ReviewScope: String, Codable, CaseIterable, Identifiable {
    case all = "All frames"
    case selected = "Selected"
    case picks = "Picks"
    case untagged = "Untagged"

    var id: String { rawValue }
    var title: String { self == .picks ? "Tagged" : rawValue }
    var filtersByTag: Bool { self == .picks || self == .untagged }
}

enum ReviewFilterCommand: Equatable {
    case scope(ReviewScope)
    case rating(Int)
    case label(LocalLabel)
    case allRatings
    case allColors

    private static let scopes: [ReviewScope] = [.all, .selected, .picks, .untagged]
    private static let firstFunctionKey = Int(NSF1FunctionKey)

    init?(key: String?, modifiers: NSEvent.ModifierFlags) {
        guard let key, key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first else { return nil }
        let number = Int(scalar.value) - Self.firstFunctionKey + 1
        switch modifiers {
        case [] where (1...4).contains(number):
            self = .scope(Self.scopes[number - 1])
        case [.command, .shift] where (1...5).contains(number):
            self = .rating(number)
        case [.command, .control] where (1...9).contains(number):
            guard let label = LocalLabel(photoMechanicClass: number == 9 ? 0 : number) else { return nil }
            self = .label(label)
        default:
            return nil
        }
    }

    var title: String {
        switch self {
        case .scope(let scope): scope.title
        case .rating(0): "Unrated"
        case .rating(1): "1 Star"
        case .rating(let number): "\(number) Stars"
        case .label(.none): "No Color"
        case .label(let label): label.title
        case .allRatings: "All Ratings"
        case .allColors: "All Colors"
        }
    }

    var functionKey: Character? {
        let number: Int? = switch self {
        case .scope(let scope): Self.scopes.firstIndex(of: scope).map { $0 + 1 }
        case .rating(let rating): (1...5).contains(rating) ? rating : nil
        case .label(let label): label == .none ? 9 : label.photoMechanicClass
        case .allRatings, .allColors: nil
        }
        return number.flatMap { UnicodeScalar(Self.firstFunctionKey + $0 - 1) }.map(Character.init)
    }
}

enum ReviewMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case preview = "Preview"
    case compare = "Compare"
    var id: String { rawValue }
}

enum ReviewPreviewLayout: Equatable {
    case single
    case horizontal
    case vertical
}

struct ContactSheetRevealRequest: Equatable {
    let captureID: String
    let token = UUID()
}

enum MarkAdvance {
    case focusedFrame
    case removedFocusedFrame
    case removedSelection
}

struct ReviewPreferences: Codable, Equatable {
    static let thumbnailSizeRange: ClosedRange<Double> = 106...300
    static let thumbnailSizeStep: Double = 14

    var autoAdvance = true
    var thumbnailSize: Double = 174
    var showInspector = false
    var preferPairedJPEG = true
    var inspectorLayout: InspectorLayout?
    private var metadataWritePreference: String?

    var metadataWriteMode: MetadataWritePolicy {
        get { metadataWritePreference.flatMap(MetadataWritePolicy.init(rawValue:)) ?? .default }
        set { metadataWritePreference = newValue.rawValue }
    }

    var embedInJPEGs: Bool {
        get { metadataWriteMode.embedsJPEG }
        set { metadataWriteMode = MetadataWritePolicy(embedsJPEG: newValue, embedsRAW: embedInRAWs) }
    }

    var embedInRAWs: Bool {
        get { metadataWriteMode.embedsRAW }
        set { metadataWriteMode = MetadataWritePolicy(embedsJPEG: embedInJPEGs, embedsRAW: newValue) }
    }
}

struct SavedWorkspace: Codable {
    var marks: [String: LocalMark] = [:]
    var foldersIncludingSubfolders: Set<String>?
    var renamePrefix = ""
    var template: CaptionTemplate = CaptionTemplate()
    var captionTemplates: [CaptionTemplatePreset]?
    var copyPhotoOptions: CopyPhotoOptions?
    var copyPhotoPresets: [CopyPhotoPreset]?
    var ingestOptions: IngestOptions?
    var defaultIngestDestination: FolderReference?
    var defaultIngestDestinationPath: String?
    var ingestPresets: [IngestPreset]?
    var autoIngestRules: [AutoIngestRule]?
    var externalEditorPath: String?
    var externalEditorBookmark: Data?
    var externalEditorPreferences: ExternalEditorPreferences?
    var customSortPresets: [ReviewCustomSortPreset]?

    var reviewSortPresets: [ReviewCustomSortPreset] {
        ReviewCustomSortPreset.defaults.map { standard in
            customSortPresets?.first { $0.slot == standard.slot } ?? standard
        }
    }

    var namedCaptionTemplates: [CaptionTemplatePreset] { captionTemplates ?? [] }

    func resolveCaptionTemplate(id: UUID?) throws -> CaptionTemplate {
        guard let id else { return template }
        guard let preset = namedCaptionTemplates.first(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        return preset.template
    }

    func captionTemplateName(id: UUID?) -> String {
        guard let id else { return "Current Template" }
        return namedCaptionTemplates.first(where: { $0.id == id })?.name ?? "Unavailable Template"
    }
}

struct CaptionTemplatePreset: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var template: CaptionTemplate
    var ingestLayout: MetadataTemplateLayout? = nil
    var ingestReverseGeocodesGPS: Bool? = nil
}

enum CaptionTemplateLibraryError: LocalizedError, Equatable {
    case invalidName
    case duplicateName
    case emptyTemplate
    case missing

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a template name without line breaks or control characters."
        case .duplicateName: "A saved template already has that name."
        case .emptyTemplate: "Add a metadata value or choose Clear before saving a named template."
        case .missing: "This saved caption template is unavailable. Choose another template."
        }
    }
}

struct ReviewPosition: Codable, Equatable {
    var captureID: String
    let index: Int
}

struct SavedReviewSession: Codable, Equatable {
    let folderPath: String
    let scope: ReviewScope
    let sort: ReviewSort
    let customSortSlot: Int?
    let reverse: Bool
    let enabledRatings: Set<Int>
    let enabledColors: Set<LocalLabel>
    let query: String
    let position: ReviewPosition?
    let selectedIDs: Set<String>?
    let findSelectsMatches: Bool

    private enum CodingKeys: String, CodingKey {
        case folderPath, scope, sort, reverse, enabledRatings, enabledColors, query, position, selectedIDs, customSortSlot
        case minimumRating, label, findSelectsMatches
    }

    init(
        folderPath: String, scope: ReviewScope, sort: ReviewSort, reverse: Bool,
        enabledRatings: Set<Int>, enabledColors: Set<LocalLabel>, query: String,
        position: ReviewPosition?, selectedIDs: Set<String>?, customSortSlot: Int? = nil,
        findSelectsMatches: Bool = false
    ) {
        self.folderPath = folderPath
        self.scope = scope
        self.sort = sort
        self.customSortSlot = customSortSlot
        self.reverse = reverse
        self.enabledRatings = enabledRatings.intersection(ReviewTab.allRatings)
        self.enabledColors = enabledColors
        self.query = query
        self.position = position
        self.selectedIDs = selectedIDs
        self.findSelectsMatches = findSelectsMatches
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let ratings: Set<Int>
        if let stored = try values.decodeIfPresent(Set<Int>.self, forKey: .enabledRatings) {
            ratings = stored
        } else {
            let minimum = try values.decodeIfPresent(Int.self, forKey: .minimumRating) ?? 0
            ratings = Set(min(5, max(0, minimum))...5)
        }
        let colors: Set<LocalLabel>
        if let stored = try values.decodeIfPresent(Set<LocalLabel>.self, forKey: .enabledColors) {
            colors = stored
        } else if let label = try values.decodeIfPresent(LocalLabel.self, forKey: .label) {
            colors = [label]
        } else {
            colors = ReviewTab.allColors
        }
        try self.init(
            folderPath: values.decode(String.self, forKey: .folderPath),
            scope: values.decode(ReviewScope.self, forKey: .scope),
            sort: values.decode(ReviewSort.self, forKey: .sort),
            reverse: values.decode(Bool.self, forKey: .reverse),
            enabledRatings: ratings, enabledColors: colors,
            query: values.decode(String.self, forKey: .query),
            position: values.decodeIfPresent(ReviewPosition.self, forKey: .position),
            selectedIDs: values.decodeIfPresent(Set<String>.self, forKey: .selectedIDs),
            customSortSlot: values.decodeIfPresent(Int.self, forKey: .customSortSlot),
            findSelectsMatches: values.decodeIfPresent(Bool.self, forKey: .findSelectsMatches) ?? false
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(folderPath, forKey: .folderPath)
        try values.encode(scope, forKey: .scope)
        try values.encode(sort, forKey: .sort)
        try values.encodeIfPresent(customSortSlot, forKey: .customSortSlot)
        try values.encode(reverse, forKey: .reverse)
        try values.encode(enabledRatings.sorted(), forKey: .enabledRatings)
        try values.encode(LocalLabel.allCases.filter(enabledColors.contains), forKey: .enabledColors)
        try values.encode(query, forKey: .query)
        try values.encodeIfPresent(position, forKey: .position)
        try values.encodeIfPresent(selectedIDs, forKey: .selectedIDs)
        if findSelectsMatches { try values.encode(true, forKey: .findSelectsMatches) }
    }
}

enum CaptionTemplateAction: String, Codable {
    case leaveAsIs = "Leave As Is"
    case replace = "Replace"
    case prefix = "Prefix"
    case append = "Append"
    case clear = "Clear"
}

enum CaptionTemplateField: String, CaseIterable, Codable, CodingKeyRepresentable, Identifiable {
    case caption, headline, keywords, creator, credit, copyright

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var text: WritableKeyPath<CaptionTemplate, String> {
        switch self {
        case .caption: \.caption
        case .headline: \.headline
        case .keywords: \.keywordText
        case .creator: \.creator
        case .credit: \.credit
        case .copyright: \.copyright
        }
    }

    var actions: [CaptionTemplateAction] {
        switch self {
        case .caption: [.leaveAsIs, .replace, .prefix, .append, .clear]
        case .keywords: [.leaveAsIs, .replace, .append, .clear]
        default: [.leaveAsIs, .replace, .clear]
        }
    }
}

enum IPTCTemplateAction: String {
    case leaveAsIs = "Leave As Is"
    case set = "Set"
    case fixedDay = "Fixed Date"
    case today = "Today"
    case captureTime = "Capture Time"
    case append = "Append"
    case clear = "Clear"
    case slots = "Slots"

    static func supportsAppend(_ field: IPTCField) -> Bool {
        field.supportsTemplateAppend
    }

    static func choices(for field: IPTCField) -> [Self] {
        if field == .dateCreated { return [.leaveAsIs, .set, .fixedDay, .today, .captureTime, .clear] }
        return supportsAppend(field) ? [.leaveAsIs, .set, .append, .clear] : [.leaveAsIs, .set, .clear]
    }
}

extension IPTCFieldKind {
    var emptyValue: IPTCValue {
        switch self {
        case .orderedList, .unorderedList: .list([])
        case .orderedRecords, .unorderedRecords: .records([])
        default: .text("")
        }
    }
}

func normalizeCaptionLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
}

enum FlatKeywordInput {
    static func split(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func editorText(_ keywords: [String]) -> String {
        keywords.map { keyword in
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard keyword.isEmpty || keyword != trimmed || keyword.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline })
            else { return keyword }
            return "\"" + keyword.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ", ")
    }

    /// Quoted terms preserve literal commas. A partly entered quote does not change the draft.
    static func parseEditorText(_ text: String) -> [String]? {
        guard text.contains("\"") else { return split(text) }
        var keywords: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            remaining = remaining.drop(while: \.isWhitespace)
            if remaining.first == "\"" {
                remaining = remaining.dropFirst()
                guard let keyword = takeQuotedKeyword(from: &remaining) else { return nil }
                remaining = remaining.drop(while: \.isWhitespace)
                guard remaining.isEmpty || remaining.first == "," else { return nil }
                keywords.append(keyword)
            } else {
                let end = remaining.firstIndex(of: ",") ?? remaining.endIndex
                let keyword = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                if !keyword.isEmpty { keywords.append(keyword) }
                remaining = remaining[end...]
            }
            remaining = remaining.dropFirst()
        }
        return keywords
    }

    private static func takeQuotedKeyword(from remaining: inout Substring) -> String? {
        var keyword = ""
        while let quote = remaining.firstIndex(of: "\"") {
            keyword.append(contentsOf: remaining[..<quote])
            remaining = remaining[remaining.index(after: quote)...]
            guard remaining.first == "\"" else { return keyword }
            keyword.append("\"")
            remaining = remaining.dropFirst()
        }
        return nil
    }
}

enum MetadataTemplateSection: String, CaseIterable, Codable, Identifiable {
    case assignment, savedDefaults

    var id: Self { self }
    var title: String { self == .assignment ? "Assignment" : "Saved Defaults" }
}

enum MetadataTemplateField: Hashable, Codable, Identifiable, CaseIterable {
    case common(CaptionTemplateField)
    case iptc(IPTCField)
    case rating, xmpLabel

    static let allCases = CaptionTemplateField.allCases.map(Self.common)
        + IPTCField.allCases.map(Self.iptc) + [.rating, .xmpLabel]

    var id: Self { self }

    var title: String {
        switch self {
        case .common(let field): field.title
        case .iptc(let field) where field.group == .creatorContact: "Creator \(field.title)"
        case .iptc(let field): field.title
        case .rating: "Rating"
        case .xmpLabel: "XMP Label"
        }
    }
}

struct MetadataTemplateLayout: Codable, Equatable {
    static let standard = Self(
        assignment: [.common(.caption), .common(.headline), .iptc(.objectTitle), .common(.keywords), .iptc(.event)],
        savedDefaults: [.common(.creator), .common(.credit), .common(.copyright), .iptc(.contactAddress),
                        .iptc(.contactCity), .iptc(.contactStateOrProvince), .iptc(.contactPostalCode), .iptc(.contactEmail)]
    )

    private(set) var assignment: [MetadataTemplateField]
    private(set) var savedDefaults: [MetadataTemplateField]

    init(assignment: [MetadataTemplateField], savedDefaults: [MetadataTemplateField]) {
        var seen = Set<MetadataTemplateField>()
        self.assignment = assignment.filter { seen.insert($0).inserted }
        self.savedDefaults = savedDefaults.filter { seen.insert($0).inserted }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Preserve known rows when a newer version adds a field this version cannot decode.
        func decodeFields(_ key: CodingKeys) throws -> [MetadataTemplateField] {
            var entries = try values.nestedUnkeyedContainer(forKey: key)
            var fields: [MetadataTemplateField] = []
            while !entries.isAtEnd {
                if let field = try? MetadataTemplateField(from: entries.superDecoder()) { fields.append(field) }
            }
            return fields
        }
        self.init(
            assignment: try values.contains(.assignment) ? decodeFields(.assignment) : Self.standard.assignment,
            savedDefaults: try values.contains(.savedDefaults) ? decodeFields(.savedDefaults) : Self.standard.savedDefaults
        )
    }

    func fields(in section: MetadataTemplateSection) -> [MetadataTemplateField] {
        self[keyPath: Self.fieldsKeyPath(for: section)]
    }

    func section(for field: MetadataTemplateField) -> MetadataTemplateSection? {
        MetadataTemplateSection.allCases.first { fields(in: $0).contains(field) }
    }

    mutating func setSection(_ section: MetadataTemplateSection?, for field: MetadataTemplateField) {
        guard self.section(for: field) != section else { return }
        assignment.removeAll { $0 == field }
        savedDefaults.removeAll { $0 == field }
        if let section { self[keyPath: Self.fieldsKeyPath(for: section)].append(field) }
    }

    mutating func move(_ field: MetadataTemplateField, by offset: Int) {
        guard offset == -1 || offset == 1, let section = section(for: field) else { return }
        let keyPath = Self.fieldsKeyPath(for: section)
        guard let index = self[keyPath: keyPath].firstIndex(of: field),
              self[keyPath: keyPath].indices.contains(index + offset) else { return }
        self[keyPath: keyPath].swapAt(index, index + offset)
    }

    private static func fieldsKeyPath(for section: MetadataTemplateSection) -> WritableKeyPath<Self, [MetadataTemplateField]> {
        section == .assignment ? \.assignment : \.savedDefaults
    }
}

struct CaptionTemplate: Codable, Equatable {
    private struct FieldApplication: Codable, Equatable {
        // Keep authored values and actions when their checkbox is off.
        var isExcluded = false
        // Only new editing uses a blank value as leave-as-is. Older templates may have an explicit empty write.
        var requiresValue = false
    }

    private struct IPTCValueBeforeClear: Codable, Equatable {
        let value: IPTCValue
        let wasFixedDay: Bool
    }

    private struct SupplementalCategorySlotDraft: Codable, Equatable {
        var change: XMPChange<String>
        var isChecked = true
    }

    var caption: String
    var headline: String
    var keywordText: String {
        didSet { storedKeywords = nil }
    }
    var appendKeywords: Bool
    var creator: String
    var credit: String
    var copyright: String
    var rating: Int? {
        didSet { clearsEmptyRating = nil }
    }
    var xmpLabel: XMPChange<String>?
    private var storedKeywords: [String]?
    private var storedActions: [CaptionTemplateField: CaptionTemplateAction]?
    private var storedIPTC: [IPTCField: XMPChange<IPTCValue>]?
    private var storedIPTCAppends: [IPTCField: IPTCValue]?
    private var storedSupplementalCategorySlots: [SupplementalCategorySlot: SupplementalCategorySlotDraft]?
    private var storedSupplementalCategorySlotMode: Bool?
    private var storedIPTCValuesBeforeClear: [IPTCField: IPTCValueBeforeClear]?
    private var storedXMPLabelBeforeClear: String?
    private var storedHierarchicalKeywordAppend: Bool?
    private var clearsEmptyRating: Bool?
    private var clearsEmptyFixedDay: Bool?
    private var dateCreatedSource: XMPDateCreatedSource? {
        didSet { clearsEmptyFixedDay = nil }
    }
    private var templateVariableStyle: XMPTemplateVariableStyle?
    var geocodesPhotoMechanicLocations: Bool?
    private var storedFieldApplication: [MetadataTemplateField: FieldApplication]?

    var iptc: [IPTCField: XMPChange<IPTCValue>] {
        get { storedIPTC ?? [:] }
        set {
            let changes = newValue.filter { $0.value != .unchanged }
            if let wholeList = changes[.supplementalCategories], wholeList != storedIPTC?[.supplementalCategories] {
                discardSupplementalSlotModeForWholeListEdit()
            }
            storedIPTC = changes.isEmpty ? nil : changes
            if changes[.dateCreated] != nil { dateCreatedSource = nil }
            if let appends = storedIPTCAppends {
                iptcAppends = appends.filter { changes[$0.key] == nil }
            }
        }
    }

    private var iptcAppends: [IPTCField: IPTCValue] {
        get { storedIPTCAppends ?? [:] }
        set { storedIPTCAppends = newValue.isEmpty ? nil : newValue }
    }

    init(
        caption: String = "", headline: String = "", keywordText: String = "", appendKeywords: Bool = true,
        creator: String = "", credit: String = "", copyright: String = "",
        rating: Int? = nil, xmpLabel: XMPChange<String>? = nil,
        iptc: [IPTCField: XMPChange<IPTCValue>] = [:]
    ) {
        self.caption = caption
        self.headline = headline
        self.keywordText = keywordText
        self.appendKeywords = appendKeywords
        self.creator = creator
        self.credit = credit
        self.copyright = copyright
        self.rating = rating
        self.xmpLabel = xmpLabel
        self.iptc = iptc
    }

    var keywords: [String] {
        storedKeywords ?? legacyKeywords
    }

    var supplementalCategorySlotMode: Bool {
        storedSupplementalCategorySlotMode ?? (storedSupplementalCategorySlots?.isEmpty == false)
    }

    mutating func setSupplementalCategorySlotMode(_ enabled: Bool) {
        guard enabled != supplementalCategorySlotMode else { return }
        // Changing editors never arms either draft. A whole-list clear needs a separate action.
        setApplied(false, for: .iptc(.supplementalCategories))
        storedSupplementalCategorySlotMode = enabled
    }

    var supplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] {
        supplementalCategorySlotMode ? storedSupplementalCategorySlots?.mapValues(\.change) ?? [:] : [:]
    }

    func isSupplementalCategorySlotChecked(_ slot: SupplementalCategorySlot) -> Bool {
        supplementalCategorySlotMode && allowsOperation(.iptc(.supplementalCategories))
            && storedSupplementalCategorySlots?[slot]?.isChecked == true
    }

    mutating func setSupplementalCategorySlotChecked(_ checked: Bool, for slot: SupplementalCategorySlot) {
        let field = MetadataTemplateField.iptc(.supplementalCategories)
        if checked && storedFieldApplication?[field]?.isExcluded == true {
            // An individual check after suspending the field applies just that position.
            uncheckSupplementalCategorySlots()
        }
        guard checked || storedSupplementalCategorySlots?[slot] != nil else { return }
        let change = storedSupplementalCategorySlots?[slot]?.change ?? .clear
        storeSupplementalCategorySlot(.init(change: change, isChecked: checked), for: slot)
        if checked { setApplied(true, for: field) }
    }

    mutating func editSupplementalCategorySlot(_ slot: SupplementalCategorySlot, value: String) {
        let old = storedSupplementalCategorySlots?[slot]
        let hasValue = Self.hasIPTCText(value)
        guard hasValue || old != nil else { return }
        storeSupplementalCategorySlot(.init(change: hasValue ? .set(value) : .clear, isChecked: old?.isChecked ?? true), for: slot)
    }

    private var checkedSupplementalCategoryEdits: [SupplementalCategorySlot: XMPChange<String>] {
        storedSupplementalCategorySlots?.filter { $0.value.isChecked }.mapValues(\.change) ?? [:]
    }

    private mutating func uncheckSupplementalCategorySlots() {
        storedSupplementalCategorySlots = storedSupplementalCategorySlots?.mapValues {
            SupplementalCategorySlotDraft(change: $0.change, isChecked: false)
        }
    }

    private mutating func storeSupplementalCategorySlot(_ draft: SupplementalCategorySlotDraft, for slot: SupplementalCategorySlot) {
        if !supplementalCategorySlotMode {
            uncheckSupplementalCategorySlots()
            storedSupplementalCategorySlotMode = true
        }
        if storedSupplementalCategorySlots == nil { storedSupplementalCategorySlots = [:] }
        storedSupplementalCategorySlots?[slot] = draft
    }

    private mutating func discardSupplementalSlotModeForWholeListEdit() {
        guard supplementalCategorySlotMode else { return }
        storedSupplementalCategorySlots = nil
        storedSupplementalCategorySlotMode = nil
    }

    mutating func setKeywords(_ entries: [String]) {
        storedKeywords = Self.sameKeywordSpelling(entries, legacyKeywords) ? nil : entries
    }

    fileprivate static func sameKeywordSpelling(_ left: [String], _ right: [String]) -> Bool {
        left.elementsEqual(right) { $0.utf8.elementsEqual($1.utf8) }
    }

    private var legacyKeywords: [String] {
        FlatKeywordInput.split(keywordText)
    }

    private var normalizedKeywords: [String] {
        var seen = Set<String>()
        return keywords.flatMap { entry in
            entry.contains(",") ? FlatKeywordInput.split(entry) : [entry]
        }.filter { seen.insert($0).inserted }
    }

    func action(for field: CaptionTemplateField) -> CaptionTemplateAction {
        if let action = storedActions?[field], field.actions.contains(action) { return action }
        if field == .keywords {
            if !keywords.contains(where: { !$0.isEmpty }) { return .leaveAsIs }
            return appendKeywords ? .append : .replace
        }
        return self[keyPath: field.text].isEmpty ? .leaveAsIs : .replace
    }

    mutating func setAction(_ action: CaptionTemplateAction, for field: CaptionTemplateField) {
        guard field.actions.contains(action) else { return }
        if storedActions == nil { storedActions = [:] }
        storedActions?[field] = action
    }

    var appliedFields: [MetadataTemplateField] { MetadataTemplateField.allCases.filter(isApplied) }

    var hasStoredValues: Bool { MetadataTemplateField.allCases.contains(where: canApply) }

    func isApplied(_ field: MetadataTemplateField) -> Bool {
        allowsOperation(field) && hasConfiguredOperation(field)
    }

    func canApply(_ field: MetadataTemplateField) -> Bool {
        if hasApplicableContent(field) { return true }
        // Existing templates can carry explicitly active empty values, which were clears on disk.
        return storedFieldApplication?[field]?.requiresValue != true && hasConfiguredOperation(field)
    }

    mutating func setApplied(_ applied: Bool, for field: MetadataTemplateField) {
        if applied {
            guard canApply(field) else { return }
            if case .common(let common) = field, action(for: common) == .leaveAsIs {
                setAction(common == .keywords && appendKeywords ? .append : .replace, for: common)
            }
            if field == .iptc(.supplementalCategories), supplementalCategorySlotMode, checkedSupplementalCategoryEdits.isEmpty {
                storedSupplementalCategorySlots = storedSupplementalCategorySlots?.mapValues {
                    SupplementalCategorySlotDraft(change: $0.change)
                }
            }
        }
        var state = storedFieldApplication?[field] ?? FieldApplication()
        state.isExcluded = !applied
        setFieldApplication(state, for: field)
    }

    mutating func setTemplateFieldChecked(_ checked: Bool, for field: MetadataTemplateField) {
        if checked && !canApply(field) {
            switch field {
            case .common(.keywords):
                appendKeywords = templateKeywordAppends(field)
                setAction(.clear, for: .keywords)
            case .common(let common):
                setAction(.clear, for: common)
            case .iptc(.hierarchicalKeywords):
                storedHierarchicalKeywordAppend = templateKeywordAppends(field)
                setIPTCAction(.clear, for: .hierarchicalKeywords)
            case .iptc(.dateCreated) where iptcAction(for: .dateCreated) == .fixedDay:
                clearsEmptyFixedDay = true
            case .iptc(.supplementalCategories) where supplementalCategorySlotMode:
                return
            case .iptc(let iptc):
                setIPTCAction(.clear, for: iptc)
            case .rating: clearsEmptyRating = true
            case .xmpLabel: xmpLabel = .clear
            }
        }
        setApplied(checked, for: field)
    }

    mutating func editTemplateText(_ value: String, for field: CaptionTemplateField) {
        guard field != .keywords else {
            editTemplateKeywords(FlatKeywordInput.split(value))
            return
        }
        let text = field == .caption ? normalizeCaptionLineEndings(value) : value
        let wasChecked = isApplied(.common(field))
        markAuthored(.common(field))
        self[keyPath: field.text] = text
        setAction(wasChecked && !Self.hasIPTCText(text) ? .clear : .replace, for: field)
    }

    mutating func editTemplateKeywords(_ values: [String]) {
        updateTemplateKeywords(values, append: templateKeywordAppends(.common(.keywords)))
    }

    mutating func editTemplateIPTC(_ value: IPTCValue, for field: IPTCField) {
        updateTemplateIPTC(value, for: field, append: templateKeywordAppends(.iptc(field)))
    }

    mutating func editTemplateRating(_ value: Int?) {
        let wasChecked = isApplied(.rating)
        editRating(value)
        if wasChecked && value == nil { clearsEmptyRating = true }
    }

    mutating func editTemplateXMPLabel(_ value: String) {
        let wasChecked = isApplied(.xmpLabel)
        editXMPLabel(value)
        if wasChecked && !Self.hasIPTCText(value) { xmpLabel = .clear }
    }

    func templateKeywordAppends(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(.keywords):
            switch action(for: .keywords) {
            case .append: return true
            case .replace: return false
            default: return appendKeywords
            }
        case .iptc(.hierarchicalKeywords):
            switch iptcAction(for: .hierarchicalKeywords) {
            case .append: return true
            case .set: return false
            default: return storedHierarchicalKeywordAppend ?? false
            }
        default: return false
        }
    }

    mutating func setTemplateKeywordAppend(_ append: Bool, for field: MetadataTemplateField) {
        switch field {
        case .common(.keywords):
            if action(for: .keywords) == .clear { appendKeywords = append }
            else { updateTemplateKeywords(keywords, append: append) }
        case .iptc(.hierarchicalKeywords):
            if iptcAction(for: .hierarchicalKeywords) == .clear {
                storedHierarchicalKeywordAppend = append
            } else {
                let value = iptcValue(for: .hierarchicalKeywords) ?? .list([])
                updateTemplateIPTC(value, for: .hierarchicalKeywords, append: append)
            }
        default: break
        }
    }

    private mutating func updateTemplateKeywords(_ values: [String], append: Bool) {
        let field = MetadataTemplateField.common(.keywords)
        let wasChecked = isApplied(field)
        markAuthored(field)
        appendKeywords = append
        setKeywords(values)
        if wasChecked && !normalizedKeywords.contains(where: Self.hasIPTCText) { setAction(.clear, for: .keywords) }
        else { setAction(append ? .append : .replace, for: .keywords) }
    }

    private mutating func updateTemplateIPTC(_ value: IPTCValue, for field: IPTCField, append: Bool) {
        let id = MetadataTemplateField.iptc(field)
        let wasChecked = isApplied(id)
        markAuthored(id)
        if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        _ = takeIPTCValueBeforeClear(for: field)
        let hasValue = Self.hasIPTCValue(value, for: field)
        if field == .dateCreated, iptcAction(for: field) == .fixedDay {
            editIPTC(field, value: value)
            if wasChecked && !hasValue { clearsEmptyFixedDay = true }
            return
        }
        if field == .hierarchicalKeywords { storedHierarchicalKeywordAppend = append }
        if wasChecked && !hasValue {
            iptc[field] = .clear
        } else if append {
            iptc[field] = nil
            iptcAppends[field] = value
        } else {
            iptc[field] = .set(value)
        }
    }

    mutating func chooseTextAction(_ action: CaptionTemplateAction, for field: CaptionTemplateField) {
        guard field.actions.contains(action) else { return }
        let id = MetadataTemplateField.common(field)
        if action == .leaveAsIs {
            setApplied(false, for: id)
            return
        }
        markAuthored(id)
        setAction(action, for: field)
        if action == .clear { setApplied(true, for: id) }
    }

    mutating func chooseExtendedAction(_ action: IPTCTemplateAction, for field: IPTCField) {
        guard IPTCTemplateAction.choices(for: field).contains(action) else { return }
        let id = MetadataTemplateField.iptc(field)
        guard action != .leaveAsIs else {
            setApplied(false, for: id)
            return
        }
        markAuthored(id)
        if action == .clear, let value = iptcValue(for: field) {
            var drafts = storedIPTCValuesBeforeClear ?? [:]
            drafts[field] = IPTCValueBeforeClear(
                value: value, wasFixedDay: iptcAction(for: field) == .fixedDay
            )
            storedIPTCValuesBeforeClear = drafts
        }
        setIPTCAction(action, for: field)
        switch action {
        case .clear:
            setApplied(true, for: id)
        case .set, .append, .fixedDay:
            if let draft = takeIPTCValueBeforeClear(for: field) {
                let value = action == .fixedDay && !draft.wasFixedDay
                    ? .text(Self.calendarDay(from: draft.value)) : draft.value
                editIPTC(field, value: value)
            }
        case .leaveAsIs, .today, .captureTime, .slots:
            break
        }
    }

    mutating func editText(_ value: String, for field: CaptionTemplateField) {
        if field == .keywords {
            editKeywords(FlatKeywordInput.split(value))
            return
        }
        markAuthored(.common(field))
        if action(for: field) == .leaveAsIs || action(for: field) == .clear { setAction(.replace, for: field) }
        self[keyPath: field.text] = value
    }

    mutating func editKeywords(_ values: [String]) {
        markAuthored(.common(.keywords))
        if action(for: .keywords) == .leaveAsIs || action(for: .keywords) == .clear {
            setAction(appendKeywords ? .append : .replace, for: .keywords)
        }
        setKeywords(values)
    }

    mutating func editExtendedValue(_ value: IPTCValue, for field: IPTCField) {
        markAuthored(.iptc(field))
        editIPTC(field, value: value)
    }

    mutating func editRating(_ value: Int?) {
        markAuthored(.rating)
        rating = value
    }

    mutating func editXMPLabel(_ value: String) {
        markAuthored(.xmpLabel)
        storedXMPLabelBeforeClear = nil
        xmpLabel = .set(value)
    }

    mutating func clearXMPLabel() {
        markAuthored(.xmpLabel)
        if case .set(let value) = xmpLabel { storedXMPLabelBeforeClear = value }
        xmpLabel = .clear
        setApplied(true, for: .xmpLabel)
    }

    mutating func chooseXMPLabelReplacement() {
        guard xmpLabel == .clear else { return }
        markAuthored(.xmpLabel)
        xmpLabel = storedXMPLabelBeforeClear.map(XMPChange.set)
        storedXMPLabelBeforeClear = nil
    }

    func isExplicitClear(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(let common): action(for: common) == .clear
        case .iptc(let iptc): (iptc == .dateCreated && clearsEmptyFixedDay == true) || iptcAction(for: iptc) == .clear
        case .rating: clearsEmptyRating == true
        case .xmpLabel: xmpLabel == .clear
        }
    }

    private mutating func markAuthored(_ field: MetadataTemplateField) {
        var state = storedFieldApplication?[field] ?? FieldApplication()
        if storedFieldApplication?[field] == nil, case .common(let common) = field,
           storedActions?[common] == .leaveAsIs, hasApplicableContent(field) {
            state.isExcluded = true
        }
        state.requiresValue = true
        setFieldApplication(state, for: field)
    }

    private mutating func setFieldApplication(_ state: FieldApplication, for field: MetadataTemplateField) {
        var states = storedFieldApplication ?? [:]
        states[field] = state == FieldApplication() ? nil : state
        storedFieldApplication = states.isEmpty ? nil : states
    }

    private func allowsOperation(_ field: MetadataTemplateField) -> Bool {
        let state = storedFieldApplication?[field]
        return state?.isExcluded != true && (state?.requiresValue != true || hasApplicableContent(field))
    }

    private func hasConfiguredOperation(_ field: MetadataTemplateField) -> Bool {
        switch field {
        case .common(let common):
            switch action(for: common) {
            case .leaveAsIs: false
            case .prefix, .append:
                common == .keywords ? normalizedKeywords.contains { !$0.isEmpty } : !self[keyPath: common.text].isEmpty
            case .replace, .clear: true
            }
        case .iptc(let iptc):
            switch iptcAction(for: iptc) {
            case .leaveAsIs: false
            case .append: iptcAppends[iptc].flatMap { Self.populatedIPTCAppend($0, for: iptc) } != nil
            case .slots: !checkedSupplementalCategoryEdits.isEmpty
            default: true
            }
        case .rating: rating != nil || clearsEmptyRating == true
        case .xmpLabel: xmpLabel != nil && xmpLabel != .unchanged
        }
    }

    private func hasApplicableContent(_ field: MetadataTemplateField) -> Bool {
        if isExplicitClear(field) { return true }
        switch field {
        case .common(.keywords): return normalizedKeywords.contains(where: Self.hasIPTCText)
        case .common(let common): return Self.hasIPTCText(self[keyPath: common.text])
        case .iptc(let iptc):
            if iptcAction(for: iptc) == .slots { return storedSupplementalCategorySlots?.isEmpty == false }
            if iptc == .dateCreated, iptcAction(for: iptc) == .today || iptcAction(for: iptc) == .captureTime {
                return true
            }
            guard let value = iptcValue(for: iptc) else { return false }
            return Self.hasIPTCValue(value, for: iptc)
        case .rating: return rating != nil
        case .xmpLabel:
            guard case .set(let label) = xmpLabel else { return false }
            return Self.hasIPTCText(label)
        }
    }

    func iptcAction(for field: IPTCField) -> IPTCTemplateAction {
        if field == .supplementalCategories, supplementalCategorySlotMode { return .slots }
        if iptcAppends[field] != nil { return .append }
        switch iptc[field] {
        case .set: return .set
        case .clear: return .clear
        default:
            guard field == .dateCreated else { return .leaveAsIs }
            switch dateCreatedSource {
            case .fixedDay: return .fixedDay
            case .today: return .today
            case .captureTime: return .captureTime
            case nil: return .leaveAsIs
            }
        }
    }

    func iptcValue(for field: IPTCField) -> IPTCValue? {
        if field == .supplementalCategories, supplementalCategorySlotMode { return nil }
        if let value = iptcAppends[field] { return value }
        if case .set(let value) = iptc[field] { return value }
        if field == .dateCreated, case .fixedDay(let day) = dateCreatedSource { return .text(day) }
        return nil
    }

    private mutating func takeIPTCValueBeforeClear(for field: IPTCField) -> IPTCValueBeforeClear? {
        let draft = storedIPTCValuesBeforeClear?.removeValue(forKey: field)
        if storedIPTCValuesBeforeClear?.isEmpty == true { storedIPTCValuesBeforeClear = nil }
        return draft
    }

    mutating func setIPTCAction(_ action: IPTCTemplateAction, for field: IPTCField) {
        switch action {
        case .leaveAsIs:
            iptc[field] = nil
            iptcAppends[field] = nil
            if field == .dateCreated { dateCreatedSource = nil }
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        case .slots:
            break
        case .clear:
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
            iptc[field] = .clear
        case .set:
            let value = field == .dateCreated && invalidFixedDay ? nil : iptcValue(for: field)
            if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
            iptc[field] = .set(value ?? field.kind.emptyValue)
        case .fixedDay:
            guard field == .dateCreated, iptcAction(for: field) != .fixedDay else { return }
            let day = Self.calendarDay(from: iptcValue(for: field))
            iptc[field] = nil
            dateCreatedSource = .fixedDay(day)
        case .today, .captureTime:
            guard field == .dateCreated else { return }
            iptc[field] = nil
            dateCreatedSource = action == .today ? .today : .captureTime
        case .append:
            guard IPTCTemplateAction.supportsAppend(field) else { return }
            let value = iptcValue(for: field) ?? field.kind.emptyValue
            iptc[field] = nil
            iptcAppends[field] = value
        }
    }

    private static func calendarDay(from value: IPTCValue?) -> String {
        guard case .text(let text) = value else { return "" }
        let day = String(text.prefix(10))
        return XMPDateCreatedSource.isValidFixedDay(day) ? day : ""
    }

    mutating func editIPTC(_ field: IPTCField, value: IPTCValue) {
        if field == .supplementalCategories { discardSupplementalSlotModeForWholeListEdit() }
        switch iptcAction(for: field) {
        case .fixedDay:
            if case .text(let day) = value { dateCreatedSource = .fixedDay(day) }
        case .append:
            iptcAppends[field] = value
        default:
            iptc[field] = .set(value)
        }
    }

    enum ValidationError: LocalizedError, Equatable {
        case invalidFixedDay
        case invalidTemplateVariables(String)

        var errorDescription: String? {
            switch self {
            case .invalidFixedDay: "Enter a valid Fixed Date in YYYY-MM-DD format."
            case .invalidTemplateVariables(let message): message
            }
        }
    }

    private var invalidFixedDay: Bool {
        if case .fixedDay(let day) = dateCreatedSource { return !XMPDateCreatedSource.isValidFixedDay(day) }
        return false
    }

    var validationError: ValidationError? {
        if invalidFixedDay && clearsEmptyFixedDay != true && isApplied(.iptc(.dateCreated)) { return .invalidFixedDay }
        if templateVariableStyle != nil {
            do { try xmpPatch.validateTemplateVariables() }
            catch { return .invalidTemplateVariables(error.localizedDescription) }
        }
        return nil
    }

    var hasContent: Bool { validationError == nil && xmpPatch != XMPPatch() }

    /// Photo sidecars use explicit empties to suppress older embedded values.
    var xmpPatch: XMPPatch {
        makePatch(clearText: .set(""), clearKeywords: .replace([]), keywordEntries: normalizedKeywords)
    }

    var interchangePatch: XMPPatch {
        makePatch(clearText: .clear, clearKeywords: .clear, keywordEntries: normalizedKeywords)
    }

    init(importing patch: XMPPatch) throws {
        self.init()
        if case .set(let value) = patch.rating {
            guard (0...5).contains(value) else { throw ImportError.unsupportedRating }
            rating = value
        }
        xmpLabel = patch.label == .unchanged ? nil : patch.label
        guard patch.dateCreatedSource == nil || patch.iptc[.dateCreated] == nil else {
            throw ImportError.unsupportedAction
        }
        iptc = patch.iptc
        dateCreatedSource = patch.dateCreatedSource
        templateVariableStyle = patch.templateVariableStyle
        guard patch.iptcAppends.keys.allSatisfy({ IPTCTemplateAction.supportsAppend($0) && iptc[$0] == nil }) else {
            throw ImportError.unsupportedAction
        }
        iptcAppends = patch.iptcAppends
        if !patch.supplementalCategoryEdits.isEmpty {
            guard iptc[.supplementalCategories] == nil, iptcAppends[.supplementalCategories] == nil,
                  patch.supplementalCategoryEdits.values.allSatisfy({ change in
                      if case .set(let value) = change { return Self.hasIPTCText(value) }
                      return change == .clear
                  }) else { throw ImportError.unsupportedAction }
            storedSupplementalCategorySlots = patch.supplementalCategoryEdits.mapValues {
                SupplementalCategorySlotDraft(change: $0)
            }
        }
        importText(patch.caption, for: .caption)
        importText(patch.headline, for: .headline)
        importText(patch.creator, for: .creator)
        importText(patch.credit, for: .credit)
        importText(patch.copyright, for: .copyright)
        switch patch.captionPlacement {
        case .prefix: setAction(.prefix, for: .caption)
        case .append: setAction(.append, for: .caption)
        case nil: break
        }
        switch patch.keywords {
        case .unchanged: break
        case .replace(let words):
            setKeywords(words)
            setAction(.replace, for: .keywords)
        case .append(let words):
            setKeywords(words)
            setAction(.append, for: .keywords)
        case .clear:
            setAction(.clear, for: .keywords)
        }
        if let validationError { throw validationError }
        // Check that the imported actions and values are representable before normalizing flat keywords on use.
        guard makePatch(clearText: .clear, clearKeywords: .clear, keywordEntries: keywords) == patch else {
            throw ImportError.unsupportedAction
        }
    }

    private enum ImportError: LocalizedError {
        case unsupportedRating
        case unsupportedAction

        var errorDescription: String? {
            switch self {
            case .unsupportedRating: "The template contains a rating outside the supported range of zero to five."
            case .unsupportedAction: "The template contains a metadata action Frame Review cannot represent."
            }
        }
    }

    private mutating func importText(_ change: XMPChange<String>, for field: CaptionTemplateField) {
        switch change {
        case .unchanged: break
        case .set(let value):
            self[keyPath: field.text] = value
            setAction(.replace, for: field)
        case .clear:
            setAction(.clear, for: field)
        }
    }

    private func makePatch(
        clearText: XMPChange<String>, clearKeywords: XMPKeywordsChange, keywordEntries: [String]
    ) -> XMPPatch {
        let appliesDateCreated = isApplied(.iptc(.dateCreated))
        let clearsFixedDay = appliesDateCreated && clearsEmptyFixedDay == true
        let editsSlots = supplementalCategorySlotMode
        var patch = XMPPatch(
            rating: isApplied(.rating) ? .set(rating ?? 0) : .unchanged,
            label: isApplied(.xmpLabel) ? xmpLabel ?? .unchanged : .unchanged,
            caption: textChange(for: .caption, clear: clearText),
            headline: textChange(for: .headline, clear: clearText),
            creator: textChange(for: .creator, clear: clearText),
            credit: textChange(for: .credit, clear: clearText),
            copyright: textChange(for: .copyright, clear: clearText),
            iptc: iptc.filter { isApplied(.iptc($0.key)) && (!editsSlots || $0.key != .supplementalCategories) }.mapValues { change in
                guard case .set(let value) = change else { return change }
                return .set(value.removingBlankTemplateEntries())
            },
            supplementalCategoryEdits: editsSlots && isApplied(.iptc(.supplementalCategories)) ? checkedSupplementalCategoryEdits : [:],
            dateCreatedSource: appliesDateCreated && !clearsFixedDay ? dateCreatedSource : nil
        )
        if clearsFixedDay { patch.iptc[.dateCreated] = .clear }
        var appends: [IPTCField: IPTCValue] = [:]
        for (field, value) in iptcAppends where isApplied(.iptc(field)) && (!editsSlots || field != .supplementalCategories) {
            appends[field] = Self.populatedIPTCAppend(value, for: field)
        }
        patch.iptcAppends = appends
        if case .set(let value) = patch.caption, !value.isEmpty {
            switch action(for: .caption) {
            case .prefix: patch.captionPlacement = .prefix
            case .append: patch.captionPlacement = .append
            default: break
            }
        }
        // Imports validate the original keyword spelling before the application path splits comma-delimited entries.
        switch allowsOperation(.common(.keywords)) ? action(for: .keywords) : .leaveAsIs {
        case .replace: patch.keywords = .replace(keywordEntries.filter { !$0.isEmpty })
        case .append:
            let words = keywordEntries.filter { !$0.isEmpty }
            if !words.isEmpty { patch.keywords = .append(words) }
        case .clear: patch.keywords = clearKeywords
        default: break
        }
        if let templateVariableStyle, patch != XMPPatch() {
            patch.templateVariableStyle = templateVariableStyle
        }
        return patch
    }

    private static func populatedIPTCAppend(_ value: IPTCValue, for field: IPTCField) -> IPTCValue? {
        switch (field, value) {
        case (.captionWriter, .text(let names)) where hasIPTCText(names):
            return value
        case (.creatorIdentity, .list), (.personsShown, .list), (.hierarchicalKeywords, .list),
             (.licensors, .records), (.artworkOrObjects, .records):
            let populated = value.removingBlankTemplateEntries()
            return populated != field.kind.emptyValue ? populated : nil
        default:
            return nil
        }
    }

    private static func hasIPTCText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasIPTCValue(_ value: IPTCValue, for field: IPTCField) -> Bool {
        switch value {
        case .text(let text): return hasIPTCText(text)
        case .list, .records: return value.removingBlankTemplateEntries() != field.kind.emptyValue
        }
    }

    private func textChange(for field: CaptionTemplateField, clear: XMPChange<String>) -> XMPChange<String> {
        guard isApplied(.common(field)) else { return .unchanged }
        let value = self[keyPath: field.text]
        switch action(for: field) {
        case .leaveAsIs: return .unchanged
        case .replace: return .set(value)
        case .prefix, .append: return value.isEmpty ? .unchanged : .set(value)
        case .clear: return clear
        }
    }
}

struct CaptionTemplateEditSession {
    private(set) var saved: CaptionTemplate
    var draft: CaptionTemplate

    init(saved: CaptionTemplate) {
        self.saved = saved
        self.draft = saved
    }

    var hasChanges: Bool { differs(from: saved) }

    func differs(from template: CaptionTemplate) -> Bool {
        draft != template || !CaptionTemplate.sameKeywordSpelling(draft.keywords, template.keywords)
    }

    mutating func restoreSaved() { draft = saved }

    mutating func didSave() { saved = draft }
}

actor WorkspaceStore {
    private let workspaceFile: WorkspaceStateFile
    private let reviewSessionsFile: WorkspaceStateFile
    private let draftsURL: URL
    let workspaceWriteBlock: WorkspaceStateNotice?
    let reviewSessionsWriteBlock: WorkspaceStateNotice?

    init(
        workspaceFile: WorkspaceStateFile, reviewSessionsFile: WorkspaceStateFile, draftsURL: URL,
        workspaceWriteBlock: WorkspaceStateNotice?, reviewSessionsWriteBlock: WorkspaceStateNotice?
    ) {
        self.workspaceFile = workspaceFile
        self.reviewSessionsFile = reviewSessionsFile
        self.draftsURL = draftsURL
        self.workspaceWriteBlock = workspaceWriteBlock
        self.reviewSessionsWriteBlock = reviewSessionsWriteBlock
    }

    func save(_ state: SavedWorkspace) throws {
        if let workspaceWriteBlock { throw workspaceWriteBlock }
        try workspaceFile.save(state)
    }

    func saveReviewSessions(_ sessions: [SavedReviewSession]) throws {
        if let reviewSessionsWriteBlock { throw reviewSessionsWriteBlock }
        try reviewSessionsFile.save(sessions)
    }

    func saveMetadataDrafts(_ drafts: [String: MetadataDraft]) throws {
        try JSONEncoder().encode(drafts).write(to: draftsURL, options: .atomic)
    }
}

@MainActor
final class FolderOpenProfile {
    enum Phase: String, Sendable {
        case pickerAccepted = "picker_accepted"
        case authorizationStarted = "authorization_started"
        case authorizationFinished = "authorization_finished"
        case scanRequested = "scan_requested"
        case scanConsumerStarted = "scan_consumer_started"
        case scanWorkerStarted = "scan_worker_started"
        case firstBatchProduced = "first_batch_produced"
        case firstBatch = "first_batch"
        case firstLayer = "first_layer"
        case layer24 = "layer_24"
    }

    static let enabled: Bool = {
        #if FRAME_REVIEW_PROFILE_FOLDER_OPEN
        true
        #else
        ProcessInfo.processInfo.arguments.contains("--profile-folder-open")
        #endif
    }()
    private nonisolated static let logger = Logger(subsystem: "com.degner.framereview", category: "FolderOpenProfile")
    private nonisolated static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private let trace = UUID().uuidString
    private var recorded: Set<Phase> = []
    private var assignedPositions: Set<Int> = []

    func record(_ phase: Phase, count: Int = 0) {
        guard recorded.insert(phase).inserted else { return }
        Self.emit(phase, trace: trace, count: count)
    }

    func observeScan() -> (@Sendable (FolderScanMilestone) -> Void)? {
        guard !recorded.contains(.scanRequested) else { return nil }
        record(.scanRequested)
        let trace = self.trace
        return { milestone in
            switch milestone {
            case .workerStarted:
                Self.emit(.scanWorkerStarted, trace: trace)
            case let .firstBatchProduced(count):
                Self.emit(.firstBatchProduced, trace: trace, count: count)
            }
        }
    }

    private nonisolated static func emit(_ phase: Phase, trace: String, count: Int = 0) {
        let scaled = mach_absolute_time().multipliedFullWidth(by: UInt64(Self.timebase.numer))
        let now = UInt64(Self.timebase.denom).dividingFullWidth(scaled).quotient
        let pid = ProcessInfo.processInfo.processIdentifier
        Self.logger.notice("""
            {"phase":"\(phase.rawValue, privacy: .public)","trace":"\(trace, privacy: .public)","uptimeNS":\(now),"count":\(count),"pid":\(pid)}
            """)
    }

    func recordThumbnail(at index: Int) {
        guard (0..<24).contains(index), assignedPositions.insert(index).inserted else { return }
        if assignedPositions.count == 1 { record(.firstLayer, count: 1) }
        if assignedPositions.count == 24 { record(.layer24, count: 24) }
    }
}

private struct FilenameFindSelection {
    let originalSelection: Set<String>
    var selectedScope: Set<String>?
    var excluded: Set<String> = []
    var followsMatches = true
}

private struct FilenameFindCounts: Equatable {
    var missing = 0
    var ambiguous = 0
    var filtered = 0
}

@MainActor @Observable
final class ReviewTab: Identifiable {
    nonisolated static let allRatings = Set(0...5)
    nonisolated static let allColors = Set(LocalLabel.allCases)

    let id = UUID()
    private(set) var lease: FolderLease
    private(set) var canWrite: Bool
    private(set) var includesSubfolders: Bool
    private(set) var captures: [PhotoCapture] = []
    var visible: [PhotoCapture] = []
    var selection: Set<String> = [] {
        didSet {
            selectionBeforeRange = nil
            guard !appliesFilenameFindSelection, oldValue != selection, filenameFindSelection != nil else { return }
            filenameFindSelection?.followsMatches = false
            filenameFindSelection?.excluded.subtract(selection)
        }
    }
    var focus: String?
    var contactSheetReveal: ContactSheetRevealRequest?
    var anchor: String?
    @ObservationIgnored private var selectionBeforeRange: Set<String>?
    var reference: String?
    var scope: ReviewScope = .all {
        didSet {
            if scope != oldValue { filenameFindSelection?.selectedScope = nil }
        }
    }
    var sort: ReviewSort = .filename
    var customSortSlot: Int?
    var reverse = false
    var enabledRatings = ReviewTab.allRatings
    var enabledColors = ReviewTab.allColors
    var showsFilenameFind = false
    var filenameQuery = "" {
        didSet {
            guard filenameQuery != oldValue else { return }
            if replacesFilenameFindOnEdit || (
                filenameFindSelection?.excluded.isEmpty == false &&
                !makeFilenameFindQuery(filenameQuery).retainsDeselections(from: makeFilenameFindQuery(oldValue))
            ) {
                filenameFindSelection?.excluded.removeAll()
            }
            replacesFilenameFindOnEdit = false
        }
    }
    private var filenameFindCounts = FilenameFindCounts()
    var mode: ReviewMode = .grid
    var comparisonIsVertical = false
    var previewLayout: ReviewPreviewLayout {
        guard mode == .compare else { return .single }
        return comparisonIsVertical ? .vertical : .horizontal
    }
    private var pendingReviewPosition: ReviewPosition?
    var isLoading = true
    var scanError: String?
    private(set) var isDriveDisconnected = false
    var metadataLoading = false
    var arrangementLoading = false
    var layoutGeneration = 0
    @ObservationIgnored private(set) var captureGeneration = 0
    @ObservationIgnored var arrangementTask: Task<Void, Never>?
    @ObservationIgnored var arrangementFolder: String?
    @ObservationIgnored var arrangementGeneration: Int?
    @ObservationIgnored var requestedArrangementGeneration: Int?
    @ObservationIgnored var arrangement: ReviewArrangement?
    @ObservationIgnored var arrangementCaptures: [ReviewArrangement.Capture] = []
    @ObservationIgnored var arrangementIDs: [String] = []
    @ObservationIgnored var arrangementReplacements: [PhotoFile: PhotoFile] = [:]
    @ObservationIgnored var customSortTask: Task<Void, Never>?
    @ObservationIgnored var customSortPreset: ReviewCustomSortPreset?
    @ObservationIgnored var customSortRequest: CustomSortRequest?
    @ObservationIgnored var customSortResult: CustomSortResult?
    var customSortPending = false
    @ObservationIgnored var byID: [String: PhotoCapture] = [:]
    @ObservationIgnored private var capturePosition: [String: Int] = [:]
    @ObservationIgnored var position: [String: Int] = [:]
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored private(set) var folderScopeGeneration = 0
    @ObservationIgnored var publishedFolderScopeGeneration = 0
    @ObservationIgnored var pendingFolderRefresh: FolderEvents.Change?
    @ObservationIgnored var withheldIngestCaptureIDs: Set<String> = []
    @ObservationIgnored var scanRootIdentity: FolderScanRootIdentity?
    @ObservationIgnored var scanDirectoryRevision: FolderDirectoryRevision?
    @ObservationIgnored var debounce: Task<Void, Never>?
    @ObservationIgnored var isRenaming = false
    @ObservationIgnored var dateTask: Task<Void, Never>?
    @ObservationIgnored var allRatingsTask: Task<Void, Never>?
    @ObservationIgnored var needsReviewMarkRefresh = false
    @ObservationIgnored var labelMigration: Task<Void, Never>?
    @ObservationIgnored var watcher: FolderEvents?
    @ObservationIgnored var folderOpenProfile: FolderOpenProfile?
    @ObservationIgnored var dates: [String: Date] = [:]
    @ObservationIgnored var datedRevisions: [String: String] = [:]
    @ObservationIgnored var completedOnce = false
    @ObservationIgnored private(set) var resolvedFolderPath: [String]
    @ObservationIgnored private var authorizedVolumeUUID: String?
    @ObservationIgnored private var disconnectedLease: FolderLease?
    @ObservationIgnored private var searchableFilenames: [SearchableFilenames]?
    @ObservationIgnored private var exactSearchableFilenames: Set<String>?
    @ObservationIgnored private var hasIndexedFrameNumbers = false
    @ObservationIgnored private var filenameFindSelection: FilenameFindSelection?
    @ObservationIgnored private var appliesFilenameFindSelection = false
    @ObservationIgnored private var replacesFilenameFindOnEdit = false

    var title: String { lease.url.lastPathComponent }
    var canReviewPhotos: Bool { !isDriveDisconnected && scanError == nil }
    var hasFilenameQuery: Bool { !filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var filenameFindStatus: String? {
        guard hasFilenameQuery else { return nil }
        let count = visible.count
        let photos = "\(count.formatted()) \(count == 1 ? "photo" : "photos")"
        if isLoading || metadataLoading {
            return count == 0 ? "Searching…" : "\(photos) so far"
        }
        var details: [String] = []
        if filenameFindCounts.missing > 0 { details.append("\(filenameFindCounts.missing) not found") }
        if filenameFindCounts.ambiguous > 0 { details.append("\(filenameFindCounts.ambiguous) ambiguous") }
        if filenameFindCounts.filtered > 0 { details.append("\(filenameFindCounts.filtered) filtered out") }
        let selected = selection.count { position[$0] != nil }
        if selected != count { details.append("\(selected) selected") }
        return details.isEmpty ? "\(photos) found" : ([photos] + details).joined(separator: " · ")
    }
    var arrangementFolderIdentity: String? { scanRootIdentity?.physicalKey(volumeUUID: authorizedVolumeUUID) }
    var isRestoringReviewPosition: Bool { pendingReviewPosition != nil }
    var hasRatingFilter: Bool { enabledRatings != Self.allRatings }
    var hasColorFilter: Bool { enabledColors != Self.allColors }
    var usesFolderReviewMarks: Bool {
        !enabledRatings.isEmpty && !enabledColors.isEmpty
            && (hasRatingFilter || hasColorFilter || sort == .rating || sort == .colorClass)
    }

    var ratingFilterSummary: String {
        if !hasRatingFilter { return ReviewFilterCommand.allRatings.title }
        if enabledRatings.isEmpty { return "No Ratings Shown" }
        return enabledRatings.sorted().map { ReviewFilterCommand.rating($0).title }.joined(separator: ", ")
    }

    var colorFilterSummary: String {
        if !hasColorFilter { return ReviewFilterCommand.allColors.title }
        if enabledColors.isEmpty { return "No Colors Shown" }
        return LocalLabel.allCases.filter(enabledColors.contains).map { ReviewFilterCommand.label($0).title }
            .joined(separator: ", ")
    }

    var filterSummary: String? {
        var filters: [String] = []
        if scope != .all { filters.append(scope.title) }
        if hasRatingFilter { filters.append(ratingFilterSummary) }
        if hasColorFilter { filters.append(colorFilterSummary) }
        let query = filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { filters.append("“\(query)”") }
        return filters.isEmpty ? nil : filters.joined(separator: " · ")
    }

    func includesRating(_ rating: Int?) -> Bool {
        !hasRatingFilter || rating.map(enabledRatings.contains) == true
    }

    func includesColor(_ portable: String?, local: LocalLabel, isKnown: Bool) -> Bool {
        guard hasColorFilter else { return true }
        if let portable { return LocalLabel.matchingPortableLabel(portable).map(enabledColors.contains) == true }
        return isKnown && enabledColors.contains(local)
    }
    var focused: PhotoCapture? {
        guard canReviewPhotos else { return nil }
        let frames = visible
        return focus.flatMap { id in position[id].map { frames[$0] } }
    }
    var pinned: PhotoCapture? {
        guard canReviewPhotos, let reference else { return nil }
        _ = captures // A filtered-out reference still needs to update after a scan.
        return byID[reference]
    }

    var visibleSelectionOrFirst: PhotoCapture? {
        visible.first { selection.contains($0.id) } ?? visible.first
    }

    func comparisonFrames(usingCurrentAsReference: Bool = false) -> (reference: PhotoCapture, candidate: PhotoCapture)? {
        guard let current = focused else { return nil }
        let reference = usingCurrentAsReference ? current : pinned ?? current
        if current.id != reference.id { return (reference, current) }
        if selection.count > 1,
           let selected = visible.first(where: { $0.id != reference.id && selection.contains($0.id) }) {
            return (reference, selected)
        }
        guard let index = position[current.id], visible.count > 1 else { return nil }
        return (reference, visible[index + 1 < visible.count ? index + 1 : index - 1])
    }

    init(lease: FolderLease, session: SavedReviewSession? = nil, includesSubfolders: Bool = false) {
        self.lease = lease
        self.includesSubfolders = includesSubfolders
        resolvedFolderPath = lease.url.resolvingSymlinksInPath().pathComponents
        authorizedVolumeUUID = lease.currentVolumeUUID
        canWrite = PhotoLibrary.isLocalAPFS(lease.url)
        if let session {
            scope = session.scope
            sort = session.sort
            customSortSlot = session.customSortSlot
            if sort == .custom, !(1...10).contains(customSortSlot ?? 0) { sort = .filename }
            reverse = session.reverse
            enabledRatings = session.enabledRatings
            enabledColors = session.enabledColors
            filenameQuery = session.query.trimmingCharacters(in: .whitespacesAndNewlines)
            showsFilenameFind = !filenameQuery.isEmpty
            if scope == .selected { selection = session.selectedIDs ?? [] }
            if showsFilenameFind, session.findSelectsMatches {
                filenameFindSelection = FilenameFindSelection(
                    originalSelection: selection, selectedScope: scope == .selected ? selection : nil
                )
            }
            pendingReviewPosition = session.position
        }
    }

    var reviewSession: SavedReviewSession {
        let current = focus.flatMap { id in position[id].map { ReviewPosition(captureID: id, index: $0) } }
        let restoresFindSelection = filenameFindSelection.map { $0.followsMatches && $0.excluded.isEmpty } ?? false
        let selectedScope = restoresFindSelection ? filenameFindSelection?.selectedScope ?? selection : selection
        return SavedReviewSession(
            folderPath: lease.url.path, scope: scope, sort: sort, reverse: reverse,
            enabledRatings: enabledRatings, enabledColors: enabledColors, query: filenameQuery,
            position: pendingReviewPosition ?? current, selectedIDs: scope == .selected ? selectedScope : nil,
            customSortSlot: customSortSlot,
            findSelectsMatches: hasFilenameQuery && restoresFindSelection
        )
    }

    @discardableResult
    func cancelPendingReviewPosition() -> Bool {
        guard pendingReviewPosition != nil else { return false }
        pendingReviewPosition = nil
        return true
    }

    func resolveReviewPosition(canFallback: Bool) -> Bool {
        guard let pending = pendingReviewPosition else { return false }
        let next: String?
        if position[pending.captureID] != nil {
            next = pending.captureID
        } else if canFallback {
            next = visible.isEmpty ? nil : visible[min(max(0, pending.index), visible.count - 1)].id
        } else {
            return false
        }
        pendingReviewPosition = nil
        let changed = focus != next
        if changed { focus = next }
        if filenameFindSelection?.followsMatches == true { anchor = next }
        return changed
    }

    func remapPendingReviewPosition(from source: String, to destination: String) {
        if pendingReviewPosition?.captureID == source {
            pendingReviewPosition?.captureID = destination
        } else if pendingReviewPosition == nil, focus == source, let index = position[source] {
            // The renamed ID enters the visible index on the next scan.
            pendingReviewPosition = ReviewPosition(captureID: destination, index: index)
        }
    }

    func replaceLease(_ lease: FolderLease) {
        precondition(lease.url.path == self.lease.url.path)
        self.lease = lease
        resolvedFolderPath = lease.url.resolvingSymlinksInPath().pathComponents
        authorizedVolumeUUID = lease.currentVolumeUUID
        canWrite = PhotoLibrary.isLocalAPFS(lease.url)
    }

    func prepareSubfolderScan(including subfolders: Bool) {
        if pendingReviewPosition == nil, let focus, let index = position[focus] {
            pendingReviewPosition = ReviewPosition(captureID: focus, index: index)
        }
        includesSubfolders = subfolders
        folderScopeGeneration &+= 1
        scanDirectoryRevision = nil
        if !isDriveDisconnected { isLoading = true }
    }

    func markDriveDisconnected() {
        disconnectedLease = lease
        isDriveDisconnected = true
    }

    func markDriveConnected() {
        guard isDriveDisconnected else { return }
        disconnectedLease = nil
        isDriveDisconnected = false
    }

    func canScanCurrentLease() -> Bool {
        // An explicit folder selection supplies a new lease. Automatic reconnect reuses the old one.
        guard disconnectedLease === lease else { return true }
        guard let authorizedVolumeUUID else { return false }
        return lease.currentVolumeUUID == authorizedVolumeUUID
    }

    private static func orderCaptures(_ captures: [PhotoCapture], by ids: [String]) -> [PhotoCapture] {
        guard !captures.isEmpty, !ids.isEmpty else { return captures }
        var remaining = [String: PhotoCapture](minimumCapacity: captures.count)
        for capture in captures { remaining[capture.id] = capture }
        let ordered = ids.compactMap { remaining.removeValue(forKey: $0) }
        return remaining.isEmpty ? ordered : ordered + captures.filter { remaining[$0.id] != nil }
    }

    @discardableResult
    func replaceCaptures(
        _ captures: [PhotoCapture], complete: Bool, marks: [String: LocalMark], ratings: [String: Int],
        labels: [String: String] = [:], knownLabelIDs: Set<String> = []
    ) -> [String: LocalMark]? {
        if let searchableFilenames, !filenameQuery.isEmpty {
            self.searchableFilenames = SearchableFilenames.retaining(
                searchableFilenames, from: self.captures, in: captures
            )
        } else {
            searchableFilenames = nil
        }
        exactSearchableFilenames = nil
        hasIndexedFrameNumbers = false
        self.captures = captures
        captureGeneration &+= 1
        var capturesByID = [String: PhotoCapture](minimumCapacity: captures.count)
        var positions = [String: Int](minimumCapacity: captures.count)
        for (index, capture) in captures.enumerated() {
            let previous = capturesByID.updateValue(capture, forKey: capture.id)
            precondition(previous == nil, "Duplicate capture ID")
            positions[capture.id] = index
        }
        byID = capturesByID
        capturePosition = positions
        if complete {
            if filenameFindSelection?.followsMatches != true { replaceFindSelection(with: selection.filter { byID[$0] != nil }) }
            if let reference, byID[reference] == nil { self.reference = nil }
        }
        let migratedMarks = complete ? migrateAmbiguousMarks(marks) : nil
        updateVisible(marks: migratedMarks ?? marks, ratings: ratings, labels: labels, knownLabelIDs: knownLabelIDs)
        if complete { completedOnce = true }
        return migratedMarks
    }

    func publishMetadataImage(_ updated: PhotoFile, replacing original: PhotoFile, captureID: String) {
        publishMetadataCapture(captureID) { $0.replacingFile(original, with: updated) }
    }

    func publishMetadataCapture(_ captureID: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let previous = byID[captureID], let index = capturePosition[captureID] else { return }
        let revised = update(previous)
        guard revised != previous else { return }
        captures[index] = revised
        byID[captureID] = revised
        if let visibleIndex = position[captureID] { visible[visibleIndex] = revised }
    }

    private func migrateAmbiguousMarks(_ marks: [String: LocalMark]) -> [String: LocalMark]? {
        guard !marks.isEmpty else { return nil }
        var updated = marks
        var changed = false
        for capture in captures where capture.hasAmbiguousCompanions {
            let legacyID = capture.primary.url.path
            guard let legacy = updated[legacyID], legacy.usesStemID == nil else { continue }
            if byID[legacyID] != nil {
                updated[legacyID]?.usesStemID = true
            } else {
                updated.removeValue(forKey: legacyID)
                updated[capture.id] = updated[capture.id] ?? legacy
                updated[capture.id]?.usesStemID = false
            }
            changed = true
        }
        return changed ? updated : nil
    }

    func updateVisible(
        marks: [String: LocalMark], ratings: [String: Int], labels: [String: String] = [:],
        knownLabelIDs: Set<String> = [],
        afterMark: MarkAdvance? = nil, surfaceMode: ReviewMode? = nil,
        focusFirstVisibleIfNeeded: Bool = false, selectsFilenameMatches: Bool = false
    ) {
        let focusMode = surfaceMode ?? mode
        let previousIndex = afterMark.flatMap { _ in focus.flatMap { position[$0] } }
        let previousOrder = previousIndex != nil ? visible : []
        let query = makeFilenameFindQuery(filenameQuery)
        if query.isEmpty {
            if let find = filenameFindSelection, find.followsMatches, visible.isEmpty, selection.isEmpty {
                let prior = find.selectedScope ?? find.originalSelection
                replaceFindSelection(with: prior.filter { byID[$0] != nil })
            }
            filenameFindSelection = nil
        } else if selectsFilenameMatches {
            if filenameFindSelection == nil {
                filenameFindSelection = FilenameFindSelection(originalSelection: selection)
            }
            filenameFindSelection?.followsMatches = true
        }
        // Searching Selected must keep the starting set available as the query changes.
        if scope == .selected, filenameFindSelection?.selectedScope == nil {
            filenameFindSelection?.selectedScope = selection
        }
        let selectedScope = filenameFindSelection.flatMap { $0.followsMatches ? $0.selectedScope : nil } ?? selection
        let filtersRatings = hasRatingFilter
        let filtersColors = hasColorFilter
        var counts = FilenameFindCounts()
        var foundReferences = Set<Int>()
        var visibleReferenceCounts = Array(repeating: 0, count: query.referenceCount)
        var filtered = captures
        if query.isEmpty && (enabledRatings.isEmpty || enabledColors.isEmpty) {
            filtered = []
        } else if scope != .all || filtersRatings || filtersColors || !query.isEmpty {
            if !query.isEmpty, searchableFilenames == nil {
                searchableFilenames = captures.map(SearchableFilenames.init)
            }
            if query.usesFrameNumbers, !hasIndexedFrameNumbers, let indices = searchableFilenames?.indices {
                for index in indices { searchableFilenames?[index].names.indexFrameNumbers() }
                hasIndexedFrameNumbers = true
            }
            let filenames = query.isEmpty ? nil : searchableFilenames
            filtered = captures.enumerated().compactMap { index, capture in
                let id = capture.id
                let inScope = (!scope.filtersByTag || (marks[id]?.picked == true) == (scope == .picks))
                    && (scope != .selected || selectedScope.contains(id))
                    && (!filtersRatings || includesRating(ratings[id]))
                    && (!filtersColors || includesColor(labels[id], local: marks[id]?.label ?? .none,
                                                         isKnown: knownLabelIDs.contains(id)))
                guard let filenames else { return inScope ? capture : nil }
                let names = filenames[index].names
                if query.referenceCount > 0 {
                    let references = query.matchingReferenceIndices(names)
                    guard !references.isEmpty else { return nil }
                    foundReferences.formUnion(references)
                    if inScope {
                        for reference in references { visibleReferenceCounts[reference] += 1 }
                    }
                } else if !query.matches(names) { return nil }
                if !inScope { counts.filtered += 1 }
                return inScope ? capture : nil
            }
        }
        counts.missing = query.referenceCount - foundReferences.count
        counts.ambiguous = visibleReferenceCounts.count { $0 > 1 }
        if filenameFindCounts != counts { filenameFindCounts = counts }
        switch sort {
        case .filename: break
        case .captured, .modified:
            filtered.sort { lhs, rhs in
                let a = sort == .captured ? dates[lhs.id] ?? lhs.primary.created ?? lhs.primary.modified : lhs.primary.modified
                let b = sort == .captured ? dates[rhs.id] ?? rhs.primary.created ?? rhs.primary.modified : rhs.primary.modified
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return (a ?? .distantPast) < (b ?? .distantPast)
            }
        case .colorClass:
            filtered = LocalLabel.capturesByClass(filtered, labels: labels, marks: marks)
        case .rating:
            filtered.sort { lhs, rhs in
                let a = ratings[lhs.id] ?? 0
                let b = ratings[rhs.id] ?? 0
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return a > b
            }
        case .arrangement:
            filtered = Self.orderCaptures(filtered, by: arrangementIDs)
        case .custom:
            if let result = customSortResult, let preset = customSortPreset, preset.slot == customSortSlot,
               result.preset.hasSameOrdering(as: preset) {
                filtered = Self.orderCaptures(filtered, by: result.orderedIDs)
            }
        }
        if reverse { filtered.reverse() }
        let resultsReturned = visible.isEmpty && !filtered.isEmpty
        if filtered != visible {
            visible = filtered
            var positions = [String: Int](minimumCapacity: filtered.count)
            for (index, capture) in filtered.enumerated() {
                let previous = positions.updateValue(index, forKey: capture.id)
                precondition(previous == nil, "Duplicate visible capture ID")
            }
            position = positions
            layoutGeneration += 1
        }
        if let find = filenameFindSelection, find.followsMatches {
            replaceFindSelection(with: Set(filtered.lazy.map(\.id).filter { !find.excluded.contains($0) }))
        }
        if let afterMark, let previousIndex {
            advanceAfterMark(afterMark, from: previousIndex, in: previousOrder, mode: focusMode)
            return
        }
        if !isLoading, !isRestoringReviewPosition, focus != nil || focusMode != .grid || resultsReturned || focusFirstVisibleIfNeeded,
           focus.flatMap({ position[$0] }) == nil {
            focus = visible.first { selection.contains($0.id) && isCandidate($0, in: focusMode) }?.id
                ?? visible.first { isCandidate($0, in: focusMode) }?.id
        }
        if filenameFindSelection?.followsMatches == true {
            anchor = focus.flatMap { selection.contains($0) ? $0 : nil } ?? visibleSelectionOrFirst?.id
        }
    }

    private func replaceFindSelection(with ids: Set<String>) {
        guard selection != ids else { return }
        appliesFilenameFindSelection = true
        selection = ids
        appliesFilenameFindSelection = false
    }

    private func makeFilenameFindQuery(_ text: String) -> FilenameFindQuery {
        FilenameFindQuery(text) { name in
            if exactSearchableFilenames == nil {
                if searchableFilenames == nil { searchableFilenames = captures.map(SearchableFilenames.init) }
                exactSearchableFilenames = Set((searchableFilenames ?? []).lazy.flatMap(\.names.exactNames))
            }
            return exactSearchableFilenames?.contains(name) == true
        }
    }

    private func advanceAfterMark(_ advance: MarkAdvance, from index: Int, in previousOrder: [PhotoCapture], mode: ReviewMode) {
        let previousID = previousOrder[index].id
        let remainsVisible = position[previousID] != nil
        guard advance == .focusedFrame || !remainsVisible else { return }
        let eligible: (PhotoCapture) -> Bool = { self.position[$0.id] != nil && self.isCandidate($0, in: mode) }
        if let next = previousOrder.dropFirst(index + 1).first(where: eligible) {
            let followsSelection = advance == .removedFocusedFrame && selection.count == 1 && selection.contains(previousID)
            if advance == .focusedFrame || followsSelection { focusKeepingMultipleSelection(on: next.id) }
            else { focus = next.id }
        } else if !remainsVisible {
            focus = previousOrder.prefix(index).last(where: eligible)?.id
        }
    }

    func isCandidate(_ capture: PhotoCapture, in mode: ReviewMode) -> Bool {
        mode != .compare || capture.id != reference
    }

    func beginFilenameFindReplacement() {
        replacesFilenameFindOnEdit = true
    }

    func stopFollowingFindMatches() {
        filenameFindSelection?.followsMatches = false
    }

    func choose(_ id: String, extending: Bool, toggling: Bool, focusTarget: Bool = true) {
        guard let index = position[id] else { return }
        cancelPendingReviewPosition()
        stopFollowingFindMatches()
        if extending, let focus, let start = (anchor.flatMap { position[$0] } ?? position[focus]) {
            anchor = visible[start].id
            let range = min(index, start)...max(index, start)
            // Moving the endpoint can shrink the range while retaining separate Command-click picks.
            let base = selectionBeforeRange ?? selection
            selection = base.union(visible[range].lazy.map(\.id))
            selectionBeforeRange = base
        } else if toggling {
            if selection.remove(id) != nil { filenameFindSelection?.excluded.insert(id) }
            else { selection.insert(id) }
            anchor = id
        } else {
            selection = [id]
            anchor = id
        }
        if focusTarget { focus = id }
    }

    func navigationTarget(by delta: Int, surfaceMode: ReviewMode, allowsCurrent: Bool = false) -> PhotoCapture? {
        guard !visible.isEmpty else { return nil }
        let index = focus.flatMap { position[$0] }
        var target = index.map { min(max($0 + delta, 0), visible.count - 1) } ?? (delta < 0 ? visible.count - 1 : 0)
        if !isCandidate(visible[target], in: surfaceMode) {
            let next = target + (delta < 0 ? -1 : 1)
            guard visible.indices.contains(next) else { return nil }
            target = next
        }
        let capture = visible[target]
        return allowsCurrent || capture.id != focus ? capture : nil
    }

    func advance(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        let mode = surfaceMode ?? self.mode
        guard let target = navigationTarget(by: delta, surfaceMode: mode, allowsCurrent: true) else { return }
        cancelPendingReviewPosition()
        if mode == .grid {
            choose(target.id, extending: extend, toggling: false)
        } else {
            focusKeepingMultipleSelection(on: target.id)
        }
    }

    func advanceAfterCaption(
        from id: String, surfaceMode: ReviewMode, direction: Int = 1, canEdit: (PhotoCapture) -> Bool
    ) -> String? {
        guard let next = captionDestination(from: id, surfaceMode: surfaceMode, direction: direction, canEdit: canEdit)
        else { return nil }
        focusKeepingMultipleSelection(on: next.id)
        return next.id
    }

    var visibleSelectionIDs: Set<String> {
        // Position is an index rebuilt alongside the observed visible layout.
        _ = layoutGeneration
        return selection.filter { position[$0] != nil }
    }

    func captionDestination(
        from id: String, surfaceMode: ReviewMode, direction: Int = 1, canEdit: (PhotoCapture) -> Bool
    ) -> PhotoCapture? {
        guard let index = position[id] else { return nil }
        let useShortlist = selection.count > 1 && selection.contains(id)
        func isEligible(_ capture: PhotoCapture) -> Bool {
            isCandidate(capture, in: surfaceMode) && (!useShortlist || selection.contains(capture.id)) && canEdit(capture)
        }
        return direction < 0
            ? visible.prefix(index).last(where: isEligible)
            : visible.dropFirst(index + 1).first(where: isEligible)
    }

    func focusKeepingMultipleSelection(on id: String) {
        focus = id
        if selection.count <= 1 {
            selection = [id]
            anchor = id
        }
    }
}

private struct SearchableFilenames {
    var names: FilenameFindNames

    init(_ capture: PhotoCapture) {
        let file = capture.primary
        names = FilenameFindNames(
            primary: file.url.lastPathComponent,
            companion: file.kind == .raw ? capture.raster?.url.lastPathComponent : nil
        )
    }

    static func retaining(_ cached: [Self], from previous: [PhotoCapture], in captures: [PhotoCapture]) -> [Self] {
        var previousOffsets: [String: Int]?
        return captures.enumerated().map { index, capture in
            let prior: Int?
            if index < previous.count, previous[index].id == capture.id {
                prior = index
            } else if let previousOffsets {
                prior = previousOffsets[capture.id]
            } else if index < previous.count {
                // An insertion or removal can shift entries. Appends only use the aligned prefix.
                let offsets = Dictionary(uniqueKeysWithValues: previous.enumerated().map { ($0.element.id, $0.offset) })
                previousOffsets = offsets
                prior = offsets[capture.id]
            } else {
                prior = nil
            }
            guard let prior, sameSources(previous[prior], capture) else { return Self(capture) }
            return cached[prior]
        }
    }

    private static func sameSources(_ previous: PhotoCapture, _ current: PhotoCapture) -> Bool {
        if previous.files == current.files { return true }
        let oldPrimary = previous.primary
        let newPrimary = current.primary
        guard oldPrimary.kind == newPrimary.kind, oldPrimary.url == newPrimary.url else { return false }
        return oldPrimary.kind != .raw || previous.raster?.url == current.raster?.url
    }
}
