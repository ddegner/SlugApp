import AppKit
import FrameReviewCore

struct ShortcutModifiers: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let control = Self(rawValue: 1 << 0)
    static let option = Self(rawValue: 1 << 1)
    static let shift = Self(rawValue: 1 << 2)
    static let command = Self(rawValue: 1 << 3)

    private static let entries: [(Self, NSEvent.ModifierFlags, String, String)] = [
        (.control, .control, "control", "⌃"), (.option, .option, "option", "⌥"),
        (.shift, .shift, "shift", "⇧"), (.command, .command, "command", "⌘"),
    ]

    init(rawValue: UInt8) { self.rawValue = rawValue }

    init(_ flags: NSEvent.ModifierFlags) {
        self.init(rawValue: 0)
        for (modifier, flag, _, _) in Self.entries where flags.contains(flag) { insert(modifier) }
    }

    init?(names: [String]) {
        self.init(rawValue: 0)
        for name in names {
            guard let entry = Self.entries.first(where: { $0.2 == name }), insert(entry.0).inserted else { return nil }
        }
    }

    var names: [String] { Self.entries.filter { contains($0.0) }.map { $0.2 } }
    var symbols: String { Self.entries.filter { contains($0.0) }.map { $0.3 }.joined() }

    var nsEventFlags: NSEvent.ModifierFlags {
        Self.entries.reduce(into: []) { flags, entry in
            if contains(entry.0) { flags.insert(entry.1) }
        }
    }

    var isValid: Bool { rawValue & ~UInt8(0b1111) == 0 }
}

struct ShortcutChord: Codable, Hashable, Sendable {
    let key: String
    let modifiers: ShortcutModifiers

    static let windowMinimize = Self(key: "m", modifiers: .command)

    private static let namedKeys: [String: (equivalent: String, label: String)] = [
        "space": (" ", "Space"), "return": ("\r", "Return"), "escape": ("\u{1B}", "Esc"),
        "tab": ("\t", "Tab"), "delete": ("\u{7F}", "Delete"),
        "leftArrow": ("\u{F702}", "←"), "rightArrow": ("\u{F703}", "→"),
        "upArrow": ("\u{F700}", "↑"), "downArrow": ("\u{F701}", "↓"),
    ]

    init(key: String, modifiers: ShortcutModifiers = []) {
        let normalized = Self.normalizedKey(key)
        self.key = normalized == "=" && modifiers.contains(.shift) ? "+" : normalized
        self.modifiers = self.key == "+" ? modifiers.subtracting(.shift) : modifiers
    }

