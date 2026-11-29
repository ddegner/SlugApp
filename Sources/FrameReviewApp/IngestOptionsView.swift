import Accessibility
import FrameReviewCore
import SwiftUI

struct IngestSourceRow: Identifiable {
    let id: UUID
    let url: URL
    let scanning: Bool
    let problem: String?
}

struct IngestMountedVolume: Identifiable {
    let url: URL
    let name: String
    let kind: IngestMountedVolumeKind

    var id: URL { url }
}

struct IngestOptionsView: View {
    @Binding var options: IngestOptions
    let sources: [IngestSourceRow]
    let gpsAvailability: IngestGPSAvailability
    let allowsAutomaticLocationLookup: Bool
    @Binding var reverseGeocodesGPS: Bool
    @Binding var locationOverrides: IngestLocationOverrides
    let locationExamples: IngestLocationExamples
    let folders: [URL]
    let mounted: [IngestMountedVolume]
    let primaryPath: String?
    let backupPath: String?
    let provisionalExample: String?
    let startFeedback: IngestStartFeedback?
    let currentTemplate: CaptionTemplate
    let captionTemplates: [CaptionTemplatePreset]
    let saveCaptionPreset: (CaptionTemplate, MetadataTemplateLayout, String) throws -> CaptionTemplatePreset
    let addFolder: () -> Void
    let addMounted: (URL) -> Void
    let selectFolder: (URL) -> Void
    let rescan: (UUID) -> Void
    let removeSource: (UUID) -> Void
    let chooseDestination: (Bool) -> Void
    let removeDestination: (Bool) -> Void
    let fitWindowForContent: (CGFloat) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @MetadataTemplateLayoutPreference private var defaultMetadataLayout
    @State private var metadataExpanded = true
    @State private var identityExpanded = false
    @State private var editingTemplate = false
    @State private var replacementTemplate: TransferCaptionTemplateChoice?
    @State private var inlineMetadataFieldsID = UUID()
    @State private var editingSequence = false
    @State private var sequenceDraft = ""
    @State private var viewportHeight: CGFloat = 0
    @State private var highlightedField: IngestStartField?
    @State private var highlightRequestID: UUID?
    @FocusState private var sequenceFieldFocused: Bool
    @FocusState private var focusedNamingField: IngestStartField?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sourcesSection
                    destinationSection
                    namingSection
                    metadataSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    Task { @MainActor in
                        guard viewportHeight > 0 else { return }
                        fitWindowForContent(height - viewportHeight)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { viewportHeight = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .contentMargins(.horizontal, 6, for: .scrollContent)
            .padding(.horizontal, -6)
            .task(id: startFeedback?.id) {
                guard let startFeedback else { return }
                await showStartFeedback(startFeedback, scrollingWith: proxy)
            }
        }
        .sheet(isPresented: $editingTemplate) {
            TransferMetadataTemplateEditor(
                selection: templateSelection, current: currentTemplate,
                named: captionTemplates, job: options.jobTemplate,
                defaultLayout: defaultMetadataLayout, overrideLayout: options.metadataLayout,
                savePreset: saveCaptionPreset,
                onUse: { useMetadataTemplate($0, $1, $2) }
            )
            .modifier(ReviewWindowSurface())
        }
        .alert("Replace Template Draft?", isPresented: Binding(
            get: { replacementTemplate != nil },
            set: { if !$0 { replacementTemplate = nil } }
        ), presenting: replacementTemplate) { choice in
            Button("Keep Editing", role: .cancel) {}
            Button("Load Template", role: .destructive) { loadSavedTemplate(choice) }
        } message: { choice in
            Text("Loading \(templateName(for: choice)) will replace the metadata edits for this ingest.")
        }
    }

    private func showStartFeedback(_ feedback: IngestStartFeedback, scrollingWith proxy: ScrollViewProxy) async {
        guard !Task.isCancelled else { return }
        highlightRequestID = feedback.id
        defer {
            if highlightRequestID == feedback.id { highlightedField = nil }
        }
        let scroll = { proxy.scrollTo(feedback.field) }
        if reduceMotion { scroll() }
        else { withAnimation(.easeInOut(duration: 0.18), scroll) }

        switch feedback.field {
        case .jobName, .folderName, .fileNames: focusedNamingField = feedback.field
        case .metadata: metadataExpanded = true
        default: break
        }
        AccessibilityNotification.Announcement(feedback.message).post()

        if reduceMotion {
            highlightedField = feedback.field
            try? await Task.sleep(for: .milliseconds(900))
            return
        }
        do {
            for _ in 0..<2 {
                try Task.checkCancellation()
                withAnimation(.easeInOut(duration: 0.1)) { highlightedField = feedback.field }
                try await Task.sleep(for: .milliseconds(260))
                withAnimation(.easeInOut(duration: 0.1)) { highlightedField = nil }
                try await Task.sleep(for: .milliseconds(140))
            }
        } catch {
            // A new Start press or updated draft replaces this pulse.
        }
    }

