import AppKit
import FrameReviewCore

/// A preset belongs to the photographer. Several presets can use one installed plugin.
struct ExportDestination: Codable, Equatable, Identifiable {
    struct Plugin: Codable, Equatable {
        var descriptor: ExportPluginDescriptor
        var destination = ""
        var bookmark: Data?
        var options: [String: ExportOptionValue] = [:]
        var embedSavedXMP = true
        var filenamePattern = ""
        var enabledFields: Set<ExportMetadataField>?
        var subfolderPattern: String?
        var fileTypes: Set<ExportFileType>?

        var folderName: String {
            if let key = descriptor.options.first(where: { $0.kind == .subfolder })?.key,
               case let .text(pattern) = options[key], !pattern.isEmpty { return pattern }
            return destination.split(separator: "/").last.map(String.init) ?? destination
        }

        /// Only the two previously JPEG-only packages can upgrade without user review.
        /// Reconstruct the exact previous declaration so unrelated changes still block.
        func upgraded(to current: ExportPluginDescriptor) -> Self? {
            guard descriptor != current, fileTypes == nil, descriptor.protocolVersion == 2,
                  descriptor.acceptedFileKinds == [.raster], descriptor.fileTypes == nil,
                  current.defaultTypes == [.jpeg], current.availableTypes == [.jpeg, .raw, .xmp] else { return nil }
            let oldOptions: [ExportOptionDefinition]
            switch current.identifier {
            case "org.framereview.transmit-sftp":
                guard current.directDestination == nil, current.options.last == .init(key: "subfolder", label: "Subfolder", kind: .subfolder) else { return nil }
                oldOptions = Array(current.options.dropLast())
            case "org.framereview.nextcloud":
                guard current.directDestination == "/Outgoing", current.providesShareURL == true,
                      !destination.contains("/") else { return nil }
                let links = ["Anyone with link, no expiry", "Anyone with link, 30 days"]
                guard current.options.last == .init(key: "access", label: "Sharing", kind: .choice, required: true,
                        choices: ["No public link"] + links, defaultValue: .text("No public link"), noShareValue: "No public link")
                else { return nil }
                oldOptions = Array(current.options.dropLast()) + [
                    .init(key: "access", label: "View and download", kind: .choice, required: true,
                          choices: links, defaultValue: .text(links[0]))
                ]
            default: return nil
            }
            let expected = ExportPluginDescriptor(protocolVersion: 2, identifier: current.identifier,
                displayName: current.displayName, destinationLabel: current.destinationLabel,
                destinationKind: current.destinationKind, acceptedFileKinds: [.raster], options: oldOptions,
                supportsRetry: current.supportsRetry, requestedFields: current.requestedFields,
                providesShareURL: current.providesShareURL)
            guard descriptor == expected else { return nil }
            var copy = self
            copy.descriptor = current
            copy.fileTypes = [.jpeg]
            return copy
        }
    }

    /// Only the photographer can authorize a move folder. Native packages can
    /// suggest the mode, but cannot include a path or grant access to one.
    struct ApplicationMove: Codable, Equatable {
        var folder: FolderReference?
        var subfolderPattern = ""
    }

    enum Target: Codable, Equatable {
        case editor(ExternalEditorTarget)
        case application(path: String, bookmark: Data)
        case website(String)
        case plugin(Plugin)
        // A starter has no host, credentials or executable until the photographer saves setup.
        case sftp
    }

    var id = UUID()
    var name: String
    var target: Target
    var files: ExternalEditorFiles?
    var catalogName: String?
    var catalogBehavior: CatalogBehavior?
    var nativePackage: ExportNativePackage?
    var client: String?
    var mixedValues: ExportMixedValues?
    var copyLinkAutomatically: Bool?
    var applicationMove: ApplicationMove?

    var movesOriginals: Bool { nativePlugin == .openInApplication && applicationMove != nil }

