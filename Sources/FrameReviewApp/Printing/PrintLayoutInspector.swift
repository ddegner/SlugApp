import AppKit
import FrameReviewCore
import SwiftUI

struct PrintLayoutInspector: View {
    let model: PrintLayoutModel
    private var options: PhotoPrintLayout.Options { model.settings.layout }
    private var unit: PrintLengthUnit { model.settings.units }
    private var isStrip: Bool { model.type == .strip }

    var body: some View {
        Form {
            Section {
                Picker("Format for", selection: Binding(get: { model.settings.printer?.id }, set: model.choosePrinter)) {
                    Text("Any Printer").tag(nil as String?)
                    ForEach(model.printers) { printer in Text(printer.name).tag(Optional(printer.id)) }
                    if model.printerMissing, let missing = model.settings.printer {
                        Text("\(missing.name) (Unavailable)").tag(Optional(missing.id))
                    }
                }
                .accessibilityIdentifier("Print Format")
                .commandOption(.printer)
                paperControls
            }
            Section {
                if isStrip {
                    Picker("Direction", selection: option(\.direction)) {
                        Text("Row").tag(PhotoPrintLayout.Direction.row)
                        Text("Column").tag(PhotoPrintLayout.Direction.column)
                    }
                    .pickerStyle(.segmented)
                } else if model.type == .contactSheet {
                    gridControls
                }
                Picker("Photo Orientation", selection: option(\.orientation)) {
                    ForEach(PhotoPrintLayout.Orientation.allCases, id: \.self) { orientation in
                        let title = orientation.title
                        Text(model.estimates[orientation].map { "\(title) · \(unit.lengthText($0))" } ?? title)
                            .tag(orientation)
                    }
                }
                .commandOption(.orientation)
                if !isStrip {
                    sizeControls
                    Picker("Framing", selection: option(\.framing)) {
                        Text("Fit").tag(PhotoPrintLayout.Framing.fit)
                        Text("Fill").tag(PhotoPrintLayout.Framing.fill)
                    }
                    .pickerStyle(.segmented)
                }
            }
            Section {
                PrintMeasurementField(title: model.type == .contactSheet ? "Margin" : "Border",
                                      value: option(\.border), unit: unit)
                if isStrip || model.type == .contactSheet {
                    if isStrip && options.cutApart {
                        LabeledContent("Gap", value: unit.lengthText(2 * max(options.border, model.roll?.sideMargin ?? 0)))
                    } else {
                        PrintMeasurementField(title: "Gap", value: option(\.gap), unit: unit)
                    }
                }
                if isStrip {
                    Toggle("Cut Apart", isOn: option(\.cutApart))
                        .help("Leaves a border on each photo when you cut through the center of the gap.")
                } else if model.type == .contactSheet {
                    Toggle("Filenames", isOn: option(\.showsFilenames))
                }
                Picker("Units", selection: setting(\.units)) {
                    Text("Millimeters").tag(PrintLengthUnit.millimeters)
                    Text("Inches").tag(PrintLengthUnit.inches)
                }
                .commandOption(.units)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background { ReviewSidebarBackground(edge: .leading) }
        .pickerStyle(.menu)
        .id(model.type)
    }

    @ViewBuilder private var paperControls: some View {
        if isStrip, let roll = model.printer?.roll {
            LabeledContent("Paper", value: roll.label)
                .commandOption(.paper)
        } else {
            Picker("Paper", selection: Binding(get: { model.roll?.id ?? model.paper.id }, set: model.choosePaper)) {
                ForEach(model.papers) { paper in Text(paper.name).tag(paper.id) }
                if !model.rolls.isEmpty { Divider() }
                ForEach(model.rolls) { roll in Text(roll.label).tag(roll.id) }
            }
            .accessibilityIdentifier("Print Paper")
            .commandOption(.paper)
        }
        if model.roll == nil {
            Picker("Paper Orientation", selection: setting(\.landscape)) {
                Text("Portrait").tag(false)
                Text("Landscape").tag(true)
            }
        }
    }

    private static let grids = [Grid(columns: 1, rows: 1), Grid(columns: 1, rows: 2), Grid(columns: 2, rows: 1),
                                Grid(columns: 2, rows: 2), Grid(columns: 2, rows: 3), Grid(columns: 3, rows: 2),
                                Grid(columns: 3, rows: 3), Grid(columns: 3, rows: 4), Grid(columns: 4, rows: 5)]

    private struct Grid: Hashable {
        let columns: Int
        let rows: Int
        var title: String { "\(columns) × \(rows)" }
    }

    private var grid: Grid { Grid(columns: options.columns, rows: options.rows) }
    @State private var editingGrid = false

    @ViewBuilder private var gridControls: some View {
        Picker("Columns × Rows", selection: Binding<Grid?>(
            get: { editingGrid || !Self.grids.contains(grid) ? nil : grid },
            set: { grid in
                editingGrid = grid == nil
                if let grid {
                    model.change {
                        $0.layout.columns = grid.columns
                        $0.layout.rows = grid.rows
                    }
                }
            }
        )) {
            ForEach(Self.grids, id: \.self) { grid in Text(grid.title).tag(Optional(grid)) }
            Text("Custom").tag(nil as Grid?)
        }
        .accessibilityIdentifier("Print Grid")
        if editingGrid || !Self.grids.contains(grid) {
            PrintMeasurementField(title: "Columns", count: option(\.columns))
            PrintMeasurementField(title: "Rows", count: option(\.rows))
        }
    }

    private static let exactSizes = [
        CGSize(width: 4 * 72, height: 6 * 72), CGSize(width: 5 * 72, height: 7 * 72),
        CGSize(width: 8 * 72, height: 10 * 72),
    ]
    private var sizeChoice: Int {
        guard let size = options.exactSize else { return 0 }
        if model.settings.usesCustomSize { return Self.exactSizes.count + 1 }
        return Self.exactSizes.firstIndex(of: size).map { $0 + 1 } ?? Self.exactSizes.count + 1
    }

    @ViewBuilder private var sizeControls: some View {
        Picker("Print Size", selection: Binding(get: { sizeChoice }, set: setSizeChoice)) {
            Text(model.type == .contactSheet ? "Fit to Cell" : "Fit to Paper").tag(0)
            ForEach(Self.exactSizes.indices, id: \.self) { i in
                Text(PrintLengthUnit.inches.dimension(Self.exactSizes[i])).tag(i + 1)
            }
            Text("Custom").tag(Self.exactSizes.count + 1)
        }
        if sizeChoice == Self.exactSizes.count + 1 {
            PrintMeasurementField(title: "Side 1", value: custom(\.width), unit: unit, minimum: 1)
            PrintMeasurementField(title: "Side 2", value: custom(\.height), unit: unit, minimum: 1)
        }
    }

    private func setSizeChoice(_ choice: Int) {
        model.change {
            $0.usesCustomSize = choice > Self.exactSizes.count
            if choice == 0 {
                $0.layout.exactSize = nil
            } else {
                $0.layout.exactSize = $0.usesCustomSize ? $0.customSize : Self.exactSizes[choice - 1]
            }
        }
    }

    private func custom(_ key: WritableKeyPath<CGSize, CGFloat>) -> Binding<CGFloat> {
        Binding(get: { model.settings.customSize[keyPath: key] }, set: { value in
            model.change {
                $0.customSize[keyPath: key] = value
                $0.layout.exactSize = $0.customSize
            }
        })
    }

    private func option<T>(_ key: WritableKeyPath<PhotoPrintLayout.Options, T>) -> Binding<T> {
        Binding(get: { options[keyPath: key] }, set: { value in
            model.change { $0.layout[keyPath: key] = value }
        })
    }

    private func setting<T>(_ key: WritableKeyPath<PrintPageSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: key] }, set: { value in model.change { $0[keyPath: key] = value } })
    }
}

