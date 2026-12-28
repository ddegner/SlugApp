import AppKit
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

enum SelectionMetadataFieldEdit: Codable, Equatable {
    case set(SelectionMetadataValue)
    case clear
}

struct SelectionMetadataBaseline: Sendable {
    typealias Target = MetadataBaselineTarget

    let fields: [InspectorField: SelectionMetadataFieldState]
    var targets: [String: Target]
    let writeProblem: String?
    let readOrder: MetadataReadOrder

    /// Change the key without adopting a newer file or sidecar snapshot.
    @MainActor
    mutating func followRegroupedPhotos(_ changes: [String: PhotoCapture], in scope: SelectionMetadataScope, renamed: Set<String> = []) throws {
        var revised = targets
        for id in changes.keys { revised[id] = nil }
        for (id, photo) in changes {
            guard let target = targets[id] else { continue }
            let reviewed = renamed.contains(id) ? photo : target.capture.followingGrouping(of: photo)
            guard reviewed.matchesEditTarget(photo) else { throw XMPStoreError.sourceChanged }
            revised[reviewed.id] = Target(capture: reviewed, snapshot: target.snapshot)
        }
        guard scope.captureIDs == Set(revised.keys) else { throw XMPStoreError.sourceChanged }
        targets = revised
    }

    static func read(_ captures: [PhotoCapture], readOrder: MetadataReadOrder = .default) async throws -> Self {
        let reader = XMPStore(qos: .utility)
        var fields: [InspectorField: SelectionMetadataFieldState] = [:]
        var targets: [String: Target] = [:]
        var writeProblem: String?
        for capture in captures {
            try Task.checkCancellation()
            let review: (values: XMPMetadata, version: XMPVersion, sidecarWriteError: XMPStoreError?, snapshot: XMPSnapshot)
            do {
                review = try await reader.readSelectionEditorialMetadata(for: capture, readOrder: readOrder)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
            targets[capture.id] = Target(capture: capture, snapshot: review.snapshot)
            if writeProblem == nil {
                if let problem = review.sidecarWriteError {
                    writeProblem = "\(capture.filename). \(problem.localizedDescription)"
                } else if capture.hasAmbiguousCompanions {
                    writeProblem = "\(capture.filename) has ambiguous companions."
                }
            }
            for field in InspectorField.editorialFields where fields[field] != .mixed {
                fields[field] = field.selectionState(in: review.values, previous: fields[field])
            }
        }
        return Self(fields: fields, targets: targets, writeProblem: writeProblem, readOrder: readOrder)
    }
}

@MainActor @Observable
final class SelectionMetadataSession {
    fileprivate(set) var scope: SelectionMetadataScope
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
    var isDirty: Bool { draft.hasPendingChanges }
    var message: String? {
        saveError ?? readError ?? baseline?.writeProblem
            ?? (!isLoading && !canWrite ? "Metadata edits need a writable APFS volume." : nil)
    }
    var canEdit: Bool { acceptsEdits && (draft.isPaste || baseline != nil) }
    var canSave: Bool { canEdit && draft.canApply }
    var canStagePaste: Bool { acceptsEdits && !draft.isPaste && !isDirty }
    private var acceptsEdits: Bool {
        canWrite && !isSaving && execution == nil && readError == nil && baseline?.writeProblem == nil
    }

    fileprivate func original(for field: InspectorField) -> SelectionMetadataFieldState {
        if let baseline { return baseline.fields[field] ?? .empty }
        return readError == nil ? .loading : .failed
    }

    func value(for field: InspectorField) -> SelectionMetadataFieldState {
        draft.value(for: field, original: original(for: field))
    }

    func copyBaseline(for capture: PhotoCapture) -> XMPVersion? {
        guard let target = baseline?.targets[capture.id], target.capture == capture else { return nil }
        return target.snapshot.version
    }
}

@MainActor
struct SelectionMetadataDeparture {
    enum Decision { case save, discard, cancel }
    enum Edit {
        case selection(SelectionMetadataSession)
        case paste(SingleEditorialPaste)
        case remote(ServerReview)