    var icon: String {
        if movesOriginals { return "folder.badge.arrow.forward" }
        return switch target {
        case .editor(.photoshop): "paintbrush"
        case .editor(.captureOne): "camera.aperture"
        case .website, .editor(.wordPress): "globe"
        case .application, .editor: "app"
        case .sftp: "server.rack"
        case .plugin(let settings) where Self.sftpIDs.contains(settings.descriptor.identifier): "server.rack"
        case .plugin(let settings): settings.descriptor.effectiveDestinationKind == .folder ? "folder" : "arrow.up.circle"
        }
    }

    static let sftpIDs = ["org.framereview.sftp", "org.framereview.transmit-sftp"]

    var plugin: Plugin? {
        if case .plugin(let settings) = target { settings } else { nil }
    }

    var websiteAddress: String? {
        if case .website(let address) = target { address } else { nil }
    }

    func websiteURL() throws -> URL {
        guard let address = websiteAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = ExportProtocol.httpsURL(address) else {
            throw HandoffAdmissionError(reason: "Enter a valid HTTPS upload URL.")
        }
        return url
    }

    @MainActor func previewTarget(in draft: ExportDraft) -> String? {
        let raw: String
        if nativePlugin == .captureOneCatalog {
            raw = catalogName ?? "{folder}"
            if catalogBehavior == nil, catalogName != nil { return raw }
        } else if movesOriginals, let move = applicationMove {
            if move.subfolderPattern.isEmpty { return move.folder?.name }
            raw = move.subfolderPattern
        } else if let plugin {
            raw = plugin.subfolderPattern ?? plugin.folderName
            if plugin.descriptor.protocolVersion == 1 { return raw }
        } else { return nil }
        let value = try? TransferNaming.expand(raw) { token in
            switch token {
            case "folder": draft.source.url.lastPathComponent
            case "parentfolder": draft.source.url.deletingLastPathComponent().lastPathComponent
            case "client": client
            case "date": TransferNaming.day(draft.namingDate, in: draft.namingTimeZone)
            default: nil
            }
        }
        return (value ?? raw).split(separator: "/").last.map(String.init)
    }

    static func application(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let selection = ExternalEditorSelection(url: url)
        guard selection.availableURL != nil else {
            throw HandoffAdmissionError(reason: "Choose another installed application.")
        }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        return Self(name: selection.displayName, target: .application(path: url.path, bookmark: bookmark),
                    files: Bundle(url: url)?.bundleIdentifier == ExternalEditorTarget.wordPress.bundleIdentifier ? .jpegOnly : .primaryOriginal)
    }
}

enum ExportDestinationSlot: Int, CaseIterable {
    case primary, secondary, third, fourth

    var command: ShortcutCommand {
        switch self {
        case .primary: .exportPrimaryDestination
        case .secondary: .exportSecondaryDestination
        case .third: .exportThirdDestination
        case .fourth: .exportFourthDestination
        }
    }
}

struct ExportDestinations: Codable, Equatable {
    var items: [ExportDestination] = []
    var selection: UUID?
    private(set) var websitePresetsAdded: Bool? = true

    private static let websitePackage = try? ExportNativePackage.bundled("OpenWebsite")

    static var bundledWebsites: [ExportDestination] {
        guard let package = websitePackage else { return [] }
        return package.presets.compactMap { preset in
            guard var item = try? package.destination(preset) else { return nil }
            item.nativePackage = nil
            return item
        }
    }

    var selected: ExportDestination? { items.first { $0.id == selection } }

    private var selectedIndex: Int? { items.firstIndex { $0.id == selection } }

    func id(at slot: ExportDestinationSlot) -> UUID? {
        guard items.indices.contains(slot.rawValue) else { return nil }
        return items[slot.rawValue].id
    }

    func canReorderSelection(by offset: Int) -> Bool {
        guard let selectedIndex else { return false }
        return items.indices.contains(selectedIndex + offset)
    }

    mutating func reorderSelection(by offset: Int) {
        guard let selectedIndex, items.indices.contains(selectedIndex + offset) else { return }
        let item = items.remove(at: selectedIndex)
        items.insert(item, at: selectedIndex + offset)
    }

