import Darwin
import Foundation
import FrameReviewMetadata

extension FileOperations {
    public func previewCopy(
        groups: [[URL]], primary: URL, backup: URL? = nil, rename: RenameRecipe? = nil
    ) throws -> FileJob {
        let first = try JobDirectory(url: primary, writable: true)
        let second = try backup.map { try JobDirectory(url: $0, writable: true) }
        if let second, first.device == second.device || first.volumeUUID == second.volumeUUID {
            throw FileOperationError.overlappingDestinations
        }
        var destinations: [(FileJobRole, JobDirectory)] = [(.primary, first)]
        if let second { destinations.append((.backup, second)) }
        return try makePlan(groups: groups, kind: .copy, destinationFolders: destinations, recipe: rename)
    }

    // Plain copies carry the matching sidecars at planning time. Only
    // transformed photos require all their reviewed metadata inputs.
    private func resolvePhotoCopyInputs(
        _ groups: [PhotoCopyGroup], fileTypes: Set<ExportFileType>?, metadataGroups: Set<Int>
    ) throws -> [PhotoCopyGroup] {
        let indices = groups.indices.filter { groups[$0].reviewedCapture != nil && !metadataGroups.contains($0) }
        let transformed = groups.indices.compactMap { metadataGroups.contains($0) ? groups[$0].reviewedCapture : nil }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(transformed) {
            throw FileOperationError.changedCopySelection(changed.primary.url)
        }
        let current: [PhotoCapture]
        do {
            current = try PhotoLibrary.currentCompanions(of: indices.compactMap { groups[$0].reviewedCapture }, fileTypes: fileTypes)
        } catch FileOperationError.changed(let url) {
            throw FileOperationError.changedCopySelection(url)
        }
        var resolved = groups
        for (index, capture) in zip(indices, current) {
            let group = groups[index]
            guard let reviewed = group.reviewedCapture, Set(reviewed.files) != Set(capture.files) else { continue }
            // A component choice follows the current photo. An explicit list stays literal.
            guard let fileTypes else { continue }
            let members = capture.files(matching: fileTypes)
            resolved[index] = PhotoCopyGroup(
                files: members.map(\.url), outputStem: group.outputStem,
                expectedNoSidecar: fileTypes.contains(.xmp) && !members.contains(where: { $0.kind == .xmp }) ? capture.reviewSidecar : nil,
                reviewedCapture: capture
            )
        }
        return resolved
    }

    public func previewPhotoCopy(
        groups: [PhotoCopyGroup], destination: URL, subfolder: String? = nil, conflicts: PhotoCopyCollisionPolicy,
        jobID: UUID = UUID(), fileTypes: Set<ExportFileType>? = nil
    ) throws -> PhotoCopyPreview {
        let metadataGroups = Set(groups.indices.filter { groups[$0].metadata != nil || groups[$0].embedSavedJPEG })
        let groups = try resolvePhotoCopyInputs(groups, fileTypes: fileTypes, metadataGroups: metadataGroups)
        let templateDate = copyTemplateDate()
        let root = try JobDirectory(url: destination, writable: true)
        let output: JobDirectory?
        let target: URL
        if let subfolder {
            guard Self.validCopyLeaf(subfolder) else { throw FileOperationError.invalidRecipe }
            output = try root.openSubfolderIfPresent(subfolder)
            target = output?.url ?? root.url.appendingPathComponent(subfolder, isDirectory: true)
        } else {
            output = root
            target = root.url
        }
        let (job, skipped, nameConflicts, metadataWrites) = try preparePhotoCopy(
            groups, at: target, in: output, on: root, conflicts: conflicts, templateDate: templateDate, jobID: jobID
        )
        let included = Set(job.items.map(\.group))
        var plain: [PhotoCapture] = []
        var transformed: [PhotoCapture] = []
        for index in groups.indices where included.contains(index) {
            if let sidecar = groups[index].expectedNoSidecar { try requireMissingCopySidecar(sidecar) }
            guard let reviewed = groups[index].reviewedCapture else { continue }
            if metadataGroups.contains(index) { transformed.append(reviewed) } else { plain.append(reviewed) }
        }
        return PhotoCopyPreview(
            items: job.items.map {
                PhotoCopyItem(id: $0.id, group: $0.group, source: $0.source, destination: $0.destination,
                              isAlreadyPresent: $0.reviewedCopyOutput != nil,
                              embedsMetadata: $0.copyImageMetadata != nil && $0.metadataIssue == nil,
                              metadataIssue: $0.metadataIssue, metadataWrite: metadataWrites[$0.id])
            },
            captureRanges: captureRanges(in: job.items),
            destination: target, skippedGroups: skipped, nameConflicts: nameConflicts,
            job: job, root: root.url, rootIdentity: root.identity,
            volumeUUID: root.volumeUUID, subfolder: subfolder, destinationIdentity: output?.identity,
            reviewedCaptures: plain, metadataCaptures: transformed,
            fileTypes: fileTypes, metadataGroups: metadataGroups
        )
    }

    /// Validate each distinct projection once before creating any output folders.
    /// The writer still checks the source version and rendered bytes at publication.
    private func validateRequiredCopyMetadata(_ job: FileJob) throws {
        var checked = Set<URL>()
        for item in job.items {
            try Task.checkCancellation()
            if let issue = item.metadataIssue {
                throw FileOperationError.unavailable(item.source, issue.reason)
            }
            guard let plan = item.copyImageMetadata, plan.strictProjection == nil,
                  plan.savedJPEG == nil, checked.insert(item.source).inserted else { continue }
            if let issue = try item.renderTransformedCopy().issue {
                throw FileOperationError.unavailable(item.source, issue.reason)
            }
        }
    }

    /// Binds the reviewed paths to an actual directory at commit. Persist and run the returned job normally.
    public func materializePhotoCopy(_ preview: PhotoCopyPreview) throws -> FileJob {
        if let conflict = preview.nameConflicts.first { throw conflict.reason }
        var job = preview.job
        try validateRequiredCopyMetadata(job)
        guard !job.items.isEmpty else { throw FileOperationError.noFiles }
        let root = try JobDirectory(url: preview.root, writable: true)
        guard root.url.path == preview.root.path,
              root.identity == preview.rootIdentity, root.volumeUUID == preview.volumeUUID else {
            throw FileOperationError.changed(preview.root)
        }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(preview.reviewedCaptures, fileTypes: preview.fileTypes)
            ?? PhotoLibrary.firstChangedReviewedCapture(preview.metadataCaptures) {
            throw FileOperationError.changedCopySelection(changed.primary.url)
        }
        try checkReviewedSourceVersions(job.items)
        try Task.checkCancellation()
        let output: JobDirectory
        if let subfolder = preview.subfolder {
            if let identity = preview.destinationIdentity {
                guard let opened = try root.openSubfolderIfPresent(subfolder), opened.identity == identity else {
                    throw FileOperationError.changed(preview.destination)
                }
                output = opened
            } else {
                output = try root.createSubfolder(subfolder)
                job.items[0].createdCopyFolder = true
            }
        } else {
            output = root
        }
        guard output.url.path == preview.destination.path,
              output.volumeUUID == preview.volumeUUID else { throw FileOperationError.changed(preview.destination) }
        try checkPhotoCopyTargets(&job.items, in: output)
        // A byte copy now has its complete list. Only transformations can depend
        // on the continued absence of a metadata input.
        for index in job.items.indices where !preview.metadataGroups.contains(job.items[index].group) {
            job.items[index].expectedNoSidecar = nil
        }
        return job
    }

    private func checkPhotoCopyTargets(_ items: inout [FileJobItem], in output: JobDirectory) throws {
        for index in items.indices {
            let item = items[index]
            let name = item.destination.lastPathComponent
            if let reviewed = item.reviewedCopyOutput?.version ?? item.reviewedReplacement {
                guard try output.version(name) == reviewed else { throw FileOperationError.changed(item.destination) }
            } else if try output.contains(name) {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            items[index].folderIdentity = output.identity
            items[index].volumeUUID = output.volumeUUID
        }
        var captures = DestinationCaptureIndex(items: items)
        try captures.checkPlan(in: output, kind: .copy, items: items)
        try output.checkPathIdentity()
    }

    public func confirmPhotoCopy(
        _ preview: PhotoCopyPreview, after finish: PhotoCopyFinishAction?,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> FileJob {
        // The caller can check in-memory state after waiting for the file actor and before any irreversible work.
        try Task.checkCancellation()
        if let beforeCommit { try await beforeCommit() }
        var job = try materializePhotoCopy(preview)
        job.items[0].manualPhotoCopy = true
        job.items[0].copyFinishAction = finish
        try persist(job)
        return job
    }

    /// Plan one verified move, even when a template splits the selection into
    /// several folders. No file is published until all groups pass preflight.
    public func previewPhotoMove(
        _ destinations: [(folder: URL, captures: [PhotoCapture])], under root: URL,
        expectedRoot: FolderScanRootIdentity, jobID: UUID = UUID()
    ) throws -> FileJob {
        try checkCaptureOneProtectionAvailable()
        let root = root.resolvingSymlinksInPath()
        guard FolderScanRootIdentity.identity(at: root) == expectedRoot else { throw FileOperationError.changed(root) }
        let captures = destinations.flatMap(\.captures)
        guard !captures.isEmpty else { throw FileOperationError.noFiles }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(captures) {
            throw FileOperationError.changed(changed.primary.url)
        }
        var sources = Set<URL>()
        var items: [FileJobItem] = []
        var offset = 0
        var plannedFolders = Set<String>()
        for (folder, photos) in destinations {
            try Task.checkCancellation()
            let output = try JobDirectory(url: folder, writable: true)
            guard PhotoLibrary.canonicalPath(for: output.url) == folder.path else { throw FileOperationError.changed(folder) }
            guard plannedFolders.insert("\(output.device):\(output.identity.inode)").inserted else {
                throw FileOperationError.duplicateDestination(folder)
            }
            var reviewed: [URL: PhotoFile] = [:]
            let groups = try photos.map { capture in
                try Task.checkCancellation()
                guard !capture.hasAmbiguousCompanions else { throw FileOperationError.changed(capture.primary.url) }
                return try capture.files.map { file in
                    let source = resolveCopyPath(file.url)
                    guard sources.insert(source).inserted else { throw FileOperationError.duplicateSource(file.url) }
                    reviewed[source] = file
                    return source
                }
            }
            let plan = try makePlan(groups: groups, kind: .copy,
                                    destinationFolders: [(.primary, output)], recipe: nil,
                                    reviewedFiles: reviewed, startingGroup: offset)
            for (parent, members) in Dictionary(grouping: plan.items, by: { $0.source.deletingLastPathComponent() }) {
                let source = try JobDirectory(url: parent, writable: true)
                guard source.url.pathComponents.starts(with: root.pathComponents),
                      FileManager.default.isWritableFile(atPath: source.url.path) else {
                    throw FileOperationError.unavailable(parent, "Choose a writable source folder.")
                }
                try source.checkCaptureOne()
                for member in members {
                    try checkCaptureOneSource(member.source, in: source)
                    guard let file = reviewed[member.source] else { throw FileOperationError.changed(member.source) }
                    try checkTrashSource(file, in: source)
                }
            }
            try output.checkPathIdentity()
            items += plan.items
            offset += photos.count
        }
        items[0].manualPhotoCopy = true
        return FileJob(id: jobID, kind: .copy, createdAt: Date(), items: items)
    }

    public func previewPhotoTransfer(groups: [PhotoCopyGroup], destination: URL, jobID: UUID = UUID()) throws -> PhotoTransferPreview {
        // Both Copy and Move use only the URLs dragged from Finder. A Slug: drag carries photos.
        let indices = groups.indices.filter { groups[$0].reviewedCapture != nil }
        let current = try PhotoLibrary.currentCompanions(of: groups.compactMap(\.reviewedCapture))
        let captures = Dictionary(uniqueKeysWithValues: zip(indices, current))
        let output = try JobDirectory(url: destination, writable: true)
        var names = try PhotoCopyNameIndex(output: output, destination: output.url, caseSensitive: output.caseSensitive)
        var conflicts: [PhotoTransferConflict] = []
        var seen = Set<URL>()
        var items: [FileJobItem] = []
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            guard group.metadata == nil, !group.embedSavedJPEG, group.expectedNoSidecar == nil else {
                throw FileOperationError.invalidRecipe
            }
            let capture = captures[index]
            let files = capture?.files.map(\.url) ?? group.files
            guard let first = files.first else { throw FileOperationError.noFiles }
            let anchor = capture?.primary.url ?? first
            let stem = CopyCaptureInput.stem(for: group.outputStem, members: files,
                                            imageStem: MediaFileKind.captureStem(anchor.lastPathComponent as NSString),
                                            caseSensitive: output.caseSensitive)
            let leaves = try Self.copyNames(for: files, stem: stem)
            var planned: [FileJobItem] = []
            do {
                for (file, leaf) in zip(files, leaves) {
                    let reviewed = capture?.files.first { $0.url == file }
                    let (source, version) = try readPlannedSource(file, seen: &seen, reviewed: reviewed)
                    planned.append(FileJobItem(id: UUID(), group: index, source: source,
                        destination: output.url.appendingPathComponent(leaf, isDirectory: false), role: .primary,
                        sourceVersion: version, folderIdentity: output.identity, volumeUUID: output.volumeUUID,
                        explicitFile: capture == nil ? true : nil))
                }
            } catch FileOperationError.changedRenameSelection(let url) {
                throw FileOperationError.changed(url)
            }
            var replacementBlock = try names.conflict(leaves, allowsMatchingLeaves: true)
            var hasMatch = false
            for offset in planned.indices {
                let item = planned[offset]
                guard let state = try output.state(item.destination.lastPathComponent) else { continue }
                hasMatch = true
                guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                    replacementBlock = .duplicateDestination(item.destination)
                    continue
                }
                let version = try FileVersion(state: state, url: item.destination)
                if version.identity == item.sourceVersion.identity {
                    var source = stat()
                    guard lstat(item.source.path, &source) == 0 else { throw ioError(item.source) }
                    if source.st_dev == output.device { replacementBlock = .duplicateDestination(item.destination) }
                }
                planned[offset].reviewedReplacement = version
            }
            if hasMatch || replacementBlock != nil {
                conflicts.append(PhotoTransferConflict(id: index, filename: files.first(where: {
                    PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true
                })?.lastPathComponent ?? leaves[0], replacementBlock: replacementBlock))
            }
            names.reserve(leaves)
            items.append(contentsOf: planned)
        }
        guard !items.isEmpty else { throw FileOperationError.noFiles }
        let job = FileJob(id: jobID, kind: .copy, createdAt: Date(), items: items)
        return PhotoTransferPreview(destination: output.url, conflicts: conflicts, job: job,
                                    destinationIdentity: output.identity, volumeUUID: output.volumeUUID)
    }

