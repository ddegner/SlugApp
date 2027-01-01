import AppKit
import FrameReviewCore

/// Finder sends file URLs, including both members of a RAW/JPEG pair. The scanner
/// owns the mapping from those names to captures, including ambiguous stems.
struct FinderDocuments {
    struct Group {
        let folder: URL
        var lease: FolderLease?
        var photos: [URL] = []
    }
    private(set) var groups: [Group] = []

    init(_ urls: [URL]) {
        var indices: [URL: Int] = [:]
        var seen = Set<URL>()
        for url in urls where url.isFileURL && seen.insert(url.standardizedFileURL).inserted {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isPackageKey]) else { continue }
            let directory = values.isDirectory == true && values.isPackage != true
            guard directory || (values.isRegularFile == true && PhotoFile.Kind.from(extension: url.pathExtension)?.isImage == true)
            else { continue }
            let folder = (directory ? url : url.deletingLastPathComponent()).standardizedFileURL
            let index = indices[folder] ?? groups.count
            if index == groups.count {
                indices[folder] = index
                groups.append(Group(folder: folder))
            }
            if directory { groups[index].lease = FolderLease(url) }
            else { groups[index].photos.append(url.standardizedFileURL) }
        }
    }
}

extension Workspace {
    func openFinderDocuments(_ documents: FinderDocuments) async {
        guard !isQuitting, !hasReviewModal else { return }
        // Only end the search that preceded Open With. An editor opened during
        // authorization or scanning belongs to a newer interaction.
        if documents.groups.first?.photos.isEmpty == false {
            FilenameFindField.endEditing(in: contactSheetWindow)
        }
        var leases: [FolderLease] = []
        var photos: [String: [URL]] = [:]
        let original = activeID
        let navigation = activeTab?.navigationGeneration
        for group in documents.groups {
            guard !isQuitting, !hasReviewModal,
                  activeID == original, activeTab?.navigationGeneration == navigation else { return }
            let lease: FolderLease
            if let grant = group.lease { lease = grant }
            else if let grant = try? await access.open(FolderReference(path: group.folder.path, bookmark: nil)) {
                lease = grant
            } else {
                guard let grant = await requestEnclosingFolder(group.folder) else { continue }
                lease = grant
            }
            leases.append(lease)
            if !group.photos.isEmpty { photos[lease.url.path] = group.photos }
        }
        guard !leases.isEmpty, activeID == original, activeTab?.navigationGeneration == navigation else { return }
        openReviewFolders(leases, profile: nil, presentGrid: true, photosByFolder: photos)
    }

    private func requestEnclosingFolder(_ folder: URL) async -> FolderLease? {
        await withCheckedContinuation { continuation in
            pickFolders("Open Enclosing Folder", prompt: "Open", startingAt: folder, allowingNewFolders: false,
                        message: "Choose “\(folder.lastPathComponent)” to open the photos and their companion files.",
                        onCancel: { continuation.resume(returning: nil) }) { urls in
                guard let url = urls.first, let lease = FolderLease.droppedFolder(url),
                      lease.url.resolvingSymlinksInPath() == folder.resolvingSymlinksInPath() else {
                    self.notice = "The selected folder doesn’t contain the requested photos."
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: lease)
            }
        }
    }

    /// The folder browser scans only the active root. Keep the other roots' requests
    /// until their first activation. Subsequent manual navigation cancels restoration.
    func prepareFinderSelection(in tab: ReviewTab) {
        guard let photos = finderPhotosByFolder.removeValue(forKey: tab.lease.url.path) else { return }
        tab.cancelPendingReviewPosition()
        tab.pendingFinderPhotos = photos
    }

    func finishFinderSelection(in tab: ReviewTab) {
        guard tab === activeTab, !tab.pendingFinderPhotos.isEmpty else { return }
        let requested = tab.pendingFinderPhotos
        tab.pendingFinderPhotos = []
        guard !isQuitting else { return }
        guard !hasReviewModal, pendingMetadataEdit(.editor, in: tab.id) == nil,
              !(contactSheetWindow?.firstResponder is NSTextView) else {
            notice = "Couldn’t select the photos from Finder while a dialog or edit was open. Finish it and try Open With again."
            return
        }
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: tab.lease.url)
        func name(_ file: URL) -> String {
            PhotoLibrary.identifierComponent(file.lastPathComponent, caseSensitive: caseSensitive)
        }
        let names = requested.map(name)
        var remaining = Dictionary(zip(names, requested.map(\.lastPathComponent)), uniquingKeysWith: { first, _ in first })
        var matches: [String: String] = [:]
        let root = tab.resolvedFolder.standardizedFileURL.path
        for capture in tab.captures {
            let directory = capture.directory.standardizedFileURL.path
            guard directory == root || directory == tab.lease.url.path else { continue }
            for file in capture.files where file.kind.isImage {
                let key = name(file.url)
                if remaining.removeValue(forKey: key) != nil { matches[key] = capture.id }
            }
            if remaining.isEmpty { break }
        }
        let ids = names.compactMap { matches[$0] }
        if !remaining.isEmpty { notice = "Couldn’t find \(remaining.values.sorted().joined(separator: ", ")) in the folder." }
        guard let first = ids.first else { return }
        if ids.contains(where: { tab.position[$0] == nil }) {
            resetReviewFilters(in: tab)
        }
        guard ids.allSatisfy({ tab.position[$0] != nil }) else { return }
        if tab.mode == .survey || tab.mode == .compare { setPreviewLayout(.single) }
        tab.selection = Set(ids)
        tab.focus = first
        tab.anchor = first
        tab.contactSheetReveal = ContactSheetRevealRequest(captureID: first)
        // The first key after Open With should act on the photos, even if the sidebar
        // owned focus before the folder was opened.
        Task { @MainActor [weak self, weak tab] in
            await Task.yield()
            guard let self, let tab, self.activeTab === tab, tab.focus == first,
                  let window = self.contactSheetWindow, window.isKeyWindow, self.permitsReviewInteraction(in: window),
                  !(window.firstResponder is NSTextView) else { return }
            self.focusPhoto(in: .contactSheet)
        }
    }
}