    init?(event: NSEvent) {
        guard event.type == .keyDown || event.type == .keyUp,
              let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return nil }
        let modifiers = ShortcutModifiers(event.modifierFlags)
        let normalized = Self.normalizedKey(characters)
        let key: String
        if characters == "+" || (characters == "=" && modifiers.contains(.shift)) {
            key = "+"
        } else if modifiers.contains(.shift), Self.namedKeys[normalized] == nil, Self.functionNumber(normalized) == nil,
                  let unshifted = event.characters(byApplyingModifiers: []), unshifted.unicodeScalars.count == 1 {
            key = unshifted
        } else {
            key = normalized
        }
        self.init(key: key, modifiers: modifiers)
        guard isValid else { return nil }
    }

    var keyEquivalent: String {
        if let named = Self.namedKeys[key] { return named.equivalent }
        if let number = Self.functionNumber(key), let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
            return String(scalar)
        }
        return key
    }

    var displayLabel: String {
        modifiers.symbols + (Self.namedKeys[key]?.label ?? (key == "-" ? "−" : key.uppercased()))
    }

    var isUnmodified: Bool { modifiers.isEmpty }

    var isReserved: Bool {
        switch modifiers {
        case []: ["escape", "tab", "upArrow", "downArrow"].contains(key)
        case [.shift]: ["tab", "leftArrow", "rightArrow", "upArrow", "downArrow"].contains(key)
        case [.control]: ["a", "b", "d", "e", "f", "h", "k", "l", "n", "o", "p", "t", "v", "y"].contains(key)
        case [.command]: [",", "`", "a", "c", "h", "m", "q", "space", "tab", "v", "w", "x", "z"].contains(key)
        case [.command, .shift]: key == "z"
        case [.command, .option]: ["escape", "h", "space", "t"].contains(key)
        case [.command, .control]: key == "f" || key == "space"
        default: false
        }
    }

    var isValid: Bool {
        guard modifiers.isValid else { return false }
        if Self.namedKeys[key] != nil || Self.functionNumber(key) != nil { return true }
        guard key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .connectorPunctuation, .dashPunctuation,
             .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func normalizedKey(_ value: String) -> String {
        if value == "\u{3}" || value == "\n" { return "return" }
        if value == "−" { return "-" }
        if let name = namedKeys.first(where: { $0.value.equivalent == value })?.key { return name }
        if let name = namedKeys.keys.first(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { return name }
        if value.unicodeScalars.count == 1, let scalar = value.unicodeScalars.first {
            let number = Int(scalar.value) - NSF1FunctionKey + 1
            if (1...20).contains(number) { return "f\(number)" }
        }
        return value.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func functionNumber(_ key: String) -> Int? {
        guard key.first == "f", let number = Int(key.dropFirst()), (1...20).contains(number), key == "f\(number)" else {
            return nil
        }
        return number
    }

    private enum CodingKeys: String, CodingKey { case key, modifiers }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .key)
        let names = try container.decode([String].self, forKey: .modifiers)
        guard let modifiers = ShortcutModifiers(names: names) else {
            throw DecodingError.dataCorruptedError(forKey: .modifiers, in: container, debugDescription: "Invalid shortcut modifiers.")
        }
        self.init(key: key, modifiers: modifiers)
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "Invalid shortcut key.")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(modifiers.names, forKey: .modifiers)
    }
}

enum ShortcutScope: String, CaseIterable, Sendable {
    case application, review, contactSheet, preview, metadata

    var title: String {
        switch self {
        case .application: "Application"
        case .review: "Both Review Windows"
        case .contactSheet: "Contact Sheet"
        case .preview: "Preview"
        case .metadata: "Metadata Editing"
        }
    }

    func isAvailable(in context: Self) -> Bool {
        self == .application || self == context || (self == .review && (context == .contactSheet || context == .preview))
    }

    func overlaps(_ other: Self) -> Bool {
        // Metadata and review commands can share a native menu while an editor owns focus.
        self == .metadata || other == .metadata
            || Self.allCases.contains { isAvailable(in: $0) && other.isAvailable(in: $0) }
    }
}

enum ShortcutCommand: String, CaseIterable, Codable, Identifiable, Sendable {
    case openFolder, openSlugServer, addServerFolder, closeFolder, recheckFolder, reconnectFolder, includeSubfolders, favoriteFolder
    case folderBack, folderForward, jumpToNewest
    case openFolderInFinder, folderInfo, copyFolderPath, duplicateFolder, renameFolder, trashFolder, moveServerFolder
    case settings, reviewSettings, metadataSettings, locationSettings
    #if SLUG_GITHUB
    case checkForUpdates
    #endif
    case ingest, rename, copyPhotos, copyOnServer, duplicatePhotos, exportPhotos
    case exportPrimaryDestination, exportSecondaryDestination, exportThirdDestination, exportFourthDestination
    case printPhotos, revealInFinder, moveToTrash
    case copyToClipboard, selectAllPhotos, toggleFocusedSelection, deselectPhotos, findByFilename, findCommands
    case undoReview, redoReview, editFieldLayout, openParentFolder, shortcutSettings
    case singlePhoto, compareHorizontally, compareVertically, zoomIn, zoomOut, toggleFit, zoomToEye
    case fit, actualSize, linkZoom, pinReference
    case showAll, showSelected, showTagged, showUntagged
    case filterAllRatings, filterUnrated, filterRating1, filterRating2, filterRating3, filterRating4, filterRating5
    case filterAllColors, filterNoColor, filterRed, filterOrange, filterYellow, filterGreen
    case filterBlue, filterPink, filterPurple, filterTrash, clearFilters
    case sortFilename, sortCaptureTime, sortModifiedTime, sortColor, sortRating, sortArrangement
    case editCustomSorts, makeArrangement, reverseSort
    case toggleFolders, toggleDetails, toggleFilmstrip, filmstripBottom, filmstripLeft, togglePanels, resetLayout
    case previousFrame, nextFrame, toggleTag, tag, untag
    case importPairedJPEG, systemPreview, lightTableRows, lightTableColumns, resetLightTable
    case survey, surveyOnSecondDisplay, removeFromSurvey, untagAll
    case rate0, rate1, rate2, rate3, rate4, rate5
    case colorNone, colorRed, colorOrange, colorYellow, colorGreen, colorBlue, colorPink, colorPurple, colorTrash
    case focusCaption, saveMetadata, saveAndNext, saveAndPrevious, copyMetadata, pasteMetadata
    case batchTemplate, setCreatorDetails, embedJPEG, embedTIFF, embedDNG, embedARW, embedCR3, embedNEF
    case showContactSheet, showPreview, showLog, showShortcutHelp, printKeyboardShortcuts, customizeExportPlugins

