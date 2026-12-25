import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct CaptionTemplatePreset: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var template: CaptionTemplate
    var ingestLayout: MetadataTemplateLayout? = nil
    var ingestReverseGeocodesGPS: Bool? = nil
}

/// The saved preset belongs to both editors. Removing it leaves the displayed
/// values alone and restores its identity only where it was still in use.
@MainActor
final class CaptionTemplateDeletion {
    let preset: CaptionTemplatePreset
    private let wasBatchOrigin: Bool
    private weak var ingest: IngestDraft?

    init(_ preset: CaptionTemplatePreset, in workspace: Workspace) {
        self.preset = preset
        wasBatchOrigin = workspace.batchEditor.origin == .named(preset.id)
        if let draft = workspace.ingestDraft, draft.ingestOptions.template == .named(preset.id) { ingest = draft }
    }

    var overhead: Int {
        MemoryLayout<CaptionTemplatePreset>.stride + ((try? JSONEncoder().encode(preset).count) ?? 0)
    }

    func apply(_ direction: ReviewHistoryDirection, in workspace: Workspace) throws {
        let library = workspace.templateLibrary
        let editor = workspace.batchEditor
        if direction == .undo {
            try library.restore(preset)
            if wasBatchOrigin, editor.origin == .detached(preset.name) { editor.origin = .named(preset.id) }
            if let ingest, workspace.canEditTransferDraft(ingest), ingest.ingestOptions.template == nil {
                ingest.ingestOptions.template = .named(preset.id)
            }
        } else {
            guard library.namedPresets.contains(preset) else { throw CaptionTemplateLibraryError.changed }
            try library.deleteNamedCaptionTemplate(preset.id)
            if editor.origin == .named(preset.id) { editor.origin = .detached(preset.name) }
            if let draft = workspace.ingestDraft, workspace.canEditTransferDraft(draft),
               draft.ingestOptions.template == .named(preset.id) { draft.ingestOptions.template = nil }
        }
        editor.status = nil
    }
}

enum CaptionTemplateLibraryError: LocalizedError, Equatable {
    case invalidName
    case duplicateName
    case emptyTemplate
    case missing
    case changed

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a template name without line breaks or control characters."
        case .duplicateName: "A saved template already has that name."
        case .emptyTemplate: "Add a metadata value or choose Clear before saving a named template."
        case .missing: "This saved caption template is unavailable. Choose another template."
        case .changed: "This template has changed. Its latest values were kept."
        }
    }
}
