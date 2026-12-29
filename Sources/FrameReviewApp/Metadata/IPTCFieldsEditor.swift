import FrameReviewCore
import SwiftUI

struct IPTCEditTarget: Hashable {
    let field: IPTCField
    var row: Int? = nil
    var member: IPTCRecordField? = nil
}

struct IPTCEditableRows<Entry> {
    private(set) var placeholder: Entry?

    mutating func addPlaceholder(_ entry: Entry) {
        if placeholder == nil { placeholder = entry }
    }

    func entry(at index: Int, in entries: [Entry]) -> Entry? {
        if entries.indices.contains(index) { return entries[index] }
        return index == entries.count ? placeholder : nil
    }

    fileprivate mutating func replace(
        _ entry: Entry, at index: Int, in entries: [Entry], populatedEntry: (Entry) -> Entry?
    ) -> [Entry]? {
        if entries.indices.contains(index) {
            var updated = entries
            updated[index] = entry
            return updated
        }
        guard index == entries.count, placeholder != nil else { return nil }
        guard let populated = populatedEntry(entry) else {
            placeholder = entry
            return nil
        }
        placeholder = nil
        return entries + [populated]
    }

    mutating func remove(at index: Int, from entries: [Entry]) -> [Entry]? {
        guard entries.indices.contains(index) else {
            if index == entries.count { placeholder = nil }
            return nil
        }
        var updated = entries
        updated.remove(at: index)
        return updated
    }
}

extension IPTCEditableRows where Entry == String {
    mutating func editEntry(_ text: String, at index: Int, in entries: [String]) -> [String]? {
        replace(text, at: index, in: entries) {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
    }
}

extension IPTCEditableRows where Entry == IPTCRecord {
    mutating func editMember(
        _ member: IPTCRecordField, to value: IPTCValue, in entries: [IPTCRecord], at index: Int
    ) -> [IPTCRecord]? {
        guard var row = entry(at: index, in: entries) else { return nil }
        row.fields[member] = value == member.kind.emptyValue ? nil : value
        return replace(row, at: index, in: entries) { candidate in
            let populated = candidate.fields.compactMapValues { value -> IPTCValue? in
                switch value {
                case .text(let text):
                    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
                case .list(let entries):
                    let items = entries.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return items.isEmpty ? nil : .list(items)
                case .records:
                    return nil
                }
            }
            return populated.isEmpty ? nil : IPTCRecord(fields: populated)
        }
    }
}

private struct PhotoMechanicMarkChoice {
    let value: String
    let label: String

    static let colorClasses = [Self(value: "0", label: "Unclassified")]
        + (1...8).map { Self(value: String($0), label: "Class \($0)") }
    static let tags = [
        Self(value: "False", label: "Untagged"),
        Self(value: "True", label: "Tagged")
    ]
}

private struct IPTCControlledValueEditor: View {
    private enum Selection: Hashable {
        case value(String)
        case custom
    }

    let title: String
    let target: IPTCEditTarget
    let values: [IPTCControlledValue]
    @Binding var uri: String
    let focus: FocusState<IPTCEditTarget?>.Binding?
    let captureID: String?
    @State private var showsCustomEditor = false
    @State private var customURI = ""
    @FocusState private var pickerFocus: IPTCEditTarget?
    @FocusState private var customFieldFocused: Bool

    var body: some View {
        let extra: [(Selection, String)] = !uri.isEmpty && !values.contains(where: { $0.uri == uri })
            ? [(.value(uri), uri)] : []
        let choices: [(Selection, String)] = [(.value(""), "Unset")]
            + values.map { (.value($0.uri), $0.label) } + extra + [(.custom, "Custom URI…")]
        IngestMetadataPicker(title: title, selection: selection, choices: choices, separatesLastChoice: true)
        .labelsHidden()
        .help(uri.isEmpty ? title : uri)
        .focusable()
        .focused(focus ?? $pickerFocus, equals: target)
        .modifier(IPTCChoiceFocus(target: target, captureID: captureID, focus: focus))
        .popover(isPresented: $showsCustomEditor, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                TextField("Custom URI", text: $customURI, prompt: Text("Absolute URI"))
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
                    .focused($customFieldFocused)
                    .onSubmit { applyCustomURI() }
                HStack {
                    Spacer()
                    Button("Cancel") { showsCustomEditor = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Use URI", action: applyCustomURI)
                        .disabled(!canUseCustomURI)
                }
            }
            .padding(12)
            .frame(width: 330)
            .defaultFocus($customFieldFocused, true)
        }
    }

    private var selection: Binding<Selection> {
        Binding(get: { .value(uri) }, set: { selection in
            switch selection {
            case .value(let chosenURI):
                (focus ?? $pickerFocus).wrappedValue = target
                uri = chosenURI
            case .custom:
                customURI = uri
                showsCustomEditor = true
            }
        })
    }

