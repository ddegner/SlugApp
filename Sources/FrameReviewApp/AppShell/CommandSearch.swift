import Foundation
import FrameReviewCore

/// Searches the command catalog. Aliases describe an existing action, and bindings come from the selected set.
enum CommandSearch {
    struct Alias: Equatable, Sendable {
        let app: String
        let title: String
        let phrases: [String]

        init(_ app: String, _ title: String, _ phrases: String...) {
            self.app = app
            self.title = title
            self.phrases = phrases
        }
    }

    struct Result: Identifiable, Equatable, Sendable {
        let command: ShortcutCommand
        let alias: Alias?

        enum Choice: Equatable, Sendable {
            case destination(UUID, String)
            case sort(ReviewCustomSortPreset)
            case recent(FolderReference, String)
            case instruction(String)
            case option(CommandOption)
        }

        var choice: Choice?
        var showsShortcut = true
        var remote = false
        var isDownload: Bool { remote && command == .copyPhotos }
        var destinationID: UUID? {
            if case .destination(let id, _) = choice { return id }
            return nil
        }
        var instruction: String? {
            if case .instruction(let text) = choice { return text }
            return nil
        }
        var id: ShortcutCommand { command }
        var rowID: String {
            switch choice {
            case .destination(let id, _): id.uuidString
            case .sort(let preset): "custom-\(preset.slot)"
            case .recent(let folder, _): "recent-\(folder.id)"
            case .instruction(let text): text
            case .option(let option): "control-" + option.path
            case nil: command.rawValue
            }
        }

        var title: String {
            switch choice {
            case .destination(_, let name): "Export to \(name)…"
            case .sort(let preset): "Sort by \(preset.name)"
            case .recent(_, let name): "Open Recent → \(name)"
            case .instruction(let text): text
            case .option(let option): option.title
            case nil: remote ? command.remoteTitle ?? command.searchVocabulary.title : command.searchVocabulary.title
            }
        }

        var symbol: String {
            if instruction != nil { return "hand.point.up.left" }
            return isDownload ? ShortcutCommand.downloadSymbol : command.searchVocabulary.symbol
        }

        var menuPath: String { menuPath(title: nil) }

        func menuPath(title: String?) -> String {
            switch choice {
            case .option(let option): option.path
            case .destination(_, let name): "Export → " + name
            case .sort(let preset): "View → Sort By → \(preset.name)"
            case .recent(_, let name): "File → Open Recent → " + name
            default: command.menuPath(title: title ?? (remote ? command.remoteTitle : nil))
            }
        }

        var synonyms: [String] {
            if case .recent(let folder, let name) = choice { return name == folder.path ? [] : [folder.path] }
            if choice != nil { return [] }
            let names = command.searchVocabulary.aliases.map(\.title)
            guard let alias else { return names }
            return [alias.title] + names.filter { $0 != alias.title }
        }
    }

    // Normalize the static catalog once. Scope and key still depend on the active shortcut set.
    struct Entry: Sendable {
        let vocabulary: Vocabulary
        let title: String
        let menuTitle: String
        let path: String
        let phrases: [String]
        let equivalents: [(alias: Alias, terms: [String])]

        init(_ command: ShortcutCommand, title override: String? = nil, phrases additional: [String] = []) {
            let details = CommandSearch.vocabulary(for: command)
            vocabulary = details
            title = normalizedWords(override ?? details.title)
            menuTitle = normalizedWords(command.title)
            path = normalizedWords(command.menuPath(title: override))
            phrases = (details.phrases + additional).map(normalizedWords)
            equivalents = details.aliases.map { alias in
                let terms = [alias.title, "\(alias.app) \(alias.title)"] + alias.phrases
                return (alias, terms.map(normalizedWords))
            }
        }
    }

