import FrameReviewCore
import SwiftUI

/// A visit is transactional. Layout changes never edit a photograph or a template.
struct MetadataFieldsLayoutSheet: View {
    typealias Field = MetadataTemplateField
    typealias SectionID = MetadataTemplateSection

    let workspace: Workspace
    @State private var draft: MetadataLayoutDraft
    @State private var destination: SectionID?
    @State private var search = ""
    @State private var feedback = ""
    @State private var visit = UUID()
    @State private var droppingInLibrary = false
    @FocusState private var searching: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reviewPalette) private var palette

    init(workspace: Workspace, location: MetadataLocation) {
        self.workspace = workspace
        _draft = State(initialValue: MetadataLayoutDraft(location: location, layouts: workspace.metadataLayouts))
    }

    private var flat: Bool { draft.location == .creator }
    private var hidden: [Field] {
        Field.allCases.filter { draft.location.supports($0) && draft.current.section(for: $0) == nil }
    }
    private func name(_ section: SectionID) -> String {
        flat ? "Shown" : section == .assignment ? "Default" : "Extended"
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Label("Metadata Fields Layout", systemImage: "sidebar.right").font(.headline).labelStyle(.titleAndIcon)
                Spacer()
                copyMenu.labelStyle(.titleOnly)
                Button("Undo", systemImage: "arrow.uturn.backward") { draft.undo(); resetLibrary() }
                    .disabled(!draft.canUndo).keyboardShortcut("z")
                Button("Redo", systemImage: "arrow.uturn.forward") { draft.redo(); resetLibrary() }
                    .disabled(!draft.canRedo).keyboardShortcut("z", modifiers: [.command, .shift])
            }
            .labelStyle(.iconOnly)
            Picker("Layout for", selection: $draft.location) {
                ForEach(MetadataLocation.allCases) { location in
                    Text(location.title + (draft.changed.contains(location) ? " •" : "")).tag(location)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: draft.location) { resetLibrary() }
            HStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 4) {
                        group(.assignment)
                        if !flat { Divider(); group(.savedDefaults) }
                    }
                    .padding(8)
                }
                .id(draft.location)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.input)
                Divider()
                library.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipShape(.rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            HStack {
                Button("Restore Defaults") {
                    let initial = draft.location.initial
                    draft.update { $0 = initial }
                    resetLibrary()
                }
                Spacer()
                Text(feedback.isEmpty ? changes : feedback)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") {
                    workspace.saveMetadataLayouts(draft)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 670, idealWidth: 740, maxWidth: 1200, minHeight: 470, idealHeight: 645, maxHeight: 1000)
        .presentationSizing(.fitted.sticky())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("metadata-fields-layout")
    }

    private var changes: String {
        let tabs = draft.changed
        if tabs.count == 1, let first = tabs.first { return "\(first.title) edited" }
        return tabs.isEmpty ? "" : "\(tabs.count) layouts edited"
    }

    private var copyMenu: some View {
        Menu("Copy Layout From…") {
            ForEach(MetadataLocation.allCases.filter { $0 != draft.location }) { location in
                Button(location.title) { copy(draft.layouts[location] ?? location.initial, from: location.title) }
            }
            if let old = workspace.legacyTemplateLayout {
                Divider()
                Button("Previous Batch Template") { copy(old, from: "Previous Batch Template") }
            }
            let previous = workspace.templateLibrary.namedPresets.filter { $0.ingestLayout != nil }
            if !previous.isEmpty {
                Menu("Previous Template Layouts") {
                    ForEach(previous, id: \.id) { preset in
                        Button(preset.name) {
                            if let layout = preset.ingestLayout { copy(layout, from: preset.name) }
                        }
                    }
                }
            }
        }
        .fixedSize()
        .help("Copy the field order and visibility into \(draft.location.title)")
    }

    private func copy(_ source: MetadataTemplateLayout, from: String) {
        resetLibrary()
        let skipped = draft.copy(from: source)
        feedback = "Copied from \(from)" + (skipped == 0 ? "" : " · \(skipped) unavailable")
    }

    private func resetLibrary() {
        destination = nil
        search = ""
        feedback = ""
    }

    private func group(_ section: SectionID) -> some View {
        let fields = draft.current.fields(in: section)
        return VStack(spacing: 0) {
            HStack {
                Text(name(section)).fontWeight(.semibold)
                Text(fields.count.formatted()).foregroundStyle(.secondary)
                Rectangle().fill(.separator).frame(height: 1)
                Button("Add Field", systemImage: "plus") {
                    resetLibrary()
                    destination = section
                    searching = true
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Add Field to \(name(section))")
            }
            .font(.callout).padding(.horizontal, 6).frame(height: 30)
            .modifier(FieldDrop(visit: visit) { field, _ in place(field, in: section, before: fields.first) })
            ForEach(fields) { field in
                row(field, section: section)
                    .modifier(FieldDrop(visit: visit) { source, after in
                        guard source != field, let index = fields.firstIndex(of: field) else { return }
                        let before = after ? fields.dropFirst(index + 1).first : field
                        place(source, in: section, before: before)
                    })
            }
            if fields.isEmpty {
                Text("Drop a field here").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .modifier(FieldDrop(visit: visit) { field, _ in place(field, in: section) })
            }
        }
    }

    private func place(_ field: Field, in section: SectionID?, before: Field? = nil) {
        guard draft.location.supports(field) else { return }
        draft.update { $0.place(field, in: section, before: before) }
        feedback = ""
        if section != nil { search = "" }
    }

    private func title(_ field: Field) -> some View {
        HStack(spacing: 5) {
            Text(field.displayTitle)
            if draft.location == .batch && !field.isEditorial {
                Text("Templates").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ field: Field, section: SectionID) -> some View {
        HStack(spacing: 6) {
            HStack {
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                title(field)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Reorder \(field.displayTitle)")
            .accessibilityIdentifier("reorder-metadata-\(field.displayTitle)")
            .pointerStyle(.grabIdle)
            .draggable(FieldDrag(visit: visit, field: field)) { Text(field.displayTitle).padding(6) }
            Button("Hide \(field.displayTitle)", systemImage: "minus.circle") { place(field, in: nil) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Hide \(field.displayTitle)")
        }
        .padding(.horizontal, 6).frame(minHeight: 26)
        .contextMenu { moves(field, section: section) }
        .accessibilityActions { moves(field, section: section) }
    }

    @ViewBuilder private func moves(_ field: Field, section: SectionID) -> some View {
        let fields = draft.current.fields(in: section)
        if let index = fields.firstIndex(of: field) {
            Button("Move Up") { draft.update { $0.move(field, by: -1) }; feedback = "" }.disabled(index == 0)
            Button("Move Down") { draft.update { $0.move(field, by: 1) }; feedback = "" }.disabled(index + 1 == fields.count)
        }
        if !flat {
            let other: SectionID = section == .assignment ? .savedDefaults : .assignment
            Button("Move to \(name(other))") { place(field, in: other) }
        }
        Button("Hide Field") { place(field, in: nil) }
    }

    private var library: some View {
        let available = hidden
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(destination.map { "Add to \(name($0))" } ?? "Hidden Fields · \(available.count)").fontWeight(.semibold)
                Spacer()
                if destination != nil {
                    Button("Show Hidden Fields", systemImage: "xmark.circle", action: resetLibrary)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }.frame(height: 20)
            TextField("Search hidden fields", text: $search).textFieldStyle(.roundedBorder).focused($searching)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    MetadataFieldCatalogSections(fields: available, search: search) { field in
                        Group {
                            if let target = destination ?? (flat ? .assignment : nil) {
                                Button { place(field, in: target) } label: { libraryRow(field) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Add \(field.displayTitle) to \(name(target))")
                            } else {
                                Menu {
                                    Button("Add to Default") { place(field, in: .assignment) }
                                    Button("Add to Extended") { place(field, in: .savedDefaults) }
                                } label: { libraryRow(field) }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                            }
                        }
                        .draggable(FieldDrag(visit: visit, field: field)) { Text(field.displayTitle).padding(6) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(search)
        }
        .padding(12)
        .background(.quaternary.opacity(0.3))
        .overlay {
            if droppingInLibrary {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: FieldDrag.self) { items, _ in
            droppingInLibrary = false
            guard let item = items.first, item.visit == visit, draft.current.section(for: item.field) != nil else { return }
            resetLibrary()
            place(item.field, in: nil)
        }
        .onDropSessionUpdated { session in
            droppingInLibrary = session.phase == .entering || session.phase == .active
        }
    }

    private func libraryRow(_ field: Field) -> some View {
        HStack {
            title(field)
            Spacer(minLength: 4)
            Image(systemName: "plus").foregroundStyle(Color.accentColor)
        }
        .frame(minHeight: 24).contentShape(.rect)
    }
}

private struct FieldDrag: Codable, Transferable {
    let visit: UUID
    let field: MetadataTemplateField
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json).visibility(.ownProcess)
    }
}

private struct FieldDrop: ViewModifier {
    let visit: UUID
    let move: (MetadataTemplateField, Bool) -> Void
    @State private var below: Bool?

    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            .overlay(alignment: below == true ? .bottom : .top) {
                if below != nil { Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
            }
            .dropDestination(for: FieldDrag.self) { items, session in
                below = nil
                guard let item = items.first, item.visit == visit else { return }
                move(item.field, session.location.y > session.size.height / 2)
            }
            .onDropSessionUpdated { session in
                switch session.phase {
                case .entering, .active: below = session.location.y > session.size.height / 2
                default: below = nil
                }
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