    /// A recursive Contact Sheet can select several folders. Duplicate beside
    /// each source but persist one ordered job and therefore one Undo.
    public func planDuplicates(
        _ groups: [PhotoCopyGroup], jobID: UUID = UUID(),
        beforeCommit: (@Sendable (FileJob) async throws -> Void)? = nil
    ) async throws -> FileJob {
        guard !groups.isEmpty else { throw FileOperationError.noFiles }
        let byFolder = try Dictionary(grouping: groups.indices) { index in
            guard let capture = groups[index].reviewedCapture else { throw FileOperationError.invalidRecipe }
            return capture.directory
        }
        var members = [[FileJobItem]](repeating: [], count: groups.count)
        for (folder, indices) in byFolder {
            let preview = try previewPhotoTransfer(groups: indices.map { groups[$0] }, destination: folder)
            guard let part = try materializePhotoTransfer(preview, choices: preview.keepBothChoices) else {
                throw FileOperationError.noFiles
            }
            for var item in part.items {
                item.group = indices[item.group]
                members[item.group].append(item)
            }
        }
        guard members.allSatisfy({ !$0.isEmpty }) else { throw FileOperationError.noFiles }
        let job = FileJob(id: jobID, kind: .copy, createdAt: Date(), items: members.flatMap { $0 })
        return try await commitPhotoTransfer(job, beforeCommit: beforeCommit)
    }

    public func confirmPhotoTransfer(
        _ preview: PhotoTransferPreview, choices: [Int: PhotoTransferConflictChoice], finderOrder: [URL] = [],
        beforeCommit: (@Sendable (FileJob) async throws -> Void)? = nil
    ) async throws -> FileJob? {
        guard var job = try materializePhotoTransfer(preview, choices: choices) else { return nil }
        if !finderOrder.isEmpty {
            // Grouping sets one Keep Both stem. Execution keeps the original pasteboard order,
            // even when another file appears between the JPEG and its sidecar.
            var remaining = Dictionary(uniqueKeysWithValues: job.items.map { ($0.source, $0) })
            job.items = finderOrder.compactMap { remaining.removeValue(forKey: resolveCopyPath($0)) }
            guard remaining.isEmpty else { throw FileOperationError.invalidRecipe }
        }
        return try await commitPhotoTransfer(job, beforeCommit: beforeCommit)
    }

    private func commitPhotoTransfer(
        _ plan: FileJob, beforeCommit: (@Sendable (FileJob) async throws -> Void)?
    ) async throws -> FileJob {
        var job = plan
        job.items[0].manualPhotoCopy = true
        try await beforeCommit?(job)
        try Task.checkCancellation()
        try persist(job)
        return job
    }

    private func materializePhotoTransfer(_ preview: PhotoTransferPreview,
                                          choices: [Int: PhotoTransferConflictChoice]) throws -> FileJob? {
        try Task.checkCancellation()
        let conflicts = Set(preview.conflicts.map(\.id))
        guard Set(choices.keys) == conflicts else { throw FileOperationError.invalidRecipe }
        for conflict in preview.conflicts where choices[conflict.id] == .replace {
            if let block = conflict.replacementBlock { throw block }
        }
        let active = preview.job.items.filter { choices[$0.group] != .skip }
        guard !active.isEmpty else { return nil }
        let output = try JobDirectory(url: preview.destination, writable: true)
        guard output.url.path == preview.destination.path, output.identity == preview.destinationIdentity,
              output.volumeUUID == preview.volumeUUID else { throw FileOperationError.changed(preview.destination) }
        // Internal drops resolved companions after earlier saves, before asking
        // about naming conflicts. Keep that same list through confirmation.
        let groups = Dictionary(grouping: active, by: \.group)
        if choices.values.contains(.replace) { try output.checkCaptureOne() }
        var names = choices.values.contains(.keepBoth)
            ? try PhotoCopyNameIndex(output: output, destination: output.url, caseSensitive: output.caseSensitive) : nil
        for item in active {
            try Task.checkCancellation()
            try item.checkPhotoCopySourceVersion()
            if choices[item.group] == .keepBoth { continue }
            names?.reserve([item.destination.lastPathComponent])
            if item.reviewedReplacement != nil {
                try checkCaptureOneSource(item.destination, in: output)
            }
        }
        var job = preview.job
        job.items.removeAll(keepingCapacity: true)
        for group in groups.keys.sorted() {
            let items = groups[group, default: []]
            guard choices[group] == .keepBoth, let checking = names else {
                job.items.append(contentsOf: items)
                continue
            }
            let destinations = items.map(\.destination)
            let renamed = try finderCopyNames(for: destinations, checking: checking)
            names?.reserve(renamed)
            for (item, leaf) in zip(items, renamed) {
                var copy = FileJobItem(id: item.id, group: group, source: item.source,
                                       destination: output.url.appendingPathComponent(leaf), role: item.role,
                                       sourceVersion: item.sourceVersion, folderIdentity: output.identity, volumeUUID: output.volumeUUID)
                copy.explicitFile = item.explicitFile
                job.items.append(copy)
            }
        }
        try checkPhotoCopyTargets(&job.items, in: output)
        return job
    }

