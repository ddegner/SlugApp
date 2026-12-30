import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ShortcutSettingsView: View {
    let library: ShortcutLibrary

    @State private var selectedPresetID: String?
    @State private var search = ""
    @FocusState private var searchHasFocus: Bool
    @State private var recording: ShortcutTarget?
    @State private var prompt: Prompt?
    @State private var nameRequest: NameRequest?
    @State private var fileDialogs = ShortcutSettingsFileDialogs()
    @State private var importTask: Task<Void, Never>?
    @State private var status: Status?

    private var isFileOperationActive: Bool {
        fileDialogs.isActive || importTask != nil
    }

    private var preset: ShortcutPreset {
        library.presets.first { $0.id == selectedPresetID } ?? library.activePreset
    }

    var body: some View {
        attachFileDialogs(content)
    }

    private var content: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                profileControls
                TextField("Search commands or shortcuts", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
                    .focused($searchHasFocus)
                    .accessibilityLabel("Search keyboard shortcuts")
                    .commandOption(.shortcutSearch)
            }
            .padding([.horizontal, .top], 20)

            let groups = ShortcutCommandGroup.matching(search, in: preset)
            if groups.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SettingsForm {
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.commands, id: \.self) { command in
                                shortcutRow(command, in: preset)
                            }
                        }
                    }
                }
                .accessibilityLabel("Shortcut commands")
            }

            fileControls
        }
        .background {
            WindowKeyHandler(isEnabled: recording != nil, onKeyDown: captureKey, onDeactivate: { recording = nil })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: searchHasFocus) { _, hasFocus in
            if hasFocus { recording = nil }
        }
        .onDisappear {
            recording = nil
            importTask?.cancel()
            importTask = nil
        }
        .sheet(item: $nameRequest) { request in
            ShortcutSetNameSheet(request: request) { name in
                switch request.action {
                case .duplicate:
                    let copy = try library.duplicatePreset(request.presetID, name: name)
                    selectedPresetID = copy.id
                    status = Status(message: "Created \(copy.name). Choose Use Set to activate it.")
                case .rename:
                    try library.renamePreset(request.presetID, name: name)
                }
            }
            .modifier(ReviewWindowSurface())
        }
        .alert(prompt?.title ?? "", item: $prompt) { request in
            Button("Cancel", role: .cancel) {}
            switch request {
            case .replace(let assignment, let conflict):
                Button("Replace Shortcut", role: .destructive) { assign(assignment, replacing: conflict.commands) }
            case .reset(let id, _, _):
                Button("Reset Set", role: .destructive) {
                    updateLibrary { try library.resetPreset(id) }
                }
            case .delete(let id, _):
                Button("Delete Set", role: .destructive) {
                    updateLibrary {
                        try library.deletePreset(id)
                        selectedPresetID = library.activePresetID
                    }
                }
            }
        } message: { request in
            Text(request.message)
        }
    }

    private var profileControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Picker(selection: Binding(get: { preset.id }, set: { id in
                    recording = nil
                    status = nil
                    selectedPresetID = id
                })) {
                    ForEach(library.presets, id: \.id) { choice in
                        Text(choice.name).tag(choice.id)
                    }
                } label: {
                    Text(CommandOption.shortcutSet.title).font(.headline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .commandOption(.shortcutSet)

                Button("Use Set") {
                    recording = nil
                    updateLibrary {
                        try library.selectPreset(preset.id)
                        status = Status(message: "Using \(preset.name).")
                    }
                }
                .disabled(preset.id == library.activePresetID)

                Menu("Manage Sets") {
                    Button("Duplicate Set…") { requestName(.duplicate) }
                    Button("Rename Set…") { requestName(.rename) }
                        .disabled(preset.isBuiltIn)
                    Button("Reset Set…") {
                        recording = nil
                        let baseName = library.presets.first { $0.id == preset.basePresetID }?.name ?? ShortcutPreset.defaultName
                        prompt = .reset(id: preset.id, name: preset.name, baseName: baseName)
                    }
                    .disabled(!preset.canReset)
                    Divider()
                    Button("Delete Set…", role: .destructive) {
                        recording = nil
                        prompt = .delete(id: preset.id, name: preset.name)
                    }
                    .disabled(preset.isBuiltIn)
                }
                .fixedSize()
            }
            .disabled(library.loadError != nil)

            HStack {
                if preset.id == library.activePresetID {
                    Text("This set is active.")
                } else {
                    Text("Using \(library.activePreset.name)")
                }
                Spacer(minLength: 8)
                if preset.isBuiltIn {
                    Text("Duplicate this set to edit its shortcuts.")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func shortcutRow(_ command: ShortcutCommand, in preset: ShortcutPreset) -> some View {
        let chord = preset.bindings[command]
        let title = command.searchVocabulary.title
        let isRecording = recording?.command == command && recording?.presetID == preset.id

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(command.shortcutScopeTitle(in: preset.bindings))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            if preset.isBuiltIn || library.loadError != nil {
                ShortcutBindingLabel(chord: chord)
            } else {
                Button {
                    if isRecording {
                        recording = nil
                    } else {
                        searchHasFocus = false
                        status = nil
                        recording = ShortcutTarget(command: command, presetID: preset.id)
                    }
                } label: {
                    if isRecording {
                        Text("Press Shortcut…")
                    } else {
                        ShortcutBindingLabel(chord: chord)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(isRecording ? "Recording \(title)" : "Record Shortcut for \(title)")
                .accessibilityValue(chord?.displayLabel ?? "Unassigned")
                .help(isRecording ? "Press Escape to cancel." : "Record a shortcut for \(title).")

                Menu("Manage Shortcut for \(title)", systemImage: "ellipsis.circle") {
                    Button("Clear Shortcut") {
                        recording = nil
                        updateLibrary { try library.setBinding(nil, for: command, in: preset.id) }
                    }
                    .disabled(chord == nil)
                    Button("Reset Shortcut") {
                        recording = nil
                        assign(Assignment(target: ShortcutTarget(command: command, presetID: preset.id), change: .reset))
                    }
                }
                .labelStyle(.iconOnly)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Manage the shortcut for \(title)")
            }
        }
    }

    private var fileControls: some View {
        SettingsFooter {
            Button("Import…", action: importSet)
                .disabled(library.loadError != nil)
                .help("Import a shortcut set without activating it.")
                .commandOption(.importSet)
            Button("Export Active Set…", action: exportActiveSet)
                .help("Export \(library.activePreset.name) as a shortcut set.")
                .commandOption(.exportSet)
            Spacer(minLength: 8)
            if let error = library.loadError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(error)
            } else if let status {
                Text(status.message)
                    .font(.caption)
                    .foregroundStyle(status.isError ? Color.red : Color.secondary)
                    .lineLimit(2)
                    .help(status.message)
            }
        }
        .disabled(isFileOperationActive)
    }

    private func requestName(_ action: NameRequest.Action) {
        recording = nil
        nameRequest = NameRequest(action: action, presetID: preset.id, previousName: preset.name)
    }

    private func captureKey(_ event: NSEvent) -> Bool {
        guard let recording else { return false }
        guard !event.isARepeat else { return true }
        if event.keyCode == 53 {
            self.recording = nil
            return true
        }
        guard let chord = ShortcutChord(event: event) else {
            status = Status(message: "Choose a key or key combination. Escape cancels recording.", isError: true)
            return true
        }

        assign(Assignment(target: recording, change: .record(chord)))
        return true
    }

    private func assign(_ assignment: Assignment, replacing approvedConflicts: [ShortcutCommand] = []) {
        status = nil
        let target = assignment.target
        do {
            switch assignment.change {
            case .record(let chord):
                try library.setBinding(chord, for: target.command, in: target.presetID, replacing: approvedConflicts)
            case .reset:
                try library.resetBinding(for: target.command, in: target.presetID, replacing: approvedConflicts)
            }
            recording = nil
        } catch ShortcutLibraryError.conflict(let conflict) {
            recording = nil
            if approvedConflicts.isEmpty {
                prompt = .replace(assignment, conflict)
            } else {
                status = Status(message: conflict.message, isError: true)
            }
        } catch {
            status = Status(message: error.localizedDescription, isError: true)
        }
    }

    @discardableResult
    private func updateLibrary(_ operation: () throws -> Void) -> Bool {
        status = nil
        do {
            try operation()
            return true
        } catch {
            status = Status(message: error.localizedDescription, isError: true)
            return false
        }
    }

    private func attachFileDialogs<Content: View>(_ view: Content) -> some View {
        view
            .fileImporter(isPresented: $fileDialogs.showsImportPanel, allowedContentTypes: [.json]) { result in
                handleImport(result)
            }
            .fileDialogConfirmationLabel("Import")
            .fileDialogMessage("Import Shortcut Set")
            .fileExporter(
                isPresented: $fileDialogs.showsExportPanel,
                document: fileDialogs.pendingExport?.document,
                contentTypes: [.json],
                defaultFilename: fileDialogs.pendingExport?.filename
            ) { result in
                handleExport(result)
            } onCancellation: {
                fileDialogs.cancelExport()
            }
            .fileDialogConfirmationLabel("Export")
            .fileDialogMessage("Export Active Shortcut Set")
    }

    private func importSet() {
        guard !isFileOperationActive else { return }
        recording = nil
        status = nil
        fileDialogs.beginImport()
    }

    private func exportActiveSet() {
        guard !isFileOperationActive else { return }
        recording = nil
        status = nil
        do {
            try fileDialogs.beginExport(for: library.activePreset, in: library)
        } catch {
            status = Status(message: error.localizedDescription, isError: true)
        }
    }

    private func handleImport(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url):
            guard importTask == nil else { return }
            importTask = Task {
                defer { importTask = nil }
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try ShortcutSetFile.read(from: url)
                    }.value
                    try Task.checkCancellation()
                    let imported = try ShortcutSettingsFileDialogs.applyImportedData(data, to: library)
                    selectedPresetID = imported.selectedPresetID
                    status = Status(message: imported.outcome.message, isError: imported.outcome.isError)
                } catch is CancellationError {
                    return
                } catch {
                    status = Status(message: error.localizedDescription, isError: true)
                }
            }
        case .failure(let error):
            if let outcome = ShortcutSettingsFileDialogs.importFailureOutcome(error) {
                status = Status(message: outcome.message, isError: outcome.isError)
            }
        }
    }

    private func handleExport(_ result: Result<URL, any Error>) {
        if let outcome = fileDialogs.finishExport(result) {
            status = Status(message: outcome.message, isError: outcome.isError)
        }
    }

    private struct ShortcutTarget {
        let command: ShortcutCommand
        let presetID: String
    }

    private struct Assignment {
        let target: ShortcutTarget
        let change: Change

        enum Change {
            case record(ShortcutChord)
            case reset
        }
    }

    private enum Prompt {
        case replace(Assignment, ShortcutConflict)
        case reset(id: String, name: String, baseName: String)
        case delete(id: String, name: String)

        var title: String {
            switch self {
            case .replace: "Shortcut Already in Use"
            case .reset: "Reset Shortcut Set?"
            case .delete: "Delete Shortcut Set?"
            }
        }

        var message: String {
            switch self {
            case .replace(let assignment, let conflict):
                return "\(conflict.message) Move the shortcut to “\(assignment.target.command.searchVocabulary.title)”?"
            case .reset(_, let name, let baseName):
                return "Replace the shortcuts in \(name) with the \(baseName) defaults?"
            case .delete(_, let name):
                return "This removes \(name) from the shortcut library. If it is active, \(ShortcutPreset.defaultName) takes its place."
            }
        }
    }

    private struct Status {
        let message: String
        var isError = false
    }
}

