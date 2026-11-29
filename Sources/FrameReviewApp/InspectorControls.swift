import AppKit
import FrameReviewCore
import SwiftUI

enum SidebarTypography {
    static let item = Font.callout
    static let sectionHeading = item.weight(.semibold)
}

struct PaneIconButton: View {
    static let size: CGFloat = 30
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
        .buttonStyle(ReviewToolbarPressStyle())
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
    var status: String? = nil
    let choose: (LocalLabel) -> Void
    @State private var isShowing = false

    var body: some View {
        Button {
            isShowing.toggle()
        } label: {
            HStack(spacing: 4) {
                if let status {
                    Image(systemName: "circle.lefthalf.filled")
                        .help(status)
                } else {
                    InspectorSwatch(color: LocalLabel.swatchColor(for: current))
                }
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
        .accessibilityValue(status ?? (current.isEmpty ? "No color label" : current))
        .help("Choose a color label")
        .popover(isPresented: $isShowing, arrowEdge: .bottom) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 3), count: 4), spacing: 3) {
                ForEach(LocalLabel.allCases) { label in
                    let selected = status == nil && label.matches(current)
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
    var isSelection = false
    var isMixed = false
    let toggle: () -> Void

    var body: some View {
        let target = isSelection ? "Selection" : "Frame"
        PaneIconButton(title: picked ? "Untag \(target)" : "Tag \(target)",
                       symbol: picked ? "tag.fill" : "tag", action: toggle)
            .accessibilityValue(isMixed ? "Mixed tags" : (picked ? "Tagged" : "Untagged"))
    }
}

struct ReviewMarkRatingButtons: View {
    let workspace: Workspace
    let rating: Int
    var status: String? = nil
    var isSelection = false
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
                      : workspace.shortcutHelp(isSelection ? "Set the selected photos’ rating" : "Set the focused frame’s rating",
                                               for: ShortcutCommand.ratingCommands[number]))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Star rating")
        .accessibilityValue(status ?? (rating == 0 ? "Unrated" : rating == -1 ? "Rejected" : "\(rating) stars"))
    }
}

struct InspectorLongText: View {
    let title: String
    @Binding var text: String
    var placeholder: String?
    let isFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(_ title: String, text: Binding<String>, placeholder: String? = nil, isFocused: Bool) {
        self.title = title
        self._text = text
        self.placeholder = placeholder
        self.isFocused = isFocused
    }

    var body: some View {
        Text(text + " ")
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .accessibilityHidden(true)
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                if text.isEmpty, let placeholder {
                    Text(placeholder).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.top, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $text)
                    .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: isFocused))
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .metadataProofreading(.spellingAndGrammar, text: text, advancesOnTab: true)
                    .padding(3)
                    .accessibilityLabel(title)
            }
            .font(SidebarTypography.item)
            .background(ReviewTheme.background(ReviewTheme.inputBackground, in: colorScheme,
                                                light: Color(nsColor: .controlBackgroundColor)),
                        in: RoundedRectangle(cornerRadius: 6))
            .reviewInputOutline(light: .quaternary)
    }
}

struct InspectorFieldChooser: View {
    let section: InspectorSection
    @Binding var layout: InspectorLayout
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var drag = PaneDragController<InspectorField>()
    @State private var availableHeight: CGFloat = 720

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(section == .photoInfo ? "Edit Photo Info" : "Edit Metadata").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            if !shown.isEmpty {
                Text("Shown Fields").font(.subheadline.weight(.semibold))
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(shown) { field in shownRow(field) }
                    }
                }
                .frame(height: shownHeight)
            }
            Divider()
            TextField("Find a field", text: $query, prompt: Text("Find a field"))
                .textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    availableGroup("Caption & Credits", fields: InspectorMetadataField.allCases.map(InspectorField.metadata))
                    ForEach(IPTCFieldGroup.allCases, id: \.self) { group in
                        availableGroup(group.title, fields: IPTCField.fields(in: group).map(InspectorField.iptc))
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .padding(16)
        .frame(minWidth: 650, idealWidth: 920, maxWidth: 1_400,
               minHeight: 460, idealHeight: 720, maxHeight: 1_100)
        .presentationSizing(.fitted.sticky())
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { availableHeight = $0 }
        .onDisappear { drag.cancel() }
    }

    private var shown: [InspectorField] { layout.fields(in: section) }

    private var shownHeight: CGFloat {
        let rowHeight: CGFloat = 27
        let rowsFitting = max(1, Int(availableHeight * 0.46 / rowHeight))
        return CGFloat(min(shown.count, rowsFitting)) * rowHeight
    }

    private func shownRow(_ field: InspectorField) -> some View {
        let order = shown
        let reorder = PaneReordering(item: field, drag: drag, moveUp: order.first != field ? {
            if let index = order.firstIndex(of: field), index > 0 {
                layout.moveField(field, before: order[index - 1], in: section)
            }
        } : nil, moveDown: order.last != field ? {
            if let index = order.firstIndex(of: field) {
                let next = index + 2
                layout.moveField(field, before: order.indices.contains(next) ? order[next] : nil, in: section)
            }
        } : nil) { source, edge in
            guard let index = shown.firstIndex(of: field), source != field else { return }
            let insertion = edge == .top ? index : index + 1
            layout.moveField(source, before: shown.indices.contains(insertion) ? shown[insertion] : nil, in: section)
        }
        return HStack {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .overlay { reorder.surface(help: "Drag to reorder \(field.title)", onClick: {}) }
                .accessibilityHidden(true)
            Text(field.title)
            Spacer()
            if section == .photoInfo {
                Toggle("Summary", isOn: Binding(
                    get: { layout.summaryFields.contains(field) },
                    set: { layout.setPinned($0, field: field) }
                ))
                .toggleStyle(.checkbox)
                .disabled(!layout.canPin(field))
                .accessibilityLabel("Show \(field.title) when collapsed")
            }
            Button("Remove \(field.title)", systemImage: "minus.circle") {
                layout.setShown(false, field: field, section: section)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 5)
        .frame(height: 25)
        .modifier(reorder)
        .accessibilityActions { reorder.moveActions }
    }

    @ViewBuilder
    private func availableGroup(_ title: String, fields: [InspectorField]) -> some View {
        let matches = fields.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
        if !matches.isEmpty {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(matches) { field in
                    Toggle(field.title, isOn: Binding(
                        get: { shown.contains(field) },
                        set: { layout.setShown($0, field: field, section: section) }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
        }
    }
}
