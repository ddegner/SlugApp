import Foundation
import FrameReviewCore

enum FolderMutation: Equatable, Sendable {
    case duplicate, rename, trash

    var title: String {
        switch self {
        case .duplicate: "Duplicate Folder"
        case .rename: "Rename Folder"
        case .trash: "Move Folder to Trash"
        }
    }

    var changesSource: Bool { self != .duplicate }
}

extension Workspace {
    func requestFolderMutation(_ mutation: FolderMutation, at location: FolderBrowserLocation, in window: ReviewWindow) {
        guard canAcceptFolderTransfer else { return }
        let expected = tabs.first { $0.lease.url.path == location.reference.path }?.scanRootIdentity
        Task {
            do {
                let source = try await access.openBrowseFolder(location.reference, within: location.authorization ?? location.reference)
                let identity = try await Task.detached(priority: .userInitiated) {
                    let url = source.url
                    let values = try url.resourceValues(forKeys: [.isVolumeKey, .isPackageKey, .isSymbolicLinkKey, .volumeIsReadOnlyKey])
                    guard values.isVolume != true, values.isPackage != true, values.isSymbolicLink != true,
                          values.volumeIsReadOnly != true, url.path != "/Volumes" else {
                        throw FileOperationError.unavailable(url, "Choose a folder inside a writable volume.")
                    }
                    if mutation != .trash, !PhotoLibrary.isLocalAPFS(url) { throw FileOperationError.requiresAPFS(url) }
                    guard let identity = FolderScanRootIdentity.identity(at: url), expected == nil || identity == expected else {
                        throw FileOperationError.changed(url)
                    }
                    return identity
                }.value
                guard canAcceptFolderTransfer, reviewWindow(for: window)?.isVisible == true else { return }

                switch mutation {
                case .duplicate:
                    authorizeFolderMutation(.duplicate, source: source, identity: identity, destination: nil, in: window)
                case .rename:
                    folderActionPrompt = FolderActionPrompt(window: window, source: source, kind: .rename(identity))
                case .trash:
                    folderActionPrompt = FolderActionPrompt(window: window, source: source, kind: .trash(identity))
                }
            } catch {
                reportFolderMutationFailure(mutation, source: location.reference.url, error: error)
            }
        }
    }

    func confirmFolderRename(_ prompt: FolderActionPrompt, name: String) {
        guard folderActionPrompt?.id == prompt.id, case .rename(let identity) = prompt.kind else { return }
        folderActionPrompt = nil
        guard let destination = folderRenameDestination(prompt.source.url, name: name) else { return }
        authorizeFolderMutation(.rename, source: prompt.source, identity: identity, destination: destination, in: prompt.window)
    }

    func confirmFolderTrash(_ prompt: FolderActionPrompt) {
        guard folderActionPrompt?.id == prompt.id, case .trash(let identity) = prompt.kind else { return }
        folderActionPrompt = nil
        authorizeFolderMutation(.trash, source: prompt.source, identity: identity, destination: nil, in: prompt.window)
    }

    func renameFolderInline(_ tab: ReviewTab, name: String) {
        guard canAcceptFolderTransfer, activeTab === tab, tab.canWrite,
              let destination = folderRenameDestination(tab.lease.url, name: name),
              let identity = tab.scanRootIdentity ?? FolderScanRootIdentity.identity(at: tab.lease.url) else { return }
        authorizeFolderMutation(.rename, source: tab.lease, identity: identity, destination: destination, in: .contactSheet)
    }

