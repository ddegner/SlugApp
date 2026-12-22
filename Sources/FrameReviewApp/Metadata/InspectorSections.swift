import FrameReviewCore
import SwiftUI

struct InspectorReadoutValue: Equatable, Identifiable {
    let field: InspectorField
    let text: String?
    var id: InspectorField { field }
    var display: String { text.flatMap { $0.isEmpty ? nil : $0 } ?? "—" }
}

struct InspectorReadout: View, Equatable {
    let value: InspectorReadoutValue
    var showsTitle = true

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if showsTitle { Text(value.field.title).foregroundStyle(.secondary) }
            Text(value.display)
                .lineLimit(value.field.needsFullWidth ? 2 : 1, reservesSpace: true)
                .help(value.display).textSelection(.enabled)
        }
        .font(SidebarTypography.item)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(value.field.title).accessibilityValue(value.display)
    }
}

struct InspectorMarksSection: View {
    let workspace: Workspace
    let capture: PhotoCapture
    let surfaceMode: ReviewMode?
    let picked: Bool
    let label: String
    let rating: Int
    let writable: Bool
    let permitsEditing: () -> Bool

    private func mark(_ command: ShortcutCommand) {
        guard permitsEditing(), canMarkDisplayedPhoto else { return }
        workspace.performMarkButton(command, in: surfaceMode ?? workspace.activeReviewMode)
    }

    var body: some View {
        HStack(spacing: 6) {
            ReviewMarkTagButton(workspace: workspace, picked: picked) { mark(.toggleTag) }
            InspectorLabelPicker(workspace: workspace, current: label, choose: mark)
            ReviewMarkRatingButtons(workspace: workspace, rating: rating, choose: mark)
        }
        .disabled(!writable || !canMarkDisplayedPhoto)
        .controlSize(.small).padding(.horizontal, 8)
    }

    private var canMarkDisplayedPhoto: Bool {
        guard let tab = workspace.activeTab else { return false }
        let mode = surfaceMode ?? workspace.activeReviewMode
        if tab.marksSelection(in: mode) { return tab.selection.contains(capture.id) }
        return tab.markingTargets(in: mode).first?.id == capture.id
    }
}
