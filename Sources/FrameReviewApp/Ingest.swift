import AppKit
import Darwin
import Foundation
import FrameReviewCore

struct IngestSourceEntry: Identifiable, Sendable {
    let id: UUID
    let lease: FolderLease
    fileprivate var identity: IngestSourceIdentity?
    var captures: [PhotoCapture] = []
    var scanning = false
    var problem: String?

    init(lease: FolderLease, id: UUID = UUID()) {
        self.lease = lease
        self.id = id
    }

    var row: IngestSourceRow {
        let status = problem ?? (!scanning && captures.isEmpty ? "No photos found." : nil)
        return .init(id: id, url: lease.url, scanning: scanning, problem: status)
    }
}

private struct IngestSourceIdentity: Equatable, Sendable {
    let directory: IngestDirectorySnapshot
    private let volumeUUID: String?

    init?(_ source: URL) {
        guard let directory = IngestDirectorySnapshot(source) else { return nil }
        self.directory = directory
        volumeUUID = directory.volumeUUID
    }
}

struct IngestEjectVolume: Hashable, Sendable {
    let url: URL
    let uuid: String

    static func mounted(containing url: URL) -> Self? {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeUUIDStringKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsEjectable == true,
              values.volumeIsLocal == true, values.volumeIsRemovable == true || values.volumeIsInternal != true,
              let root = values.volume, let uuid = values.volumeUUIDString else { return nil }
        return Self(url: root, uuid: uuid)
    }
}

extension Workspace {
    var defaultIngestDestinationPath: String? {
        saved.defaultIngestDestination?.path ?? saved.defaultIngestDestinationPath
    }

    var manualIngestDefaults: IngestOptions {
        var options = saved.ingestOptions ?? IngestOptions()
        if let defaultIngestDestinationPath {
            if options.primaryPath != defaultIngestDestinationPath { options.backupPath = nil }
            options.primaryPath = defaultIngestDestinationPath
        }
        return options
    }

    func setDefaultIngestDestination(from draft: TransferDraft) {
        guard dialog === draft, draft.purpose == .ingest, let primary = draft.primary else { return }
        rememberDefaultIngestDestinationAccess(from: primary, reportingTo: draft)
    }

    func refreshDefaultIngestDestination(from lease: FolderLease) {
        guard defaultIngestDestinationPath == lease.url.path else { return }
        rememberDefaultIngestDestinationAccess(from: lease, reportingTo: dialog)
    }

    private func rememberDefaultIngestDestinationAccess(from lease: FolderLease, reportingTo draft: TransferDraft?) {
        guard PhotoLibrary.isLocalAPFS(lease.url) else {
            draft?.error = FileOperationError.requiresAPFS(lease.url).localizedDescription
            return
        }
        do {
            storeDefaultIngestDestination(path: lease.url.path, bookmark: try lease.bookmarkData())
        } catch {
            draft?.error = "Couldn’t remember access to “\(lease.url.lastPathComponent)”. Reconnect the folder and try again."
        }
    }

    private func storeDefaultIngestDestination(path: String, bookmark: Data) {
        saved.defaultIngestDestination = FolderReference(path: path, bookmark: bookmark)
        saved.defaultIngestDestinationPath = nil
        saveWorkspace()
    }

    func clearDefaultIngestDestination() {
        saved.defaultIngestDestination = nil
        saved.defaultIngestDestinationPath = nil
        saveWorkspace()
    }

