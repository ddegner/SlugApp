import Foundation
import FrameReviewCore
import Observation

struct SelectionMetadataScope: Hashable {
    let tabID: UUID
    let leaseID: ObjectIdentifier
    let captureIDs: Set<String>

    var count: Int { captureIDs.count }
}

typealias SelectionMetadataValue = IPTCValue

enum SelectionMetadataFieldState: Equatable {
    case loading
    case empty
    case shared(SelectionMetadataValue)
    case mixed
    case failed
}

enum SelectionMetadataFieldEdit: Equatable {
    case set(SelectionMetadataValue)
    case clear
}

struct SelectionMetadataBaseline: Sendable {
    struct Target: Sendable {
        let capture: PhotoCapture
        let version: XMPVersion
    }

    let fields: [InspectorField: SelectionMetadataFieldState]
    var targets: [String: Target]
    let writeProblem: String?
    let readOrder: MetadataReadOrder

    static func read(_ captures: [PhotoCapture], readOrder: MetadataReadOrder = .default) async throws -> Self {
        let reader = XMPStore(qos: .utility)
        var fields: [InspectorField: SelectionMetadataFieldState] = [:]
        var targets: [String: Target] = [:]
        var writeProblem: String?
        for capture in captures {
            try Task.checkCancellation()
            let review: (values: XMPMetadata, version: XMPVersion, sidecarWriteError: XMPStoreError?)
            do {
                review = try await reader.readSelectionEditorialMetadata(for: capture, readOrder: readOrder)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
            targets[capture.id] = Target(capture: capture, version: review.version)
            if writeProblem == nil {
                if let problem = review.sidecarWriteError {
                    writeProblem = "\(capture.filename). \(problem.localizedDescription)"
                } else if capture.hasAmbiguousCompanions {
                    writeProblem = "\(capture.filename) has ambiguous companions."
                }
            }
            for field in InspectorField.editorialFields where fields[field] != .mixed {
                let state = field.selectionValue(in: review.values).map(SelectionMetadataFieldState.shared) ?? .empty
                if let previous = fields[field] {
                    if previous != state { fields[field] = .mixed }
                } else {
                    fields[field] = state
                }
            }
        }
        return Self(fields: fields, targets: targets, writeProblem: writeProblem, readOrder: readOrder)
    }
}

@MainActor @Observable
final class SelectionMetadataSession {
    let scope: SelectionMetadataScope
    fileprivate var origin: ReviewMode
    fileprivate var baseline: SelectionMetadataBaseline?
    fileprivate(set) var draft = EditorialMetadataDraft()
    fileprivate(set) var execution: BatchTemplateExecution?
    fileprivate(set) var isSaving = false
    fileprivate var canWrite = false
    fileprivate var readError: String?
    fileprivate var saveError: String?
    @ObservationIgnored fileprivate(set) var saveTask: Task<Void, Never>?

    init(scope: SelectionMetadataScope, origin: ReviewMode) {
        self.origin = origin
        self.scope = scope
    }

    var isLoading: Bool { baseline == nil && readError == nil }
    var hasInvalidKeywords: Bool { draft.hasInvalidKeywords }
    var isDirty: Bool { draft.isPaste || !draft.checked.isEmpty }
    var message: String? {
        saveError ?? readError ?? baseline?.writeProblem
            ?? (!isLoading && !canWrite ? "Metadata edits need a writable APFS volume." : nil)
    }
    var canEdit: Bool { acceptsEdits && (draft.isPaste || baseline != nil) }
    var canSave: Bool { canEdit && draft.canApply }
    var canRetry: Bool { isReady && saveError == nil && execution?.result?.retryableIDs.isEmpty == false }
    var canStagePaste: Bool { acceptsEdits && !isDirty }
    private var acceptsEdits: Bool {
        canWrite && !isSaving && execution == nil && readError == nil && baseline?.writeProblem == nil
    }
    private var isReady: Bool {
        baseline != nil && baseline?.writeProblem == nil && canWrite && !isSaving
    }

    fileprivate func original(for field: InspectorField) -> SelectionMetadataFieldState {
        if let baseline { return baseline.fields[field] ?? .empty }
        return readError == nil ? .loading : .failed
    }

