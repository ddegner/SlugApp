import FrameReviewCore
import SwiftUI

struct MetadataFieldArrangementRow<Content: View>: View {
    let field: MetadataTemplateField
    let fields: [MetadataTemplateField]
    let remove: () -> Void
    let reorder: ([MetadataTemplateField]) -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(.rect)
                .pointerStyle(.grabIdle)
                .help("Drag to reorder \(field.title)")
                .accessibilityLabel("Reorder \(field.title)")
                .accessibilityAction(named: "Move Up") { move(by: -1) }
                .accessibilityAction(named: "Move Down") { move(by: 1) }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Remove \(field.title)", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Remove \(field.title)")
        }
    }

    private func move(by offset: Int) {
        guard let index = fields.firstIndex(of: field), fields.indices.contains(index + offset) else { return }
        var order = fields
        order.swapAt(index, index + offset)
        reorder(order)
    }
}

struct MetadataEditableFieldsGrid<Row: View>: View {
    let fields: [MetadataTemplateField]
    let isEditing: Bool
    var setsTabIndex = false
    var tabIndexOffset = 0
    var gridID: Int? = nil
    var fixedFields: Set<MetadataTemplateField> = []
    let remove: (MetadataTemplateField) -> Void
    let reorder: ([MetadataTemplateField]) -> Void
    let add: (MetadataTemplateField) -> Void
    @ViewBuilder let row: (MetadataTemplateField) -> Row

    var body: some View {
        let grid = MetadataFieldsGrid(fields, reorder: moveFields) { field in
            let index = fields.firstIndex(of: field).map { $0 + tabIndexOffset }
            editor(field)
                .environment(\.ingestMetadataTabIndex, setsTabIndex ? index : nil)
        }
        if let gridID {
            grid.id(gridID)
        } else {
            grid
        }
        if isEditing {
            MetadataAddFieldButton(available: MetadataTemplateField.allCases.filter {
                $0 != .iptc(.locationAttribution) && !fixedFields.contains($0) && !fields.contains($0)
            }, add: add)
        }
    }

    @ViewBuilder
    private func editor(_ field: MetadataTemplateField) -> some View {
        if isEditing && !fixedFields.contains(field) {
            MetadataFieldArrangementRow(field: field, fields: fields, remove: { remove(field) }, reorder: reorder) {
                row(field)
            }
        } else {
            row(field)
        }
    }

    private var moveFields: (([MetadataTemplateField], MetadataTemplateField?) -> Void)? {
        guard isEditing else { return nil }
        return { sources, target in
            guard fixedFields.isDisjoint(with: sources) else { return }
            var order = fields
            if order.moveSidebarItems(sources, before: target, by: \.self) { reorder(order) }
        }
    }
}

struct MetadataFieldEditButton: View {
    @Binding var isEditing: Bool
    let title: String
    var showsEditingTint = false
    var reportsEditingStatus = false

    var body: some View {
        Button(isEditing ? "Finish Editing Fields" : title, systemImage: "pencil") {
            isEditing.toggle()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help(isEditing ? "Finish Editing Fields" : title)
        .modifier(MetadataFieldEditButtonStyle(
            isEditing: isEditing,
            showsEditingTint: showsEditingTint,
            reportsEditingStatus: reportsEditingStatus
        ))
    }
}

private struct MetadataFieldEditButtonStyle: ViewModifier {
    let isEditing: Bool
    let showsEditingTint: Bool
    let reportsEditingStatus: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        let base = content
            .fixedSize(horizontal: showsEditingTint, vertical: showsEditingTint)
            .focusable(!showsEditingTint)
        if showsEditingTint {
            if reportsEditingStatus {
                base.foregroundStyle(isEditing ? Color.accentColor : .secondary)
                    .accessibilityValue(isEditing ? "Editing" : "Ready")
            } else {
                base.foregroundStyle(isEditing ? Color.accentColor : .secondary)
            }
        } else if reportsEditingStatus {
            base.accessibilityValue(isEditing ? "Editing" : "Ready")
        } else {
            base
        }
    }
}

struct MetadataFieldCatalogSections<Row: View>: View {
    let fields: [MetadataTemplateField]
    let search: String
    @ViewBuilder let row: (MetadataTemplateField) -> Row

    var body: some View {
        ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
            let grouped = fields.filter {
                $0.catalogGroup == group && (search.isEmpty || $0.searchText.localizedStandardContains(search))
            }
            if !grouped.isEmpty {
                Section(group.title) {
                    ForEach(grouped, content: row)
                }
            }
        }
    }
}

struct MetadataAddFieldButton: View {
    let available: [MetadataTemplateField]
    let add: (MetadataTemplateField) -> Void
    @State private var choosing = false
    @State private var search = ""

    var body: some View {
        Button("Add Field", systemImage: "plus") {
            search = ""
            choosing = true
        }
        .disabled(available.isEmpty)
        .popover(isPresented: $choosing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Search metadata fields", text: $search)
                    .textFieldStyle(.roundedBorder)
                List {
                    MetadataFieldCatalogSections(fields: available, search: search) { field in
                        Button(field.title) {
                            add(field)
                            choosing = false
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.inset)
            }
            .padding(12)
            .frame(width: 310, height: 320)
        }
    }
}
