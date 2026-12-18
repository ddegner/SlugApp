import Foundation
import FrameReviewCore

/// Read-only presentation for the focused photo. Absence of an issue does not prove a past save.
struct MetadataSavePresentation: Equatable {
    let metadataError: String?
    let sidecarWriteProblem: String?
    let warning: String?
    let keywordWarning: String?
    let activityMessage: String?

    @MainActor init(workspace: Workspace, capture: PhotoCapture, draft: MetadataDraft?) {
        let id = capture.id
        let marks = workspace.marksStore.entry(for: id)
        metadataError = marks.error
        sidecarWriteProblem = workspace.sidecarWriteProblem(for: capture)

        // Only the writer knows which destinations succeeded. Keep its explanation,
        // including cases where a companion was never attempted.
        var messages: [String] = []
        if let sidecarWriteProblem { messages.append(sidecarWriteProblem) }
        var editorError = metadataError
        let issues = workspace.metadataSaves.embeddingIssues[id]
        if let issues {
            for (file, issue) in issues.sorted(by: { $0.key.path < $1.key.path }) {
                var detail = issue.message
                // A queued mark failure can include the same file error plus a second sentence.
                if let error = editorError, error == detail || error.hasPrefix(detail + " ") {
                    detail = error
                    editorError = nil
                }
                let name = file.lastPathComponent
                let prefix = name + ". "
                if detail.hasPrefix(prefix) { detail.removeFirst(prefix.count) }
                let verification = issue.publicationUncertain ? "Update unverified. " : ""
                messages.append("\(name) · \(verification)\(detail)")
            }
        }
        if let editorError, editorError != sidecarWriteProblem { messages.append(editorError) }
        let dirty = draft?.isDirty == true
        if dirty, let error = workspace.draftCheckpointError { messages.append(error) }
        warning = messages.isEmpty ? nil : messages.joined(separator: "\n")

        let paste = workspace.editorialPastes[id]
        let invalidKeywords = draft?.invalidKeywordInput != nil || paste?.draft.hasInvalidKeywords == true
        keywordWarning = invalidKeywords ? "Check keyword quotes" : nil
        if let keywordWarning { messages.append(keywordWarning) }
        let detail: String? = if !messages.isEmpty {
            messages.joined(separator: "\n")
        } else if marks.isPending || workspace.hasScheduledMetadataAutosave(for: capture) {
            // The shared progress row owns all pending saves, even after navigation.
            nil
        } else if paste != nil {
            "Pending metadata paste"
        } else {
            dirty ? "Unsaved metadata edits" : nil
        }
        let prefix = issues?[capture.primary.url] == nil ? capture.filename + " · " : ""
        activityMessage = detail.map { prefix + $0 }
    }
}

extension Workspace {
    func focusedMetadataActivity(in window: ReviewWindow) -> String? {
        guard let capture = activeTab?.focused(in: reviewMode(for: window)) else { return nil }
        return MetadataSavePresentation(workspace: self, capture: capture, draft: inspectorDraft(for: capture)).activityMessage
    }
}
