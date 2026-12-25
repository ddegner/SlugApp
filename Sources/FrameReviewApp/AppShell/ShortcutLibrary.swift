import Foundation
import FrameReviewCore
import Observation

struct ShortcutPreset: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    let basePresetID: String
    let isBuiltIn: Bool
    var bindings: [ShortcutCommand: ShortcutChord]

    static let defaultID = "frame-review-default"
    static let defaultName = "\(AppMetadata.displayName) Default"

    var canReset: Bool {
        !isBuiltIn && bindings != ShortcutLibrary.basePreset(id: basePresetID).bindings
    }

    /// Retain the older primary export bindings on photo surfaces where they remain available.
    var alternateExportShortcut: ShortcutChord? {
        guard isBuiltIn, id != "lightroom-classic" else { return nil }
        let alternate = id == "capture-one" ? Self.chord("d", [.command, .shift]) : Self.chord("x", [.command, .control])
        return bindings.values.contains(alternate) ? nil : alternate
    }

    static let builtIns: [Self] = {
        let standard: [ShortcutCommand: ShortcutChord] = {
            var bindings: [ShortcutCommand: ShortcutChord] = [
                .openFolder: chord("o", .command), .recheckFolder: chord("/", .command),
                .ingest: chord("g", .command), .rename: .windowMinimize, .moveToTrash: chord("delete", .command),
                .copyPhotos: chord("y", .command), .printPhotos: chord("p", .command),
                .exportPhotos: chord("e"), .exportPrimaryDestination: chord("e", .shift),
                .exportSecondaryDestination: chord("e", .command), .exportThirdDestination: chord("e", [.command, .shift]),
                .exportFourthDestination: chord("e", [.command, .control]),
                .toggleFocusedSelection: chord("space"), .deselectPhotos: chord("d", .command),
                .findByFilename: chord("f", .command), .findCommands: chord("k", .command), .singlePhoto: chord("o"),
                .survey: chord("n"), .surveyOnSecondDisplay: chord("n", .shift),
                .untagAll: chord("u", [.command, .shift]), .removeFromSurvey: chord("/"),
                .compareHorizontally: chord("h"), .compareVertically: chord("v"),
                .zoomIn: chord("+", .command), .zoomOut: chord("-", .command), .toggleFit: chord("z"),
                .zoomToEye: chord("e", [.command, .option]), .linkZoom: chord("l"),
                .toggleFolders: chord("i", [.command, .shift]), .toggleDetails: chord("i", .command),
                .togglePanels: chord("p", [.control, .command]), .previousFrame: chord("leftArrow"),
                .nextFrame: chord("rightArrow"), .toggleTag: chord("t"),
                .focusCaption: chord("i"), .saveMetadata: chord("s", .command),
                .saveAndPrevious: chord("[", .command), .saveAndNext: chord("]", .command),
                .copyMetadata: chord("c", [.shift, .command]), .pasteMetadata: chord("v", [.shift, .command]),
                .showContactSheet: chord("1", [.option, .command]),
                .showPreview: chord("r", .command), .showLog: chord("j", .command),
            ]
            for (index, command) in ShortcutCommand.ratingCommands.enumerated() { bindings[command] = chord("\(index)") }
            for (index, command) in ShortcutCommand.colorCommands.enumerated() { bindings[command] = chord("\(index)", .command) }
            for (index, command) in ShortcutCommand.filterScopeCommands.enumerated() { bindings[command] = chord("f\(index + 1)") }
            for (index, command) in ShortcutCommand.filterRatingCommands.dropFirst(2).enumerated() {
                bindings[command] = chord("f\(index + 1)", [.shift, .command])
            }
            for (index, command) in ShortcutCommand.filterColorCommands.dropFirst(2).enumerated() {
                bindings[command] = chord("f\(index + 1)", [.control, .command])
            }
            bindings[.filterNoColor] = chord("f9", [.control, .command])
            return bindings
        }()

        func preset(_ id: String, _ name: String, overriding changes: [ShortcutCommand: ShortcutChord?] = [:]) -> Self {
            var bindings = standard
            for (command, binding) in changes { bindings[command] = binding }
            return Self(id: id, name: name, basePresetID: id, isBuiltIn: true, bindings: bindings)
        }

        var classicCulling: [ShortcutCommand: ShortcutChord?] = [
            .rename: chord("m"), .tag: chord("+", .command),
            .untag: chord("-", .command), .zoomIn: chord("+"), .zoomOut: chord("-"), .pinReference: chord("g"),
        ]
        for (index, command) in ShortcutCommand.ratingCommands.enumerated() { classicCulling[command] = chord("\(index)", .control) }
        let lightroom: [ShortcutCommand: ShortcutChord?] = [
            .showContactSheet: chord("g"), .showPreview: chord("r"), .compareHorizontally: chord("c"),
            .tag: chord("p"), .untag: chord("u"), .colorRed: chord("6"), .colorYellow: chord("7"),
            .colorGreen: chord("8"), .colorBlue: chord("9"), .ingest: chord("i", [.command, .shift]),
            .toggleFolders: chord("m", [.command, .shift]),
            .rename: chord("f2"),
            .previousFrame: chord("leftArrow", .command), .nextFrame: chord("rightArrow", .command),
            .zoomIn: chord("=", .command), .showSelected: nil, .zoomToEye: nil,
        ]
        let captureOne: [ShortcutCommand: ShortcutChord?] = [
            .showPreview: chord("g"), .fit: chord(","), .actualSize: chord("."),
            .previousFrame: chord("leftArrow", .command), .nextFrame: chord("rightArrow", .command),
            .deselectPhotos: chord("a", [.command, .shift]),
        ]
        var photoshop: [ShortcutCommand: ShortcutChord?] = [
            .fit: chord("0", .command), .actualSize: chord("1", .command),
        ]
        for (index, command) in ShortcutCommand.colorCommands.enumerated() {
            photoshop[command] = chord("\(index)", [.command, .control])
        }

        return [
            preset(defaultID, defaultName, overriding: [
                .rename: chord("r", .command),
                .showContactSheet: chord("g"), .showPreview: chord("r"),
            ]),
            preset("photo-mechanic", "Classic Culling", overriding: classicCulling),
            preset("lightroom-classic", "Lightroom Classic", overriding: lightroom),
            preset("capture-one", "Capture One", overriding: captureOne),
            preset("photoshop", "Photoshop", overriding: photoshop),
        ]
    }()

    private static func chord(_ key: String, _ modifiers: ShortcutModifiers = []) -> ShortcutChord {
        ShortcutChord(key: key, modifiers: modifiers)
    }
}

