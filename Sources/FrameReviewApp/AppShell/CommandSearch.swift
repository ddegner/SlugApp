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

        var id: ShortcutCommand { command }

        var synonyms: [String] {
            let names = CommandSearch.aliases[command, default: []].map(\.title)
            guard let alias else { return names }
            return [alias.title] + names.filter { $0 != alias.title }
        }
    }

    static func results(for input: String, among commands: [ShortcutCommand],
                        bindings: [ShortcutCommand: ShortcutChord]) -> [Result] {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return commands.map { Result(command: $0, alias: aliases[$0]?.first) } }

        let words = normalizedWords(text)
        let shortcut = ShortcutQuery(text)
        return commands.enumerated().compactMap { offset, command -> (Result, Int, Int)? in
            let chord = bindings[command]
            let titleScore = score(words, in: command.title, exact: 100)
            let pathScore = score(words, in: command.menuPath, exact: 60)
            let scopeScore = score(words, in: command.shortcutScopeTitle(for: chord), exact: 34)
            let keyScore = chord.map { shortcut.score(for: $0) } ?? 0
            let nativeScore = max(titleScore, pathScore, scopeScore, keyScore)

            let aliasMatch = aliases[command, default: []].map { alias in
                let terms = [alias.title, "\(alias.app) \(alias.title)"] + alias.phrases
                return (alias, terms.map { score(words, in: $0, exact: 96) }.max() ?? 0)
            }.max { $0.1 < $1.1 }
            let aliasScore = aliasMatch?.1 ?? 0
            let rank = max(nativeScore, aliasScore)
            guard rank > 0 else { return nil }
            let alias = aliasScore > titleScore ? aliasMatch?.0 : nil
            return (Result(command: command, alias: alias), rank, offset)
        }.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.2 < rhs.2 : lhs.1 > rhs.1
        }.map(\.0)
    }

    private static func normalizedWords(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    private static func score(_ query: String, in text: String, exact: Int) -> Int {
        guard !query.isEmpty else { return 0 }
        let value = normalizedWords(text)
        if value == query { return exact }
        if value.hasPrefix(query) { return exact - 16 }
        if value.contains(query) { return exact - 30 }
        let words = value.split(separator: " ")
        let terms = query.split(separator: " ")
        if terms.count > 1, terms.allSatisfy({ term in words.contains { $0.hasPrefix(term) } }) {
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

    // Source wording and differences in selection, file effects and metadata are documented in docs/command-search.md.
    private static let aliases: [ShortcutCommand: [Alias]] = {
        let lightroom = "Lightroom Classic"
        let photoMechanic = "Photo Mechanic"
        let captureOne = "Capture One"
        let bridge = "Adobe Bridge"
        let photoshop = "Photoshop"
        let ingest = "Ingest"
        return [
            .showPreview: [Alias(lightroom, "Loupe View", "Loupe"), Alias(captureOne, "Viewer")],
            .showContactSheet: [Alias(lightroom, "Grid View", "Grid"), Alias(captureOne, "Image Browser", "Browser")],
            .survey: [Alias(lightroom, "Survey View", "Survey", "Compare Picks", "Light Table"),
                      Alias("Frame Review", "Compare Tagged Photos")],
            .surveyOnSecondDisplay: [Alias(lightroom, "Survey on Second Monitor", "Second Monitor Survey")],
            .compareHorizontally: [Alias(lightroom, "Compare View", "Compare Side by Side", "Side by Side")],
            .linkZoom: [Alias(lightroom, "Link Focus", "Sync Zoom")],
            .pinReference: [Alias(captureOne, "Set as Compare Variant", "Compare Variant", "Pin Compare Variant")],
            .tag: [Alias(lightroom, "Flag as Pick", "Pick", "Flag Photo as a Pick")],
            .untag: [Alias(lightroom, "Unflag", "Remove Pick Flag")],
            .showTagged: [Alias(lightroom, "Pick Flag Filter", "Show Picks", "Show Picked", "Show Flagged", "Filter Picks", "Picked Only", "Flagged Only")],
            .showUntagged: [Alias(lightroom, "Unflagged Filter", "Show Unflagged", "Unflagged Only")],
            .batchTemplate: [Alias(photoMechanic, "IPTC Stationery Pad", "Stationery Pad", "Stationery"),
                             Alias(photoMechanic, "Metadata (IPTC) Template", "IPTC Template", "Metadata Template")],
            .toggleDetails: [Alias(photoMechanic, "IPTC Info", "Metadata IPTC Info")],
            .recheckFolder: [Alias(photoMechanic, "Rescan", "Rescan Folder")],
            .ingest: [Alias(bridge, "Get Photos From Camera", "Import From Camera", "Import From Card", "Card Import", "Download From Camera")],
            .rename: [Alias(bridge, "Batch Rename", "Rename Batch")],
            .openInEditor: [Alias(captureOne, "Open With"), Alias(photoMechanic, "Edit in Default Editor")],
            .fit: [Alias(photoshop, "Fit on Screen", "Fit to Screen"), Alias(captureOne, "Zoom to Fit")],
            .actualSize: [Alias(photoshop, "Actual Pixels", "Actual Size"), Alias(lightroom, "1:1", "One to One")],
            .togglePanels: [Alias(ingest, "Focus Mode", "Hide Panels", "Hide Sidebars")],
            .includeSubfolders: [Alias(ingest, "Show Photos in Subfolders", "Recursive", "Nested Folders")],
        ]
    }()
}
