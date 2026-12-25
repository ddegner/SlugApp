import Foundation

/// The folder, not its display name or position, identifies a saved destination.
struct IngestDestination: Identifiable, Codable, Equatable {
    let name: String
    let folder: FolderReference

    var id: String { folder.path }

    static func suggestedName(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeURLKey])
        let components = url.pathComponents
        let mounted = components.starts(with: ["/", "Volumes"]) ? components.dropFirst(2).first : nil
        guard let volume = values?.volumeName ?? mounted, !volume.isEmpty else { return url.lastPathComponent }
        let folder = url.lastPathComponent
        if url.path == values?.volume?.path || folder == volume || folder == "/" { return volume }
        return "\(volume) — \(folder)"
    }
}

extension Workspace {
    func restoreIngestDestinations(in draft: IngestDraft) {
        // Keep disconnected choices in their original slots. Never promote a backup just because
        // the primary volume is offline, or open every unchecked volume to display the list.
        let paths = draft.ingestOptions.destinationPaths.map { path in
            if saved.ingestDestinations.contains(where: { $0.id == path }) { return path }
            let url = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
            if !saved.ingestDestinations.contains(where: { $0.id == url.path }) {
                let grant = saved.lastIngestDestinations?.first { $0.path == path }
                    ?? saved.defaultIngestDestination.flatMap { $0.path == path ? $0 : nil }
                let folder = FolderReference(path: url.path, bookmark: grant?.bookmark)
                saved.ingestDestinations.append(.init(name: IngestDestination.suggestedName(for: url), folder: folder))
            }
            return url.path
        }
        if saved.lastIngestDestinations != nil { saved.lastIngestDestinations = nil }
        if paths != draft.ingestOptions.destinationPaths { saved.ingestOptions?.destinationPaths = paths }
        applyIngestDestinations(Set(paths), in: draft)
    }

    /// Refresh the bookmark in place so a completed ingest preserves other names and their order.
    func rememberIngestDestination(_ lease: FolderLease, name: String? = nil) {
        let path = lease.url.path
        let index = saved.ingestDestinations.firstIndex { $0.id == path }
        let existing = index.map { saved.ingestDestinations[$0] }
        let granted = access.remember(lease, asRecent: false)
        let folder = granted.bookmark == nil ? existing?.folder ?? granted : granted
        let entry = IngestDestination(name: name ?? existing?.name ?? IngestDestination.suggestedName(for: lease.url),
                                      folder: folder)
        if let index { saved.ingestDestinations[index] = entry }
        else { saved.ingestDestinations.append(entry) }
    }

    func reuseIngestDestination(_ lease: FolderLease, in draft: IngestDraft) -> Bool {
        guard let existing = saved.ingestDestinations.first(where: { $0.id == lease.url.path }) else { return false }
        addIngestDestination(lease, name: existing.name, to: draft)
        return true
    }

    func addIngestDestination(_ lease: FolderLease, name: String, to draft: IngestDraft) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEditTransferDraft(draft), !trimmed.isEmpty else { return }
        rememberIngestDestination(lease, name: trimmed)
        var checked = Set(draft.ingestOptions.destinationPaths)
        if checked.count < 2 { checked.insert(lease.url.path) }
        applyIngestDestinations(checked, in: draft, using: lease)
        saveWorkspace()
    }

    func toggleIngestDestination(_ path: String, in draft: IngestDraft) {
        guard canEditTransferDraft(draft), saved.ingestDestinations.contains(where: { $0.id == path }) else { return }
        var checked = Set(draft.ingestOptions.destinationPaths)
        if checked.remove(path) == nil {
            guard checked.count < 2 else {
                draft.error = "Uncheck a destination before selecting another."
                return
            }
            checked.insert(path)
        }
        applyIngestDestinations(checked, in: draft)
    }

    func removeIngestDestination(_ path: String, from draft: IngestDraft) {
        guard canEditTransferDraft(draft), let index = saved.ingestDestinations.firstIndex(where: { $0.id == path }) else { return }
        saved.ingestDestinations.remove(at: index)
        saveIngestDestinationOrder(in: draft)
    }

    func moveIngestDestinations(_ paths: [String], before target: String?, in draft: IngestDraft) {
        guard canEditTransferDraft(draft),
              saved.ingestDestinations.moveSidebarItems(paths, before: target, by: \.id) else { return }
        saveIngestDestinationOrder(in: draft)
    }

    private func saveIngestDestinationOrder(in draft: IngestDraft) {
        // List edits persist on Cancel. Keep the previous job's checkmarks separate from this draft.
        let previous = Set(saved.ingestOptions?.destinationPaths ?? [])
        let paths = saved.ingestDestinations.map(\.id).filter(previous.contains)
        saved.ingestOptions?.destinationPaths = paths
        applyIngestDestinations(Set(draft.ingestOptions.destinationPaths), in: draft)
        saveWorkspace()
    }

    func reconnectIngestDestination(_ destination: IngestDestination, in draft: IngestDraft) {
        guard canEditTransferDraft(draft) else { return }
        pickFolders("Reconnect \(destination.name)", prompt: "Reconnect", startingAt: destination.folder.url,
                    allowingNewFolders: false, transferDraft: draft) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft), let url = urls.first else { return }
            guard url.standardizedFileURL.path == destination.id else {
                draft.error = "Choose \(destination.folder.path) to reconnect this destination."
                return
            }
            addIngestDestination(FolderLease(url), name: destination.name, to: draft)
        }
    }

    /// The first checked row is primary and the second is the backup, regardless of click order.
    private func applyIngestDestinations(_ checked: Set<String>, in draft: IngestDraft, using lease: FolderLease? = nil) {
        let selected = saved.ingestDestinations.filter { checked.contains($0.id) }
        let available = [lease, draft.primary, draft.backup].compactMap { $0 }
        func resolve(_ destination: IngestDestination?) -> FolderLease? {
            guard let destination else { return nil }
            if let open = available.first(where: { $0.url.path == destination.id }) { return open }
            if let restored = try? access.restoredPinnedDestination(destination.folder) {
                if let renewal = restored.renewal, let index = saved.ingestDestinations.firstIndex(where: { $0.id == destination.id }) {
                    saved.ingestDestinations[index] = .init(name: destination.name,
                                                            folder: .init(path: destination.id, bookmark: renewal))
                }
                return restored.lease
            }
            return try? access.restoredDestination(at: destination.id)
        }
        let primary = resolve(selected.first)
        let backup = resolve(selected.dropFirst().first)
        let paths = selected.map(\.id)
        guard paths != draft.ingestOptions.destinationPaths || primary !== draft.primary || backup !== draft.backup else { return }
        draft.ingestOptions.destinationPaths = paths
        draft.primary = primary
        draft.backup = backup
        guard dialog === draft else { return }
        draft.invalidatePlan()
        checkIngestDestinations(draft)
        if draft.ingestOptions.incremental {
            prepareIngestSources(draft)
            refreshIngestGPSLocations(draft)
        }
    }
}
