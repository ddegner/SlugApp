import FrameReviewCore

extension CommandSearch {
    enum Workflow: String, Sendable {
        case importing, browsing, culling, comparing, captioning, organizing, delivering
    }

    /// Task phrases are search-only. Named equivalents from other applications also appear in help.
    struct Vocabulary: Sendable {
        let workflow: Workflow
        let symbol: String
        let title: String
        let phrases: [String]
        let aliases: [Alias]
    }

    static func vocabulary(for command: ShortcutCommand) -> Vocabulary {
        func entry(_ workflow: Workflow, _ symbol: String, _ phrases: String...,
                   title: String? = nil, aliases: [Alias] = []) -> Vocabulary {
            Vocabulary(workflow: workflow, symbol: symbol, title: title ?? command.title,
                       phrases: phrases, aliases: aliases)
        }

        if let rating = command.rating {
            return ratingVocabulary(rating, filtering: false)
        }
        if let label = command.color {
            return colorVocabulary(label, filtering: false)
        }
        if let filter = command.filter {
            switch filter {
            case .rating(let rating): return ratingVocabulary(rating, filtering: true)
            case .label(let label): return colorVocabulary(label, filtering: true)
            case .allRatings: return entry(.culling, filterSymbol, "clear star filter", title: "Show All Ratings")
            case .allColors: return entry(.culling, filterSymbol, "clear color filter", title: "Show All Colors")
            case .scope(.all): return entry(.culling, filterSymbol, "all frames", "all photos", title: "Include All Photos")
            case .scope(.selected): return entry(.culling, filterSymbol, "selection only", "selected only", title: "Show Selected")
            case .scope(.picks):
                return entry(.culling, filterSymbol, "picks", "show keepers", "only picks", "only tagged",
                             "show only tagged", "show only picks", "show my picks", "tagged only", title: "Show Tagged",
                             aliases: [Alias(lightroom, "Pick Flag Filter", "Show Picks", "Show Picked", "Show Flagged",
                                             "Filter Picks", "Picked Only", "Flagged Only")])
            case .scope(.untagged):
                return entry(.culling, filterSymbol, "untagged only", "show unpicked", title: "Show Untagged",
                             aliases: [Alias(lightroom, "Unflagged Filter", "Show Unflagged", "Unflagged Only")])
            }
        }
        if let sort = command.sort {
            let phrases: [String] = switch sort {
            case .rating: ["sort by stars", "sort by star rating", "order by rating"]
            case .colorClass: ["sort by color", "sort by label", "sort by colour"]
            case .captured: ["sort by date", "chronological", "sort by time taken"]
            case .modified: ["sort by modified", "last modified"]
            case .filename: ["sort by name", "alphabetical"]
            case .arrangement: ["manual order", "custom order"]
            case .custom: []
            }
            return Vocabulary(workflow: .organizing, symbol: "arrow.up.arrow.down",
                              title: "Sort by \(command.title.capitalized)", phrases: phrases, aliases: [])
        }
        if let format = command.embed {
            return entry(.captioning, "doc.badge.arrow.up", "write metadata to \(format.rawValue)",
                         title: "Embed Saved Metadata in \(command.title)")
        }

        // Menu titles and active keys continue to come from the shortcut catalog and library.
        switch command {
        case .addServerFolder: return entry(.importing, "server.rack", "pair server", "forget server", "manage server", "ssh port")
        case .openSlugServer: return entry(.importing, "server.rack", "remote photos", "connect to server", "archive")
        case .openFolder: return entry(.importing, "folder", "browse folder", "open photos")
        case .ingest:
            return entry(.importing, "sdcard", "download card", "download from card", "download memory card",
                         "import photos", "import memory card", "copy from card", "offload card", "import sd card", "incremental ingest",
                         aliases: [Alias(bridge, "Get Photos From Camera", "Import From Camera", "Import From Card",
                                         "Card Import", "Download From Camera")])
        case .closeFolder: return entry(.browsing, "folder.badge.minus", "close tab")
        case .reconnectFolder: return entry(.browsing, "externaldrive", "reconnect drive", "locate missing folder")
        case .recheckFolder:
            return entry(.browsing, "arrow.clockwise", "refresh folder", "reload folder",
                         aliases: [Alias(cameraBits, "Rescan", "Rescan Folder")])
        case .includeSubfolders:
            return entry(.browsing, "folder.badge.plus", "include nested folders",
                         aliases: [Alias("Ingest", "Show Photos in Subfolders", "Recursive", "Nested Folders")])
        case .jumpToNewest: return entry(.browsing, "arrow.down.to.line", "latest arrival", "jump to latest photo", "new photos")
        case .openFolderInFinder: return entry(.browsing, "folder", "reveal current folder", "show current folder in finder")
        case .folderInfo: return entry(.browsing, "info.circle", "get info", "folder information")
        case .copyFolderPath: return entry(.browsing, "doc.on.doc", "copy path", "copy folder path", "copy pathname")
        case .moveServerFolder: return entry(.organizing, "folder", "move current folder", "move server folder")
        case .duplicateFolder: return entry(.organizing, "plus.square.on.square", "duplicate current folder")
        case .renameFolder: return entry(.organizing, "pencil", "rename current folder")
        case .trashFolder: return entry(.organizing, "trash", "trash folder", "trash current folder")
        case .settings: return entry(.browsing, "gearshape", "preferences", "open settings")
        #if SLUG_GITHUB
        case .checkForUpdates: return entry(.browsing, "arrow.down.circle", "software update", "latest version")
        #endif
        case .reviewSettings: return entry(.browsing, "gearshape", "review preferences")
        case .metadataSettings: return entry(.captioning, "tag", "metadata preferences", "save modes")
        case .locationSettings: return entry(.browsing, "map", "location settings", "location data preferences")
        case .favoriteFolder: return entry(.organizing, "star", "bookmark folder", "favorite folder")
        case .folderBack: return entry(.browsing, "chevron.left", "go back")
        case .folderForward: return entry(.browsing, "chevron.right", "go forward")
        case .findByFilename: return entry(.browsing, "magnifyingglass", "search filenames", "find by name", "file name")
        case .showContactSheet:
            return entry(.browsing, "square.grid.2x2", "thumbnail grid", "back to thumbnails",
                         aliases: [Alias(lightroom, "Grid View", "Grid"), Alias(captureOne, "Image Browser", "Browser")])
        case .showPreview:
            return entry(.browsing, "photo", "open photo", "view photo", "large preview",
                         aliases: [Alias(lightroom, "Loupe View", "Loupe"), Alias(captureOne, "Viewer")])
        case .previousFrame: return entry(.browsing, "arrow.left", "previous frame", "previous image")
        case .nextFrame: return entry(.browsing, "arrow.right", "next frame", "next image")
        case .zoomIn: return entry(.browsing, "plus.magnifyingglass", "enlarge", "bigger thumbnails")
        case .zoomOut: return entry(.browsing, "minus.magnifyingglass", "smaller thumbnails")
        case .fit:
            return entry(.browsing, "arrow.down.right.and.arrow.up.left", "fit window",
                         aliases: [Alias(photoshop, "Fit on Screen", "Fit to Screen"), Alias(captureOne, "Zoom to Fit")])
        case .actualSize:
            return entry(.browsing, "1.magnifyingglass", "full resolution", "100 percent",
                         aliases: [Alias(photoshop, "Actual Pixels", "Actual Size"), Alias(lightroom, "1:1", "One to One")])
        case .toggleFit: return entry(.browsing, "magnifyingglass", "toggle zoom", "zoom to 100")
        case .zoomToEye: return entry(.culling, "eye", "check focus", "check sharpness", "eye focus", "inspect eyes")
        case .toggleFolders:
            return entry(.browsing, "sidebar.left", "show folders", "hide folders", "folder sidebar", "folder panel")
        case .toggleFilmstrip: return entry(.browsing, "film", "film strip", "thumbnail strip")
        case .filmstripBottom: return entry(.browsing, "rectangle.bottomthird.inset.filled", title: "Filmstrip at Bottom")
        case .filmstripLeft: return entry(.browsing, "rectangle.leftthird.inset.filled", title: "Filmstrip on Left")
        case .togglePanels:
            return entry(.browsing, "rectangle", "hide interface", "hide tools",
                         aliases: [Alias("Ingest", "Focus Mode", "Hide Panels", "Hide Sidebars")])
        case .resetLayout: return entry(.browsing, "arrow.counterclockwise", "restore panels", "reset workspace")
        case .findCommands: return entry(.browsing, "command", "command palette", "command search")
        case .showShortcutHelp: return entry(.browsing, "keyboard", "hotkeys", "key bindings", "cheat sheet", "shortcuts")
        case .printKeyboardShortcuts:
            return entry(.browsing, "doc.text", "print shortcuts", "print hotkeys", "print cheat sheet",
                         "shortcut card", "shortcut pdf", "keyboard shortcuts pdf", "photo review shortcuts", "print key bindings")
        case .systemPreview: return entry(.browsing, "macwindow", "system preview")
        case .importPairedJPEG: return entry(.captioning, "photo.stack", "import paired metadata")
        case .lightTableRows, .lightTableColumns: return entry(.browsing, "rectangle.grid.2x2", "light table layout")
        case .resetLightTable: return entry(.browsing, "arrow.counterclockwise", "reset rows", "reset columns")
        case .showLog: return entry(.browsing, "list.bullet.rectangle", "job log", "transfer history")

        case .toggleTag: return entry(.culling, "tag", "toggle pick", "toggle flag")
        case .tag:
            return entry(.culling, "tag.fill", "mark as keeper", "flag", "tag photos", "mark picks", "tag selected in view",
                         aliases: [Alias(lightroom, "Flag as Pick", "Pick", "Flag Photo as a Pick")])
        case .untag:
            return entry(.culling, "tag.slash", "remove tag", "unpick", "remove pick", "untag selected in view",
                         aliases: [Alias(lightroom, "Unflag", "Remove Pick Flag")])
        case .untagAll: return entry(.culling, "tag.slash", "untag all", "clear all tags", "remove all picks")
        case .clearFilters: return entry(.culling, "line.3.horizontal.decrease.circle", "reset filters", "remove filters",
                                        "clear all filters", "show all photos", "where did my photos go")
        case .copyToClipboard: return entry(.organizing, "doc.on.doc", "copy filenames", "copy photos to clipboard", "command c")
        case .selectAllPhotos: return entry(.culling, "square.grid.3x3", "select all", "select all images", "command a")
        case .toggleFocusedSelection:
            return entry(.culling, "checkmark.square", "select focused photo", "deselect focused photo", "toggle selection")
        case .undoReview: return entry(.browsing, "arrow.uturn.backward", "undo last change", "command z")
        case .redoReview: return entry(.browsing, "arrow.uturn.forward", "redo last change", "shift command z")
        case .openParentFolder: return entry(.browsing, "arrow.up.folder", "up one folder", "enclosing folder", "go up")
        case .shortcutSettings: return entry(.browsing, "keyboard", "edit shortcuts", "remap keys", "assign shortcut", "key bindings")
        case .editFieldLayout: return entry(.captioning, "slider.horizontal.3", "edit layout", "hidden fields", "show hidden fields", "reorder fields", "customize iptc")
        case .deselectPhotos: return entry(.culling, "square.dashed", "select none", "clear selection", "deselect all")

        case .singlePhoto: return entry(.comparing, "photo", "one up", "1 up", "single view", "exit compare")
        case .compareHorizontally:
            return entry(.comparing, "rectangle.split.2x1", "compare two photos", "compare images",
                         aliases: [Alias(lightroom, "Compare View", "Compare Side by Side", "Side by Side")])
        case .compareVertically: return entry(.comparing, "rectangle.split.1x2", "compare stacked", "top and bottom")
        case .linkZoom: return entry(.comparing, "link", "sync pan", "zoom together",
                                     aliases: [Alias(lightroom, "Link Focus", "Sync Zoom")])
        case .pinReference:
            return entry(.comparing, "pin", "keep reference", "lock reference",
                         aliases: [Alias(captureOne, "Set as Compare Variant", "Compare Variant", "Pin Compare Variant")])
        case .survey:
            return entry(.comparing, "square.grid.2x2", "compare keepers", "compare flagged", "compare my picks",
                         "compare tagged", "lighttable", aliases: [Alias(lightroom, "Survey View", "Survey", "Compare Picks", "Light Table"),
                                                                   Alias(AppMetadata.displayName, "Compare Tagged Photos")])
        case .surveyOnSecondDisplay:
            return entry(.comparing, "display.2", "light table second monitor",
                         aliases: [Alias(lightroom, "Survey on Second Monitor", "Second Monitor Survey")])
        case .removeFromSurvey: return entry(.comparing, "tag.slash", "untag this photo", "remove from survey")

        case .focusCaption: return entry(.captioning, "pencil", "add caption", "write caption", "edit description", "caption selected")
        case .toggleDetails:
            return entry(.captioning, "sidebar.right", "show details", "hide details", "metadata panel", "inspector", "show metadata",
                         aliases: [Alias(cameraBits, "IPTC Info", "Metadata IPTC Info")])
        case .copyMetadata: return entry(.captioning, "doc.on.doc", "copy iptc", "copy editorial metadata")
        case .pasteMetadata: return entry(.captioning, "doc.on.clipboard", "paste iptc", "paste editorial metadata")
        case .saveMetadata: return entry(.captioning, "square.and.arrow.down", "save caption", "save iptc")
        case .saveAndNext: return entry(.captioning, "arrow.right", "save and next", "save next caption")
        case .saveAndPrevious: return entry(.captioning, "arrow.left", "save and previous", "save previous caption")
        case .setCreatorDetails:
            return entry(.captioning, "person.text.rectangle", "creator defaults", "photographer details",
                         "photographer metadata", "set credit", "caption writer", "byline", "copyright",
                         title: "Enter Creator Details")
        case .batchTemplate:
            return entry(.captioning, "text.badge.plus", "batch caption", "caption a batch", "apply metadata template",
                         "batch metadata", "bulk caption", "caption multiple photos",
                         aliases: [Alias(cameraBits, "IPTC Stationery Pad", "Stationery Pad", "Stationery"),
                                   Alias(cameraBits, "Metadata (IPTC) Template", "IPTC Template", "Metadata Template")])

        case .rename: return entry(.organizing, "pencil.and.outline", "rename files", "rename photos",
                                   aliases: [Alias(bridge, "Batch Rename", "Rename Batch")])
        case .editCustomSorts: return entry(.organizing, "list.number", "manage sorts")
        case .makeArrangement: return entry(.organizing, "square.grid.3x3", "arrange manually", "reorder photos")
        case .reverseSort: return entry(.organizing, "arrow.up.arrow.down", "reverse sort")
        case .revealInFinder: return entry(.organizing, "folder", "show in finder", "locate file")
        case .moveToTrash: return entry(.organizing, "trash")

        case .duplicatePhotos: return entry(.delivering, "plus.square.on.square", "duplicate selection", "copy in place")
        case .copyOnServer: return entry(.delivering, "server.rack", "copy photos on server", "copy to server folder")
        case .copyPhotos: return entry(.delivering, "document.on.document", "copy files", "copy originals")
        case .exportPhotos: return entry(.delivering, "square.and.arrow.up", "export selection", "export selected photos",
                                        "export images", "deliver photos", "export jpeg", "open export window", "choose destination",
                                        "open in editor", "external editor", "Photoshop", "FTP", "SFTP", "Nextcloud", "open selects", "capture one",
                                        aliases: [Alias(captureOne, "Open With"), Alias(cameraBits, "Edit in Default Editor")])
        case .exportPrimaryDestination:
            return entry(.delivering, "square.and.arrow.up", "primary export", "first export destination", "export 1")
        case .exportSecondaryDestination:
            return entry(.delivering, "square.and.arrow.up", "secondary export", "second export destination", "export 2")
        case .exportThirdDestination:
            return entry(.delivering, "square.and.arrow.up", "third export", "third export destination", "export 3")
        case .exportFourthDestination:
            return entry(.delivering, "square.and.arrow.up", "fourth export", "fourth export destination", "export 4")
        case .customizeExportPlugins:
            return entry(.delivering, "arrow.up.right.square", "export plugins", "create export plugin", "plugin source",
                         "plugin examples", "export extensions", "plugins", "github", "ai")
        case .printPhotos: return entry(.delivering, "printer", "print photos")
        default: preconditionFailure("Command missing from search vocabulary: \(command)")
        }
    }