    var id: String { rawValue }

    var nativeChord: ShortcutChord? {
        switch self {
        case .settings: ShortcutChord(key: ",", modifiers: .command)
        case .copyToClipboard: ShortcutChord(key: "c", modifiers: .command)
        case .selectAllPhotos: ShortcutChord(key: "a", modifiers: .command)
        case .undoReview: ShortcutChord(key: "z", modifiers: .command)
        case .redoReview: ShortcutChord(key: "z", modifiers: [.command, .shift])
        default: nil
        }
    }

    // Shortcut sets can move between distributions.
    #if SLUG_GITHUB
    static let sharedCommands = allCases.filter { $0 != .checkForUpdates }
    #else
    static let sharedCommands = allCases
    #endif

    static let configurableCommands = sharedCommands.filter {
        $0.nativeChord == nil && $0 != .tag && $0 != .untag
    }

    static let ratingCommands: [Self] = [.rate0, .rate1, .rate2, .rate3, .rate4, .rate5]
    static let colorCommands: [Self] = [.colorNone, .colorRed, .colorOrange, .colorYellow, .colorGreen,
                                         .colorBlue, .colorPink, .colorPurple, .colorTrash]
    static let filterScopeCommands: [Self] = [.showAll, .showSelected, .showTagged, .showUntagged]
    static let filterRatingCommands: [Self] = [.filterAllRatings, .filterUnrated, .filterRating1, .filterRating2,
                                                .filterRating3, .filterRating4, .filterRating5]
    static let filterColorCommands: [Self] = [.filterAllColors, .filterNoColor, .filterRed, .filterOrange, .filterYellow,
                                               .filterGreen, .filterBlue, .filterPink, .filterPurple, .filterTrash]
    static let sortCommands: [Self] = [.sortFilename, .sortCaptureTime, .sortModifiedTime, .sortColor, .sortRating, .sortArrangement]
    static let embedCommands: [Self] = [.embedJPEG, .embedTIFF, .embedDNG, .embedARW, .embedCR3, .embedNEF]

    var rating: Int? { Self.ratingCommands.firstIndex(of: self) }

    var color: LocalLabel? {
        Self.colorCommands.firstIndex(of: self).flatMap { LocalLabel(photoMechanicClass: $0) }
    }

    var filter: ReviewFilterCommand? {
        if let index = Self.filterScopeCommands.firstIndex(of: self) { return .scope(ReviewScope.allCases[index]) }
        if let index = Self.filterRatingCommands.firstIndex(of: self) { return index == 0 ? .allRatings : .rating(index - 1) }
        if let index = Self.filterColorCommands.firstIndex(of: self) {
            return index == 0 ? .allColors : LocalLabel(photoMechanicClass: index - 1).map(ReviewFilterCommand.label)
        }
        return nil
    }

    var sort: ReviewSort? {
        switch self {
        case .sortFilename: .filename
        case .sortCaptureTime: .captured
        case .sortModifiedTime: .modified
        case .sortColor: .colorClass
        case .sortRating: .rating
        case .sortArrangement: .arrangement
        default: nil
        }
    }

    var embed: MetadataEmbeddingFormat? {
        switch self {
        case .embedJPEG: .jpeg
        case .embedTIFF: .tiff
        case .embedDNG: .dng
        case .embedARW: .arw
        case .embedCR3: .cr3
        case .embedNEF: .nef
        default: nil
        }
    }

