import Foundation
import FrameReviewCore

/// One snapshot per window. Keep recovery tied to the target that raised the warning.
struct ReviewWarning {
    enum Recovery {
        case photo(PhotoCapture)
        case selection(SelectionMetadataScope)
        case server(ServerReview)
    }

    var recovery: Recovery?
    var conflict: MetadataConflictSnapshot?
    private(set) var issues = [MetadataBatch.Outcome]()
    private(set) var hasInvalidKeywords = false
    private(set) var lines = [String]()
    var text: String { lines.joined(separator: "\n") }

    fileprivate mutating func add(_ message: String?, first: Bool = false) {
        guard let message, !message.isEmpty, !lines.contains(message) else { return }
        lines.insert(message, at: first ? 0 : lines.endIndex)
    }

    fileprivate mutating func addClears(_ fields: [String]) {
        if !fields.isEmpty { add("Will clear " + fields.joined(separator: ", ")) }
    }

    fileprivate mutating func addKeywordWarning() {
        hasInvalidKeywords = true
        add("Check keyword quotes")
    }

    @MainActor fileprivate mutating func addDraft(_ draft: EditorialMetadataDraft, includeClears: Bool = true) {
        if draft.hasInvalidKeywords { addKeywordWarning() }
        else if includeClears { addClears(draft.checkedEdits.compactMap { $1 == .clear ? $0.title : nil }.sorted()) }
    }

    fileprivate mutating func addIssues(_ result: BatchTemplateResult?) {
        guard let result, !result.isSuccessful else { return }
        issues = result.outcomes.filter { $0.status.needsAttention }
        add(result.preparationError ?? (result.stopped ? "Metadata edit stopped." :
            "\(issues.count.formatted()) of \(result.outcomes.count.formatted()) photos need attention."))
    }
}

extension Workspace {
    func reviewWarning(in window: ReviewWindow) -> ReviewWarning? {
        let mode = reviewMode(for: window)
        var warning = ReviewWarning()
        if batchEditor.window == window {
            // Reuse the registered command so a keystroke only validates a large selection once.
            let apply = reviewShortcutSurfaces.action(.saveMetadata, in: window, mode: mode)
                ?? batchEditor.applyAction(batchEditor.fields(in: self), to: BatchTemplateSelection(tab: activeTab, mode: mode), in: self)
            warning.addIssues(batchEditor.issues)
            warning.add(batchEditor.status)
            warning.add(apply.disabledReason)
            warning.add(batchEditor.locationWarning)
            warning.addClears(CaptionTemplateSummary(batchEditor.editing.draft.xmpPatch).clearedFields)
        } else if let tab = activeTab, tab.canReviewPhotos {
            warning = metadataWarning(in: tab, mode: mode)
        }
        warning.add(reviewStatusMessage.warning, first: true)
        warning.add(tagSaveIssue)
        for notice in workspaceRecoveryNotices { warning.add(notice.title) }
        return warning.lines.isEmpty ? nil : warning
    }

    private func metadataWarning(in tab: ReviewTab, mode: ReviewMode) -> ReviewWarning {
        var warning = ReviewWarning()
        if let server = serverReview, server.tab === tab {
            let keys = tab.editingTargets(in: mode).map(\.id)
            warning.add(server.message)
            if server.dirty && server.draftBlocked {
                warning.add("The save target changed or could not be confirmed. Copy your edits before discarding this draft.")
            }
            if let edit = server.unfinishedEdits.first { warning.add("Couldn’t confirm the edit to \(edit.name)") }
            warning.add(keys.lazy.compactMap { server.fields[$0]?.problem }.first)
            if !server.writable { warning.add("Read-only") }
            if server.hasOtherDraft(than: keys) {
                warning.add("Finish the edit in the other selection.")
            } else {
                warning.addDraft(server.draft, includeClears: keys.count > 1 || server.draft.isPaste)
            }
            if !warning.lines.isEmpty { warning.recovery = .server(server) }
        } else if let scope = selectionMetadataScope(in: mode) {
            guard let session = selectionMetadataSession(for: scope) else { return warning }
            let result = session.execution?.result
            warning.addIssues(result)
            warning.add(session.message ?? selectionMetadataWriteProblem(session))
            if !session.isSaving && (session.message != nil || result?.isSuccessful == false) {
                warning.recovery = .selection(session.scope)
            }
            warning.addDraft(session.draft)
        } else if let photo = tab.editingTarget(in: mode).photo {
            return photoWarning(for: photo, in: tab)
        }
        return warning
    }

    private func photoWarning(for photo: PhotoCapture, in tab: ReviewTab) -> ReviewWarning {
        var warning = ReviewWarning()
        let marks = marksStore.entry(for: photo.id)
        let sidecar = sidecarWriteProblem(for: photo)
        warning.add(sidecar)
        warning.add(metadataWriteProblem(for: photo, in: tab))
        warning.conflict = marks.conflict
        // An embedding failure alone never offers to discard or reload a draft.
        if sidecar != nil || marks.error != nil { warning.recovery = .photo(photo) }
        var editorError = marks.error
        for (file, issue) in marks.failedWrites.sorted(by: { $0.key.path < $1.key.path }) where issue.message != sidecar {
            if editorError == issue.message { editorError = nil }
            let name = file.lastPathComponent
            let detail = issue.message.trimmingPrefix(name + ". ")
            let verification = issue.publicationUncertain ? "Update unconfirmed. " : ""
            warning.add("\(name) · \(verification)\(detail)")
        }
        warning.add(editorError)
        if draftStore.session(for: photo.id).invalidKeywordInput != nil { warning.addKeywordWarning() }
        if let paste = editorialPastes[photo.id] { warning.addDraft(paste.draft) }
        return warning
    }

    func focusedMetadataActivity(in window: ReviewWindow) -> String? {
        guard let tab = activeTab, !tab.isRemote, let photo = editingPhoto(in: window),
              !marksStore.entry(for: photo.id).isPending, !hasScheduledMetadataAutosave(for: photo),
              photoWarning(for: photo, in: tab).lines.isEmpty else { return nil }
        if editorialPastes[photo.id] != nil { return photo.filename + " · Pending metadata paste" }
        return inspectorDraft(for: photo)?.isDirty == true ? photo.filename + " · Unsaved metadata edits" : nil
    }
}