        @MainActor var origin: ReviewMode {
            switch self {
            case .selection(let session): session.origin
            case .paste(let paste): paste.origin
            case .remote(let server): server.draftOrigin
            }
        }
    }

    let id = UUID()
    let edit: Edit
    let window: ReviewWindow
    let resume: @MainActor () -> Void
    var targets: PhotoFileSelection?
    var isSaving = false

    var applyTitle: String {
        switch edit {
        case .selection(let session): "Apply to \(session.scope.count.formatted()) Photos"
        case .paste: "Apply to 1 Photo"
        case .remote(let server):
            server.draftTargets.count > 1 ? "Apply to \(server.draftTargets.count.formatted()) Photos" : "Apply to 1 Photo"
        }
    }
}

@MainActor @Observable
final class SelectionMetadataState {
    fileprivate(set) var departure: SelectionMetadataDeparture?
    fileprivate var presentedScope: SelectionMetadataScope?
    fileprivate var sessions: [SelectionMetadataScope: SelectionMetadataSession] = [:]
    @ObservationIgnored fileprivate var loadTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var loadGeneration = UUID()

    func followRegroupedPhotos(_ changes: [String: PhotoCapture], in tab: ReviewTab, renamed: Set<String>, mapping: (String) -> String?) {
        for (old, session) in sessions where old.tabID == tab.id && old.leaseID == ObjectIdentifier(tab.lease)
            && session.isDirty && (!session.isSaving || !old.captureIDs.isDisjoint(with: renamed)) && !old.captureIDs.isDisjoint(with: changes.keys) {
            let scope = SelectionMetadataScope(tabID: old.tabID, leaseID: old.leaseID,
                                               captureIDs: Set(old.captureIDs.compactMap(mapping)))
            guard scope.count == old.count, sessions[scope] == nil else { continue }
            do {
                try session.baseline?.followRegroupedPhotos(changes, in: scope, renamed: renamed)
            } catch {
                session.saveError = error.localizedDescription
                continue
            }
            sessions[old] = nil
            session.scope = scope
            sessions[scope] = session
            if presentedScope == old { presentedScope = scope }
        }
    }
}

extension Workspace {
    var selectionMetadataScope: SelectionMetadataScope? { selectionMetadataScope(in: activeReviewMode) }

    func selectionMetadataScope(in mode: ReviewMode) -> SelectionMetadataScope? {
        guard let tab = activeTab, !tab.isRemote, tab.selectionSize == .multiple,
              case .group(let visibleIDs) = tab.editingTarget(in: mode) else { return nil }
        return SelectionMetadataScope(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), captureIDs: visibleIDs)
    }

    var selectionMetadataSession: SelectionMetadataSession? {
        selectionMetadataSession(for: selectionMetadataScope)
    }

    func selectionMetadataSession(for scope: SelectionMetadataScope?) -> SelectionMetadataSession? {
        scope.flatMap { selectionMetadataState.sessions[$0] }
    }

    func selectionMetadataSession(editing capture: PhotoCapture) -> SelectionMetadataSession? {
        selectionMetadataState.sessions.values.first {
            $0.scope.tabID == activeID && $0.isDirty && $0.scope.captureIDs.contains(capture.id)
                && isCurrentSelectionMetadataSession($0)
        }
    }

    var selectionMetadataLoadTask: Task<Void, Never>? { selectionMetadataState.loadTask }

    /// A checked paste can belong to one photo or to an entire selection.
    /// Ask the edit which photos it covers, even if the visible selection has changed.
    func pendingMetadataEdit(
        in tabID: UUID? = nil, excluding submitted: SelectionMetadataSession? = nil, excludingSaves: Bool = false,
        matching includes: (String) -> Bool = { _ in true }
    ) -> SelectionMetadataDeparture.Edit? {
        pendingMetadataEdit(in: tabID, excluding: submitted, excludingSaves: excludingSaves) { id, _ in includes(id) }
    }