    func value(for field: InspectorField) -> SelectionMetadataFieldState {
        draft.value(for: field, original: original(for: field))
    }

    fileprivate var batchEdit: BatchMetadataEdit {
        if let clipboard = draft.clipboard { return .editorialPaste(clipboard.snapshot, fields: draft.patch) }
        return .fields(draft.patch)
    }
}

@MainActor
struct SelectionMetadataDeparture {
    enum Decision { case save, discard, cancel }

    let id = UUID()
    let session: SelectionMetadataSession
    let window: ReviewWindow
    let resume: @MainActor () -> Void
}

@MainActor @Observable
final class SelectionMetadataState {
    fileprivate(set) var departure: SelectionMetadataDeparture?
    fileprivate var presentedScope: SelectionMetadataScope?
    fileprivate var sessions: [SelectionMetadataScope: SelectionMetadataSession] = [:]
    @ObservationIgnored fileprivate var loadTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var loadGeneration = UUID()
}

extension Workspace {
    var selectionMetadataScope: SelectionMetadataScope? { selectionMetadataScope(in: activeReviewMode) }

    func selectionMetadataScope(in mode: ReviewMode) -> SelectionMetadataScope? {
        guard let tab = activeTab, tab.canReviewPhotos, tab.selectionSize == .multiple else { return nil }
        let visibleIDs = tab.selectedIDs(in: mode)
        guard visibleIDs.count >= 2 else { return nil }
        return SelectionMetadataScope(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), captureIDs: visibleIDs)
    }

    var selectionMetadataSession: SelectionMetadataSession? {
        selectionMetadataSession(for: selectionMetadataScope)
    }

    func selectionMetadataSession(for scope: SelectionMetadataScope?) -> SelectionMetadataSession? {
        scope.flatMap { selectionMetadataState.sessions[$0] }
    }

    var selectionMetadataLoadTask: Task<Void, Never>? { selectionMetadataState.loadTask }

    @discardableResult
    func deferSelectionMetadataDeparture(
        in tabID: UUID? = nil, when leaves: @autoclosure () -> Bool = true,
        window: ReviewWindow? = nil, resume: @escaping @MainActor () -> Void
    ) -> Bool {
        let state = selectionMetadataState
        if state.departure != nil { return true }
        guard let session = state.sessions.values.first(where: {
            (tabID == nil || $0.scope.tabID == tabID) && $0.isDirty
        }), leaves() else { return false }
        let departure = SelectionMetadataDeparture(session: session, window: window ?? keyReviewWindow, resume: resume)
        state.departure = departure
        if let save = session.saveTask { finishSelectionMetadataDeparture(departure, after: save) }
        return true
    }

    func isCurrentSelectionMetadataSession(_ session: SelectionMetadataSession) -> Bool {
        selectionMetadataScope(in: session.origin) == session.scope
    }

    func canSaveSelectionMetadataDeparture(_ departure: SelectionMetadataDeparture) -> Bool {
        selectionMetadataScope(in: departure.session.origin) == departure.session.scope
            && (departure.session.canRetry || (departure.session.canSave && !needsHiddenReview(departure.session.draft)))
    }

    func selectionMetadataScopeChanges(
        in tab: ReviewTab, scope: ReviewScope? = nil, selectedIDs: Set<String>? = nil,
        ratings enabledRatings: Set<Int>? = nil, colors enabledColors: Set<LocalLabel>? = nil,
        filenameQuery: String? = nil, marks projectedMarks: [String: LocalMark]? = nil
    ) -> Bool {
        let ids = selectedIDs ?? tab.selection
        let captures = ids.compactMap { tab.byID[$0] }
        let query = tab.makeFilenameFindQuery(filenameQuery ?? tab.filenameQuery)
        let projection = ReviewProjection.calculate(
            captures,
            filters: .init(scope: scope ?? tab.scope, selectedIDs: ids,
                           ratings: enabledRatings ?? tab.enabledRatings, colors: enabledColors ?? tab.enabledColors),
            marks: projectedMarks ?? marksStore.displaySnapshot, ratings: ratings,
            labels: portableLabels, knownLabelIDs: knownLabelIDs,
            query: query, names: query.isEmpty ? nil : captures.map(FilenameFindNames.init),
            sort: .filename, dates: [:], orderedIDs: [], reverse: false
        )
        let nextSheet = Set(projection.captures.map(\.id))
        let session = selectionMetadataState.sessions.values.first { $0.scope.tabID == tab.id && $0.isDirty }
        guard let session, session.origin == .survey else {
            return nextSheet != (session?.scope.captureIDs ?? tab.visibleSelectionIDs)
        }
        // Only photos leaving the sheet now are deselected. Independent table picks survive.
        let removed = tab.visibleSelectionIDs.subtracting(nextSheet)
        let marks = projectedMarks ?? marksStore.displaySnapshot
        let nextTable = ids.subtracting(removed).filter { tab.byID[$0] != nil && marks[$0]?.picked == true }
        return nextTable != session.scope.captureIDs
    }

