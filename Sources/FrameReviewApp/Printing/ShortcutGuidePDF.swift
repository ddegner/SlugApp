import AppKit
import CoreGraphics
import CoreText

/// A snapshot of the keys and the four export slots at the time the command runs.
struct ShortcutGuidePDF: Sendable {
    private let preset: ShortcutPreset
    private let destinationNames: [String]

    init(preset: ShortcutPreset, destinations: ExportDestinations) {
        self.preset = preset
        destinationNames = destinations.items.prefix(4).map(\.name)
    }

    func render() throws -> URL {
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let pdf = CGContext(consumer: consumer, mediaBox: &page, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        pdf.beginPDFPage(nil)
        draw(on: Card(context: pdf))
        pdf.endPDFPage()
        pdf.closePDF()

        // Preview can still have an earlier revision open. Never replace its backing file.
        let filename = "Slug-Keyboard-Shortcuts-\(UUID().uuidString.prefix(8)).pdf"
        #if FRAME_REVIEW_UI_TEST_HOST
        let url = ReviewLaunchConfiguration.sessionDirectory.appending(path: filename)
        #else
        let url = FileManager.default.temporaryDirectory.appending(path: filename)
        #endif
        try (data as Data).write(to: url, options: .withoutOverwriting)
        return url
    }

    private typealias Row = (keys: [String], title: String)

    private func key(_ command: ShortcutCommand) -> String {
        preset.bindings[command]?.displayLabel ?? "not set"
    }

    private func row(_ command: ShortcutCommand, _ title: String) -> Row {
        ([key(command)], title)
    }

    private func pair(_ first: ShortcutCommand, _ second: ShortcutCommand, _ title: String) -> Row {
        if preset.bindings[first] == nil && preset.bindings[second] == nil { return row(first, title) }
        return ([key(first), key(second)], title)
    }

    // The first command clears the value. Its key need not belong to the numbered run.
    private func series(_ commands: [ShortcutCommand], _ title: String) -> Row {
        let clear = preset.bindings[commands[0]].map { "\($0.displayLabel) clears" } ?? "Clear not set"
        let label = "\(title) · \(clear)"
        let values = commands.dropFirst()
        let assigned = values.compactMap { preset.bindings[$0] }
        guard let first = assigned.first, let last = assigned.last else { return (["not set"], label) }

        let prefix = first.key.hasPrefix("f") ? "f" : ""
        if assigned.count == values.count, let start = Int(first.key.dropFirst(prefix.count)),
           assigned.enumerated().allSatisfy({ offset, chord in
               chord.modifiers == first.modifiers && chord.key == "\(prefix)\(start + offset)"
           }) {
            return (["\(first.displayLabel) –", last.displayLabel], label)
        }
        return (["\(first.displayLabel),", "etc."], label)
    }

    private func export(_ index: Int) -> Row {
        let name = destinationNames.indices.contains(index) ? destinationNames[index] : "Destination \(index + 1) · not set"
        guard let slot = ExportDestinationSlot(rawValue: index) else { return (["not set"], name) }
        return row(slot.command, name)
    }

    private func draw(on card: Card) {
        card.keycap([key(.findCommands)], x: 128, y: 695, dark: true, large: true)
        card.text("Find any command", x: 128, y: 692, size: 27.2, weight: .heavy)

        card.rule(662)
        card.section("Views", x: 128, y: 643, dark: true, rows: [
            row(.showContactSheet, "Contact Sheet"), row(.showPreview, "Preview"), row(.survey, "Light Table")
        ])
        card.section("Open", x: 395, y: 643, rows: [
            row(.openFolder, "Open folder"), row(.ingest, "Ingest from a card"), row(.findByFilename, "Find by filename")
        ])

        card.rule(560)
        card.section("Review", x: 128, y: 541, rows: [
            pair(.previousFrame, .nextFrame, "Previous / next photo"),
            row(.toggleTag, "Tag or untag"),
            series(ShortcutCommand.ratingCommands, "Set stars"),
            series(ShortcutCommand.colorCommands, "Set color"),
            pair(.compareHorizontally, .compareVertically, "Compare side by side / stacked")
        ])
        card.section("Filter", x: 395, y: 541, rows: [
            row(.showAll, "Show all photos"), row(.showSelected, "Show selected"),
            row(.showTagged, "Show tagged"), row(.showUntagged, "Show untagged"), row(.clearFilters, "Clear all filters")
        ])

        card.rule(412)
        card.section("Zoom and panels", x: 128, y: 393, rows: [
            row(.toggleFit, "Fit / 100%"), row(.zoomToEye, "Zoom to eye"),
            row(.toggleDetails, "Details drawer"), row(.toggleFolders, "Folders drawer")
        ])
        card.section("Caption", x: 395, y: 393, rows: [
            row(.focusCaption, "Edit caption"), (["Tab"], "Next field"),
            row(.saveAndPrevious, "Save, previous photo"), row(.saveAndNext, "Save, next photo")
        ])

        card.rule(287)
        card.section("Reuse metadata", x: 128, y: 268, rows: [
            row(.copyMetadata, "Copy metadata"), row(.pasteMetadata, "Paste metadata"),
            row(.batchTemplate, "Batch template"), row(.saveMetadata, "Save metadata")
        ])
        card.section("Files", x: 395, y: 268, rows: [
            row(.rename, "Rename selection"), row(.copyPhotos, "Copy photos to a folder"),
            row(.exportPhotos, "Open Export"), row(.printPhotos, "Print")
        ])

        card.rule(162)
        card.section("Export", x: 128, y: 143, dark: true, rows: [export(0), export(1)])
        card.text("Return confirms. Escape cancels.", x: 395, y: 143, size: 9.75)
        card.section(nil, x: 395, y: 143, dark: true, rows: [export(2), export(3)])
        card.rule(78)
        card.text("Shortcut set · \(preset.name)", x: 128, y: 58, size: 8.5, color: CGColor(gray: 0.37, alpha: 1), width: 438)
    }

    /// All positions are PDF points, measured from the bottom left. Each keycap ends
    /// ten points before its label, including when a command has no assignment.
    private struct Card {
        let context: CGContext
        static let ink = CGColor(srgbRed: 0.098, green: 0.102, blue: 0.098, alpha: 1)
        static let paper = CGColor(srgbRed: 0.944, green: 0.94, blue: 0.922, alpha: 1)
        static let accent = CGColor(srgbRed: 0.741, green: 0.235, blue: 0.102, alpha: 1)

        func rule(_ y: CGFloat) {
            context.setStrokeColor(CGColor(srgbRed: 0.855, green: 0.843, blue: 0.816, alpha: 1))
            context.setLineWidth(0.7)
            context.move(to: CGPoint(x: 46, y: y))
            context.addLine(to: CGPoint(x: 566, y: y))
            context.strokePath()
        }

        func section(_ heading: String?, x: CGFloat, y: CGFloat, dark: Bool = false, rows: [Row]) {
            if let heading {
                text(heading.uppercased(), x: x, y: y, size: 7.65, weight: .heavy, color: Self.accent, spacing: 1.85)
            }
            for (index, row) in rows.enumerated() {
                let baseline = y - CGFloat(index + 1) * 23
                keycap(row.keys, x: x, y: baseline, dark: dark)
                // Only named destinations can be arbitrarily long. Keep the clear
                // shortcuts in the review labels intact, even in the system font.
                text(row.title, x: x, y: baseline, size: 11.4, weight: dark ? .semibold : .regular, width: dark ? 171 : nil)
            }
        }

        private func line(_ value: String, size: CGFloat, weight: NSFont.Weight, color: CGColor, spacing: CGFloat = 0) -> CTLine {
            let style = weight == .heavy ? "ExtraBold" : weight == .semibold ? "SemiBold" : "Regular"
            let font = NSFont(name: "Inter18pt-\(style)", size: size) ?? .systemFont(ofSize: size, weight: weight)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .kern: spacing, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attributes))
        }