    private func pendingMetadataEdit(
        in tabID: UUID?, excluding submitted: SelectionMetadataSession? = nil, excludingSaves: Bool = false,
        matchingTarget includes: (String, PhotoCapture?) -> Bool
    ) -> SelectionMetadataDeparture.Edit? {
        if let server = serverReview, server.dirty, (tabID == nil || tabID == server.tab.id),
           server.connected || server.pending == nil, !excludingSaves || server.draftSent == nil,
           server.draftTargets.contains(where: { includes($0, server.tab.byID[$0]) }) {
            return .remote(server)
        }
        for session in selectionMetadataState.sessions.values where session !== submitted && session.isDirty && (!excludingSaves || !session.isSaving) &&
            (tabID == nil || session.scope.tabID == tabID) {
            let scope = session.scope
            // A paste can be checked while the original metadata is still loading.
            guard scope.captureIDs.contains(where: { id in
                let photo = session.baseline?.targets[id]?.capture
                    ?? tabs.first(where: { $0.id == scope.tabID })?.reviewPhotos[id]
                return includes(id, photo)
            }) else { continue }
            return .selection(session)
        }
        return editorialPastes.values.first {
            (tabID == nil || $0.tabID == tabID) && (!excludingSaves || $0.save == nil)
                && $0.draft.hasPendingChanges && includes($0.capture.id, $0.capture)
        }.map(SelectionMetadataDeparture.Edit.paste)
    }

    /// Finder can remove a single member of an edited photo. Compare the
    /// actual filenames, including owned sidecars, resolving aliases off `@MainActor`.
    func hasUnfinishedMetadataEditOffMain(removing files: [URL]) async -> Bool {
        guard !files.isEmpty else { return false }
        let names = Set(files.map { PhotoLibrary.identifierComponent($0.lastPathComponent, caseSensitive: false) })
        var candidates: [PhotoCapture] = []
        var seen = Set<String>()
        func addIfNameMatches(_ photo: PhotoCapture?) {
            guard let photo, !seen.contains(photo.id),
                  photo.files.contains(where: { names.contains(PhotoLibrary.identifierComponent($0.url.lastPathComponent, caseSensitive: false)) })
            else { return }
            seen.insert(photo.id)
            candidates.append(photo)
        }
        for draft in drafts.values where draft.isDirty { addIfNameMatches(draft.capture) }
        for session in selectionMetadataState.sessions.values where session.isDirty {
            for id in session.scope.captureIDs {
                let photo = session.baseline?.targets[id]?.capture
                    ?? tabs.first(where: { $0.id == session.scope.tabID })?.reviewPhotos[id]
                addIfNameMatches(photo)
            }
        }
        for paste in editorialPastes.values where paste.draft.hasPendingChanges { addIfNameMatches(paste.capture) }
        guard !candidates.isEmpty else { return false }
        let matched = await Self.filterMatchingMembersOffMain(candidates: candidates, files: files)
        return !matched.isEmpty
    }

    /// Keep the original edit and the requested action together. A second event cannot
    /// replace the destination while the photographer decides or a write is in progress.
    @discardableResult
    func deferSelectionMetadataDeparture(
        in tabID: UUID? = nil, matching includes: (String) -> Bool = { _ in true },
        when leaves: @autoclosure () -> Bool = true,
        window: ReviewWindow? = nil, resume: @escaping @MainActor () -> Void
    ) -> Bool {
        deferDeparture(in: tabID, matching: includes, when: { _ in leaves() }) { edit in
            SelectionMetadataDeparture(edit: edit, window: window ?? keyReviewWindow, resume: resume)
        }
    }

    /// Closing the other window leaves the editor open. If its window is
    /// already gone, resolve the edit before closing the last review window.
    func deferReviewWindowClose(_ role: ReviewWindow, resume: @escaping @MainActor () -> Void) -> Bool {
        deferDeparture(in: activeID, matching: { _ in true }, when: { edit in
            let owner = edit.origin.window
            return owner == role || windowRouter.window(for: owner)?.isVisible != true
        }) { edit in
            SelectionMetadataDeparture(edit: edit, window: role, resume: resume)
        }
    }

