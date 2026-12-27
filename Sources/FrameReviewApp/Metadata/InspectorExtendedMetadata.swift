import FrameReviewCore
import SwiftUI

/// All Details editors use the same main and extended grids, including their tab order.
struct InspectorMetadataFields<Content: View>: View {
    let layout: InspectorLayout
    @Binding var isExtendedExpanded: Bool
    var editorialOnly = false
    var checkedFields: Set<InspectorField> = []
    var isPaste = false
    let canReorder: Bool
    let move: ([InspectorField], InspectorField?, InspectorFieldCollection) -> Void
    @ViewBuilder let content: (InspectorField, InspectorFieldTitle) -> Content

    var body: some View {
        let main = layout.fields(in: .metadata, editorialOnly: editorialOnly)
        let extended = layout.extendedMetadataFields.filter { !editorialOnly || $0.isEditorialSnapshotField }
        let checked = extended.filter(checkedFields.contains)
        let visible = isExtendedExpanded ? extended : (isPaste ? checked : [])
        let hasExtra = isExtendedExpanded ? !extended.isEmpty : visible.count < extended.count
        MetadataFieldSections(expanded: $isExtendedExpanded, hasExtra: hasExtra,
                              checked: isPaste ? 0 : checked.count, inlineExtra: isPaste) {
            grid(main, in: .metadata)
        } extra: {
            if !visible.isEmpty { grid(visible, in: .extendedMetadata) }
        }
        .font(SidebarTypography.item)
        .environment(\.reviewMetadataFieldOrder, main + visible)
    }

    private func grid(_ fields: [InspectorField], in collection: InspectorFieldCollection) -> some View {
        InspectorFieldGrid(fields: fields, isEnabled: canReorder, move: { move($0, $1, collection) }, content: content)
    }
}

/// Both the review and transfer forms use this disclosure and mount only visible inputs.
struct MetadataFieldSections<Main: View, Extra: View>: View {
    @Binding var expanded: Bool
    let hasExtra: Bool
    let checked: Int
    var inlineExtra = false
    @ViewBuilder let main: () -> Main
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            main()
            // Move the disclosure around the paste grid, keeping its editors mounted.
            if hasExtra && (expanded || !inlineExtra) { disclosure }
            if inlineExtra { extra() }
            if hasExtra && !expanded && inlineExtra { disclosure }
        }
    }

    private var disclosure: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded && !inlineExtra { extra().padding(.top, 6) }
        } label: {
            HStack {
                ReviewSubsectionHeading("Extended Metadata").accessibilityIdentifier("extended-metadata")
                if !expanded && checked > 0 {
                    Text("\(checked) checked").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 8, skipsHeaderFocus: true))
    }
}

struct TemplateFieldSections<Row: View>: View {
    let workspace: Workspace
    let location: MetadataLocation
    var window: ReviewWindow = .contactSheet
    let layout: MetadataTemplateLayout
    let checked: Set<MetadataTemplateField>
    @ViewBuilder let row: (MetadataTemplateField) -> Row

    var body: some View {
        let expanded = Binding(get: { workspace.metadataExpanded(location, in: window) },
                               set: { workspace.expandMetadata($0, at: location, in: window) })
        MetadataFieldSections(expanded: expanded, hasExtra: !layout.savedDefaults.isEmpty,
                              checked: layout.savedDefaults.count(where: checked.contains)) {
            grid(layout.assignment, offset: 0)
        } extra: {
            grid(layout.savedDefaults, offset: layout.assignment.count)
        }
    }

    private func grid(_ fields: [MetadataTemplateField], offset: Int) -> some View {
        MetadataFieldsGrid(fields) { field in
            row(field)
                .environment(\.ingestMetadataTabIndex, fields.firstIndex(of: field).map { offset + $0 })
        }
    }
}