struct ShortcutHelpView: View {
    let library: ShortcutLibrary
    @State private var search = ""
    @State private var showsDefaults = false

    var body: some View {
        let preset = showsDefaults ? ShortcutPreset.builtIns[0] : library.activePreset

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(preset.name).font(.headline)
                Spacer()
                Toggle("Default Reference", isOn: $showsDefaults).toggleStyle(.switch)
            }
            Text("Tab moves through Folders, photos and editable Details fields. Shift-Tab goes back. In Folders, use ↑ and ↓ to highlight a folder and Return to open it. Escape leaves metadata editing and keeps your edits. Composition, completion and dialogs handle Escape first.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Search commands, gestures or shortcuts", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search keyboard shortcuts")

            let groups = ShortcutCommandGroup.matching(search, in: preset, assignedOnly: true)
            let gestures = CommandSearch.instructions(for: search, includeAll: true).compactMap(\.instruction)
            if groups.isEmpty && gestures.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !gestures.isEmpty {
                        Section("Gestures") {
                            ForEach(gestures, id: \.self) { Text($0) }
                        }
                    }
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.commands, id: \.self) { command in
                                HStack(alignment: .firstTextBaseline) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(command.searchVocabulary.title)
                                        Text(command.shortcutScopeTitle(in: preset.bindings))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ShortcutBindingLabel(chord: command.nativeChord ?? preset.bindings[command])
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .scrollContentBackground(.hidden)
                .accessibilityLabel(showsDefaults ? "Default keyboard shortcuts" : "Active keyboard shortcuts")
            }
        }
        .padding(16)
    }
}