    func resolveSelectionMetadataDeparture(_ departure: SelectionMetadataDeparture, decision: SelectionMetadataDeparture.Decision) {
        let state = selectionMetadataState
        guard state.departure?.id == departure.id else { return }
        let session = departure.session
        switch decision {
        case .cancel:
            state.departure = nil
        case .discard:
            guard !session.isSaving else { return }
            if selectionMetadataScope(in: session.origin) == session.scope { discardSelectionMetadataEdits(in: session.scope) }
            else { state.sessions.removeValue(forKey: session.scope) }
            state.departure = nil
            departure.resume()
        case .save:
            guard canSaveSelectionMetadataDeparture(departure) else { return }
            if session.canRetry { retrySelectionMetadata(in: session.scope) }
            else { saveSelectionMetadata(in: session.scope) }
            guard let save = session.saveTask else {
                state.departure = nil
                return
            }
            finishSelectionMetadataDeparture(departure, after: save)
        }
    }

    private func finishSelectionMetadataDeparture(_ departure: SelectionMetadataDeparture, after save: Task<Void, Never>) {
        Task { [weak self] in
            await save.value
            guard let self, selectionMetadataState.departure?.id == departure.id else { return }
            selectionMetadataState.departure = nil
            if !departure.session.isDirty { departure.resume() }
        }
    }

    var canStageSelectionMetadataPaste: Bool {
        activeTab?.canWrite == true && selectionMetadataSession?.canStagePaste == true
    }

    func refreshSelectionMetadata(in surface: ReviewMode? = nil) {
        let mode = surface ?? activeReviewMode
        let scope = selectionMetadataScope(in: mode)
        synchronizeSelectionMetadataScope(scope)
        guard let scope else { return }
        let state = selectionMetadataState
        guard !state.sessions.values.contains(where: { $0.scope != scope && $0.isDirty }) else { return }
        let session: SelectionMetadataSession
        if let existing = state.sessions[scope] {
            session = existing
        } else {
            session = SelectionMetadataSession(scope: scope, origin: mode)
            state.sessions[scope] = session
        }
        guard state.loadTask == nil, !session.isSaving, session.readError == nil else { return }
        if !session.isDirty { session.origin = mode }
        let captures = selection(in: session.origin)
        if let baseline = session.baseline {
            guard !session.isDirty, session.execution == nil,
                  baseline.readOrder != preferences.metadataReadOrder
                    || captures.contains(where: { baseline.targets[$0.id]?.capture != $0 }) else { return }
        }
        loadSelectionMetadata(session, captures: captures)
    }