    /// A scan can reuse the same key for a different image during Apply or Discard.
    /// Keep the requested order and advance only through verified changes by Slug.
    func deferPhotoCommand(
        retaining photos: @autoclosure () -> [PhotoCapture], in tab: ReviewTab,
        matching affected: ((String) -> Bool)? = nil, when leaves: @autoclosure () -> Bool = true,
        window: ReviewWindow? = nil, resume: @escaping @MainActor ([PhotoCapture]) -> Void
    ) -> Bool {
        // Destructive commands must resolve overlapping edits even in a different tab.
        deferDeparture(in: affected == nil ? tab.id : nil, matching: affected ?? { _ in true }, when: { _ in leaves() }) { edit in
            let selection = PhotoFileSelection(photos(), lease: tab.lease)
            return SelectionMetadataDeparture(edit: edit, window: window ?? keyReviewWindow, resume: { [weak self, weak tab] in
                guard let self, let tab, activeTab === tab, tab.lease === selection.lease else { return }
                guard selection.captures.allSatisfy({ tab.byID[$0.id] == $0 }) else {
                    notice = XMPStoreError.sourceChanged.localizedDescription
                    return
                }
                resume(selection.captures)
            }, targets: selection)
        }
    }

    private func deferDeparture(
        in tabID: UUID?, matching includes: (String) -> Bool, when leaves: (SelectionMetadataDeparture.Edit) -> Bool,
        request: (SelectionMetadataDeparture.Edit) -> SelectionMetadataDeparture
    ) -> Bool {
        let state = selectionMetadataState
        if state.departure != nil { return true }
        guard let edit = pendingMetadataEdit(in: tabID, matching: includes), leaves(edit) else { return false }
        let departure = request(edit)
        if case .remote(let server) = edit, server.draftTargets.count == 1 && server.connected && !server.draft.isPaste {
            server.endMetadataEditing()
        }
        // Apply and ⌘S already made the decision. Never present a choice while waiting for their write.
        if !waitForDepartureSave(departure) { state.departure = departure }
        return true
    }

    func isCurrentSelectionMetadataSession(_ session: SelectionMetadataSession) -> Bool {
        selectionMetadataScope(in: session.origin) == session.scope
    }

    func departureApplyAction(_ departure: SelectionMetadataDeparture) -> ReviewCommandAction {
        switch departure.edit {
        case .remote(let server):
            guard serverReview === server else { return .unavailable }
            return server.applyAction
        case .selection(let session):
            guard isCurrentSelectionMetadataSession(session), selectionMetadataSession(for: session.scope) === session else {
                return .init(isEnabled: false, reason: "The original selection is no longer available.") {}
            }
            return metadataSaveAction(in: session.origin)
        case .paste(let paste):
            guard activeTab?.id == paste.tabID, editorialPastes[paste.capture.id]?.draft === paste.draft,
                  activeTab?.editingTarget(in: paste.origin).photo == paste.capture else {
                return .init(isEnabled: false, reason: "The original photo is no longer available.") {}
            }
            return metadataSaveAction(in: paste.origin, displayed: paste.capture)
        }
    }

    func selectionLeavesEdit(in tab: ReviewTab, mode: ReviewMode, selecting ids: Set<String>, focus: PhotoCapture?) -> Bool {
        let next = tab.editingTarget(in: mode, selection: ids, focus: focus)
        switch pendingMetadataEdit(in: tab.id) {
        case .remote(let server):
            guard server.draftOrigin == mode else { return true }
            switch next {
            case .single(let capture): return server.draftTargets != [capture.id]
            case .group(let ids): return Set(server.draftTargets) != ids
            case .none: return true
            }
        case .selection(let session): return session.origin != mode || next != .group(session.scope.captureIDs)
        case .paste(let paste): return paste.origin != mode || next != .single(paste.capture)
        case nil: return false
        }
    }