private extension PhotoPrintLayout.Orientation {
    var title: String {
        switch self {
        case .upright: "As Shot"
        case .horizontal: "All Horizontal"
        case .vertical: "All Vertical"
        }
    }
}

private struct PrintMeasurementField: View {
    let title: String
    @Binding var value: CGFloat
    let unit: PrintLengthUnit?
    let range: ClosedRange<CGFloat>

    init(title: String, value: Binding<CGFloat>, unit: PrintLengthUnit, minimum: CGFloat = 0) {
        self.title = title
        _value = value
        self.unit = unit
        range = minimum...20_000
    }

    init(title: String, count: Binding<Int>) {
        self.title = title
        _value = Binding(get: { CGFloat(count.wrappedValue) }, set: { count.wrappedValue = Int($0) })
        unit = nil
        range = 1...10
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 5) {
                PrintValueEditor(title: title, text: formatted, edit: edit, step: step)
                    .id(unit)
                    .frame(width: unit == nil ? 39 : 61, height: 22)
                if let unit {
                    Text(unit.label)
                        .foregroundStyle(.secondary)
                        .font(.callout)
                        .frame(width: 23, alignment: .leading)
                }
                Stepper(title, onIncrement: { step(1) }, onDecrement: { step(-1) })
                    .labelsHidden()
            }
        }
    }

    private var formatted: String { unit?.text(value) ?? String(Int(value)) }

    private func edit(_ text: String) -> Bool {
        let next = unit.map { $0.parse(text) } ?? Int(text).map { CGFloat($0) }
        guard let next, range.contains(next) else { return false }
        value = next
        return true
    }

    private func step(_ direction: Int) {
        value = min(range.upperBound, max(range.lowerBound, value + CGFloat(direction) * (unit?.step ?? 1)))
    }
}

/// Use the field editor's move commands so arrows work while the caret is inside the number.
private struct PrintValueEditor: NSViewRepresentable {
    let title: String
    let text: String
    let edit: (String) -> Bool
    let step: (Int) -> Void
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.setAccessibilityLabel(title)
        field.setAccessibilityIdentifier("Print \(title)")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        let externalChange = coordinator.parent.text != text
        coordinator.parent = self
        field.isEnabled = enabled
        if field.currentEditor() == nil || externalChange && !coordinator.keepsDraft {
            field.stringValue = text
            field.textColor = .labelColor
            if let editor = field.currentEditor() as? NSTextView, editor.string != text {
                editor.string = text
                editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
            }
        }
        if externalChange { coordinator.keepsDraft = false }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PrintValueEditor
        var keepsDraft = false

        init(_ parent: PrintValueEditor) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            keepsDraft = true
            field.textColor = parent.edit(field.stringValue) ? .labelColor : .systemOrange
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            keepsDraft = false
            guard let field = notification.object as? NSTextField else { return }
            field.stringValue = parent.text
            field.textColor = .labelColor
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.moveUp(_:)) || commandSelector == #selector(NSResponder.moveDown(_:)),
                  !textView.hasMarkedText() else { return false }
            keepsDraft = false
            parent.step(commandSelector == #selector(NSResponder.moveUp(_:)) ? 1 : -1)
            return true
        }
    }
}