    func reloadSelectionMetadata(in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), !session.isSaving else { return }
        loadSelectionMetadata(session, captures: selection(in: session.origin))
    }

    func editSelectionMetadata(
        _ field: InspectorField, value: SelectionMetadataValue?, in expectedScope: SelectionMetadataScope? = nil
    ) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), session.canEdit,
              activeTab?.canWrite == true else { return }
        session.draft.edit(field, value: value, original: session.original(for: field))
        session.saveError = nil
    }

    func hasUncommittedSelectionMetadata(in tabID: UUID? = nil) -> Bool {
        selectionMetadataState.sessions.contains { scope, session in
            (tabID == nil || scope.tabID == tabID) && session.isDirty
        }
    }

    // A template can remain open in Preview while a correction starts in the contact sheet.
    func batchTemplateConflict(for selection: BatchTemplateSelection?) -> String? {
        guard let selection, selectionMetadataState.sessions.contains(where: { scope, session in
            session.isDirty && !scope.captureIDs.isDisjoint(with: selection.scope.captureIDs)
        }) else { return nil }
        return "Apply or discard the selected photos’ pending edits before applying a template."
    }

    func uncommittedSelectionMetadataScope(in folder: URL) -> SelectionMetadataScope? {
        selectionMetadataState.sessions.values.first { session in
            session.isDirty && session.scope.captureIDs.contains { PhotoLibrary.captureID($0, isWithin: folder) }
        }?.scope
    }

    func invalidateReadSelectionMetadata(for captureID: String) {
        let state = selectionMetadataState
        if state.presentedScope?.captureIDs.contains(captureID) == true { cancelSelectionMetadataLoad() }
        for session in state.sessions.values where session.scope.captureIDs.contains(captureID) && !session.isDirty {
            session.baseline = nil
            session.readError = nil
        }
    }

    func advanceSelectionBaselineForMark(
        replacing previous: PhotoCapture, version: XMPVersion, with capture: PhotoCapture, version updated: XMPVersion
    ) {
        for session in selectionMetadataState.sessions.values {
            guard let target = session.baseline?.targets[capture.id],
                  target.capture == previous, target.version == version else { continue }
            session.baseline?.targets[capture.id] = .init(capture: capture, version: updated)
        }
    }

    func awaitSelectionMetadataWrites(for captures: [PhotoCapture]) async {
        let ids = Set(captures.map(\.id))
        while let write = selectionMetadataState.sessions.values.lazy
            .filter({ !$0.scope.captureIDs.isDisjoint(with: ids) }).compactMap(\.saveTask).first {
            await write.value
        }
    }

    func selectionMetadataWriteInProgress(for capture: PhotoCapture) -> Bool {
        selectionMetadataState.sessions.values.contains {
            $0.isSaving && $0.scope.captureIDs.contains(capture.id)
        }
    }

    func selectionHandoffBlock(for capture: PhotoCapture) -> String? {
        for session in selectionMetadataState.sessions.values
            where session.scope.captureIDs.contains(capture.id) && session.isDirty && !session.isSaving {
            if let error = session.saveError { return error }
            if let outcome = session.execution?.result?.outcomes.first(where: { $0.id == capture.id }) {
                switch outcome.status {
                case .saved, .unchanged, .partial:
                    // The sidecar is verified. Handoff checks any embedding issue against the output format.
                    continue
                case .conflict, .failed, .unwritten, .uncertain:
                    return "\(capture.filename). \(outcome.detail ?? "The selection metadata has not been verified.")"
                }
            }
            if session.hasInvalidKeywords {
                return "\(capture.filename). Check the keyword quotes in the selection metadata."
            }
            return "\(capture.filename). Apply or discard the selection metadata edits first."
        }
        return nil
    }

    func discardSelectionMetadata(in tabID: UUID? = nil) {
        let state = selectionMetadataState
        let discarded = state.sessions.keys.filter { tabID == nil || $0.tabID == tabID }
        if let scope = state.presentedScope, discarded.contains(scope) {
            cancelSelectionMetadataLoad()
        }
        for scope in discarded {
            guard state.sessions[scope]?.isSaving == false else { continue }
            state.sessions.removeValue(forKey: scope)
        }
    }

    func resetSelectionMetadataField(_ field: InspectorField, in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), session.canEdit else { return }
        session.draft.reset(field)
        session.saveError = nil
    }

    func editSelectionKeywords(_ input: String, in scope: SelectionMetadataScope) {
        guard let session = activeSelectionMetadataSession(in: scope), session.canEdit,
              activeTab?.canWrite == true else { return }
        session.draft.editKeywords(input, original: session.original(for: .metadata(.keywords)))
        session.saveError = nil
    }

    func discardSelectionMetadataEdits(in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), !session.isSaving else { return }
        let hasResults = session.execution != nil
        session.draft = EditorialMetadataDraft()
        session.execution = nil
        session.saveError = nil
        if hasResults { reloadSelectionMetadata(in: session.scope) }
    }

    @discardableResult
    func stageSelectionMetadataPaste(
        _ snapshot: EditorialMetadataSnapshot, sourceName: String, in expectedScope: SelectionMetadataScope? = nil
    ) -> Bool {
        guard activeTab?.canWrite == true, let session = activeSelectionMetadataSession(in: expectedScope), session.canStagePaste else { return false }
        session.draft = EditorialMetadataDraft(
            clipboard: EditorialClipboard(sourceName: sourceName, snapshot: snapshot),
            fields: preferences.metadataPasteFields ?? []
        )
        session.saveError = nil
        return true
    }

    func saveSelectionMetadata(in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), session.canSave, !needsHiddenReview(session.draft) else { return }
        performSelectionMetadataSave(session, retrying: nil)
    }

    func retrySelectionMetadata(in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), session.canRetry,
              let result = session.execution?.result else { return }
        performSelectionMetadataSave(session, retrying: result)
    }

    private func synchronizeSelectionMetadataScope(_ scope: SelectionMetadataScope?) {
        let state = selectionMetadataState
        guard scope != state.presentedScope else { return }
        if let previous = state.presentedScope, let session = state.sessions[previous], session.isDirty,
           selectionMetadataScope(in: session.origin) == previous { return }
        cancelSelectionMetadataLoad()
        if let previous = state.presentedScope, let session = state.sessions[previous] {
            if session.isDirty {
                deferSelectionMetadataDeparture(in: previous.tabID, resume: { [weak self] in
                    self?.refreshSelectionMetadata()
                })
            } else if !session.isSaving {
                state.sessions.removeValue(forKey: previous)
            }
        }
        state.presentedScope = scope
    }

    private func cancelSelectionMetadataLoad() {
        let state = selectionMetadataState
        state.loadTask?.cancel()
        state.loadTask = nil
        state.loadGeneration = UUID()
    }

    private func activeSelectionMetadataSession(in expectedScope: SelectionMetadataScope?) -> SelectionMetadataSession? {
        guard let scope = expectedScope ?? selectionMetadataScope,
              let session = selectionMetadataState.sessions[scope] else { return nil }
        if !session.isDirty, selectionMetadataScope == scope { session.origin = activeReviewMode }
        guard selectionMetadataScope(in: session.origin) == scope else { return nil }
        return session
    }

    private func loadSelectionMetadata(_ session: SelectionMetadataSession, captures: [PhotoCapture]) {
        guard let tab = activeTab else { return }
        let lease = tab.lease
        let order = preferences.metadataReadOrder
        let state = selectionMetadataState
        state.loadTask?.cancel()
        let generation = UUID()
        state.loadGeneration = generation
        session.canWrite = tab.canWrite
        session.baseline = nil
        session.readError = nil
        session.saveError = nil
        state.loadTask = Task { [weak self] in
            let read = Task.detached(priority: .utility) { try await SelectionMetadataBaseline.read(captures, readOrder: order) }
            defer {
                withExtendedLifetime(lease) {}
                if state.loadGeneration == generation { state.loadTask = nil }
            }
            do {
                let baseline = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: {
                    read.cancel()
                }
                guard !Task.isCancelled, state.loadGeneration == generation,
                      self?.selectionMetadataScope(in: session.origin) == session.scope else { return }
                session.baseline = baseline
            } catch is CancellationError {
                return
            } catch {
                guard state.loadGeneration == generation, self?.selectionMetadataScope(in: session.origin) == session.scope else { return }
                session.readError = error.localizedDescription
            }
        }
    }

    private func performSelectionMetadataSave(_ session: SelectionMetadataSession, retrying prior: BatchTemplateResult?) {
        guard activeTab?.canWrite == true else { return }
        // Paste can be confirmed immediately while the exact target versions are still being read.
        let load = session.isLoading ? selectionMetadataLoadTask : nil
        guard session.baseline != nil || load != nil else { return }
        let edit = session.batchEdit
        if session.draft.isPaste, prior == nil { rememberMetadataPasteFields(session.draft.checked) }
        session.isSaving = true
        session.saveError = nil
        session.saveTask = Task { [weak self] in
            defer {
                session.isSaving = false
                session.saveTask = nil
                if let self, !tabs.contains(where: { $0.id == session.scope.tabID }) {
                    selectionMetadataState.sessions.removeValue(forKey: session.scope)
                }
            }
            guard let self else { return }
            await load?.value
            guard activeSelectionMetadataSession(in: session.scope) === session, !isQuitting, session.baseline?.writeProblem == nil,
                  session.baseline != nil else { return }
            await metadataSaves.drainAdmissions(for: session.scope.captureIDs)
            let markWrites = session.scope.captureIDs.compactMap { id in
                metadataSaves.pendingMarks[id] == nil ? nil : metadataSaves.writes[id]
            }
            for write in markWrites { await write.value }
            guard let baseline = session.baseline else { return }
            do {
                let execution = try await startSelectionMetadataBatch(
                    edit, scope: session.scope, mode: session.origin, baseline: baseline.targets, retrying: prior
                )
                session.execution = execution
                await metadataSaves.writes[execution.jobID.uuidString]?.value
                guard execution.result?.isSuccessful == true else { return }
                session.draft = EditorialMetadataDraft()
                session.execution = nil
                session.baseline = nil
                if selectionMetadataScope(in: session.origin) == session.scope {
                    loadSelectionMetadata(session, captures: selection(in: session.origin))
                } else {
                    selectionMetadataState.sessions.removeValue(forKey: session.scope)
                }
            } catch {
                session.saveError = error.localizedDescription
            }
        }
    }
}

