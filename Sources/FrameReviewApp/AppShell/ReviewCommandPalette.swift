import AppKit
import FrameReviewCore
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
    private enum PendingCommand {
        case command(CommandSearch.Result, ReviewCommandContext?, ReviewCommandAction)
        case quit
    }
    @State private var pendingCommand: PendingCommand?

    private var isPresented: Binding<Bool> {
        Binding(get: { workspace.commandPalette?.window == role }, set: { showing in
            if !showing, workspace.commandPalette?.window == role { workspace.commandPalette = nil }
        })
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { workspace.fieldLayoutWindow == role }, set: { visible in
                if !visible && workspace.fieldLayoutWindow == role { workspace.fieldLayoutWindow = nil }
            })) {
                MetadataFieldsLayoutSheet(workspace: workspace, location: workspace.selectionMetadataScope(in: surfaceMode) == nil ? .details : .batch)
                    .modifier(ReviewWindowSurface())
            }
            .sheet(isPresented: isPresented, onDismiss: performPendingCommand) {
                ReviewCommandPalette(workspace: workspace, role: role, atLaunch: workspace.commandPalette == .startup, quit: {
                    pendingCommand = .quit
                    workspace.commandPalette = nil
                }) { command, action in
                    let context = ReviewCommandContext(command.command, tab: workspace.activeTab, mode: surfaceMode)
                    pendingCommand = .command(command, context, action)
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
        guard !workspace.isQuitting, window.isVisible else { return }
        switch request {
        case .quit:
            // AppKit can enter a nested run loop for terminateLater. Leave the
            // sheet's main-actor task first so the delegate can finish its work.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        case let .command(result, context, action):
            guard context?.matches(workspace.activeTab, mode: surfaceMode) != false,
                  workspace.permitsReviewCommands(in: window) else { return }
            if result.choice == nil { workspace.recordCommandChoice(result.command) }
            action.perform()
        }
    }

    private var surfaceMode: ReviewMode {
        workspace.reviewMode(for: role)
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

    private enum Detail {
        case shortcut(CommandSearch.Result)
        case reportBug
    }

    @Environment(\.openURL) private var openURL
    @State private var selectedHelp: HelpAction?

    let workspace: Workspace
    let role: ReviewWindow
    let atLaunch: Bool
    let quit: () -> Void
    let run: (CommandSearch.Result, ReviewCommandAction) -> Void
    @State private var destinations: [ExportDestination] = []
    @State private var options = CommandSearch.OptionIndex()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @Environment(\.reviewPalette) private var palette
    @State private var query = ""
    @State private var prompt: CommandPalettePrompt?
    @State private var suggestions: [ShortcutCommand] = []
    @State private var selection: String?
    @State private var detail: Detail?

    private var surfaceMode: ReviewMode {
        workspace.reviewMode(for: role)
    }

    private var isComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    var body: some View {
        Group {
            switch detail {
            case .shortcut(let result):
                PaletteShortcutEditor(result: result, library: workspace.shortcutLibrary) { detail = nil }
            case .reportBug:
                PaletteBugReport(log: workspace.jobLog, back: { detail = nil }, openIssue: { openGitHub(.bug) })
            case nil:
                search
            }
        }
        .frame(width: 552)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            guard prompt == nil else { return }
            destinations = (workspace.exports.draft?.destinations ?? .load(from: workspace.saved)).items
            options = CommandSearch.OptionIndex(creatorFields: workspace.metadataLayout(for: .creator).assignment.map(\.title))
            suggestions = workspace.commandSuggestions(in: surfaceMode, atLaunch: atLaunch)
            prompt = CommandPalettePrompt.next(in: workspace.activeTab == nil ? nil : surfaceMode, defaults: workspace.defaults)
        }
    }

    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var currentMatches: [CommandSearch.Result] {
        let commands = hasQuery ? Self.commands : suggestions.filter {
            workspace.reviewCommandAction($0, surfaceMode: surfaceMode).isEnabled
        }
        let actions = CommandSearch.results(for: query, among: commands,
                                            bindings: workspace.shortcutLibrary.activePreset.bindings,
                                            preferred: suggestions, options: options, destinations: destinations,
                                            remote: workspace.serverReview != nil)
        return actions
            + CommandSearch.savedChoices(for: query, sorts: workspace.saved.reviewSortPresets, recents: workspace.recents)
            + CommandSearch.instructions(for: query)
    }

    private var search: some View {
        let bindings = workspace.shortcutLibrary.activePreset.bindings
        let closeChord = bindings[.findCommands]
        let closeShortcut = closeChord?.displayLabel ?? "Esc"
        let matches = currentMatches
        let selected = matches.first { $0.rowID == selection } ?? matches.first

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
                            ForEach(matches, id: \.rowID) { result in
                                let chord = result.command.nativeChord ?? bindings[result.command]
                                row(result, selected: result.rowID == selected?.rowID,
                                    chord: result.showsShortcut ? chord : nil)
                                    .id(result.rowID)
                            }
                        }
                        .padding(.horizontal, 7)
                    }
                    .frame(height: Self.rowHeight * CGFloat(min(6, matches.count)))
                    .padding(.vertical, 7)
                    .onChange(of: selected?.rowID) { _, command in
                        if let command { scroll.scrollTo(command) }
                    }
                }
                if let selected, selected.instruction == nil {
                    let action = workspace.paletteAction(selected, surfaceMode: surfaceMode)
                    let path = selected.menuPath(title: action.title)
                    Text(verbatim: path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 9)
                        .help(path)
                        .accessibilityIdentifier("commandPaletteLocation")
                }
            }
        }
        .background {
            WindowKeyHandler(isEnabled: true, onKeyDown: { event in
                guard let chord = ShortcutChord(event: event) else { return false }
                if atLaunch && chord == ShortcutChord(key: "q", modifiers: .command) {
                    if !event.isARepeat { quit() }
                    return true
                }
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
                let index = matches.firstIndex { $0.rowID == selection } ?? 0
                selection = matches[max(0, min(index + step, matches.count - 1))].rowID
                return true
            })
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onChange(of: query) {
            selection = nil
            selectedHelp = nil
        }
        .defaultFocus($searchFocused, true)
        .task { searchFocused = true }
        .onExitCommand { if !isComposing { dismiss() } }
    }

    private func row(_ result: CommandSearch.Result, selected: Bool, chord: ShortcutChord?) -> some View {
        let command = result.command
        let action = workspace.paletteAction(result, surfaceMode: surfaceMode)
        let enabled = action.isEnabled
        let guide: String? = switch command {
        case .copyPhotos where result.isDownload: ShortcutCommand.downloadHelp
        case .printKeyboardShortcuts: "Opens a printable card with your current shortcuts and export destinations in macOS Preview."
        case .customizeExportPlugins: "Opens the export plugin source and examples on GitHub."
        default: nil
        }
        let help = ([result.menuPath(title: action.title)] + result.synonyms + [guide, action.disabledReason].compactMap { $0 })
            .joined(separator: " · ")
        // Keep the search vocabulary unless the action has a context-specific title.
        let title = result.choice == nil && action.title != command.title ? action.title ?? result.title : result.title
        let highlighted = selected && enabled
        let foreground = highlighted ? palette.selectionText(focused: searchFocused) : palette.primary
        return Button {
            selection = result.rowID
            invoke(result)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: result.symbol)
                    .frame(width: 18)
                    .foregroundStyle(command.color?.swatchColor.map { Color(nsColor: $0) } ?? foreground)
                    .accessibilityHidden(true)
                Text(title).lineLimit(1)
                if let reason = action.disabledReason {
                    Text(reason).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if chord == nil, result.choice == nil,
                   workspace.suggestBinding(for: command) {
                    Text("Right-click to assign a shortcut").font(.caption)
                }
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
                        .fill(enabled ? palette.selection(focused: searchFocused) : Color.secondary.opacity(0.14))
                }
            }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier("commandPaletteResult.\(result.rowID)")
        .accessibilityLabel(Text(verbatim: result.instruction.map { "\($0) Open gesture help." }
                                 ?? (result.showsShortcut ? "\(title), \(chord?.displayLabel ?? "Unassigned")" : title)))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(Text(verbatim: help))
        .contextMenu {
            if result.choice == nil, workspace.shortcutLibrary.loadError == nil, ShortcutCommand.configurableCommands.contains(command) {
                Button("Change Keyboard Shortcut…") { detail = .shortcut(result) }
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
                Image(systemName: action == .feature ? "arrow.up.right" : "chevron.right")
                    .accessibilityHidden(true)
            }
            .foregroundStyle(selected ? palette.selectionText(focused: searchFocused) : palette.primary)
            .padding(.horizontal, 11)
            .frame(height: Self.rowHeight)
            .contentShape(.rect)
            .background(selected ? palette.selection(focused: searchFocused) : .clear, in: .rect(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(action == .feature ? "commandPaletteFeature" : "commandPaletteReportBug")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(action == .feature ? "Open a new idea in GitHub Discussions" : "Copy errors or the full log and report a bug on GitHub")
    }

    private func openHelp(_ action: HelpAction) {
        switch action {
        case .feature: openGitHub(action)
        case .bug:
            selectedHelp = nil
            detail = .reportBug
        }
    }

    private func openGitHub(_ action: HelpAction) {
        dismiss()
        openURL(action.destination)
    }

    private func submitSelection() {
        // The field's submit closure can outlive the row highlight from its last text edit.
        guard !isComposing else { return }
        let matches = currentMatches
        guard !matches.isEmpty else {
            // Return on an unmatched query stays here. A link requires an
            // explicit arrow-key selection or a click.
            if hasQuery, let selectedHelp { openHelp(selectedHelp) }
            return
        }
        if let selection {
            guard let result = matches.first(where: { $0.rowID == selection }) else { return }
            invoke(result)
        } else if let first = matches.first {
            invoke(first)
        }
    }

    private func invoke(_ result: CommandSearch.Result) {
        let action = workspace.paletteAction(result, surfaceMode: surfaceMode)
        if action.isEnabled { run(result, action) }
    }
}

private struct PaletteBugReport: View {
    let log: JobLog
    let back: () -> Void
    let openIssue: () -> Void
    @State private var copying: JobLogCopy?
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Report Bug").font(.headline)
            Text("Slug hides file paths in these copies. Paste with ⌘V on GitHub and check for other private details before posting.")
                .font(.callout)
            HStack {
                Button("Copy Errors") { copying = .errors() }
                    .help("Copy all errors in the log, newest first")
                    .accessibilityIdentifier("bugReportCopyErrors")
                Button("Copy Full Log") { copying = .fullLog }
                    .help("Copy the app and macOS versions and all retained log entries")
                    .accessibilityIdentifier("bugReportCopyFull")
                if let feedback {
                    Text(feedback)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("bugReportFeedback")
                }
            }
            .disabled(copying != nil)
            HStack {
                Spacer()
                Button("Back", role: .cancel, action: back)
                    .keyboardShortcut(.cancelAction)
                Button("Open GitHub Issue", systemImage: "arrow.up.right", action: openIssue)
                    .keyboardShortcut(.defaultAction)
                    .disabled(copying != nil)
                    .accessibilityIdentifier("bugReportOpenIssue")
            }
        }
        .padding(18)
        .task(id: copying) {
            guard let request = copying else { return }
            feedback = "Copying…"
            switch await request.copy(from: log, for: .bugReport) {
            case .copied: feedback = request == .fullLog ? "Full log copied." : "Errors copied."
            case .noErrors: feedback = "No errors in the log."
            case .failed(let message): feedback = message
            }
            copying = nil
        }
    }
}

private struct PaletteShortcutEditor: View {
    let result: CommandSearch.Result
    private var command: ShortcutCommand { result.command }
    let library: ShortcutLibrary
    let close: () -> Void
    @State private var preset: ShortcutPreset
    @State private var candidate: ShortcutChord?
    @State private var conflict: ShortcutConflict?
    @State private var recording = true
    @State private var error: String?

    init(result: CommandSearch.Result, library: ShortcutLibrary, close: @escaping () -> Void) {
        self.result = result
        self.library = library
        self.close = close
        _preset = State(initialValue: library.activePreset)
    }

    var body: some View {
        let proposedConflict = conflict
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Keyboard Shortcut")
                .font(.headline)
            LabeledContent(result.title) {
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
