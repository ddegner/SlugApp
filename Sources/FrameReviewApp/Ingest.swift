import AppKit
import Darwin
import Foundation
import FrameReviewCore

struct IngestSourceEntry: Identifiable {
    let id = UUID()
    let lease: FolderLease
    let isSelection: Bool
    var captures: [PhotoCapture] = []
    var scanning = false
    var problem: String?

    var row: IngestSourceRow {
        let count = captures.count
        let detail = problem ?? (scanning ? "Reading source…" : "\(count) \(count == 1 ? "capture" : "captures")")
        return IngestSourceRow(
            id: id, name: isSelection ? "Selected in \(lease.url.lastPathComponent)" : lease.url.lastPathComponent,
            detail: detail, canRescan: !isSelection && !scanning
        )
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
        pickFolders("Choose card or source folders", prompt: "Add Sources", startingAt: volume, multiple: true,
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
            let source = IngestSourceEntry(lease: lease, isSelection: false)
            draft.ingestSources.append(source)
            rescanIngestSource(source.id, in: draft)
        }
        if !overlapping.isEmpty {
            draft.error = "These sources overlap one already added. " + overlapping.joined(separator: ", ")
        }
    }

    func addIngestSelection(to draft: TransferDraft) {
        guard dialog === draft, canHandoff, let tab = activeTab else { return }
        guard !ingestSourceOverlaps(tab.lease, in: draft) else {
            draft.error = "The selected photos are in a folder already added to this ingest."
            return
        }
        let captures = currentSelection
        guard !captures.isEmpty else { return }
        draft.invalidatePlan()
        draft.ingestSources.append(IngestSourceEntry(lease: tab.lease, isSelection: true, captures: captures))
    }

    func rescanIngestSource(_ id: UUID, in draft: TransferDraft) {
        guard dialog === draft, !draft.preparing, !draft.committing,
              let slot = draft.ingestSources.firstIndex(where: { $0.id == id }),
              !draft.ingestSources[slot].isSelection else { return }
        let lease = draft.ingestSources[slot].lease
        draft.invalidatePlan()
        draft.ingestSources[slot].scanning = true
        draft.ingestSources[slot].problem = nil
        draft.ingestScans[id]?.cancel()
        draft.ingestScans[id] = Task { [weak draft] in
            do {
                for try await result in PhotoLibrary.scan(lease.url, recursive: true) where result.isComplete {
                    guard !Task.isCancelled, let draft,
                          let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
                    draft.ingestSources[index].captures = result.captures
                }
            } catch {
                guard !Task.isCancelled, let draft,
                      let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
                draft.ingestSources[index].problem = error.localizedDescription
            }
            guard !Task.isCancelled, let draft,
                  let index = draft.ingestSources.firstIndex(where: { $0.id == id }) else { return }
            draft.ingestSources[index].scanning = false
            draft.ingestScans.removeValue(forKey: id)
        }
    }

    func removeIngestSource(_ id: UUID, in draft: TransferDraft) {
        draft.ingestScans.removeValue(forKey: id)?.cancel()
        draft.ingestSources.removeAll { $0.id == id }
        draft.invalidatePlan()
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

    func removeIngestBackup(from draft: TransferDraft) {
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
            let preview = try await self.planIngest(
                sources: sources, options: options, patch: metadata.patch, date: date,
                primary: primary, backup: backup, operations: operations
            )
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.ingestOptions == options,
                  draft.primary === primary, draft.backup === backup else { return }
            draft.ingestPreview = preview
            draft.previewCaptionTemplateName = metadata.name
            draft.previewCaptionTemplateHasChanges = metadata.patch != nil
        }
    }

    func ingestCaptionTemplate(
        for options: IngestOptions, allowsInactiveSavedTemplate: Bool = false
    ) throws -> (name: String?, patch: XMPPatch?) {
        let template: CaptionTemplate
        let name: String
        switch options.metadata {
        case .none:
            return (nil, nil)
        case .saved:
            template = try saved.resolveCaptionTemplate(id: options.captionTemplateID)
            name = saved.captionTemplateName(id: options.captionTemplateID)
        case .job:
            template = options.jobTemplate
            name = "This Ingest"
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
        sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date,
        primary: FolderLease, backup: FolderLease?, operations: FileOperations
    ) async throws -> IngestPreview {
        let worker = Task.detached(priority: .utility) {
            try Self.makeIngestGroups(sources, options: options, patch: patch, date: date)
        }
        let groups = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return try await operations.previewIngest(
            groups: groups, primary: primary.url, backup: backup?.url, incremental: options.incremental
        )
    }

    func commitIngest(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let preview = draft.ingestPreview, !preview.items.isEmpty else { return nil }
        if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            draft.error = block
            return nil
        }
        let options = draft.ingestOptions
        draft.committing = true
        draft.error = nil
        let task = Task {
            defer {
                draft.committing = false
                transferCommitTask = nil
            }
            do {
                let job = try await operations.confirmIngest(preview, after: options.finishAction)
                guard startConfirmedTransfer(draft, job: job, alreadyPersisted: true) != nil else { return }
                var next = options
                next.primaryPath = draft.primary?.url.path
                next.backupPath = draft.backup?.url.path
                if next.usesJobSequence, next.jobSequence < Int.max {
                    next.jobSequence += 1
                }
                saved.ingestOptions = next
                saveWorkspace()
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
        guard !tabs.contains(where: { $0.lease.url.resolvingSymlinksInPath().path == folder.path }) else { return }
        let parent = root ?? (try? access.authorization(for: folder))
        let lease = FolderLease.reusing(parent, for: folder)
        access.remember(lease, asRecent: true)
        addTab(lease, activateTab: !background)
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
        _ sources: [IngestSourceEntry], options: IngestOptions, patch: XMPPatch?, date: Date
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
                var destination = try jobDirectory ?? options.jobFolderComponents(on: date, timeZone: timeZone, captureDay: captureDay)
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
                let reference = images.contains(capture.primary) ? capture.primary : images[0]
                groups.append(IngestGroup(
                    files: files, relativeDirectory: destination,
                    outputStem: try options.outputStem(original: capture.storageStem, on: date, offset: groups.count,
                                                       timeZone: timeZone, captureDay: captureDay),
                    metadata: patch.map { PhotoCopyMetadata(image: reference.url, sidecar: capture.sidecar, patch: $0) },
                    expectedNoSidecar: patch == nil && !files.contains(capture.sidecar) ? capture.sidecar : nil,
                    sourceRoot: root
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
    case emptyTemplate
    case noMatchingFiles

    var errorDescription: String? {
        switch self {
        case .ambiguous(let filename): "\(filename) has overlapping companion names. Resolve them before ingesting."
        case .outsideSource(let filename): "\(filename) is outside its reviewed source."
        case .emptyTemplate: "Enter metadata or choose Keep existing metadata."
        case .noMatchingFiles: "No photos match the current file and lock filters."
        }
    }
}
