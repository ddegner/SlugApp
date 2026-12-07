import FrameReviewCore
import SwiftUI

/// Slug and sequence number on one line, an example of the result, and the patterns under Edit Naming.
struct IngestNamingSection: View {
    let workspace: Workspace
    let draft: TransferDraft
    var focus: FocusState<IngestFocus?>.Binding
    @Binding var isExpanded: Bool
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme

    private var options: Binding<IngestOptions> {
        Binding(get: { draft.ingestOptions }, set: { options in
            guard options != draft.ingestOptions else { return }
            workspace.setIngestOptions(options, in: draft)
        })
    }

    var body: some View {
        let current = draft.ingestOptions
        VStack(alignment: .leading, spacing: 7) {
            IngestHeading("Naming")
            if current.usesSlug || current.usesFilenameSequence {
                HStack(alignment: .center, spacing: 12) {
                    if current.usesSlug {
                        labeled("Slug") {
                            TextField("Slug", text: options.slug, prompt: Text(""))
                                .textFieldStyle(.roundedBorder)
                                .reviewInputOutline()
                                .focused(focus, equals: .slug)
                                .help("Names the folder and files of this ingest.")
                        }
                        .ingestStartTarget(.slug, highlighted: highlightedField)
                    }
                    if current.usesFilenameSequence {
                        labeled("Sequence") {
                            IngestSequenceField(value: current.filenameSequenceValue, focus: focus) { start, digits in
                                var updated = draft.ingestOptions
                                updated.sequenceStart = start
                                updated.sequenceDigits = digits
                                options.wrappedValue = updated
                            }
                            .frame(width: 88)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .ingestStartTarget(.sequence, highlighted: highlightedField)
                        Toggle("Reset Daily", isOn: Binding(get: { draft.ingestOptions.resetsSequenceDaily }, set: {
                            workspace.rememberIngestSetting(\.resetsSequenceDaily, $0, in: draft)
                        }))
                        .toggleStyle(.checkbox)
                        .fixedSize()
                        .help(current.resetsSequenceDaily
                              ? "Each capture date starts at this number. A date an earlier ingest used continues from its last number."
                              : "Numbers continue from the last ingest. Turn on to start each capture date at this number.")
                    }
                }
            }
            example
            if let warning = draft.ingestDestinationWarning, warning.field == .fileNames {
                IngestWarningLabel(message: warning.message)
            }
            DisclosureGroup("Edit Naming", isExpanded: $isExpanded) {
                patterns.padding(.top, 4)
            }
        }
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .accessibilityHidden(true)
            content()
        }
    }

