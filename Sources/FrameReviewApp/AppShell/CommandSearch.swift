import Foundation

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

        var destinationID: UUID?
        var destinationName: String?
        var instruction: String?
        var id: ShortcutCommand { command }
        var rowID: String { destinationID?.uuidString ?? instruction ?? command.rawValue }

        var synonyms: [String] {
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

        init(_ command: ShortcutCommand) {
            let details = CommandSearch.vocabulary(for: command)
            vocabulary = details
            title = normalizedWords(details.title)
            menuTitle = normalizedWords(command.title)
            path = normalizedWords(command.menuPath)
            phrases = details.phrases.map(normalizedWords)
            equivalents = details.aliases.map { alias in
                let terms = [alias.title, "\(alias.app) \(alias.title)"] + alias.phrases
                return (alias, terms.map(normalizedWords))
            }
        }
    }

    fileprivate static let catalog = Dictionary(uniqueKeysWithValues: ShortcutCommand.allCases.map { ($0, Entry($0)) })

    static func results(for input: String, among commands: [ShortcutCommand],
                        bindings: [ShortcutCommand: ShortcutChord], preferred: [ShortcutCommand] = []) -> [Result] {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return commands.map { Result(command: $0, alias: nil) } }

        let words = normalizedWords(text)
        let shortcut = ShortcutQuery(text)
        typealias Match = (result: Result, score: Int, preference: Int, offset: Int)
        return commands.enumerated().compactMap { offset, command -> Match? in
            guard let entry = catalog[command] else { return nil }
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
            return (Result(command: command, alias: alias), rank, preferred.firstIndex(of: command) ?? preferred.count, offset)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.preference != rhs.preference { return lhs.preference < rhs.preference }
            return lhs.offset < rhs.offset
        }.map(\.result)
    }

    private static let gestures = [
        "Pinch to resize thumbnails in the Contact Sheet.",
        "Pinch to zoom in or out in Preview.",
        "In Preview, double-click a detail to see it at 100%.",
        "Drag a zoomed photo to pan in Preview.",
        "Double-click the filename in Preview to rename a photo.",
        "Option-click a star filter to show only that rating.",
        "Drag across star filters to change several at once.",
        "Double-click a folder title to rename it.",
        "Drag field names to reorder fields in Details.",
        "Right-click a command to edit its shortcut."
    ].map { (text: $0, terms: normalizedWords("gestures " + $0)) }

    static func instructions(for input: String, includeAll: Bool = false) -> [Result] {
        let query = normalizedWords(input)
        guard query.count >= 3 || (includeAll && input.isEmpty) else { return [] }
        let words = query.split(separator: " ")
        return gestures.compactMap { item in
            guard words.allSatisfy({ item.terms.contains($0) }) else { return nil }
            return Result(command: .showShortcutHelp, alias: nil, instruction: item.text)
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
                          alias: nil, destinationID: item.id, destinationName: item.name)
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
    var searchVocabulary: CommandSearch.Vocabulary {
        // The index is constructed from allCases, including unassigned commands.
        CommandSearch.catalog[self]!.vocabulary
    }
}