struct ShortcutConflict: Equatable {
    let chord: ShortcutChord
    let commands: [ShortcutCommand]

    var message: String {
        let names = commands.map(\.menuPath).formatted(.list(type: .and))
        return "\(chord.displayLabel) is assigned to \(names)."
    }
}

enum ShortcutLibraryError: LocalizedError, Equatable {
    case unknownPreset, readOnlyPreset, emptyName, repeatedName(String), damagedLibrary, activeSetChanged
    case unsupportedFile, incompleteSet, duplicateCommand(ShortcutCommand)
    case invalidShortcut(ShortcutCommand), reservedShortcut(String), requiresCommandOrControl(ShortcutCommand)
    case conflict(ShortcutConflict)

    var errorDescription: String? {
        switch self {
        case .unknownPreset: "That shortcut set is unavailable."
        case .readOnlyPreset: "Duplicate this built-in shortcut set to edit it."
        case .activeSetChanged: "The active shortcut set changed. Open the shortcut editor again."
        case .emptyName: "Enter a name for the shortcut set."
        case .repeatedName(let name): "A shortcut set named \(name) already exists."
        case .damagedLibrary: "The shortcut library could not be opened. The original file is still in place."
        case .unsupportedFile: "Choose a supported shortcut set."
        case .incompleteSet: "The shortcut file is missing part of its command list."
        case .duplicateCommand(let command): "The shortcut file lists \(command.title) more than once."
        case .invalidShortcut(let command): "The shortcut for \(command.title) is invalid."
        case .reservedShortcut(let shortcut): "\(shortcut) is reserved for a standard keyboard action."
        case .requiresCommandOrControl(let command): "Include Command or Control in the shortcut for \(command.title) so it works while editing metadata."
        case .conflict(let conflict): conflict.message
        }
    }
}