    private var canUseCustomURI: Bool {
        URL(string: customURI, encodingInvalidCharacters: false)?.scheme != nil
    }

    private func applyCustomURI() {
        guard canUseCustomURI else { return }
        uri = customURI
        showsCustomEditor = false
        (focus ?? $pickerFocus).wrappedValue = target
    }
}

/// Choice controls participate in the same displayed-field order as text and record members.
private struct IPTCChoiceFocus: ViewModifier {
    let target: IPTCEditTarget
    let captureID: String?
    let focus: FocusState<IPTCEditTarget?>.Binding?

    @ViewBuilder func body(content: Content) -> some View {
        if let focus {
            content
                .focused(focus, equals: target)
                .reviewMetadataFocus(.iptc(target), scope: captureID, isFocused: focus.wrappedValue == target) {
                    focus.wrappedValue = target
                }
        } else {
            content
        }
    }
}

struct IPTCFieldsEditor: View {
    @Environment(\.isSidebarTemplate) private var isSidebarTemplate
    var value: (IPTCField) -> IPTCValue?
    var edit: (IPTCField, IPTCValue) -> Void
    var templateOperation: IPTCTemplateAction? = nil
    var focus: FocusState<IPTCEditTarget?>.Binding? = nil
    var captureID: String? = nil
    let visibleField: IPTCField
    var showsFieldTitle = true
    var reservesInputSpace = false
    var labelFont = Font.caption.weight(.semibold)
    /// Grey text shown in an empty text field, such as the value that applies when it stays empty.
    var placeholder: String? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var recordRows = IPTCEditableRows<IPTCRecord>()

    var body: some View {
        fieldEditor(visibleField, title: InspectorField.iptc(visibleField).title)
            .onChange(of: captureID) { _, _ in recordRows = IPTCEditableRows() }
    }

    private func fieldEditor(_ field: IPTCField, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsFieldTitle {
                Text(title).font(labelFont)
            }
            if templateOperation == .captureTime {
                Text("Photos without a capture time keep their Date Created.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if templateOperation == .fixedDay {
                fixedDayInput(field)
            } else if templateOperation == .today {
                Text("Uses today’s local date and keeps each photo’s available time of day.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                switch field.kind {
                case .orderedRecords, .unorderedRecords:
                    if reservesInputSpace {
                        ScrollView { recordEditor(field) }
                            .scrollBounceBehavior(.basedOnSize)
                            .defaultScrollAnchor(.top)
                            .frame(height: 100)
                    } else {
                        recordEditor(field)
                    }
                case .unorderedList where field == .personsShown && templateOperation != nil:
                    IPTCListRows(entryName: "Person", values: Binding(get: {
                        if case .list(let entries) = value(field) { return entries }
                        return []
                    }, set: { edit(field, .list($0)) }), showsEmptyEntry: true)
                default:
                    input(title, kind: field.kind, target: IPTCEditTarget(field: field),
                          get: { value(field) }, set: { edit(field, $0) })
                }
            }
        }
    }

