import AppKit
import FrameReviewCore

/// A photo has the same members whether the destination is on the Mac
/// or the server. A nil choice means the primary image of each photo.
struct ServerFileSelection {
    static let choices: [CopyPhotoComponents?] = [.both, nil, .developedOnly, .jpegOnly, .rawOnly]
    private let types: Set<ExportFileType>
    private let primaryOnly: Bool

    init(_ choice: CopyPhotoComponents?, sidecars: Bool) {
        var types = CopyPhotoOptions(components: choice ?? .both).fileTypes
        if !sidecars { types.subtract([.audio, .adjustment, .xmp]) }
        self.types = types
        primaryOnly = choice == nil
    }

    func transfer(_ photo: RemotePhoto) -> RemoteDownload? {
        RemoteDownload(photo, types: types, primaryOnly: primaryOnly)
    }
}

/// The sidebar supplies the default for this invocation. The photographer
/// can narrow the transfer at the destination without changing that default.
@MainActor
final class ServerDownloadPicker: NSObject, NSOpenSavePanelDelegate, NSTextFieldDelegate {
    let files = NSPopUpButton(frame: .zero, pullsDown: false)
    let sidecars = NSButton(checkboxWithTitle: "Include sidecars and audio", target: nil, action: nil)

    let subfolders = NSButton(checkboxWithTitle: "Keep subfolders", target: nil, action: nil)

    let pattern = NSTextField()
    let slug = NSTextField()
    let templates = NSPopUpButton(frame: .zero, pullsDown: true)
    let preview = NSTextField(labelWithString: "")
    let saveTemplate = NSButton(checkboxWithTitle: "Save as download template", target: nil, action: nil)
    let openSheet = NSButton(checkboxWithTitle: "Open in new Contact Sheet", target: nil, action: nil)
    weak var workspace: Workspace?
    weak var panel: NSOpenPanel?
    var suggestedParent: FolderLease?
    var templateWarning: String?
    let defaultSlug: String
    let namingDate: Date
    let namingTimeZone: TimeZone

    init(photos: [PhotoCapture], includeCompanions: Bool, hasSubfolders: Bool = false,
         workspace: Workspace? = nil, sourceName: String = "", date: Date = Date(), timeZone: TimeZone = .current) {
        self.workspace = workspace
        defaultSlug = CopyPhotoOptions.folderSlug(sourceName)
        namingDate = date
        namingTimeZone = timeZone
        super.init()
        slug.stringValue = defaultSlug
        subfolders.isHidden = !hasSubfolders
        subfolders.state = hasSubfolders ? .on : .off
        files.autoenablesItems = false
        files.setAccessibilityLabel("Files to download")
        for choice in ServerFileSelection.choices {
            let count: Int
            if let choice, choice != .both {
                let matches = CopyPhotoOptions(components: choice).includes
                count = photos.count(where: matches)
            } else {
                count = photos.count
            }
            let title = choice?.title ?? "Primary file"
            let number = count == photos.count ? "\(count)" : "\(count) of \(photos.count)"
            files.addItem(withTitle: "\(title) (\(number))")
            files.lastItem?.isEnabled = count > 0
        }
        files.selectItem(at: includeCompanions ? 0 : 1)
        sidecars.state = includeCompanions ? .on : .off
        sidecars.isEnabled = photos.contains { $0.files.contains { !$0.kind.isImage } }
    }

    var components: CopyPhotoComponents? { ServerFileSelection.choices[files.indexOfSelectedItem] }
    var includesSidecars: Bool { sidecars.state == .on }

    func transfers(for rows: [RemotePhoto]) -> [RemoteDownload] {
        let selection = ServerFileSelection(components, sidecars: includesSidecars)
        return rows.compactMap { selection.transfer($0) }
    }

    func accessory() -> NSStackView {
        let row = NSStackView(views: [NSTextField(labelWithString: "Files to download"), files])
        row.alignment = .firstBaseline
        let flags = NSStackView(views: [sidecars])
        if !subfolders.isHidden { flags.addArrangedSubview(subfolders) }
        saveTemplate.toolTip = "Save these settings, replacing the download template for the same folder and pattern."
        let finish = NSStackView(views: [openSheet, saveTemplate])
        let controls = NSStackView(views: [filingControls(), row, flags, finish])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        sidecars.widthAnchor.constraint(equalTo: openSheet.widthAnchor).isActive = true
        let size = controls.fittingSize
        controls.setFrameSize(NSSize(width: ceil(size.width) + 12, height: ceil(size.height)))
        return controls
    }