    static func initial(for saved: SavedWorkspace) -> Self {
        let preferences = saved.externalEditorPreferences
        var items = [
            NativeExportPlugin.captureOneCatalog.preset(preferences: preferences),
            NativeExportPlugin.openInApplication.preset(preferences: preferences),
            ExportDestination(name: "SFTP", target: .sftp),
            ExportDestination(name: "WordPress", target: .editor(.wordPress), files: .jpegOnly)
        ]
        // Preserve both legacy Capture One recipes without displacing the other shortcuts.
        if preferences?.target == .captureOne,
           let package = try? ExportNativePackage.bundled("CaptureOne"),
           let starters = try? package.presets.map({ try package.destination($0) }) {
            for (index, preset) in starters.enumerated() {
                var item = preset
                item.files = preferences?.files(for: .captureOne, customPath: nil) ?? preset.files
                item.nativePackage = nil
                if index == 0 { items[0] = item } else { items.append(item) }
            }
        }
        // Migrate a former editor only when there is no saved Export order.
        if let path = saved.externalEditorPath {
            let url = URL(filePath: path, directoryHint: .isDirectory)
            if let bookmark = saved.externalEditorBookmark ?? (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])) {
                items.append(ExportDestination(name: url.deletingPathExtension().lastPathComponent,
                                               target: .application(path: path, bookmark: bookmark),
                                               files: saved.externalEditorPreferences?.files(for: .other, customPath: path) ?? .primaryOriginal))
            }
        }
        items += bundledWebsites
        return Self(items: items, selection: items.first?.id)
    }

    static func load(from saved: SavedWorkspace) -> Self {
        guard var presets = saved.exportDestinations else { return initial(for: saved) }
        // Older editor rows inherited a global preference. Snapshot it once.
        for index in presets.items.indices where presets.items[index].files == nil {
            switch presets.items[index].target {
            case .editor(let target):
                presets.items[index].files = saved.externalEditorPreferences?.files(for: target, customPath: nil) ?? .primaryOriginal
            case .application(let path, _):
                presets.items[index].files = saved.externalEditorPreferences?.files(for: .other, customPath: path) ?? .primaryOriginal
            case .plugin, .website, .sftp: break
            }
        }
        // Append once to legacy lists, retaining their order and current selection.
        if presets.websitePresetsAdded != true {
            for var item in bundledWebsites {
                item.name = presets.proposedName(item.name)
                presets.items.append(item)
            }
            presets.websitePresetsAdded = true
        }
        return presets
    }

    func proposedName(_ base: String) -> String {
        var candidate = base
        var number = 2
        while items.contains(where: { $0.name.localizedCaseInsensitiveCompare(candidate) == .orderedSame }) {
            candidate = "\(base) \(number)"
            number += 1
        }
        return candidate
    }

    func duplicate(_ source: ExportDestination) -> ExportDestination {
        var copy = source
        copy.id = UUID()
        copy.name = proposedName("\(source.name) Copy")
        return copy
    }

    mutating func put(_ destination: ExportDestination) throws {
        var item = destination
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .website = item.target {
            item.target = .website(try item.websiteURL().absoluteString)
        }
        if item.nativePlugin == .captureOneCatalog, let preferred = item.catalogName {
            let name = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, item.catalogBehavior != nil { try ExportNaming.validateCatalog(name) }
            item.catalogName = name.isEmpty ? nil : CaptureOneCatalogRequest.normalizedName(name)
            guard name.isEmpty || item.catalogName != nil else {
                throw HandoffAdmissionError(reason: "Enter a catalog name without slashes, colons or leading periods.")
            }
        }
        if item.nativePlugin == .captureOneCatalog, item.catalogBehavior == .addOrCreate, item.catalogName == nil {
            item.catalogName = "{folder}"
        }
        if let move = item.applicationMove {
            guard item.movesOriginals, let folder = move.folder, folder.bookmark != nil, !folder.path.isEmpty else {
                throw HandoffAdmissionError(reason: "Choose a folder for Move and Open.")
            }
        }
        guard !item.name.isEmpty else { throw HandoffAdmissionError(reason: "Enter a destination name.") }
        guard !items.contains(where: { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame }) else {
            throw HandoffAdmissionError(reason: "Give this destination a different name.")
        }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
        selection = item.id
    }

    mutating func removeSelected() {
        guard let index = selectedIndex else { return }
        items.remove(at: index)
        selection = items.isEmpty ? nil : items[min(index, items.count - 1)].id
    }

    func moving(by delta: Int) -> UUID? {
        guard let index = selectedIndex else { return items.first?.id }
        return items[min(max(index + delta, 0), items.count - 1)].id
    }
}