    /// Plans one job across all selected sources and both destination volumes.
    public func previewIngest(
        groups: [IngestGroup], primary: URL, backup: URL? = nil, incremental: Bool = false,
        sourceRoots: [URL] = [], sourceHistorySkippedReceipts: [IngestSourceCaptureReceipt] = [], renamesNewConflicts: Bool = false,
        date: Date? = nil, jobID: UUID = UUID(),
        onCheckingCaptures: (@Sendable (_ checked: Int, _ total: Int) -> Void)? = nil
    ) throws -> IngestPreview {
        let templateDate = copyTemplateDate(on: date)
        var targets = try Self.ingestTargets(primary: primary, backup: backup)
        let rootURLs = Set(groups.compactMap { $0.sourceRoot ?? $0.copy.files.first?.deletingLastPathComponent() } + sourceRoots)
        let sourceRoots = try Self.ingestSourceRoots(rootURLs)
        for target in targets { try Self.checkIngestSourceOverlap(target.root, sources: sourceRoots) }
        // Reserve planned subfolders before assigning any file names, even if a later capture needs them.
        let reservedFolders: [String: Set<String>]
        if renamesNewConflicts {
            for group in groups {
                try Task.checkCancellation()
                guard group.relativeDirectory.allSatisfy(Self.validCopyLeaf) else { throw FileOperationError.invalidRecipe }
                for index in targets.indices { _ = try targets[index].resolve(group.relativeDirectory) }
            }
            reservedFolders = Self.reservedIngestFolders(in: targets)
        } else {
            reservedFolders = [:]
        }
        var receipts: IngestVerificationIndex?
        let needsUnifiedStems = targets.contains(where: \.caseSensitive)
        var seen = Set<URL>()
        var items: [FileJobItem] = []
        var proofs: [IngestCaptureProof] = []
        var sourceReceipts: [Int: IngestSourceCaptureReceipt] = [:]
        var nameIndexes: [String: PhotoCopyNameIndex] = [:]
        var checkedFolders = Set<URL>()
        var nextCheckingUpdate = ContinuousClock.now
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            if let onCheckingCaptures, ContinuousClock.now >= nextCheckingUpdate {
                onCheckingCaptures(index, groups.count)
                nextCheckingUpdate = .now + .milliseconds(250)
            }
            guard let input = try prepareCopyCapture(group.copy, seen: &seen, templateDate: templateDate) else { continue }
            guard group.relativeDirectory.allSatisfy(Self.validCopyLeaf) else { throw FileOperationError.invalidRecipe }
            let stem = input.stem(for: group.copy.outputStem, caseSensitive: needsUnifiedStems)
            let outputs = try targets.indices.map { try targets[$0].resolve(group.relativeDirectory) }
            for output in outputs where checkedFolders.insert(output.url).inserted {
                try Self.checkIngestSourceOverlap(output.url, sources: sourceRoots)
            }
            let capture = try planIngestCapture(input, group: index, stem: stem, outputs: outputs,
                                                targets: targets, incremental: renamesNewConflicts,
                                                reservedFolders: reservedFolders, indexes: &nameIndexes)
            if let sidecar = group.copy.expectedNoSidecar { try requireMissingCopySidecar(sidecar) }
            // A capture can only be skipped when every destination file already exists.
            // A fresh job folder therefore needs no historical transfer records at all.
            if incremental, receipts == nil, let first = capture.first,
               FileManager.default.fileExists(atPath: first.destination.path) {
                receipts = IngestVerificationIndex(jobs: try jobs())
            }
            if let proof = try receipts?.prove(capture) {
                proofs.append(proof)
            } else {
                // A capture with an occupied path and incomplete proof cannot be copied.
                // Stop here before reading the rest of the card to prove later captures.
                if receipts != nil, let occupied = capture.first(where: {
                    FileManager.default.fileExists(atPath: $0.destination.path)
                }) {
                    throw FileOperationError.duplicateDestination(occupied.destination)
                }
                items.append(contentsOf: capture)
                sourceReceipts[index] = group.sourceReceipt
            }
        }
        guard !items.isEmpty || !proofs.isEmpty || !sourceHistorySkippedReceipts.isEmpty else { throw FileOperationError.noFiles }
        try Self.checkIngestDestinations(of: items, targets: targets)
        // An all-skipped preview is the final decision. Mixed jobs recheck content at confirmation.
        for receipt in sourceHistorySkippedReceipts { try receipt.revalidate(verifyContents: items.isEmpty) }
        onCheckingCaptures?(groups.count, groups.count)
        var job = FileJob(id: jobID, kind: .copy, createdAt: Date(), items: items)
        job.ingestSourceReceipts = sourceReceipts
        return ingestPreview(job, targets: targets, proofs: proofs, skipped: sourceHistorySkippedReceipts)
    }

    private func ingestPreview(_ job: FileJob, targets: [IngestTargetTree],
                               proofs: [IngestCaptureProof] = [], skipped: [IngestSourceCaptureReceipt] = []) -> IngestPreview {
        let ranges = captureRanges(in: job.items)
        return IngestPreview(
            items: job.items.map {
                IngestPreviewItem(id: $0.id, group: $0.group, role: $0.role, source: $0.source,
                                  destination: $0.destination, bytes: $0.plannedCopyBytes,
                                  embedsMetadata: $0.copyImageMetadata != nil, metadataIssue: $0.metadataIssue)
            },
            captureRanges: ranges, primary: targets[0].root, backup: targets.dropFirst().first?.root,
            captureCount: ranges.count, skippedCaptureCount: skipped.count + proofs.count,
            job: job, targets: targets, proofs: proofs, skippedSourceReceipts: skipped
        )
    }

    public func stoppedIngest() throws -> FileJobSummary? {
        try journal.stoppedIngestSummary()
    }

    /// Replay only the original instructions. Status, temporary files and Undo
    /// belong to the attempt that created them.
    public func prepareIngestContinuation(_ stopped: FileJob) throws -> IngestPreview {
        guard stopped.ingestEnding == .stopped, let summary = try stoppedIngest(), summary.id == stopped.id,
              let primary = summary.primaryDirectory else { throw FileOperationError.invalidRecipe }
        var original = stopped
        try journal.restoreIngestReceipts(&original)
        let route = original.ingestSourceRoute ?? IngestSourceRoute(primary: primary, backup: summary.backupDirectory)
        var targets = try Self.ingestTargets(primary: route.primary, backup: route.backup)
        var job = FileJob(id: UUID(), kind: .copy, createdAt: Date(), items: [])
        job.ingestSourceReceipts = original.ingestSourceReceipts
        for receipt in job.ingestSourceReceipts.values { try receipt.revalidate(verifyContents: true) }
        var folders: [URL: JobDirectory] = [:]
        for range in captureRanges(in: original.items) {
            var proofs: [Int: IngestSourceProof] = [:]
            for i in targets.indices {
                try Task.checkCancellation()
                let members = original.items[range].filter { $0.role == targets[i].role }
                guard let first = members.first else { throw FileOperationError.invalidRecipe }
                let parent = first.destination.deletingLastPathComponent()
                let root = targets[i].root.pathComponents
                guard parent.pathComponents.starts(with: root) else { throw FileOperationError.changed(parent) }
                let node = try targets[i].resolve(Array(parent.pathComponents.dropFirst(root.count)))
                guard node.identity == first.folderIdentity else { throw FileOperationError.changed(parent) }
                let folder = try validatedCopyDirectory(for: first, using: &folders)
                var files = try members.enumerated().map { index, item in
                    guard item.destination.deletingLastPathComponent() == parent,
                          item.folderIdentity == folder.identity, item.volumeUUID == folder.volumeUUID,
                          item.stageCleanupIssue == nil else { throw FileOperationError.changed(item.destination) }
                    // A verified receipt already knows the exact bytes, including embedded metadata.
                    if item.verifiedCopyVersion != nil, let digest = item.verifiedSHA256 {
                        proofs[index] = IngestSourceProof(digest: digest, revalidate: { try item.checkPhotoCopySourceVersion() },
                                                         metadataIssue: item.metadataIssue)
                    }
                    return FileJobItem(id: UUID(), group: item.group, source: item.source, destination: item.destination,
                                       role: item.role, sourceVersion: item.sourceVersion, folderIdentity: folder.identity,
                                       volumeUUID: item.volumeUUID, copyMetadata: item.copyMetadata,
                                       copyImageMetadata: item.copyImageMetadata, metadataIssue: item.metadataIssue,
                                       expectedNoSidecar: item.expectedNoSidecar)
                }
                if let conflict = try matchExistingCopyOutputs(&files, in: folder, sourceProofs: &proofs) {
                    if case .duplicateDestination(let url) = conflict { throw FileOperationError.changed(url) }
                    throw conflict
                }
                job.items += files
            }
        }
        guard !job.items.isEmpty, job.items.count == original.items.count else { throw FileOperationError.invalidRecipe }
        job.items[0].continuedFrom = original.id
        job.items[0].ingestContext = original.items[0].ingestContext
        job.items[0].ingestFinishAction = original.ingestFinishAction
        job.items[0].manualIngest = true
        try Self.checkIngestDestinations(of: job.items, targets: targets)
        return ingestPreview(job, targets: targets)
    }

    /// A new request owns its numbers and settings. Only reuse an existing file
    /// after comparing it with the bytes this command would publish.
    private func planIngestCapture(
        _ input: CopyCaptureInput, group: Int, stem: String?, outputs: [IngestTargetTree.Node],
        targets: [IngestTargetTree], incremental: Bool,
        reservedFolders: [String: Set<String>], indexes: inout [String: PhotoCopyNameIndex]
    ) throws -> [FileJobItem] {
        let metadata = try input.metadata?.plannedOutput()
        let paths = outputs.map(\.url.path)
        if incremental {
            for i in paths.indices where indexes[paths[i]] == nil {
                let folder = try targets[i].openIfPlanned(outputs[i])
                indexes[paths[i]] = try PhotoCopyNameIndex(output: folder, destination: outputs[i].url,
                    caseSensitive: targets[i].caseSensitive, reservedLeaves: reservedFolders[paths[i], default: []])
            }
        }
        let original = try Self.copyNames(for: input.members, stem: stem)
        let extensionBytes = input.members.map { $0.captureFileExtension.utf8.count }.max() ?? 0
        var proofs: [Int: IngestSourceProof] = [:]
        candidate: for number in 1...Int.max {
            try Task.checkCancellation()
            let names = try number == 1 ? original : numberedCopyNames(
                for: input.members, stem: stem ?? input.imageStem, extensionBytes: extensionBytes, number: number
            )
            var capture: [FileJobItem] = []
            for i in targets.indices {
                if try indexes[paths[i]]?.conflict(names, allowsMatchingLeaves: true) != nil { continue candidate }
                var files: [FileJobItem] = []
                appendCopyFiles(input, names: names, group: group, role: targets[i].role, at: outputs[i].url,
                                identity: outputs[i].identity ?? targets[i].rootIdentity, volumeUUID: targets[i].volumeUUID,
                                metadata: metadata, items: &files)
                if let folder = indexes[paths[i]]?.output,
                   try matchExistingCopyOutputs(&files, in: folder, sourceProofs: &proofs) != nil { continue candidate }
                capture += files
            }
            for path in paths { indexes[path]?.reserve(names) }
            return capture
        }
        throw FileOperationError.invalidRecipe
    }

    public func previewIngestSample(
        _ group: IngestGroup, primary: URL, backup: URL?, renamesNewConflicts: Bool, date: Date
    ) throws -> (sourceName: String, relativeName: String, patch: XMPPatch?)? {
        let preview = try previewIngest(groups: [group], primary: primary, backup: backup,
                                        renamesNewConflicts: renamesNewConflicts, date: date)
        guard let item = preview.items.first(where: {
            $0.role == .primary && PhotoFile.Kind.from(extension: $0.destination.pathExtension)?.isImage == true
        }) else { return nil }
        let path = item.destination.pathComponents.dropFirst(preview.primary.pathComponents.count).joined(separator: "/")
        return (item.source.lastPathComponent, path, try preview.firstCaptureMetadata())
    }

    func captureRanges(in items: [FileJobItem]) -> [Range<Int>] {
        guard !items.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var start = 0
        for index in items.indices.dropFirst() where items[index].group != items[start].group {
            ranges.append(start..<index)
            start = index
        }
        ranges.append(start..<items.endIndex)
        return ranges
    }

    public func confirmIngest(
        _ preview: IngestPreview, after finish: IngestFinishAction? = nil, autoIngestRuleID: UUID? = nil,
        context: ExportIngestContext? = nil
    ) throws -> FileJob {
        var job = preview.job
        try validateRequiredCopyMetadata(job)
        for proof in preview.proofs { try proof.revalidate() }
        for receipt in preview.skippedSourceReceipts { try receipt.revalidate(verifyContents: true) }
        guard !job.items.isEmpty else { throw FileOperationError.noFiles }
        for receipt in job.ingestSourceReceipts.values { try receipt.revalidate() }
        try checkReviewedSourceVersions(job.items)
        // Validate both trees first so a stale source or destination cannot create any folders.
        for target in preview.targets { try target.revalidate() }
        try Self.checkIngestDestinations(of: job.items, targets: preview.targets)
        var created: [CreatedIngestFolder] = []
        do {
            var folders: [String: FileIdentity] = [:]
            for target in preview.targets {
                try target.materialize(in: &folders, created: &created)
            }
            for index in job.items.indices {
                let parent = job.items[index].destination.deletingLastPathComponent()
                guard let identity = folders[parent.path] else { throw FileOperationError.changed(parent) }
                job.items[index].folderIdentity = identity
            }
            if job.items[0].continuedFrom == nil {
                job.items[0].ingestContext = context
                job.items[0].manualIngest = autoIngestRuleID == nil ? true : nil
                job.items[0].ingestFinishAction = finish
                job.items[0].autoIngestRuleID = autoIngestRuleID
            }
            job.ingestSourceRoute = IngestSourceRoute(primary: preview.primary, backup: preview.backup)
            try persist(job)
            return job
        } catch {
            for folder in created.reversed() { folder.removeIfEmpty() }
            throw error
        }
    }

    private func checkReviewedSourceVersions(_ items: [FileJobItem]) throws {
        // The primary and backup share the same input. Each source check includes
        // its expected sidecar absence. Skipped captures carry their own proof.
        for item in items where item.role == .primary {
            try Task.checkCancellation()
            try item.checkPhotoCopySourceVersion()
        }
    }

    private static func ingestTargets(primary: URL, backup: URL?) throws -> [IngestTargetTree] {
        let first = try JobDirectory(url: primary, writable: true)
        var targets = [IngestTargetTree(role: .primary, root: first)]
        if let backup {
            let second = try JobDirectory(url: backup, writable: true)
            guard first.device != second.device, first.volumeUUID != second.volumeUUID else {
                throw FileOperationError.overlappingDestinations
            }
            targets.append(IngestTargetTree(role: .backup, root: second))
        }
        return targets
    }

    private static func ingestSourceRoots(_ roots: Set<URL>) throws -> [(url: URL, path: String)] {
        try roots.map { source in
            guard source.isFileURL else { throw FileOperationError.unavailable(source, "Choose a local folder.") }
            let resolved = source.resolvingSymlinksInPath()
            return (resolved, PhotoLibrary.identifierComponent(resolved.path, caseSensitive: false))
        }
    }

    private static func checkIngestSourceOverlap(_ output: URL, sources: [(url: URL, path: String)]) throws {
        let path = PhotoLibrary.identifierComponent(output.path, caseSensitive: false)
        if let source = sources.first(where: { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) {
            throw FileOperationError.ingestDestinationWithinSource(destination: output, source: source.url)
        }
    }

    /// Checks names and reports the first estimated space shortfall without opening source image contents.
    /// Incremental conflicts with files on disk are decided during verified planning.
    public static func inspectIngestDestinations(
        groups: [IngestGroup], sources: [URL], primary: URL, backup: URL?, incremental: Bool, incomingBytes: Int64?,
        renamesNewConflicts: Bool = false
    ) throws -> (role: FileJobRole, missingBytes: Int64)? {
        var targets = try ingestTargets(primary: primary, backup: backup)
        let sourceRoots = try ingestSourceRoots(Set(sources))
        for target in targets { try checkIngestSourceOverlap(target.root, sources: sourceRoots) }
        let unified = targets.contains(where: \.caseSensitive)
        var names: [(destination: URL, group: Int)] = []
        var checkedFolders = Set<URL>()
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            guard group.relativeDirectory.allSatisfy(validCopyLeaf) else { throw FileOperationError.invalidRecipe }
            let members = group.copy.files
            guard let image = members.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else { continue }
            let stem = CopyCaptureInput.stem(for: group.copy.outputStem, members: members,
                                             imageStem: image.deletingPathExtension().lastPathComponent, caseSensitive: unified)
            let leaves = try copyNames(for: members, stem: stem)
            for target in targets.indices {
                let output = try targets[target].resolve(group.relativeDirectory)
                if checkedFolders.insert(output.url).inserted { try checkIngestSourceOverlap(output.url, sources: sourceRoots) }
                names += leaves.map { (output.url.appendingPathComponent($0), index) }
            }
        }
        if !renamesNewConflicts { try checkIngestDestinations(names, targets: targets, checkExisting: !incremental) }
        guard !incremental, let incomingBytes, incomingBytes > 0 else { return nil }
        for target in targets {
            guard let values = try? target.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                         .volumeAvailableCapacityKey]),
                  let capacity = values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init),
                  capacity >= 0, capacity < incomingBytes else { continue }
            return (target.role, incomingBytes - capacity)
        }
        return nil
    }

    /// Files already verified in place are neither new names nor conflicts for their companions.
    private static func checkIngestDestinations(of items: [FileJobItem], targets: [IngestTargetTree]) throws {
        let reviewed = items.compactMap { item in item.reviewedCopyOutput.map { (item.destination, $0.version) } }
        try checkIngestDestinations(items.map { ($0.destination, $0.group) }, targets: targets,
                                    reviewed: Dictionary(reviewed, uniquingKeysWith: { first, _ in first }))
    }

    private static func checkIngestDestinations(
        _ items: [(destination: URL, group: Int)], targets: [IngestTargetTree], checkExisting: Bool = true,
        reviewed: [URL: FileVersion] = [:]
    ) throws {
        let byFolder = Dictionary(grouping: items.indices) { items[$0].destination.deletingLastPathComponent().path }
        let reservedFolders = reservedIngestFolders(in: targets)
        for tree in targets {
            for node in tree.nodes {
                try Task.checkCancellation()
                guard let indexes = byFolder[node.url.path] else { continue }
                let folder = try checkExisting ? tree.openIfPlanned(node) : nil
                var names = try PhotoCopyNameIndex(output: folder, destination: node.url, caseSensitive: tree.caseSensitive,
                                                   reservedLeaves: reservedFolders[node.url.path, default: []])
                // The per-folder indexes preserve capture order because preview appends one group at a time.
                var start = 0
                while start < indexes.count {
                    let capture = items[indexes[start]].group
                    var end = start + 1
                    while end < indexes.count, items[indexes[end]].group == capture { end += 1 }
                    let leaves = indexes[start..<end].map { items[$0].destination.lastPathComponent }
                    if let conflict = try names.conflict(leaves, allowsMatchingLeaves: !reviewed.isEmpty) { throw conflict }
                    if !reviewed.isEmpty {
                        for index in indexes[start..<end] {
                            let url = items[index].destination
                            guard try folder?.version(url.lastPathComponent) == reviewed[url] else {
                                throw FileOperationError.changed(url)
                            }
                        }
                    }
                    names.reserve(leaves)
                    start = end
                }
            }
        }
    }

    private static func reservedIngestFolders(in targets: [IngestTargetTree]) -> [String: Set<String>] {
        var reservedFolders: [String: Set<String>] = [:]
        for tree in targets {
            for node in tree.nodes.dropFirst() {
                let parent = node.url.deletingLastPathComponent().path
                let name = PhotoLibrary.identifierComponent(node.url.lastPathComponent, caseSensitive: false)
                    .precomposedStringWithCanonicalMapping
                reservedFolders[parent, default: []].insert(name)
            }
        }
        return reservedFolders
    }

    public func previewRename(groups: [[URL]], recipe: RenameRecipe) throws -> FileJob {
        try makePlan(groups: groups, kind: .rename, destinationFolders: [], recipe: recipe)
    }

    public func previewRename(captures: [PhotoCapture], recipe: RenameRecipe, jobID: UUID = UUID()) throws -> FileJob {
        let current: [PhotoCapture]
        do { current = try PhotoLibrary.currentCompanions(of: captures) }
        catch FileOperationError.changed(let url) { throw FileOperationError.changedRenameSelection(url) }
        var reviewedFiles: [URL: PhotoFile] = [:]
        let groups = try current.map { capture -> [URL] in
            try Task.checkCancellation()
            for file in capture.files {
                guard reviewedFiles.updateValue(file, forKey: file.url) == nil else {
                    throw FileOperationError.duplicateSource(file.url)
                }
            }
            return capture.files.map(\.url)
        }
        return try makePlan(groups: groups, kind: .rename, destinationFolders: [], recipe: recipe,
                            reviewedFiles: reviewedFiles, originalStems: captures.map(\.storageStem), jobID: jobID)
    }

    /// Refresh sidecars before committing a forward file command. Never expand
    /// permission to replace a destination. The final plan still passes all normal checks.
    private func refreshSidecars(in groups: inout [Int: [FileJobItem]], reviewed: [Int: PhotoCapture]) throws {
        guard !reviewed.isEmpty else { return }
        let indices = reviewed.keys.sorted()
        let current = try PhotoLibrary.currentCompanions(of: indices.compactMap { reviewed[$0] })
        for (index, capture) in zip(indices, current) {
            guard var members = groups.removeValue(forKey: index),
                  let image = members.first(where: { $0.source.lastPathComponent == capture.filename }) else {
                throw FileOperationError.changed(capture.primary.url)
            }
            for kind in PhotoFile.Kind.sidecarKinds {
                let existing = members.firstIndex { PhotoFile.Kind.from(extension: $0.source.pathExtension) == kind }
                if let sidecar = capture.files.first(where: { $0.kind == kind }) {
                    let source = image.source.deletingLastPathComponent().appendingPathComponent(sidecar.url.lastPathComponent)
                    let old = existing.map { members[$0] }
                    if let old, old.source != source { throw FileOperationError.changed(old.source) }
                    let destination = old?.destination ?? image.destination.deletingPathExtension().appendingPathExtension(source.captureFileExtension)
                    try Self.checkSidecarName(source, renamedTo: destination.lastPathComponent)
                    var item = FileJobItem(id: old?.id ?? UUID(), group: index, source: source, destination: destination,
                                           role: image.role, sourceVersion: try FileVersion.read(source, matching: sidecar),
                                           folderIdentity: image.folderIdentity, volumeUUID: image.volumeUUID)
                    item.reviewedReplacement = old?.reviewedReplacement
                    if let existing { members[existing] = item } else { members.append(item) }
                } else if let existing {
                    throw FileOperationError.changed(members[existing].source)
                }
            }
            groups[index] = members
        }
    }

    public func confirmRename(_ plan: FileJob, captures: [PhotoCapture]) throws -> FileJob {
        var groups = Dictionary(grouping: plan.items, by: \.group)
        guard groups.count == captures.count else { throw FileOperationError.invalidRecipe }
        try refreshSidecars(in: &groups, reviewed: Dictionary(uniqueKeysWithValues: zip(captures.indices, captures)))
        var final = plan
        final.items = captures.indices.flatMap { groups[$0, default: []] }
        try confirmRename(final)
        return final
    }

    public func confirmRename(_ plan: FileJob) throws {
        guard plan.kind == .rename, !plan.items.isEmpty else { throw FileOperationError.invalidRecipe }
        try Task.checkCancellation()
        try checkCaptureOneProtectionAvailable()
        let directories = Dictionary(grouping: plan.items) { $0.source.deletingLastPathComponent() }
        var captures = DestinationCaptureIndex(items: plan.items)
        for items in directories.values {
            try Task.checkCancellation()
            guard let first = items.first else { continue }
            let folder = try validatedDirectory(for: first)
            try folder.checkCaptureOne()
            for item in items {
                try Task.checkCancellation()
                guard item.status == .pending else { throw FileOperationError.invalidRecipe }
                guard try folder.version(item.source.lastPathComponent) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                if item.source.path != item.destination.path {
                    try checkCaptureOneSource(item.source, in: folder)
                    if try folder.contains(item.destination.lastPathComponent, distinctFrom: item.source.lastPathComponent) {
                        throw FileOperationError.duplicateDestination(item.destination)
                    }
                }
            }
            try captures.checkPlan(in: folder, kind: .rename, items: plan.items)
            try folder.checkPathIdentity()
        }
        try Task.checkCancellation()
        try persist(plan)
    }

    private func makePlan(
        groups: [[URL]], kind: FileJobKind, destinationFolders: [(FileJobRole, JobDirectory)], recipe: RenameRecipe?,
        reviewedFiles: [URL: PhotoFile] = [:], originalStems: [String]? = nil, startingGroup: Int = 0, jobID: UUID = UUID()
    ) throws -> FileJob {
        if kind == .rename { try checkCaptureOneProtectionAvailable() }
        var items: [FileJobItem] = []
        var sources = Set<URL>()
        var destinationNames = Set<DestinationName>()
        var openedRenameFolders: [URL: JobDirectory] = [:]

        for (index, files) in groups.enumerated() {
            let group = startingGroup + index
            for original in files {
                try Task.checkCancellation()
                let (source, version) = try readPlannedSource(original, seen: &sources, reviewed: reviewedFiles[original])
                let parent = source.deletingLastPathComponent()
                let name = try recipe?.filename(groupOffset: group, extension: source.captureFileExtension,
                                                original: originalStems?[index] ?? files[0].deletingPathExtension().lastPathComponent)
                    ?? source.lastPathComponent
                if recipe != nil { try Self.checkSidecarName(source, renamedTo: name) }
                let folders: [(FileJobRole, JobDirectory)]
                if kind == .rename {
                    if let folder = openedRenameFolders[parent] {
                        folders = [(.rename, folder)]
                    } else {
                        let folder = try JobDirectory(url: parent, writable: true)
                        try folder.checkCaptureOne()
                        if openedRenameFolders.count >= 64 { openedRenameFolders.removeAll(keepingCapacity: true) }
                        openedRenameFolders[parent] = folder
                        folders = [(.rename, folder)]
                    }
                } else {
                    folders = destinationFolders
                }

                for (role, folder) in folders {
                    let destination = folder.url.appendingPathComponent(name, isDirectory: false)
                    let folded = PhotoLibrary.identifierComponent(name, caseSensitive: false)
                    let unique = DestinationName(directory: folder.url, foldedLeaf: folded.precomposedStringWithCanonicalMapping)
                    guard destinationNames.insert(unique).inserted else {
                        throw FileOperationError.duplicateDestination(destination)
                    }
                    let unchanged = kind == .rename && source.path == destination.path
                    if kind == .rename && !unchanged { try checkCaptureOneSource(source, in: folder) }
                    if !unchanged, try folder.contains(name, distinctFrom: kind == .rename ? source.lastPathComponent : nil) {
                        throw FileOperationError.duplicateDestination(destination)
                    }
                    items.append(FileJobItem(
                        id: UUID(), group: group, source: source, destination: destination, role: role,
                        sourceVersion: version, folderIdentity: folder.identity, volumeUUID: folder.volumeUUID
                    ))
                }
            }
        }

        guard !items.isEmpty else { throw FileOperationError.noFiles }
        var captures = DestinationCaptureIndex(items: items)
        for directory in captures.directories {
            try Task.checkCancellation()
            let folder = destinationFolders.first { $0.1.url.path == directory }?.1
            let url = URL(filePath: directory, directoryHint: .isDirectory)
            let opened = try folder ?? openedRenameFolders[url] ?? JobDirectory(url: url, writable: true)
            try captures.checkPlan(in: opened, kind: kind, items: items)
        }
        return FileJob(id: jobID, kind: kind, createdAt: Date(), items: items)
    }

    private func readPlannedSource(
        _ original: URL, seen: inout Set<URL>, reviewed: PhotoFile? = nil
    ) throws -> (URL, FileVersion) {
        guard original.isFileURL, !original.lastPathComponent.isEmpty,
              !original.lastPathComponent.utf8.contains(0) else {
            throw FileOperationError.unavailable(original, "Choose a local file.")
        }
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        let source = parent.appendingPathComponent(original.lastPathComponent, isDirectory: false)
        guard seen.insert(source).inserted else { throw FileOperationError.duplicateSource(source) }
        return (source, try FileVersion.read(source, matching: reviewed))
    }

    private func preparePhotoCopy(
        _ groups: [PhotoCopyGroup], at destination: URL, in output: JobDirectory?,
        on root: JobDirectory, conflicts: PhotoCopyCollisionPolicy, templateDate: CopyTemplateDate, jobID: UUID
    ) throws -> (FileJob, [Int], [PhotoCopyNameConflict], [UUID: MetadataProjectionRecipe]) {
        let identity = output?.identity ?? root.identity
        var names = try PhotoCopyNameIndex(output: output, destination: destination, caseSensitive: root.caseSensitive)
        var seen = Set<URL>()
        var skipped: [Int] = []
        var nameConflicts: [PhotoCopyNameConflict] = []
        var items: [FileJobItem] = []
        var metadataWrites: [UUID: MetadataProjectionRecipe] = [:]
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            let reviewedInput: CopyCaptureInput?
            do {
                reviewedInput = try prepareCopyCapture(group, seen: &seen, templateDate: templateDate, reviewsMetadata: true)
            } catch FileOperationError.changedRenameSelection(let url) {
                throw FileOperationError.changedCopySelection(url)
            }
            guard let input = reviewedInput else { continue }
            var destinations = try Self.copyNames(
                for: input.members, stem: input.stem(for: group.outputStem, caseSensitive: output?.caseSensitive ?? root.caseSensitive)
            )
            let alternateStem = group.outputStem ?? input.imageStem
            let extensionBytes = input.members.map { $0.captureFileExtension.utf8.count }.max() ?? 0
            var metadata = input.metadata
            var sourceProofs: [Int: IngestSourceProof] = [:]

            func planItems(_ leaves: [String]) throws -> [FileJobItem] {
                metadata = try metadata?.plannedOutput()
                var planned: [FileJobItem] = []
                appendCopyFiles(input, names: leaves, group: index, role: .primary, at: destination,
                                identity: identity, volumeUUID: root.volumeUUID, metadata: metadata, items: &planned)
                return planned
            }

            func check(_ leaves: [String]) throws -> (items: [FileJobItem], conflict: FileOperationError?) {
                if let conflict = try names.conflict(leaves, allowsMatchingLeaves: true) { return ([], conflict) }
                var planned = try planItems(leaves)
                let conflict = try output.flatMap { try matchExistingCopyOutputs(&planned, in: $0, sourceProofs: &sourceProofs) }
                return (planned, conflict)
            }

            var (groupItems, conflict) = try check(destinations)
            if conflict != nil {
                var bestCount = 0
                // A previous Unique Names copy may have used a numbered stem. Search existing names
                // before allocating any free suffix, including one below a verified alternate.
                for number in names.existingSuffixNumbers(for: alternateStem, extensionBytes: extensionBytes) {
                    try Task.checkCancellation()
                    let alternate = try numberedCopyNames(for: input.members, stem: alternateStem,
                                                          extensionBytes: extensionBytes, number: number)
                    let candidate = try check(alternate)
                    guard candidate.conflict == nil else { continue }
                    let count = candidate.items.count { $0.reviewedCopyOutput != nil }
                    guard count > bestCount else { continue }
                    destinations = alternate
                    groupItems = candidate.items
                    conflict = nil
                    bestCount = count
                    if count == groupItems.count { break }
                }
                if case .unique = conflicts, conflict != nil {
                    destinations = try uniqueCopyNames(for: input.members, stem: alternateStem,
                                                       extensionBytes: extensionBytes, checking: names)
                    groupItems = try planItems(destinations)
                    conflict = nil
                }
            }
            if let conflict {
                switch conflicts {
                case .fail, .unique: throw conflict
                case .skip:
                    skipped.append(index)
                    continue
                case .review:
                    nameConflicts.append(PhotoCopyNameConflict(
                        group: index, proposedDestinations: destinations.map { destination.appendingPathComponent($0, isDirectory: false) },
                        reason: conflict
                    ))
                    continue
                }
            }
            names.reserve(destinations)
            for index in groupItems.indices where groupItems[index].reviewedCopyOutput == nil {
                try Task.checkCancellation()
                let id = groupItems[index].id
                metadataWrites[id] = try reviewCopyMetadata(for: &groupItems[index], input: input)
            }
            items.append(contentsOf: groupItems)
        }

        guard !items.isEmpty || !skipped.isEmpty || !nameConflicts.isEmpty else { throw FileOperationError.noFiles }
        return (FileJob(id: jobID, kind: .copy, createdAt: Date(), items: items), skipped, nameConflicts, metadataWrites)
    }

    private func reviewCopyMetadata(for item: inout FileJobItem, input: CopyCaptureInput) throws -> MetadataProjectionRecipe? {
        if item.copyMetadata != nil { return input.sidecarWrite }
        guard let imagePlan = item.copyImageMetadata else { return nil }
        if let saved = input.imageMetadata[item.source]?.savedWrite { return saved }
        guard let projection = imagePlan.projection else { return nil }
        if imagePlan.strictProjection != nil { return projection }

        let rendered = try item.renderTransformedCopy()
        guard let bytes = rendered.bytes else {
            item.copyImageMetadata = nil
            if let issue = rendered.issue { item.metadataIssue = issue }
            return nil
        }
        // Keep a successful projection tied to the reviewed output.
        item.copyImageMetadata?.strictProjection = PreparedStrictCopyProjection(byteCount: Int64(bytes.count),
                                                                                digest: PreparedCopyMetadata.digest(bytes))
        return projection
    }

    func matchExistingCopyOutputs(
        _ items: inout [FileJobItem], in folder: JobDirectory, sourceProofs: inout [Int: IngestSourceProof]
    ) throws -> FileOperationError? {
        var matchingSizes: [(index: Int, version: FileVersion)] = []
        for index in items.indices {
            try Task.checkCancellation()
            let item = items[index]
            let name = item.destination.lastPathComponent
            guard let state = try folder.state(name) else { continue }
            let byteCount = item.plannedCopyBytes
            let conflict = FileOperationError.duplicateDestination(item.destination)
            guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  item.copyImageMetadata != nil || state.st_size == byteCount else { return conflict }
            if FileIdentity(state) == item.sourceVersion.identity {
                var source = stat()
                guard lstat(item.source.path, &source) == 0 else { throw ioError(item.source) }
                if source.st_dev == folder.device { return conflict }
            }
            matchingSizes.append((index, try FileVersion(state: state, url: item.destination)))
        }

        // A smaller companion can rule out a numbered alternative before the RAW is read.
        for (index, version) in matchingSizes.sorted(by: { $0.version.byteCount < $1.version.byteCount }) {
            try Task.checkCancellation()
            let item = items[index]
            let name = item.destination.lastPathComponent
            let file = try ReadFile(folder: folder, name: name)
            guard file.version == version else { throw FileOperationError.changed(item.destination) }
            let proof = try sourceProofs[index] ?? item.ingestSourceProof()
            sourceProofs[index] = proof
            guard try file.consume() == proof.digest else { return .duplicateDestination(item.destination) }
            try proof.revalidate()
            guard try folder.version(name) == version else { throw FileOperationError.changed(item.destination) }
            items[index].reviewedCopyOutput = ReviewedCopyOutput(version: version, digest: proof.digest)
            if let issue = proof.metadataIssue { items[index].metadataIssue = issue }
        }
        return nil
    }

    private struct CopyTemplateDate {
        let timeZone: TimeZone
        let today: String
    }

    private func copyTemplateDate(on date: Date? = nil) -> CopyTemplateDate {
        let (instant, timeZone) = templateClock()
        return CopyTemplateDate(timeZone: timeZone, today: XMPDateCreatedSource.localDay(date ?? instant, in: timeZone))
    }

    private func prepareCopyCapture(
        _ group: PhotoCopyGroup, seen: inout Set<URL>, templateDate: CopyTemplateDate, reviewsMetadata: Bool = false
    ) throws -> CopyCaptureInput? {
        func reviewedFile(at url: URL) -> PhotoFile? {
            group.reviewedCapture?.files.first { $0.url.path == url.path }
        }
        if group.metadata == nil, !group.embedSavedJPEG, group.files.count == 1, let image = group.files.first,
           PhotoFile.Kind.from(extension: image.pathExtension)?.isImage == true {
            let source = try readPlannedSource(image, seen: &seen, reviewed: reviewedFile(at: image))
            return CopyCaptureInput(sources: [source], members: [source.0],
                                    imageStem: source.0.deletingPathExtension().lastPathComponent,
                                    metadata: nil, imageMetadata: [:], expectedNoSidecar: group.expectedNoSidecar)
        }
        if let metadata = group.metadata, let capture = group.reviewedCapture,
           try capture.requireReviewSidecar() != metadata.sidecar {
            throw FileOperationError.invalidRecipe
        }
        let policy = group.metadata.map { metadata in
            group.reviewedCapture.map { metadata.writePolicy.resolved(for: $0) } ?? metadata.writePolicy
        }
        let strictEmbedding = policy?.writesSidecar == false
        var originalFiles = group.files.filter {
            strictEmbedding || group.metadata == nil || PhotoFile.Kind.from(extension: $0.pathExtension) != .xmp
        }
        if strictEmbedding, let sidecar = group.metadata?.sidecar, !originalFiles.contains(sidecar),
           try FileVersion.readIfPresent(resolveCopyPath(sidecar)) != nil {
            originalFiles.append(sidecar)
        }
        guard !originalFiles.isEmpty else { return nil }
        let sources = try originalFiles.map { try readPlannedSource($0, seen: &seen, reviewed: reviewedFile(at: $0)) }
        let files = sources.map(\.0)
        guard let image = files.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else {
            throw FileOperationError.noFiles
        }
        var members = files
        var preparedMetadata: PreparedCopyMetadata?
        var sidecarWrite: MetadataProjectionRecipe?
        var deliveryMetadata: PreparedCopyMetadata?
        var imageMetadata: [URL: CopyImageMetadataPlan] = [:]
        var expectedNoSidecar = group.expectedNoSidecar
        let deliveryJPEG: (file: PhotoFile, path: URL, version: FileVersion, sidecar: URL)?
        if group.embedSavedJPEG {
            guard let capture = group.reviewedCapture, let sidecar = capture.reviewSidecar,
                  let raster = capture.raster, MetadataEmbeddingFormat(image: raster) == .jpeg,
                  let source = sources.first(where: { $0.0 == resolveCopyPath(raster.url) }) else {
                throw FileOperationError.invalidRecipe
            }
            deliveryJPEG = (raster, source.0, source.1, sidecar)
        } else {
            deliveryJPEG = nil
        }
        if let metadata = group.metadata, let policy {
            let readOrder = group.reviewedCapture.map { metadata.readOrder.resolved(for: $0) } ?? metadata.readOrder
            let metadataImage = resolveCopyPath(metadata.image)
            let sidecar = resolveCopyPath(metadata.sidecar)
            guard metadata.image.isFileURL, metadata.sidecar.isFileURL,
                  metadataImage.deletingLastPathComponent() == image.deletingLastPathComponent(),
                  PhotoFile.Kind.from(extension: metadataImage.pathExtension)?.isImage == true,
                  PhotoFile.Kind.from(extension: sidecar.pathExtension) == .xmp,
                  sidecar.deletingLastPathComponent() == image.deletingLastPathComponent(),
                  CopyDestinations.captureID(for: metadataImage) == CopyDestinations.captureID(for: image),
                  CopyDestinations.captureID(for: sidecar) == CopyDestinations.captureID(for: metadataImage) else {
                throw FileOperationError.invalidRecipe
            }
            let metadataVersion: FileVersion
            if let selected = sources.first(where: { $0.0 == metadataImage }) {
                metadataVersion = selected.1
            } else if let reviewed = reviewedFile(at: metadata.image), reviewed.kind == .raw {
                // The RAW can seed a JPEG-only copy. It is still a reviewed input and never an output.
                metadataVersion = try FileVersion.read(metadataImage, matching: reviewed)
            } else {
                throw FileOperationError.invalidRecipe
            }
            var patch = metadata.patch
            let companion: CopyMetadataCompanion?
            if let raster = group.reviewedCapture?.raster,
               raster.url != metadata.image {
                let path = resolveCopyPath(raster.url)
                guard path.deletingLastPathComponent() == metadataImage.deletingLastPathComponent(),
                      CopyDestinations.captureID(for: path) == CopyDestinations.captureID(for: metadataImage) else {
                    throw FileOperationError.invalidRecipe
                }
                companion = try CopyMetadataCompanion(image: path, version: FileVersion.read(path, matching: raster))
            } else {
                companion = nil
            }
            if patch.dateCreatedSource == .today {
                patch.dateCreatedSource = .fixedDay(templateDate.today)
            }
            let birth = metadataVersion.identity.created
            let fixedDateBirthClock: String?
            if case .fixedDay? = patch.dateCreatedSource, patch.captureTemplateContext?.clock == nil {
                fixedDateBirthClock = XMPDateCreatedSource.birthClock(
                    seconds: birth.seconds, nanoseconds: birth.nanoseconds, in: templateDate.timeZone
                )
            } else {
                fixedDateBirthClock = nil
            }
            let dateNeeds = patch.templateVariableDateNeeds
            let variableCaptureDayFallback: String?
            if dateNeeds.fallbackDay, patch.captureTemplateContext?.clock == nil {
                variableCaptureDayFallback = XMPDateCreatedSource.birthDay(
                    seconds: birth.seconds, nanoseconds: birth.nanoseconds, in: templateDate.timeZone
                )
            } else {
                variableCaptureDayFallback = nil
            }
            let variableCaptureShortDate: String?
            if dateNeeds.shortDate, patch.captureTemplateContext?.clock == nil {
                let captureDay = PhotoLibrary.captureDateCreatedText(for: metadataImage).map { String($0.prefix(10)) }
                variableCaptureShortDate = XMPDateCreatedSource.shortCaptureDay(captureDay ?? variableCaptureDayFallback) ?? ""
            } else {
                variableCaptureShortDate = nil
            }
            let sidecarVersion: FileVersion?
            if let reviewed = reviewedFile(at: metadata.sidecar) {
                sidecarVersion = try FileVersion.read(sidecar, matching: reviewed)
            } else if group.reviewedCapture != nil {
                try requireMissingCopySidecar(sidecar)
                sidecarVersion = nil
            } else {
                sidecarVersion = try FileVersion.readIfPresent(sidecar)
            }
            let projectionSources = sources.filter { source, _ in
                guard source != deliveryJPEG?.path else { return false }
                if let capture = group.reviewedCapture, let file = reviewedFile(at: source) {
                    return policy.requestsProjection(of: file, in: capture)
                }
                let ext = source.pathExtension
                guard let kind = PhotoFile.Kind.from(extension: ext) else { return false }
                return policy.requestsProjection(of: kind, extension: ext)
            }
            let candidate = PreparedCopyMetadata(
                image: metadataImage, imageVersion: metadataVersion, sidecar: sidecar,
                sidecarVersion: sidecarVersion, companion: companion, readOrder: readOrder, patch: patch,
                fixedDateBirthClock: fixedDateBirthClock, variableCaptureDayFallback: variableCaptureDayFallback,
                variableCaptureShortDate: variableCaptureShortDate,
                readsContainerMetadata: true, metadataReaderVersion: .current
            )
            func checkPriority(_ recipe: MetadataProjectionRecipe) throws -> URL? {
                var targets = Set(projectionSources.map { $0.0 })
                if let deliveryJPEG { targets.insert(deliveryJPEG.path) }
                let outputPrimary = files.contains(metadataImage) ? metadataImage : image
                return try XMPStore.validatePriority(
                    recipe, order: readOrder, primary: outputPrimary,
                    paired: companion.flatMap { files.contains($0.image) ? $0.image : nil },
                    targets: targets, writesSidecar: !strictEmbedding
                ) { try XMPStore.copySidecarData(at: sidecar) }
            }
            if strictEmbedding {
                do {
                    let plan = try candidate.planWithImageProjection()
                    if !plan.projection.isEmpty {
                        let firstImage = try checkPriority(plan.projection)
                        for (source, _) in projectionSources {
                            if let bytes = try XMPStore.renderMetadataProjection(plan.projection, in: source,
                                                                                verifiesAuthority: source == firstImage) {
                                let proof = PreparedStrictCopyProjection(byteCount: Int64(bytes.count),
                                                                         digest: PreparedCopyMetadata.digest(bytes))
                                imageMetadata[source] = CopyImageMetadataPlan(prepared: PreparedCopyImageMetadata(
                                    metadataSources: candidate.sources, projection: plan.projection, strictProjection: proof
                                ))
                            }
                        }
                        deliveryMetadata = plan.sidecar
                    }
                } catch let error as XMPStoreError {
                    throw FileOperationError.unavailable(image, error.localizedDescription)
                }
                if sidecarVersion == nil { expectedNoSidecar = sidecar }
            } else if projectionSources.isEmpty, !reviewsMetadata, readOrder.sources.first == .sidecar {
                // Existing sidecars always contribute a destination. Resolve absent candidates to know whether to add one.
                preparedMetadata = try candidate.sidecarVersion == nil ? candidate.plannedOutput() : candidate
            } else {
                let plan = try candidate.planWithImageProjection()
                if let firstImage = try checkPriority(plan.projection) {
                    _ = try XMPStore.renderMetadataProjection(plan.projection, in: firstImage, verifiesAuthority: true)
                }
                preparedMetadata = plan.sidecar
                if reviewsMetadata, plan.rewritesSidecar, !plan.projection.isEmpty { sidecarWrite = plan.projection }
                for (source, _) in projectionSources {
                    imageMetadata[source] = planCopyImageMetadata(plan.projection, for: source, metadataSources: candidate.sources)
                }
            }
            if !strictEmbedding {
                if preparedMetadata == nil { expectedNoSidecar = sidecar }
                else { members.append(sidecar) }
            }
        }
        if let deliveryJPEG {
            let sidecar = resolveCopyPath(deliveryJPEG.sidecar)
            let sidecarVersion: FileVersion?
            if let reviewed = reviewedFile(at: deliveryJPEG.sidecar) {
                sidecarVersion = try FileVersion.read(sidecar, matching: reviewed)
            } else {
                try requireMissingCopySidecar(sidecar)
                sidecarVersion = nil
                expectedNoSidecar = sidecar
            }
            let template = deliveryMetadata ?? preparedMetadata
            let inputs = template?.sources
                ?? CopyMetadataSources(image: deliveryJPEG.path, imageVersion: deliveryJPEG.version,
                                       sidecar: sidecar, sidecarVersion: sidecarVersion)
            do {
                let rendered = try PreparedCopyImageMetadata.planSavedJPEG(
                    in: deliveryJPEG.file, sources: inputs, template: template, readerVersion: .current
                )
                if let bytes = rendered.bytes {
                    let saved = PreparedSavedJPEGCopy(template: template, outputByteCount: Int64(bytes.count),
                                                     outputDigest: PreparedCopyMetadata.digest(bytes), readerVersion: .current)
                    imageMetadata[deliveryJPEG.path] = CopyImageMetadataPlan(
                        prepared: PreparedCopyImageMetadata(metadataSources: inputs, savedJPEG: saved), savedWrite: rendered.projection
                    )
                }
            } catch let error as XMPStoreError where !strictEmbedding && members.contains(sidecar) && error.usesJPEGSidecarFallback {
                imageMetadata[deliveryJPEG.path] = CopyImageMetadataPlan(
                    issue: CopyMetadataIssue(reason: error.localizedDescription, isSkipped: true)
                )
            }
        }
        var kinds = Set<PhotoFile.Kind>()
        let capture = CopyDestinations.captureID(for: image)
        let sourceFolder = image.deletingLastPathComponent()
        for member in members {
            guard let kind = PhotoFile.Kind.from(extension: member.pathExtension), kinds.insert(kind).inserted,
                  member.deletingLastPathComponent() == sourceFolder,
                  CopyDestinations.captureID(for: member) == capture else {
                throw FileOperationError.invalidRecipe
            }
        }
        return CopyCaptureInput(sources: sources, members: members, imageStem: image.deletingPathExtension().lastPathComponent,
                                metadata: preparedMetadata, imageMetadata: imageMetadata, expectedNoSidecar: expectedNoSidecar,
                                sidecarWrite: sidecarWrite)
    }

    private func planCopyImageMetadata(
        _ projection: MetadataProjectionRecipe, for source: URL, metadataSources: CopyMetadataSources
    ) -> CopyImageMetadataPlan? {
        guard !projection.isEmpty else { return nil }
        let ext = source.pathExtension
        guard let kind = PhotoFile.Kind.from(extension: ext), MetadataEmbeddingFormat(fileExtension: ext, kind: kind) != nil else {
            return CopyImageMetadataPlan(issue: CopyMetadataIssue(reason: "Embedded metadata is unavailable for this format.", isSkipped: true))
        }
        return CopyImageMetadataPlan(prepared: PreparedCopyImageMetadata(metadataSources: metadataSources, projection: projection))
    }

    private func appendCopyFiles(
        _ input: CopyCaptureInput, names: [String], group: Int, role: FileJobRole, at destination: URL,
        identity: FileIdentity, volumeUUID: String?, metadata: PreparedCopyMetadata?, items: inout [FileJobItem]
    ) {
        for ((source, version), leaf) in zip(input.sources, names) {
            let embedded = input.imageMetadata[source]
            items.append(FileJobItem(
                id: UUID(), group: group, source: source,
                destination: destination.appendingPathComponent(leaf, isDirectory: false), role: role,
                sourceVersion: version, folderIdentity: identity, volumeUUID: volumeUUID,
                copyImageMetadata: embedded?.prepared, metadataIssue: embedded?.issue,
                expectedNoSidecar: input.expectedNoSidecar
            ))
        }
        if let metadata, let sidecar = metadata.sidecar, let leaf = names.last {
            items.append(FileJobItem(
                id: UUID(), group: group, source: metadata.sidecarVersion == nil ? metadata.image : sidecar,
                destination: destination.appendingPathComponent(leaf, isDirectory: false), role: role,
                sourceVersion: metadata.sidecarVersion ?? metadata.imageVersion,
                folderIdentity: identity, volumeUUID: volumeUUID, copyMetadata: metadata
            ))
        }
    }

    /// A stem such as Proof.jpg would turn a RAW's common XMP into
    /// Proof.jpg.xmp, which belongs to a different photograph.
    static func checkSidecarName(_ source: URL, renamedTo name: String) throws {
        if source.pathExtension.lowercased() == "xmp",
           source.captureFileExtension != MediaFileKind.companionExtension(name as NSString) {
            throw FileOperationError.invalidRecipe
        }
    }

    private static func copyNames(for members: [URL], stem: String?) throws -> [String] {
        guard let stem else { return members.map(\.lastPathComponent) }
        guard validCopyLeaf(stem) else { throw FileOperationError.invalidRecipe }
        return try members.map { file in
            let leaf = stem + "." + file.captureFileExtension
            guard validCopyLeaf(leaf) else { throw FileOperationError.invalidRecipe }
            try checkSidecarName(file, renamedTo: leaf)
            return leaf
        }
    }

    private func uniqueCopyNames(
        for members: [URL], stem: String, extensionBytes: Int, checking names: PhotoCopyNameIndex
    ) throws -> [String] {
        var number = 2
        while true {
            try Task.checkCancellation()
            let candidate = try numberedCopyNames(for: members, stem: stem, extensionBytes: extensionBytes, number: number)
            if try names.isUnusedNumberedCopy(candidate) { return candidate }
            number += 1
        }
    }

    private func numberedCopyNames(for members: [URL], stem: String, extensionBytes: Int, number: Int) throws -> [String] {
        let digits = String(number)
        let prefix = numberedCopyPrefix(stem, extensionBytes: extensionBytes, digitCount: digits.utf8.count)
        return try Self.copyNames(for: members, stem: prefix + "_" + digits)
    }

    private func finderCopyNames(for destinations: [URL], checking names: PhotoCopyNameIndex) throws -> [String] {
        guard let anchor = destinations.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true })
                ?? destinations.first else {
            throw FileOperationError.invalidRecipe
        }
        let stem = MediaFileKind.captureStem(anchor.lastPathComponent as NSString)
        let extensionBytes = destinations.map { $0.captureFileExtension.utf8.count }.max() ?? 0
        var number = 1
        while true {
            try Task.checkCancellation()
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let prefix = copyStemPrefix(stem, extensionBytes: extensionBytes, suffixBytes: suffix.utf8.count)
            let leaves = destinations.map { file in
                prefix + suffix + (file.pathExtension.isEmpty ? "" : "." + file.captureFileExtension)
            }
            guard leaves.allSatisfy({ $0.utf8.count <= Int(NAME_MAX) }) else { throw FileOperationError.invalidRecipe }
            if try names.conflict(leaves) == nil { return leaves }
            number += 1
        }
    }

    private static func validCopyLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
            && !name.utf8.contains(0) && name.utf8.count <= Int(NAME_MAX)
    }

    private func resolveCopyPath(_ url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent, isDirectory: false)
    }
}