    private func folderRenameDestination(_ source: URL, name: String) -> URL? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != source.lastPathComponent else { return nil }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.utf8.contains(0) else {
            notice = "Enter a valid folder name."
            return nil
        }
        return source.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
    }

    private func authorizeFolderMutation(_ mutation: FolderMutation, source: FolderLease, identity: FolderScanRootIdentity,
                                         destination: URL?, in window: ReviewWindow) {
        guard canAcceptFolderTransfer else { return }
        if mutation.changesSource, let scope = uncommittedSelectionMetadataScope(in: source.url),
           deferSelectionMetadataDeparture(in: scope.tabID, window: window, resume: { [weak self] in
               self?.authorizeFolderMutation(mutation, source: source, identity: identity, destination: destination, in: window)
           }) { return }

        let parentURL = source.url.deletingLastPathComponent()
        if let parent = try? access.authorization(for: parentURL), FileManager.default.isWritableFile(atPath: parentURL.path) {
            performFolderMutation(mutation, source: source, identity: identity, parent: parent, destination: destination)
        } else {
            pickFolders("Allow \(mutation.title)", prompt: "Allow", startingAt: parentURL, allowingNewFolders: false,
                        message: "Choose the parent folder of “\(source.url.lastPathComponent)” to allow this change.") { [weak self] urls in
                guard let self, let url = urls.first else { return }
                guard url.resolvingSymlinksInPath().path == parentURL.resolvingSymlinksInPath().path else {
                    notice = "Choose the folder at \(parentURL.path) to allow this change."
                    return
                }
                performFolderMutation(mutation, source: source, identity: identity, parent: access.authorize(url),
                                      destination: destination)
            }
        }
    }

    private func performFolderMutation(_ mutation: FolderMutation, source: FolderLease, identity: FolderScanRootIdentity,
                                       parent: FolderLease, destination: URL?) {
        guard canAcceptFolderTransfer, let operations else { return }
        let url = source.url
        let id = UUID()
        let captures = folderCaptures(within: [url])
        for capture in captures { finishMetadataAutosave(for: capture.id) }
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing, destination: url.path,
                                  titleOverride: mutation.title)
        dropTransferTask = Task {
            defer {
                folderRenameInProgress = false
                dropJobStatus = nil
                dropTransferTask = nil
                withExtendedLifetime((source, parent)) {}
            }
            do {
                try await awaitMetadataForDelivery(captures)
                if !mutation.changesSource { try reserveFolderSnapshot([url]) }
                defer { transferWorkflow.snapshotRoots = [] }
                guard !hasReviewModal, !isQuitting, !runningTransfer, !exports.isWorking, dialog == nil,
                      captureOneCatalogTask == nil, reviewFileReplayID == nil else { return }
                if mutation.changesSource {
                    if uncommittedSelectionMetadataScope(in: url) != nil {
                        throw HandoffAdmissionError(reason: "Save the selected photos’ metadata before changing this folder.")
                    }
                    if let block = folderMutationBlock(for: [url]) { throw HandoffAdmissionError(reason: block) }
                    cancelSidebarFolderOpen()
                    folderRenameInProgress = true
                }
                switch mutation {
                case .duplicate:
                    let history = beginReviewAction("Duplicate Folder", leases: [parent], targets: [])
                    defer { if !history.settled { reviewUndoHistory.finish(history, with: nil) } }
                    let receipt = try await operations.duplicateFolderReceipt(url, identity: identity)
                    let copy = receipt.original
                    reviewUndoHistory.finish(history, with: .folderLocations([receipt]))
                    refreshFoldersContaining(copy)
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: copy.path,
                                             message: "Created “\(copy.lastPathComponent)”.", titleOverride: "Folder Duplicated"))
                case .rename:
                    guard let destination else { return }
                    let canonicalSource = reviewDirectory(for: url)
                    let oldCase = PhotoLibrary.caseSensitiveNames(at: canonicalSource)
                    let change = try folderHistory(from: url, to: destination, originalLease: parent, movedLease: parent)
                    let history = beginReviewAction("folder rename", leases: [source, parent], targets: [])
                    defer { reviewUndoHistory.finish(history, with: nil) }
                    try await operations.renameReviewFolder(url, to: destination, identity: identity)
                    relocateReviewFolder(from: url, into: FolderLease(destination, parent: parent),
                                         canonicalSource: canonicalSource, caseSensitive: oldCase)
                    reviewUndoHistory.finish(history, with: .folders([change]))
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: destination.path,
                                             titleOverride: "Folder Renamed"))
                case .trash:
                    let history = beginReviewAction("Move Folder to Trash", leases: [parent], targets: [])
                    defer { if !history.settled { reviewUndoHistory.finish(history, with: nil) } }
                    let receipt = try await operations.trashReviewFolder(url, identity: identity)
                    reviewUndoHistory.finish(history, with: .folderLocations([receipt]))
                    forgetTrashedFolder(url)
                    refreshFoldersContaining(url)
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: url.path,
                                             message: "Moved “\(url.lastPathComponent)” to the Trash.", titleOverride: "Moved to Trash"))
                }
            } catch {
                reportFolderMutationFailure(mutation, source: url, error: error, id: id)
            }
        }
    }

    func refreshFoldersContaining(_ folder: URL) {
        for tab in tabs where tab.includesSubfolders && PhotoLibrary.fileURL(folder, isWithin: tab.lease.url) {
            scheduleRefresh(tab)
        }
        browseFolderRevision += 1
    }

    func forgetTrashedFolder(_ folder: URL) {
        func includes(_ url: URL) -> Bool { PhotoLibrary.fileURL(url, isWithin: folder, allowsEqual: true) }
        for tab in tabs where includes(tab.lease.url) { releaseFolderBrowserContext(tab, clearsBrowserLocation: false) }
        browser.forgetFolders(matching: includes)
        for root in sidebarRoots.roots where includes(root.url) { sidebarRoots.remove(root.id) }
        access.forgetFolders(matching: includes)
        folderReconnectProblems = folderReconnectProblems.filter { !includes(URL(filePath: $0.key)) }
    }

    private func reportFolderMutationFailure(_ mutation: FolderMutation, source: URL, error: any Error, id: UUID = UUID()) {
        guard !isQuitting else { return }
        showJobOutcome(JobStatus(id: id, workflow: .application, phase: Task.isCancelled ? .stopped : .failed, destination: source.path,
                                 message: error.localizedDescription, titleOverride: mutation.title))
    }
}
