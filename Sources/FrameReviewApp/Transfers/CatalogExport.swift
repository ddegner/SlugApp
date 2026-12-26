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
    var target: CatalogExportPlan.Target {
        .init(id: request.receiptID, name: request.preferredName, selection: request.selectionLabel)
    }
}

extension CaptureOneDelivery {
    var startingPlan: CatalogExportPlan? {
        guard let queue, queue.startIndex == 0, queue.count > 1 else { return nil }
        return CatalogExportPlan(targets: queue.map(\.target))
    }
}

private extension CatalogExportPlan.Target {
    func event(jobID: UUID, outcome: OperationOutcome, receipt: CaptureOneCatalogReceipt?) -> JobLogEvent {
        let reference = receipt.map { " Receipt \($0.id.uuidString)." } ?? ""
        return JobLogEvent(jobID: jobID, workflow: .captureOneCatalog, step: outcome.deliveryStep,
                           message: selection + reference, affectedPath: receipt?.catalog.path ?? name, id: id)
    }
}

private extension CatalogExportPlan {
    func report(jobID: UUID, receipts: [UUID: CaptureOneCatalogReceipt]) -> (status: JobStatus, groups: [JobLogEvent]) {
        var counts = DeliveryCounts(total: targets.count)
        var affected: String?
        var reason = decision?.message
        let groups = targets.map { target in
            let receipt = receipts[target.id]
            let outcome = decision?.target == target.id ? decision?.outcome : receipt?.groupOutcome
            let result = outcome ?? .unattempted
            counts.include(result)
            if result != .verified, affected == nil {
                affected = receipt?.catalog.path ?? target.name
                reason = reason ?? receipt?.detail ?? "Catalog export interrupted."
            }
            return target.event(jobID: jobID, outcome: result, receipt: receipt)
        }
        let phase: JobStatus.Phase = decision?.stopped == true ? .stopped : counts.accepted == counts.total ? .done : .failed
        let status = JobStatus(id: jobID, workflow: .captureOneCatalog, phase: phase,
                               progress: .init(completed: counts.accepted, total: counts.total),
                               destination: decision?.destination ?? affected ?? groups.last?.affectedPath,
                               message: [reason, counts.summary].compactMap { $0 }.joined(separator: "\n"), reportID: jobID)
        return (status, groups)
    }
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
                                                        fieldsRead: group.fieldsRead,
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
        let id = request.jobID
        guard !isQuitting, !Task.isCancelled else {
            finishCatalogHandoff(id, outcome: .unattempted, phase: .stopped, message: "Catalog handoff stopped.")
            return
        }
        catalogDelivery.request = request
        if step.behavior == .ask {
            request.onDismiss = { [weak self] in
                guard let self else { return }
                if catalogDelivery.queue?.startIndex == 0 {
                    catalogDelivery.queue = nil
                } else {
                    finishCatalogHandoff(id, outcome: .unattempted, phase: .stopped, message: "Catalog selection canceled.")
                }
            }
        } else if let existing = step.existing {
            addToCaptureOneCatalog(request, catalog: existing)
        } else {
            createCaptureOneCatalog(request)
        }
    }

    func finishCatalogHandoff(_ id: UUID, outcome: OperationOutcome, phase: JobStatus.Phase,
                              destination: String? = nil, message: String) {
        guard let queue = catalogDelivery.queue, let step = queue.first, step.request.jobID == id,
              step.request.batchID != nil else {
            if catalogDelivery.queue?.first?.request.jobID == id { catalogDelivery.queue = nil }
            let status = JobStatus(id: id, workflow: .captureOneCatalog, phase: phase, destination: destination, message: message)
            showJobOutcome(catalogDelivery.includingGroupTotals(status, total: catalogDelivery.receipt(for: id)?.groupCount))
            return
        }
        if outcome == .verified, queue.count > 1, !isQuitting, !Task.isCancelled {
            jobLog.record(step.target.event(jobID: id, outcome: outcome, receipt: captureOneCatalogReceipts[step.request.receiptID]))
            catalogDelivery.queue = queue.dropFirst()
            startCatalogGroup()
            return
        }
        let owner = captureOneCatalogReceipts.values.first { $0.jobID == id && $0.openBatch != nil }
        let plan = owner?.openBatch ?? catalogDelivery.startingPlan
        catalogDelivery.queue = nil
        guard var plan else {
            showJobOutcome(JobStatus(id: id, workflow: .captureOneCatalog, phase: .failed, destination: destination,
                                     message: "The catalog group record is missing. Check the catalogs before exporting again."))
            return
        }
        if outcome != .verified || queue.count > 1 {
            plan.decision = .init(target: step.request.receiptID, outcome: outcome, stopped: phase == .stopped || phase == .done,
                                  destination: destination, message: message)
            if let owner { saveCatalogPlan(plan, owner: owner.id) }
        }
        let report = plan.report(jobID: id, receipts: captureOneCatalogReceipts)
        let event = presentJobOutcome(report.status)
        jobLog.recordReport(report.groups + [event]) { [weak self, ownerID = owner?.id] result in
            guard case .success = result, let ownerID else { return }
            Task { @MainActor [weak self] in self?.saveCatalogPlan(nil, owner: ownerID) }
        }
    }

    /// Complete the Log only. Never reopen a chooser, run a script or resume an import.
    @discardableResult
    func inspectInterruptedCatalogs() -> Task<Void, Never> {
        let pending = captureOneCatalogReceipts.values.filter { $0.openBatch != nil && $0.jobID != catalogDelivery.queue?.first?.request.jobID }
        return Task(priority: .utility) {
            for owner in pending {
                guard let plan = owner.openBatch else { continue }
                let report = plan.report(jobID: owner.jobID, receipts: captureOneCatalogReceipts)
                do {
                    try await jobLog.recordReport(report.groups + [report.status.outcomeEvent()])
                    saveCatalogPlan(nil, owner: owner.id)
                } catch {
                    recordJobLog(jobID: owner.jobID, workflow: .captureOneCatalog, severity: .error,
                                 step: "Inspect interrupted catalogs", message: error.localizedDescription)
                }
            }
        }
    }

    private func saveCatalogPlan(_ plan: CatalogExportPlan?, owner: UUID) {
        var receipts = captureOneCatalogReceipts
        guard let first = receipts[owner], first.openBatch != nil else { return }
        receipts[owner]?.openBatch = plan
        do { try writeCaptureOneReceipts(receipts) }
        catch {
            recordJobLog(jobID: first.jobID, workflow: .captureOneCatalog, severity: .error,
                         step: "Save catalog report", message: error.localizedDescription)
        }
    }
}