@MainActor @Observable
final class ShortcutLibrary {
    private let fileURL: URL
    private var state = ShortcutLibraryState()
    private(set) var loadError: String?
    @ObservationIgnored private var commandIndex: [ShortcutChord: [ShortcutCommand]] = [:]

    var presets: [ShortcutPreset] { ShortcutPreset.builtIns + state.customPresets }
    var activePresetID: String { state.activePresetID }
    var activePreset: ShortcutPreset { preset(id: activePresetID) ?? ShortcutPreset.builtIns[0] }

    init(fileURL: URL, initial: Result<Data, any Error>? = nil) {
        self.fileURL = fileURL
        do {
            let data = try initial?.get() ?? Data(contentsOf: fileURL)
            let stored = try JSONDecoder().decode(StoredShortcutLibrary.self, from: data)
            state = try stored.validatedState()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A new workspace starts with the built-in default.
        } catch {
            loadError = "\(ShortcutLibraryError.damagedLibrary.localizedDescription) \(fileURL.path)"
        }
        rebuildCommandIndex()
    }

    func binding(for command: ShortcutCommand) -> ShortcutChord? { activePreset.bindings[command] }

    func shortcutLabel(for command: ShortcutCommand) -> String? { binding(for: command)?.displayLabel }

    func command(for chord: ShortcutChord, scope: ShortcutScope) -> ShortcutCommand? {
        let isReviewWindow = scope == .contactSheet || scope == .preview
        return commandIndex[chord]?.first {
            $0.shortcutScope(in: activePreset.bindings).isAvailable(in: scope) || (isReviewWindow && $0.scope == .metadata)
        }
    }

    func metadataEditorCommand(for chord: ShortcutChord) -> ShortcutCommand? {
        commandIndex[chord]?.first(where: \.usesMetadataEditor)
    }

    func selectPreset(_ id: String) throws {
        guard preset(id: id) != nil else { throw ShortcutLibraryError.unknownPreset }
        guard id != activePresetID else { return }
        var next = state
        next.activePresetID = id
        try commit(next)
    }

    @discardableResult
    func duplicatePreset(_ id: String, name: String) throws -> ShortcutPreset {
        guard let source = preset(id: id) else { throw ShortcutLibraryError.unknownPreset }
        return try addPreset(name: availableName(name), basePresetID: source.basePresetID, bindings: source.bindings)
    }

    func renamePreset(_ id: String, name: String) throws {
        let index = try customIndex(for: id)
        let name = try availableName(name, excluding: id)
        var next = state
        next.customPresets[index].name = name
        try commit(next)
    }

    func deletePreset(_ id: String) throws {
        let index = try customIndex(for: id)
        var next = state
        next.customPresets.remove(at: index)
        if next.activePresetID == id { next.activePresetID = ShortcutPreset.defaultID }
        try commit(next)
    }

    func bindingConflict(for chord: ShortcutChord, command: ShortcutCommand, in presetID: String) throws -> ShortcutConflict? {
        guard let preset = preset(id: presetID) else { throw ShortcutLibraryError.unknownPreset }
        return try Self.bindingConflict(for: chord, command: command, bindings: preset.bindings)
    }

    func setBinding(_ chord: ShortcutChord?, for command: ShortcutCommand, in presetID: String,
                    replacing approvedConflicts: [ShortcutCommand] = []) throws {
        let index = try customIndex(for: presetID)
        var next = state
        let bindings = try Self.updatedBindings(next.customPresets[index].bindings, setting: chord, for: command,
                                                replacing: approvedConflicts)
        guard bindings != next.customPresets[index].bindings else { return }
        next.customPresets[index].bindings = bindings
        try commit(next)
    }

    func changeActiveBinding(_ chord: ShortcutChord, for command: ShortcutCommand, in presetID: String,
                             replacing approvedConflicts: [ShortcutCommand] = []) throws {
        let source = activePreset
        guard source.id == presetID else { throw ShortcutLibraryError.activeSetChanged }
        guard source.bindings[command] != chord else { return }
        if source.isBuiltIn {
            let bindings = try Self.updatedBindings(source.bindings, setting: chord, for: command,
                                                    replacing: approvedConflicts)
            try addPreset(name: uniqueName(startingWith: "\(source.name) Copy"), basePresetID: source.basePresetID,
                          bindings: bindings, activate: true)
        } else {
            try setBinding(chord, for: command, in: presetID, replacing: approvedConflicts)
        }
    }