extension ExportDraft {
    // Only an unconfigured starter may use either installed SFTP plugin. Once
    // saved, its descriptor and settings follow the normal plugin identity checks.
    private var sftpPlugin: InstalledExportPlugin? {
        for id in ExportDestination.sftpIDs {
            if let plugin = plugins.first(where: { $0.id == id }) { return plugin }
        }
        return nil
    }

    func itemForSetup(_ item: ExportDestination) -> ExportDestination? {
        guard item.target == .sftp else { return item }
        guard let sftpPlugin else { return nil }
        var setup = item
        setup.target = .plugin(.init(descriptor: sftpPlugin.descriptor, embedSavedXMP: defaultEmbedSavedXMP))
        return setup
    }

    var canEditSelectedDestination: Bool {
        guard let item = destinations.selected else { return false }
        if item.target == .sftp { return sftpPlugin != nil }
        if let package = item.nativePackage { return nativePackages.contains { $0.id == package.id && $0.action == item.nativePlugin } }
        guard let settings = item.plugin else { return true }
        return plugins.contains { $0.id == settings.descriptor.identifier }
    }

    func chooseDestination(_ id: UUID?) {
        destinations.selection = id
        select(nil)
        filenamePattern = ""
        resolution = .init()
        valuePrompt = nil
        if destinations.selected?.target == .sftp, sftpPlugin == nil {
            error = "Install the SFTP or Transmit SFTP plugin, then choose Reload Plugins."
            return
        }
        if let package = destinations.selected?.nativePackage, !nativePackages.contains(package) {
            error = "Reload \(package.displayName) or review its updated settings."
            return
        }
        if let move = destinations.selected?.applicationMove {
            restore(move)
            return
        }
        guard let settings = destinations.selected?.plugin else { return }
        guard let installed = plugins.first(where: { $0.id == settings.descriptor.identifier }) else {
            error = "Install \(settings.descriptor.displayName) and reload plugins."
            return
        }
        if let migrated = settings.upgraded(to: installed.descriptor),
           let index = destinations.items.firstIndex(where: { $0.id == id }) {
            destinations.items[index].target = .plugin(migrated)
            restore(migrated)
            return
        }
        guard installed.descriptor == settings.descriptor else {
            error = "This plugin changed. Review and save its settings."
            return
        }
        restore(settings)
    }

    func restore(_ settings: ExportDestination.Plugin) {
        select(settings.descriptor.identifier)
        guard let descriptor = plugin?.descriptor else { return }
        embedSavedXMP = settings.embedSavedXMP
        filenamePattern = settings.filenamePattern
        fileTypes = (settings.fileTypes ?? settings.descriptor.defaultTypes).intersection(descriptor.availableTypes)
        if descriptor == settings.descriptor {
            options = settings.options
            enabledFields = settings.enabledFields ?? []
            subfolderPattern = settings.subfolderPattern ?? ""
        }
        if descriptor.effectiveDestinationKind == .text {
            if settings.descriptor.effectiveDestinationKind == .text { destinationText = settings.destination }
        } else if let bookmark = settings.bookmark {
            restoreFolder(path: settings.destination, bookmark: bookmark)
        }
    }

    func restore(_ move: ExportDestination.ApplicationMove) {
        subfolderPattern = move.subfolderPattern
        if let folder = move.folder, let bookmark = folder.bookmark {
            restoreFolder(path: folder.path, bookmark: bookmark)
        }
    }