private struct DestinationName: Hashable {
    let directory: URL
    let foldedLeaf: String
}

private struct CopyCaptureInput {
    let sources: [(URL, FileVersion)]
    let members: [URL]
    let imageStem: String
    let metadata: PreparedCopyMetadata?
    let imageMetadata: [URL: CopyImageMetadataPlan]
    let expectedNoSidecar: URL?
    var sidecarWrite: MetadataProjectionRecipe? = nil

    func stem(for requested: String?, caseSensitive: Bool) -> String? {
        Self.stem(for: requested, members: members, imageStem: imageStem, caseSensitive: caseSensitive)
    }

    static func stem(for requested: String?, members: [URL], imageStem: String, caseSensitive: Bool) -> String? {
        if let requested { return requested }
        // Keep a pair together when output distinguishes source stem case aliases.
        if caseSensitive, members.contains(where: { PhotoFile.Kind.captureStem($0.lastPathComponent as NSString) != imageStem }) {
            return imageStem
        }
        return nil
    }
}

private struct CopyImageMetadataPlan {
    var prepared: PreparedCopyImageMetadata?
    var issue: CopyMetadataIssue?
    var savedWrite: MetadataProjectionRecipe?
}

enum CopyInputKey: Hashable {
    case original(URL)
    case templatedSidecar(Int)
}

