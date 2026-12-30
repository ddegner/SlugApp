import AppKit
import FrameReviewCore
import SwiftUI

/// A location is a link to a control, never a shortcut for changing its value.
struct CommandOption: Hashable, Sendable {
    let command: ShortcutCommand
    let title: String
    let path: String
    let aliases: String

    private init(_ command: ShortcutCommand, _ title: String, section: String? = nil, aliases: String = "") {
        self.command = command
        self.title = title
        self.aliases = aliases
        let parent = switch command {
        case .setCreatorDetails: "Settings → Creator Details"
        case .ingest: "Ingest"
        case .copyPhotos: "Copy Photos"
        case .rename: "Rename"
        case .exportPhotos: "Export"
        case .printPhotos: "Print Layout"
        case .showLog: "Log"
        case .toggleDetails: "Details"
        default: command.menuPath
        }
        path = [parent, section, title].compactMap { $0 }.joined(separator: " → ")
    }

    static let reopenLastFolder = Self(.reviewSettings, "Reopen the last folder on launch", section: "Browsing",
                                       aliases: "restore previous folder at startup")
    static let advance = Self(.reviewSettings, "Auto-advance after rating or tagging", aliases: "auto advance next pick")
    static let jpegPreview = Self(.reviewSettings, "Use paired JPEG or HIF for fit previews and thumbnails", aliases: "prefer jpg raw heif")
    static let inspector = Self(.reviewSettings, "Show Details in the Contact Sheet", aliases: "inspector sidebar")
    static let table = Self(.reviewSettings, "Light Table Layout", aliases: "orientation")
    static let card = Self(.reviewSettings, "Open Ingest when a memory card is connected", section: "Ingest", aliases: "on card insertion")
    static let readOrder = Self(.metadataSettings, "Priority", section: "Metadata Read Order", aliases: "sidecar embedded first original raw developed image jpeg tiff")
    static let saveChangesTo = "Save changes to"
    static let xmp = destination(.sidecar, aliases: "write xmp sidecar file")
    static let raw = destination(.raw, aliases: "embed raw originals")
    static let developedImage = destination(.developedImage, aliases: "embed developed image jpeg & tiff")

    private static func destination(_ source: MetadataReadOrder.Source, aliases: String) -> Self {
        Self(.metadataSettings, source.title, section: saveChangesTo,
             aliases: aliases + " save metadata to " + source.fileExtensions.joined(separator: " ").lowercased())
    }
    static let autoLocation = Self(.locationSettings, "Fill missing place names from photo GPS on ingest",
                                   aliases: "look up missing location data lookup automatic natural earth")
    static let cities = Self(.locationSettings, "Add Country…", section: "Overture Maps",
                             aliases: "offline city data location packs download import file boundaries use my location current country")
    static let geoKey = Self(.locationSettings, "Geoapify API key for reverse geocoding", aliases: "reverse geocoding api online fallback")
    static let online = Self(.locationSettings, "Geoapify",
                             aliases: "look up missing cities online fallback gps if no city matches offline")
    static let creatorFields = Self(.setCreatorDetails, "Edit Fields…", aliases: "customize creator defaults")
    static let shortcutSet = Self(.shortcutSettings, "Shortcut Set", aliases: "keyboard preset")
    static let shortcutSearch = Self(.shortcutSettings, "Search commands or shortcuts")
    static let importSet = Self(.shortcutSettings, "Import…", aliases: "import shortcuts")
    static let exportSet = Self(.shortcutSettings, "Export Active Set…", aliases: "export shortcuts")

    static let incremental = Self(.ingest, "Incremental Ingest", aliases: "skip already imported photos")
    static let sources = Self(.ingest, "Sources", aliases: "camera card")
    static let destinations = Self(.ingest, "Destinations", aliases: "backup folder")
    static let ingestSlug = Self(.ingest, "Slug", section: "Naming")
    static let ingestFolder = Self(.ingest, "Folder Name", section: "Naming Options", aliases: "folder pattern")
    static let ingestNames = Self(.ingest, "File Names", section: "Naming Options", aliases: "filename pattern")
    static let ingestSequence = Self(.ingest, "Number by capture date", section: "Naming Options", aliases: "reset sequence daily")
    static let ingestTemplate = Self(.ingest, "Template", section: "Metadata", aliases: "saved template")
    static let copyParent = Self(.copyPhotos, "Parent folder")
    static let copyName = Self(.copyPhotos, "Folder Name")
    static let components = Self(.copyPhotos, "Files to copy", aliases: "developed image jpeg only jpg only raw only components")
    static let openCopy = Self(.copyPhotos, "Open in new Contact Sheet")
    static let filename = Self(.rename, "Filename", aliases: "rename pattern template slug sequence")
    static let addDestination = Self(.exportPhotos, "Add Destination", aliases: "new exporter plugin")
    static let editDestination = Self(.exportPhotos, "Edit Destination", aliases: "export setup")
    static let removeDestination = Self(.exportPhotos, "Remove Destination")
    static let exportOptions = Self(.exportPhotos, "Export Options", aliases: "reload plugins folders recent exports reorder destination")
    static let pageType = Self(.printPhotos, "Page Type", aliases: "prints strip contact sheet")
    static let printer = Self(.printPhotos, "Format for", aliases: "printer")
    static let paper = Self(.printPhotos, "Paper", aliases: "paper size roll")
    static let orientation = Self(.printPhotos, "Photo Orientation")
    static let units = Self(.printPhotos, "Units", aliases: "millimeters inches")
    static let logJob = Self(.showLog, "Job")
    static let workflow = Self(.showLog, "Workflow")
    static let errors = Self(.showLog, "Errors Only", aliases: "failures")
    static let timeOrder = Self(.showLog, "Time Order", aliases: "newest oldest")
    static let events = Self(.showLog, "Show File Events", section: "Log Options")