    func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        self.panel = panel
        panel.delegate = self
        panel.prompt = "Download"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.accessoryView = accessory()
        panel.isAccessoryViewDisclosed = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension ServerReview {
    /// Resolve only folders needed by the chosen file types. Check the
    /// entire set before two photos can land at the same path or silently
    /// become a RAW and JPEG pair on the Mac.
    @concurrent private static func prepareDownload(_ photos: [RemoteDownload], paths: [String: [String]],
                                                    in root: IngestDirectorySnapshot) async throws -> [IngestDirectorySnapshot] {
        var folders = [[String]: IngestDirectorySnapshot]()
        var targets = [IngestDirectorySnapshot]()
        for photo in photos {
            guard let path = paths[photo.id], path.allSatisfy(SlugWire.isLeaf) else {
                throw RemoteError("Check the download folders and try again.")
            }
            if let existing = folders[path] {
                targets.append(existing)
                continue
            }
            let destination = path.reduce(root.url) { $0.appendingPathComponent($1, isDirectory: true) }
            let folder = try await ExportSubfolder.prepare(destination.path, in: root)
            folders[path] = folder
            targets.append(folder)
        }
        let grouped = Dictionary(grouping: targets.indices) { "\(targets[$0].device):\(targets[$0].inode)" }
        for indices in grouped.values {
            let names = indices.map { Set(photos[$0].files.map(\.name)) }
            try RemoteExportStage.checkNames(names, in: targets[indices[0]])
        }
        return targets
    }

    func acceptDownload(_ rows: [RemotePhoto], picker: ServerDownloadPicker, parent: URL) {
        do {
            let name = try picker.subfolder(in: parent)
            let transfers = picker.transfers(for: rows)
            guard !transfers.isEmpty else { return }
            let lease = FolderLease(parent)
            guard let root = IngestDirectorySnapshot(lease.url) else { throw RemoteError("Choose the download folder again.") }
            let template = picker.template(in: parent)
            let save = picker.saveTemplate.state == .on ? template : nil
            let checkNames = name != nil || rows.contains { !$0.relativeFolder.isEmpty }
            let paths = checkNames ? Dictionary(uniqueKeysWithValues: rows.map {
                ($0.id, template.keepSubfolders == true ? $0.relativeFolder : [])
            }) : nil
            let destination = name.map { root.url.appendingPathComponent($0, isDirectory: true) } ?? root.url
            message = nil
            download(transfers, root: root, parent: lease, to: destination, paths: paths,
                     open: template.options.completion == .open, save: save)
        } catch { message = error.localizedDescription }
    }

    func stopDownload() {
        guard downloadStatus?.canStop == true else { return }
        downloadStatus?.canStop = false
        downloadStatus?.phase = .stopping
        downloadTask?.cancel()
    }

    private func downloadProgress(_ count: Int, total: Int) {
        downloadStatus?.progress = .init(completed: count, total: total)
        if count == total { downloadStatus?.canStop = false }
    }

    private func download(_ selected: [RemoteDownload], root: IngestDirectorySnapshot, parent: FolderLease,
                          to destination: URL, paths: [String: [String]]?, open: Bool, save: ServerDownloadTemplate?) {
        let total = selected.count
        let job = JobStatus(id: UUID(), workflow: .application, phase: .preparing,
                            progress: .init(completed: 0, total: total), destination: destination.path,
                            canStop: true, titleOverride: "Downloading photos")
        downloadStatus = job
        transferring = true
        downloadTask = Task {
            defer {
                withExtendedLifetime(parent) {}
                downloadTask = nil
                downloadStatus = nil
                transferring = false
            }
            do {
                try Task.checkCancellation()
                let target = try await ExportSubfolder.prepare(destination.path, in: root)
                let targets: [IngestDirectorySnapshot]
                if let paths {
                    targets = try await Self.prepareDownload(selected, paths: paths, in: target)
                } else { targets = [] }
                try Task.checkCancellation()
                downloadStatus?.phase = .running
                if targets.isEmpty {
                    _ = try await client.downloadCopies(selected, to: target.url, expected: target) { count in
                        await self.downloadProgress(count, total: total)
                    }
                } else {
                    for (index, photo) in selected.enumerated() {
                        try Task.checkCancellation()
                        let folder = targets[index]
                        _ = try await client.downloadCopies([photo], to: folder.url, expected: folder, progress: nil)
                        downloadProgress(index + 1, total: total)
                    }
                }
                guard IngestDirectorySnapshot(target.url) == target else {
                    throw RemoteError("The download folder changed. Check the saved copies.")
                }
                guard let workspace, workspace.serverReview === self, !workspace.isQuitting else { return }
                if let save { workspace.rememberDownloadTemplate(save, parent: parent) }
                if open {
                    let lease = FolderLease(target.url, parent: parent)
                    if targets.contains(where: { $0 != target }) { workspace.setFolderIncludesSubfolders(true, at: target.url) }
                    workspace.finishCopyPhotos(at: lease, action: .open)
                }
                downloadStatus?.phase = .done
                if let status = downloadStatus { workspace.showJobOutcome(status) }
            } catch {
                guard var outcome = downloadStatus else { return }
                let stopped = Task.isCancelled || error is CancellationError
                outcome.phase = stopped ? .stopped : .failed
                outcome.canStop = false
                outcome.titleOverride = stopped ? "Download Stopped" : "Download Failed"
                let count = outcome.progress?.completed ?? 0
                let result = "\(count) of \(total) photos saved in \(destination.path)."
                outcome.message = stopped ? result : "\(error.localizedDescription) \(result)"
                message = stopped ? "Download stopped. \(result)" : outcome.message
                if workspace?.serverReview === self { workspace?.showJobOutcome(outcome) }
            }
        }
    }
}