    func selectionMetadataScopeChanges(
        in tab: ReviewTab, scope: ReviewScope? = nil,
        ratings enabledRatings: Set<Int>? = nil, colors enabledColors: Set<LocalLabel>? = nil,
        filenameQuery: String? = nil, marks projectedMarks: [String: LocalMark]? = nil
    ) -> Bool {
        let paste = editorialPastes.values.first { $0.tabID == tab.id && $0.draft.hasPendingChanges }
        let server = serverReview.flatMap { $0.tab === tab && $0.dirty ? $0 : nil }
        let singleID = paste?.capture.id ?? (server?.draftTargets.count == 1 ? server?.draftTargets.first : nil)
        let ids = tab.selection
        // Test the current photo against the proposed filters even when it isn't selected.
        // Keep the actual selection separate so Show Selected still excludes it.
        var candidates = ids
        if let singleID { candidates.insert(singleID) }
        let captures = candidates.compactMap { tab.byID[$0] }
        let marks = projectedMarks ?? marksStore.displaySnapshot
        let query = tab.makeFilenameFindQuery(filenameQuery ?? tab.filenameQuery)
        let projection = ReviewProjection.calculate(
            captures,
            filters: .init(scope: scope ?? tab.scope, selectedIDs: ids,
                           ratings: enabledRatings ?? tab.enabledRatings, colors: enabledColors ?? tab.enabledColors),
            marks: marks, ratings: ratings,
            labels: reviewLabels,
            query: query, names: query.isEmpty ? nil : captures.map(FilenameFindNames.init),
            sort: .filename, dates: [:], orderedIDs: [], reverse: false
        )
        let visible = Set(projection.captures.map(\.id))
        let nextSheet = ids.intersection(visible)
        let session = selectionMetadataState.sessions.values.first { $0.scope.tabID == tab.id && $0.isDirty }
        let origin = paste?.origin ?? session?.origin ?? server?.draftOrigin
        if let id = singleID, let origin {
            guard tab.editingTarget(in: origin).photo?.id == id else { return true }
            if origin == .survey {
                if marks[id]?.picked != true { return true }
            } else if !visible.contains(id) { return true }
        }
        guard origin == .survey else {
            return nextSheet != (session?.scope.captureIDs ?? tab.visibleSelectionIDs)
        }
        // Only photos leaving the sheet now are deselected. Independent table picks survive.
        let removed = tab.visibleSelectionIDs.subtracting(nextSheet)
        let nextTable = ids.subtracting(removed).filter { tab.byID[$0] != nil && marks[$0]?.picked == true }
        return nextTable != (session?.scope.captureIDs ?? tab.selectedIDs(in: .survey))
    }

    func resolveSelectionMetadataDeparture(_ departure: SelectionMetadataDeparture, decision: SelectionMetadataDeparture.Decision) {
        let state = selectionMetadataState
        guard state.departure?.id == departure.id, state.departure?.isSaving == false else { return }
        switch decision {
        case .cancel:
            state.departure = nil
        case .discard:
            switch departure.edit {
            case .remote(let server):
                guard serverReview === server, server.draftSent == nil else { state.departure = nil; return }
                server.discardDraft(refresh: false)
            case .selection(let session):
                guard !session.isSaving else { return }
                if isCurrentSelectionMetadataSession(session) { discardSelectionMetadataEdits(in: session.scope) }
                else { state.sessions.removeValue(forKey: session.scope) }
            case .paste(let paste):
                guard editorialPastes[paste.capture.id]?.draft === paste.draft else { state.departure = nil; return }
                discardEditorialPaste(for: paste.capture)
            }
            state.departure = nil
            departure.resume()
        case .save:
            let action = departureApplyAction(departure)
            guard action.isEnabled else { return }
            action.perform()
            if !waitForDepartureSave(departure) { state.departure = nil }
        }
    }