private struct NameRequest: Identifiable {
    enum Action { case duplicate, rename }

    let id = UUID()
    let action: Action
    let presetID: String
    let previousName: String

    var title: String {
        switch action {
        case .duplicate: "Duplicate Shortcut Set"
        case .rename: "Rename Shortcut Set"
        }
    }

    var buttonTitle: String {
        switch action {
        case .duplicate: "Create Set"
        case .rename: "Rename"
        }
    }

    var initialName: String {
        switch action {
        case .duplicate: "\(previousName) Copy"
        case .rename: previousName
        }
    }
}

private struct ShortcutSetNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    let request: NameRequest
    let onSubmit: (String) throws -> Void

    init(request: NameRequest, onSubmit: @escaping (String) throws -> Void) {
        self.request = request
        self.onSubmit = onSubmit
        _name = State(initialValue: request.initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline)
            TextField("Set Name", text: $name)
                .textFieldStyle(.roundedBorder)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.buttonTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func submit() {
        do {
            try onSubmit(name)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct ShortcutBindingLabel: View {
    let chord: ShortcutChord?

    var body: some View {
        if let chord {
            Text(chord.displayLabel)
                .monospaced()
        } else {
            Text("Unassigned")
                .foregroundStyle(.secondary)
        }
    }
}

private struct ShortcutCommandGroup: Identifiable {
    let title: String
    let commands: [ShortcutCommand]
    var id: String { title }

    static func matching(_ search: String, in preset: ShortcutPreset, assignedOnly: Bool = false) -> [Self] {
        let candidates = assignedOnly
            ? ShortcutCommand.allCases.filter { $0.nativeChord != nil || preset.bindings[$0] != nil }
            : ShortcutCommand.configurableCommands
        let commands = CommandSearch.results(for: search, among: candidates, bindings: preset.bindings).map(\.command)
        let grouped = Dictionary(grouping: commands, by: \.menuGroup)
        let menuOrder = ["File", "Edit", "View", "Review", "Metadata", "Window", "Help"]
        let extraGroups = grouped.keys.filter { !menuOrder.contains($0) }.sorted()
        return (menuOrder + extraGroups).compactMap { title in
            grouped[title].map { Self(title: title, commands: $0) }
        }
    }

}

/// Delivers window-local keys that AppKit would otherwise give to the active field editor.
struct WindowKeyHandler: NSViewRepresentable {
    var isEnabled: Bool
    var onKeyDown: (NSEvent) -> Bool
    var onDeactivate: (() -> Void)? = nil
    var onClickOutside: ((NSEvent) -> Void)? = nil

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onKeyDown = onKeyDown
        view.onDeactivate = onDeactivate
        view.onClickOutside = onClickOutside
        view.isEnabled = isEnabled
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        var onKeyDown: ((NSEvent) -> Bool)?
        var onDeactivate: (() -> Void)?
        var onClickOutside: ((NSEvent) -> Void)?
        var isEnabled = false {
            didSet { updateMonitor() }
        }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            updateMonitor()
        }

        private func updateMonitor() {
            guard isEnabled, let window else {
                stopMonitoring()
                return
            }
            guard monitor == nil else { return }
            var events: NSEvent.EventTypeMask = .keyDown
            if onClickOutside != nil { events.formUnion([.leftMouseDown, .rightMouseDown, .otherMouseDown]) }
            monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                guard let self, let window = self.window, NSApp.keyWindow === window,
                      (event.window ?? NSApp.keyWindow) === window, window.attachedSheet == nil else { return event }
                if event.type == .keyDown { return self.onKeyDown?(event) == true ? nil : event }
                // Observe the original press. Never consume or synthesize the click.
                if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.onClickOutside?(event)
                }
                return event
            }
            if monitor != nil {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowDidResignKey(_:)), name: NSWindow.didResignKeyNotification, object: window
                )
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }

        @objc private func windowDidResignKey(_ notification: Notification) { onDeactivate?() }
    }
}