    private static let filterSymbol = "line.3.horizontal.decrease"
    private static let lightroom = "Lightroom Classic"
    private static let cameraBits = "Camera Bits"
    private static let captureOne = "Capture One"
    private static let bridge = "Adobe Bridge"
    private static let photoshop = "Photoshop"

    private static func ratingVocabulary(_ rating: Int, filtering: Bool) -> Vocabulary {
        let phrases: [String]
        let title: String
        if rating == 0 {
            title = filtering ? "Toggle Unrated Filter" : "Clear Rating"
            phrases = filtering ? ["show unrated", "filter unrated", "show no stars"]
                                : ["remove rating", "remove stars", "clear stars", "no stars", "rate zero", "0 stars"]
        } else {
            let stars = ReviewFilterCommand.rating(rating).title
            title = filtering ? "Toggle \(rating)-Star Filter" : "Set \(stars)"
            let numbers = [String(rating), ["one", "two", "three", "four", "five"][rating - 1]]
            phrases = numbers.flatMap { number in
                let value = "\(number) \(rating == 1 ? "star" : "stars")"
                if filtering {
                    return ["show \(value)", "filter \(value)", "filter by \(value)", "find \(value)", "\(value) filter"]
                }
                return [value, "rate \(number)", "rate \(value)", "set \(value)", "give \(value)"]
            }
        }
        return Vocabulary(workflow: .culling, symbol: filtering ? filterSymbol : "star", title: title,
                          phrases: phrases, aliases: [])
    }

    private static func colorVocabulary(_ label: LocalLabel, filtering: Bool) -> Vocabulary {
        let title: String
        let phrases: [String]
        if label == .none {
            title = filtering ? "Toggle No Color Filter" : "Clear Color Label"
            phrases = filtering ? ["show unlabeled", "show no color", "filter no color"] : ["remove label", "clear color", "no label"]
        } else {
            title = filtering ? "Toggle \(label.title) Filter" : "Set \(label.title) Label"
            let colors = label.title == label.rawValue ? [label.title] : [label.title, label.rawValue]
            phrases = colors.flatMap { color in
                filtering ? ["show \(color) labels", "filter \(color)", "filter by \(color)", "find \(color)", "\(color) filter"]
                          : ["\(color) label", "label \(color)", "color class \(color)", "\(color) color class", "color \(color)", "set \(color)", "mark \(color)"]
            }
        }
        return Vocabulary(workflow: .culling, symbol: filtering ? filterSymbol : "circle.fill", title: title,
                          phrases: phrases, aliases: [])
    }
}
