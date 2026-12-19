import Darwin
import Foundation
import FrameReviewCore

struct CatalogInventory {
    let catalogs: [URL]
    let names: Set<String>

    init(_ source: URL) {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        )) ?? []
        catalogs = entries.filter(CaptureOneCatalogRequest.isAvailableCatalog).map {
            source.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        names = Set(entries.map { $0.lastPathComponent.lowercased() })
    }
}

@MainActor
struct CatalogExportStep {
    let request: CaptureOneCatalogRequest
    let behavior: CatalogBehavior
    let existing: URL?
    let path: URL
}

@MainActor
final class CatalogExportQueue {
    var remaining: [CatalogExportStep]
    init(_ steps: [CatalogExportStep]) { remaining = steps.reversed() }
}

extension Workspace {
    func catalogPlan(_ groups: [ExportGroup], tab: ReviewTab, window: ReviewWindow, files: ExternalEditorFiles,
                     behavior: CatalogBehavior) throws -> [CatalogExportStep] {
        let source = tab.lease.url
        let inventory = CatalogInventory(source)
        // Every Export action gets a fresh batch, including a single catalog.
        let batchID = UUID()
        var seen = Set<String>()
        let sensitive = PhotoLibrary.caseSensitiveNames(at: source)
        return try groups.map { group in
            let name = group.destination
            guard CaptureOneCatalogRequest.normalizedName(name) == name,
                  seen.insert(sensitive ? name : name.lowercased()).inserted else {
                throw HandoffAdmissionError(reason: "Check the catalog names. Each group needs a different valid name.")
            }
            let request = CaptureOneCatalogRequest(tabID: tab.id, window: window, source: tab.lease,
                                                    captures: group.captures, files: files,
                                                    preferredName: name, inventory: inventory)
            request.batchID = batchID
            let target = source.appendingPathComponent(name + ".cocatalog", isDirectory: true)
            let matching = inventory.catalogs.filter { $0.deletingPathExtension().lastPathComponent == name }
            guard matching.count <= 1, !request.originals.isEmpty else {
                throw HandoffAdmissionError(reason: "Check the selection and matching catalogs for \(name).")
            }
            if behavior == .addOrCreate {
                var info = stat()
                if matching.isEmpty {
                    guard lstat(target.path, &info) != 0, errno == ENOENT, request.catalogName == name else {
                        throw HandoffAdmissionError(reason: "Cannot safely create \(target.lastPathComponent). Check the folder.")
                    }
                }
            }
            return CatalogExportStep(request: request, behavior: behavior, existing: matching.first,
                                     path: matching.first ?? target)
        }
    }

    /// Only a verified import advances the queue. A closed chooser, cancellation or
    /// an uncertain receipt releases the remaining requests without resubmission.
    func startCatalogGroup(_ queue: CatalogExportQueue) throws {
        guard let step = queue.remaining.popLast() else { return }
        let request = step.request
        guard let tab = activeTab, tab.lease === request.source, tab.id == request.tabID,
              tab.canWrite, tab.canReviewPhotos, !tab.isLoading, canStartExport else {
            throw HandoffAdmissionError(reason: "Reopen Export from the original writable folder.")
        }
        if !queue.remaining.isEmpty {
            request.afterVerification = { [weak self] in
                guard let self else { return }
                do { try self.startCatalogGroup(queue) }
                catch { self.notice = error.localizedDescription }
            }
        }
        if step.behavior == .ask {
            catalogDelivery.request = request
            return
        }
        notice = nil
        let task: Task<Void, Never>?
        if let existing = step.existing {
            task = addToCaptureOneCatalog(request, catalog: existing)
        } else {
            task = createCaptureOneCatalog(request)
        }
        guard task != nil else {
            throw HandoffAdmissionError(reason: notice ?? "Could not start the Capture One import.")
        }
    }
}