    @ViewBuilder
    private var example: some View {
        let current = draft.ingestOptions
        if !current.folderPattern.isEmpty || !current.filenamePattern.isEmpty {
            switch Self.example(for: draft) {
            case .success(let path):
                Label {
                    Text(verbatim: path)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                } icon: {
                    Image(systemName: "arrow.turn.down.right")
                }
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Example name")
                .accessibilityValue(path)
            case .failure(let error):
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// The first photo's folder and name, with a placeholder for an empty slug.
    static func example(for draft: TransferDraft) -> Result<String, any Error> {
        var options = draft.ingestOptions
        if options.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { options.slug = "Slug" }
        let capture = draft.ingestSources.lazy.compactMap { $0.captures.first(where: { $0.files.contains { $0.kind.isImage } }) }.first
        let image = capture?.files.first { $0.kind.isImage }?.url
        let date = Date()
        let captureDay = options.usesCaptureDate ? "YYYY-MM-DD" : nil
        return Result {
            let folder = try options.folderComponents(on: date, captureDay: captureDay)
            let original = capture?.storageStem ?? "IMG_0001"
            let stem = try options.outputStem(original: original, on: date, sequence: options.sequenceStart, captureDay: captureDay)
            var name = stem ?? original
            if let ext = image?.pathExtension, !ext.isEmpty { name += ".\(ext)" }
            return (folder + [name]).joined(separator: "/")
        }
    }

    private var patterns: some View {
        let current = draft.ingestOptions
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Folder Name").foregroundStyle(ReviewTheme.secondaryText(in: colorScheme)).gridColumnAlignment(.trailing)
                HStack(spacing: 6) {
                    TextField("Folder Name", text: options.folderPattern, prompt: Text("Use destination folder"))
                        .textFieldStyle(.roundedBorder)
                        .reviewInputOutline()
                        .focused(focus, equals: .folderName)
                        .help("Leave empty to use the destination folder.")
                    variableMenu(["slug", "ingestdate", "todaysort", "capturedate", "year4", "month0", "day0",
                                  "datesort", "ingestsequence"], pattern: options.folderPattern)
                        .accessibilityLabel("Add Folder Name Variable")
                }
                .ingestStartTarget(.folderName, highlighted: highlightedField)
            }
            GridRow {
                Text("File Names").foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                HStack(spacing: 6) {
                    TextField("File Names", text: options.filenamePattern, prompt: Text("Keep original names"))
                        .textFieldStyle(.roundedBorder)
                        .reviewInputOutline()
                        .focused(focus, equals: .fileNames)
                        .help("Leave empty to keep the original names.")
                    variableMenu(["slug", "ingestdate", "todaysort", "capturedate", "datesort", "original", "sequence"],
                                 pattern: options.filenamePattern, offersNumbering: !current.usesFilenameSequence)
                        .accessibilityLabel("Add File Name Variable")
                }
                .ingestStartTarget(.fileNames, highlighted: highlightedField)
            }
            if current.usesIngestNumber {
                GridRow {
                    Text("Ingest Number").foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                    HStack(spacing: 8) {
                        TextField("Ingest Number", value: options.ingestNumber, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder)
                            .reviewInputOutline()
                            .frame(width: 88)
                        Stepper("Digits \(current.ingestNumberDigits)", value: options.ingestNumberDigits, in: 1...12)
                            .accessibilityLabel("Ingest Number digits")
                            .fixedSize()
                        Spacer(minLength: 0)
                    }
                    .help("Goes up by one after each ingest.")
                }
            }
        }
    }

    private func variableMenu(_ names: [String], pattern: Binding<String>, offersNumbering: Bool = false) -> some View {
        Menu {
            if offersNumbering {
                Button("Number Files") {
                    let trimmed = pattern.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    pattern.wrappedValue = trimmed.isEmpty ? "{sequence}" : "\(trimmed)_{sequence}"
                }
                Divider()
            }
            ForEach(names, id: \.self) { name in
                let token = "{\(name)}"
                Button("\(Self.variableTitle(name)) · \(token)") { pattern.wrappedValue += token }
            }
        } label: {
            Label("Add Variable", systemImage: "curlybraces")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add Variable")
    }

    private static func variableTitle(_ name: String) -> String {
        switch name {
        case "slug": "Slug"
        case "ingestdate": "Ingest Date (YYYY-MM-DD)"
        case "todaysort": "Ingest Date (YYYYMMDD)"
        case "capturedate": "Capture Date (YYYY-MM-DD)"
        case "datesort": "Capture Date (YYYYMMDD)"
        case "year4": "Capture Year (YYYY)"
        case "month0": "Capture Month (MM)"
        case "day0": "Capture Day (DD)"
        case "ingestsequence": "Ingest Number"
        case "original": "Original Filename Without Extension"
        case "sequence": "Sequence Number"
        default: name
        }
    }
}

/// The next filename number. Leading zeros set the width, as in 00001.
private struct IngestSequenceField: View {
    let value: String
    var focus: FocusState<IngestFocus?>.Binding
    let commit: (_ start: Int, _ digits: Int) -> Void
    @State private var text = ""

    var body: some View {
        TextField("Sequence Number", text: $text, prompt: Text(verbatim: value))
            .font(.body.monospacedDigit())
            .textFieldStyle(.roundedBorder)
            .reviewInputOutline()
            .focused(focus, equals: .sequence)
            .help("The next file number. Use leading zeros for width, as in 00001.")
            .onAppear { text = value }
            .onChange(of: value) { _, value in
                if focus.wrappedValue != .sequence { text = value }
            }
            .onChange(of: text) { _, text in
                guard let parsed = IngestOptions.parseFilenameSequence(text),
                      IngestOptions.formatSequence(parsed.start, digits: parsed.digits) != value else { return }
                commit(parsed.start, parsed.digits)
            }
            .onChange(of: focus.wrappedValue) { _, focused in
                if focused != .sequence { text = value }
            }
    }
}
