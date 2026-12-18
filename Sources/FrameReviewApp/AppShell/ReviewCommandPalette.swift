import AppKit
import SwiftUI

enum CommandPaletteRequest: Equatable {
    case startup
    case manual(ReviewWindow)

    var window: ReviewWindow {
        switch self {
        case .startup: .contactSheet
        case .manual(let window): window
        }
    }
}

struct ReviewCommandPalettePresentation: ViewModifier {
    let workspace: Workspace
    let role: ReviewWindow
    @State private var pendingCommand: (command: ShortcutCommand, context: ReviewCommandContext)?

    private var isPresented: Binding<Bool> {
        Binding(get: { workspace.commandPalette?.window == role }, set: { showing in
            if !showing, workspace.commandPalette?.window == role { workspace.commandPalette = nil }
        })
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: isPresented, onDismiss: performPendingCommand) {
                ReviewCommandPalette(workspace: workspace, role: role, atLaunch: workspace.commandPalette == .startup) { command in
                    pendingCommand = (command, ReviewCommandContext(workspace.activeTab, mode: surfaceMode))
                    workspace.commandPalette = nil
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                    // Keep the sheet fitted as results appear or disappear during typing.
                    guard workspace.commandPalette?.window == role,
                          let sheet = workspace.windowRouter.window(for: role)?.attachedSheet,
                          sheet.contentRect(forFrameRect: sheet.frame).size != size else { return }
                    sheet.setContentSize(size)
                }
                .modifier(ReviewWindowSurface())
                .presentationSizing(.fitted)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
                guard notification.object as? NSWindow === workspace.windowRouter.window(for: role) else { return }
                Task { @MainActor in performPendingCommand() }
            }
            .onDisappear {
                if workspace.commandPalette?.window == role { workspace.commandPalette = nil }
                pendingCommand = nil
            }
    }

    private func performPendingCommand() {
        guard let request = pendingCommand, let window = workspace.windowRouter.window(for: role),
              window.attachedSheet == nil else { return }
        pendingCommand = nil
        guard window.isVisible, request.context.matches(workspace.activeTab, mode: surfaceMode),
              workspace.permitsReviewCommands(in: window) else { return }
        let action = workspace.reviewCommandAction(request.command, surfaceMode: surfaceMode)
        if action.isEnabled { action.perform() }
    }

    private var surfaceMode: ReviewMode {
        role == .contactSheet ? .grid : workspace.activeTab?.previewMode ?? .preview
    }
}

private struct ReviewCommandPalette: View {
    private static let rowHeight: CGFloat = 34
    private static let commands = ShortcutCommand.allCases.filter { $0 != .findCommands }
    private enum HelpAction: String, CaseIterable {
        case feature = "Suggest Feature"
        case bug = "Report Bug"

        var destination: URL {
            switch self {
            case .feature: URL(string: "https://github.com/ddegner/SlugApp/discussions/new?category=ideas")!
            case .bug: URL(string: "https://github.com/ddegner/SlugApp/issues/new?labels=bug")!
            }
        }
    }

    @Environment(\.openURL) private var openURL
    @State private var selectedHelp = HelpAction.feature

    let workspace: Workspace
    let role: ReviewWindow
    let atLaunch: Bool
    let run: (ShortcutCommand) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var prompt: CommandPalettePrompt?
    @State private var suggestions: [ShortcutCommand] = []
    @State private var selection: ShortcutCommand?
    @State private var editing: ShortcutCommand?

    private var surfaceMode: ReviewMode {
        role == .contactSheet ? .grid : workspace.activeTab?.previewMode ?? .preview
    }

