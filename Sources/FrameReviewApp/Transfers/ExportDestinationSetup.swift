import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

/// All edits happen on a separate draft so cancelling never changes the active preset.
struct ExportDestinationSetup: View {
    let draft: ExportDraft
    let workspace: Workspace
    @State private var item: ExportDestination
    @State private var form: ExportDraft
    @State private var choosingFile = false
    @State private var choosingApp = false
    @State private var installedApps: [URL] = []
    @State private var folderEnabled = false
    @State private var renameEnabled = false
    @Environment(\.dismiss) private var dismiss

    init(item: ExportDestination, draft: ExportDraft, workspace: Workspace) {
        self.draft = draft
        self.workspace = workspace
        var initial = item
        if let old = item.nativePackage,
           let current = draft.nativePackages.first(where: { $0.id == old.id && $0.action == old.action }) {
            initial.nativePackage = current
        }
        _item = State(initialValue: initial)
        let setup = ExportDraft(source: draft.source, captures: Array(draft.captures.prefix(1)),
                                namingDate: draft.namingDate, namingTimeZone: draft.namingTimeZone)
        setup.plugins = draft.plugins
        if let move = item.applicationMove { setup.restore(move) }
        if let settings = item.plugin {
            // A duplicate has a fresh ID but already carries a complete configuration.
            if !settings.destination.isEmpty {
                setup.restore(settings)
            } else {
                setup.select(settings.descriptor.identifier)
                setup.embedSavedXMP = settings.embedSavedXMP
            }
        }
        let descriptor = setup.plugin?.descriptor
        if let direct = descriptor?.directDestination {
            _folderEnabled = State(initialValue: setup.destinationText != direct)
        } else if let key = descriptor?.options.first(where: { $0.kind == .subfolder })?.key {
            _folderEnabled = State(initialValue: setup.options[key] != nil)
        } else {
            _folderEnabled = State(initialValue: !setup.subfolderPattern.isEmpty)
        }
        _renameEnabled = State(initialValue: !setup.filenamePattern.isEmpty)
        _form = State(initialValue: setup)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                TextField("Name", text: $item.name)
                    .accessibilityIdentifier("exportDestinationName")
                switch item.nativePlugin {
                case .openInApplication:
                    applicationOptions
                case .captureOneCatalog:
                    fileChoices
                    ExportPatternField(title: "Catalog", text: Binding(
                        get: { item.catalogName ?? "" },
                        set: { item.catalogName = $0; item.catalogBehavior = item.catalogBehavior ?? .ask }
                    ), placeholder: "{folder}")
                    Picker("Catalog action", selection: Binding(
                        get: { item.catalogBehavior ?? .ask }, set: { item.catalogBehavior = $0 }
                    )) {
                        Text("Add or Create").tag(CatalogBehavior.addOrCreate)
                        Text("Ask Every Time").tag(CatalogBehavior.ask)
                    }
                    groupingOptions
                case .openWebsite:
                    TextField("Upload URL", text: Binding(
                        get: { item.websiteAddress ?? "" },
                        set: { item.target = .website($0) }
                    ))
                case nil:
                    if let descriptor = form.plugin?.descriptor {
                        pluginOptions(descriptor)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(minHeight: formHeight)
            if let error = form.error {
                Text(verbatim: error).foregroundStyle(Color.reviewWarning).font(.callout)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(item.needsApplication)
            }
        }
        .padding(16)
        .frame(minWidth: 430, idealWidth: 470)
        .modifier(ReviewWindowSurface(panel: true))
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: choosingApp
                      ? [.applicationBundle] : [.folder]) { result in
            do {
                let url = try result.get()
                if choosingApp {
                    try item.changeApplication(to: url)
                    form.error = nil
                } else { try form.setDestinationFolder(url) }
            }
            catch { if !isUserCancelledError(error) { form.error = error.localizedDescription } }
        }
        .fileDialogDefaultDirectory(choosingApp ? URL(filePath: "/Applications") : nil)
    }

    private var formHeight: CGFloat {
        if item.nativePlugin == .openWebsite { return 110 }
        let naming = form.exportNaming(for: item)
        let extras = (item.client != nil || naming.usesClient ? 40 : 0) + (naming.canGroup ? 40 : 0)
        if item.movesOriginals {
            return CGFloat(306 + extras + (folderEnabled ? 40 : 0) + (draft.remote == nil ? 0 : 36))
        }
        guard let plugin = form.plugin else { return item.nativePlugin == .captureOneCatalog ? CGFloat(202 + extras) : 165 }
        let metadata = (plugin.descriptor.requestedFields ?? []).isEmpty ? 0 : 46
        let link = plugin.descriptor.providesShareURL == true ? 40 : 0
        return min(520, CGFloat(322 + extras + metadata + link + 40 * plugin.descriptor.options.count))
    }

