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
    case rating = "Rating"
    var id: String { rawValue }
}

enum LocalLabel: String, Codable, CaseIterable, Identifiable {
    case none = "None"
    case red = "Red"
    case orange = "Orange"
    case amber = "Amber"
    case green = "Green"
    case blue = "Blue"
    case pink = "Pink"
    case violet = "Violet"
    var id: String { rawValue }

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
        }
    }

    static func swatchColor(for label: String) -> NSColor? {
        guard !label.isEmpty else { return nil }
        return allCases.first(where: { $0.matches(label) })?.swatchColor ?? .systemGray
    }
}

struct LocalMark: Codable, Equatable {
    var picked = false
    var label: LocalLabel = .none
    var usesStemID: Bool?
}

enum ReviewScope: String, Codable, CaseIterable, Identifiable {
    case all = "All frames"
    case picks = "Picks"
    case selected = "Selected"
    var id: String { rawValue }
}

enum ReviewMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case preview = "Preview"
    case compare = "Compare"
    var id: String { rawValue }
}

enum MarkAdvance {
    case focusedFrame
    case removedSelection
}

struct ReviewPreferences: Codable, Equatable {
    var autoAdvance = true
    var thumbnailSize: Double = 174
    var showInspector = true
    var preferPairedJPEG = true
    var inspectorLayout: InspectorLayout?
}