    private func restoreFolder(path: String, bookmark: Data) {
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            try setDestinationFolder(url)
            guard destinationSnapshot?.url.path == path else { throw CocoaError(.fileReadNoSuchFile) }
        } catch {
            clearDestinationFolder()
            self.error = "Choose the folder again in Edit Destination."
        }
    }

    func applicationMoveSettings(for item: ExportDestination) throws -> ExportDestination.ApplicationMove {
        guard let folder = destinationFolder, let snapshot = destinationSnapshot,
              IngestDirectorySnapshot(folder.url) == snapshot else {
            throw HandoffAdmissionError(reason: "Choose a folder for Move and Open.")
        }
        try exportNaming(for: item).validate()
        return try .init(folder: FolderReference(path: snapshot.url.path, bookmark: folder.bookmarkData()),
                         subfolderPattern: subfolderPattern)
    }

    func pluginSettings() throws -> ExportDestination.Plugin {
        guard let descriptor = plugin?.descriptor, !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HandoffAdmissionError(reason: "Choose a destination.")
        }
        try descriptor.validateOptions(options)
        try descriptor.validateSelection(fileTypes)
        try exportNaming().validate()
        guard enabledFields.isSubset(of: Set(descriptor.requestedFields ?? [])) else {
            throw HandoffAdmissionError(reason: "Review the plugin’s requested fields.")
        }
        return try ExportDestination.Plugin(descriptor: descriptor, destination: destination,
                                             bookmark: destinationFolder?.bookmarkData(), options: options,
                                             embedSavedXMP: embedSavedXMP, filenamePattern: filenamePattern,
                                             enabledFields: enabledFields.isEmpty ? nil : enabledFields,
                                             subfolderPattern: subfolderPattern.isEmpty ? nil : subfolderPattern,
                                             fileTypes: fileTypes)
    }

    var filenameStem: ExportJobStager.FilenameStem? {
        guard !filenamePattern.isEmpty else { return nil }
        let pattern = filenamePattern
        let date = namingDate
        let zone = namingTimeZone
        return { capture, index in
            try TransferNaming(slug: "").render(pattern, for: .filename(original: capture.storageStem, offset: index),
                                               on: date, timeZone: zone)
        }
    }

    func exampleFilename() throws -> String? {
        guard let filenameStem, let capture = captures.first else { return nil }
        let stem = try filenameStem(capture, 0)
        guard let file = capture.files.first(where: { fileTypes.contains(ExportFileType($0)) }) else {
            return nil
        }
        return stem + "." + file.url.pathExtension
    }
}

extension Workspace {
    func removeExportDestination(from draft: ExportDraft, undoManager: UndoManager?) {
        guard let item = draft.destinations.selected,
              let index = draft.destinations.items.firstIndex(where: { $0.id == item.id }) else { return }
        guard let undoManager else {
            draft.error = "Undo is unavailable. The destination was kept."
            return
        }
        changeExportDestination(item, at: index, restoring: false, in: draft, undoManager: undoManager)
    }

    // Replay just this row. The photographer may have edited or added other presets since removal.
    private func changeExportDestination(_ item: ExportDestination, at index: Int, restoring: Bool,
                                         in draft: ExportDraft, undoManager: UndoManager) {
        guard exports.draft === draft, exports.canChangeDestination else { return }
        if restoring {
            guard !draft.destinations.items.contains(where: {
                $0.id == item.id || $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame
            }) else {
                draft.error = "A destination named “\(item.name)” already exists."
                return
            }
            draft.destinations.items.insert(item, at: min(index, draft.destinations.items.count))
            draft.chooseDestination(item.id)
        } else {
            guard draft.destinations.items.contains(item) else {
                draft.error = "The destination changed. Its new settings were kept."
                return
            }
            if draft.destinations.selection == item.id {
                draft.destinations.removeSelected()
                draft.chooseDestination(draft.destinations.selection)
            } else {
                draft.destinations.items.removeAll { $0.id == item.id }
            }
        }
        saveDestinations(draft)
        undoManager.registerUndo(withTarget: draft) { [weak self, weak undoManager] draft in
            MainActor.assumeIsolated {
                guard let undoManager else { return }
                self?.changeExportDestination(item, at: index, restoring: !restoring, in: draft, undoManager: undoManager)
            }
        }
        undoManager.setActionName("Remove Destination")
    }

    func saveDestinations(_ draft: ExportDraft) {
        guard saved.exportDestinations != draft.destinations else { return }
        saved.exportDestinations = draft.destinations
        saveWorkspace()
    }
}