    private var isComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    var body: some View {
        Group {
            if let editing {
                PaletteShortcutEditor(command: editing, library: workspace.shortcutLibrary) { self.editing = nil }
            } else {
                search
            }
        }
        .frame(width: 552)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            guard prompt == nil else { return }
            suggestions = workspace.commandSuggestions(in: surfaceMode, atLaunch: atLaunch)
            prompt = CommandPalettePrompt.next(in: workspace.activeTab == nil ? nil : surfaceMode, defaults: workspace.defaults)
        }
    }

    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var currentMatches: [CommandSearch.Result] {
        let commands = hasQuery ? Self.commands : suggestions.filter {
            workspace.reviewCommandAction($0, surfaceMode: surfaceMode).isEnabled
        }
        return CommandSearch.results(for: query, among: commands, bindings: workspace.shortcutLibrary.activePreset.bindings,
                                     preferred: suggestions)
    }

    private var search: some View {
        let bindings = workspace.shortcutLibrary.activePreset.bindings
        let closeChord = bindings[.findCommands]
        let closeShortcut = closeChord?.displayLabel ?? "Esc"
        let matches = currentMatches
        let selected = matches.first { $0.command == selection } ?? matches.first

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Find a command", text: $query, prompt: Text(verbatim: prompt?.text(in: workspace) ?? "Find a command"))
                    .textFieldStyle(.plain)
                    .font(.title2)
                    .focused($searchFocused)
                    .accessibilityIdentifier("commandPaletteSearch")
                    .accessibilityLabel("Find a command or shortcut")
                    .onSubmit(submitSelection)
                if !query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        query = ""
                        searchFocused = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                Button { dismiss() } label: {
                    Text(verbatim: closeShortcut)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("Close Find Commands (\(closeShortcut))")
                .accessibilityLabel("Close Find Commands")
                .accessibilityValue(Text(verbatim: closeShortcut))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            Divider()

            if matches.isEmpty && hasQuery {
                VStack(spacing: 0) {
                    ForEach(HelpAction.allCases, id: \.self) { action in
                        helpRow(action)
                    }
                }
                .padding(7)
            } else if !matches.isEmpty {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { result in
                                row(result, selected: result.command == selected?.command, chord: bindings[result.command])
                                    .id(result.id)
                            }
                        }
                        .padding(.horizontal, 7)
                    }
                    .frame(height: Self.rowHeight * CGFloat(min(6, matches.count)))
                    .padding(.vertical, 7)
                    .onChange(of: selected?.command) { _, command in
                        if let command { scroll.scrollTo(command) }
                    }
                }
            }
        }
        .background {
            WindowKeyHandler(isEnabled: true, onKeyDown: { event in
                guard let chord = ShortcutChord(event: event) else { return false }
                if chord == closeChord {
                    if !event.isARepeat { dismiss() }
                    return true
                }
                guard !isComposing, chord.isUnmodified else { return false }
                // The field editor can consume cancelOperation after returning from shortcut editing.
                if chord.key == "escape" {
                    dismiss()
                    return true
                }
                let step: Int
                switch chord.key {
                case "upArrow": step = -1
                case "downArrow": step = 1
                default: return false
                }
                if matches.isEmpty {
                    guard hasQuery else { return false }
                    selectedHelp = step < 0 ? .feature : .bug
                    return true
                }
                let index = matches.firstIndex { $0.command == selection } ?? 0
                selection = matches[max(0, min(index + step, matches.count - 1))].command
                return true
            })
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onChange(of: query) {
            selection = nil
            selectedHelp = .feature
        }
        .defaultFocus($searchFocused, true)
        .task { searchFocused = true }
        .onExitCommand { if !isComposing { dismiss() } }
    }

    private func row(_ result: CommandSearch.Result, selected: Bool, chord: ShortcutChord?) -> some View {
        let command = result.command
        let details = command.searchVocabulary
        let action = workspace.reviewCommandAction(command, surfaceMode: surfaceMode)
        let enabled = action.isEnabled
        let guide: String? = switch command {
        case .printKeyboardShortcuts: "Opens a printable card with your current shortcuts and export destinations in macOS Preview."
        case .customizeExportPlugins: "Opens the export plugin source and examples on GitHub."
        default: nil
        }
        let help = ([command.menuPath] + result.synonyms + [guide, action.disabledReason].compactMap { $0 })
            .joined(separator: " · ")
        let highlighted = selected && enabled
        let foreground = highlighted ? Color(nsColor: .alternateSelectedControlTextColor) : Color.primary
        return Button {
            selection = command
            invoke(command)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: details.symbol)
                    .frame(width: 18)
                    .foregroundStyle(command.color?.swatchColor.map { Color(nsColor: $0) } ?? foreground)
                    .accessibilityHidden(true)
                Text(details.title).lineLimit(1)
                if let reason = action.disabledReason {
                    Text(reason).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let chord {
                    Text(chord.displayLabel)
                        .foregroundStyle(highlighted ? foreground : .secondary)
                }
            }
            .foregroundStyle(foreground)
            .opacity(enabled ? 1 : 0.5)
            .padding(.horizontal, 11)
            .frame(height: Self.rowHeight)
            .contentShape(.rect)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(enabled ? Color(nsColor: .selectedContentBackgroundColor) : Color.secondary.opacity(0.14))
                }
            }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier("commandPaletteResult.\(command.rawValue)")
        .accessibilityLabel(Text(verbatim: "\(details.title), \(chord?.displayLabel ?? "Unassigned")"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(Text(verbatim: help))
        .contextMenu {
            if workspace.shortcutLibrary.loadError == nil, ShortcutCommand.configurableCommands.contains(command) {
                Button("Change Keyboard Shortcut…") { editing = command }
            }
        }
    }

    private func helpRow(_ action: HelpAction) -> some View {
        let selected = action == selectedHelp
        return Button { openHelp(action) } label: {
            HStack(spacing: 10) {
                Image(systemName: action == .feature ? "lightbulb" : "ant")
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(action.rawValue)
                Spacer()
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .foregroundStyle(selected ? Color(nsColor: .alternateSelectedControlTextColor) : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: Self.rowHeight)
            .contentShape(.rect)
            .background(selected ? Color(nsColor: .selectedContentBackgroundColor) : .clear, in: .rect(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(action == .feature ? "commandPaletteFeature" : "commandPaletteReportBug")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(action == .feature ? "Open a new idea in GitHub Discussions" : "Open a bug report in GitHub Issues")
    }

    private func openHelp(_ action: HelpAction) {
        dismiss()
        openURL(action.destination)
    }

    private func submitSelection() {
        // The field's submit closure can outlive the row highlight from its last text edit.
        guard !isComposing else { return }
        let matches = currentMatches
        if matches.isEmpty && hasQuery {
            openHelp(selectedHelp)
        } else if let selection {
            guard matches.contains(where: { $0.command == selection }) else { return }
            invoke(selection)
        } else if let first = matches.first {
            invoke(first.command)
        }
    }

    private func invoke(_ command: ShortcutCommand) {
        guard workspace.reviewCommandAction(command, surfaceMode: surfaceMode).isEnabled else { return }
        run(command)
    }
}

private struct PaletteShortcutEditor: View {
    let command: ShortcutCommand
    let library: ShortcutLibrary
    let close: () -> Void
    @State private var preset: ShortcutPreset
    @State private var candidate: ShortcutChord?
    @State private var conflict: ShortcutConflict?
    @State private var recording = true
    @State private var error: String?

    init(command: ShortcutCommand, library: ShortcutLibrary, close: @escaping () -> Void) {
        self.command = command
        self.library = library
        self.close = close
        _preset = State(initialValue: library.activePreset)
    }

    var body: some View {
        let proposedConflict = conflict
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Keyboard Shortcut")
                .font(.headline)
            LabeledContent(command.searchVocabulary.title) {
                Button(recording ? "Press a shortcut" : candidate?.displayLabel ?? "Record Shortcut") {
                    candidate = nil
                    conflict = nil
                    recording = true
                    error = nil
                }
                .accessibilityIdentifier("commandPaletteRecordShortcut")
            }
            if let proposedConflict {
                Text(proposedConflict.message)
                    .font(.callout)
                    .accessibilityIdentifier("commandPaletteShortcutConflict")
            }
            if preset.isBuiltIn {
                Text("Saving creates and uses an editable copy of \(preset.name).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button(proposedConflict == nil ? "Save Shortcut" : "Replace Shortcut",
                       role: proposedConflict == nil ? nil : .destructive) {
                    save(replacing: proposedConflict?.commands ?? [])
                }
                .keyboardShortcut(proposedConflict == nil ? .defaultAction : nil)
                .disabled(recording || candidate == nil || candidate == library.binding(for: command))
                .accessibilityIdentifier("commandPaletteSaveShortcut")
            }
        }
        .padding(18)
        .background {
            WindowKeyHandler(isEnabled: recording, onKeyDown: capture, onDeactivate: { recording = false })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func capture(_ event: NSEvent) -> Bool {
        guard !event.isARepeat, let chord = ShortcutChord(event: event) else { return true }
        if chord == ShortcutChord(key: "escape") {
            close()
            return true
        }
        recording = false
        do {
            guard library.activePresetID == preset.id else { throw ShortcutLibraryError.activeSetChanged }
            conflict = try library.bindingConflict(for: chord, command: command, in: preset.id)
            candidate = chord
        } catch {
            self.error = error.localizedDescription
        }
        return true
    }

    private func save(replacing approvedConflicts: [ShortcutCommand]) {
        guard let candidate else { return }
        error = nil
        do {
            try library.changeActiveBinding(candidate, for: command, in: preset.id, replacing: approvedConflicts)
            close()
        } catch ShortcutLibraryError.conflict(let conflict) {
            self.conflict = conflict
        } catch {
            self.error = error.localizedDescription
        }
    }
}