    func refreshIngestMountedVolumes(_ draft: TransferDraft) {
        Task { [weak self, weak draft] in
            let volumes = await Task.detached(priority: .utility) {
                let keys: [URLResourceKey] = [
                    .volumeNameKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRemovableKey
                ]
                let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? []
                return mounted.compactMap { url -> IngestMountedVolume? in
                    guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == true,
                          values.volumeIsRemovable == true || values.volumeIsInternal == false
                            || (values.volumeIsInternal == nil && values.volumeIsEjectable == true) else { return nil }
                    return IngestMountedVolume(url: url, name: values.volumeName ?? url.lastPathComponent)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }.value
            guard let self, let draft, dialog === draft else { return }
            draft.ingestMountedVolumes = volumes
        }
    }

    func chooseIngestFolders(_ draft: TransferDraft, startingAt volume: URL? = nil) {
        guard draft.purpose == .ingest, canEditTransferDraft(draft) else { return }
        if let volume, let lease = try? access.authorization(for: volume),
           lease.url.resolvingSymlinksInPath().path == volume.resolvingSymlinksInPath().path {
            addIngestFolders([lease], to: draft)
            return
        }
        pickFolders("Add Folder", prompt: "Add", startingAt: volume, multiple: true,
                    transferDraft: draft) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft) else { return }
            addIngestFolders(urls.map { access.authorize($0) }, to: draft)
        }
    }

    func addIngestFolders(_ leases: [FolderLease], to draft: TransferDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing else { return }
        var overlapping: [String] = []
        for lease in leases {
            if ingestSourceOverlaps(lease, in: draft) {
                overlapping.append(lease.url.lastPathComponent)
                continue
            }
            let source = IngestSourceEntry(lease: lease)
            if let choice = draft.ingestFolderChoices.firstIndex(where: { $0.url.path == lease.url.path }) {
                draft.ingestFolderChoices[choice] = lease
                let following = Set(draft.ingestFolderChoices.dropFirst(choice + 1).map(\.url.path))
                let position = draft.ingestSources.firstIndex { following.contains($0.lease.url.path) }
                draft.ingestSources.insert(source, at: position ?? draft.ingestSources.endIndex)
            } else {
                draft.ingestFolderChoices.append(lease)
                draft.ingestSources.append(source)
            }
            rescanIngestSource(source.id, in: draft)
        }
        if !overlapping.isEmpty {
            draft.error = "These sources overlap one already added. " + overlapping.joined(separator: ", ")
        }
    }

    func rescanIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing,
              let slot = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        let lease = draft.ingestSources[slot].lease
        draft.invalidatePlan()
        draft.ingestSources[slot].captures = []
        draft.ingestSources[slot].scanning = true
        draft.ingestSources[slot].problem = nil
        draft.ingestScans[id]?.cancel()
        draft.ingestScans[id] = Task { [weak draft] in
            let scanned: Result<IngestSourceEntry, any Error>
            do {
                scanned = .success(try await Self.scanIngestSource(lease, id: id))
            } catch {
                scanned = .failure(error)
            }
            guard !Task.isCancelled, let draft,
                  let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
            switch scanned {
            case let .success(source):
                draft.ingestSources[index] = source
            case let .failure(error):
                draft.ingestSources[index].problem = error.localizedDescription
            }
            draft.ingestSources[index].scanning = false
            draft.ingestScans.removeValue(forKey: id)
        }
    }

    nonisolated static func scanIngestSource(_ lease: FolderLease, id: UUID = UUID()) async throws -> IngestSourceEntry {
        let root = lease.url
        guard let identity = await Task.detached(priority: .utility, operation: {
            IngestSourceIdentity(root)
        }).value else { throw IngestInputError.unavailableSource }
        try Task.checkCancellation()
        var source = IngestSourceEntry(lease: lease, id: id)
        source.identity = identity
        for try await result in PhotoLibrary.scan(root, recursive: true) where result.isComplete {
            source.captures = result.captures
        }
        guard await Task.detached(priority: .utility, operation: {
            IngestSourceIdentity(root) == identity
        }).value else { throw IngestInputError.changedSource(id) }
        try Task.checkCancellation()
        return source
    }

    func ingestVolumeDidUnmount(at volume: URL, in draft: TransferDraft) {
        guard dialog === draft, volume.isFileURL else { return }
        let path = volume.standardizedFileURL.pathComponents
        let resolved = IngestDirectorySnapshot(volume)?.url.pathComponents ?? path
        let affected = draft.ingestSources.indices.filter { index in
            let source = draft.ingestSources[index]
            return source.lease.url.pathComponents.starts(with: path)
                || (source.identity?.directory.url.pathComponents.starts(with: resolved) ?? false)
        }
        invalidateIngestSources(affected, in: draft, problem: "Source disconnected. Read it again.")
    }

    private func invalidateIngestSources(_ indices: [Int], in draft: TransferDraft, problem: String) {
        guard !indices.isEmpty else { return }
        draft.invalidatePlan()
        for index in indices {
            draft.ingestScans.removeValue(forKey: draft.ingestSources[index].id)?.cancel()
            draft.ingestSources[index].captures = []
            draft.ingestSources[index].scanning = false
            draft.ingestSources[index].problem = problem
        }
    }

    private func invalidateChangedIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
        invalidateIngestSources([index], in: draft, problem: IngestInputError.changedSource(id).localizedDescription)
    }

    func removeIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard canEditTransferDraft(draft) else { return }
        draft.ingestScans.removeValue(forKey: id)?.cancel()
        draft.ingestSources.removeAll { $0.id == id }
        draft.invalidatePlan()
    }

    func selectIngestFolder(_ url: URL, in draft: TransferDraft) {
        guard canEditTransferDraft(draft),
              let lease = draft.ingestFolderChoices.first(where: { $0.url.path == url.path }) else { return }
        addIngestFolders([lease], to: draft)
    }

    func setIngestOptions(_ options: IngestOptions, in draft: TransferDraft) {
        draft.ingestOptions = options
        draft.invalidatePlan()
    }

    func restoreIngestDestinations(in draft: TransferDraft) {
        func authorized(_ path: String?) -> FolderLease? {
            path.flatMap { try? access.restoredDestination(at: $0) }
        }
        if let path = defaultIngestDestinationPath, draft.ingestOptions.primaryPath == path {
            if let pinned = saved.defaultIngestDestination {
                let restored = try? access.restoredPinnedDestination(pinned)
                draft.primary = restored?.lease
                if let renewal = restored?.renewal {
                    storeDefaultIngestDestination(path: path, bookmark: renewal)
                }
            } else {
                // A workspace saved before the pin had its own bookmark can still use the old grant.
                draft.primary = authorized(path)
                if let lease = draft.primary, let bookmark = try? lease.bookmarkData() {
                    storeDefaultIngestDestination(path: path, bookmark: bookmark)
                }
            }
        } else {
            draft.primary = authorized(draft.ingestOptions.primaryPath)
        }
        draft.backup = authorized(draft.ingestOptions.backupPath)
    }

    func loadIngestPreset(_ preset: IngestPreset, in draft: TransferDraft) {
        setIngestOptions(preset.options, in: draft)
        restoreIngestDestinations(in: draft)
    }

    func removeIngestDestination(backup: Bool, from draft: TransferDraft) {
        guard draft.purpose == .ingest, canEditTransferDraft(draft),
              draft.backup != nil || draft.ingestOptions.backupPath != nil else { return }
        if !backup {
            draft.primary = draft.backup
            draft.ingestOptions.primaryPath = draft.backup?.url.path ?? draft.ingestOptions.backupPath
        }
        draft.backup = nil
        draft.ingestOptions.backupPath = nil
        draft.invalidatePlan()
    }

    func saveIngestPreset(_ name: String, from draft: TransferDraft) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if draft.ingestOptions.metadata == .job, let invalid = draft.ingestOptions.jobTemplate.validationError {
            draft.error = invalid.localizedDescription
            return
        }
        var presets = saved.ingestPresets ?? []
        if let index = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            presets[index].name = name
            presets[index].options = draft.ingestOptions
        } else {
            presets.append(IngestPreset(name: name, options: draft.ingestOptions))
        }
        saved.ingestPresets = presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        saveWorkspace()
    }

    func deleteIngestPreset(_ preset: IngestPreset) {
        saved.ingestPresets?.removeAll { $0.id == preset.id }
        saveWorkspace()
    }

    func previewIngest(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard let primary = draft.primary, dialog === draft else { return nil }
        let backup = draft.backup
        let sources = draft.ingestSources
        let options = draft.ingestOptions
        let writePolicy = preferences.metadataWriteMode
        let metadata: (name: String?, patch: XMPPatch?)
        do {
            metadata = try ingestCaptionTemplate(for: options, allowsInactiveSavedTemplate: true)
        } catch {
            draft.error = error.localizedDescription
            return nil
        }
        let date = Date()
        return draft.preparePreview { request in
            defer { withExtendedLifetime([primary, backup].compactMap { $0 } + sources.map(\.lease)) {} }
            do {
                let preview = try await self.planIngest(
                    sources: sources, options: options, patch: metadata.patch, date: date, writePolicy: writePolicy,
                    primary: primary, backup: backup, operations: operations
                )
                guard draft.isCurrentPreview(request), self.dialog === draft, draft.ingestOptions == options,
                      draft.primary === primary, draft.backup === backup else { return }
                draft.ingestPreview = preview
                draft.previewCaptionTemplateName = metadata.name
                draft.previewCaptionTemplateHasChanges = metadata.patch != nil
            } catch IngestInputError.changedSource(let id) {
                guard draft.isCurrentPreview(request), self.dialog === draft else { return }
                self.invalidateChangedIngestSource(id, in: draft)
            }
        }
    }

    func ingestCaptionTemplate(
        for options: IngestOptions, allowsInactiveSavedTemplate: Bool = false
    ) throws -> (name: String?, patch: XMPPatch?) {
        let template: CaptionTemplate
        let name: String?
        switch options.metadata {
        case .none:
            return (nil, nil)
        case .saved:
            template = try saved.resolveCaptionTemplate(id: options.captionTemplateID)
            name = saved.captionTemplateName(id: options.captionTemplateID)
        case .job:
            template = options.jobTemplate
            name = nil
        }
        if let invalid = template.validationError { throw invalid }
        let patch = template.xmpPatch
        if patch == XMPPatch() {
            guard allowsInactiveSavedTemplate, options.metadata == .saved else { throw IngestInputError.emptyTemplate }
            return (name, nil)
        }
        return (name, patch)
    }

    func planIngest(
        sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date, writePolicy: MetadataWritePolicy = .default,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations
    ) async throws -> IngestPreview {
        let worker = Task.detached(priority: .utility) {
            try Self.checkIngestSources(sources)
            return try Self.makeIngestGroups(sources, options: options, patch: patch, date: date, writePolicy: writePolicy)
        }
        let groups = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        let preview = try await operations.previewIngest(
            groups: groups, primary: primary.url, backup: backup?.url, incremental: options.incremental
        )
        try await recheckIngestSources(sources)
        return preview
    }

    private func recheckIngestSources(_ sources: [IngestSourceEntry]) async throws {
        try await Task.detached(priority: .utility) { try Self.checkIngestSources(sources) }.value
        try Task.checkCancellation()
    }

    func confirmPreparedIngest(
        _ preview: IngestPreview, sources: [IngestSourceEntry], finish: IngestFinishAction?,
        operations: FileOperations, autoIngestRuleID: UUID? = nil, validate: @MainActor () throws -> Void
    ) async throws -> FileJob {
        try await recheckIngestSources(sources)
        try validate()
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            throw HandoffAdmissionError(reason: block)
        }
        return try await operations.confirmIngest(preview, after: finish, autoIngestRuleID: autoIngestRuleID)
    }

    nonisolated private static func checkIngestSources(_ sources: [IngestSourceEntry]) throws {
        for source in sources {
            try Task.checkCancellation()
            if let identity = source.identity, IngestSourceIdentity(source.lease.url) != identity {
                throw IngestInputError.changedSource(source.id)
            }
        }
    }

    func commitIngest(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let preview = draft.ingestPreview, !preview.items.isEmpty,
              let primary = draft.primary else { return nil }
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            draft.error = block
            return nil
        }
        let options = draft.ingestOptions
        let sources = draft.ingestSources
        let backup = draft.backup
        draft.committing = true
        draft.error = nil
        let task = Task {
            defer {
                draft.committing = false
                transferCommitTask = nil
            }
            do {
                let job = try await confirmPreparedIngest(preview, sources: sources, finish: options.finishAction,
                                                         operations: operations) {
                    guard self.dialog === draft, draft.ingestPreview != nil else { throw CancellationError() }
                }
                guard let primaryItem = job.items.first(where: { $0.role == .primary }) else {
                    throw FileOperationError.noFiles
                }
                let folder = primaryItem.destination.deletingLastPathComponent()
                try launchConfirmedIngest(job, sources: sources.map(\.lease), primary: primary, backup: backup,
                                          ejectWhenComplete: options.ejectWhenComplete, manualFolder: folder)
                var next = options
                next.primaryPath = primary.url.path
                next.backupPath = backup?.url.path
                if next.usesJobSequence, next.jobSequence < Int.max {
                    next.jobSequence += 1
                }
                saved.ingestOptions = next
                saveWorkspace()
                finishTransferDraft(draft)
                openIngestFolder(folder, inBackground: false, root: primary)
            } catch is CancellationError {
                return
            } catch IngestInputError.changedSource(let id) {
                invalidateChangedIngestSource(id, in: draft)
            } catch {
                draft.error = error.localizedDescription
            }
        }
        transferCommitTask = task
        return task
    }
}