    private func fixedDayInput(_ field: IPTCField) -> some View {
        let day = Binding(get: {
            if case .text(let value) = value(field) { return value }
            return ""
        }, set: { edit(field, .text($0)) })
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Fixed Date", text: day, prompt: Text("YYYY-MM-DD"))
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .ingestMetadataTabStop()
            if XMPDateCreatedSource.isValidFixedDay(day.wrappedValue) {
                Text("Keeps each photo’s time of day.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } else if !isSidebarTemplate && !day.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(CaptionTemplate.ValidationError.invalidFixedDay.localizedDescription)
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
        }
    }

    private func records(_ field: IPTCField) -> [IPTCRecord] {
        if case .records(let entries) = value(field) { return entries }
        return []
    }

    private func recordEditor(_ field: IPTCField) -> some View {
        let count = records(field).count + (recordRows.placeholder == nil ? 0 : 1)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(0..<count, id: \.self) { index in
                IPTCDisclosureGroup("Entry \(index + 1)") {
                    ForEach(field.recordFields, id: \.self) { member in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(member.title)
                                .font(labelFont)
                            input(member.title, kind: member.kind, target: IPTCEditTarget(field: field, row: index, member: member), get: {
                                recordRows.entry(at: index, in: records(field))?.fields[member]
                            }, set: { replacement in
                                let entries = records(field)
                                if let updated = recordRows.editMember(
                                    member, to: replacement, in: entries, at: index
                                ) {
                                    edit(field, .records(updated))
                                }
                            })
                        }
                    }
                    Button("Remove Entry", role: .destructive) {
                        let entries = records(field)
                        if let updated = recordRows.remove(at: index, from: entries) {
                            edit(field, .records(updated))
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button("Add Entry", systemImage: "plus") {
                recordRows.addPlaceholder(IPTCRecord())
            }
            .buttonStyle(.borderless)
            .disabled(recordRows.placeholder != nil || count >= (field.maximumRecordCount ?? Int.max))
            .accessibilityLabel("Add entry to \(field.title)")
        }
    }

    @ViewBuilder
    private func input(
        _ title: String, kind: IPTCFieldKind, target: IPTCEditTarget,
        get: @escaping () -> IPTCValue?, set: @escaping (IPTCValue) -> Void
    ) -> some View {
        let position = [1, target.row ?? 0, target.member.flatMap { target.field.recordFields.firstIndex(of: $0) } ?? 0]
        let isList = kind == .orderedList || kind == .unorderedList
        let lines = isList || kind == .multilineText
            || (kind == .localizedText && (showsFieldTitle || ![.objectTitle, .event].contains(target.field)))
        let text = Binding<String>(get: {
            switch get() {
            case .text(let text): text
            case .list(let entries): entries.joined(separator: "\n")
            default: ""
            }
        }, set: {
            set(isList ? .list($0.isEmpty ? [] : $0.components(separatedBy: "\n")) : .text($0))
        })
        if target.field == .photoMechanicTag {
            IngestMetadataPicker(title: title, selection: text,
                                 choices: markChoices(PhotoMechanicMarkChoice.tags, selected: text.wrappedValue),
                                 position: position)
            .labelsHidden()
            .modifier(IPTCChoiceFocus(target: target, captureID: captureID, focus: focus))
        } else if target.field == .photoMechanicColorClass {
            IngestMetadataPicker(title: title, selection: text,
                                 choices: markChoices(PhotoMechanicMarkChoice.colorClasses, selected: text.wrappedValue),
                                 position: position)
            .labelsHidden()
            .modifier(IPTCChoiceFocus(target: target, captureID: captureID, focus: focus))
        } else if target.member == nil, !target.field.controlledValues.isEmpty {
            IPTCControlledValueEditor(title: title, target: target, values: target.field.controlledValues,
                                      uri: text, focus: focus, captureID: captureID)
                .id(captureID)
        } else {
            let prompt: Text? = switch (isList, target.field) {
            case _ where placeholder != nil: Text(verbatim: placeholder ?? "")
            case (true, _): Text("One entry per line")
            case (_, .captionWriter): Text("Separate names with semicolons")
            default: Text("")
            }
            let input = TextField(title, text: text, prompt: prompt, axis: lines ? .vertical : .horizontal)
            let editor = Group {
                if reservesInputSpace {
                    input.lineLimit(lines ? 2 : 1, reservesSpace: true)
                } else {
                    input.lineLimit(lines ? 2...5 : 1...1)
                }
            }
                .textFieldStyle(.roundedBorder)
                .focusEffectDisabled()
                .reviewInputOutline()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(title)
                .ingestMetadataTabStop(position)
            if let focus {
                editor
                    .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: focus.wrappedValue == target))
                    .focused(focus, equals: target)
                    .reviewMetadataFocus(.iptc(target), scope: captureID, isFocused: focus.wrappedValue == target) {
                        focus.wrappedValue = target
                    }
            } else {
                editor
            }
        }
    }

    private func markChoices(_ choices: [PhotoMechanicMarkChoice], selected: String) -> [(String, String)] {
        let entries = [("", "Empty")] + choices.map { ($0.value, $0.label) }
        return entries.contains(where: { $0.0 == selected }) ? entries : entries + [(selected, selected)]
    }
}

struct IPTCListRows: View {
    let entryName: String
    var prompt: String? = nil
    @Binding var values: [String]
    var showsEmptyEntry = false
    @State private var rows = IPTCEditableRows<String>()
    @FocusState private var focusedRow: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            let count = values.count + (displayedRows.placeholder == nil ? 0 : 1)
            ForEach(0..<count, id: \.self) { index in
                HStack(alignment: .firstTextBaseline) {
                    TextField("\(entryName) \(index + 1)", text: entry(at: index),
                              prompt: Text(prompt ?? ""), axis: .vertical)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .focusEffectDisabled()
                        .reviewInputOutline()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focused($focusedRow, equals: index)
                        .help(prompt ?? entryName)
                        .ingestMetadataTabStop([1, index])
                    if !showsEmptyEntry || !values.isEmpty {
                        Button {
                            remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(entryName) \(index + 1)")
                    }
                }
            }
            if !showsEmptyEntry || !values.isEmpty {
                Button("Add \(entryName)", systemImage: "plus") {
                    rows.addPlaceholder("")
                    focusedRow = values.count
                }
                .buttonStyle(.borderless)
                .disabled(rows.placeholder != nil)
            }
        }
    }