    var scope: ShortcutScope {
        switch self {
        #if SLUG_GITHUB
        case .checkForUpdates: .application
        #endif
        case .openFolder, .openSlugServer, .addServerFolder, .ingest, .settings, .shortcutSettings, .setCreatorDetails,
             .reviewSettings, .metadataSettings, .locationSettings, .showContactSheet, .showPreview, .showLog,
             .showShortcutHelp, .printKeyboardShortcuts, .customizeExportPlugins: .application
        case .singlePhoto, .toggleFit, .zoomToEye, .fit, .actualSize,
             .linkZoom, .pinReference, .toggleFilmstrip, .filmstripBottom, .filmstripLeft, .togglePanels: .preview
        case .saveMetadata, .saveAndNext, .saveAndPrevious: .metadata
        default: .review
        }
    }

    static func matching(_ chord: ShortcutChord, in scope: ShortcutScope, bindings: [Self: ShortcutChord]) -> Self? {
        let reviewWindow = scope == .contactSheet || scope == .preview
        if let command = allCases.first(where: { command in
            guard bindings[command] == chord else { return false }
            if scope == .metadata { return command.usesMetadataEditor }
            return command.shortcutScope(in: bindings).isAvailable(in: scope) || (reviewWindow && command.scope == .metadata)
        }) { return command }
        if reviewWindow, chord == ShortcutChord(key: "=", modifiers: .command),
           bindings[.zoomIn] == ShortcutChord(key: "+", modifiers: .command) { return .zoomIn }
        return nil
    }

    func shortcutScope(in bindings: [Self: ShortcutChord]) -> ShortcutScope {
        // Preserve older sets that assigned the same key to a Preview-only action.
        if self == .toggleFocusedSelection || self == .editCustomSorts, let key = bindings[self],
           bindings.contains(where: { $0.key.scope == .preview && $0.value == key }) { return .contactSheet }
        if self == .editCustomSorts, let key = bindings[self],
           key == bindings[.compareHorizontally] || key == bindings[.compareVertically] { return .contactSheet }
        // Older sets could share a Preview comparison key with the Contact Sheet's sort editor.
        if self == .compareHorizontally || self == .compareVertically,
           let key = bindings[self], key == bindings[.editCustomSorts] { return .preview }
        return scope
    }

    var usesMetadataEditor: Bool {
        switch self {
        case .saveMetadata, .saveAndNext, .saveAndPrevious, .copyMetadata, .pasteMetadata,
             .folderBack, .folderForward: true
        default: false
        }
    }

    var menuGroup: String {
        switch self {
        case .openFolder, .openSlugServer, .addServerFolder, .closeFolder, .recheckFolder, .reconnectFolder, .includeSubfolders, .favoriteFolder,
             .ingest, .rename, .copyPhotos, .duplicatePhotos, .exportPhotos, .printPhotos,
             .exportPrimaryDestination, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination,
             .revealInFinder, .moveToTrash, .systemPreview: "File"
        case .copyToClipboard, .selectAllPhotos, .toggleFocusedSelection, .deselectPhotos,
             .findByFilename, .findCommands, .undoReview, .redoReview: "Edit"
        case .openParentFolder: "File"
        case .settings: AppMetadata.displayName
        #if SLUG_GITHUB
        case .checkForUpdates: AppMetadata.displayName
        #endif
        case .shortcutSettings, .reviewSettings, .metadataSettings, .locationSettings: "Settings"
        case .duplicateFolder, .renameFolder, .trashFolder, .moveServerFolder, .folderInfo, .openFolderInFinder, .copyFolderPath: "Folder Context Menu"
        case .editFieldLayout: "Details"
        case .previousFrame, .nextFrame, .toggleTag, .tag, .untag, .removeFromSurvey, .untagAll,
             .rate0, .rate1, .rate2, .rate3, .rate4, .rate5,
             .colorNone, .colorRed, .colorOrange, .colorYellow, .colorGreen, .colorBlue, .colorPink, .colorPurple, .colorTrash: "Review"
        case .focusCaption, .saveMetadata, .saveAndNext, .saveAndPrevious, .copyMetadata, .pasteMetadata,
             .batchTemplate, .setCreatorDetails, .importPairedJPEG, .embedJPEG, .embedTIFF, .embedDNG, .embedARW, .embedCR3, .embedNEF: "Metadata"
        case .showContactSheet, .showPreview, .showLog: "Window"
        case .showShortcutHelp, .printKeyboardShortcuts, .customizeExportPlugins: "Help"
        default: "View"
        }
    }

