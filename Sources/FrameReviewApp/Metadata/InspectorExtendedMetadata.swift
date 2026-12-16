import SwiftUI

/// All Details editors use the same main and extended grids, including their tab order.
struct InspectorMetadataFields<Content: View>: View {
    let layout: InspectorLayout
    @Binding var isExtendedExpanded: Bool
    var editorialOnly = false
    var checkedFields: Set<InspectorField> = []
    let canReorder: Bool
    let move: ([InspectorField], InspectorField?, InspectorFieldCollection) -> Void
    @ViewBuilder let content: (InspectorField, InspectorFieldTitle) -> Content

    var body: some View {
        let main = layout.fields(in: .metadata, editorialOnly: editorialOnly)
        let extended = layout.extendedMetadataFields.filter { !editorialOnly || $0.isEditorialSnapshotField }
        let checked = extended.count { checkedFields.contains($0) }
        VStack(alignment: .leading, spacing: 12) {
            grid(main, in: .metadata)
            if !extended.isEmpty {
                DisclosureGroup(isExpanded: $isExtendedExpanded) {
                    if isExtendedExpanded {
                        grid(extended, in: .extendedMetadata).padding(.top, 6)
                    }
                } label: {
                    HStack {
                        ReviewSubsectionHeading("Extended Metadata")
                            .accessibilityIdentifier("extended-metadata")
                        if !isExtendedExpanded && checked > 0 {
                            Text("\(checked) checked").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 8, skipsHeaderFocus: true))
            }
        }
        .font(SidebarTypography.item)
        .environment(\.reviewMetadataFieldOrder, isExtendedExpanded ? main + extended : main)
    }

    private func grid(_ fields: [InspectorField], in collection: InspectorFieldCollection) -> some View {
        InspectorFieldGrid(fields: fields, isEnabled: canReorder, move: { move($0, $1, collection) }, content: content)
    }
}