    private var displayedRows: IPTCEditableRows<String> {
        var displayed = rows
        if showsEmptyEntry, values.isEmpty { displayed.addPlaceholder("") }
        return displayed
    }

    private func entry(at index: Int) -> Binding<String> {
        Binding(get: {
            displayedRows.entry(at: index, in: values) ?? ""
        }, set: { value in
            var edited = displayedRows
            let updated = edited.editEntry(value, at: index, in: values)
            rows = edited
            if let updated { values = updated }
        })
    }

    private func remove(at index: Int) {
        if focusedRow.map({ $0 >= index }) == true { focusedRow = nil }
        if let updated = rows.remove(at: index, from: values) { values = updated }
    }
}

struct CaptionTemplateSummary {
    let reviewMarkValues: [String]
    let clearedTemplateFields: [MetadataTemplateField]
    let dateCreatedSource: XMPDateCreatedSource?
    let hasTemplateVariables: Bool

    var clearedFields: [String] { clearedTemplateFields.map(\.title) }

    init(_ patch: XMPPatch) {
        var values: [String] = []
        var clears: [MetadataTemplateField] = []
        let commonFields: [(CaptionTemplateField, XMPChange<String>)] = [
            (.caption, patch.caption), (.headline, patch.headline), (.creator, patch.creator),
            (.credit, patch.credit), (.copyright, patch.copyright)
        ]
        for (field, change) in commonFields where Self.clearsText(change) {
            clears.append(.common(field))
        }
        if patch.keywords == .clear || patch.keywords == .replace([]) { clears.append(.common(.keywords)) }

        switch patch.rating {
        case .set(let rating):
            let value = rating == 0 ? "Unrated" : "\(rating) \(rating == 1 ? "star" : "stars")"
            values.append("rating to \(value)")
        case .clear:
            clears.append(.rating)
        case .unchanged:
            break
        }
        for (field, name, choices) in [
            (IPTCField.photoMechanicColorClass, "color class", PhotoMechanicMarkChoice.colorClasses),
            (.photoMechanicTag, "tag", PhotoMechanicMarkChoice.tags)
        ] {
            guard let change = patch.iptc[field], change != .unchanged else { continue }
            if case .set(.text(let value)) = change, !value.isEmpty {
                let label = choices.first(where: { $0.value == value })?.label ?? Self.shortValue(value)
                values.append("\(name) to \(label)")
            }
        }
        if Self.clearsText(patch.label) { clears.append(.xmpLabel) }
        else if case .set(let label) = patch.label { values.append("XMP Label to \(Self.shortValue(label))") }

        let iptc = patch.iptc
        for field in IPTCField.allCases {
            if let change = iptc[field], Self.clearsIPTC(change) { clears.append(.iptc(field)) }
        }
        reviewMarkValues = values
        clearedTemplateFields = clears
        dateCreatedSource = patch.dateCreatedSource
        hasTemplateVariables = patch.hasTemplateVariables
    }

    var confirmationDetails: [String] {
        var details: [String] = []
        if !reviewMarkValues.isEmpty {
            details.append("Set " + reviewMarkValues.joined(separator: ", ") + ".")
        }
        switch dateCreatedSource {
        case .captureTime:
            details.append("Set Date Created from each photo’s capture time. Photos without a capture time keep their Date Created.")
        case .fixedDay(let day):
            details.append("Set the Date Created day to \(day) and keep each photo’s available time of day.")
        case .today:
            details.append("Use today’s local date for Date Created and keep each photo’s available time of day.")
        case nil:
            break
        }
        if hasTemplateVariables {
            details.append("Expand template variables separately for each photo.")
        }
        let clears = clearedFields
        if !clears.isEmpty {
            let shown = clears.prefix(5)
            let remaining = clears.count - shown.count
            var names = shown.joined(separator: ", ")
            if remaining > 0 { names += " and \(remaining) more" }
            details.append("Clear " + names + ".")
        }
        return details
    }

    private static func clearsText(_ change: XMPChange<String>) -> Bool {
        change == .clear || change == .set("")
    }

    private static func clearsIPTC(_ change: XMPChange<IPTCValue>) -> Bool {
        switch change {
        case .clear: true
        case .set(.text(let text)): text.isEmpty
        case .set(.list(let entries)): entries.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case .set(.records(let entries)): entries.allSatisfy { $0.fields.isEmpty }
        case .unchanged: false
        }
    }

    private static func shortValue(_ value: String) -> String {
        let oneLine = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        let prefix = oneLine.prefix(40)
        return prefix.count == oneLine.count ? String(prefix) : String(prefix) + "…"
    }
}

private struct IPTCDisclosureGroup<Content: View>: View {
    let title: String
    let content: () -> Content
    @State private var expanded = false

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        DisclosureGroup(title, isExpanded: $expanded) {
            if expanded { content() }
        }
    }
}
