import CryptoKit
import Darwin
import Foundation

extension FileOperations {
    func applyFolderRequest(_ request: FolderRequest, write: FolderPublication) throws {
        switch request {
        case .transfer(let plan):
            let checked = try Self.checkedReviewFolderTransfer(
                plan.source, into: plan.destination.deletingLastPathComponent(), action: plan.action)
            guard checked.plan == plan else { throw FileOperationError.changed(plan.source) }
            if let parent = checked.parent {
                try relocateFolder(plan, from: parent, to: checked.output, state: checked.state, write: write)
            } else {
                try copyReviewFolder(plan, into: checked.output, write: write)
            }
        case .duplicate(let source, let identity):
            try duplicateFolder(source, identity: identity, write: write)
        case .rename(let source, let destination, let identity):
            try renameFolder(source, to: destination, identity: identity, write: write)
        case .trash(let source, let identity):
            try trashFolder(source, identity: identity, expected: nil, write: write)
        case .reverse(.location(let receipt)):
            try reverseFolderLocation(receipt, write: write)
        case .reverse(.relocation(let plan)):
            if plan.isRename {
                try renameFolder(plan.destination, to: plan.source, identity: plan.sourceIdentity,
                                 expectedParent: plan.destinationParentIdentity, write: write)
            } else {
                try applyFolderRequest(.transfer(plan.reversed), write: write)
            }
        }
    }