extension InspectorField {
    static let editorialFields = (InspectorMetadataField.allCases.map(InspectorField.metadata)
        + IPTCField.allCases.map(InspectorField.iptc)).filter(\.isEditorialSnapshotField)

    var isEditorialSnapshotField: Bool {
        switch self {
        case .capture, .metadata(.label): false
        case .metadata: true
        case .iptc(let field): field.group != .review
        }
    }

    func selectionValue(in metadata: XMPMetadata) -> SelectionMetadataValue? {
        let value: SelectionMetadataValue?
        switch self {
        case .capture: value = nil
        case .metadata(.keywords): value = .list(metadata.keywords)
        case .metadata(let field): value = field.textPath.flatMap { metadata[keyPath: $0] }.map(IPTCValue.text)
        case .iptc(let field): value = metadata.iptc[field]
        }
        return value.flatMap { normalizedSelectionValue($0) }
    }

    func normalizedSelectionValue(_ value: SelectionMetadataValue) -> SelectionMetadataValue? {
        switch value {
        case .text(let text): text.isEmpty ? nil : value
        case .list(let entries): entries.isEmpty ? nil : value
        case .records(let records): records.isEmpty ? nil : value
        }
    }

    func acceptsSelectionValue(_ value: SelectionMetadataValue?) -> Bool {
        switch (self, value) {
        case (.capture, _): false
        case (_, nil): true
        case (.metadata(.keywords), .list): true
        case (.metadata(.keywords), _): false
        case (.metadata, .text): true
        case (.iptc(let field), .records): field.kind == .orderedRecords || field.kind == .unorderedRecords
        case (.iptc(let field), .list): field.kind == .orderedList || field.kind == .unorderedList
        case (.iptc(let field), .text):
            field.kind != .orderedRecords && field.kind != .unorderedRecords && field.kind != .orderedList && field.kind != .unorderedList
        default: false
        }
    }

    func applySelectionEdit(_ edit: SelectionMetadataFieldEdit, to patch: inout XMPPatch) {
        switch self {
        case .capture: break
        case .iptc(let field):
            patch.iptc[field] = if case let .set(value) = edit { .set(value) } else { .clear }
        case .metadata(.keywords):
            patch.keywords = if case let .set(.list(values)) = edit { .replace(values) } else { .replace([]) }
        case .metadata(let field):
            let change: XMPChange<String>
            if case let .set(.text(value)) = edit {
                change = .set(value)
            } else {
                change = field == .label ? .clear : .set("")
            }
            switch field {
            case .caption: patch.caption = change
            case .headline: patch.headline = change
            case .creator: patch.creator = change
            case .credit: patch.credit = change
            case .copyright: patch.copyright = change
            case .label: patch.label = change
            case .keywords: break
            }
        }
    }
}
