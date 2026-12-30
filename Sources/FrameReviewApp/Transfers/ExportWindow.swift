import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

private struct ExportWindowRegistration: NSViewRepresentable {
    let workflow: ExportWorkflow

    func makeNSView(context: Context) -> Registration {
        let view = Registration()
        view.workflow = workflow
        return view
    }

    func updateNSView(_ view: Registration, context: Context) {}

    final class Registration: NSView {
        weak var workflow: ExportWorkflow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            window.tabbingMode = .disallowed
            workflow?.pickerWindow = window
            NotificationCenter.default.addObserver(self, selector: #selector(closing(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func closing(_ note: Notification) {
            if let window = note.object as? NSWindow { workflow?.windowClosed(window) }
        }
    }
}

struct ExportWindowView: View {
    let workspace: Workspace
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var editing: ExportDestination?
    @State private var choosingApp = false
    @State private var pendingAppPreset: (ExportNativePackage, ExportNativePackage.Preset)?
    @Environment(\.undoManager) private var undoManager
    @FocusState private var listFocused: Bool
    @Environment(\.reviewPalette) private var palette

    private var workflow: ExportWorkflow { workspace.exports }
    private var openingApp: Bool { workflow.openingApplication }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let draft = workflow.draft {
                destinationList(draft)
                    .disabled(!workflow.canChangeDestination)
                if let issue = draft.error {
                    Text(verbatim: issue).foregroundStyle(Color.reviewWarning).font(.callout)
                        .lineLimit(3).help(issue).textSelection(.enabled)
                }
                if draft.hasFileSelection {
                    let count = draft.eligibleCount
                    let excluded = draft.excludedIDs.count
                    Text(verbatim: "\(count) \(count == 1 ? "photo" : "photos")" +
                         (excluded == 0 ? "" : " · \(excluded) excluded by file type"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                if draft.remote != nil, let item = draft.destinations.selected, let plugin = item.nativePlugin, plugin != .openWebsite {
                    Text(item.movesOriginals ? "Save copies and companions in the preset folder. Originals stay on the server." :
                            "Choose where to keep the copies on this Mac. Originals stay on the server.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                footer(draft).disabled(openingApp && workflow.serverHandoff == nil)
            } else {
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                    .task {
                        guard workflow.draft == nil, workflow.pickerWindow?.isVisible == true else { return }
                        close()
                    }
            }
        }
        .padding(14)
        .frame(minWidth: 365, idealWidth: 420, maxWidth: 700, minHeight: 196, idealHeight: 332, maxHeight: 600)
        .background { ExportWindowRegistration(workflow: workflow).allowsHitTesting(false) }
        .windowFullScreenBehavior(.disabled)
        .windowDismissBehavior(workflow.isPreparing || workflow.serverHandoff != nil || (openingApp && workflow.draft?.destinations.selected?.movesOriginals == true)
                               ? .disabled : .automatic)
        .task(id: workflow.draft?.id) {
            guard workflow.draft != nil else { return }
            workflow.windowVisible = true
            listFocused = true
            await workflow.loadPlugins()
        }
        .sheet(item: $editing, onDismiss: { listFocused = true }) { destination in
            if let draft = workflow.draft {
                ExportDestinationSetup(item: destination, draft: draft, workspace: workspace)
            }
        }
        .sheet(item: Binding(get: { workflow.draft?.valuePrompt }, set: { workflow.draft?.valuePrompt = $0 })) { prompt in
            if let draft = workflow.draft {
                ExportValueSheet(prompt: prompt) { choice in
                    draft.valuePrompt = nil
                    draft.resolution = choice
                    send(draft)
                }
            }
        }
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.applicationBundle]) { result in
            defer { pendingAppPreset = nil }
            do {
                guard let draft = workflow.draft else { return }
                let url = try result.get()
                var item: ExportDestination
                if let (package, preset) = pendingAppPreset {
                    item = try package.destination(preset, application: url)
                } else { item = try ExportDestination.application(url) }
                item.name = draft.destinations.proposedName(item.name)
                editing = item
            }
            catch { if !isUserCancelledError(error) { workflow.draft?.error = error.localizedDescription } }
        }
        .fileDialogDefaultDirectory(URL(filePath: "/Applications", directoryHint: .isDirectory))
    }

    private func close() {
        guard !workflow.isPreparing, workflow.serverHandoff == nil else { return }
        if let window = workflow.pickerWindow { window.close() }
        else { dismissWindow(id: "export") }
    }

    @ViewBuilder private func destinationList(_ draft: ExportDraft) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(draft.destinations.items.enumerated()), id: \.element.id) { index, item in
                        let selected = draft.destinations.selection == item.id
                        let shortcut = ExportDestinationSlot(rawValue: index).flatMap {
                            workspace.shortcutLibrary.binding(for: $0.command)
                        }
                        Button {
                            listFocused = true
                            draft.chooseDestination(item.id)
                        } label: {
                            HStack(spacing: 9) {
                                ExportDestinationIcon(item: item)
                                Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                                    .layoutPriority(1)
                                Spacer(minLength: 2)
                                if let shortcut {
                                    Text(verbatim: shortcut.displayLabel).font(.callout)
                                        .foregroundStyle(selected ? palette.selectionText(focused: listFocused) : palette.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(selected ? palette.selectionText(focused: listFocused) : palette.primary)
                            .background(selected ? palette.selection(focused: listFocused) : .clear, in: .rect(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).focusable(false)
                        .keyboardShortcut(shortcut?.swiftUIShortcut)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("export-destination-\(item.id.uuidString)")
                        .id(item.id)
                    }
                    // A shortcut for an empty slot must clear the previous selection
                    // even when this picker is already open.
                    ForEach(ExportDestinationSlot.allCases.dropFirst(draft.destinations.items.count), id: \.self) { slot in
                        Button("") { draft.chooseDestination(nil) }
                            .keyboardShortcut(workspace.shortcutLibrary.binding(for: slot.command)?.swiftUIShortcut)
                            .focusable(false).accessibilityHidden(true).allowsHitTesting(false)
                            .frame(width: 0, height: 0).clipped()
                    }
                    if draft.destinations.items.isEmpty {
                        Text("Add a destination with +").foregroundStyle(.secondary)
                    } else if draft.destinations.selection == nil {
                        Text("Choose a destination or add one with +").foregroundStyle(.secondary)
                    }
                }
            }
            .focusable(interactions: .edit)
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard press.modifiers.intersection([.shift, .command, .control, .option]).isEmpty,
                      let next = draft.destinations.moving(by: press.key == .downArrow ? 1 : -1) else { return .ignored }
                if next != draft.destinations.selection { draft.chooseDestination(next) }
                return .handled
            }
            .onKeyPress(.escape) { close(); return .handled }
            .onChange(of: draft.destinations.selection, initial: true) { _, selection in
                if let selection { proxy.scrollTo(selection) }
            }
            .onChange(of: draft.destinations.items.map(\.id)) {
                if let selection = draft.destinations.selection { proxy.scrollTo(selection) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Export destinations")
        }
    }

    @ViewBuilder private func footer(_ draft: ExportDraft) -> some View {
        HStack(spacing: 12) {
            if let job = workflow.serverHandoff, let progress = job.progress {
                ProgressView(job.titleOverride ?? "Preparing copies…",
                             value: Double(progress.completed), total: Double(progress.total)).controlSize(.small)
                Button("Stop") { workspace.stopJob(job) }.disabled(!job.canStop)
            } else if case let .preparing(id, completed, total) = workflow.activity {
                let downloads = draft.remote == nil ? 0 : total / 2
                let label = completed < downloads ? "Downloading \(completed) of \(downloads)" :
                    "Preparing \(completed - downloads) of \(total - downloads)"
                ProgressView(workflow.waitingForMetadata ? "Saving metadata…" : label,
                             value: Double(completed), total: Double(total))
                    .controlSize(.small)
                Button("Stop") { Task { await workflow.stop(jobID: id) } }
                    .disabled(workflow.stoppingPreparation)
            } else if openingApp, draft.destinations.selected?.movesOriginals == true {
                if let count = workspace.dropJobStatus?.progress {
                    ProgressView("Moving photos…", value: Double(count.completed), total: Double(count.total))
                        .controlSize(.small)
                } else {
                    ProgressView("Preparing move…").controlSize(.small)
                }
            } else {
                let item = draft.destinations.selected
                HStack(spacing: 6) {
                    addMenu(draft)
                    Button {
                        workspace.removeExportDestination(from: draft, undoManager: undoManager ?? workflow.pickerWindow?.undoManager)
                        listFocused = true
                    } label: {
                        Label("Remove Destination", systemImage: "minus")
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .disabled(item == nil).help("Remove Destination")
                    .commandOption(.removeDestination)
                    Button { editing = item.flatMap(draft.itemForSetup) } label: {
                        Label("Edit Destination", systemImage: "pencil")
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .disabled(!draft.canEditSelectedDestination)
                    .help("Edit Destination")
                    .commandOption(.editDestination)
                    exportOptions(draft)
                }
                Spacer(minLength: 0)
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction).labelStyle(.titleOnly)
                    .buttonStyle(.bordered)
                let title = switch item?.nativePlugin {
                case .openWebsite: "Open Website"
                case .openInApplication where item?.needsApplication == true: "Choose Application…"
                case nil where item?.target == .sftp: draft.canEditSelectedDestination ? "Set Up SFTP…" : "Setup Guide…"
                case nil: "Export"
                case .openInApplication, .captureOneCatalog:
                    if draft.remote != nil { item?.movesOriginals == true ? "Save and Open" : "Save Copies…" }
                    else { item?.movesOriginals == true ? "Move and Open" : "Open" }
                }
                let filtersPhotos = !draft.excludedIDs.isEmpty && item?.needsApplication != true
                Button(filtersPhotos ? "\(title) \(draft.eligibleCount)" : title) { send(draft) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).labelStyle(.titleOnly)
                    .disabled(item == nil || !workflow.canPerformJobAction ||
                              (item?.needsApplication != true && draft.eligibleCount == 0) ||
                              (item?.target == .sftp && workflow.loadingPlugins) ||
                              (item?.movesOriginals == true && (workflow.loadingPlugins || draft.destinationFolder == nil)) ||
                              (item?.plugin != nil && (workflow.loadingPlugins || !draft.canStart)) ||
                              (item?.nativePackage.map { workflow.loadingPlugins || !draft.nativePackages.contains($0) } ?? false))
            }
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly)
    }

    private func send(_ draft: ExportDraft) {
        guard let item = draft.destinations.selected else { return }
        let excluded = draft.excludedIDs
        if item.target == .sftp {
            if let setup = draft.itemForSetup(item) { editing = setup }
            else { workspace.openExportPluginSource() }
        } else if item.needsApplication {
            editing = item
        } else if item.plugin != nil {
            workspace.saveDestinations(draft)
            workspace.startExport(draft, excluding: excluded)
        } else if !openingApp {
            draft.error = nil
            workflow.openingApplication = true
            // Reserve the chosen originals before the next editor event.
            Task.immediate { @MainActor in
                defer {
                    workflow.openingApplication = false
                    if !workflow.windowVisible, workflow.draft === draft { workflow.draft = nil }
                    draft.resolution = .init()
                }
                do {
                    try await workspace.sendToApplication(draft, excluding: excluded)
                    guard workflow.draft === draft else { return }
                    workspace.saveDestinations(draft)
                    close()
                } catch let prompt as ExportValuePrompt {
                    draft.valuePrompt = prompt
                } catch is CancellationError {
                    return
                } catch {
                    draft.error = error.localizedDescription
                }
            }
        }
    }

    private func addMenu(_ draft: ExportDraft) -> some View {
        Menu("Add Destination", systemImage: "plus") {
            ForEach(NativeExportPlugin.allCases) { plugin in
                switch plugin {
                case .openInApplication:
                    Button("\(plugin.title)…") {
                        pendingAppPreset = nil
                        choosingApp = true
                    }
                case .captureOneCatalog:
                    Button("\(plugin.title)…") {
                        var item = plugin.preset(preferences: nil)
                        item.catalogName = "{folder}"
                        item.catalogBehavior = .addOrCreate
                        editNewDestination(item, in: draft)
                    }
                case .openWebsite:
                    Menu(plugin.title) {
                        ForEach(ExportDestinations.bundledWebsites, id: \.name) { item in
                            Button("\(item.name)…") { editNewDestination(item, in: draft) }
                        }
                        Button("Custom Website…") { editNewDestination(plugin.preset(preferences: nil), in: draft) }
                    }
                }
            }
            Divider()
            ForEach(draft.nativePackages) { package in
                Menu(package.displayName) {
                    ForEach(package.presets, id: \.name) { preset in
                        Button(preset.name) {
                            if package.action == .openInApplication {
                                pendingAppPreset = (package, preset)
                                choosingApp = true
                            } else {
                                do {
                                    var item = try package.destination(preset)
                                    item.name = draft.destinations.proposedName(item.name)
                                    editing = item
                                } catch { draft.error = error.localizedDescription }
                            }
                        }
                    }
                }
            }
            ForEach(draft.plugins) { plugin in
                Button(plugin.descriptor.displayName) {
                    let settings = ExportDestination.Plugin(descriptor: plugin.descriptor,
                                                            embedSavedXMP: workspace.preferences.metadataWriteMode.embedsDevelopedImage)
                    editing = ExportDestination(name: draft.destinations.proposedName(plugin.descriptor.displayName),
                                                target: .plugin(settings))
                }
            }
            if !draft.plugins.isEmpty || !draft.nativePackages.isEmpty { Divider() }
            Button("Duplicate Destination…") {
                if let item = draft.destinations.selected.flatMap(draft.itemForSetup) {
                    editing = draft.destinations.duplicate(item)
                }
            }
            .disabled(!draft.canEditSelectedDestination)
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Add Destination")
        .commandOption(.addDestination)
    }

    private func editNewDestination(_ destination: ExportDestination, in draft: ExportDraft) {
        var item = destination
        item.name = draft.destinations.proposedName(item.name)
        editing = item
    }

    private func exportOptions(_ draft: ExportDraft) -> some View {
        Menu("Export Options", systemImage: "ellipsis.circle") {
            Button("Move Destination Up") { reorderDestination(draft, by: -1) }
                .disabled(!workflow.canChangeDestination || !draft.destinations.canReorderSelection(by: -1))
            Button("Move Destination Down") { reorderDestination(draft, by: 1) }
                .disabled(!workflow.canChangeDestination || !draft.destinations.canReorderSelection(by: 1))
            Divider()
            Button("Open Plugins Folder…", action: revealExporters)
            Button("Reload Plugins") { Task { await workflow.loadPlugins() } }.disabled(workflow.loadingPlugins)
            if !draft.pluginIssues.isEmpty {
                Menu("Plugin Issues") {
                    ForEach(draft.pluginIssues, id: \.self) { Text(verbatim: $0) }
                }
            }
            Button(ShortcutCommand.customizeExportPlugins.title, action: workspace.openExportPluginSource)
            Button("Copy Plugin Instructions for an Agent") {
                do {
                    guard let guide = ExportProtocol.pluginGuideURL else { throw CocoaError(.fileReadNoSuchFile) }
                    let text = try String(contentsOf: guide, encoding: .utf8)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } catch { draft.error = error.localizedDescription }
            }
            Divider()
            Button("Recent Exports") { workspace.openJobLog(workflow: .export) }
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Export Options")
        .commandOption(.exportOptions)
        .accessibilityIdentifier("export-options")
    }

    private func reorderDestination(_ draft: ExportDraft, by offset: Int) {
        guard workflow.draft === draft, workflow.canChangeDestination else { return }
        draft.destinations.reorderSelection(by: offset)
        workspace.saveDestinations(draft)
        listFocused = true
    }

    private func revealExporters() {
        do {
            let directory = try ExportPluginRunner.scriptsDirectory()
            if FileManager.default.fileExists(atPath: directory.path) {
                NSWorkspace.shared.open(directory)
            } else {
                NSWorkspace.shared.open(directory.deletingLastPathComponent())
                workflow.draft?.error = "Create “\(directory.lastPathComponent)” in this folder for your plugins."
            }
        } catch { workflow.draft?.error = error.localizedDescription }
    }
}

struct JobLogExportDetails: View {
    let workspace: Workspace
    let jobID: UUID
    let isSelected: @MainActor () -> Bool
    @State private var loadError: String?
    @State private var composing = false

    private var workflow: ExportWorkflow { workspace.exports }
    private var record: ExportJobRecord? { workflow.record(for: jobID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let record {
                Text(verbatim: record.exporterName)
                    .font(.headline)
                Text(verbatim: record.deliveryFolder)
                    .lineLimit(1).truncationMode(.middle).help(record.deliveryFolder)
                    .textSelection(.enabled)
                Text("\(record.accepted) of \(record.manifest.captures.count) accepted")
                    .monospacedDigit().foregroundStyle(.secondary)
                stateNote(record)
                if record.hasConfirmedDelivery, let values = record.values, !values.isEmpty {
                    DisclosureGroup("Results") {
                        ForEach(values.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: values[key] ?? "").textSelection(.enabled)
                        }
                    }
                }
                DisclosureGroup("Photo Results") { photoResults(record) }
                actions(record)
                if record.draftStatus == .saved {
                    Text("Saved to iCloud Drafts").foregroundStyle(.secondary)
                } else if record.draftStatus != nil {
                    Text("Check iCloud Drafts for this link.").foregroundStyle(.secondary)
                }
            } else if let loadError {
                Text(verbatim: loadError).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading Export Result")
            }
            if let error = workflow.jobError(for: jobID) {
                Text(verbatim: error).foregroundStyle(Color.reviewWarning).textSelection(.enabled)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .task(id: jobID) {
            guard record == nil else { return }
            loadError = nil
            do { try await workflow.loadRecord(jobID) }
            catch {
                guard !Task.isCancelled, isSelected() else { return }
                loadError = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func stateNote(_ record: ExportJobRecord) -> some View {
        if workflow.activity?.jobID != record.id {
            let status = JobStatus.exportOutcome(record).terminalOutcome
            if status.phase != .done {
                Text(status.phase.title).foregroundStyle(status.phase == .stopped ? Color.secondary : .reviewWarning)
            }
        }
        if let message = record.failureReason { Text(verbatim: message).foregroundStyle(Color.reviewWarning) }
    }

    private func photoResults(_ record: ExportJobRecord) -> some View {
        let outcomes = Dictionary(uniqueKeysWithValues: record.outcomes.map { ($0.id, $0) })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                ForEach(record.manifest.captures, id: \.id) { capture in
                    let outcome = outcomes[capture.id]
                    let filename = capture.displayFilename ?? "Photo"
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: filename)
                            Spacer()
                            Text(photoResultTitle(record.outcome(for: outcome))).foregroundStyle(.secondary)
                        }
                        if let identifier = outcome?.outputIdentifier, identifier != filename {
                            Text(verbatim: identifier).font(.caption).foregroundStyle(.secondary)
                        }
                        if let message = outcome?.message {
                            Text(verbatim: message).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func photoResultTitle(_ outcome: OperationOutcome) -> String {
        switch outcome {
        case .verified: "Exported"
        case .failed: "Failed"
        case .uncertain: "Unconfirmed"
        case .unattempted: "Not attempted"
        }
    }

    private func actions(_ record: ExportJobRecord) -> some View {
        HStack {
            if record.hasConfirmedDelivery, let link = record.galleryURL, let url = URL(string: link) {
                Button("Open Gallery") {
                    if isSelected() { NSWorkspace.shared.open(url) }
                }
            }
            if record.hasConfirmedDelivery, let path = record.catalogPath {
                Button("Reveal Catalog") {
                    if isSelected() { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)]) }
                }
            }
            let links = record.finishedLinks
            if !links.isEmpty {
                Button(links.count == 1 ? "Copy Link" : "Copy Links", systemImage: "link") {
                    guard isSelected() else { return }
                    if workflow.copyLinks(links.joined(separator: "\n")) {
                        let message = links.count == 1 ? "Link copied" : "\(links.count) links copied"
                        workflow.copiedStatus = (message, record.id, links.count == 1)
                        workspace.postReviewStatus(message)
                    }
                }
                if let link = record.finishedLink, ExportEmailRequest.helper != nil {
                    Button("Draft Email…") {
                        if isSelected() { composing = true }
                    }
                    .disabled(record.draftStatus != nil)
                    .sheet(isPresented: $composing) {
                        ExportEmailSheet(workflow: workflow, record: record, link: link)
                    }
                }
            }
            Spacer()
            if let activity = workflow.activity, workflow.activeCommandID == record.commandID {
                if case .sending(_, true) = activity {
                    Text("Stop requested").foregroundStyle(.secondary)
                } else {
                    Button("Stop") {
                        guard isSelected() else { return }
                        Task { await workflow.stop(jobID: record.commandID) }
                    }
                }
            }
        }
    }
}