struct IngestTargetTree: Sendable {
    struct Node: Sendable {
        let url: URL
        let identity: FileIdentity?
        let parent: Int?
    }

    private struct Child: Hashable, Sendable {
        let parent: Int
        let name: String
    }

    let role: FileJobRole
    let root: URL
    let rootIdentity: FileIdentity
    let volumeUUID: String?
    let caseSensitive: Bool
    private(set) var nodes: [Node]
    private var requestedChildren: [Child: Int] = [:]
    private var destinationChildren: [Child: Int] = [:]

    init(role: FileJobRole, root: JobDirectory) {
        self.role = role
        self.root = root.url
        rootIdentity = root.identity
        volumeUUID = root.volumeUUID
        caseSensitive = root.caseSensitive
        nodes = [Node(url: root.url, identity: root.identity, parent: nil)]
    }

    mutating func resolve(_ components: [String]) throws -> Node {
        var index = 0
        for name in components {
            let request = Child(parent: index, name: name)
            if let existing = requestedChildren[request] {
                index = existing
                continue
            }
            let parent = nodes[index]
            let folder = try openIfPlanned(parent)?.openSubfolderIfPresent(name)
            let url = folder?.url ?? parent.url.appendingPathComponent(name, isDirectory: true)
            let destination = Child(
                parent: index,
                name: PhotoLibrary.identifierComponent(url.lastPathComponent, caseSensitive: caseSensitive)
            )
            if let existing = destinationChildren[destination] {
                let planned = nodes[existing]
                guard let folder, planned.identity == folder.identity, planned.url.path == folder.url.path else {
                    throw FileOperationError.duplicateDestination(url)
                }
                // Different requested spellings may share an existing, verified APFS directory.
                requestedChildren[request] = existing
                index = existing
                continue
            }
            requestedChildren[request] = nodes.count
            destinationChildren[destination] = nodes.count
            nodes.append(Node(url: url, identity: folder?.identity, parent: index))
            index = nodes.count - 1
        }
        return nodes[index]
    }