struct SavedWorkspace: Codable {
    var marks: [String: LocalMark] = [:]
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
        case .emptyTemplate: "Add at least one metadata change before saving a named template."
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
    let reverse: Bool
    let minimumRating: Int
    let label: LocalLabel?
    let query: String
    let position: ReviewPosition?
    let selectedIDs: Set<String>?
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

enum FlatKeywordInput {
    static func split(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct CaptionTemplate: Codable, Equatable {
    var caption: String
    var headline: String
    var keywordText: String {
        didSet { storedKeywords = nil }
    }
    var appendKeywords: Bool
    var creator: String
    var credit: String
    var copyright: String
    var rating: Int?
    var xmpLabel: XMPChange<String>?
    private var storedKeywords: [String]?
    private var storedActions: [CaptionTemplateField: CaptionTemplateAction]?
    private var storedIPTC: [IPTCField: XMPChange<IPTCValue>]?
    private var storedIPTCAppends: [IPTCField: IPTCValue]?
    private var dateCreatedSource: XMPDateCreatedSource?
    private var templateVariableStyle: XMPTemplateVariableStyle?

    var iptc: [IPTCField: XMPChange<IPTCValue>] {
        get { storedIPTC ?? [:] }
        set {
            let changes = newValue.filter { $0.value != .unchanged }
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

    func iptcAction(for field: IPTCField) -> IPTCTemplateAction {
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
        if let value = iptcAppends[field] { return value }
        if case .set(let value) = iptc[field] { return value }
        if field == .dateCreated, case .fixedDay(let day) = dateCreatedSource { return .text(day) }
        return nil
    }

    mutating func setIPTCAction(_ action: IPTCTemplateAction, for field: IPTCField) {
        switch action {
        case .leaveAsIs:
            iptc[field] = nil
            iptcAppends[field] = nil
            if field == .dateCreated { dateCreatedSource = nil }
        case .clear:
            iptc[field] = .clear
        case .set:
            let value = field == .dateCreated && validationError == .invalidFixedDay ? nil : iptcValue(for: field)
            iptc[field] = .set(value ?? field.kind.emptyValue)
        case .fixedDay:
            guard field == .dateCreated, iptcAction(for: field) != .fixedDay else { return }
            let day = if case .text(let value) = iptcValue(for: field) { String(value.prefix(10)) } else { "" }
            iptc[field] = nil
            dateCreatedSource = .fixedDay(XMPDateCreatedSource.isValidFixedDay(day) ? day : "")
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

    mutating func editIPTC(_ field: IPTCField, value: IPTCValue) {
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

    var validationError: ValidationError? {
        if case .fixedDay(let day) = dateCreatedSource, !XMPDateCreatedSource.isValidFixedDay(day) {
            return .invalidFixedDay
        }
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
        var patch = XMPPatch(
            rating: rating.map(XMPChange.set) ?? .unchanged,
            label: xmpLabel ?? .unchanged,
            caption: textChange(for: .caption, clear: clearText),
            headline: textChange(for: .headline, clear: clearText),
            creator: textChange(for: .creator, clear: clearText),
            credit: textChange(for: .credit, clear: clearText),
            copyright: textChange(for: .copyright, clear: clearText),
            iptc: iptc.mapValues { change in
                guard case .set(let value) = change else { return change }
                return .set(value.removingBlankTemplateEntries())
            },
            dateCreatedSource: dateCreatedSource
        )
        var appends: [IPTCField: IPTCValue] = [:]
        for (field, value) in iptcAppends {
            switch (field, value) {
            case (.captionWriter, .text(let names)) where Self.hasIPTCText(names):
                appends[field] = value
            case (.personsShown, .list), (.hierarchicalKeywords, .list), (.licensors, .records):
                let populated = value.removingBlankTemplateEntries()
                if populated != field.kind.emptyValue { appends[field] = populated }
            default:
                break
            }
        }
        patch.iptcAppends = appends
        if case .set(let value) = patch.caption, !value.isEmpty {
            switch action(for: .caption) {
            case .prefix: patch.captionPlacement = .prefix
            case .append: patch.captionPlacement = .append
            default: break
            }
        }
        switch action(for: .keywords) {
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

    private static func hasIPTCText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func textChange(for field: CaptionTemplateField, clear: XMPChange<String>) -> XMPChange<String> {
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
    let url: URL
    let sessionsURL: URL
    let draftsURL: URL

    init(url: URL, sessionsURL: URL, draftsURL: URL) {
        self.url = url
        self.sessionsURL = sessionsURL
        self.draftsURL = draftsURL
    }

    func save(_ state: SavedWorkspace) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    func saveReviewSessions(_ sessions: [SavedReviewSession]) throws {
        try JSONEncoder().encode(sessions).write(to: sessionsURL, options: .atomic)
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

@MainActor @Observable
final class ReviewTab: Identifiable {
    let id = UUID()
    private(set) var lease: FolderLease
    private(set) var canWrite: Bool
    private(set) var captures: [PhotoCapture] = []
    var visible: [PhotoCapture] = []
    var selection: Set<String> = []
    var focus: String?
    var anchor: String?
    var reference: String?
    var scope: ReviewScope = .all
    var sort: ReviewSort = .filename
    var reverse = false
    var minimumRating = 0
    var label: LocalLabel?
    var showsFilenameFind = false
    var filenameQuery = ""
    var mode: ReviewMode = .grid
    private var pendingReviewPosition: ReviewPosition?
    var isLoading = true
    var scanError: String?
    var metadataLoading = false
    var layoutGeneration = 0
    @ObservationIgnored var byID: [String: PhotoCapture] = [:]
    @ObservationIgnored var position: [String: Int] = [:]
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored var scanRequested = false
    @ObservationIgnored var debounce: Task<Void, Never>?
    @ObservationIgnored var isRenaming = false
    @ObservationIgnored var dateTask: Task<Void, Never>?
    @ObservationIgnored var allRatingsTask: Task<Void, Never>?
    @ObservationIgnored var labelMigration: Task<Void, Never>?
    @ObservationIgnored var watcher: FolderEvents?
    @ObservationIgnored var folderOpenProfile: FolderOpenProfile?
    @ObservationIgnored var dates: [String: Date] = [:]
    @ObservationIgnored var datedRevisions: [String: String] = [:]
    @ObservationIgnored var completedOnce = false
    @ObservationIgnored private var searchableFilenames: [SearchableFilenames]?

    var title: String { lease.url.lastPathComponent }
    var isRestoringReviewPosition: Bool { pendingReviewPosition != nil }
    var focused: PhotoCapture? {
        let frames = visible
        return focus.flatMap { id in position[id].map { frames[$0] } }
    }
    var pinned: PhotoCapture? {
        guard let reference else { return nil }
        _ = captures // A filtered-out reference still needs to update after a scan.
        return byID[reference]
    }

    init(lease: FolderLease, session: SavedReviewSession? = nil) {
        self.lease = lease
        canWrite = PhotoLibrary.isLocalAPFS(lease.url)
        if let session {
            scope = session.scope
            sort = session.sort
            reverse = session.reverse
            minimumRating = min(5, max(0, session.minimumRating))
            label = session.label
            filenameQuery = session.query
            showsFilenameFind = !session.query.isEmpty
            if scope == .selected { selection = session.selectedIDs ?? [] }
            pendingReviewPosition = session.position
        }
    }

    var reviewSession: SavedReviewSession {
        let current = focus.flatMap { id in position[id].map { ReviewPosition(captureID: id, index: $0) } }
        return SavedReviewSession(
            folderPath: lease.url.path, scope: scope, sort: sort, reverse: reverse,
            minimumRating: minimumRating, label: label, query: filenameQuery,
            position: pendingReviewPosition ?? current, selectedIDs: scope == .selected ? selection : nil
        )
    }

    func cancelPendingReviewPosition() {
        if pendingReviewPosition != nil { pendingReviewPosition = nil }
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
        precondition(lease.url == self.lease.url)
        self.lease = lease
        canWrite = PhotoLibrary.isLocalAPFS(lease.url)
    }

    @discardableResult
    func replaceCaptures(
        _ captures: [PhotoCapture], complete: Bool, marks: [String: LocalMark], ratings: [String: Int],
        labels: [String: String] = [:]
    ) -> [String: LocalMark]? {
        self.captures = captures
        searchableFilenames = nil
        var capturesByID = [String: PhotoCapture](minimumCapacity: captures.count)
        for capture in captures {
            let previous = capturesByID.updateValue(capture, forKey: capture.id)
            precondition(previous == nil, "Duplicate capture ID")
        }
        byID = capturesByID
        if complete {
            selection = selection.filter { byID[$0] != nil }
            if let reference, byID[reference] == nil { self.reference = nil }
        }
        let migratedMarks = complete ? migrateAmbiguousMarks(marks) : nil
        updateVisible(marks: migratedMarks ?? marks, ratings: ratings, labels: labels)
        if complete { completedOnce = true }
        return migratedMarks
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
        afterMark: MarkAdvance? = nil, surfaceMode: ReviewMode? = nil
    ) {
        let focusMode = surfaceMode ?? mode
        let previousIndex = afterMark.flatMap { _ in focus.flatMap { position[$0] } }
        let previousOrder = previousIndex != nil ? visible : []
        let query = filenameQuery.isEmpty ? "" :
            SearchableFilenames.fold(filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        var filtered = captures
        if scope != .all || minimumRating > 0 || label != nil || !query.isEmpty {
            if !query.isEmpty, searchableFilenames == nil {
                searchableFilenames = captures.map(SearchableFilenames.init)
            }
            let filenames = query.isEmpty ? nil : searchableFilenames
            filtered = captures.enumerated().compactMap { index, capture in
                if scope == .picks, marks[capture.id]?.picked != true { return nil }
                if scope == .selected, !selection.contains(capture.id) { return nil }
                if minimumRating > 0, (ratings[capture.id] ?? 0) < minimumRating { return nil }
                if let label {
                    let matches = labels[capture.id].map(label.matches) ?? ((marks[capture.id]?.label ?? .none) == label)
                    if !matches { return nil }
                }
                if let filenames, !filenames[index].contains(query) { return nil }
                return capture
            }
        }
        switch sort {
        case .filename: break
        case .captured, .modified:
            filtered.sort { lhs, rhs in
                let a = sort == .captured ? dates[lhs.id] ?? lhs.primary.modified : lhs.primary.modified
                let b = sort == .captured ? dates[rhs.id] ?? rhs.primary.modified : rhs.primary.modified
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return (a ?? .distantPast) < (b ?? .distantPast)
            }
        case .rating:
            filtered.sort { lhs, rhs in
                let a = ratings[lhs.id] ?? 0
                let b = ratings[rhs.id] ?? 0
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return a > b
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
        if let afterMark, let previousIndex {
            advanceAfterMark(afterMark, from: previousIndex, in: previousOrder, mode: focusMode)
            return
        }
        if !isLoading, !isRestoringReviewPosition, focus != nil || focusMode != .grid || resultsReturned,
           focus.flatMap({ position[$0] }) == nil {
            focus = visible.first { selection.contains($0.id) && isCandidate($0, in: focusMode) }?.id
                ?? visible.first { isCandidate($0, in: focusMode) }?.id
        }
    }

    private func advanceAfterMark(_ advance: MarkAdvance, from index: Int, in previousOrder: [PhotoCapture], mode: ReviewMode) {
        let remainsVisible = position[previousOrder[index].id] != nil
        guard advance == .focusedFrame || !remainsVisible else { return }
        let eligible: (PhotoCapture) -> Bool = { self.position[$0.id] != nil && self.isCandidate($0, in: mode) }
        if let next = previousOrder.dropFirst(index + 1).first(where: eligible) {
            if advance == .focusedFrame { focusKeepingMultipleSelection(on: next.id) }
            else { focus = next.id }
        } else if !remainsVisible {
            focus = previousOrder.prefix(index).last(where: eligible)?.id
        }
    }

    private func isCandidate(_ capture: PhotoCapture, in mode: ReviewMode) -> Bool {
        mode != .compare || capture.id != reference
    }

    func choose(_ id: String, extending: Bool, toggling: Bool) {
        guard let index = position[id] else { return }
        cancelPendingReviewPosition()
        if extending, let anchor, let start = position[anchor] {
            let range = min(index, start)...max(index, start)
            selection.formUnion(visible[range].map(\.id))
        } else if toggling {
            if selection.remove(id) == nil { selection.insert(id) }
            anchor = id
        } else {
            selection = [id]
            anchor = id
        }
        focus = id
    }

    func advance(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        guard !visible.isEmpty else { return }
        let mode = surfaceMode ?? self.mode
        let index = focus.flatMap { position[$0] }
        var target = index.map { min(max($0 + delta, 0), visible.count - 1) } ?? (delta < 0 ? visible.count - 1 : 0)
        if mode == .compare, visible[target].id == reference {
            let next = target + (delta < 0 ? -1 : 1)
            guard visible.indices.contains(next) else { return }
            target = next
        }
        cancelPendingReviewPosition()
        if mode == .grid {
            choose(visible[target].id, extending: extend, toggling: false)
        } else {
            focusKeepingMultipleSelection(on: visible[target].id)
        }
    }

    func advanceAfterCaption(
        from id: String, surfaceMode: ReviewMode, canEdit: (PhotoCapture) -> Bool
    ) -> String? {
        guard let index = position[id] else { return nil }
        let useShortlist = selection.count > 1 && selection.contains(id)
        guard let next = visible.dropFirst(index + 1).first(where: {
            isCandidate($0, in: surfaceMode) && (!useShortlist || selection.contains($0.id)) && canEdit($0)
        }) else { return nil }
        focusKeepingMultipleSelection(on: next.id)
        return next.id
    }

    private func focusKeepingMultipleSelection(on id: String) {
        focus = id
        if selection.count <= 1 {
            selection = [id]
            anchor = id
        }
    }
}

private struct SearchableFilenames {
    private static let locale = Locale(identifier: "en_US_POSIX")

    let primary: String
    let companion: String?

    init(_ capture: PhotoCapture) {
        let file = capture.primary
        primary = Self.fold(file.url.lastPathComponent)
        companion = file.kind == .raw ? capture.raster.map { Self.fold($0.url.lastPathComponent) } : nil
    }

    func contains(_ query: String) -> Bool {
        primary.range(of: query, options: .literal) != nil || companion?.range(of: query, options: .literal) != nil
    }

    static func fold(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 128 }) { return name.lowercased() }
        return name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
    }
}