    @ViewBuilder private var groupingOptions: some View {
        if item.client != nil || form.exportNaming(for: item).usesClient {
            TextField("Client", text: Binding(get: { item.client ?? "" }, set: { item.client = $0 }))
        }
        if form.exportNaming(for: item).canGroup {
            Picker("Mixed values", selection: Binding(get: { item.mixedValues ?? .ask }, set: { item.mixedValues = $0 })) {
                Text("Ask Once").tag(ExportMixedValues.ask)
                Text("Separate Destinations").tag(ExportMixedValues.separate)
            }
        }
    }

    @ViewBuilder private var applicationOptions: some View {
        @Bindable var options = form
        LabeledContent("App") {
            Menu(item.needsApplication ? "Choose Application…" : item.applicationName ?? "Choose Application…") {
                ForEach(installedApps, id: \.self) { url in
                    Button(ExternalEditorSelection(url: url).displayName) {
                        do {
                            try item.changeApplication(to: url)
                            form.error = nil
                        } catch { form.error = error.localizedDescription }
                    }
                }
                Divider()
                Button("Other Application…") { choosingApp = true; choosingFile = true }
            }
            .task(id: item.files) {
                guard let capture = draft.captures.first else { return }
                let files = (item.files ?? .primaryOriginal).files(for: capture)
                guard let first = files.first else { installedApps = []; return }
                let workspace = NSWorkspace.shared
                func applications(_ file: PhotoFile) -> [URL] {
                    if draft.remote != nil, let type = UTType(filenameExtension: file.url.pathExtension) {
                        return workspace.urlsForApplications(toOpen: type)
                    }
                    return workspace.urlsForApplications(toOpen: file.url)
                }
                let candidates = files.dropFirst().reduce(Set(applications(first))) {
                    $0.intersection(applications($1))
                }
                installedApps = candidates.filter { ExternalEditorSelection(url: $0).availableURL != nil }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }
        }
        Picker("Action", selection: Binding(
            get: { item.movesOriginals ? ApplicationFileAction.moveAndOpen : .openInPlace },
            set: { mode in
                item.applicationMove = mode == .moveAndOpen ? .init() : nil
                form.error = nil
            }
        )) {
            Text(draft.remote == nil ? "Open in Place" : "Choose Copy Folder Each Time").tag(ApplicationFileAction.openInPlace)
            Text(draft.remote == nil ? "Move and Open" : "Save and Open").tag(ApplicationFileAction.moveAndOpen)
        }
        fileChoices
        if item.movesOriginals {
            folderChoice(draft.remote == nil ? "Move to" : "Copy to")
            optionalPattern("Subfolder", text: $options.subfolderPattern)
            groupingOptions
            Text(draft.remote == nil ? "Paired images and \(MetadataReadOrder.Source.sidecar.title) files move together." :
                 "Copies include paired images and \(MetadataReadOrder.Source.sidecar.title) files. This preset moves source files when used in a local folder.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func folderChoice(_ title: String) -> some View {
        LabeledContent(title) {
            if let url = form.destinationFolder?.url {
                Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 196, alignment: .trailing).help(url.path)
            }
            Button("Choose…") { choosingApp = false; choosingFile = true }
        }
    }

    private var fileChoices: some View {
        Picker(item.nativePlugin == .openInApplication ? "Open" : "Files", selection: Binding(
            get: { item.files ?? .primaryOriginal }, set: { item.files = $0 }
        )) {
            ForEach(ExternalEditorFiles.allCases) { files in Text(files.title).tag(files) }
        }
    }

    @ViewBuilder private func pluginOptions(_ descriptor: ExportPluginDescriptor) -> some View {
        @Bindable var options = form
        LabeledContent("Plugin", value: descriptor.displayName)
        if descriptor.effectiveDestinationKind == .folder {
            folderChoice(descriptor.destinationLabel)
            if descriptor.protocolVersion == 2 {
                optionalPattern("Subfolder", text: $options.subfolderPattern)
            }
        } else if let direct = descriptor.directDestination {
            optionalPattern(descriptor.destinationLabel, text: $options.destinationText, off: direct)
            if !folderEnabled && form.expectsShareURL {
                Text("One public link per file in \(direct)").foregroundStyle(.secondary)
            }
        } else if descriptor.protocolVersion == 2 {
            ExportPatternField(title: descriptor.destinationLabel, text: $options.destinationText)
        } else {
            TextField(descriptor.destinationLabel, text: $options.destinationText)
        }
        ForEach(descriptor.options, id: \.key) { option in
            optionField(option, draft: form)
        }
        if form.expectsShareURL {
            Toggle("Copy link automatically", isOn: Binding(
                get: { item.copyLinkAutomatically == true }, set: { item.copyLinkAutomatically = $0 }
            ))
        }
        fileTypeOptions(descriptor.availableTypes)
        if form.fileTypes.offersSavedJPEGEmbedding {
            Toggle("Embed saved XMP in JPEGs", isOn: $options.embedSavedXMP)
        }
        optionalPattern("Rename files", text: $options.filenamePattern, filename: true)
        groupingOptions
        if let requested = descriptor.requestedFields, !requested.isEmpty {
            DisclosureGroup("Share metadata") {
                ForEach(requested, id: \.self) { field in
                    Toggle(field.title, isOn: Binding(get: { form.enabledFields.contains(field) }, set: { enabled in
                        if enabled { form.enabledFields.insert(field) } else { form.enabledFields.remove(field) }
                    }))
                }
            }
        }
    }

    private func fileTypeOptions(_ available: Set<ExportFileType>) -> some View {
        LabeledContent("Files") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(ExportFileType.allCases.filter(available.contains), id: \.self) { type in
                    Toggle(type.title, isOn: Binding(
                        get: { form.fileTypes.contains(type) },
                        set: { enabled in
                            if enabled { form.fileTypes.insert(type) } else { form.fileTypes.remove(type) }
                            form.error = nil
                        }
                    )).toggleStyle(.checkbox).disabled(available.count == 1)
                }
            }
        }
    }

    @ViewBuilder private func optionalPattern(_ label: String, text: Binding<String>, off: String = "",
                                              filename: Bool = false) -> some View {
        let enabled = filename ? $renameEnabled : $folderEnabled
        Toggle(label, isOn: Binding(get: { enabled.wrappedValue }, set: { on in
            enabled.wrappedValue = on
            if !on, !filename, let option = form.plugin?.descriptor.options.first(where: { $0.noShareValue != nil }),
               let value = option.noShareValue {
                form.options[option.key] = .text(value)
            }
            text.wrappedValue = on ? (filename ? "{original}" : "{folder}") : off
        }))
        if enabled.wrappedValue {
            ExportPatternField(title: filename ? "Filename" : "Folder name", text: text, filename: filename)
        }
    }

    private func save() {
        guard workspace.exports.draft === draft, !workspace.exports.isWorking else { return }
        do {
            if let descriptor = form.plugin?.descriptor {
                if renameEnabled && form.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw HandoffAdmissionError(reason: "Enter a filename pattern.")
                }
                if folderEnabled {
                    let name: String
                    if let direct = descriptor.directDestination {
                        name = form.destinationText == direct ? "" : form.destinationText
                    } else if let key = descriptor.options.first(where: { $0.kind == .subfolder })?.key,
                              case let .text(pattern) = form.options[key] {
                        name = pattern
                    } else { name = form.subfolderPattern }
                    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw HandoffAdmissionError(reason: "Enter a folder name.")
                    }
                }
            }
            if item.movesOriginals {
                if folderEnabled && form.subfolderPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw HandoffAdmissionError(reason: "Enter a folder name.")
                }
                item.applicationMove = try form.applicationMoveSettings(for: item)
            }
            if item.plugin != nil { item.target = .plugin(try form.pluginSettings()) }
            try draft.destinations.put(item)
            draft.chooseDestination(item.id)
            workspace.saveDestinations(draft)
            dismiss()
        } catch { form.error = error.localizedDescription }
    }

    @ViewBuilder private func optionField(_ option: ExportOptionDefinition, draft: ExportDraft) -> some View {
        let text = Binding<String>(get: {
            if case let .text(value) = draft.options[option.key] { return value }
            return ""
        }, set: { draft.options[option.key] = $0.isEmpty ? nil : .text($0) })
        switch option.kind {
        case .subfolder:
            optionalPattern(option.label, text: text)
        case .text:
            if option.allowsVariables == true {
                ExportPatternField(title: option.label, text: text)
            } else {
                TextField(option.label, text: text).textFieldStyle(.roundedBorder)
            }
        case .boolean:
            Toggle(option.label, isOn: Binding(get: { draft.options[option.key] == .flag(true) },
                                               set: { draft.options[option.key] = .flag($0) }))
                .toggleStyle(.checkbox)
        case .choice:
            Picker(option.label, selection: text) {
                Text("Choose…").tag("")
                ForEach(option.choices ?? [], id: \.self) { Text(verbatim: $0).tag($0) }
            }
        }
    }
}

private extension ExportFileType {
    var title: String {
        switch self {
        case .jpeg: "\(MetadataReadOrder.Source.developedImage.title) (JPEG)"
        case .raw: MetadataReadOrder.Source.raw.title
        case .xmp: MetadataReadOrder.Source.sidecar.title
        case .otherRaster: "\(MetadataReadOrder.Source.developedImage.title) (other formats)"
        case .adjustment: "ACR"
        case .audio: "Audio"
        }
    }
}