    fileprivate static let catalog = Dictionary(uniqueKeysWithValues: ShortcutCommand.allCases.map { ($0, Entry($0)) })
    private static let remoteEntries = Dictionary(uniqueKeysWithValues: ShortcutCommand.allCases.compactMap { command -> (ShortcutCommand, Entry)? in
        guard let title = command.remoteTitle else { return nil }
        let terms = command == .copyPhotos ? ["download photo", "download selected photos", "download originals", "download from server"] : []
        return (command, Entry(command, title: title, phrases: terms))
    })

    static func results(for input: String, among commands: [ShortcutCommand],
                        bindings: [ShortcutCommand: ShortcutChord], preferred: [ShortcutCommand] = [],
                        options: OptionIndex? = nil, destinations: [ExportDestination] = [], remote: Bool = false) -> [Result] {
        let commands = remote ? commands : commands.filter { $0 != .copyOnServer && $0 != .moveServerFolder }
        func isDownload(_ command: ShortcutCommand) -> Bool { remote && command == .copyPhotos }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return commands.map { Result(command: $0, alias: nil, remote: remote) } }

        let words = normalizedWords(text)
        let shortcut = ShortcutQuery(text)
        typealias Match = (result: Result, score: Int, preference: Int, offset: Int)
        var matches = commands.enumerated().compactMap { offset, command -> Match? in
            guard let entry = (remote ? remoteEntries[command] : nil) ?? catalog[command] else { return nil }
            if command == .deselectPhotos, words == "select all" || words.hasPrefix("select all ") { return nil }
            let chord = command.nativeChord ?? bindings[command]
            // A bare rating or color also names a filter. List the setter first and show both verbs.
            let menuWeight = command.rating != nil || command.color != nil ? 101 : 100
            let titleScore = max(score(words, in: entry.title, exact: 100),
                                 score(words, in: entry.menuTitle, exact: menuWeight))
            var rank = max(titleScore, chord.map { shortcut.score(for: $0) } ?? 0,
                           score(words, in: entry.path, exact: 60),
                           score(words, in: normalizedWords(command.shortcutScopeTitle(in: bindings)), exact: 34))
            for phrase in entry.phrases {
                rank = max(rank, score(words, in: phrase, exact: 96))
            }
            var alias: Alias?
            for equivalent in entry.equivalents {
                for term in equivalent.terms {
                    let value = score(words, in: term, exact: 96)
                    if value > rank {
                        rank = value
                        alias = equivalent.alias
                    }
                }
            }
            if words.count >= 3, entry.vocabulary.workflow.rawValue.hasPrefix(words) {
                rank = max(rank, 20)
            }
            guard rank > 0 else { return nil }
            let result = Result(command: command, alias: alias, remote: remote)
            return (result, rank, preferred.firstIndex(of: command) ?? preferred.count, offset)
        }
        if let options, words.count >= 2 {
            for (index, match) in options.matches(words).enumerated() {
                // Copy Photos setup controls would otherwise open the download picker.
                if isDownload(match.result.command) { continue }
                matches.append((match.result, match.score, preferred.count, commands.count + index))
            }
        }
        // Named destinations beat partial command matches, never an exact title.
        for (index, result) in self.destinations(for: text, in: destinations).enumerated() {
            matches.append((result, 99, -1, index))
        }
        return matches.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.preference != rhs.preference { return lhs.preference < rhs.preference }
            return lhs.offset < rhs.offset
        }.map(\.result)
    }

    struct OptionIndex {
        private let entries: [(option: CommandOption, title: String, terms: [Substring])]

        init(creatorFields: [String] = []) {
            let controls = CommandOption.all + creatorFields.map(CommandOption.creator)
            var seen = Set<String>()
            entries = controls.filter { seen.insert($0.path).inserted }.map {
                ($0, normalizedWords($0.title), normalizedWords($0.path + " " + $0.aliases).split(separator: " "))
            }
        }

        fileprivate func matches(_ query: String) -> [(result: Result, score: Int)] {
            let words = query.split(separator: " ")
            return entries.compactMap { entry in
                guard words.allSatisfy({ word in entry.terms.contains { $0.hasPrefix(word) } }) else { return nil }
                // Favor an exact control label, but keep exact commands and familiar synonyms first.
                let weight = max(score(query, in: entry.title, exact: 99), 49)
                let result = Result(command: entry.option.command, alias: nil, choice: .option(entry.option), showsShortcut: false)
                return (result, weight)
            }
        }
    }

    private static let gestures = [
        "Use Option-Tab and Shift-Option-Tab to reach setup controls, checkboxes and hidden metadata. Tab moves between editing fields.",
        "Choose the new photo count below the Contact Sheet to jump to the latest arrival.",
        "The filmstrip browses photos. Select photos in the Contact Sheet or Light Table.",
        "In the Contact Sheet grid, Escape closes an open control first. With nothing to close, press Escape to deselect all photos and keep the corners in place.",
        "On the Contact Sheet, tag, rate or label the selected photos. With nothing selected, these commands change only the photo inside the corners.",
        "Pinch to resize thumbnails in the Contact Sheet.",
        "Pinch to zoom in or out in Preview.",
        "In Preview, double-click a detail to see it at 100%.",
        "Drag a zoomed photo to pan in Preview.",
        "Double-click the filename in Preview to rename a photo.",
        "Option-click a star filter to show only that rating.",
        "Drag across star filters to change several at once.",
        "Double-click a folder title to rename it.",
        "Drag field names to reorder fields in Details.",
        "For a collection, tag photos and filter the Contact Sheet to show tagged photos.",
        "Pull down at the top of the Contact Sheet to show the Folder Shelf.",
        "Double-click a filename in the Contact Sheet or filmstrip to rename a photo.",
        "Option-click or Command-click a color filter to isolate it. Drag across color filters to change several.",
        "Drag the Preview filename to Finder to copy the current photo and its companion files.",
        "Hold Option in a copy conflict to reveal Skip when available.",
        "In Ingest or Copy Photos, use Command-1 through Command-5 for saved templates.",
        "To fix the capture time, use an EXIF editor before Ingest. Slug: keeps the original camera time.",
        "To keep a manual arrangement, drag thumbnails into your preferred order.",
        "Open Settings with Command-comma to adjust shortcuts and metadata preferences.",
        "Right-click a command to edit its shortcut."
    ].map { (text: $0, terms: normalizedWords("gestures " + $0)) }

    static func instructions(for input: String, includeAll: Bool = false) -> [Result] {
        let query = normalizedWords(input)
        guard query.count >= 3 || (includeAll && input.isEmpty) else { return [] }
        let words = query.split(separator: " ")
        return gestures.compactMap { item in
            guard words.allSatisfy({ item.terms.contains($0) }) else { return nil }
            return Result(command: .showShortcutHelp, alias: nil, choice: .instruction(item.text), showsShortcut: false)
        }
    }

    /// A name can change between selecting a row and the sheet closing.
    /// Keep the exact preset or folder with the result, not just its row number.
    static func savedChoices(for input: String, sorts: [ReviewCustomSortPreset], recents: [FolderReference]) -> [Result] {
        let query = normalizedWords(input)
        guard query.count >= 2 else { return [] }
        let words = query.split(separator: " ")
        let orders = sorts.compactMap { preset -> Result? in
            let terms = normalizedWords("sort by saved custom sort \(preset.name)")
            guard words.allSatisfy({ terms.contains($0) }) else { return nil }
            return Result(command: .editCustomSorts, alias: nil, choice: .sort(preset), showsShortcut: false)
        }
        // Keep previously visited folders out of broad searches for commands.
        guard words.contains("recent") else { return orders }
        return orders + recentFolders(recents).filter { folder in
            let terms = normalizedWords(folder.title)
            return words.allSatisfy { terms.contains($0) }
        }
    }

    static func recentFolders(_ items: [FolderReference]) -> [Result] {
        let names = Dictionary(grouping: items, by: \.name)
        return items.map { item in
            let title = (names[item.name]?.count ?? 0) > 1 ? item.path : item.name
            return Result(command: .openFolder, alias: nil, choice: .recent(item, title), showsShortcut: false)
        }
    }

    static func destinations(for input: String, in items: [ExportDestination]) -> [Result] {
        let query = normalizedWords(input)
        guard query.count >= 2 else { return [] }
        return items.enumerated().compactMap { index, item in
            let service: String
            switch item.target {
            case .editor(let editor): service = editor.title
            case .application(let path, _): service = URL(filePath: path).deletingPathExtension().lastPathComponent
            case .sftp: service = "SFTP FTP"
            case .plugin(let settings):
                service = settings.descriptor.displayName + " " + settings.descriptor.identifier
            case .website(let url): service = (URL(string: url)?.host ?? "") + " website"
            }
            let terms = normalizedWords("Export \(item.name) \(service)")
            guard query.split(separator: " ").allSatisfy({ terms.contains($0) }) else { return nil }
            return Result(command: ExportDestinationSlot(rawValue: index)?.command ?? .exportPhotos,
                          alias: nil, choice: .destination(item.id, item.name),
                          showsShortcut: ExportDestinationSlot(rawValue: index) != nil)
        }
    }

    private static func normalizedWords(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    private static func score(_ query: String, in value: String, exact: Int) -> Int {
        guard !query.isEmpty else { return 0 }
        if value == query { return exact }
        if value.hasPrefix(query) { return exact - 16 }
        if value.contains(query) { return exact - 30 }
        guard query.contains(" ") else { return 0 }
        let words = value.split(separator: " ")
        if query.split(separator: " ").allSatisfy({ term in words.contains { $0.hasPrefix(term) } }) {
            return max(1, exact - 48)
        }
        return 0
    }

    private struct ShortcutQuery {
        let modifiers: ShortcutModifiers
        let key: String

        init(_ text: String) {
            var remaining = CommandSearch.normalizedShortcut(text)[...]
            let modifierNames: [(String, ShortcutModifiers)] = [
                ("control", .control), ("option", .option), ("shift", .shift), ("command", .command)
            ]
            var modifiers: ShortcutModifiers = []
            while let (name, modifier) = modifierNames.first(where: { remaining.hasPrefix($0.0) }) {
                modifiers.insert(modifier)
                remaining.removeFirst(name.count)
            }
            self.modifiers = modifiers
            key = Self.keyName(String(remaining))
        }

        func score(for chord: ShortcutChord) -> Int {
            if key.isEmpty {
                return !modifiers.isEmpty && chord.modifiers.isSuperset(of: modifiers) ? 10 : 0
            }
            guard key == Self.keyName(chord.key) else { return 0 }
            if modifiers == chord.modifiers { return 98 }
            return modifiers.isEmpty ? 10 : 0
        }

        private static func keyName(_ text: String) -> String {
            let name = CommandSearch.normalizedShortcut(text)
            if name == "esc" { return "escape" }
            if name.hasSuffix("arrow") { return String(name.dropLast("arrow".count)) }
            return name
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

extension ShortcutCommand {
    var remoteTitle: String? {
        switch self {
        case .copyPhotos: Self.downloadTitle(inspecting: false)
        case .moveToTrash: RemoteFileJobKind.trash.title
        case .trashFolder: RemoteFileJobKind.folderTrash.title
        default: nil
        }
    }

    static func downloadTitle(inspecting: Bool) -> String {
        inspecting ? "Download Photo…" : "Download Selected…"
    }
    static let downloadSymbol = "arrow.down.circle"
    static func downloadHelp(inspecting: Bool) -> String {
        inspecting ? "Download the displayed photo to this Mac" : "Download the selected photos in this view to this Mac"
    }

    var searchVocabulary: CommandSearch.Vocabulary {
        // The index is constructed from allCases, including unassigned commands.
        CommandSearch.catalog[self]!.vocabulary
    }
}