    enum Submenu: String {
        case layout = "Light Table Layout"
        case preview = "Preview Layout"
        case zoom = "Zoom"
        case filmstrip = "Filmstrip Position"
        case rating = "Set Rating"
        case label = "Set Color Label"
        case embed = "Embed Saved Metadata"
        case filter = "Filter Photos"
        case filterScope = "Show"
        case stars = "Stars"
        case colors = "Color Labels"
        case sort = "Sort By"
    }

    var menuPath: String { menuPath(title: nil) }

    func menuPath(title override: String?) -> String {
        let title = override ?? self.title
        switch self {
        case .settings: return "\(menuGroup) → \(title)…"
        case .reviewSettings: return "Settings → Review"
        case .metadataSettings: return "Settings → Metadata"
        case .locationSettings: return "Settings → Location Data"
        case .shortcutSettings: return "Settings → Keyboard Shortcuts"
        case .selectAllPhotos: return "Edit → Select All"
        case .tag, .untag: return "Photo Context Menu → \(self == .tag ? "Tag" : "Untag")"
        case .editFieldLayout: return "Details → Metadata → Edit Fields"
        default: break
        }
        let group: [Submenu]
        if rating != nil { group = [.rating] }
        else if color != nil { group = [.label] }
        else if embed != nil { group = [.embed] }
        else if Self.filterScopeCommands.contains(self) { group = [.filter, .filterScope] }
        else if Self.filterRatingCommands.contains(self) { group = [.filter, .stars] }
        else if Self.filterColorCommands.contains(self) { group = [.filter, .colors] }
        else {
            group = switch self {
            case .lightTableRows, .lightTableColumns: [.layout]
            case .singlePhoto, .compareHorizontally, .compareVertically: [.preview]
            case .fit, .actualSize, .toggleFit, .zoomToEye, .zoomIn, .zoomOut: [.zoom]
            case .clearFilters: [.filter]
            case .sortFilename, .sortCaptureTime, .sortModifiedTime, .sortColor, .sortRating, .sortArrangement,
                 .editCustomSorts, .makeArrangement, .reverseSort: [.sort]
            case .filmstripBottom, .filmstripLeft: [.filmstrip]
            default: []
            }
        }
        let leaf = switch self {
        case .lightTableRows: LightTableOrientation.rows.title
        case .lightTableColumns: LightTableOrientation.columns.title
        default: title
        }
        return ([menuGroup] + group.map(\.rawValue) + [leaf]).joined(separator: " → ")
    }

