import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ShortcutSettingsView: View {
    let library: ShortcutLibrary

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedPresetID: String?
    @State private var search = ""
    @FocusState private var searchHasFocus: Bool
    @State private var recording: Recording?
    @State private var prompt: Prompt?
    @State private var nameRequest: NameRequest?
    @State private var filePanel: NSSavePanel?
    @State private var status: Status?

    private var preset: ShortcutPreset {
        library.presets.first { $0.id == selectedPresetID } ?? library.activePreset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            profileControls
            TextField("Search commands or shortcuts", text: $search)
                .textFieldStyle(.roundedBorder)
                .focused($searchHasFocus)
                .accessibilityLabel("Search keyboard shortcuts")

            let groups = ShortcutCommandGroup.matching(search, in: preset)
            if groups.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(groups) { group in
                    Section(group.title) {
                        ForEach(group.commands, id: \.self) { command in
                            shortcutRow(command, in: preset)
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
                .accessibilityLabel("Shortcut commands")
            }

            fileControls
        }
        .padding(12)
        .background {
            ShortcutKeyRecorder(isRecording: recording != nil, onKeyDown: captureKey, cancel: { recording = nil })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: searchHasFocus) { _, hasFocus in
            if hasFocus { recording = nil }
        }
        .onDisappear { recording = nil }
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
        .alert(prompt?.title ?? "", isPresented: presentsPrompt, presenting: prompt) { request in
            Button("Cancel", role: .cancel) {}
            switch request {
            case .reassign(let assignment, _):
                Button("Reassign", role: .destructive) { assign(assignment, replacingConflict: true) }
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
                Picker("Shortcut Set", selection: Binding(get: { preset.id }, set: { id in
                    recording = nil
                    status = nil
                    selectedPresetID = id
                })) {
                    ForEach(library.presets, id: \.id) { choice in
                        Text(choice.name).tag(choice.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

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
                        let baseName = library.presets.first { $0.id == preset.basePresetID }?.name ?? "Frame Review Default"
                        prompt = .reset(id: preset.id, name: preset.name, baseName: baseName)
                    }
                    .disabled(preset.isBuiltIn)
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
                Text("Active: \(library.activePreset.name)")
                Spacer(minLength: 8)
                if preset.isBuiltIn {
                    Text("Duplicate a built-in set to edit it.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func shortcutRow(_ command: ShortcutCommand, in preset: ShortcutPreset) -> some View {
        let chord = preset.bindings[command]
        let isRecording = recording?.command == command && recording?.presetID == preset.id

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(command.title)
                Text(command.shortcutScopeTitle(for: preset.bindings[command]))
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
                        recording = Recording(command: command, presetID: preset.id)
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
                .accessibilityLabel(isRecording ? "Recording \(command.title)" : "Record Shortcut for \(command.title)")
                .accessibilityValue(chord?.displayLabel ?? "Unassigned")
                .help(isRecording ? "Press Escape to cancel." : "Record a shortcut for \(command.title).")

                Menu {
                    Button("Clear Shortcut") {
                        recording = nil
                        updateLibrary { try library.setBinding(nil, for: command, in: preset.id) }
                    }
                    .disabled(chord == nil)
                    Button("Reset Shortcut") {
                        recording = nil
                        updateLibrary { try library.resetBinding(for: command, in: preset.id) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Manage Shortcut for \(command.title)")
            }
        }
        .padding(.vertical, 2)
    }

    private var fileControls: some View {
        HStack(spacing: 8) {
            Button("Import…", action: importSet)
                .disabled(library.loadError != nil)
                .help("Import a shortcut set without activating it.")
            Button("Export Active Set…", action: exportActiveSet)
                .help("Export \(library.activePreset.name) as a shortcut set.")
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
        .disabled(filePanel != nil)
    }

    private var presentsPrompt: Binding<Bool> {
        Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })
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

        let assignment = Assignment(recording: recording, chord: chord)
        let conflicts = library.conflicts(for: chord, command: recording.command, in: recording.presetID)
        if !conflicts.isEmpty {
            self.recording = nil
            prompt = .reassign(assignment, conflicts)
        } else if assign(assignment, replacingConflict: false) {
            self.recording = nil
        }
        return true
    }

    @discardableResult
    private func assign(_ assignment: Assignment, replacingConflict: Bool) -> Bool {
        updateLibrary {
            try library.setBinding(
                assignment.chord,
                for: assignment.recording.command,
                in: assignment.recording.presetID,
                replacingConflict: replacingConflict
            )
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

    private func importSet() {
        let panel = NSOpenPanel()
        panel.title = "Import Shortcut Set"
        panel.prompt = "Import"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        presentFilePanel(panel) { url in
            let data = try await Task.detached(priority: .userInitiated) {
                try ShortcutSetFile.read(from: url)
            }.value
            let imported = try library.importPreset(data)
            selectedPresetID = imported.id
            status = Status(message: "Imported \(imported.name). Choose Use Set to activate it.")
        }
    }

    private func exportActiveSet() {
        let active = library.activePreset
        let data: Data
        do {
            data = try library.exportPreset(active.id)
        } catch {
            status = Status(message: error.localizedDescription, isError: true)
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Active Shortcut Set"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = ShortcutSetFile.suggestedFilename(for: active.name)
        presentFilePanel(panel) { url in
            try await Task.detached(priority: .userInitiated) {
                try ShortcutSetFile.write(data, to: url)
            }.value
            status = Status(message: "Exported \(active.name).")
        }
    }

    private func presentFilePanel(
        _ panel: NSSavePanel,
        operation: @escaping @MainActor (URL) async throws -> Void
    ) {
        guard filePanel == nil else { return }
        recording = nil
        status = nil
        panel.allowedContentTypes = [.json]
        filePanel = panel

        let completion: (NSApplication.ModalResponse) -> Void = { [weak panel] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel?.url else {
                    filePanel = nil
                    return
                }
                Task {
                    defer { filePanel = nil }
                    do {
                        try await operation(url)
                    } catch {
                        status = Status(message: error.localizedDescription, isError: true)
                    }
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private struct Recording {
        let command: ShortcutCommand
        let presetID: String
    }

    private struct Assignment {
        let recording: Recording
        let chord: ShortcutChord
    }

    private enum Prompt {
        case reassign(Assignment, [ShortcutCommand])
        case reset(id: String, name: String, baseName: String)
        case delete(id: String, name: String)

        var title: String {
            switch self {
            case .reassign: "Shortcut Already in Use"
            case .reset: "Reset Shortcut Set?"
            case .delete: "Delete Shortcut Set?"
            }
        }

        var message: String {
            switch self {
            case .reassign(let assignment, let existing):
                let commands = existing.map { "\($0.title) (\($0.scope.title))" }.formatted(.list(type: .and))
                return "\(assignment.chord.displayLabel) is assigned to \(commands). Reassign it to \(assignment.recording.command.title)?"
            case .reset(_, let name, let baseName):
                return "Replace the shortcuts in \(name) with the \(baseName) defaults?"
            case .delete(_, let name):
                return "This removes \(name) from Frame Review. If it is active, Frame Review Default takes its place."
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
    @Environment(\.colorScheme) private var colorScheme
    @State private var search = ""

    var body: some View {
        let preset = library.activePreset

        VStack(alignment: .leading, spacing: 12) {
            Text(preset.name)
                .font(.headline)
            TextField("Search commands or shortcuts", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search keyboard shortcuts")

            let groups = ShortcutCommandGroup.matching(search, in: preset, assignedOnly: true)
            if groups.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(groups) { group in
                    Section(group.title) {
                        ForEach(group.commands, id: \.self) { command in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(command.title)
                                    Text(command.shortcutScopeTitle(for: preset.bindings[command]))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShortcutBindingLabel(chord: preset.bindings[command])
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
                .accessibilityLabel("Active keyboard shortcuts")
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

private struct ShortcutBindingLabel: View {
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
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalizedShortcut(query)
        let commands = ShortcutCommand.configurableCommands.filter { command in
            let chord = preset.bindings[command]
            guard !assignedOnly || chord != nil else { return false }
            if query.isEmpty || command.menuPath.localizedCaseInsensitiveContains(query)
                || command.title.localizedCaseInsensitiveContains(query)
                || command.shortcutScopeTitle(for: chord).localizedCaseInsensitiveContains(query) {
                return true
            }
            guard let chord else { return false }
            return chord.displayLabel.localizedCaseInsensitiveContains(query)
                || (!normalized.isEmpty && normalizedShortcut(chord.displayLabel).contains(normalized))
        }
        let grouped = Dictionary(grouping: commands, by: \.menuGroup)
        let menuOrder = ["Frame Review", "File", "Edit", "View", "Review", "Metadata", "Window", "Help"]
        let extraGroups = grouped.keys.filter { !menuOrder.contains($0) }.sorted()
        return (menuOrder + extraGroups).compactMap { title in
            grouped[title].map { Self(title: title, commands: $0) }
        }
    }

    private static func normalizedShortcut(_ text: String) -> String {
        var result = text.lowercased().filter { !$0.isWhitespace }
        if result.last == "+" { result.replaceSubrange(result.index(before: result.endIndex)..., with: "plus") }
        if result.last == "-" { result.replaceSubrange(result.index(before: result.endIndex)..., with: "minus") }
        let replacements = [
            ("⌘", "command"), ("cmd", "command"), ("⌃", "control"), ("ctrl", "control"),
            ("⌥", "option"), ("alt", "option"), ("⇧", "shift"), ("−", "minus"),
            ("↩", "return"), ("←", "left"), ("→", "right"), ("↑", "up"), ("↓", "down")
        ]
        for (symbol, name) in replacements {
            result = result.replacingOccurrences(of: symbol, with: name)
        }
        return result.filter { $0 != "+" && $0 != "-" }
    }
}

private struct ShortcutKeyRecorder: NSViewRepresentable {
    var isRecording: Bool
    var onKeyDown: (NSEvent) -> Bool
    var cancel: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onKeyDown = onKeyDown
        view.cancel = cancel
        view.isRecording = isRecording
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        var onKeyDown: ((NSEvent) -> Bool)?
        var cancel: (() -> Void)?
        var isRecording = false {
            didSet { updateMonitor() }
        }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            updateMonitor()
        }

        private func updateMonitor() {
            guard isRecording, let window else {
                stopMonitoring()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, NSApp.keyWindow === window,
                      (event.window ?? NSApp.keyWindow) === window, window.attachedSheet == nil,
                      self.onKeyDown?(event) == true else { return event }
                return nil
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

        @objc private func windowDidResignKey(_ notification: Notification) { cancel?() }
    }
}

private enum ShortcutSetFile {
    private static let maximumBytes = 256 * 1024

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

    static func write(_ data: Data, to url: URL) throws {
        try withFileAccess(to: url) { try data.write(to: url, options: .atomic) }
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

    private enum FileError: LocalizedError {
        case invalidFile, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidFile: "Choose a shortcut set file."
            case .tooLarge: "The shortcut set exceeds the 256 KB import limit."
            }
        }
    }
}

private extension ShortcutCommand {
    func shortcutScopeTitle(for chord: ShortcutChord?) -> String {
        if scope == .application, let chord, !usesNativeShortcut(chord) { return "Review Canvas" }
        return scope.title
    }
}
