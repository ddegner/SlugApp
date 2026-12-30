import FrameReviewCore
import SwiftUI

/// The filename inputs and their live example, with patterns under Naming Options.
struct IngestNamingSection: View {
    let workspace: Workspace
    let draft: IngestDraft
    var focus: FocusState<IngestFocus?>.Binding
    @Binding var isExpanded: Bool
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme
    @State private var revealedNamingOption: CommandOption?

    private var options: Binding<IngestOptions> {
        Binding(get: { draft.ingestOptions }, set: { options in
            guard options != draft.ingestOptions else { return }
            workspace.setIngestOptions(options, in: draft)
        })
    }

    var body: some View {
        let current = draft.ingestOptions
        let variables = workspace.ingestMetadataVariables(for: draft)
        let needsSlug = current.needsSlug(for: variables) || revealedNamingOption == .ingestSlug
        let usesSequence = current.usesSequence(for: variables)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                IngestHeading("Naming")
                Spacer(minLength: 0)
                PaneIconButton(title: "Naming Options", symbol: "pencil",
                               help: isExpanded ? "Hide Naming Options" : "Show Naming Options") {
                    isExpanded.toggle()
                }
                .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
            }
            if needsSlug || usesSequence {
                HStack(spacing: 8) {
                    if needsSlug {
                        TextField("Slug", text: options.slug, prompt: Text(""))
                            .textFieldStyle(.roundedBorder)
                            .reviewInputOutline()
                            .focused(focus, equals: .slug)
                            .accessibilityLabel(CommandOption.ingestSlug.title)
                            .help("Fills {slug} in folder names, filenames, and metadata.")
                            .ingestStartTarget(.slug, highlighted: highlightedField)
                            .ingestTabStop(.name)
                            .commandOption(.ingestSlug)
                    }
                    if usesSequence && current.resetsSequenceDaily {
                        TimelineView(.everyMinute) { context in
                            Text(verbatim: current.dailySequenceValue(on: context.date))
                                .font(.body.monospacedDigit())
                                .accessibilityLabel("Today’s next sequence number")
                        }
                    } else if usesSequence {
                        IngestSequenceField(value: current.filenameSequenceValue, focus: focus) { start, digits in
                            var updated = draft.ingestOptions
                            updated.sequenceStart = start
                            updated.sequenceDigits = digits
                            options.wrappedValue = updated
                        }
                        .frame(width: 54)
                        .ingestStartTarget(.sequence, highlighted: highlightedField)
                        .ingestTabStop(.name, when: !needsSlug)
                    }
                }
            }
            example
            if let warning = draft.ingestDestinationWarning, warning.field == .fileNames {
                IngestWarningLabel(message: warning.message)
            }
            if isExpanded {
                namingOptions(usesSequence: usesSequence, usesIngestNumber: current.usesIngestNumber(for: variables))
                    .padding(.top, 4)
            }
        }
        .onChange(of: workspace.commandGuide.request?.id, initial: true) {
            guard let option = workspace.commandGuide.request?.option, option.command == .ingest else { return }
            // Keep a requested field visible while editing, even after its highlight fades.
            revealedNamingOption = option
        }
    }

    private func fieldLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var example: some View {
        let current = draft.ingestOptions
        if !current.folderPattern.isEmpty || !current.filenamePattern.isEmpty {
            switch Self.example(for: draft) {
            case .success(let path):
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "arrow.turn.down.right")
                    Text(verbatim: path)
                        .typesettingLanguage(Locale.Language(identifier: "zxx"))
                        .font(.callout.monospaced())
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .help(path)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Example name")
                .accessibilityValue(path)
            case .failure(let error):
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Color.reviewWarning)
            }
        }
    }

    /// The first photo's folder and name, with placeholders for values that aren't ready.
    static func example(
        for draft: IngestDraft, on date: Date = .now, timeZone: TimeZone = .current
    ) -> Result<String, any Error> {
        if let sample = draft.ingestSample { return .success(sample.relativeName) }
        var options = draft.ingestOptions
        if options.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { options.slug = "Slug" }
        let sample = draft.incomingIngestSources.lazy.compactMap { source -> (source: IngestSourceEntry, capture: PhotoCapture)? in
            source.captures.first(where: { $0.files.contains { $0.kind.isImage } }).map { (source, $0) }
        }.first
        let captureDay = sample.flatMap { $0.source.preparedCaptureDay(for: $0.capture, on: date, timeZone: timeZone) }
        let patternDay = captureDay ?? (options.usesCaptureDate ? "YYYY-MM-DD" : nil)
        var numbers = IngestSequenceNumbers(options)
        return Result {
            let folder = try options.folderComponents(on: date, timeZone: timeZone, captureDay: patternDay)
            let original = sample?.capture.storageStem ?? "IMG_0001"
            let sequence = options.usesFilenameSequence ? try numbers.take(on: captureDay ?? IngestOptions.day(date, in: timeZone)) : options.sequenceStart
            let stem = try options.outputStem(original: original, on: date, sequence: sequence,
                                              timeZone: timeZone, captureDay: patternDay)
            var name = stem ?? original
            if let ext = sample?.capture.primary.url.pathExtension, !ext.isEmpty { name += ".\(ext)" }
            return (folder + [name]).joined(separator: "/")
        }
    }

    private func namingOptions(usesSequence: Bool, usesIngestNumber: Bool) -> some View {
        let current = draft.ingestOptions
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                fieldLabel("Folder Name")
                HStack(spacing: 6) {
                    TextField("Folder Name", text: options.folderPattern, prompt: Text("Use destination folder"))
                        .textFieldStyle(.roundedBorder)
                        .reviewInputOutline()
                        .focused(focus, equals: .folderName)
                        .accessibilityLabel(CommandOption.ingestFolder.title)
                        .help("Leave empty to use the destination folder.")
                    variableMenu(["slug", "ingestdate", "todaysort", "capturedate", "year4", "month0", "day0",
                                  "datesort", "ingestsequence"], pattern: options.folderPattern)
                        .accessibilityLabel("Add Folder Name Variable")
                }
                .ingestStartTarget(.folderName, highlighted: highlightedField)
                .commandOption(.ingestFolder)
            }
            VStack(alignment: .leading, spacing: 4) {
                fieldLabel("File Names")
                HStack(spacing: 6) {
                    TextField("File Names", text: options.filenamePattern, prompt: Text("Keep original names"))
                        .textFieldStyle(.roundedBorder)
                        .reviewInputOutline()
                        .focused(focus, equals: .fileNames)
                        .accessibilityLabel(CommandOption.ingestNames.title)
                        .help("Leave empty to keep the original names.")
                    variableMenu(["slug", "ingestdate", "todaysort", "capturedate", "datesort", "original", "sequence"],
                                 pattern: options.filenamePattern, offersNumbering: !current.usesFilenameSequence)
                        .accessibilityLabel("Add File Name Variable")
                }
                .ingestStartTarget(.fileNames, highlighted: highlightedField)
                .commandOption(.ingestNames)
            }
            if usesSequence || revealedNamingOption == .ingestSequence {
                Toggle("Number by capture date", isOn: Binding(get: { draft.ingestOptions.resetsSequenceDaily }, set: {
                    workspace.rememberIngestSetting(\.resetsSequenceDaily, $0, in: draft)
                }))
                .toggleStyle(.checkbox)
                .commandOption(.ingestSequence)
                .tint(Color(nsColor: .systemGray))
                .help(current.resetsSequenceDaily
                      ? "Each capture date has its own counter. The number beside Slug is today’s next number."
                      : "One counter continues across ingests and starts again at one when it reaches the digit limit.")
                if current.resetsSequenceDaily {
                    Stepper("Digits \(current.sequenceDigits)", value: options.sequenceDigits, in: 1...12)
                        .accessibilityLabel("Sequence digits")
                        .ingestStartTarget(.sequence, highlighted: highlightedField)
                }
            }
            if usesIngestNumber {
                VStack(alignment: .leading, spacing: 4) {
                    fieldLabel("Ingest Number")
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
                guard let parsed = FilenameSequence(text),
                      IngestOptions.formatSequence(parsed.start, digits: parsed.digits) != value else { return }
                commit(parsed.start, parsed.digits)
            }
            .onChange(of: focus.wrappedValue) { _, focused in
                if focused != .sequence { text = value }
            }
    }
}