    private func startTarget<Content: View>(_ field: IngestStartField, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .overlay {
                if highlightedField == field {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.orange, lineWidth: 2)
                        .padding(-2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .id(field)
    }

    private var sourcesSection: some View {
        let volumePaths = Set(mounted.map { $0.url.path })
        let selected = Dictionary(uniqueKeysWithValues: sources.map { ($0.url.path, $0) })
        let folderChoices = folders.filter { !volumePaths.contains($0.path) }
        return VStack(alignment: .leading, spacing: 6) {
            startTarget(.sources) {
                HStack(spacing: 6) {
                    sectionHeading("Sources")
                    Spacer()
                    PaneIconButton(title: "Add Folder…", symbol: "plus", action: addFolder)
                }
            }
            if mounted.isEmpty && folderChoices.isEmpty {
                Text("Connect a card or add a folder.")
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(mounted) { volume in
                        if volume.id != mounted.first?.id { Divider() }
                        startTarget(.source(volume.url.path)) {
                            sourceRow(volume.url, name: volume.name, symbol: volume.kind.symbol,
                                      kind: volume.kind.label, source: selected[volume.url.path]) {
                                addMounted(volume.url)
                            }
                        }
                    }
                    ForEach(folderChoices, id: \.self) { folder in
                        if !mounted.isEmpty || folder != folderChoices.first { Divider() }
                        startTarget(.source(folder.path)) {
                            sourceRow(folder, name: folder.lastPathComponent, symbol: "folder",
                                      kind: "Folder", source: selected[folder.path]) {
                                selectFolder(folder)
                            }
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(sectionBorder)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ingest sources")
    }

    private var geocodingButton: some View {
        Button {
            reverseGeocodesGPS.toggle()
        } label: {
            Image(systemName: "globe")
                .font(.callout.weight(.semibold))
                .foregroundStyle(geocodingTint)
                .frame(width: 24, height: 20)
                .background(reverseGeocodesGPS ? geocodingTint.opacity(0.13) : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(reverseGeocodesGPS ? "Turn reverse geocoding off" : "Turn reverse geocoding on"). \(gpsAvailabilityDescription)")
        .accessibilityLabel("Reverse Geocoding")
        .accessibilityValue(reverseGeocodesGPS ? "On" : "Off")
        .accessibilityHint(gpsAvailabilityDescription)
        .disabled(!allowsAutomaticLocationLookup || gpsAvailability == .noSources)
    }

    private var geocodingTint: Color {
        switch gpsAvailability {
        case .checking, .noSources: ReviewTheme.secondaryText(in: colorScheme)
        case .available: reverseGeocodesGPS ? .green : ReviewTheme.secondaryText(in: colorScheme)
        case .unavailable: .red
        }
    }

    private var gpsAvailabilityDescription: String {
        if !allowsAutomaticLocationLookup { return "Automatic location lookup is off in Settings." }
        return switch gpsAvailability {
        case .checking: "Checking for GPS coordinates."
        case .available: "GPS coordinates found."
        case .unavailable: "No GPS coordinates found."
        case .noSources: "Choose a source to check for GPS coordinates."
        }
    }

    private func sourceRow(
        _ url: URL, name: String, symbol: String, kind: String, source: IngestSourceRow?, select: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { source != nil }, set: { checked in
                    if checked { select() }
                    else if let source { removeSource(source.id) }
                })) {
                    HStack(spacing: 6) {
                        Image(systemName: symbol)
                            .frame(width: 17)
                            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                            .accessibilityHidden(true)
                        Text(verbatim: name)
                            .fontWeight(source != nil ? .semibold : .regular)
                            .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: source != nil))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        Text(kind)
                            .font(.caption)
                            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                            .fixedSize()
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("\(name), \(kind)")
                .help(url.path)
                if let source, source.scanning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Reading \(name)")
                } else if let source, source.problem != nil {
                    Button("Retry", systemImage: "arrow.clockwise") { rescan(source.id) }
                        .labelStyle(.iconOnly)
                        .help("Read \(name) again")
                }
            }
            .buttonStyle(.borderless)
            if let problem = source?.problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background {
            if source != nil {
                Rectangle().fill(
                    ReviewTheme.background(ReviewTheme.selectedTile, in: colorScheme, light: Color.accentColor.opacity(0.08))
                )
            }
        }
        .contextMenu {
            if let source {
                Button("Read Folder Again") { rescan(source.id) }.disabled(source.scanning)
            }
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeading(hasBackup ? "Destinations" : "Destination")
                Spacer()
                if !hasBackup {
                    PaneIconButton(title: "Add Backup Destination", symbol: "plus") { chooseDestination(true) }
                }
            }
            startTarget(.primaryDestination) {
                destination(path: primaryPath, savedPath: options.primaryPath, backup: false)
            }
            if hasBackup {
                startTarget(.backupDestination) {
                    destination(path: backupPath, savedPath: options.backupPath, backup: true)
                }
            }
        }
    }

    private var hasBackup: Bool { backupPath != nil || options.backupPath != nil }

    private var sectionBorder: AnyShapeStyle {
        ReviewTheme.background(ReviewTheme.divider, in: colorScheme, light: Color.primary.opacity(0.12))
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func fieldHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            .accessibilityHidden(true)
    }

    private var namingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}") {
                VStack(alignment: .leading, spacing: 3) {
                    fieldHeading("Job Name")
                    startTarget(.jobName) {
                        TextField("Job Name", text: $options.jobName, prompt: Text(""))
                            .textFieldStyle(.roundedBorder)
                            .reviewInputOutline()
                            .focused($focusedNamingField, equals: .jobName)
                    }
                }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    sectionHeading("Folder Name")
                    HStack(spacing: 6) {
                        startTarget(.folderName) {
                            TextField("Folder Name", text: $options.jobFolderPattern, prompt: Text("Use destination folder"))
                                .textFieldStyle(.roundedBorder)
                                .reviewInputOutline()
                                .focused($focusedNamingField, equals: .folderName)
                                .accessibilityLabel("Folder Name")
                                .help("Leave empty to use the destination folder.")
                        }
                        variableMenu(["job", "ingestdate", "todaysort", "capturedate", "year4", "month0", "day0",
                                      "datesort", "ingestsequence"], pattern: $options.jobFolderPattern)
                            .accessibilityLabel("Append Folder Name Variable")
                    }
                    if options.usesJobSequence {
                        numberRow("Job Number", value: $options.jobSequence, digits: $options.jobSequenceDigits)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 5) {
                    sectionHeading("File Names")
                    HStack(spacing: 6) {
                        startTarget(.fileNames) {
                            TextField("File Names", text: $options.filenamePattern, prompt: Text("Keep original names"))
                                .textFieldStyle(.roundedBorder)
                                .reviewInputOutline()
                                .focused($focusedNamingField, equals: .fileNames)
                                .accessibilityLabel("File Names")
                                .help("Leave empty to keep the original names.")
                        }
                        variableMenu(["folderslug", "job", "ingestdate", "todaysort", "capturedate", "datesort", "original", "sequence"],
                                     pattern: $options.filenamePattern, offersNumbering: !options.usesFilenameSequence)
                            .accessibilityLabel("Append Filename Variable")
                    }
                    if options.usesFilenameSequence { filenameSequenceRow }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let provisionalExample, !options.jobFolderPattern.isEmpty || !options.filenamePattern.isEmpty {
                HStack(spacing: 8) {
                    fieldHeading("Example")
                    Text(verbatim: URL(filePath: provisionalExample).pathComponents.suffix(2).joined(separator: "/"))
                        .font(.caption.monospaced())
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel("Example output")
                        .accessibilityValue(provisionalExample)
                        .help(provisionalExample)
                }
            }
        }
    }

    private func numberFiles() {
        let pattern = options.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        options.filenamePattern = pattern.isEmpty ? "{sequence}" : "\(pattern)_{sequence}"
    }

    private var metadataSection: some View {
        let template = displayedMetadataTemplate
        let layout = metadataLayout
        let assignmentFields = layout.fields(in: .assignment)
        let identityFields = layout.fields(in: .savedDefaults).filter { !Self.locationTemplateFields.contains($0) }
        let visibleFields = assignmentFields + Self.locationTemplateFields.filter { !assignmentFields.contains($0) }
        let hiddenFields = template.appliedFields.filter {
            layout.section(for: $0) == nil && !Self.locationTemplateFields.contains($0)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle("Apply Assignment Metadata", isOn: $options.appliesMetadata)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .frame(width: 16, height: 20)
                    .help("Apply these assignment values over Default Ingest Metadata.")
                startTarget(.metadata) {
                    DisclosureGroup(isExpanded: $metadataExpanded) {
                        EmptyView()
                    } label: {
                        sectionHeading("Metadata")
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                MetadataTemplateSelector(name: templateName(for: options.appliesMetadata ? templateSelection : .none), edited: false) {
                    Button(templateName(for: .none)) {
                        options.appliesMetadata = false
                    }
                    Divider()
                    Button(templateName(for: .current)) { chooseSavedTemplate(.current) }
                    ForEach(captionTemplates) { preset in
                        Button(preset.name) { chooseSavedTemplate(.named(preset.id)) }
                    }
                }
                .controlSize(.small)
                Spacer(minLength: 4)
                InspectorEditButton(title: "Edit Metadata Preset") { editingTemplate = true }
            }
            if options.appliesMetadata, !hiddenFields.isEmpty {
                Label("Hidden fields that will apply include \(hiddenFields.map(\.title).joined(separator: ", ")).",
                      systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if metadataExpanded {
                if let invalid = jobTemplateError {
                    Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
                } else if options.appliesMetadata, case .named(let id) = templateSelection,
                          !captionTemplates.contains(where: { $0.id == id }) {
                    Text(CaptionTemplateLibraryError.missing.localizedDescription)
                        .font(.caption).foregroundStyle(.red)
                } else if options.appliesMetadata, template.xmpPatch == XMPPatch() {
                    Text("This template has no active fields.")
                        .font(.caption)
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                }
                MetadataFieldsGrid {
                    ForEach(visibleFields) { field in
                        metadataFieldRow(field)
                    }
                }
                .id(inlineMetadataFieldsID)
                if !identityFields.isEmpty {
                    DisclosureGroup("Creator and Rights Overrides", isExpanded: $identityExpanded) {
                        MetadataFieldsGrid {
                            ForEach(identityFields) { field in
                                metadataFieldRow(field)
                            }
                        }
                    }
                }
                if visibleFields.count == Self.locationTemplateFields.count {
                    Text("Use Edit Metadata Preset to show fields.")
                        .font(.caption)
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                }
            }
        }
    }

    private static let locationTemplateFields: [MetadataTemplateField] = [
        .iptc(.city), .iptc(.stateOrProvince), .iptc(.country)
    ]

    @ViewBuilder
    private func metadataFieldRow(_ field: MetadataTemplateField) -> some View {
        switch field {
        case .iptc(.city):
            locationField("City", text: $locationOverrides.city, examples: locationExamples.city, showsGlobe: true)
        case .iptc(.stateOrProvince):
            locationField("State/Province", text: $locationOverrides.stateOrProvince, examples: locationExamples.stateOrProvince)
        case .iptc(.country):
            locationField("Country", text: $locationOverrides.country, examples: locationExamples.country)
        default:
            MetadataTemplateFieldRow(template: inlineMetadataTemplate, field: field)
        }
    }

    private func locationField(
        _ title: String, text: Binding<String>, examples: [String], showsGlobe: Bool = false
    ) -> some View {
        let visibleExamples = reverseGeocodesGPS ? examples : []
        let prompt = visibleExamples.isEmpty ? "" : "eg: \(visibleExamples.prefix(3).joined(separator: ", "))"
        let action = "Type a value to set \(title) for every photo in this ingest."
        let help = visibleExamples.isEmpty ? action : "\(action) Examples found: \(visibleExamples.joined(separator: ", "))."
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(.semibold))
                if showsGlobe { geocodingButton }
            }
            .frame(minHeight: 20, alignment: .leading)

            TextField(title, text: text, prompt: Text(verbatim: prompt))
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .accessibilityLabel(title)
                .help(help)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .padding(.vertical, 2)
    }

    private var templateSelection: TransferCaptionTemplateChoice {
        switch options.selectedMetadataTemplate {
        case .none: .none
        case .saved: options.captionTemplateID.map(TransferCaptionTemplateChoice.named) ?? .current
        case .job: .job
        }
    }

    private func templateName(for choice: TransferCaptionTemplateChoice) -> String {
        switch choice {
        case .none: "Defaults Only"
        case .current: "Current Template"
        case .named(let id): captionTemplates.first(where: { $0.id == id })?.name ?? "Template unavailable"
        case .job: "Ingest Template"
        }
    }

    private var displayedMetadataTemplate: CaptionTemplate {
        metadataTemplate(for: templateSelection)
    }

    private func metadataTemplate(for choice: TransferCaptionTemplateChoice) -> CaptionTemplate {
        switch choice {
        case .current: currentTemplate
        case .named(let id): captionTemplates.first(where: { $0.id == id })?.template ?? CaptionTemplate()
        case .job: options.jobTemplate
        case .none: CaptionTemplate()
        }
    }

    private var metadataLayout: MetadataTemplateLayout {
        options.metadataLayout ?? savedMetadataLayout(for: templateSelection)
    }

    private func savedMetadataLayout(for choice: TransferCaptionTemplateChoice) -> MetadataTemplateLayout {
        if case .named(let id) = choice,
           let layout = captionTemplates.first(where: { $0.id == id })?.ingestLayout { return layout }
        return defaultMetadataLayout
    }

    private func chooseSavedTemplate(_ choice: TransferCaptionTemplateChoice) {
        guard choice != templateSelection || !options.appliesMetadata else { return }
        if (templateSelection == .job || options.metadataLayout != nil)
            && (displayedMetadataTemplate != metadataTemplate(for: choice)
                || metadataLayout != savedMetadataLayout(for: choice)) {
            replacementTemplate = choice
        } else {
            loadSavedTemplate(choice)
        }
    }

    private func loadSavedTemplate(_ choice: TransferCaptionTemplateChoice) {
        useMetadataTemplate(choice, metadataTemplate(for: choice), nil, activates: true)
    }

    private var inlineMetadataTemplate: Binding<CaptionTemplate> {
        Binding(get: { displayedMetadataTemplate }, set: { template in
            useMetadataTemplate(.job, template, metadataLayout, resetFields: false, activates: true)
        })
    }

    private func useMetadataTemplate(
        _ selection: TransferCaptionTemplateChoice, _ template: CaptionTemplate, _ layout: MetadataTemplateLayout?,
        resetFields: Bool = true, activates: Bool = false
    ) {
        var updated = options
        switch selection {
        case .none: return
        case .current:
            updated.selectedMetadataTemplate = .saved
            updated.captionTemplateID = nil
        case .named(let id):
            updated.selectedMetadataTemplate = .saved
            updated.captionTemplateID = id
        case .job:
            updated.selectedMetadataTemplate = .job
            updated.captionTemplateID = nil
            updated.jobTemplate = template
        }
        if activates { updated.appliesMetadata = true }
        updated.metadataLayout = layout
        options = updated
        if resetFields { inlineMetadataFieldsID = UUID() }
    }

    private var jobTemplateError: CaptionTemplate.ValidationError? {
        options.metadata == .job ? options.jobTemplate.validationError : nil
    }

    private func destination(path: String?, savedPath: String?, backup: Bool) -> some View {
        let role = backup ? "Backup" : "Primary"
        let displayedPath = path ?? savedPath
        let needsReconnect = path == nil && savedPath != nil
        let action = needsReconnect ? "Reconnect…" : path != nil ? "Change…" : "Choose Folder…"
        let destination = backup ? "Backup Destination" : "Ingest Destination"
        return VStack(alignment: .leading, spacing: 5) {
            if hasBackup { fieldHeading(role) }
            HStack(spacing: 8) {
                if let displayedPath {
                    Label((displayedPath as NSString).lastPathComponent, systemImage: "folder")
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("No folder selected")
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                }
                Spacer(minLength: 4)
                Button(action) { chooseDestination(backup) }
                    .fixedSize()
                    .accessibilityLabel("\(action) \(destination)")
                if hasBackup, displayedPath != nil {
                    PaneIconButton(title: "Remove \(role) Destination", symbol: "minus.circle") {
                        removeDestination(backup)
                    }
                }
            }
            if let displayedPath {
                TransferDestinationPath(displayedPath)
                    .font(.callout)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 7)
                .fill(ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: Color.primary.opacity(0.035)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(sectionBorder)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func numberRow(_ title: String, value: Binding<Int>, digits: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            fieldHeading(title)
            TextField(title, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .frame(width: 88)
            Stepper("Digits \(digits.wrappedValue)", value: digits, in: 1...12)
                .accessibilityLabel("\(title) digits")
                .fixedSize()
        }
    }

    private var filenameSequenceRow: some View {
        HStack(spacing: 8) {
            fieldHeading("Sequence Number")
            Button {
                sequenceDraft = options.filenameSequenceValue
                editingSequence = true
            } label: {
                Text(options.filenameSequenceValue).monospacedDigit()
            }
            .accessibilityLabel("Set Sequence Number")
            .accessibilityValue(options.filenameSequenceValue)
            .help("Set the starting number and width")
            .popover(isPresented: $editingSequence, arrowEdge: .bottom) {
                let parsed = IngestOptions.parseFilenameSequence(sequenceDraft)
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Sequence Number", text: $sequenceDraft)
                        .font(.body.monospacedDigit())
                        .textFieldStyle(.roundedBorder)
                        .reviewInputOutline()
                        .focused($sequenceFieldFocused)
                        .onAppear { sequenceFieldFocused = true }
                        .onSubmit(applyFilenameSequence)
                    Text("Use leading zeros for width, as in 00001.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Reset") {
                            let digits = parsed?.digits ?? min(max(options.sequenceDigits, 1), 12)
                            sequenceDraft = String(repeating: "0", count: digits - 1) + "1"
                        }
                        Spacer()
                        Button("Set", action: applyFilenameSequence)
                            .buttonStyle(.borderedProminent)
                        .disabled(parsed == nil)
                    }
                }
                .padding(12)
                .frame(width: 242)
                .modifier(ReviewWindowSurface(color: ReviewTheme.sidebar))
            }
        }
    }

    private func applyFilenameSequence() {
        guard let parsed = IngestOptions.parseFilenameSequence(sequenceDraft) else { return }
        if sequenceDraft != options.filenameSequenceValue {
            var updated = options
            updated.sequenceStart = parsed.start
            updated.sequenceDigits = parsed.digits
            options = updated
        }
        editingSequence = false
    }

    private func variableMenu(_ names: [String], pattern: Binding<String>, offersNumbering: Bool = false) -> some View {
        Menu {
            if offersNumbering {
                Button("Number Files", action: numberFiles)
                Divider()
            }
            ForEach(names, id: \.self) { name in
                let token = "{\(name)}"
                Button("\(variableTitle(name)) · \(token)") { pattern.wrappedValue += token }
            }
        } label: {
            Label("Add Variable", systemImage: "curlybraces")
                .labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Add Variable")
    }

    private func variableTitle(_ name: String) -> String {
        switch name {
        case "folderslug": "Folder Slug"
        case "job": "Job Name"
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

private struct TransferMetadataTemplateEditor: View {
    private struct TemplateChoice: Identifiable {
        let id: TransferCaptionTemplateChoice
        let name: String
        let template: CaptionTemplate
        let layout: MetadataTemplateLayout
    }

    private let savePreset: (CaptionTemplate, MetadataTemplateLayout, String) throws -> CaptionTemplatePreset
    private let onUse: (TransferCaptionTemplateChoice, CaptionTemplate, MetadataTemplateLayout?) -> Void
    @State private var choices: [TemplateChoice]
    @State private var source: TemplateChoice
    @State private var replacement: TemplateChoice?
    @State private var editing: CaptionTemplateEditSession
    @State private var fieldLayout: MetadataTemplateLayout
    @State private var templateFieldsID = UUID()
    @State private var showingFields = false
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var presetError: String?
    @Environment(\.dismiss) private var dismiss

    init(
        selection: TransferCaptionTemplateChoice, current: CaptionTemplate, named: [CaptionTemplatePreset],
        job: CaptionTemplate, defaultLayout: MetadataTemplateLayout, overrideLayout: MetadataTemplateLayout?,
        savePreset: @escaping (CaptionTemplate, MetadataTemplateLayout, String) throws -> CaptionTemplatePreset,
        onUse: @escaping (TransferCaptionTemplateChoice, CaptionTemplate, MetadataTemplateLayout?) -> Void
    ) {
        let blank = TemplateChoice(id: .none, name: "Blank Template", template: CaptionTemplate(), layout: defaultLayout)
        var choices = [blank, TemplateChoice(id: .current, name: "Current Template", template: current, layout: defaultLayout)]
        choices += named.map { preset in
            TemplateChoice(id: .named(preset.id), name: preset.name, template: preset.template,
                           layout: preset.ingestLayout ?? defaultLayout)
        }
        if selection == .job {
            choices.append(TemplateChoice(id: .job, name: "Ingest Template", template: job,
                                          layout: overrideLayout ?? defaultLayout))
        }
        let initial = choices.first { $0.id == selection } ?? blank
        self.savePreset = savePreset
        self.onUse = onUse
        _choices = State(initialValue: choices)
        _source = State(initialValue: initial)
        _editing = State(initialValue: CaptionTemplateEditSession(saved: initial.template))
        _fieldLayout = State(initialValue: overrideLayout ?? initial.layout)
    }

    var body: some View {
        let draft = editing.draft
        let invalid = draft.validationError
        let useSavedTemplate = !editing.hasChanges && source.id != .job && source.id != .none
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ingest Metadata Preset").font(.title2.bold())
                Spacer()
                Button("Customize Fields…") { showingFields = true }
            }
            MetadataTemplateForm(template: $editing.draft, layout: fieldLayout, twoColumns: true)
                .id(templateFieldsID)
            if let invalid {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            } else if let presetError {
                Text(presetError).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack {
                MetadataTemplateSelector(name: source.name, edited: hasChanges) {
                    ForEach(choices) { choice in
                        Button(choice.name) {
                            if choice.id == source.id { return }
                            if (hasChanges || source.id == .job)
                                && (editing.differs(from: choice.template) || fieldLayout != choice.layout) {
                                replacement = choice
                            } else {
                                load(choice)
                            }
                        }
                    }
                }
                MetadataTemplateApplySummary(template: draft, layout: fieldLayout)
                Spacer()
                Button("Save Preset…") {
                    if case .named = source.id { presetName = source.name } else { presetName = "" }
                    presetError = nil
                    namingPreset = true
                }
                .disabled(invalid != nil)
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Use for Ingest") {
                    let layout = useSavedTemplate && fieldLayout == source.layout ? nil : fieldLayout
                    onUse(useSavedTemplate ? source.id : .job, draft, layout)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(invalid != nil)
            }
        }
        .padding(20)
        .frame(width: 570)
        .sheet(isPresented: $showingFields) {
            MetadataTemplateFieldChooser(layout: $fieldLayout, allowsReordering: true)
                .modifier(ReviewWindowSurface())
        }
        .alert("Replace Template Draft?", isPresented: Binding(
            get: { replacement != nil },
            set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { choice in
            Button("Keep Editing", role: .cancel) {}
            Button("Load Template", role: .destructive) { load(choice) }
        } message: { choice in
            Text("Loading \(choice.name) will replace the metadata edits for this ingest.")
        }
        .alert("Save Metadata Preset", isPresented: $namingPreset) {
            TextField("Preset Name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button(replacesSavedPreset ? "Replace" : "Save") { saveNamedPreset() }
                .disabled(trimmedPresetName.isEmpty)
        } message: {
            if replacesSavedPreset {
                Text("Replace the metadata settings in \(trimmedPresetName)?")
            }
        }
    }

    private var hasChanges: Bool {
        editing.hasChanges || fieldLayout != source.layout
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var replacesSavedPreset: Bool {
        choices.contains { choice in
            guard case .named = choice.id else { return false }
            return choice.name.caseInsensitiveCompare(trimmedPresetName) == .orderedSame
        }
    }

    private func load(_ choice: TemplateChoice) {
        source = choice
        editing = CaptionTemplateEditSession(saved: choice.template)
        fieldLayout = choice.layout
        templateFieldsID = UUID()
        presetError = nil
    }

    private func saveNamedPreset() {
        do {
            let preset = try savePreset(editing.draft, fieldLayout, trimmedPresetName)
            let choice = TemplateChoice(id: .named(preset.id), name: preset.name, template: preset.template,
                                        layout: preset.ingestLayout ?? fieldLayout)
            if let index = choices.firstIndex(where: { $0.id == choice.id }) {
                choices[index] = choice
            } else {
                choices.append(choice)
            }
            load(choice)
        } catch {
            presetError = error.localizedDescription
        }
    }
}
