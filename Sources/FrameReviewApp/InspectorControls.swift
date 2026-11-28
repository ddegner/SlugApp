import AppKit
import FrameReviewCore
import SwiftUI

enum SidebarTypography {
    static let item = Font.callout
    static let sectionHeading = item.weight(.semibold)
}

struct PaneIconButton: View {
    static let size: CGFloat = 24
    let title: String
    let symbol: String
    var help: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .accessibilityLabel(title)
        .help(help ?? title)
    }
}

struct InspectorEditButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        PaneIconButton(title: title, symbol: "pencil", action: action)
    }
}

struct PaneSectionHeader<Item: Hashable, Summary: View, Actions: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    var horizontalInset: CGFloat = 8
    var allowsDisclosure = true
    let reorder: PaneReordering<Item>
    @ViewBuilder let summary: () -> Summary
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 4) {
            DisclosureGroup(isExpanded: $isExpanded) {
                EmptyView()
            } label: {
                HStack(spacing: 6) {
                    Text(title)
                        .font(SidebarTypography.sectionHeading)
                        .layoutPriority(1)
                    Spacer(minLength: 2)
                    if !isExpanded {
                        summary().font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: PaneIconButton.size, alignment: .leading)
                .overlay {
                    reorder.surface(help: "Click to expand or collapse. Drag to reorder.") { isExpanded.toggle() }
                }
            }
            .disclosureGroupStyle(.automatic)
            .contextMenu { reorder.moveActions }
            .accessibilityActions { reorder.moveActions }
            .disabled(!allowsDisclosure)
            actions()
        }
        .padding(.horizontal, horizontalInset)
        .frame(minHeight: 29)
        .padding(.vertical, 2)
    }
}

struct InspectorSectionRow<Summary: View, Content: View>: View {
    let section: InspectorSection
    @Binding var isExpanded: Bool
    var configure: (() -> Void)?
    var allowsDisclosure = true
    let reorder: PaneReordering<InspectorSection>
    @ViewBuilder let summary: () -> Summary
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneSectionHeader(title: section.title, isExpanded: $isExpanded, allowsDisclosure: allowsDisclosure,
                              reorder: reorder, summary: summary) {
                if let configure {
                    InspectorEditButton(title: "Choose fields for \(section.title)", action: configure)
                }
            }

            if isExpanded {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 3)
                    .padding(.bottom, 8)
            }
            Divider()
        }
        .modifier(reorder)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-section-\(section.rawValue)")
    }

}

struct InspectorSwatch: View {
    let color: NSColor?
    var size: CGFloat = 12

    var body: some View {
        if let color {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(Color(nsColor: color))
                .frame(width: size, height: size)
        } else {
            Image(systemName: "nosign")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}

struct InspectorLabelPicker: View {
    let current: String
    let choose: (LocalLabel) -> Void
    @State private var isShowing = false

    var body: some View {
        Button {
            isShowing.toggle()
        } label: {
            HStack(spacing: 4) {
                InspectorSwatch(color: LocalLabel.swatchColor(for: current))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 28, minHeight: PaneIconButton.size)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .accessibilityLabel("Color label")
        .accessibilityValue(current.isEmpty ? "No color label" : current)
        .help("Choose a color label")
        .popover(isPresented: $isShowing, arrowEdge: .bottom) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 3), count: 4), spacing: 3) {
                ForEach(LocalLabel.allCases) { label in
                    let selected = label.matches(current)
                    Button {
                        isShowing = false
                        choose(label)
                    } label: {
                        InspectorSwatch(color: label.swatchColor, size: 15)
                            .frame(width: 26, height: 26)
                            .background(.background.opacity(0.01))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(selected ? Color.accentColor : Color.clear)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(label == .none ? "No color label" : label.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(7)
        }
    }
}

struct ReviewMarkTagButton: View {
    let picked: Bool
    let toggle: () -> Void

    var body: some View {
        PaneIconButton(title: picked ? "Untag Frame" : "Tag Frame", symbol: picked ? "tag.fill" : "tag",
                       help: picked ? "Untag the focused frame" : "Tag the focused frame", action: toggle)
    }
}

struct ReviewMarkRatingButtons: View {
    let workspace: Workspace
    let rating: Int
    let choose: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { number in
                let filled = number <= rating
                Button {
                    choose(number)
                } label: {
                    Image(systemName: filled ? "star.fill" : "star")
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(number) star\(number == 1 ? "" : "s")")
                .accessibilityAddTraits(number == rating ? .isSelected : [])
                .help(number == rating
                      ? workspace.shortcutHelp("Remove this rating", for: .rate0)
                      : workspace.shortcutHelp("Set the focused frame’s rating", for: ShortcutCommand.ratingCommands[number]))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Star rating")
    }
}

struct InspectorFieldChooser: View {
    private enum Category: String, CaseIterable {
        case camera = "Camera & File"
        case iptc = "IPTC"
    }

    let section: InspectorSection
    @Binding var layout: InspectorLayout
    @Environment(\.dismiss) private var dismiss
    @State private var category: Category
    @State private var query = ""

    init(section: InspectorSection, layout: Binding<InspectorLayout>) {
        self.section = section
        _layout = layout
        _category = State(initialValue: section == .photoInfo ? .camera : .iptc)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(section.title) Fields").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Picker("Field category", selection: $category) {
                ForEach(Category.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            TextField("Find a field", text: $query, prompt: Text("Find a field"))
                .textFieldStyle(.roundedBorder)
                .padding(12)

            HStack {
                Text("Field")
                Spacer()
                Text("Show").frame(width: 48)
                if section == .photoInfo { Text("Summary").frame(width: 65) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if category == .camera {
                        fieldGroup("Camera & File · Read Only", fields: CaptureInfoField.allCases.map(InspectorField.capture))
                    } else {
                        fieldGroup("Caption & Credits", fields: InspectorMetadataField.allCases.map(InspectorField.metadata))
                        ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
                            fieldGroup(group.title, fields: IPTCField.fields(in: group).map(InspectorField.iptc))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .defaultScrollAnchor(.top)
            .id(category)

            if section == .photoInfo {
                Divider()
                Text("Choose up to three fields to show when collapsed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .frame(width: 380, height: 470)
    }

    @ViewBuilder
    private func fieldGroup(_ title: String, fields: [InspectorField]) -> some View {
        let matches = fields.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
        if !matches.isEmpty {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            ForEach(matches) { field in
                HStack {
                    Text(field.title)
                    Spacer()
                    Toggle("Show \(field.title)", isOn: Binding(
                        get: { layout.fields(in: section).contains(field) },
                        set: { layout.setShown($0, field: field, section: section) }
                    ))
                    .frame(width: 48)
                    if section == .photoInfo {
                        Toggle("Show \(field.title) when collapsed", isOn: Binding(
                            get: { layout.summaryFields.contains(field) },
                            set: { layout.setPinned($0, field: field) }
                        ))
                        .disabled(!layout.canPin(field))
                        .frame(width: 65)
                    }
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.horizontal, 12)
                .frame(minHeight: 26)
            }
        }
    }
}
