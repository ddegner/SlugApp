import Darwin
import Foundation
import FrameReviewCore

struct CatalogInventory: Sendable {
    let catalogs: [URL]
    let names: Set<String>

    /// One folder scan serves every group, including the chooser's suggestions.
    @concurrent static func read(_ source: URL, groups: [ExportGroup] = [],
                                 behavior: CatalogBehavior = .ask) async throws -> Self {
        try Task.checkCancellation()
        let entries = try FileManager.default.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
        )
        let catalogs = try entries.filter {
            try Task.checkCancellation()
            return CaptureOneCatalogRequest.isAvailableCatalog($0)
        }.map {
            source.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let names = Set(entries.map { $0.lastPathComponent.lowercased() })
        let sensitive = PhotoLibrary.caseSensitiveNames(at: source)
        var seen = Set<String>()
        for group in groups {
            let name = group.destination
            guard CaptureOneCatalogRequest.normalizedName(name) == name,
                  seen.insert(sensitive ? name : name.lowercased()).inserted else {
                throw HandoffAdmissionError(reason: "Check the catalog names. Each group needs a different valid name.")
            }
            let matching = catalogs.filter { $0.deletingPathExtension().lastPathComponent == name }
            guard matching.count <= 1 else {
                throw HandoffAdmissionError(reason: "Check the selection and matching catalogs for \(name).")
            }
            if behavior == .addOrCreate, matching.isEmpty {
                let target = source.appendingPathComponent(name + ".cocatalog", isDirectory: true)
                var info = stat()
                guard lstat(target.path, &info) != 0, errno == ENOENT, !names.contains(target.lastPathComponent.lowercased()) else {
                    throw HandoffAdmissionError(reason: "Cannot safely create \(target.lastPathComponent). Check the folder.")
                }
            }
        }
        return Self(catalogs: catalogs, names: names)
    }
}

@MainActor
struct CatalogExportStep {
    let request: CaptureOneCatalogRequest
    let behavior: CatalogBehavior
    var existing: URL? { request.defaultExistingCatalog }
}

extension Workspace {
    func catalogPlan(_ groups: [ExportGroup], source: FolderLease, root: FolderScanRootIdentity,
                     window: ReviewWindow, files: ExternalEditorFiles, behavior: CatalogBehavior,
                     jobID: UUID) async throws -> [CatalogExportStep] {
        let inventory = try await CatalogInventory.read(source.url, groups: groups, behavior: behavior)
        return try groups.map { group in
            let request = try CaptureOneCatalogRequest(sourceRoot: root, window: window, source: source,
                                                        captures: group.captures, files: files,
                                                        preferredName: group.destination, inventory: inventory,
                                                        readsXMP: ExportMetadataField.readsXMP(group.fieldsRead),
                                                        jobID: jobID, grouped: groups.count > 1)
            return CatalogExportStep(request: request, behavior: behavior)
        }
    }

    /// Keep the receipt for each catalog, but finish the command only once.
    func startCatalogGroup() {
        guard let step = catalogDelivery.queue?.first else {
            catalogDelivery.queue = nil
            return
        }
        let request = step.request
        guard !isQuitting, !Task.isCancelled else {
            finishCatalogGroup(.unattempted, phase: .stopped, message: "Catalog handoff stopped.")
            return
        }
        catalogDelivery.request = request
        if step.behavior == .ask {
            request.onDismiss = { [weak self] in
                guard let self else { return }
                if catalogDelivery.queue?.startIndex == 0 {
                    catalogDelivery.queue = nil
                } else {
                    finishCatalogGroup(.unattempted, phase: .stopped, message: "Catalog selection canceled.")
                }
            }
        } else if let existing = step.existing {
            addToCaptureOneCatalog(request, catalog: existing)
        } else {
            createCaptureOneCatalog(request)
        }
    }

    func finishCatalogGroup(_ outcome: OperationOutcome, phase: JobStatus.Phase, destination: String? = nil, message: String) {
        guard let queue = catalogDelivery.queue, let step = queue.first else { return }
        let id = step.request.jobID
        let accepted = queue.startIndex + (outcome == .verified ? 1 : 0)
        let unsent = outcome == .unattempted ? queue : queue.dropFirst()
        if outcome == .verified, !unsent.isEmpty, !isQuitting, !Task.isCancelled {
            catalogDelivery.queue = unsent
            startCatalogGroup()
            return
        }
        catalogDelivery.queue = nil
        for step in unsent {
            recordJobLog(jobID: id, workflow: .captureOneCatalog, step: "Unsent",
                         message: step.request.selectionLabel, affectedPath: step.request.preferredName)
        }
        let summary = "\(accepted) accepted · \(outcome == .failed ? 1 : 0) failed · \(outcome == .uncertain ? 1 : 0) unconfirmed · \(unsent.count) unsent"
        let detail = queue.endIndex == 1 ? message : unsent.isEmpty && outcome == .verified ? summary : message + "\n" + summary
        showJobOutcome(JobStatus(id: id, workflow: .captureOneCatalog,
                                 phase: phase == .done && (!unsent.isEmpty || Task.isCancelled) ? .stopped : phase,
                                 progress: .init(completed: accepted, total: queue.endIndex),
                                 destination: destination, message: detail))
    }
}