    func openIfPlanned(_ node: Node) throws -> JobDirectory? {
        guard let identity = node.identity else { return nil }
        return try open(node.url, expected: identity)
    }

    func revalidate() throws {
        for node in nodes {
            try Task.checkCancellation()
            guard let parent = node.parent else {
                _ = try open(root, expected: rootIdentity)
                continue
            }
            guard let folder = try openIfPlanned(nodes[parent]) else { continue }
            let child = try folder.openSubfolderIfPresent(node.url.lastPathComponent)
            guard child?.identity == node.identity, child == nil || child?.url.path == node.url.path else {
                throw FileOperationError.changed(node.url)
            }
        }
    }

    fileprivate func materialize(in folders: inout [String: FileIdentity], created: inout [CreatedIngestFolder]) throws {
        for node in nodes {
            try Task.checkCancellation()
            guard let parent = node.parent else {
                folders[root.path] = try open(root, expected: rootIdentity).identity
                continue
            }
            let parentURL = nodes[parent].url
            guard let expected = folders[parentURL.path] else { throw FileOperationError.changed(parentURL) }
            let folder = try open(parentURL, expected: expected)
            let name = node.url.lastPathComponent
            if let identity = node.identity {
                guard let existing = try folder.openSubfolderIfPresent(name),
                      existing.identity == identity, existing.url.path == node.url.path else {
                    throw FileOperationError.changed(node.url)
                }
                folders[node.url.path] = existing.identity
            } else {
                let new = try folder.createSubfolder(name)
                folders[node.url.path] = new.identity
                created.append(CreatedIngestFolder(parent: parentURL, parentIdentity: expected, name: name, identity: new.identity))
            }
        }
    }