    private func renameFolder(_ source: URL, to destination: URL, identity: FolderScanRootIdentity,
                              expectedParent: FolderScanRootIdentity? = nil, write: FolderPublication) throws {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: true)
        let newLeaf = destination.lastPathComponent
        guard destination.deletingLastPathComponent() == source.deletingLastPathComponent(),
              !newLeaf.isEmpty, !newLeaf.hasPrefix("."), !newLeaf.contains(":"), newLeaf.utf8.count <= Int(NAME_MAX) else {
            throw FileOperationError.invalidRecipe
        }
        let (folder, state) = try checkedReviewFolder(source, in: parent, identity: identity)
        guard let parentID = FolderScanRootIdentity.identity(at: parent.url),
              expectedParent == nil || expectedParent == parentID else {
            throw FileOperationError.changed(parent.url)
        }
        let plan = ReviewFolderTransfer(source: folder, destination: destination, action: .move,
            sourceIdentity: identity, sourceParentIdentity: parentID, destinationParentIdentity: parentID)
        try relocateFolder(plan, from: parent, to: parent, state: state, write: write)
    }

    private func checkedReviewFolder(_ source: URL, in parent: JobDirectory,
                                     identity: FolderScanRootIdentity) throws -> (URL, stat) {
        let leaf = source.lastPathComponent
        guard source.path != "/", source.path != "/Volumes", !leaf.isEmpty, leaf != ".", leaf != ".." else {
            throw FileOperationError.unavailable(source, "Choose a folder inside a writable volume.")
        }
        let folder = parent.url.appendingPathComponent(leaf, isDirectory: true)
        guard let state = try parent.state(leaf), state.st_mode & S_IFMT == S_IFDIR,
              FolderScanRootIdentity.identity(at: folder) == identity else {
            throw FileOperationError.changed(source)
        }
        let values = try folder.resourceValues(forKeys: [.isVolumeKey, .isPackageKey])
        guard state.st_dev == parent.device, values.isVolume != true, values.isPackage != true else {
            throw FileOperationError.unavailable(source, "Choose a folder inside a writable volume.")
        }
        return (folder, state)
    }

    private func checkCaptureOneReferences(in folder: URL) throws {
        try checkCaptureOneProtectionAvailable()
        let sourcePath = PhotoLibrary.identifierComponent(folder.path, caseSensitive: false)
        if let reference = captureOneProtectedPaths?.folded.first(where: { $0.hasPrefix(sourcePath + "/") }) {
            throw FileOperationError.captureOneReferencedOriginal(URL(fileURLWithPath: reference))
        }
    }

    private func checkUnfinishedJobs(affecting folder: URL, message: String) throws {
        for job in try journal.unfinished(kind: nil) {
            if job.items.contains(where: {
                $0.needsIngestInspection != false && (PhotoLibrary.fileURL($0.source, isWithin: folder)
                    || PhotoLibrary.fileURL($0.destination, isWithin: folder))
            }) {
                throw FileOperationError.unavailable(folder, message)
            }
        }
    }

    /// A folder move uses an exclusive rename within a writable volume.
    public nonisolated static func previewReviewFolderMove(_ source: URL, into folder: URL) throws -> ReviewFolderTransfer {
        try previewReviewFolderTransfer(source, into: folder, action: .move)
    }

    public nonisolated static func previewReviewFolderTransfer(
        _ source: URL, into folder: URL, action: FileTransferAction
    ) throws -> ReviewFolderTransfer {
        try checkedReviewFolderTransfer(source, into: folder, action: action).plan
    }

    private nonisolated static func checkedReviewFolderTransfer(
        _ source: URL, into folder: URL, action: FileTransferAction
    ) throws -> (plan: ReviewFolderTransfer, parent: JobDirectory?, output: JobDirectory, state: stat) {
        guard source.isFileURL, folder.isFileURL else { throw FileOperationError.invalidRecipe }
        let moving = action == .move
        let sourceParent = source.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let parent = moving ? try JobDirectory(url: sourceParent, writable: true) : nil
        let output = try JobDirectory(url: folder, writable: true)
        let leaf = source.lastPathComponent
        let source = sourceParent.appendingPathComponent(leaf, isDirectory: true)
        let destination = output.url.appendingPathComponent(leaf, isDirectory: true)
        let values = try source.resourceValues(forKeys: [.isPackageKey, .isSymbolicLinkKey])
        let outputValues = try output.url.resourceValues(forKeys: [.isPackageKey])
        var state = stat()
        guard !leaf.isEmpty, leaf != "/", leaf != ".", leaf != "..",
              values.isPackage != true, values.isSymbolicLink != true, outputValues.isPackage != true,
              lstat(source.path, &state) == 0, state.st_mode & S_IFMT == S_IFDIR,
              !output.url.pathComponents.starts(with: source.pathComponents),
              access(output.url.path, W_OK | X_OK) == 0,
              let sourceIdentity = FolderScanRootIdentity.identity(at: source),
              let parentIdentity = FolderScanRootIdentity.identity(at: sourceParent),
              let outputIdentity = FolderScanRootIdentity.identity(at: output.url), parentIdentity != outputIdentity else {
            throw FileOperationError.invalidRecipe
        }
        guard try output.state(leaf) == nil else { throw FileOperationError.duplicateDestination(destination) }
        if let parent {
            guard state.st_dev == parent.device, parent.device == output.device, access(parent.url.path, W_OK | X_OK) == 0 else {
                throw FileOperationError.invalidRecipe
            }
            try parent.checkCaptureOne()
            try output.checkCaptureOne()
            try JobDirectory(url: source, writable: true).checkCaptureOne()
        }
        return (ReviewFolderTransfer(source: source, destination: destination, action: action, sourceIdentity: sourceIdentity,
                                     sourceParentIdentity: parentIdentity, destinationParentIdentity: outputIdentity),
                parent, output, state)
    }

    private func relocateFolder(_ plan: ReviewFolderTransfer, from parent: JobDirectory,
                                to output: JobDirectory, state: stat, write: FolderPublication) throws {
        try checkUnfinishedJobs(affecting: plan.source,
                                message: "Inspect the interrupted transfer in Log before moving this folder.")
        try checkCaptureOneReferences(in: plan.source)
        // A transfer validated both directories together. Rename has one parent.
        if parent === output { try parent.checkCaptureOne() }
        try write.prepare(.relocation(plan))
        try parent.move(plan.source.lastPathComponent, to: plan.destination.lastPathComponent,
                        expectedSource: FileIdentity(state), in: output)
        try write.finish(syncing: parent, output)
    }

    private func duplicateFolder(_ source: URL, identity: FolderScanRootIdentity, write: FolderPublication) throws {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: true)
        let (folder, _) = try checkedReviewFolder(source, in: parent, identity: identity)
        guard let parentIdentity = FolderScanRootIdentity.identity(at: parent.url) else {
            throw FileOperationError.changed(parent.url)
        }
        var number = 1
        while true {
            try Task.checkCancellation()
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let prefix = copyStemPrefix(folder.lastPathComponent, extensionBytes: 0, suffixBytes: suffix.utf8.count)
            let leaf = prefix + suffix
            if try parent.state(leaf) == nil {
                let destination = parent.url.appendingPathComponent(leaf, isDirectory: true)
                let plan = ReviewFolderTransfer(source: folder, destination: destination, action: .copy,
                    sourceIdentity: identity, sourceParentIdentity: parentIdentity, destinationParentIdentity: parentIdentity)
                return try copyReviewFolder(plan, into: parent, write: write)
            }
            number += 1
        }
    }

    private func trashFolder(_ source: URL, identity: FolderScanRootIdentity,
                             expected: FolderLocationReceipt?, write: FolderPublication) throws {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: false)
        let (folder, state) = try checkedReviewFolder(source, in: parent, identity: identity)
        try checkUnfinishedJobs(affecting: folder,
                                message: "Inspect the interrupted transfer in Log before moving this folder to the Trash.")
        try checkCaptureOneReferences(in: folder)
        try parent.checkWritableMount()
        try parent.checkCaptureOne()
        let reviewed = try JobDirectory(url: folder, writable: false)
        try reviewed.checkCaptureOne()
        let snapshot = try FolderSnapshot(reviewed)
        if let expected, snapshot != expected.snapshot { throw FileOperationError.changed(folder) }
        try write.prepare(nil)
        try parent.checkPathIdentity()
        guard let current = try parent.state(folder.lastPathComponent), FileIdentity(current) == FileIdentity(state) else {
            throw FileOperationError.changed(source)
        }
        try Task.checkCancellation()
        write.item.outcome = .uncertain
        let trash = try moveItemToTrash(folder)
        let receipt = FolderLocationReceipt(original: folder, trash: trash, parent: parent.identity,
                                            volume: parent.volumeUUID, snapshot: snapshot, supportsRestore: parent.canPublish,
                                            copyDigests: expected?.copyDigests)
        try write.finish(trash: receipt, syncing: parent)
    }

    private func reverseFolderLocation(_ receipt: FolderLocationReceipt, write: FolderPublication) throws {
        guard let trash = receipt.trash else {
            guard let identity = FolderScanRootIdentity.identity(at: receipt.original) else {
                throw FileOperationError.changed(receipt.original)
            }
            return try trashFolder(receipt.original, identity: identity, expected: receipt, write: write)
        }
        let parent = try receipt.checkedParent(writable: true)
        guard let expected = receipt.snapshot.directories[""] else {
            throw FileOperationError.changed(trash)
        }
        try parent.checkCaptureOne()
        var restored = receipt
        restored.trash = nil
        try write.prepare(.location(restored))
        try parent.restore(trash, as: receipt.original.lastPathComponent, expected: expected)
        try write.finish(syncing: parent)
    }

    private func copyReviewFolder(_ plan: ReviewFolderTransfer, into output: JobDirectory,
                                  write: FolderPublication) throws {
        try Task.checkCancellation()
        let temporaryName = ".frame-review-folder-copy-\(UUID().uuidString)"
        write.item.destination = plan.destination
        write.item.staging = output.url.appendingPathComponent(temporaryName, isDirectory: true)
        try write.save()
        let staging = try output.createSubfolder(temporaryName)
        write.item.stagingIdentity = staging.identity
        let leaf = plan.destination.lastPathComponent
        var verified = FolderSnapshot()
        defer {
            if !write.published { verified.discardUnpublished(in: staging, name: leaf) }
            output.removeEmptySubfolder(temporaryName, identity: staging.identity)
        }
        let source = try JobDirectory(url: plan.source, writable: false)
        guard plan.isCurrent else { throw FileOperationError.changed(plan.source) }
        let reviewed = try FolderSnapshot(source)
        let staged = try staging.createSubfolder(leaf)
        let (copy, digests) = try reviewed.copy(from: source, into: staged, under: staging, verified: &verified)
        let receipt = FolderLocationReceipt(original: plan.destination, trash: nil, parent: output.identity,
                                            volume: output.volumeUUID, snapshot: verified, copyDigests: digests)
        try write.prepare(.location(receipt))
        guard plan.isCurrent, try FolderSnapshot(source) == reviewed else {
            throw FileOperationError.changed(plan.source)
        }
        guard try FolderSnapshot(copy) == verified else { throw FileOperationError.unverified(plan.destination) }
        try Task.checkCancellation()
        try staging.move(leaf, to: leaf, expectedSource: copy.identity, in: output)
        try write.finish(syncing: staging, output)
    }

    /// Capture the original file identities before a rename changes their revisions.
    public func fileHistorySources(for plan: FileJob) throws -> [URL: PhotoFile] {
        var result: [URL: PhotoFile] = [:]
        for item in plan.items where item.source != item.destination {
            try Task.checkCancellation()
            guard let kind = PhotoFile.Kind.from(extension: item.source.pathExtension),
                  let file = PhotoFile(url: item.source, kind: kind),
                  try FileVersion.read(item.source, matching: file) == item.sourceVersion else {
                throw FileOperationError.changed(item.source)
            }
            result[item.source] = file
        }
        return result
    }

    public func fileHistoryReceipt(for completed: FileJob, groups: Set<Int>? = nil,
                                   renameSources: [URL: PhotoFile] = [:]) throws -> ReviewFileHistoryReceipt {
        guard completed.isComplete || completed.kind == .rename else { throw FileOperationError.invalidRecipe }
        let isRename = completed.kind == .rename
        // Restore a split group only when every remaining original is still
        // exactly where it was. These files are evidence, never replay targets.
        var siblings: [Int: [PhotoFile]] = [:]
        var unsafe = Set<Int>()
        for item in completed.items where item.outcome != .verified {
            guard isRename, item.outcome != .uncertain,
                  let file = renameSources[item.source], file.isCurrent() else {
                unsafe.insert(item.group)
                continue
            }
            siblings[item.group, default: []].append(file)
        }
        let items = completed.items.filter {
            $0.outcome == .verified && !unsafe.contains($0.group)
                && (groups?.contains($0.group) ?? true) && $0.source != $0.destination
        }
        var directories = Set<URL>()
        let members = try items.map { item -> ReviewFileHistoryReceipt.Member in
            let source = item.source.deletingLastPathComponent()
            let destination = item.destination.deletingLastPathComponent()
            guard let kind = PhotoFile.Kind.from(extension: item.source.pathExtension),
                  let moved = PhotoFile(url: item.destination, kind: kind),
                  let originalFolder = FolderScanRootIdentity.identity(at: source),
                  let movedFolder = FolderScanRootIdentity.identity(at: destination) else {
                throw FileOperationError.changed(item.destination)
            }
            directories.insert(source)
            directories.insert(destination)
            let original: PhotoFile
            if isRename {
                guard let source = renameSources[item.source],
                      try item.matchesPublishedRename(FileVersion.read(item.destination, matching: moved)) else {
                    throw FileOperationError.changed(item.destination)
                }
                original = source
            } else {
                guard try FileVersion.read(item.destination, matching: moved) == item.verifiedCopyVersion else {
                    throw FileOperationError.changed(item.destination)
                }
                guard let file = PhotoFile(url: item.source, kind: kind),
                      try FileVersion.read(item.source, matching: file) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                original = file
            }
            return ReviewFileHistoryReceipt.Member(group: item.group, original: original, moved: moved,
                originalFolder: originalFolder, movedFolder: movedFolder,
                destinationAlreadyExisted: item.reviewedCopyOutput != nil,
                digest: isRename ? nil : item.verifiedSHA256, rejoining: siblings[item.group])
        }
        // Resolve each directory once on the file worker. Only aliases need
        // an additional URL when rebinding older review actions.
        var aliases: [URL: URL] = [:]
        for folder in directories {
            let reviewed = PhotoLibrary.reviewDirectory(for: folder)
            if reviewed != folder { aliases[folder] = reviewed }
        }
        return ReviewFileHistoryReceipt(members: members, isRename: isRename, reviewDirectories: aliases)
    }

    /// Run one reversal using a fresh, journaled plan. Failed reversals are terminal.
    public func replayFileHistory(
        _ receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection, jobID: UUID,
        progress: @escaping @Sendable (TransferProgressUpdate) -> Void,
        didRetire: (@Sendable (FileJobItem) -> Void)? = nil
    ) throws -> (job: FileJob, receipt: ReviewFileHistoryReceipt) {
        let plan: FileJob
        do {
            plan = try planFileHistoryReplay(receipt, direction: direction, jobID: jobID)
        } catch {
            throw FileHistoryReplayFailure(reason: "0 files changed. \(error.localizedDescription)", files: [],
                                           stopped: error is CancellationError, verifiedRenames: nil,
                                           verifiedLocations: [], verifiedCopies: [])
        }
        var latest = plan
        do {
            latest = try run(jobID: plan.id, progress: progress, historyReplay: true).job
            guard latest.isComplete else {
                let item = latest.items.first { $0.status == .failed }
                throw FileOperationError.unavailable(item?.source ?? plan.items[0].source,
                    item?.error ?? "The file reversal did not finish.")
            }
            return (latest, try finishFileHistoryReplay(latest, receipt: receipt, direction: direction, didRetire: didRetire))
        } catch {
            let recorded = (try? journal.load(jobID)) ?? latest
            let files = zip(recorded.items, receipt.members).map { item, member in
                FileHistoryReplayFailure.File(source: item.source, destination: item.destination,
                    outcome: observedReversalOutcome(item, member: member, direction: direction, kind: recorded.kind))
            }
            let stopped = error is CancellationError
            let reason = stopped ? "The file reversal was stopped." : error.localizedDescription
            var renames: [ReviewFileHistoryReceipt.Member] = []
            var incompleteGroups: Set<Int> = []
            var restores: [FileLocationReceipt] = []
            var copies: [FileLocationReceipt] = []
            var revisions: [FileLocationReceipt.Restoration] = []
            for (index, file) in files.enumerated() {
                let item = recorded.items[index]
                var member = receipt.members[index]
                let target = member.replayFiles(direction).destination
                if recorded.kind == .rename {
                    guard file.outcome == .moved, let current = PhotoFile(url: target.url, kind: target.kind),
                          let version = try? FileVersion.read(target.url, matching: current),
                          item.matchesPublishedRename(version) else {
                        incompleteGroups.insert(member.group)
                        continue
                    }
                    if direction == .undo { member.original = current }
                    else { member.moved = current }
                    renames.append(member)
                } else if file.outcome == .copied || file.outcome == .copiedWithSourceAbsent {
                    // Never remove a last copy. Retiring a source requires its own
                    // verified Trash receipt, restored before reversing publication.
                    if file.outcome == .copiedWithSourceAbsent {
                        guard let retired = item.sourceRetirement else { continue }
                        restores.append(retired)
                    }
                    guard item.canUndoCopy, let version = item.verifiedCopyVersion,
                          let copy = try? FileLocationReceipt(copy: item), let folder = try? copy.validate() else { continue }
                    copies.append(copy)
                    let restored = PhotoFile(url: target.url, kind: target.kind, version: version, device: folder.device)
                    revisions.append(contentsOf: receipt.restorations(from: target, to: restored))
                }
            }
            // A split capture would collide with its own companion on the next rename.
            // Keep independent captures whose entire group was verified.
            renames.removeAll { incompleteGroups.contains($0.group) || $0.rejoining != nil }
            throw FileHistoryReplayFailure(reason: reason, files: files, stopped: stopped,
                verifiedRenames: renames.isEmpty ? nil : .init(members: renames, isRename: true,
                                                               reviewDirectories: receipt.reviewDirectories),
                verifiedLocations: restores + copies, verifiedCopies: revisions)
        }
    }

    private func planFileHistoryReplay(
        _ receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection, jobID: UUID
    ) throws -> FileJob {
        guard !receipt.members.isEmpty else { throw FileOperationError.noFiles }
        let kind: FileJobKind = receipt.isRename ? .rename : .copy
        try checkCaptureOneProtectionAvailable()
        var destinations: [URL: JobDirectory] = [:]
        var sources: [URL: JobDirectory] = [:]
        var items: [FileJobItem] = []
        items.reserveCapacity(receipt.members.count)
        for member in receipt.members {
            let (source, destination) = member.replayFiles(direction)
            let sourceParent = source.url.deletingLastPathComponent()
            let destinationParent = destination.url.deletingLastPathComponent()
            guard FolderScanRootIdentity.identity(at: sourceParent) == (direction == .undo ? member.movedFolder : member.originalFolder),
                  FolderScanRootIdentity.identity(at: destinationParent) == (direction == .undo ? member.originalFolder : member.movedFolder) else {
                throw FileOperationError.changed(source.url)
            }
            let input = try sources[sourceParent] ?? JobDirectory(url: sourceParent, writable: true)
            let output = try destinations[destinationParent] ?? JobDirectory(url: destinationParent, writable: true)
            sources[sourceParent] = input
            destinations[destinationParent] = output
            try input.checkCaptureOne()
            try output.checkCaptureOne()
            try checkCaptureOneSource(source.url, in: input)
            let version = try input.historyVersion(of: source, digest: member.digest)
            var item = FileJobItem(id: UUID(), group: member.group, source: source.url, destination: destination.url,
                                   role: receipt.isRename ? .rename : .primary, sourceVersion: version,
                                   folderIdentity: output.identity, volumeUUID: output.volumeUUID,
                                   manualPhotoCopy: !receipt.isRename, reviewHistoryReplay: true)
            if let rejoining = member.rejoining {
                guard direction == .undo, receipt.isRename else { throw FileOperationError.invalidRecipe }
                item.rejoining = rejoining
            }
            if direction == .redo, member.destinationAlreadyExisted {
                // Undo left this identical copy in place. Both revisions are
                // backed by the same digest from the completed move.
                guard let digest = member.digest else { throw FileOperationError.invalidRecipe }
                let expected = try output.historyVersion(of: destination, digest: digest)
                item.reviewedCopyOutput = ReviewedCopyOutput(version: expected, digest: digest)
            } else if try output.contains(destination.url.lastPathComponent, distinctFrom: receipt.isRename ? source.url.lastPathComponent : nil) {
                throw FileOperationError.duplicateDestination(destination.url)
            }
            items.append(item)
        }
        let plan = FileJob(id: jobID, kind: kind, createdAt: Date(), items: items)
        if receipt.isRename {
            try confirmRename(plan)
        } else {
            var index = DestinationCaptureIndex(items: items)
            for folder in destinations.values {
                try index.checkPlan(in: folder, kind: .copy, items: items)
                try folder.checkPathIdentity()
            }
            try persist(plan)
        }
        return plan
    }

    private func reversalFoldersMatch(
        _ item: FileJobItem, member: ReviewFileHistoryReceipt.Member, direction: ReviewHistoryDirection
    ) -> Bool {
        FolderScanRootIdentity.identity(at: item.source.deletingLastPathComponent()) ==
            (direction == .undo ? member.movedFolder : member.originalFolder)
        && FolderScanRootIdentity.identity(at: item.destination.deletingLastPathComponent()) ==
            (direction == .undo ? member.originalFolder : member.movedFolder)
    }

    private func observedReversalOutcome(
        _ item: FileJobItem, member: ReviewFileHistoryReceipt.Member, direction: ReviewHistoryDirection, kind: FileJobKind
    ) -> FileHistoryReplayFailure.Outcome {
        guard reversalFoldersMatch(item, member: member, direction: direction) else { return .uncertain }
        do {
            if kind == .rename {
                switch observedRenameOutcome(item) {
                case .verified: return .moved
                case .failed, .unattempted: return .unchanged
                case .uncertain: return .uncertain
                }
            }
            let source = try FileVersion.readIfPresent(item.source)
            if source == item.sourceVersion, try FileVersion.readIfPresent(item.destination) == nil { return .unchanged }
            if let published = item.verifiedCopyVersion, try FileVersion.readIfPresent(item.destination) == published {
                if source == item.sourceVersion { return .copied }
                if source == nil { return .copiedWithSourceAbsent }
            }
            return .uncertain
        } catch {
            return .uncertain
        }
    }

    private func finishFileHistoryReplay(
        _ job: FileJob, receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection,
        didRetire: (@Sendable (FileJobItem) -> Void)?
    ) throws -> ReviewFileHistoryReceipt {
        guard job.isComplete, job.isHistoryReplay, job.items.count == receipt.members.count else {
            throw FileOperationError.invalidRecipe
        }
        var preservedSources = Set<UUID>()
        for (item, member) in zip(job.items, receipt.members) {
            try Task.checkCancellation()
            let (source, destination) = member.replayFiles(direction)
            guard source.url == item.source, destination.url == item.destination,
                  reversalFoldersMatch(item, member: member, direction: direction) else {
                throw FileOperationError.changed(item.source)
            }
            if direction == .undo, member.destinationAlreadyExisted { preservedSources.insert(item.id) }
        }
        if job.kind == .copy {
            try trashVerifiedCopySources(job, skipping: preservedSources, didRetire: didRetire)
        }
        var result = receipt
        for (index, item) in job.items.enumerated() {
            let member = result.members[index]
            let expected = member.replayFiles(direction).destination
            guard let restored = PhotoFile(url: expected.url, kind: expected.kind) else {
                throw FileOperationError.changed(item.destination)
            }
            let version = try FileVersion.read(restored.url, matching: restored)
            guard job.kind == .copy ? item.verifiedCopyVersion == version : item.matchesPublishedRename(version) else {
                throw FileOperationError.changed(item.destination)
            }
            if direction == .undo { result.members[index].original = restored }
            else { result.members[index].moved = restored }
        }
        return result
    }

    /// Move the current companions with each selected photograph, regardless of their author.
    public func movePhotosToTrash(
        _ selection: [PhotoCapture], under root: URL, expectedRoot: FolderScanRootIdentity?
    ) throws -> PhotoTrashResult {
        try movePhotosToTrash(selection, under: root, expectedRoot: expectedRoot, using: moveItemToTrash)
    }

    func movePhotosToTrash(
        _ selection: [PhotoCapture], under root: URL, expectedRoot: FolderScanRootIdentity?,
        using trashItem: (URL) throws -> URL
    ) throws -> PhotoTrashResult {
        guard !selection.isEmpty else { throw FileOperationError.noFiles }
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        try checkCaptureOneProtectionAvailable()
        let root = root.resolvingSymlinksInPath()
        if let expectedRoot, FolderScanRootIdentity.identity(at: root) != expectedRoot {
            throw FileOperationError.changed(root)
        }
        let captures = try PhotoLibrary.currentCompanions(of: selection)
        var folders: [URL: JobDirectory] = [:]
        var sources = Set<URL>()
        func review(_ file: PhotoFile) throws -> FileLocationReceipt {
            try Task.checkCancellation()
            let parent = file.url.deletingLastPathComponent()
            let folder: JobDirectory
            if let previouslyChecked = folders[parent] {
                folder = previouslyChecked
            } else {
                folder = try JobDirectory(url: parent, writable: false)
                guard folder.url.pathComponents.starts(with: root.pathComponents),
                      FileManager.default.isWritableFile(atPath: folder.url.path) else {
                    throw FileOperationError.unavailable(parent, "\(AppMetadata.displayName) can’t move files to the Trash from this folder.")
                }
                try folder.checkCaptureOne()
                folders[parent] = folder
            }
            let source = folder.url.appendingPathComponent(file.url.lastPathComponent, isDirectory: false)
            guard sources.insert(source).inserted else { throw FileOperationError.duplicateSource(source) }
            try checkCaptureOneSource(source, in: folder)
            let version = try checkTrashSource(file, in: folder)
            return FileLocationReceipt(original: source, folder: folder, version: version)
        }
        let reviewed = try captures.flatMap { try FileLocationReceipt.photoGroup($0.files.map(review)) }

        var receipts: [FileLocationReceipt] = []
        for item in reviewed {
            var submitted = false
            do {
                try Task.checkCancellation()
                receipts.append(try item.moveToTrash(using: { url in
                    try Task.checkCancellation()
                    submitted = true
                    return try trashItem(url)
                }))
            } catch {
                if !submitted, error is CancellationError { break }
                // Report the reviewed path even if Finder used a directory alias.
                let failed = captures.flatMap(\.files)[receipts.count]
                return PhotoTrashResult(captures: captures, receipts: receipts,
                                        failure: "\(failed.url.path). \(error.localizedDescription)", uncertain: submitted)
            }
        }
        let stopped = Task.isCancelled || receipts.count < reviewed.count
        return PhotoTrashResult(captures: captures, receipts: receipts,
                                failure: stopped ? "Stopped." : nil, stopped: stopped)
    }

    @discardableResult
    func checkTrashSource(_ file: PhotoFile, in folder: JobDirectory) throws -> FileVersion {
        try folder.checkPathIdentity()
        guard let state = try folder.state(file.url.lastPathComponent), state.st_mode & S_IFMT == S_IFREG,
              PhotoFile(url: file.url, kind: file.kind, fileState: state) == file else {
            throw FileOperationError.changed(file.url)
        }
        guard state.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw FileOperationError.unavailable(file.url, "Unlock this file in Finder before moving it to the Trash.")
        }
        return try FileVersion(state: state, url: file.url)
    }

    /// Check the whole group before the first retirement, then the two exact
    /// versions involved in each removal. No second checksum pass is needed.
    public func trashVerifiedCopySources(_ completed: FileJob, groups: Set<Int>? = nil,
                                         skipping retired: Set<UUID> = [],
                                         didRetire: (@Sendable (FileJobItem) -> Void)? = nil) throws {
        guard completed.kind == .copy, completed.isComplete, !completed.items.isEmpty,
              completed.items.allSatisfy({ !$0.transformsCopy && $0.role == .primary }) else {
            throw FileOperationError.invalidRecipe
        }
        let originals = completed.items.filter { (groups?.contains($0.group) ?? true) && !retired.contains($0.id) }
        guard !originals.isEmpty else { return }
        try checkCaptureOneProtectionAvailable()
        var unchecked = Dictionary(grouping: completed.items.indices) { completed.items[$0].group }
        var outputs: [(FileLocationReceipt, FileLocationReceipt)] = []
        outputs.reserveCapacity(originals.count)
        for item in originals {
            try Task.checkCancellation()
            let folder = try JobDirectory(url: item.source.deletingLastPathComponent(), writable: true)
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.source, in: folder)
            try item.checkPhotoCopySourceVersion()
            if item.explicitFile != true, let indices = unchecked.removeValue(forKey: item.group) {
                try checkPhotoSource(item, indexes: indices, in: completed, folder: folder)
            }
            let source = FileLocationReceipt(original: item.source, folder: folder, version: item.sourceVersion,
                                             digest: item.verifiedSHA256)
            let copy = try FileLocationReceipt(copy: item)
            _ = try copy.validate()
            outputs.append((source, copy))
        }
        for (item, (source, copy)) in zip(originals, outputs) {
            try Task.checkCancellation()
            var retired = item
            // If Finder moved the original but its receipt couldn't be saved,
            // Undo must never remove the only remaining visible copy.
            let receipt = try source.moveToTrash(beforeTrash: {
                retired.retirementPending = true
                try journal.update(retired, jobID: completed.id)
                _ = try copy.validate()
            })
            retired.retirementPending = nil
            retired.trashLocation = receipt.trash
            retired.sourceRetirement = receipt
            didRetire?(retired)
            try fault(retired, .afterSourceTrash)
            try journal.update(retired, jobID: completed.id)
        }
        // Keep the final receipt before deciding whether a handoff may start.
        try Task.checkCancellation()
    }
}