struct RawDataFileDocument: FileDocument, Sendable {
    static let xmpContentType = UTType(filenameExtension: "xmp") ?? .data
    static var readableContentTypes: [UTType] { [.json, xmpContentType, .data] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

func isUserCancelledError(_ error: any Error) -> Bool {
    if error is CancellationError { return true }
    let nsError = error as NSError
    return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
}

struct ShortcutSettingsFileDialogs {
    struct Outcome: Equatable {
        let message: String
        let isError: Bool
    }

    var showsImportPanel = false
    var showsExportPanel = false
    private(set) var pendingExport: ShortcutSetFile.PreparedExport?

    var isActive: Bool {
        showsImportPanel || showsExportPanel || pendingExport != nil
    }

    mutating func beginImport() {
        guard !isActive else { return }
        showsImportPanel = true
    }

    @MainActor
    mutating func beginExport(for preset: ShortcutPreset, in library: ShortcutLibrary) throws {
        guard !isActive else { return }
        pendingExport = try ShortcutSetFile.prepareExport(for: preset, in: library)
        showsExportPanel = true
    }

    mutating func cancelExport() {
        showsExportPanel = false
        pendingExport = nil
    }

    mutating func finishExport(_ result: Result<URL, any Error>) -> Outcome? {
        let exportedName = pendingExport?.presetName
        showsExportPanel = false
        pendingExport = nil
        switch result {
        case .success:
            return exportedName.map { Outcome(message: "Exported \($0).", isError: false) }
        case .failure(let error):
            guard !isUserCancelledError(error) else { return nil }
            return Outcome(message: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func applyImportedData(_ data: Data, to library: ShortcutLibrary) throws -> (selectedPresetID: String, outcome: Outcome) {
        let imported = try library.importPreset(data)
        return (imported.id, Outcome(message: "Imported \(imported.name). Choose Use Set to activate it.", isError: false))
    }

    static func importFailureOutcome(_ error: any Error) -> Outcome? {
        guard !isUserCancelledError(error) else { return nil }
        return Outcome(message: error.localizedDescription, isError: true)
    }
}

enum ShortcutSetFile {
    struct PreparedExport: Sendable {
        let presetName: String
        let filename: String
        let document: RawDataFileDocument
    }

    static let maximumBytes = 256 * 1024

    @MainActor
    static func prepareExport(for preset: ShortcutPreset, in library: ShortcutLibrary) throws -> PreparedExport {
        let data = try library.exportPreset(preset.id)
        return PreparedExport(
            presetName: preset.name,
            filename: suggestedFilename(for: preset.name),
            document: RawDataFileDocument(data: data)
        )
    }

    static func read(from url: URL) throws -> Data {
        try withFileAccess(to: url) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw FileError.invalidFile }
            if let size = values.fileSize, size > maximumBytes { throw FileError.tooLarge }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
            guard data.count <= maximumBytes else { throw FileError.tooLarge }
            return data
        }
    }

    static func suggestedFilename(for presetName: String) -> String {
        let filename = presetName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return "\(filename).shortcuts.json"
    }

    private static func withFileAccess<Value>(to url: URL, _ operation: () throws -> Value) rethrows -> Value {
        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
        return try operation()
    }

    enum FileError: LocalizedError, Equatable {
        case invalidFile, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidFile: "Choose a shortcut set file."
            case .tooLarge: "The shortcut set exceeds the 256 KB import limit."
            }
        }
    }
}

extension ShortcutCommand {
    func shortcutScopeTitle(in bindings: [Self: ShortcutChord]) -> String {
        if scope == .application, let chord = bindings[self], !usesNativeShortcut(chord) { return "Review Canvas" }
        return shortcutScope(in: bindings).title
    }
}