    func open(_ url: URL, expected: FileIdentity) throws -> JobDirectory {
        let folder = try JobDirectory(url: url, writable: true)
        guard folder.url.path == url.path, folder.identity == expected, folder.volumeUUID == volumeUUID else {
            throw FileOperationError.changed(url)
        }
        return folder
    }
}

private struct CreatedIngestFolder {
    let parent: URL
    let parentIdentity: FileIdentity
    let name: String
    let identity: FileIdentity

    func removeIfEmpty() {
        guard let folder = try? JobDirectory(url: parent, writable: true), folder.url.path == parent.path,
              folder.identity == parentIdentity else { return }
        folder.removeEmptySubfolder(name, identity: identity)
    }
}

private func numberedCopyPrefix(_ stem: String, extensionBytes: Int, digitCount: Int) -> String {
    copyStemPrefix(stem, extensionBytes: extensionBytes, suffixBytes: 1 + digitCount)
}

func copyStemPrefix(_ stem: String, extensionBytes: Int, suffixBytes: Int) -> String {
    let available = Int(NAME_MAX) - extensionBytes - 1 - suffixBytes
    var prefix = stem
    while prefix.utf8.count > available, !prefix.isEmpty { prefix.removeLast() }
    return prefix
}

extension JobDirectory {
    /// One directory listing for the entire command. Only numbering needs to
    /// reserve every stem, including names that aren't regular photo files.
    func photoNames(for stems: Set<String>? = nil) throws -> [String: [String]] {
        var names: [String: [String]] = [:]
        try forEachLeaf { leaf in
            try Task.checkCancellation()
            guard let stem = captureStem(leaf) else { return }
            if let stems {
                guard stems.contains(stem), try regularState(leaf) != nil else { return }
            }
            names[stem, default: []].append(leaf)
        }
        return names
    }
}

private struct PhotoCopyNameIndex {
    let output: JobDirectory?
    let destination: URL
    let caseSensitive: Bool
    private var existingCompanions: [String: [String]] = [:]
    private var existingNumbersByPrefix: [String: [Int]] = [:]
    private var reservedLeaves: Set<String>
    private var reservedCompanions: [String: [URL]] = [:]

    init(output: JobDirectory?, destination: URL, caseSensitive: Bool, reservedLeaves: Set<String> = []) throws {
        self.output = output
        self.destination = destination
        self.caseSensitive = output?.caseSensitive ?? caseSensitive
        self.reservedLeaves = reservedLeaves
        if let output {
            existingCompanions = try output.photoNames()
            for stem in existingCompanions.keys {
                try Task.checkCancellation()
                guard let separator = stem.lastIndex(of: "_") else { continue }
                let suffix = stem[stem.index(after: separator)...]
                guard let number = Int(suffix), number >= 2, String(number) == String(suffix) else { continue }
                existingNumbersByPrefix[String(stem[..<separator]), default: []].append(number)
            }
        }
    }

    func existingSuffixNumbers(for stem: String, extensionBytes: Int) -> [Int] {
        guard !existingNumbersByPrefix.isEmpty else { return [] }
        let maxDigits = String(Int.max).utf8.count
        if stem.utf8.count <= Int(NAME_MAX) - extensionBytes - 2 - maxDigits {
            let key = PhotoLibrary.identifierComponent(stem, caseSensitive: caseSensitive)
            return existingNumbersByPrefix[key, default: []].sorted()
        }
        var prefixes = Set<String>()
        var numbers = Set<Int>()
        for digitCount in 1...maxDigits {
            let prefix = numberedCopyPrefix(stem, extensionBytes: extensionBytes, digitCount: digitCount)
            let key = PhotoLibrary.identifierComponent(prefix, caseSensitive: caseSensitive)
            if prefixes.insert(key).inserted {
                numbers.formUnion(existingNumbersByPrefix[key, default: []])
            }
        }
        return numbers.sorted()
    }

    // Explicit names can share a stem across independent photos. When Slug
    // supplies a new number, reserve an unused stem for the entire group.
    func isUnusedNumberedCopy(_ leaves: [String]) throws -> Bool {
        if let first = leaves.first, let stem = stem(for: first),
           existingCompanions[stem] != nil || reservedCompanions[stem] != nil { return false }
        return try conflict(leaves) == nil
    }

    func conflict(_ leaves: [String], allowsMatchingLeaves: Bool = false) throws -> FileOperationError? {
        let matchingLeaves = allowsMatchingLeaves ? Set(leaves.map {
            PhotoLibrary.identifierComponent($0, caseSensitive: caseSensitive)
        }) : []
        var checkedStems = Set<String>()
        for leaf in leaves {
            let target = destination.appendingPathComponent(leaf)
            if reservedLeaves.contains(folded(leaf)) { return .duplicateDestination(target) }
            if !allowsMatchingLeaves, let output, try output.contains(leaf) { return .duplicateDestination(target) }
            guard let stem = stem(for: leaf), checkedStems.insert(stem).inserted else { continue }
            if let reserved = reservedCompanions[stem], let existing = reserved.first,
               !PlannedPhotoMember.keepsSeparate(leaves, from: reserved.map(\.lastPathComponent)) {
                return .companionDestinationConflict(destination: target, existing: existing)
            }
            if let output, let names = existingCompanions[stem] {
                let neighbors = try names.filter { name in
                    guard !matchingLeaves.contains(output.normalizedName(name)) else { return false }
                    return try output.regularState(name) != nil
                }
                if let conflict = PlannedPhotoMember.conflict(leaves, with: neighbors) {
                    return .companionDestinationConflict(destination: target, existing: output.url.appendingPathComponent(conflict))
                }
            }
        }
        return nil
    }

    mutating func reserve(_ leaves: [String]) {
        for leaf in leaves {
            reservedLeaves.insert(folded(leaf))
            if let stem = stem(for: leaf) { reservedCompanions[stem, default: []].append(destination.appendingPathComponent(leaf)) }
        }
    }

    func folded(_ leaf: String) -> String {
        PhotoLibrary.identifierComponent(leaf, caseSensitive: false).precomposedStringWithCanonicalMapping
    }

    func stem(for leaf: String) -> String? {
        JobDirectory.captureStem(leaf, caseSensitive: caseSensitive)
    }
}

/// Check proposed output names with the same ownership rules as the Contact Sheet.
struct PlannedPhotoMember: CaptureMember, Hashable {
    let name: String
    let kind: MediaFileKind
    let group: Int

    init?(_ name: String, group: Int) {
        guard let kind = MediaFileKind.from(extension: (name as NSString).pathExtension) else { return nil }
        self.name = name
        self.kind = kind
        self.group = group
    }

    static func conflict(_ leaves: [String], with neighbors: [String], removing: Bool = false) -> String? {
        guard let first = neighbors.first, !keepsSeparate(leaves, from: neighbors, removing: removing) else { return nil }
        return neighbors.first { MediaFileKind.from(extension: ($0 as NSString).pathExtension)?.isImage == false } ?? first
    }

    static func keepsSeparate(_ incoming: [String], from reserved: [String], removing: Bool = false) -> Bool {
        keepsSeparate(incoming.compactMap { Self($0, group: 0) },
                      from: reserved.compactMap { Self($0, group: -1) }, removing: removing)
    }

    /// An explicit sidecar-only selection may stay unassigned. Every companion
    /// carried with an image, and every existing owner, must survive publication.
    static func keepsSeparate(_ incoming: [Self], from existing: [Self], removing: Bool = false) -> Bool {
        let owners = Set(incoming.lazy.filter { $0.kind.isImage }.map(\.group))
        var required = Set(incoming.filter { !$0.kind.isImage && owners.contains($0.group) })
        if !removing {
            for photo in CaptureGroup.photos(in: existing) { required.formUnion(photo.companions) }
        }
        for photo in CaptureGroup.photos(in: incoming + existing) {
            guard !photo.ambiguous, let owner = photo.images.first?.group,
                  (photo.images + photo.companions).allSatisfy({ $0.group == owner }) else { return false }
            required.subtract(photo.companions)
        }
        return required.isEmpty
    }
}

struct DestinationCaptureIndex {
    private let byDirectory: [String: [Int]]
    private var byStem: [String: [String: [Int]]] = [:]
    private var checkedGroups: Set<Int> = []

    var directories: Dictionary<String, [Int]>.Keys { byDirectory.keys }

