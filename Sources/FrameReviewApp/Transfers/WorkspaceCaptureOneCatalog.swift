import Foundation
import FrameReviewCore
import Observation

@MainActor @Observable
final class CaptureOneCatalogRequest {
    let sourceRoot: FolderScanRootIdentity
    let readsXMP: Bool
    let originalsOnly: ExternalEditorFiles?
    let window: ReviewWindow
    let source: FolderLease
    let captures: [PhotoCapture]
    @ObservationIgnored private(set) lazy var captureIDs = Set(captures.map(\.id))
    let originals: [PhotoFile]
    let existingCatalogs: [URL]
    let preferredName: String?
    var name: String
    /// Grouped catalog exports keep a receipt for each catalog in this batch.
    let jobID: UUID
    let receiptID: UUID
    var batchID: UUID? { receiptID == jobID ? nil : jobID }
    @ObservationIgnored var onDismiss: (() -> Void)?

    init(sourceRoot: FolderScanRootIdentity, window: ReviewWindow, source: FolderLease, captures: [PhotoCapture],
         files: ExternalEditorFiles, preferredName: String? = nil, inventory: CatalogInventory, fieldsRead: Set<ExportMetadataField> = [],
         jobID: UUID, grouped: Bool = false) throws {
        self.jobID = jobID
        self.receiptID = grouped ? UUID() : jobID
        self.sourceRoot = sourceRoot
        readsXMP = ExportMetadataField.readsXMP(fieldsRead)
        originalsOnly = ExportNaming.needsPhotoMetadata(fieldsRead) ? nil : files
        self.window = window
        self.source = source
        self.preferredName = preferredName
        self.captures = captures
        originals = try files.originals(for: captures)
        existingCatalogs = inventory.catalogs
        let folderName = source.url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = preferredName ?? (Self.validName(folderName) ? folderName : "Catalog")
        let existingNames = inventory.names
        var availableName = baseName
        var suffix = 2
        while existingNames.contains(availableName.lowercased() + ".cocatalog") {
            availableName = "\(baseName) \(suffix)"
            suffix += 1
        }
        name = availableName
    }

    var sourceIsCurrent: Bool {
        FolderScanRootIdentity.identity(at: source.url) == sourceRoot && FileManager.default.isWritableFile(atPath: source.url.path)
    }

    var defaultExistingCatalog: URL? {
        if let preferredName {
            return existingCatalogs.first { $0.deletingPathExtension().lastPathComponent == preferredName }
        }
        let folderName = source.url.lastPathComponent
        return existingCatalogs.first { $0.deletingPathExtension().lastPathComponent == folderName } ?? existingCatalogs.first
    }

    var catalogName: String? { Self.normalizedName(name) }

