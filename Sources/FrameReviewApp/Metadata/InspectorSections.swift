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

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value.field.title).foregroundStyle(.secondary)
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

/// Caption input cannot invalidate photo information whose displayed values did not change.
struct InspectorPhotoInfoSection: View, Equatable {
    let values: [InspectorReadoutValue]

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10, alignment: .topLeading),
                            GridItem(.flexible(), spacing: 10, alignment: .topLeading)],
                  alignment: .leading, spacing: 6) {
            ForEach(values) { InspectorReadout(value: $0).equatable() }
        }
        .padding(.horizontal, 8)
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
    let pending: Bool
    let reviewMarkWritePending: Bool
    let permitsEditing: () -> Bool

    private var canMark: Bool { permitsEditing() && workspace.permitsPreviewMark(in: surfaceMode, for: capture) }

    var body: some View {
        HStack(spacing: 6) {
            ReviewMarkTagButton(picked: picked) {
                guard canMark else { return }
                workspace.togglePick(surfaceMode: surfaceMode)
            }
            InspectorLabelPicker(current: label) {
                guard canMark else { return }
                workspace.setLabel($0, surfaceMode: surfaceMode)
            }
            .disabled(!writable || (pending && !reviewMarkWritePending))
            ReviewMarkRatingButtons(workspace: workspace, rating: rating) {
                guard canMark else { return }
                workspace.toggleRating($0, surfaceMode: surfaceMode)
            }
            .disabled(!writable || (pending && !reviewMarkWritePending))
        }
        .controlSize(.small).padding(.horizontal, 8)
    }
}