    init(items: [FileJobItem]) {
        byDirectory = Dictionary(grouping: items.indices) { items[$0].destination.deletingLastPathComponent().path }
    }

    private mutating func groups(
        at path: String, in folder: JobDirectory, items: [FileJobItem], checkingCancellation: Bool = false
    ) throws -> [String: [Int]] {
        if let groups = byStem[path] { return groups }
        var groups: [String: [Int]] = [:]
        for index in byDirectory[path, default: []] {
            if checkingCancellation { try Task.checkCancellation() }
            if let stem = folder.captureStem(items[index].destination.lastPathComponent) {
                groups[stem, default: []].append(index)
            }
        }
        byStem[path] = groups
        return groups
    }

    mutating func checkPlan(in folder: JobDirectory, kind: FileJobKind, items: [FileJobItem]) throws {
        let groups = try groups(at: folder.url.path, in: folder, items: items, checkingCancellation: true)
        var sources: [String: [Int: [URL]]] = [:]
        if kind == .rename {
            for index in byDirectory[folder.url.path, default: []] {
                try Task.checkCancellation()
                let item = items[index]
                guard item.source != item.destination, let stem = folder.captureStem(item.source.lastPathComponent) else { continue }
                sources[stem, default: [:]][item.group, default: []].append(item.source)
            }
        }
        guard !groups.isEmpty || !sources.isEmpty else { return }
        let existing = try folder.photoNames(for: Set(groups.keys).union(sources.keys))
        for (stem, photos) in sources {
            for files in photos.values {
                try Task.checkCancellation()
                guard let source = files.first else { continue }
                let leaves = files.map(\.lastPathComponent)
                let planned = Set(leaves.map(folder.normalizedName))
                let others = existing[stem, default: []].filter { !planned.contains(folder.normalizedName($0)) }
                if let conflict = PlannedPhotoMember.conflict(leaves, with: others, removing: true) {
                    throw FileOperationError.unplannedSourceCompanion(
                        source: source, existing: folder.url.appendingPathComponent(conflict)
                    )
                }
            }
        }
        for (stem, group) in groups {
            try Task.checkCancellation()
            try checkGroup(group, items: items)
            guard let first = group.first, let names = existing[stem],
                  kind != .rename || !isUnchanged(group, items: items) else { continue }
            let leaves = group.map { items[$0].destination.lastPathComponent }
            let rejoining = items[first].rejoining?.map { $0.url.lastPathComponent } ?? []
            let neighbors = try names.filter { leaf in
                if rejoining.contains(where: { folder.matches(leaf, $0) }) { return false }
                guard let index = group.first(where: { folder.matches(leaf, items[$0].destination.lastPathComponent) })
                    else { return true }
                let item = items[index]
                if kind == .rename, folder.matches(leaf, item.source.lastPathComponent) { return false }
                if kind == .copy, let reviewed = item.reviewedCopyOutput?.version ?? item.reviewedReplacement,
                   try folder.version(leaf) == reviewed { return false }
                throw FileOperationError.companionDestinationConflict(
                    destination: item.destination, existing: folder.url.appendingPathComponent(leaf)
                )
            }
            if let conflict = PlannedPhotoMember.conflict(leaves + rejoining, with: neighbors) {
                throw FileOperationError.companionDestinationConflict(
                    destination: items[first].destination, existing: folder.url.appendingPathComponent(conflict)
                )
            }
        }
    }

    mutating func check(_ index: Int, in folder: JobDirectory, job: FileJob) throws {
        let item = job.items[index]
        let leaf = item.destination.lastPathComponent
        guard let stem = folder.captureStem(leaf) else { return }
        let path = item.destination.deletingLastPathComponent().path
        guard let group = try groups(at: path, in: folder, items: job.items)[stem] else {
            throw FileOperationError.changed(folder.url)
        }
        try checkGroup(group, items: job.items)
        if job.kind == .rename, isUnchanged(group, items: job.items) { return }
        if let changed = item.rejoining?.first(where: { !$0.isCurrent() }) {
            throw FileOperationError.changed(changed.url)
        }
        for index in group {
            let member = job.items[index]
            if let reviewed = member.reviewedCopyOutput {
                try member.checkPhotoCopySourceVersion()
                guard try folder.version(member.destination.lastPathComponent) == reviewed.version else {
                    throw FileOperationError.changed(member.destination)
                }
            } else if let replaced = member.reviewedReplacement {
                guard let current = try folder.version(member.destination.lastPathComponent),
                      member.matchesPublishedCopy(current) || (member.status != .complete && current == replaced) else {
                    throw FileOperationError.changed(member.destination)
                }
            }
        }
        let planned = group.map { job.items[$0].destination.lastPathComponent }
            + (item.rejoining?.map { $0.url.lastPathComponent } ?? [])
        let conflict = try folder.conflictingCompanion(of: leaf, stem: stem, planned: planned) { candidate, state in
            if let sibling = item.rejoining?.first(where: { folder.matches(candidate, $0.url.lastPathComponent) }),
               PhotoFile(url: sibling.url, kind: sibling.kind, fileState: state) == sibling { return }
            if let owner = group.first(where: { folder.matches(candidate, job.items[$0].destination.lastPathComponent) }) {
                let expected = job.items[owner]
                let version = try FileVersion(state: state, url: expected.destination)
                if job.kind == .rename {
                    if version.matchesAfterRename(expected.sourceVersion) { return }
                } else if let reviewed = expected.reviewedCopyOutput {
                    if version == reviewed.version { return }
                } else if expected.matchesPublishedCopy(version) || (expected.status != .complete && version == expected.reviewedReplacement) {
                    return
                }
            }
            throw FileOperationError.companionDestinationConflict(
                destination: item.destination, existing: folder.url.appendingPathComponent(candidate)
            )
        }
        if let conflict {
            throw FileOperationError.companionDestinationConflict(
                destination: item.destination, existing: folder.url.appendingPathComponent(conflict)
            )
        }
    }

    private func isUnchanged(_ group: [Int], items: [FileJobItem]) -> Bool {
        group.allSatisfy { items[$0].source.path == items[$0].destination.path }
    }

    private mutating func checkGroup(_ group: [Int], items: [FileJobItem]) throws {
        guard let first = group.first, !checkedGroups.contains(first) else { return }
        if let changed = items[first].rejoining?.first(where: { !$0.isCurrent() }) {
            throw FileOperationError.changed(changed.url)
        }
        guard group.count > 1 else { return }
        var kinds: [Int: [PhotoFile.Kind: URL]] = [:]
        var members: [PlannedPhotoMember] = []
        for index in group {
            let item = items[index]
            guard let member = PlannedPhotoMember(item.destination.lastPathComponent, group: item.group) else {
                throw FileOperationError.companionDestinationConflict(destination: item.destination, existing: items[first].destination)
            }
            if let existing = kinds[item.group, default: [:]].updateValue(item.destination, forKey: member.kind) {
                throw FileOperationError.companionDestinationConflict(destination: item.destination, existing: existing)
            }
            members.append(member)
        }
        if kinds.count > 1, !PlannedPhotoMember.keepsSeparate(members, from: []),
           let conflict = group.first(where: { items[$0].group != items[first].group }) {
            throw FileOperationError.companionDestinationConflict(
                destination: items[conflict].destination, existing: items[first].destination
            )
        }
        checkedGroups.insert(first)
    }
}

struct CopyDestinationIndex {
    private struct Key: Hashable {
        let role: FileJobRole
        let group: Int
    }

    private struct Group {
        let role: FileJobRole
        let directory: URL
        var remaining = 0
        var images: [URL] = []
        var hasPrimaryImage: Bool { role == .primary && !images.isEmpty }
        var captureIDs: Set<String> = []
    }

    private let itemGroups: [Int]
    private var groups: [Group]
    private var waitingReferences: [String: Int] = [:]
    private var firstVerifiedPrimaryGroup: Int?
    private var primaryImageDirectories: [String: URL] = [:]
    private var verifiedPrimaryDirectories: Set<URL> = []
    struct Releases {
        var reservations: Set<String> = []
        var images: [URL] = []
        var directories: [URL] = []
    }

    private var released = Releases()
    private let isIngest: Bool
    private let primaryTotal: Int
    private let backupTotal: Int
    private var primaryCompleted = 0
    private var backupCompleted = 0

    /// Live progress and the stored job use the same group completion rules.
    /// Multiple companion groups can reserve the same case-folded destination.
    init(job: FileJob) {
        var groupIndexes: [Key: Int] = [:]
        var itemGroups: [Int] = []
        var groups: [Group] = []
        var primary = 0
        var backup = 0
        itemGroups.reserveCapacity(job.items.count)
        for item in job.items {
            let key = Key(role: item.role, group: item.group)
            let index = groupIndexes[key] ?? groups.count
            if index == groups.count {
                groupIndexes[key] = index
                groups.append(Group(role: item.role, directory: item.destination.deletingLastPathComponent()))
            }
            itemGroups.append(index)
            groups[index].remaining += 1
            let id = CopyDestinations.captureID(for: item.destination)
            if groups[index].captureIDs.insert(id).inserted { waitingReferences[id, default: 0] += 1 }
            if PhotoFile.Kind.from(extension: item.destination.pathExtension)?.isImage == true {
                groups[index].images.append(item.destination)
                if item.role == .primary { primaryImageDirectories[id] = groups[index].directory }
            }
            if item.role == .primary { primary += 1 }
            else if item.role == .backup { backup += 1 }
        }
        self.itemGroups = itemGroups
        isIngest = job.isIngest
        self.groups = groups
        primaryTotal = primary
        backupTotal = backup
        // Reconstruct a journal snapshot without emitting old progress.
        for index in job.items.indices where job.items[index].status == .complete {
            _ = complete(index)
        }
        released = Releases()
    }

    var verifiedPrimaryDirectory: URL? { firstVerifiedPrimaryGroup.map { groups[$0].directory } }
    var primary: TransferFileProgress { .init(completed: primaryCompleted, total: primaryTotal) }
    var backup: TransferFileProgress { .init(completed: backupCompleted, total: backupTotal) }

    var destinations: CopyDestinations {
        CopyDestinations(waitingCaptureIDs: Set(waitingReferences.keys),
                         waitingImages: Set(groups.lazy.filter { $0.remaining > 0 }.flatMap(\.images)),
                         verifiedPrimaryDirectory: verifiedPrimaryDirectory, primary: primary, backup: backup)
    }

    mutating func takeReleases() -> Releases {
        defer { released = Releases() }
        return released
    }

    func completesNewPrimaryDirectory(_ itemIndices: [Int]) -> Bool {
        var completedByGroup: [Int: Int] = [:]
        for index in itemIndices {
            let group = itemGroups[index]
            guard groups[group].hasPrimaryImage, !verifiedPrimaryDirectories.contains(groups[group].directory) else { continue }
            completedByGroup[group, default: 0] += 1
            if completedByGroup[group] == groups[group].remaining { return true }
        }
        return false
    }

    private mutating func recordVerifiedPrimaryDirectory(_ directory: URL) {
        if verifiedPrimaryDirectories.insert(directory).inserted { released.directories.append(directory) }
    }

    /// Requests immediate progress when the first primary capture or a new output folder verifies.
    mutating func complete(_ itemIndex: Int) -> Bool {
        let groupIndex = itemGroups[itemIndex]
        let role = groups[groupIndex].role
        if role == .primary { primaryCompleted += 1 }
        if role == .backup { backupCompleted += 1 }
        groups[groupIndex].remaining -= 1
        guard groups[groupIndex].remaining == 0 else { return false }

        released.images.append(contentsOf: groups[groupIndex].images)
        let directoryCount = released.directories.count
        if isIngest, groups[groupIndex].hasPrimaryImage {
            recordVerifiedPrimaryDirectory(groups[groupIndex].directory)
        }
        for captureID in groups[groupIndex].captureIDs {
            let references = waitingReferences[captureID, default: 0]
            if references == 1 {
                waitingReferences[captureID] = nil
                released.reservations.insert(captureID)
                if let folder = primaryImageDirectories[captureID] { recordVerifiedPrimaryDirectory(folder) }
            } else {
                waitingReferences[captureID] = references - 1
            }
        }
        groups[groupIndex].captureIDs = []
        let opensDirectory = released.directories.count > directoryCount
        guard role == .primary else { return opensDirectory }
        let previous = firstVerifiedPrimaryGroup
        firstVerifiedPrimaryGroup = min(previous ?? groupIndex, groupIndex)
        return previous == nil || opensDirectory
    }
}