    // Capture the command before its completion clears the editor's save handle.
    @discardableResult
    private func waitForDepartureSave(_ departure: SelectionMetadataDeparture) -> Bool {
        let save: Task<Void, Never>
        let succeeded: @MainActor () -> Bool
        switch departure.edit {
        case .remote(let server):
            guard let task = server.departureSave else { return false }
            save = task
            succeeded = { !server.dirty && server.pending == nil && server.unresolved == nil && server.connected }
        case .selection(let session):
            guard let task = session.saveTask, let execution = session.execution else { return false }
            save = task
            succeeded = { execution.result?.isSuccessful == true && !session.isDirty }
        case .paste(let paste):
            guard let command = paste.save, let task = command.task else { return false }
            save = task
            succeeded = { command.result?.isSuccessful == true }
        }
        var waiting = departure
        waiting.isSaving = true
        selectionMetadataState.departure = waiting
        Task { [weak self] in
            await save.value
            guard let self, selectionMetadataState.departure?.id == departure.id else { return }
            selectionMetadataState.departure = nil
            if succeeded() { departure.resume() }
        }
        return true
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
        // Keep the edited fields but obtain a fresh baseline for every original target.
        session.execution = nil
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

    func selectionMetadataWriteProblem(_ session: SelectionMetadataSession) -> String? {
        guard session.canSave, let tab = activeTab else { return nil }
        return batchScopeIssue(tab, lease: tab.lease, captures: tab.selectedCaptures(in: session.origin),
                               submission: .selection(session))?.message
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
        replacing previous: PhotoCapture, version: XMPVersion, with capture: PhotoCapture, snapshot: XMPSnapshot
    ) {
        for session in selectionMetadataState.sessions.values {
            guard let target = session.baseline?.targets[capture.id],
                  target.capture == previous, target.snapshot.version == version else { continue }
            session.baseline?.targets[capture.id] = .init(capture: capture, snapshot: snapshot)
        }
    }

    func selectionMetadataWrites(for ids: Set<String>) -> [Task<Void, Never>] {
        selectionMetadataWritesByScope(for: ids).map(\.task)
    }

    func selectionMetadataWritesByScope(for ids: Set<String>) -> [(captureIDs: Set<String>, task: Task<Void, Never>)] {
        selectionMetadataState.sessions.values.compactMap { session in
            guard !session.scope.captureIDs.isDisjoint(with: ids), let task = session.saveTask else { return nil }
            return (session.scope.captureIDs, task)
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
                    // Handoff checks failures on the remaining images against the requested output.
                    continue
                case .conflict, .failed, .unwritten, .uncertain:
                    return "\(capture.filename). \(outcome.detail ?? "The selection metadata save has not been confirmed.")"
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
        _ clipboard: EditorialClipboard, in expectedScope: SelectionMetadataScope? = nil
    ) -> Bool {
        guard activeTab?.canWrite == true, let session = activeSelectionMetadataSession(in: expectedScope), session.canStagePaste else { return false }
        session.draft = EditorialMetadataDraft(
            clipboard: clipboard, fields: clipboard.initialChecks(preferences.metadataPasteFields)
        )
        session.saveError = nil
        return true
    }

    func saveSelectionMetadata(in expectedScope: SelectionMetadataScope? = nil) {
        guard let session = activeSelectionMetadataSession(in: expectedScope), session.canSave, !needsHiddenReview(session.draft) else { return }
        performSelectionMetadataSave(session)
    }

    private func synchronizeSelectionMetadataScope(_ scope: SelectionMetadataScope?) {
        let state = selectionMetadataState
        guard scope != state.presentedScope else { return }
        if let previous = state.presentedScope, let session = state.sessions[previous], session.isDirty {
            if !isCurrentSelectionMetadataSession(session) {
                deferSelectionMetadataDeparture(in: previous.tabID, resume: { [weak self] in
                    self?.refreshSelectionMetadata()
                })
            }
            return
        }
        cancelSelectionMetadataLoad()
        if let previous = state.presentedScope, let session = state.sessions[previous], !session.isSaving {
            state.sessions.removeValue(forKey: previous)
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
        let scope = session.scope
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
                var baseline = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: {
                    read.cancel()
                }
                guard !Task.isCancelled, session.isSaving || (state.loadGeneration == generation
                      && self?.selectionMetadataScope(in: session.origin) == session.scope) else { return }
                // A paste can be checked while its original snapshots are still loading.
                if scope != session.scope {
                    let photos = session.scope.captureIDs.compactMap { tab.reviewPhotos[$0] }
                    let matches = PhotoLibrary.matchReviewPhotos(in: photos, previous: baseline.targets.mapValues(\.capture))
                    try baseline.followRegroupedPhotos(matches.moves, in: session.scope)
                }
                session.baseline = baseline
            } catch is CancellationError {
                return
            } catch {
                guard session.isSaving || (state.loadGeneration == generation
                      && self?.selectionMetadataScope(in: session.origin) == session.scope) else { return }
                session.readError = error.localizedDescription
            }
        }
    }

    private func performSelectionMetadataSave(_ session: SelectionMetadataSession) {
        guard let input = MetadataBatchInput(self, surface: session.origin), input.tab.canWrite else { return }
        // Paste can be confirmed immediately while the exact target versions are still being read.
        let load = session.isLoading ? selectionMetadataLoadTask : nil
        guard session.baseline != nil || load != nil else { return }
        if load != nil {
            // Apply owns this read now. Browsing away must not cancel it.
            selectionMetadataState.loadTask = nil
            selectionMetadataState.loadGeneration = UUID()
        }
        let clipboard = session.draft.clipboard
        let edits = session.draft.checkedEdits
        let edit: BatchMetadataEdit = clipboard.map { .editorialPaste($0.snapshot, fields: edits.patch) } ?? .fields(edits.patch)
        session.isSaving = true
        session.saveError = nil
        let issue = batchScopeIssue(input.tab, lease: input.lease, captures: input.selected, submission: .selection(session))
        let execution = enqueueMetadataBatch(input: input, targets: input.selected, template: false) { photos, stop in
            if let issue { throw issue }
            await load?.value
            let baselineTargets: [String: MetadataBaselineTarget] = try await MainActor.run {
                guard let baseline = session.baseline, baseline.writeProblem == nil else {
                    throw BatchTemplateReviewError(session.message ?? "Couldn’t read the selected photos.")
                }
                return baseline.targets
            }
            if stop() { throw CancellationError() }
            try Task.checkCancellation()
            let plan = try await edit.plan(
                captures: photos, policy: input.policy, readOrder: input.readOrder,
                timeZone: input.timeZone, locale: input.locale, calendar: input.calendar,
                baseline: baselineTargets, stop: stop
            )
            return MetadataPreparedEdit(targets: plan.targets, warning: plan.warning)
        }
        session.execution = execution
        session.saveTask = Task { [self] in
            defer {
                session.isSaving = false
                session.saveTask = nil
                if !tabs.contains(where: { $0.id == session.scope.tabID }) {
                    selectionMetadataState.sessions.removeValue(forKey: session.scope)
                }
            }
            await execution.waitForCompletion()
            if let error = execution.preparationError {
                session.execution = nil
                session.saveError = error
                return
            }
            guard execution.result?.isSuccessful == true else { return }
            if let clipboard { rememberMetadataPaste(clipboard, edits: edits) }
            session.draft = EditorialMetadataDraft()
            session.execution = nil
            session.baseline = nil
            if selectionMetadataScope(in: session.origin) == session.scope {
                loadSelectionMetadata(session, captures: selection(in: session.origin))
            } else {
                selectionMetadataState.sessions.removeValue(forKey: session.scope)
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
        draftValue(in: metadata)?.nonemptyEdit
    }

    /// Compare only values that have finished loading. A missing value in a
    /// loaded photo counts as empty, even when other photos have a value.
    func selectionState(in metadata: XMPMetadata, previous: SelectionMetadataFieldState? = nil) -> SelectionMetadataFieldState {
        let current = selectionValue(in: metadata).map(SelectionMetadataFieldState.shared) ?? .empty
        if let previous, previous != current { return .mixed }
        return current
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
