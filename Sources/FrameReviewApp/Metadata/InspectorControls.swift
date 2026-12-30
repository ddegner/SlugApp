import AppKit
import FrameReviewCore
import SwiftUI

enum SidebarTypography {
    static let item = Font.callout
    static let sectionHeading = item.weight(.semibold)
}

enum InspectorSpacing {
    static let inset: CGFloat = 8
    static let field: CGFloat = 3
}

/// Keep the header and actions fixed while the metadata fields scroll.
struct InspectorMetadataEditor<Header: View, Fields: View, Actions: View>: View {
    @ViewBuilder let header: () -> Header
    @ViewBuilder let fields: () -> Fields
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            header()
            ScrollView {
                VStack(alignment: .leading, spacing: 10, content: fields)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], InspectorSpacing.inset)
            }
            Divider()
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                actions()
            }
            .controlSize(.small)
            .padding(InspectorSpacing.inset)
        }
        .font(SidebarTypography.item)
    }
}

struct InspectorMetadataHeader<Actions: View>: View {
    var isPaste = false
    var canConfigure = true
    let configure: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 4) {
            if !isPaste {
                Text("Metadata").font(SidebarTypography.sectionHeading)
                Spacer()
            }
            actions()
            InspectorEditButton(title: "Choose fields for Metadata", action: configure)
                .disabled(!canConfigure)
                .focusable(false)
        }
        .padding(.horizontal, InspectorSpacing.inset)
        .padding(.vertical, 2)
    }
}

/// Use the same checkbox baseline and full column width for every checked field in Details.
struct InspectorCheckedField<Heading: View, Input: View>: View {
    let title: String
    @Binding var included: Bool
    let enabled: Bool
    let help: String
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let input: () -> Input

    var body: some View {
        VStack(alignment: .leading, spacing: InspectorSpacing.field) {
            HStack(spacing: 5) {
                Toggle(title, isOn: $included)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .focusable(true)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("include-metadata-\(title)")
                    .disabled(!enabled)
                    .help(help)
                heading()
            }
            .font(SidebarTypography.item)
            .frame(maxWidth: .infinity, alignment: .leading)
            input()
        }
    }
}

struct PaneIconButton: View {
    static let size: CGFloat = 30
    let title: String
    let symbol: String
    var help: String? = nil
    var isHighlighted = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(isHighlighted ? Color(nsColor: .alternateSelectedControlTextColor) : .secondary)
                .frame(width: Self.size, height: Self.size)
                .background {
                    if isHighlighted {
                        Circle().fill(Color(nsColor: .selectedContentBackgroundColor)).padding(3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(ReviewToolbarPressStyle())
        .controlSize(.small)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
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
            .focusable(false)
            .contextMenu { reorder.moveActions }
            .accessibilityActions { reorder.moveActions }
            .disabled(!allowsDisclosure)
            actions()
                .focusable(false)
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
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.22).strokeBorder(.white.opacity(0.65), lineWidth: 0.75)
                }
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
    let workspace: Workspace
    let current: String
    let choose: (ShortcutCommand) -> Void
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
        // Keep mark buttons in SwiftUI. Disabling a focused AppKit button while
        // the preview changes can reenter layout to find the next key view.
        .buttonStyle(.plain)
        .controlSize(.small)
        .accessibilityLabel("Color label")
        .accessibilityValue(LocalLabel.accessibilityDescription(for: current))
        .help("Choose a color label")
        .popover(isPresented: $isShowing, arrowEdge: .bottom) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 3), count: 4), spacing: 3) {
                ForEach(ShortcutCommand.colorCommands, id: \.self) { command in
                    let label = command.color ?? LocalLabel.none
                    let selected = label.matches(current)
                    Button {
                        isShowing = false
                        choose(command)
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
                    .help(workspace.shortcutHelp(command.title, for: command))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(7)
        }
    }
}

struct ReviewMarkTagButton: View {
    let workspace: Workspace
    let picked: Bool
    let toggle: () -> Void

    var body: some View {
        PaneIconButton(title: picked ? "Untag Photo" : "Tag Photo",
                       symbol: picked ? "tag.fill" : "tag",
                       help: workspace.shortcutHelp(picked ? "Untag" : "Tag", for: .toggleTag), action: toggle)
            .accessibilityValue(picked ? "Tagged" : "Untagged")
    }
}

struct ReviewMarkRatingButtons: View {
    let workspace: Workspace
    let rating: Int
    let choose: (ShortcutCommand) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { number in
                let filled = number <= rating
                Button {
                    choose(ShortcutCommand.ratingCommands[number])
                } label: {
                    Image(systemName: filled ? "star.fill" : "star")
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(number) star\(number == 1 ? "" : "s")")
                .accessibilityAddTraits(number == rating ? .isSelected : [])
                .help(number == rating
                      ? workspace.shortcutHelp("Remove this rating", for: .rate0)
                      : workspace.shortcutHelp("Set rating",
                                               for: ShortcutCommand.ratingCommands[number]))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Star rating")
        .accessibilityValue(rating == 0 ? "Unrated" : rating == -1 ? "Rejected" : "\(rating) stars")
    }
}

struct InspectorMetadataInput: View {
    let field: InspectorMetadataField
    @Binding var text: String
    let isFocused: Bool
    var isMixed = false
    var keywordHelp = "Separate keywords with commas. Put a keyword in double quotes to include a comma."
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        switch field {
        case .caption, .headline:
            InspectorLongText(field.title, text: $text, placeholder: isMixed ? "Multiple values" : nil, isFocused: isFocused)
                .accessibilityValue(isMixed ? "Multiple values" : text)
        case .keywords:
            input.help(keywordHelp)
        default:
            input
        }
    }