    var title: String {
        if let rating { return ReviewFilterCommand.rating(rating).title }
        if let color { return color == .none ? "No Color" : color.title }
        if let filter { return filter.title }
        if let sort { return sort == .colorClass ? "Color Label" : sort.rawValue }
        if let embed { return embed.rawValue }
        return switch self {
        case .openFolder: "Open Folder…"
        case .openSlugServer: "Open Slug Server…"
        case .addServerFolder: "Add Server Folder…"
        case .closeFolder: "Close Folder"
        case .jumpToNewest: "Jump to Newest Photo"
        case .openFolderInFinder: "Open Folder in Finder"
        case .folderInfo: "Get Folder Info"
        case .copyFolderPath: "Copy Full Folder Path"
        case .duplicateFolder: FolderMutation.duplicate.title
        case .renameFolder: FolderMutation.rename.title
        case .trashFolder: FolderMutation.trash.title
        case .moveServerFolder: "Move Folder…"
        case .settings: "Settings"
        #if SLUG_GITHUB
        case .checkForUpdates: "Check for Updates…"
        #endif
        case .reviewSettings: "Review Settings"
        case .metadataSettings: "Metadata Settings"
        case .locationSettings: "Location Data Settings"
        case .folderBack: "Back to Previous Folder"
        case .folderForward: "Forward to Next Folder"
        case .recheckFolder: "Recheck Folder"
        case .reconnectFolder: "Reconnect Folder…"
        case .includeSubfolders: "Include Subfolders"
        case .favoriteFolder: "Add or Remove Folder from Favorites"
        case .ingest: "Ingest…"
        case .rename: "Rename Selection…"
        case .copyPhotos: "Copy Photos…"
        case .copyOnServer: RemoteFileJobKind.copy.title + "…"
        case .duplicatePhotos: "Duplicate Photos"
        case .exportPhotos: "Export Photos…"
        case .exportPrimaryDestination: "Export to First Destination…"
        case .exportSecondaryDestination: "Export to Second Destination…"
        case .exportThirdDestination: "Export to Third Destination…"
        case .exportFourthDestination: "Export to Fourth Destination…"
        case .printPhotos: "Print…"
        case .revealInFinder: "Reveal in Finder"
        case .moveToTrash: "Move to Trash"
        case .copyToClipboard: "Copy"
        case .selectAllPhotos: "Select All Photos"
        case .toggleFocusedSelection: "Toggle Selection of Current Photo"
        case .undoReview: "Undo"
        case .redoReview: "Redo"
        case .editFieldLayout: "Edit Metadata Field Layout…"
        case .openParentFolder: "Open Parent Folder"
        case .shortcutSettings: "Keyboard Shortcut Settings…"
        case .deselectPhotos: "Deselect Photos"
        case .findByFilename: "Find by Filename…"
        case .findCommands: "Find Commands…"
        case .systemPreview: "Open in macOS Preview"
        case .importPairedJPEG: "Import Metadata from Paired JPEG…"
        case .lightTableRows: "Light Table Rows"
        case .lightTableColumns: "Light Table Columns"
        case .resetLightTable: "Reset Light Table Groups"
        case .survey: ReviewMode.survey.rawValue
        case .surveyOnSecondDisplay: "\(Self.survey.title) on Second Display"
        case .untagAll: "Untag Entire Folder"
        case .removeFromSurvey: "Remove from \(Self.survey.title)"
        case .singlePhoto: "Single Photo"
        case .compareHorizontally: "Compare Horizontally"
        case .compareVertically: "Compare Vertically"
        case .zoomIn: "Zoom In"
        case .zoomOut: "Zoom Out"
        case .toggleFit: "Toggle Fit / 100%"
        case .zoomToEye: "Zoom to Eye"
        case .fit: "Fit"
        case .actualSize: "100%"
        case .linkZoom: "Link Zoom and Pan"
        case .pinReference: "Pin Reference"
        case .clearFilters: "Clear Filters"
        case .editCustomSorts: "Edit Custom Sorts…"
        case .makeArrangement: "Make Arrangement"
        case .reverseSort: "Reverse Order"
        case .toggleFolders: "Toggle Folders Drawer"
        case .toggleDetails: "Toggle Details Drawer"
        case .toggleFilmstrip: "Show/Hide Filmstrip"
        case .filmstripBottom: "Bottom"
        case .filmstripLeft: "Left"
        case .togglePanels: "Show/Hide Preview Panels"
        case .resetLayout: "Reset Layout"
        case .previousFrame: "Previous Photo"
        case .nextFrame: "Next Photo"
        case .toggleTag: "Toggle Tag"
        case .tag: "Tag"
        case .untag: "Untag"
        case .focusCaption: "Edit Caption"
        case .saveMetadata: "Save Metadata"
        case .saveAndNext: "Save & Next"
        case .saveAndPrevious: "Save & Previous"
        case .copyMetadata: "Copy Metadata"
        case .pasteMetadata: "Paste Metadata"
        case .batchTemplate: "Batch Template…"
        case .setCreatorDetails: "Set Creator Details"
        case .showContactSheet: "Contact Sheet"
        case .showPreview: "Preview"
        case .showLog: "Log"
        case .showShortcutHelp: "Keyboard Shortcuts"
        case .printKeyboardShortcuts: "Print keyboard shortcuts"
        case .customizeExportPlugins: "Customize or create export plugins with AI"
        default: preconditionFailure("Handled in the menu command groups above.")
        }
    }
}