extension IngestOptions {
    var finishAction: IngestFinishAction? {
        switch (completion, openInBackground) {
        case (.firstVerified, false): .openFirst
        case (.firstVerified, true): .openFirstInBackground
        case (.finished, false): .openAtCompletion
        case (.finished, true): .openAtCompletionInBackground
        case (.closed, _): nil
        }
    }
}

extension Workspace {
    func openVerifiedIngestFolder(
        _ action: IngestFinishAction?, folder: URL, atCompletion: Bool, root: FolderLease?
    ) {
        let background: Bool
        switch (action, atCompletion) {
        case (.openFirst, false), (.openAtCompletion, true): background = false
        case (.openFirstInBackground, false), (.openAtCompletionInBackground, true): background = true
        default: return
        }
        openIngestFolder(folder, inBackground: background, root: root)
    }

    func openIngestFolder(_ folder: URL, inBackground background: Bool, root: FolderLease?) {
        if let existing = tabs.first(where: { $0.lease.url.resolvingSymlinksInPath().path == folder.path }) {
            if !background {
                activate(existing)
                showGrid()
            }
            return
        }
        let parent = root ?? (try? access.authorization(for: folder))
        let lease = FolderLease.reusing(parent, for: folder)
        access.remember(lease, asRecent: true)
        addTab(lease, activateTab: !background)
        if !background { showGrid() }
    }