    private static func updatedBindings(_ bindings: [ShortcutCommand: ShortcutChord], setting chord: ShortcutChord?,
                                        for command: ShortcutCommand, replacing approvedConflicts: [ShortcutCommand]) throws -> [ShortcutCommand: ShortcutChord] {
        var updated = bindings
        if let chord, let conflict = try bindingConflict(for: chord, command: command, bindings: bindings) {
            guard conflict.commands.allSatisfy(approvedConflicts.contains) else { throw ShortcutLibraryError.conflict(conflict) }
            for existing in conflict.commands { updated.removeValue(forKey: existing) }
        }
        updated[command] = chord
        return updated
    }

    func resetBinding(for command: ShortcutCommand, in presetID: String, replacing approvedConflicts: [ShortcutCommand] = []) throws {
        let index = try customIndex(for: presetID)
        let base = Self.basePreset(id: state.customPresets[index].basePresetID)
        try setBinding(base.bindings[command], for: command, in: presetID, replacing: approvedConflicts)
    }

    func resetPreset(_ id: String) throws {
        let index = try customIndex(for: id)
        var next = state
        next.customPresets[index].bindings = Self.basePreset(id: next.customPresets[index].basePresetID).bindings
        try commit(next)
    }

    func exportPreset(_ id: String) throws -> Data {
        guard let preset = preset(id: id) else { throw ShortcutLibraryError.unknownPreset }
        return try Self.encoder.encode(ShortcutSetDocument(preset))
    }

    @discardableResult
    func importPreset(_ data: Data) throws -> ShortcutPreset {
        let document: ShortcutSetDocument
        do {
            document = try JSONDecoder().decode(ShortcutSetDocument.self, from: data)
        } catch {
            throw ShortcutLibraryError.unsupportedFile
        }
        let bindings = try document.validatedBindings()
        let name = try Self.cleanedName(document.name)
        return try addPreset(name: uniqueName(startingWith: name), basePresetID: Self.basePreset(id: document.basePresetID).id,
                             bindings: bindings)
    }

    private func preset(id: String) -> ShortcutPreset? { presets.first { $0.id == id } }

    private func customIndex(for id: String) throws -> Int {
        if let index = state.customPresets.firstIndex(where: { $0.id == id }) { return index }
        if ShortcutPreset.builtIns.contains(where: { $0.id == id }) { throw ShortcutLibraryError.readOnlyPreset }
        throw ShortcutLibraryError.unknownPreset
    }

    @discardableResult
    private func addPreset(name: String, basePresetID: String, bindings: [ShortcutCommand: ShortcutChord],
                           activate: Bool = false) throws -> ShortcutPreset {
        let new = ShortcutPreset(id: UUID().uuidString, name: name, basePresetID: basePresetID, isBuiltIn: false, bindings: bindings)
        var next = state
        next.customPresets.append(new)
        if activate { next.activePresetID = new.id }
        try commit(next)
        return new
    }

    private func nameExists(_ name: String, excluding id: String? = nil) -> Bool {
        presets.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func uniqueName(startingWith name: String) -> String {
        var candidate = name
        var suffix = 2
        while nameExists(candidate) {
            candidate = "\(name) (\(suffix))"
            suffix += 1
        }
        return candidate
    }

    private func availableName(_ input: String, excluding id: String? = nil) throws -> String {
        let name = try Self.cleanedName(input)
        guard !nameExists(name, excluding: id) else { throw ShortcutLibraryError.repeatedName(name) }
        return name
    }

    private func commit(_ next: ShortcutLibraryState) throws {
        guard loadError == nil else { throw ShortcutLibraryError.damagedLibrary }
        let data = try Self.encoder.encode(StoredShortcutLibrary(next))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        state = next
        rebuildCommandIndex()
    }

    private func rebuildCommandIndex() {
        commandIndex = Dictionary(grouping: activePreset.bindings, by: \.value).mapValues { $0.map(\.key) }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    fileprivate nonisolated static func cleanedName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ShortcutLibraryError.emptyName }
        return name
    }

