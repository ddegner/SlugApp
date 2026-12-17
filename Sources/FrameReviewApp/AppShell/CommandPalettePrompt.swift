import Foundation

/// Pick the tip once per presentation. Resolve its key from the same set as the results.
enum CommandPalettePrompt: Equatable, Sendable {
    case hint(String)
    case command(ShortcutCommand, lead: String = "", detail: String = "")

    static let welcome = Self.hint("Welcome to Slug:. What’s first?")

    @MainActor
    func text(in workspace: Workspace) -> String {
        switch self {
        case .hint(let text):
            return text
        case let .command(command, lead, detail):
            let label = workspace.shortcutHelp(command.searchVocabulary.title, for: command)
            return [lead, label, detail].filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    static func next(in mode: ReviewMode?, defaults: UserDefaults) -> Self {
        let welcomeKey = "commandPalette.didWelcome"
        guard defaults.bool(forKey: welcomeKey) else {
            defaults.set(true, forKey: welcomeKey)
            return welcome
        }

        // Keep a position per view so switching windows doesn't skip tips in either one.
        let key = "commandPalette.nextTip.\(mode?.rawValue ?? "Start")"
        let prompts = prompts(in: mode)
        let index = max(0, defaults.integer(forKey: key)) % prompts.count
        defaults.set((index + 1) % prompts.count, forKey: key)
        return prompts[index]
    }

    static func prompts(in mode: ReviewMode?) -> [Self] {
        switch mode {
        case nil:
            [
                .command(.openFolder, lead: "Photos in a folder?"),
                .hint("Tip: Drag and drop to reorder almost anything."),
                .hint("Right-click a command to edit its keyboard shortcut."),
                .hint("\"Incremental Ingest\" skips past imported photos."),
                .command(.printKeyboardShortcuts, detail: "to learn them"),
                .command(.customizeExportPlugins)
            ]
        case .grid:
            [
                .hint("Hint: Pinch to resize thumbnails."),
                .hint("Double-click the folder title to rename it."),
                .hint("Tip: Drag and drop to reorder almost anything."),
                .hint("Just five stars? Option-click the 5-star filter."),
                .command(.batchTemplate, lead: "One caption for many?"),
                .hint("Drag across star filters to change several at once."),
                .command(.clearFilters, lead: "Missing photos?"),
                .hint("Tip: Drag the folder title to Finder."),
                .command(.exportSecondaryDestination, lead: "Try"),
                .hint("Drag section headings to reorder them."),
                .command(.includeSubfolders, lead: "Nested folders?"),
                .command(.recheckFolder, lead: "Edited elsewhere?"),
                .hint("Click the progress bar to see active jobs."),
                .command(.survey, lead: "Best of the bunch?"),
                .command(.customizeExportPlugins)
            ]
        case .preview:
            [
                .hint("Hint: Pinch to zoom in and out."),
                .command(.zoomToEye, lead: "Nailed the focus?"),
                .hint("Try this: Double-click a filename to rename it."),
                .hint("Double-click a detail to see it at 100%."),
                .command(.saveAndNext, detail: "keeps the field active."),
                .hint("Tip: Drag the filename to another app."),
                .command(.togglePanels, lead: "More room?"),
                .hint("Hint: Widen Details for two columns."),
                .command(.filmstripLeft, lead: "Going vertical?"),
                .hint("Drag field names in Details to reorder them."),
                .command(.pasteMetadata, detail: "remembers your fields."),
                .hint("In Preview, stars apply to the current photo.")
            ]
        case .compare:
            [
                .command(.linkZoom, lead: "Which is sharper?"),
                .hint("Hint: Pinch to zoom in and out."),
                .command(.compareVertically, lead: "Two landscapes?"),
                .hint("Tip: Drag a zoomed photo to pan."),
                .command(.singlePhoto, lead: "Picked a winner?"),
                .hint("In Compare, stars apply to the candidate.")
            ]
        case .survey:
            [
                .hint("Double-click to inspect. Esc returns to the set."),
                .hint("Hover at the lower right of a photo to reveal ×."),
                .hint("Select several photos to drag them as a stack."),
                .command(.lightTableColumns, lead: "Prefer columns?"),
                .hint("Changed your mind? Esc cancels a drag."),
                .hint("Grid filters leave your Light Table intact.")
            ]
        }
    }
}
