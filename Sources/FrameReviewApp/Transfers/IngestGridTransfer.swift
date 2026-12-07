import Foundation
import FrameReviewCore

@MainActor
final class IngestGridSession {
    let jobID: UUID
    let primary: FolderLease
    let activationRevision: UUID
    let previousTabID: UUID?
    var preparation: Task<Void, Never>?
    var plan: IngestGridPlan?
    var presentedFirstFolder = false
    var earlyDirectory: String?
    var verifiedDirectories: Set<String> = []
    var closedDirectories: Set<String> = []
    weak var provisionalTab: ReviewTab?

    init(jobID: UUID, primary: FolderLease, activationRevision: UUID, previousTabID: UUID?) {
        self.jobID = jobID
        self.primary = primary
        self.activationRevision = activationRevision
        self.previousTabID = previousTabID
    }
}

extension Workspace {
    var activeIngestGridURL: URL? {
        guard let tab = activeTab, let grid = transferWorkflow.ingestGrid,
              let path = grid.earlyDirectory, !grid.verifiedDirectories.contains(path),
              tab.resolvedFolderPath == URL(filePath: path, directoryHint: .isDirectory).pathComponents
        else { return nil }
        return tab.lease.url
    }

    func beginIngestGrid(for job: FileJob, primary: FolderLease, activationRevision: UUID) {
        let grid = IngestGridSession(jobID: job.id, primary: primary,
                                     activationRevision: activationRevision, previousTabID: activeID)
        transferWorkflow.ingestGrid = grid
        let worker = Task.detached(priority: .userInitiated) { IngestGridPlan(job: job) }
        grid.preparation = Task { [weak self, weak grid] in
            let plan = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, let grid, transferWorkflow.ingestGrid === grid,
                  !transferStopRequested else { return }
            grid.plan = plan
            for tab in tabs { attachPlannedIngestSlots(to: tab) }
            guard !grid.presentedFirstFolder, let folder = plan.firstPrimaryDirectory else { return }
            let path = ingestGridPath(folder)
            guard !grid.closedDirectories.contains(path) else {
                grid.presentedFirstFolder = true
                return
            }
            let tab: ReviewTab
            if let existing = ingestGridTab(at: path) {
                guard existing.allowsIngestGridSlots else { return }
                tab = existing
            } else {
                let lease = FolderLease.reusing(primary, for: folder)
                addTab(lease, activateTab: false, recordsBrowserVisit: false, provisionalIngest: true)
                guard let created = ingestGridTab(at: path) else { return }
                guard created.allowsIngestGridSlots else {
                    releaseFolderBrowserContext(created)
                    return
                }
                grid.provisionalTab = created
                tab = created
            }
            grid.earlyDirectory = path
            grid.presentedFirstFolder = true
            activateFirstIngestGridTab(tab, in: grid)
        }
    }

    func openVerifiedIngestGridDirectories(_ folders: [URL], jobID: UUID) {
        guard let grid = transferWorkflow.ingestGrid, grid.jobID == jobID else { return }
        for folder in folders {
            let path = ingestGridPath(folder)
            grid.verifiedDirectories.insert(path)
            guard !grid.closedDirectories.contains(path) else {
                grid.presentedFirstFolder = true
                continue
            }
            if let existing = ingestGridTab(at: path) {
                if existing === grid.provisionalTab {
                    registerVerifiedIngestGridTab(existing)
                    grid.provisionalTab = nil
                }
                if path == grid.earlyDirectory, activeID == existing.id,
                   browser.current.map({ ingestGridPath($0.reference.url) }) != path {
                    recordExternalFolderVisit(existing.lease, addsRoot: false)
                }
            } else {
                openIngestFolder(folder, inBackground: true, root: grid.primary)
            }
            if !grid.presentedFirstFolder {
                grid.presentedFirstFolder = true
                if let tab = ingestGridTab(at: path) { activateFirstIngestGridTab(tab, in: grid) }
            }
        }
    }