    static func details(_ section: InspectorSection) -> Self { Self(.toggleDetails, section.title) }
    static func creator(_ title: String) -> Self { Self(.setCreatorDetails, title) }

    static let all: [Self] = [
        .reopenLastFolder, .advance, .jpegPreview, .inspector, .table, .card,
        .readOrder, .xmp, .developedImage, .raw, .autoLocation,
        .cities, .geoKey, .online, .creatorFields, .shortcutSet, .shortcutSearch, .importSet, .exportSet,
        .incremental, .sources, .destinations, .ingestSlug, .ingestFolder, .ingestNames,
        .ingestSequence, .ingestTemplate, .copyParent, .copyName, .components, .openCopy, .filename,
        .addDestination, .editDestination, .removeDestination, .exportOptions, .pageType, .printer,
        .paper, .orientation, .units, .logJob, .workflow, .errors, .timeOrder, .events
    ] + InspectorSection.allCases.map(details)
}

@MainActor @Observable
final class CommandGuide {
    struct Request {
        let id = UUID()
        let option: CommandOption
        let origin: ReviewWindow
    }
    private(set) var request: Request?

    func reveal(_ option: CommandOption, from origin: ReviewWindow) {
        let next = Request(option: option, origin: origin)
        request = next
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.request?.id == next.id { self?.request = nil }
        }
    }
}

extension Workspace {
    func optionAction(_ option: CommandOption, in mode: ReviewMode) -> ReviewCommandAction {
        let role = mode.window
        guard !isQuitting, !hasReviewModal, !transferReconnectIsKey else { return .unavailable }
        let open: () -> Void
        switch option.command {
        case .toggleDetails:
            guard activeTab?.editingTarget(in: mode).photo != nil,
                  let show = windowCommands(for: role)?.revealDetails else {
                return .init(isEnabled: false, reason: "Inspect a single photo first.") {}
            }
            open = show
        case .exportPhotos where exports.draft != nil:
            guard !exports.isWorking, exports.pickerWindow?.attachedSheet == nil else { return .unavailable }
            open = { self.presentExportWindow?() }
        case .printPhotos where printLayout.selection != nil:
            guard printLayout.activity == nil else { return .unavailable }
            open = { self.presentPrintLayout?() }
        case .showLog:
            open = { self.presentJobLogWindow?() }
        default:
            let parent = reviewCommandAction(option.command, surfaceMode: mode)
            guard parent.isEnabled else { return parent }
            open = parent.perform
        }
        return .init(isEnabled: true) {
            self.commandGuide.reveal(option, from: role)
            open()
        }
    }
}

extension EnvironmentValues {
    @Entry var commandGuide: CommandGuide?
}

extension View {
    func commandOption(_ option: CommandOption) -> some View {
        modifier(CommandOptionHighlight(option: option))
    }

    func commandOptionHost(_ guide: CommandGuide, in role: ReviewWindow? = nil) -> some View {
        ScrollViewReader { proxy in
            self.environment(\.commandGuide, role == nil || role == guide.request?.origin ? guide : nil)
                .task(id: guide.request?.id) {
                    guard let request = guide.request, role == nil || role == request.origin else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(request.option, anchor: .center)
                }
        }
    }
}

private struct CommandOptionHighlight: ViewModifier {
    let option: CommandOption
    @Environment(\.commandGuide) private var guide
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var accessible: Bool

    func body(content: Content) -> some View {
        let request = guide?.request
        let active = request?.option == option
        content
            .id(option)
            .focused($focused)
            .accessibilityFocused($accessible)
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(.tint, lineWidth: 2)
                        .padding(-3).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .task(id: active ? request?.id : nil) {
                guard active else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                focused = true
                accessible = true
            }
    }
}