    func ejectCompletedIngestVolumes(_ volumes: Set<IngestEjectVolume>) {
        guard !volumes.isEmpty else { return }
        Task {
            let failures = await Task.detached(priority: .utility) {
                volumes.compactMap { volume -> String? in
                    guard IngestEjectVolume.mounted(containing: volume.url) == volume else { return nil }
                    do {
                        try NSWorkspace.shared.unmountAndEjectDevice(at: volume.url)
                        return nil
                    } catch {
                        return "\(volume.url.lastPathComponent). \(error.localizedDescription)"
                    }
                }
            }.value
            if !failures.isEmpty { notice = "Files were verified. Some source volumes could not be ejected.\n\n" + failures.joined(separator: "\n") }
        }
    }

    private func ingestSourceOverlaps(_ lease: FolderLease, in draft: TransferDraft) -> Bool {
        let path = lease.url.resolvingSymlinksInPath().pathComponents
        return draft.ingestSources.contains {
            let existing = $0.lease.url.resolvingSymlinksInPath().pathComponents
            return path.starts(with: existing) || existing.starts(with: path)
        }
    }

    nonisolated private static func makeIngestGroups(
        _ sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date, writePolicy: MetadataWritePolicy
    ) throws -> [IngestGroup] {
        let timeZone = TimeZone.current
        let needsCaptureDate = options.usesCaptureDate
        let jobDirectory = options.jobFolderUsesCaptureDate ? nil : try options.jobFolderComponents(on: date, timeZone: timeZone)
        var sourceNames = Set<String>()
        var groups: [IngestGroup] = []
        for source in sources {
            let root = source.lease.url.resolvingSymlinksInPath()
            var sourceFolder: String?
            if options.separateSources || options.layout == .sourceFolder {
                let name = root.lastPathComponent.isEmpty || root.lastPathComponent == "/" ? "Source" : root.lastPathComponent
                var candidate = name
                var suffix = 2
                while !sourceNames.insert(candidate.lowercased().precomposedStringWithCanonicalMapping).inserted {
                    candidate = "\(name)_\(suffix)"
                    suffix += 1
                }
                sourceFolder = candidate
            }
            for capture in source.captures {
                try Task.checkCancellation()
                let selected = options.fileFilter.files(in: capture)
                let images = selected.filter { $0.kind.isImage }
                guard !images.isEmpty else { continue }
                if options.lockFilter != .all {
                    let locked = try images.contains { try ingestImageIsLocked($0.url) }
                    guard options.lockFilter.includes(locked) else { continue }
                }
                guard !capture.hasAmbiguousCompanions else { throw IngestInputError.ambiguous(capture.filename) }
                let captureDay = needsCaptureDate ? ingestCaptureDay(capture, ingestDate: date, timeZone: timeZone) : nil
                let jobFolder = try jobDirectory ?? options.jobFolderComponents(on: date, timeZone: timeZone, captureDay: captureDay)
                var destination = jobFolder
                if let sourceFolder { destination.append(sourceFolder) }
                if options.layout == .preserveHierarchy {
                    let capturePath = capture.directory.resolvingSymlinksInPath().pathComponents
                    guard capturePath.starts(with: root.pathComponents) else { throw IngestInputError.outsideSource(capture.filename) }
                    destination += capturePath.dropFirst(root.pathComponents.count)
                }
                var files = selected.filter { patch == nil || $0.kind != .xmp }.map(\.url)
                if patch == nil, !files.contains(capture.sidecar), FileManager.default.fileExists(atPath: capture.sidecar.path) {
                    files.append(capture.sidecar)
                }
                groups.append(IngestGroup(
                    files: files, relativeDirectory: destination,
                    outputStem: try options.outputStem(original: capture.storageStem, on: date, offset: groups.count,
                                                       timeZone: timeZone, captureDay: captureDay, jobFolder: jobFolder),
                    metadata: patch.map {
                        PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: $0, writePolicy: writePolicy)
                    },
                    expectedNoSidecar: patch == nil && !files.contains(capture.sidecar) ? capture.sidecar : nil,
                    sourceRoot: root, reviewedCapture: patch == nil ? nil : capture
                ))
            }
        }
        guard !groups.isEmpty else { throw IngestInputError.noMatchingFiles }
        return groups
    }

    nonisolated private static func ingestCaptureDay(_ capture: PhotoCapture, ingestDate: Date, timeZone: TimeZone) -> String {
        let primary = capture.primary
        if let clock = PhotoLibrary.originalCaptureText(for: primary.url) { return String(clock.prefix(10)) }
        if let paired = capture.raster, paired.url != primary.url,
           let clock = PhotoLibrary.originalCaptureText(for: paired.url) { return String(clock.prefix(10)) }
        let created = try? primary.url.resourceValues(forKeys: [.creationDateKey]).creationDate
        return IngestOptions.day(created ?? primary.modified ?? ingestDate, in: timeZone)
    }

    nonisolated private static func ingestImageIsLocked(_ url: URL) throws -> Bool {
        var state = stat()
        guard lstat(url.path, &state) == 0 else { throw FileOperationError.changed(url) }
        return state.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 || state.st_mode & mode_t(S_IWUSR) == 0
    }
}

private enum IngestInputError: LocalizedError {
    case ambiguous(String)
    case outsideSource(String)
    case unavailableSource
    case changedSource(UUID)
    case emptyTemplate
    case noMatchingFiles

    var errorDescription: String? {
        switch self {
        case .ambiguous(let filename): "\(filename) has overlapping companion names. Resolve them before ingesting."
        case .outsideSource(let filename): "\(filename) is outside its reviewed source."
        case .unavailableSource: "Source unavailable. Read it again."
        case .changedSource: "Source changed. Read it again."
        case .emptyTemplate: "Enter metadata or choose Keep existing metadata."
        case .noMatchingFiles: "No photos match the current file and lock filters."
        }
    }
}