    private var input: some View {
        let wraps = field == .copyright || field == .keywords
        let prompt = isMixed ? "Multiple values" : (field == .keywords ? "Separate keywords with commas" : "")
        return TextField(field.title, text: $text, prompt: Text(prompt), axis: wraps ? .vertical : .horizontal)
            .foregroundStyle(palette.text(focused: isFocused))
            .lineLimit(wraps ? 2 : 1, reservesSpace: true)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .reviewInputOutline()
            .frame(maxWidth: .infinity, alignment: .leading)
            .metadataProofreading(field == .keywords ? .spelling : nil, text: text)
            .accessibilityLabel(field.title)
    }
}

struct InspectorIPTCInput: View {
    let field: IPTCField
    var focus: FocusState<IPTCEditTarget?>.Binding?
    var captureID: String?
    var dateSource: IPTCTemplateAction?
    let value: (IPTCField) -> IPTCValue?
    let edit: (IPTCField, IPTCValue) -> Void

    var body: some View {
        IPTCFieldsEditor(value: value, edit: edit, templateOperation: dateSource,
                         focus: focus, captureID: captureID, visibleField: field,
                         showsFieldTitle: false, reservesInputSpace: true, labelFont: SidebarTypography.item)
            .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0, skipsHeaderFocus: true))
    }
}

struct InspectorLongText: View {
    let title: String
    @Binding var text: String
    var placeholder: String?
    let isFocused: Bool
    @Environment(\.reviewPalette) private var palette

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
                    .foregroundStyle(palette.text(focused: isFocused))
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .metadataProofreading(.spellingAndGrammar, text: text, preservesUnderlines: true)
                    .padding(3)
                    .accessibilityLabel(title)
            }
            .font(SidebarTypography.item)
            .background(palette.input, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                let focused = isFocused && palette.active
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused ? Color(nsColor: .keyboardFocusIndicatorColor) : palette.edge,
                                  lineWidth: focused ? (palette.increased ? 3 : 2) : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct InspectorFieldChooser: View {
    @Binding var layout: InspectorLayout
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var availableHeight: CGFloat = 720

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Edit Photo Info").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            if !shown.isEmpty {
                Text("Shown Fields").font(.subheadline.weight(.semibold))
                List {
                    ForEach(shown) { field in
                        shownRow(field)
                            .listRowInsets(EdgeInsets(top: 1, leading: 5, bottom: 1, trailing: 5))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    .onMove { offsets, destination in
                        layout.moveFields(fromOffsets: offsets, toOffset: destination, in: .photoInfo)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 25)
                .frame(height: shownHeight)
                .accessibilityLabel("Shown Fields")
            }
            Divider()
            TextField("Find a field", text: $query, prompt: Text("Find a field"))
                .textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    availableGroup("Camera & File", fields: CaptureInfoField.allCases.map(InspectorField.capture))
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
    }

    private var shown: [InspectorField] { layout.photoInfoFields }

    private var shownHeight: CGFloat {
        let rowHeight: CGFloat = 27
        let rowsFitting = max(1, Int(availableHeight * 0.46 / rowHeight))
        return CGFloat(min(shown.count, rowsFitting)) * rowHeight
    }

    private func shownRow(_ field: InspectorField) -> some View {
        HStack {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .help("Drag to reorder \(field.title)")
                .accessibilityHidden(true)
            Text(field.title)
            Spacer()
            Group {
                Toggle("Summary", isOn: Binding(
                    get: { layout.summaryFields.contains(field) },
                    set: { layout.setPinned($0, field: field) }
                ))
                .toggleStyle(.checkbox)
                .disabled(!layout.canPin(field))
                .accessibilityLabel("Show \(field.title) when collapsed")
            }
            Button("Remove \(field.title)", systemImage: "minus.circle") {
                layout.setShown(false, field: field, section: .photoInfo)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .frame(height: 25)
        .contextMenu { moveActions(for: field) }
        .accessibilityActions { moveActions(for: field) }
    }

    @ViewBuilder
    private func moveActions(for field: InspectorField) -> some View {
        let order = shown
        if let index = order.firstIndex(of: field) {
            if index > 0 {
                Button("Move Up", systemImage: "chevron.up") {
                    layout.moveField(field, before: order[index - 1], in: .photoInfo)
                }
            }
            if index + 1 < order.count {
                Button("Move Down", systemImage: "chevron.down") {
                    let next = index + 2
                    layout.moveField(field, before: order.indices.contains(next) ? order[next] : nil, in: .photoInfo)
                }
            }
        }
    }

    @ViewBuilder
    private func availableGroup(_ title: String, fields: [InspectorField]) -> some View {
        let matches = fields.filter {
            query.isEmpty || $0.title.localizedStandardContains(query)
        }
        if !matches.isEmpty {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(matches) { field in
                    Toggle(field.title, isOn: Binding(
                        get: { shown.contains(field) },
                        set: { layout.setShown($0, field: field, section: .photoInfo) }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
        }
    }
}
