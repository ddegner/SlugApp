import Foundation
import FrameReviewCore

/// Derived from this window's current target. A late save or a transient status
/// message cannot leave the previous photograph's warning on screen.
struct ReviewWarning {
    enum Recovery {
        case photo(PhotoCapture)
        case selection(SelectionMetadataSession)
        case server(ServerReview)
    }

    let text: String
    let issues: BatchTemplateResult?
    let recovery: Recovery?
    let conflict: MetadataConflictSnapshot?

    init?(_ messages: [String?], issues: BatchTemplateResult? = nil, recovery: Recovery? = nil,
          conflict: MetadataConflictSnapshot? = nil) {
        var lines = [String]()
        for case let message? in messages where !message.isEmpty && !lines.contains(message) {
            lines.append(message)
        }
        if let issues, !issues.isSuccessful {
            self.issues = issues
            let count = issues.outcomes.count { $0.status.needsAttention }
            let summary = issues.preparationError ?? (issues.stopped ? "Metadata edit stopped." :
                "\(count.formatted()) of \(issues.outcomes.count.formatted()) photos need attention.")
            if !lines.contains(summary) { lines.insert(summary, at: 0) }
        } else {
            self.issues = nil
        }
        guard !lines.isEmpty else { return nil }
        text = lines.joined(separator: "\n")
        self.recovery = recovery
        self.conflict = conflict
    }

    static func clears(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return "Will clear " + names.joined(separator: ", ")
    }

    static let keywordQuotes = "Check keyword quotes"
}

private extension EditorialMetadataDraft {
    func warning(includeClears: Bool = true) -> String? {
        if hasInvalidKeywords { return ReviewWarning.keywordQuotes }
        guard includeClears else { return nil }
        return ReviewWarning.clears(checkedEdits.compactMap { field, edit in
            edit == .clear ? field.title : nil
        }.sorted())
    }
}

extension Workspace {
    func reviewWarning(in window: ReviewWindow) -> ReviewWarning? {
        let notices = workspaceRecoveryNotices.map(\.title)
        let transient = reviewStatusMessage.isWarning ? reviewStatusMessage.text : nil
        let metadata = metadataWarning(in: window)
        guard transient != nil || tagSaveIssue != nil || !notices.isEmpty else { return metadata }
        return ReviewWarning([transient, metadata?.text, tagSaveIssue] + notices.map(Optional.some),
                             issues: metadata?.issues, recovery: metadata?.recovery, conflict: metadata?.conflict)
    }

    private func metadataWarning(in window: ReviewWindow) -> ReviewWarning? {
        let mode = reviewMode(for: window)
        if batchEditor.window == window {
            // Reuse the editor’s registered command. Validating a large selection twice per keystroke is expensive.
            let apply = reviewShortcutSurfaces.action(.saveMetadata, in: window, mode: mode)
                ?? batchEditor.applyAction(batchEditor.fields(in: self), to: BatchTemplateSelection(tab: activeTab, mode: mode), in: self)
            let clears = CaptionTemplateSummary(batchEditor.editing.draft.xmpPatch).clearedFields
            return ReviewWarning([batchEditor.status, apply.disabledReason, batchEditor.locationWarning, ReviewWarning.clears(clears)],
                                 issues: batchEditor.issues)
        }
        guard let tab = activeTab, tab.canReviewPhotos else { return nil }
        if let server = serverReview, server.tab === tab {
            let keys = tab.editingTargets(in: mode).map(\.id)
            let blocked = server.dirty && server.draftBlocked
            let other = server.hasOtherDraft(than: keys)
            let problem = keys.lazy.compactMap { server.fields[$0]?.problem }.first
            return ReviewWarning([
                server.message,
                blocked ? "The save target changed or could not be confirmed. Copy your edits before discarding this draft." : nil,
                server.unfinishedEdits.first.map { "Couldn’t confirm the edit to \($0.name)" },
                problem, server.writable ? nil : "Read-only",
                other ? "Finish the edit in the other selection." : nil,
                other ? nil : server.draft.warning(includeClears: keys.count > 1 || server.draft.isPaste)
            ], recovery: .server(server))
        }
        if let scope = selectionMetadataScope(in: mode) {
            guard let session = selectionMetadataSession(for: scope) else { return nil }
            let result = session.execution?.result
            let reload = !session.isSaving && (session.message != nil || result?.isSuccessful == false)
            let problem = session.message ?? selectionMetadataWriteProblem(session)
            return ReviewWarning([problem, session.draft.warning()], issues: result,
                                 recovery: reload ? .selection(session) : nil)
        }
        guard let photo = tab.editingTarget(in: mode).photo else { return nil }
        return photoWarning(photo, in: tab)
    }

    private func photoWarning(_ photo: PhotoCapture, in tab: ReviewTab) -> ReviewWarning? {
        let marks = marksStore.entry(for: photo.id)
        let sidecar = sidecarWriteProblem(for: photo)
        let problem = metadataWriteProblem(for: photo, in: tab)
        var messages: [String?] = [sidecar, problem]
        var editorError = marks.error
        // Only the writer knows which destinations succeeded. Preserve its per-file explanation.
        for (file, issue) in marks.failedWrites.sorted(by: { $0.key.path < $1.key.path }) where issue.message != sidecar {
            var detail = issue.message
            if editorError == detail { editorError = nil }
            let name = file.lastPathComponent
            let prefix = name + ". "
            if detail.hasPrefix(prefix) { detail.removeFirst(prefix.count) }
            let verification = issue.publicationUncertain ? "Update unconfirmed. " : ""
            messages.append("\(name) · \(verification)\(detail)")
        }
        messages.append(editorError)
        if draftStore.session(for: photo.id).invalidKeywordInput != nil {
            messages.append(ReviewWarning.keywordQuotes)
        }
        messages.append(editorialPastes[photo.id]?.draft.warning())
        // An embedding failure alone never offers to discard or reload a draft.
        let reload = sidecar != nil || marks.error != nil
        return ReviewWarning(messages, recovery: reload ? .photo(photo) : nil, conflict: marks.conflict)
    }

    func focusedMetadataActivity(in window: ReviewWindow) -> String? {
        guard let tab = activeTab, !tab.isRemote,
              let photo = tab.editingTarget(in: reviewMode(for: window)).photo,
              !marksStore.entry(for: photo.id).isPending, !hasScheduledMetadataAutosave(for: photo),
              photoWarning(photo, in: tab) == nil else { return nil }
        if editorialPastes[photo.id] != nil { return photo.filename + " · Pending metadata paste" }
        return inspectorDraft(for: photo)?.isDirty == true ? photo.filename + " · Unsaved metadata edits" : nil
    }
}