        func text(_ value: String, x: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular,
                  color: CGColor = ink, spacing: CGFloat = 0, width: CGFloat? = nil) {
            let singleLine = value.components(separatedBy: .newlines).joined(separator: " ")
            var label = line(singleLine, size: size, weight: weight, color: color, spacing: spacing)
            if let width, CTLineGetTypographicBounds(label, nil, nil, nil) > width {
                let dots = line("…", size: size, weight: weight, color: color)
                label = CTLineCreateTruncatedLine(label, width, .middle, dots) ?? dots
            }
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(label, context)
        }

        func keycap(_ keys: [String], x: CGFloat, y: CGFloat, dark: Bool, large: Bool = false) {
            let size: CGFloat = large ? 19 : 10.3
            let color = dark ? CGColor(gray: 1, alpha: 1) : Self.ink
            let padding: CGFloat = large ? 8.74 : 4.74
            let available = 72 - 2 * padding
            let joined = keys.joined(separator: " ")
            let full = line(joined, size: size, weight: .semibold, color: color)
            let width = CTLineGetTypographicBounds(full, nil, nil, nil)
            // Preserve both labels on especially wide pairs, e.g. two modified Return keys.
            let stacked = keys.count == 2 && width > available * 1.2
            let lines = (stacked ? keys : [joined]).map { value -> CTLine in
                let original = stacked ? line(value, size: 8.5, weight: .semibold, color: color) : full
                let measured = CTLineGetTypographicBounds(original, nil, nil, nil)
                guard measured > available else { return original }
                return line(value, size: (stacked ? 8.5 : size) * available / measured, weight: .semibold, color: color)
            }
            let widest = lines.map { CTLineGetTypographicBounds($0, nil, nil, nil) }.max() ?? 0
            let height: CGFloat = stacked ? 21 : size * 1.51
            let radius = size * 0.26
            let box = CGRect(x: x - 10 - widest - 2 * padding, y: y + size * 0.365 - height / 2,
                             width: widest + 2 * padding, height: height)
            context.setFillColor(dark ? Self.ink : Self.paper)
            context.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
            for (index, label) in lines.enumerated() {
                let offset: CGFloat = stacked ? (index == 0 ? 4.75 : -4.75) : 0
                let baseline = box.midY + offset - CTLineGetBoundsWithOptions(label, [.useGlyphPathBounds]).midY
                context.textPosition = CGPoint(x: box.midX - CTLineGetTypographicBounds(label, nil, nil, nil) / 2, y: baseline)
                CTLineDraw(label, context)
            }
        }
    }
}