    fileprivate nonisolated static func basePreset(id: String?) -> ShortcutPreset {
        ShortcutPreset.builtIns.first { $0.id == id } ?? ShortcutPreset.builtIns[0]
    }

    fileprivate nonisolated static func bindingConflict(for chord: ShortcutChord, command: ShortcutCommand,
                                                       bindings: [ShortcutCommand: ShortcutChord]) throws -> ShortcutConflict? {
        try validate(chord, for: command)
        let conflicts = conflicts(for: chord, command: command, bindings: bindings)
        return conflicts.isEmpty ? nil : ShortcutConflict(chord: chord, commands: conflicts)
    }

    private nonisolated static func validate(_ chord: ShortcutChord, for command: ShortcutCommand) throws {
        guard chord.isValid else { throw ShortcutLibraryError.invalidShortcut(command) }
        let isRenameShortcut = command == .rename && chord == .windowMinimize
        guard !chord.isReserved || isRenameShortcut else { throw ShortcutLibraryError.reservedShortcut(chord.displayLabel) }
        if (command.usesMetadataEditor || command == .findCommands) && chord.modifiers.intersection([.command, .control]).isEmpty {
            throw ShortcutLibraryError.requiresCommandOrControl(command)
        }
    }

    fileprivate nonisolated static func conflicts(for chord: ShortcutChord, command: ShortcutCommand,
                                                   bindings: [ShortcutCommand: ShortcutChord]) -> [ShortcutCommand] {
        let scope = command.shortcutScope(in: bindings)
        return ShortcutCommand.allCases.filter {
            $0 != command && bindings[$0] == chord && $0.shortcutScope(in: bindings).overlaps(scope)
        }
    }
}

private struct ShortcutLibraryState {
    var activePresetID = ShortcutPreset.defaultID
    var customPresets: [ShortcutPreset] = []
}

private struct StoredShortcutLibrary: Codable {
    var schemaVersion: Int
    var activePresetID: String
    var customPresets: [Entry]

    struct Entry: Codable {
        let id: String
        let set: ShortcutSetDocument
    }

    init(_ state: ShortcutLibraryState) {
        schemaVersion = 1
        activePresetID = state.activePresetID
        customPresets = state.customPresets.map { Entry(id: $0.id, set: ShortcutSetDocument($0)) }
    }

    func validatedState() throws -> ShortcutLibraryState {
        guard schemaVersion == 1 else { throw ShortcutLibraryError.damagedLibrary }
        var usedIDs = Set(ShortcutPreset.builtIns.map(\.id))
        var usedNames = Set(ShortcutPreset.builtIns.map { $0.name.lowercased() })
        let presets = try customPresets.map { entry in
            let name = try ShortcutLibrary.cleanedName(entry.set.name)
            guard UUID(uuidString: entry.id) != nil, usedIDs.insert(entry.id).inserted,
                  usedNames.insert(name.lowercased()).inserted else { throw ShortcutLibraryError.damagedLibrary }
            return ShortcutPreset(id: entry.id, name: name, basePresetID: ShortcutLibrary.basePreset(id: entry.set.basePresetID).id,
                                  isBuiltIn: false, bindings: try entry.set.validatedBindings())
        }
        return ShortcutLibraryState(activePresetID: usedIDs.contains(activePresetID) ? activePresetID : ShortcutPreset.defaultID,
                                    customPresets: presets)
    }
}

private struct ShortcutSetDocument: Codable {
    private static let formatIdentifier = "com.degner.framereview.shortcut-set"
    private static let addedMetadataCommands: [ShortcutCommand] = [
        .focusCaption, .copyMetadata, .pasteMetadata, .saveAndPrevious,
    ]

    var format: String
    var schemaVersion: Int
    var name: String
    var basePresetID: String?
    var commands: [CommandBinding]

    init(_ preset: ShortcutPreset) {
        format = Self.formatIdentifier
        schemaVersion = 1
        name = preset.name
        basePresetID = preset.basePresetID
        commands = ShortcutCommand.allCases.map { CommandBinding(command: $0, binding: preset.bindings[$0]) }
    }