    nonisolated static func normalizedName(_ name: String) -> String? {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".cocatalog") {
            name = String(name.dropLast(".cocatalog".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Self.validName(name) ? name : nil
    }

    nonisolated private static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    nonisolated static func isAvailableCatalog(_ catalog: URL) -> Bool {
        catalog.pathExtension.lowercased() == "cocatalog" && CaptureOneCatalog.catalogDatabaseExists(at: catalog)
    }

    var selectionLabel: String {
        if originals.count == captures.count {
            return captures.count == 1 ? "1 selected photo" : "\(captures.count) selected photos"
        }
        let count = captures.count == 1 ? "1 selected photo" : "\(captures.count) selected photos"
        return "\(originals.count) originals from \(count)"
    }
}

extension Workspace {
    private func rejectCatalogRequest(_ message: String) {
        catalogDelivery.request = nil
        if let jobID = catalogDelivery.queue?.first?.request.jobID {
            finishCatalogHandoff(jobID, outcome: .unattempted, phase: .failed, message: message)
        } else {
            notice = message
        }
    }

    @discardableResult
    func createCaptureOneCatalog(_ request: CaptureOneCatalogRequest) -> Task<Void, Never>? {
        createCaptureOneCatalog(request, usingStaged: CaptureOneCatalog.create(name:in:originals:beforeStage:))
    }

    @discardableResult
    func createCaptureOneCatalog(
        _ request: CaptureOneCatalogRequest,
        usingStaged createCatalog: @escaping @MainActor (
            String, URL, [URL], @escaping @Sendable (CaptureOneSubmissionStage) async throws -> Void
        ) async throws -> URL
    ) -> Task<Void, Never>? {
        guard !isQuitting, catalogDelivery.status == nil, catalogDelivery.request === request else { return nil }
        guard let name = request.catalogName else {
            rejectCatalogRequest("Enter a catalog name without slashes, colons, leading periods, or control characters.")
            return nil
        }
        let folder = request.source.url
        let catalog = folder.appendingPathComponent(name + ".cocatalog", isDirectory: true)
        return runCaptureOneHandoff(request, catalog: catalog, addingToExisting: false) { originals, beforeStage in
            try await createCatalog(name, folder, originals, beforeStage)
        }
    }

    @discardableResult
    func createCaptureOneCatalog(
        _ request: CaptureOneCatalogRequest,
        using createCatalog: @escaping @MainActor (String, URL, [URL]) async throws -> URL
    ) -> Task<Void, Never>? {
        createCaptureOneCatalog(request, usingStaged: { name, folder, originals, beforeStage in
            try await beforeStage(.creatingCatalog)
            try await beforeStage(.importSubmitted)
            return try await createCatalog(name, folder, originals)
        })
    }

    @discardableResult
    func addToCaptureOneCatalog(_ request: CaptureOneCatalogRequest, catalog: URL) -> Task<Void, Never>? {
        addToCaptureOneCatalog(request, catalog: catalog, usingStaged: CaptureOneCatalog.add(to:originals:beforeStage:))
    }

    @discardableResult
    func addToCaptureOneCatalog(
        _ request: CaptureOneCatalogRequest, catalog: URL,
        usingStaged addPhotos: @escaping @MainActor (
            URL, [URL], @escaping @Sendable (CaptureOneSubmissionStage) async throws -> Void
        ) async throws -> URL
    ) -> Task<Void, Never>? {
        guard !isQuitting, catalogDelivery.status == nil, catalogDelivery.request === request else { return nil }
        guard request.existingCatalogs.contains(catalog), CaptureOneCatalogRequest.isAvailableCatalog(catalog) else {
            rejectCatalogRequest("The selected Capture One catalog is unavailable. Reopen Export to choose again.")
            return nil
        }
        return runCaptureOneHandoff(request, catalog: catalog, addingToExisting: true) { originals, beforeStage in
            try await addPhotos(catalog, originals, beforeStage)
        }
    }

    @discardableResult
    func addToCaptureOneCatalog(
        _ request: CaptureOneCatalogRequest, catalog: URL,
        using addPhotos: @escaping @MainActor (URL, [URL]) async throws -> URL
    ) -> Task<Void, Never>? {
        addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { destination, originals, beforeStage in
            try await beforeStage(.importSubmitted)
            return try await addPhotos(destination, originals)
        })
    }

    private func runCaptureOneHandoff(
        _ request: CaptureOneCatalogRequest, catalog: URL, addingToExisting: Bool,
        handoff: @escaping @MainActor ([URL], @escaping @Sendable (CaptureOneSubmissionStage) async throws -> Void) async throws -> URL
    ) -> Task<Void, Never>? {
        guard dialog == nil, !runningTransfer, !exports.isWorking, transferCommitTask == nil, request.sourceIsCurrent else {
            rejectCatalogRequest("The source folder or another job changed. Reopen Export to try again.")
            return nil
        }
        let originals = request.originals
        let originalURLs = originals.map(\.url)
        let pathComparison: String.CompareOptions = PhotoLibrary.caseSensitiveNames(at: request.source.url) ? [] : .caseInsensitive
        let catalogPath = CaptureOneCatalog.canonicalPath(catalog)
        // An outstanding request may still be importing. Check its receipt before another submission.
        if captureOneCatalogReceipts.values.contains(where: {
            $0.phase != .verified && (!addingToExisting || !$0.canRetryImport)
                && CaptureOneCatalog.canonicalPath($0.catalog).compare(catalogPath, options: pathComparison) == .orderedSame
        }) {
            rejectCatalogRequest("This catalog has a previous handoff to check.")
            return nil
        }
        do {
            try admitHandoff(request.captures, originalsOnly: request.originalsOnly)
        } catch {
            rejectCatalogRequest(error.localizedDescription)
            return nil
        }

        let destination = catalog.path
        let jobID = request.jobID
        let receiptID = request.receiptID
        catalogDelivery.receiptID = receiptID
        let startedAt = Date.now
        let groups = request.captures
        let readsXMP = request.readsXMP
        catalogDelivery.status = JobStatus(
            id: jobID, workflow: .captureOneCatalog, phase: .running,
            destination: destination, message: "Checking \(request.selectionLabel)."
        )
        catalogDelivery.request = nil
        let catalogName = catalog.deletingPathExtension().lastPathComponent
        let action = addingToExisting
            ? "Adding \(request.selectionLabel) to “\(catalogName)”."
            : "Creating “\(catalogName)” with \(request.selectionLabel)."
        recordJobLog(jobID: jobID, workflow: .captureOneCatalog, step: "Started",
                     message: action, affectedPath: destination)

        let lease = request.source
        let count = originals.count
        catalogDelivery.stage = .preflight
        let folderBookmark = try? lease.bookmarkData(readOnly: true)
        let pendingReceipt = CaptureOneCatalogReceipt(
            id: receiptID, catalog: catalog, originals: originalURLs,
            folderBookmark: folderBookmark, startedAt: startedAt,
            allowOtherImages: addingToExisting ? true : nil, batchID: request.batchID,
            groupCount: request.batchID == nil ? nil : catalogDelivery.queue?.endIndex,
            openBatch: catalogDelivery.startingPlan
        )
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                finishCaptureOneTask(receiptID)
            }
            let recordStage: @MainActor (CaptureOneSubmissionStage) async throws -> Void = { stage in
                try Task.checkCancellation()
                if self.captureOneCatalogReceipts[receiptID] == nil {
                    try await self.saveCaptureOneReceipt(pendingReceipt, id: receiptID)
                }
                try Task.checkCancellation()
                self.catalogDelivery.stage = stage
                switch stage {
                case .preflight:
                    self.catalogDelivery.status?.message = "Checking \(request.selectionLabel)."
                case .creatingCatalog:
                    self.catalogDelivery.status?.message = "Creating “\(catalogName)” in Capture One."
                case .importSubmitted:
                    self.catalogDelivery.status?.message = "Adding \(request.selectionLabel) by reference."
                }
            }
            do {
                let check = Task.detached(priority: .utility) {
                    try CaptureOneSelectionValidation.changedCapture(in: groups, readsXMP: readsXMP)
                }
                if let changed = try await check.value {
                    throw CaptureOneSelectionChanged(filename: changed.filename)
                }
                try Task.checkCancellation()
                let completedCatalog = try await handoff(originalURLs) { stage in
                    try await recordStage(stage)
                }
                try Task.checkCancellation()
                if captureOneCatalogReceipts[receiptID] != nil {
                    // The submitted originals are already protected. Publish verification
                    // and finish the command together, without yielding to Quit.
                    try updateCaptureOneReceipt(receiptID, phase: .verified, detail: nil)
                } else {
                    // An existing catalog can verify every photo without submitting an import.
                    var verified = pendingReceipt
                    verified.phase = .verified
                    try await saveCaptureOneReceipt(verified, id: receiptID)
                    try Task.checkCancellation()
                }
                let result: String
                if addingToExisting {
                    result = "Added \(request.selectionLabel) to the catalog by reference."
                } else if count == request.captures.count {
                    result = count == 1 ? "1 photo added by reference." : "\(count) photos added by reference."
                } else {
                    result = "\(count) originals added by reference."
                }
                finishCaptureOneTask(receiptID)
                finishCatalogHandoff(jobID, outcome: .verified, phase: .done, destination: completedCatalog.path, message: result)
            } catch {
                guard !Task.isCancelled else { return }
                await reportCaptureOneError(error, receipt: pendingReceipt, duringVerification: false)
            }
        }
        catalogDelivery.task = task
        return task
    }

    var canCheckCaptureOneResult: Bool {
        !isQuitting && catalogDelivery.status == nil && dialog == nil && !hasReviewModal
            && !runningTransfer && transferCommitTask == nil && !exports.isWorking
    }

    @discardableResult
    func checkCaptureOneResult(
        _ id: UUID,
        using checkCatalog: @escaping @MainActor (URL, [URL], Bool) async throws -> URL = CaptureOneCatalog.check
    ) -> Task<Void, Never>? {
        guard canCheckCaptureOneResult, let receipt = catalogDelivery.receipt(for: id), receipt.phase != .verified else {
            return nil
        }
        catalogDelivery.receiptID = receipt.id
        catalogDelivery.status = JobStatus(
            id: receipt.jobID, workflow: .captureOneCatalog, phase: .checking, destination: receipt.catalog.path,
            message: "Checking the catalog against the original selection."
        )
        let task = Task {
            defer { finishCaptureOneTask(receipt.id) }
            do {
                let folder = receipt.catalog.deletingLastPathComponent()
                let lease = try captureOneVerificationLease(for: receipt, folder: folder)
                defer { withExtendedLifetime(lease) {} }
                try Task.checkCancellation()
                let catalog = try await checkCatalog(receipt.catalog, receipt.originals, receipt.allowOtherImages == true)
                try Task.checkCancellation()
                try updateCaptureOneReceipt(receipt.id, phase: .verified, detail: nil)
                let status = JobStatus(id: receipt.jobID, workflow: .captureOneCatalog, phase: .done, destination: catalog.path,
                                       message: "Found \(receipt.originals.count) original files in the catalog.")
                showJobOutcome(catalogDelivery.includingGroupTotals(status, total: receipt.groupCount))
            } catch {
                guard !Task.isCancelled else { return }
                await reportCaptureOneError(error, receipt: receipt, duringVerification: true)
            }
        }
        catalogDelivery.task = task
        return task
    }

    func endCaptureOneWaitForQuit() async {
        guard let status = catalogDelivery.status, let task = catalogDelivery.task, let receiptID = catalogDelivery.receiptID else { return }
        let stage = catalogDelivery.stage
        task.cancel()
        finishCaptureOneTask(receiptID)
        if let receipt = captureOneCatalogReceipts[receiptID], receipt.phase == .verified {
            finishCatalogHandoff(status.id, outcome: .verified, phase: .done, destination: status.destination,
                                 message: "Found \(receipt.originals.count) original files in the catalog.")
        } else if status.phase == .checking || stage != .preflight {
            let message: String
            switch (status.phase == .checking, stage) {
            case (true, _):
                message = "Stopped checking the catalog."
            case (false, .importSubmitted):
                message = "Stopped waiting for confirmation. Capture One may continue importing."
            case (false, .creatingCatalog):
                let target = status.destination ?? "the Capture One catalog"
                message = "The app stopped while Capture One may have been creating \(target)."
            case (false, .preflight):
                message = ""
            }
            let detail = updateCaptureOneReceiptOrAppendError(receiptID, phase: .awaitingVerification, detail: message)
            finishCatalogHandoff(status.id, outcome: .uncertain, phase: .awaitingVerification,
                                 destination: status.destination, message: detail)
        } else {
            var message = "The handoff stopped before the app contacted Capture One."
            // Registration publishes the receipt before awaiting file protection.
            // Cancellation here prevents the stage callback from authorizing dispatch.
            if captureOneCatalogReceipts[receiptID] != nil {
                do { try await saveCaptureOneReceipt(nil, id: receiptID) }
                catch { message += " \(error.localizedDescription)" }
            }
            finishCatalogHandoff(status.id, outcome: .unattempted, phase: .stopped,
                                 destination: status.destination, message: message)
        }
    }

    private func finishCaptureOneTask(_ id: UUID) {
        guard catalogDelivery.receiptID == id else { return }
        catalogDelivery.receiptID = nil
        releaseHandoffAdmission()
        catalogDelivery.status = nil
        catalogDelivery.stage = .preflight
        catalogDelivery.task = nil
    }

    private func captureOneVerificationLease(for receipt: CaptureOneCatalogReceipt, folder: URL) throws -> FolderLease? {
        if let lease = tabs.first(where: { $0.lease.url.standardizedFileURL == folder.standardizedFileURL })?.lease {
            return lease
        }
        if let bookmark = receipt.folderBookmark,
           let lease = try? FolderAccess.openScopedFolderBookmark(bookmark),
           lease.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path {
            return lease
        }
        if (try? folder.checkResourceIsReachable()) == true { return nil }
        throw FolderAccessError.reconnect(folder.lastPathComponent)
    }

    private func saveCaptureOneReceipt(_ receipt: CaptureOneCatalogReceipt?, id: UUID) async throws {
        var receipts = captureOneCatalogReceipts
        receipts[id] = receipt
        try writeCaptureOneReceipts(receipts)
        if let sources = catalogDelivery.protectedSources { await operations?.setCaptureOneProtectedSources(sources) }
    }

    func writeCaptureOneReceipts(_ receipts: [UUID: CaptureOneCatalogReceipt]) throws {
        do {
            if let captureOneReceiptReadError {
                throw CaptureOneReceiptWriteError(detail: captureOneReceiptReadError)
            }
            try captureOneReceiptStore.save(receipts)
            catalogDelivery.publishReceipts(receipts)
        } catch let error as CaptureOneReceiptWriteError {
            throw error
        } catch {
            throw CaptureOneReceiptWriteError(detail: error.localizedDescription)
        }
    }

    private func updateCaptureOneReceipt(
        _ id: UUID, phase: CaptureOneCatalogReceipt.Phase, detail: String?, importNotSubmitted: Bool = false
    ) throws {
        guard var receipt = captureOneCatalogReceipts[id] else { return }
        let canRetry = importNotSubmitted || receipt.canRetryImport
        receipt.phase = phase == .awaitingVerification && canRetry ? .needsAttention : phase
        receipt.importNotSubmitted = receipt.phase == .needsAttention && canRetry ? true : nil
        receipt.detail = detail
        var receipts = captureOneCatalogReceipts
        receipts[id] = receipt
        try writeCaptureOneReceipts(receipts)
    }

    private func updateCaptureOneReceiptOrAppendError(
        _ id: UUID, phase: CaptureOneCatalogReceipt.Phase, detail: String, importNotSubmitted: Bool = false
    ) -> String {
        do {
            try updateCaptureOneReceipt(id, phase: phase, detail: detail, importNotSubmitted: importNotSubmitted)
            return detail
        } catch {
            return "\(detail) \(error.localizedDescription)"
        }
    }

    private func reportCaptureOneError(
        _ error: Error, receipt: CaptureOneCatalogReceipt, duringVerification: Bool
    ) async {
        let catalog = receipt.catalog
        let id = receipt.id
        var detail = error.localizedDescription
        let pending = error is CaptureOneVerificationPending
        if captureOneCatalogReceipts[id] != nil {
            if pending {
                detail = updateCaptureOneReceiptOrAppendError(id, phase: .awaitingVerification, detail: detail)
            } else if !duringVerification && error is CaptureOneHandoffNotStarted {
                // Only the sender knows whether dispatch was prevented. The catalog may simply be offline.
                do { try await saveCaptureOneReceipt(nil, id: id) }
                catch { detail += " \(error.localizedDescription)" }
            } else {
                detail = updateCaptureOneReceiptOrAppendError(id, phase: .needsAttention, detail: detail,
                                                              importNotSubmitted: error is CaptureOneImportNotSubmitted)
            }
        }
        guard catalogDelivery.receiptID == id, !Task.isCancelled else { return }
        finishCatalogHandoff(receipt.jobID, outcome: pending ? .uncertain : .failed,
                             phase: pending ? .awaitingVerification : .needsAttention, destination: catalog.path, message: detail)
    }
}

private struct CaptureOneSelectionChanged: LocalizedError {
    let filename: String

    var errorDescription: String? {
        "“\(filename)” changed. Refresh the folder and review the selection before trying again."
    }
}

private struct CaptureOneReceiptWriteError: LocalizedError {
    let detail: String

    var errorDescription: String? {
        "Couldn’t save the Capture One catalog record. \(detail)"
    }
}
