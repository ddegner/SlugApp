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
        try parent.checkCaptureOne()
        if parent !== output { try output.checkCaptureOne() }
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
                             expected: FolderSnapshot?, write: FolderPublication) throws {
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
        if let expected, expected != snapshot { throw FileOperationError.changed(folder) }
        try write.prepare(nil)
        try parent.checkPathIdentity()
        guard let current = try parent.state(folder.lastPathComponent), FileIdentity(current) == FileIdentity(state) else {
            throw FileOperationError.changed(source)
        }
        var result: NSURL?
        try FileManager.default.trashItem(at: folder, resultingItemURL: &result)
        guard let trash = result as URL? else { throw FileOperationError.unverified(folder) }
        let receipt = FolderLocationReceipt(original: folder, trash: trash, parent: parent.identity,
                                            volume: parent.volumeUUID, snapshot: snapshot)
        try write.finish(trash: receipt, syncing: parent)
    }

    private func reverseFolderLocation(_ receipt: FolderLocationReceipt, write: FolderPublication) throws {
        guard let trash = receipt.trash else {
            guard let identity = FolderScanRootIdentity.identity(at: receipt.original) else {
                throw FileOperationError.changed(receipt.original)
            }
            return try trashFolder(receipt.original, identity: identity, expected: receipt.snapshot, write: write)
        }
        let parent = try receipt.validate()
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
        let copy = try reviewed.copy(from: source, into: staged, under: staging, verified: &verified)
        let receipt = FolderLocationReceipt(original: plan.destination, trash: nil, parent: output.identity,
                                            volume: output.volumeUUID, snapshot: verified)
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
                                   renameSources: [URL: PhotoFile] = [:],
                                   opening: Set<URL> = []) throws -> ReviewFileHistoryReceipt {
        guard completed.isComplete || completed.kind == .rename else { throw FileOperationError.invalidRecipe }
        let isRename = completed.kind == .rename
        let incompleteGroups = Set(completed.items.lazy.filter { $0.status != .complete }.map(\.group))
        let items = completed.items.filter {
            $0.status == .complete && !incompleteGroups.contains($0.group)
                && (groups?.contains($0.group) ?? true) && $0.source != $0.destination
        }
        let members = try items.map { item -> ReviewFileHistoryReceipt.Member in
            guard let kind = PhotoFile.Kind.from(extension: item.source.pathExtension),
                  let moved = PhotoFile(url: item.destination, kind: kind),
                  let originalFolder = FolderScanRootIdentity.identity(at: item.source.deletingLastPathComponent()),
                  let movedFolder = FolderScanRootIdentity.identity(at: item.destination.deletingLastPathComponent()) else {
                throw FileOperationError.changed(item.destination)
            }
            let original: PhotoFile
            if isRename {
                guard let source = renameSources[item.source],
                      try FileVersion.read(item.destination, matching: moved).matchesAfterRename(item.sourceVersion),
                      try validatedDirectory(for: item).version(item.source.lastPathComponent, distinctFrom: item.destination.lastPathComponent) == nil else {
                    throw FileOperationError.changed(item.destination)
                }
                original = source
            } else {
                guard try item.completedCopyProof() != nil, moved.isCurrent() else {
                    throw FileOperationError.changed(item.destination)
                }
                guard let file = PhotoFile(url: item.source, kind: kind),
                      try FileVersion.read(item.source, matching: file) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                original = file
            }
            var member = ReviewFileHistoryReceipt.Member(group: item.group, original: original, moved: moved,
                originalFolder: originalFolder, movedFolder: movedFolder,
                destinationAlreadyExisted: item.reviewedCopyOutput != nil)
            if opening.contains(item.destination), let digest = item.verifiedSHA256 {
                member.openedFile = (try FileVersion.read(item.destination, matching: moved), digest)
            }
            return member
        }
        return ReviewFileHistoryReceipt(members: members, isRename: isRename)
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
                                           stopped: error is CancellationError, verifiedRenames: nil, verifiedLocations: [])
        }
        var latest = plan
        do {
            latest = try run(jobID: plan.id, callback: .updates(progress),
                             historyReplay: true).job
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
            for (index, file) in files.enumerated() {
                let item = recorded.items[index]
                if recorded.kind == .rename {
                    var member = receipt.members[index]
                    let target = direction == .undo ? member.original : member.moved
                    guard file.outcome == .moved, let current = PhotoFile(url: target.url, kind: target.kind),
                          let version = try? FileVersion.read(target.url, matching: current),
                          item.matchesPublishedRename(version) else {
                        incompleteGroups.insert(member.group)
                        continue
                    }
                    if direction == .undo { member.original = current }
                    else { member.moved = current; member.openedFile = nil }
                    renames.append(member)
                } else if file.outcome == .copied || file.outcome == .copiedWithSourceAbsent {
                    // Never remove a last copy. Retiring a source requires its own
                    // verified Trash receipt, restored before reversing publication.
                    if file.outcome == .copiedWithSourceAbsent {
                        guard let retired = item.sourceRetirement else { continue }
                        restores.append(retired)
                    }
                    guard item.canUndoCopy, let version = item.publishedCopyVersion,
                          let folder = try? validatedDirectory(for: item),
                          (try? folder.version(item.destination.lastPathComponent)) == version else { continue }
                    copies.append(FileLocationReceipt(original: item.destination, folder: folder, version: version))
                }
            }
            // A split capture would collide with its own companion on the next rename.
            // Keep independent captures whose entire group was verified.
            renames.removeAll { incompleteGroups.contains($0.group) }
            throw FileHistoryReplayFailure(reason: reason, files: files, stopped: stopped,
                verifiedRenames: renames.isEmpty ? nil : .init(members: renames, isRename: true),
                verifiedLocations: restores + copies)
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
            let source = direction == .undo ? member.moved : member.original
            let destination = direction == .undo ? member.original : member.moved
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
            let version: FileVersion
            if direction == .undo, let opened = member.openedFile, !source.isCurrent() {
                // Launch Services updates last-used attributes, changing ctime.
                // Only accept the same physical file with unchanged time, size and bytes.
                let file = try ReadFile(folder: input, name: source.url.lastPathComponent)
                guard file.version.matchesAfterRename(opened.version),
                      try file.consume(overlapHashing: true) == opened.digest,
                      try FileVersion.read(source.url) == file.version else {
                    throw FileOperationError.changed(source.url)
                }
                version = file.version
            } else {
                version = try FileVersion.read(source.url, matching: source)
            }
            var item = FileJobItem(id: UUID(), group: member.group, source: source.url, destination: destination.url,
                                   role: receipt.isRename ? .rename : .primary, sourceVersion: version,
                                   folderIdentity: output.identity, volumeUUID: output.volumeUUID,
                                   manualPhotoCopy: !receipt.isRename, reviewHistoryReplay: true)
            if direction == .redo, member.destinationAlreadyExisted {
                let expected = try FileVersion.read(destination.url, matching: destination)
                var candidates = [item]
                var sourceProofs: [Int: IngestSourceProof] = [:]
                if let conflict = try matchExistingCopyOutputs(&candidates, in: output, sourceProofs: &sourceProofs) {
                    throw conflict
                }
                guard candidates[0].reviewedCopyOutput?.version == expected else {
                    throw FileOperationError.changed(destination.url)
                }
                item = candidates[0]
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
                let folder = try validatedDirectory(for: item)
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                let source = try folder.version(from, distinctFrom: to)
                let destination = try folder.version(to, distinctFrom: from)
                if source == item.sourceVersion, destination == nil { return .unchanged }
                if source == nil, let destination, item.matchesPublishedRename(destination) { return .moved }
                return .uncertain
            }
            let source = try FileVersion.readIfPresent(item.source)
            if source == item.sourceVersion, try FileVersion.readIfPresent(item.destination) == nil { return .unchanged }
            // Stop can cancel a second checksum pass. A verified output whose
            // complete version still matches already carries that proof.
            let published = item.publishedCopyVersion ?? item.reviewedCopyOutput?.version
            if let published, item.status == .complete,
               try FileVersion.readIfPresent(item.destination) == published {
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
        var copies: [UUID: IngestFileProof] = [:]
        var preservedSources = Set<UUID>()
        for (item, member) in zip(job.items, receipt.members) {
            try Task.checkCancellation()
            let source = direction == .undo ? member.moved : member.original
            let destination = direction == .undo ? member.original : member.moved
            guard source.url == item.source, destination.url == item.destination,
                  reversalFoldersMatch(item, member: member, direction: direction) else {
                throw FileOperationError.changed(item.source)
            }
            if job.kind == .copy {
                let version = try FileVersion.readIfPresent(item.source)
                guard let copy = try item.completedCopyProof() else { throw FileOperationError.changed(item.destination) }
                guard version == item.sourceVersion else { throw FileOperationError.changed(item.source) }
                copies[item.id] = copy
                if direction == .undo, member.destinationAlreadyExisted { preservedSources.insert(item.id) }
            } else {
                let folder = try validatedDirectory(for: item)
                guard try folder.version(item.source.lastPathComponent, distinctFrom: item.destination.lastPathComponent) == nil,
                      try item.matchesPublishedRename(FileVersion.read(item.destination)) else {
                    throw FileOperationError.changed(item.destination)
                }
            }
        }
        if job.kind == .copy {
            try retirePhotoCopySources(job, groups: nil, skipping: preservedSources, copies: copies, didRetire: didRetire)
        }
        var result = receipt
        for (index, item) in job.items.enumerated() {
            let member = result.members[index]
            let expected = direction == .undo ? member.original : member.moved
            guard let restored = PhotoFile(url: expected.url, kind: expected.kind) else {
                throw FileOperationError.changed(item.destination)
            }
            if let copy = copies[item.id] {
                try copy.revalidate()
                guard restored.isCurrent() else { throw FileOperationError.changed(item.destination) }
            } else if try !item.matchesPublishedRename(FileVersion.read(restored.url, matching: restored)) {
                throw FileOperationError.changed(item.destination)
            }
            if direction == .undo { result.members[index].original = restored }
            else {
                result.members[index].moved = restored
                result.members[index].openedFile = nil
            }
        }
        return result
    }

    /// Move exactly the files reviewed for Trash, including the companions of each capture.
    public func movePhotosToTrash(
        _ captures: [PhotoCapture], under root: URL, expectedRoot: FolderScanRootIdentity?
    ) throws -> PhotoTrashResult {
        guard !captures.isEmpty else { throw FileOperationError.noFiles }
        try checkCaptureOneProtectionAvailable()
        let root = root.resolvingSymlinksInPath()
        if let expectedRoot, FolderScanRootIdentity.identity(at: root) != expectedRoot {
            throw FileOperationError.changed(root)
        }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(captures) {
            throw FileOperationError.changed(changed.primary.url)
        }

        let files = captures.flatMap(\.files)
        var folders: [URL: JobDirectory] = [:]
        var sources = Set<URL>()
        var reviewed: [(file: PhotoFile, folder: JobDirectory, source: URL)] = []
        reviewed.reserveCapacity(files.count)
        for file in files {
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
            try checkTrashSource(file, in: folder)
            reviewed.append((file, folder, source))
        }

        var movedFileCount = 0
        var receipts: [FileLocationReceipt] = []
        for (file, folder, source) in reviewed {
            do {
                try Task.checkCancellation()
                try checkTrashSource(file, in: folder)
                let version = try FileVersion.read(source, matching: file)
                let receipt = try FileLocationReceipt(original: source, folder: folder, version: version).moveToTrash()
                receipts.append(receipt)
                movedFileCount += 1
            } catch {
                return PhotoTrashResult(movedFileCount: movedFileCount,
                                        failure: "\(file.url.lastPathComponent). \(error.localizedDescription)", receipts: receipts)
            }
        }
        return PhotoTrashResult(movedFileCount: movedFileCount, failure: nil, receipts: receipts)
    }

    func checkTrashSource(_ file: PhotoFile, in folder: JobDirectory) throws {
        try folder.checkPathIdentity()
        guard let state = try folder.state(file.url.lastPathComponent), state.st_mode & S_IFMT == S_IFREG,
              PhotoFile(url: file.url, kind: file.kind, fileState: state) == file else {
            throw FileOperationError.changed(file.url)
        }
        guard state.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw FileOperationError.unavailable(file.url, "Unlock this file in Finder before moving it to the Trash.")
        }
    }

    /// A requested move can retire the originals only after proving every copy and source again.
    public func trashVerifiedCopySources(_ completed: FileJob, groups: Set<Int>? = nil,
                                         skipping retired: Set<UUID> = [],
                                         didRetire: (@Sendable (FileJobItem) -> Void)? = nil) throws {
        try retirePhotoCopySources(completed, groups: groups, skipping: retired, copies: [:], didRetire: didRetire)
    }

    private func retirePhotoCopySources(_ completed: FileJob, groups: Set<Int>?, skipping retired: Set<UUID>,
                                        copies: [UUID: IngestFileProof], didRetire: (@Sendable (FileJobItem) -> Void)?) throws {
        guard completed.kind == .copy, completed.isComplete, !completed.items.isEmpty,
              completed.items.allSatisfy({ !$0.transformsCopy && $0.role == .primary }) else {
            throw FileOperationError.invalidRecipe
        }
        let originals = completed.items.filter { (groups?.contains($0.group) ?? true) && !retired.contains($0.id) }
        guard !originals.isEmpty else { return }
        try checkCaptureOneProtectionAvailable()
        let groupsByIndex = Dictionary(grouping: completed.items.indices) { completed.items[$0].group }
        var verifiedStems = Set<String>()
        var outputs: [IngestFileProof] = []
        outputs.reserveCapacity(originals.count)
        for item in originals {
            try Task.checkCancellation()
            let folder = try JobDirectory(url: item.source.deletingLastPathComponent(), writable: true)
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.source, in: folder)
            try item.checkPhotoCopySourceVersion()
            if let indices = groupsByIndex[item.group], verifiedStems.insert(CopyDestinations.captureID(for: item.source)).inserted {
                try checkRenameSource(item, indexes: indices, in: completed, folder: folder)
            }
            guard let copy = try copies[item.id] ?? item.completedCopyProof() else {
                throw FileOperationError.changed(item.destination)
            }
            outputs.append(copy)
        }
        for (item, copy) in zip(originals, outputs) {
            try Task.checkCancellation()
            try copy.revalidate()
            try item.checkPhotoCopySourceVersion()
            let source = try JobDirectory(url: item.source.deletingLastPathComponent(), writable: true)
            let receipt = try FileLocationReceipt(original: item.source, folder: source, version: item.sourceVersion).moveToTrash()
            var retired = item
            retired.trashLocation = receipt.trash
            retired.sourceRetirement = receipt
            didRetire?(retired)
            try journal.update(retired, jobID: completed.id)
        }
        for copy in outputs { try copy.revalidate() }
    }
}