    func validatedBindings() throws -> [ShortcutCommand: ShortcutChord] {
        guard format == Self.formatIdentifier, schemaVersion == 1 else { throw ShortcutLibraryError.unsupportedFile }
        var seen: Set<ShortcutCommand> = []
        var bindings: [ShortcutCommand: ShortcutChord] = [:]
        for item in commands {
            // Retired direct editor commands can occur in both saved and imported sets.
            if item.command == "openInEditor" || item.command == "openCaptureOne" { continue }
            guard let command = ShortcutCommand(rawValue: item.command) else { throw ShortcutLibraryError.unsupportedFile }
            guard seen.insert(command).inserted else { throw ShortcutLibraryError.duplicateCommand(command) }
            guard let binding = item.binding else { continue }
            // Resolve the stored pair's original scopes before testing for a conflict.
            bindings[command] = binding
            if let conflict = try ShortcutLibrary.bindingConflict(for: binding, command: command, bindings: bindings) {
                throw ShortcutLibraryError.conflict(conflict)
            }
        }
        let missing = Set(ShortcutCommand.allCases).subtracting(seen)
        let surveyCommands: [ShortcutCommand] = [.survey, .surveyOnSecondDisplay, .untagAll, .removeFromSurvey]
        // A previous release can omit an entire group. Reject truncated groups.
        let groups: [Set<ShortcutCommand>] = [
            [.folderBack, .folderForward], Set(Self.addedMetadataCommands), Set(surveyCommands),
            [.systemPreview, .importPairedJPEG, .lightTableRows, .lightTableColumns, .resetLightTable],
            [.jumpToNewest, .openFolderInFinder, .folderInfo, .copyFolderPath, .duplicateFolder,
             .renameFolder, .trashFolder, .reviewSettings, .metadataSettings, .locationSettings]
        ]
        let individualAdditions: [ShortcutCommand] = [
            .copyToClipboard, .selectAllPhotos, .undoReview, .redoReview, .editFieldLayout, .openParentFolder, .shortcutSettings,
            .moveToTrash, .findCommands, .printPhotos, .setCreatorDetails,
            .exportPrimaryDestination, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination,
            .printKeyboardShortcuts, .customizeExportPlugins, .duplicatePhotos, .toggleFocusedSelection, .embedTIFF
        ]
        var unknown = missing.subtracting(individualAdditions)
        for group in groups where group.isSubset(of: unknown) { unknown.subtract(group) }
        guard unknown.isEmpty else { throw ShortcutLibraryError.incompleteSet }
        // Preserve the photographer’s bindings, including commands they explicitly cleared.
        let defaults = ShortcutLibrary.basePreset(id: basePresetID).bindings
        if missing.contains(.exportPrimaryDestination) {
            // Older copies used Export Photos for row one. Move the old defaults
            // from the last row up so each move frees the next key without replacing a custom binding.
            let previous: [(ShortcutCommand, ShortcutModifiers)] = [
                (.exportFourthDestination, [.command, .shift]), (.exportThirdDestination, .command),
                (.exportSecondaryDestination, .shift)
            ]
            for (command, modifiers) in previous where bindings[command] == ShortcutChord(key: "e", modifiers: modifiers) {
                guard let binding = defaults[command],
                      ShortcutLibrary.conflicts(for: binding, command: command, bindings: bindings).isEmpty
                else { continue }
                bindings[command] = binding
            }
        }
        for command in Self.addedMetadataCommands + individualAdditions + surveyCommands where missing.contains(command) {
            guard let binding = defaults[command],
                  ShortcutLibrary.conflicts(for: binding, command: command, bindings: bindings).isEmpty
            else { continue }
            bindings[command] = binding
        }
        return bindings
    }

    struct CommandBinding: Codable {
        let command: String
        let binding: ShortcutChord?

        private enum CodingKeys: String, CodingKey { case command, binding }

        init(command: ShortcutCommand, binding: ShortcutChord?) {
            self.command = command.rawValue
            self.binding = binding
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            command = try container.decode(String.self, forKey: .command)
            binding = try container.decode(ShortcutChord?.self, forKey: .binding)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(command, forKey: .command)
            try container.encode(binding, forKey: .binding)
        }
    }
}