    func attachPlannedIngestSlots(to tab: ReviewTab) {
        guard let plan = transferWorkflow.ingestGrid?.plan else { return }
        let slots = plan.slots(for: tab.lease.url)
        if !slots.isEmpty { tab.setIngestGridSlots(slots) }
    }

    func ingestGridTabWillClose(_ tab: ReviewTab) {
        guard let grid = transferWorkflow.ingestGrid else { return }
        grid.closedDirectories.insert(ingestGridPath(tab.lease.url))
        if tab === grid.provisionalTab {
            restoreIngestGridOrigin(from: tab, in: grid)
            grid.provisionalTab = nil
        }
        tab.clearIngestGridSlots()
    }

    func refreshReleasedIngestGridSlots(_ released: Set<String>, jobID: UUID) -> Set<UUID> {
        guard let grid = transferWorkflow.ingestGrid, grid.jobID == jobID,
              let plan = grid.plan else { return [] }
        var changed: [String: Set<String>] = [:]
        for slot in plan.slots(released: released) {
            changed[slot.directory.path, default: []].formUnion(slot.imageURLs.map(\.lastPathComponent))
        }
        guard !changed.isEmpty else { return [] }
        var refreshed: Set<UUID> = []
        for tab in tabs where !tab.plannedIngestSlots.isEmpty {
            let path = ingestGridPath(tab.lease.url)
            guard let names = changed[path] else { continue }
            // Publish the first verified group even if earlier folder events scheduled a delayed refresh.
            scheduleRefresh(tab, change: .files(names), immediately: !grid.verifiedDirectories.contains(path))
            refreshed.insert(tab.id)
        }
        return refreshed
    }

    func finishIngestGrid(jobID: UUID, succeeded: Bool) {
        guard let grid = transferWorkflow.ingestGrid, grid.jobID == jobID else { return }
        grid.preparation?.cancel()
        transferWorkflow.ingestGrid = nil
        for tab in tabs {
            if succeeded, activeID == tab.id, tab.showsPlannedIngestSlots {
                tab.finishIngestGridAfterRefresh()
                scan(tab)
            } else {
                tab.clearIngestGridSlots()
            }
        }
        guard let provisional = grid.provisionalTab else { return }
        if provisional.captures.isEmpty {
            restoreIngestGridOrigin(from: provisional, in: grid)
            releaseFolderBrowserContext(provisional)
        } else {
            registerVerifiedIngestGridTab(provisional)
            if activeID == provisional.id { recordExternalFolderVisit(provisional.lease, addsRoot: false) }
        }
    }

    private func activateFirstIngestGridTab(_ tab: ReviewTab, in grid: IngestGridSession) {
        guard transferWorkflow.ingestGrid === grid, ingestTabActivationRevision == grid.activationRevision,
              tabs.contains(where: { $0 === tab }) else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self, weak tab, weak grid] in
            guard let tab, let grid else { return }
            self?.activateFirstIngestGridTab(tab, in: grid)
        }) { return }
        let verified = grid.verifiedDirectories.contains(ingestGridPath(tab.lease.url))
        // Opening during ingest never overrides a later folder choice.
        activate(tab, recordsBrowserVisit: verified)
        if activeID == tab.id { showGrid() }
    }

    private func restoreIngestGridOrigin(from provisional: ReviewTab, in grid: IngestGridSession) {
        guard activeID == provisional.id, let origin = tabs.first(where: { $0.id == grid.previousTabID }) else { return }
        activate(origin, recordsBrowserVisit: false)
    }

    private func registerVerifiedIngestGridTab(_ tab: ReviewTab) {
        tab.isProvisionalIngestTab = false
        access.remember(tab.lease, asRecent: true)
        _ = sidebarRoots.add(folderReference(for: tab.lease))
        syncReferences()
    }

    private func ingestGridTab(at path: String) -> ReviewTab? {
        tabs.first { ingestGridPath($0.lease.url) == path }
    }

    private func ingestGridPath(_ folder: URL) -> String {
        folder.resolvingSymlinksInPath().path
    }
}
