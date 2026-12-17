import Foundation
import FrameReviewCore
import Observation

@MainActor @Observable
final class CaptureOneCatalogRequest {
    let tabID: UUID
    let window: ReviewWindow
    let source: FolderLease
    let reviewedCaptures: [PhotoCapture]
    let captures: [PhotoCapture]
    let originals: [PhotoFile]
    let unmatchedCount: Int
    let existingCatalogs: [URL]
    let preferredName: String?
    var name: String
    /// Set for Command-E exports. The standalone catalog chooser uses its own history.
    var batchID: UUID?
    @ObservationIgnored var afterVerification: (@MainActor () -> Void)?

    init(tabID: UUID, window: ReviewWindow, source: FolderLease, captures: [PhotoCapture], files: ExternalEditorFiles,
         preferredName: String? = nil, inventory: CatalogInventory? = nil) {
        self.tabID = tabID
        self.window = window
        self.source = source
        self.preferredName = preferredName
        reviewedCaptures = captures
        let matches = captures.map { ($0, files.files(for: $0)) }.filter { !$0.1.isEmpty }
        self.captures = matches.map(\.0)
        originals = matches.flatMap(\.1)
        unmatchedCount = captures.count - matches.count
        let inventory = inventory ?? CatalogInventory(source.url)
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

    var unmatchedMessage: String {
        switch unmatchedCount {
        case 0: ""
        case 1: " One selected photo has no matching files."
        default: " \(unmatchedCount) selected photos have no matching files."
        }
    }
}

extension Workspace {
    var canBeginCaptureOneCatalog: Bool { canBeginCaptureOneCatalog(in: activeReviewMode) }

    func canBeginCaptureOneCatalog(in mode: ReviewMode) -> Bool {
        canBeginCaptureOneCatalog(for: selection(in: mode))
    }

    func canBeginCaptureOneCatalog(for captures: [PhotoCapture]) -> Bool {
        !isQuitting && !hasReviewModal && !transferReconnectIsKey && transferCommitTask == nil
            && activeTab?.canWrite == true && canOpenHandoff && !captures.isEmpty
            && captures.allSatisfy { deliveryHandoffBlock(for: $0) == nil }
    }

    func beginCaptureOneCatalog() { beginCaptureOneCatalog(in: activeReviewMode) }

    func beginCaptureOneCatalog(in mode: ReviewMode) {
        guard canBeginCaptureOneCatalog(in: mode), let tab = activeTab else { return }
        do {
            try presentCaptureOneCatalog(tab: tab, window: mode == .grid ? .contactSheet : .preview,
                                         captures: tab.selectedCaptures(in: mode),
                                         files: externalEditorFiles(for: .captureOne))
        } catch { notice = error.localizedDescription }
    }

    func presentCaptureOneCatalog(tab: ReviewTab, window: ReviewWindow, captures: [PhotoCapture],
                                  files: ExternalEditorFiles, preferredName: String? = nil) throws {
        let request = CaptureOneCatalogRequest(
            tabID: tab.id, window: window, source: tab.lease, captures: captures, files: files, preferredName: preferredName
        )
        guard !request.originals.isEmpty else {
            throw HandoffAdmissionError(reason: "There are no files matching \(files.title) in the photos you chose.")
        }
        catalogDelivery.request = request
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
        guard !isQuitting, catalogDelivery.status == nil else { return nil }
        guard let name = request.catalogName else {
            notice = "Enter a catalog name without slashes, colons, leading periods, or control characters."
            catalogDelivery.request = nil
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
        guard !isQuitting, catalogDelivery.status == nil else { return nil }
        guard request.existingCatalogs.contains(catalog), CaptureOneCatalogRequest.isAvailableCatalog(catalog) else {
            notice = "The selected Capture One catalog is unavailable. Reopen Open Selects in Capture One to choose again."
            catalogDelivery.request = nil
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
        guard dialog == nil, !runningTransfer,
              !exports.isWorking, transferCommitTask == nil, let tab = activeTab,
              tab.id == request.tabID, tab.lease === request.source,
              tab.canReviewPhotos, tab.canWrite, !tab.isLoading else {
            notice = "The source folder or another job changed. Reopen Open Selects in Capture One to try again."
            catalogDelivery.request = nil
            return nil
        }
        if let changed = request.reviewedCaptures.first(where: { tab.byID[$0.id] != $0 }) {
            notice = CaptureOneSelectionChanged(filename: changed.filename).localizedDescription
            catalogDelivery.request = nil
            return nil
        }
        let originals = request.originals
        let originalURLs = originals.map(\.url)
        let pathComparison: String.CompareOptions = PhotoLibrary.caseSensitiveNames(at: request.source.url) ? [] : .caseInsensitive
        let catalogPath = CaptureOneCatalog.canonicalPath(catalog)
        // An Export reads the current catalog's exact referenced paths before adding
        // anything. Only the standalone catalog chooser supports legacy job resumption.
        let pending = captureOneCatalogReceipts.values.filter {
            request.batchID == nil && $0.batchID == nil && $0.phase != .verified
                && CaptureOneCatalog.canonicalPath($0.catalog).compare(catalogPath, options: pathComparison) == .orderedSame
        }
        if !pending.isEmpty && (!addingToExisting || pending.contains(where: { !$0.canRetryImport })) {
            notice = "This catalog has a previous handoff to check."
            catalogDelivery.request = nil
            return nil
        }
        let selection = Set(originalURLs.map(CaptureOneCatalog.canonicalPath))
        let retry = pending.first { Set($0.originals.map(CaptureOneCatalog.canonicalPath)) == selection }
        do {
            try admitHandoff(request.captures)
        } catch {
            notice = error.localizedDescription
            catalogDelivery.request = nil
            return nil
        }

        let destination = catalog.path
        let jobID = retry?.id ?? UUID()
        let startedAt = retry?.startedAt ?? .now
        let groups = request.reviewedCaptures
        catalogDelivery.status = JobStatus(
            id: jobID, workflow: .captureOneCatalog, phase: .running,
            destination: destination, message: "Checking \(request.selectionLabel)."
        )
        catalogDelivery.request = nil
        let catalogName = catalog.deletingPathExtension().lastPathComponent
        let action = addingToExisting
            ? "Adding \(request.selectionLabel) to “\(catalogName)”."
            : "Creating “\(catalogName)” with \(request.selectionLabel)."
        recordJobLog(jobID: jobID, workflow: .captureOneCatalog, step: retry == nil ? "Started" : "Retrying",
                     message: action, affectedPath: destination)

        let lease = request.source
        let count = originals.count
        let hadPriorReceipt = retry != nil
        catalogDelivery.stage = .preflight
        let folderBookmark = try? lease.bookmarkData(readOnly: true)
        let pendingReceipt = CaptureOneCatalogReceipt(
            id: jobID, catalog: catalog, originals: originalURLs,
            folderBookmark: retry?.folderBookmark ?? folderBookmark, startedAt: startedAt,
            allowOtherImages: addingToExisting ? true : nil, batchID: request.batchID ?? retry?.batchID
        )
        let task = Task {
            let attempt = CaptureOneAttemptState(recorded: hadPriorReceipt)
            var verifiedImport = false
            defer {
                withExtendedLifetime(lease) {}
                finishCaptureOneTask(jobID)
                let next = request.afterVerification
                request.afterVerification = nil
                if verifiedImport && !Task.isCancelled && !isQuitting { next?() }
            }
            let recordStage: @MainActor (CaptureOneSubmissionStage) async throws -> Void = { stage in
                try Task.checkCancellation()
                if !attempt.recorded || (stage == .importSubmitted && self.captureOneCatalogReceipts[jobID] != pendingReceipt) {
                    try await self.saveCaptureOneReceipt(pendingReceipt, id: jobID)
                    attempt.recorded = true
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
                    try CaptureOneSelectionValidation.changedCapture(in: groups, originals: originals)
                }
                if let changed = try await check.value {
                    throw CaptureOneSelectionChanged(filename: changed.filename)
                }
                try Task.checkCancellation()
                let completedCatalog = try await handoff(originalURLs) { stage in
                    try await recordStage(stage)
                }
                try Task.checkCancellation()
                var verified = pendingReceipt
                verified.phase = .verified
                try await saveCaptureOneReceipt(verified, id: jobID)
                verifiedImport = true
                let result: String
                if addingToExisting {
                    result = "Verified \(request.selectionLabel) in the catalog by reference."
                } else if count == request.captures.count {
                    result = count == 1 ? "1 photo added by reference." : "\(count) photos added by reference."
                } else {
                    result = "\(count) originals added by reference."
                }
                showJobOutcome(JobStatus(id: jobID, workflow: .captureOneCatalog, phase: .done,
                                         destination: completedCatalog.path, message: result + request.unmatchedMessage))
            } catch {
                guard !Task.isCancelled else { return }
                await reportCaptureOneError(error, jobID: jobID, catalog: catalog, duringVerification: false,
                                            updateReceipt: attempt.recorded, hadPriorReceipt: hadPriorReceipt)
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
        guard canCheckCaptureOneResult, let receipt = captureOneCatalogReceipts[id], receipt.batchID == nil, receipt.phase != .verified else {
            return nil
        }
        catalogDelivery.status = JobStatus(
            id: id, workflow: .captureOneCatalog, phase: .checking, destination: receipt.catalog.path,
            message: "Checking the catalog against the original selection."
        )
        let task = Task {
            defer { finishCaptureOneTask(id) }
            do {
                let folder = receipt.catalog.deletingLastPathComponent()
                let lease = try captureOneVerificationLease(for: receipt, folder: folder)
                defer { withExtendedLifetime(lease) {} }
                try Task.checkCancellation()
                let catalog = try await checkCatalog(receipt.catalog, receipt.originals, receipt.allowOtherImages == true)
                try Task.checkCancellation()
                try updateCaptureOneReceipt(id, phase: .verified, detail: nil)
                showJobOutcome(JobStatus(
                    id: id, workflow: .captureOneCatalog, phase: .done, destination: catalog.path,
                    message: "Verified \(receipt.originals.count) original files in the catalog."
                ))
            } catch {
                guard !Task.isCancelled else { return }
                await reportCaptureOneError(error, jobID: id, catalog: receipt.catalog, duringVerification: true)
            }
        }
        catalogDelivery.task = task
        return task
    }

    func endCaptureOneWaitForQuit() async {
        guard let status = catalogDelivery.status, let task = catalogDelivery.task else { return }
        let stage = catalogDelivery.stage
        task.cancel()
        finishCaptureOneTask(status.id)
        if status.phase == .checking || stage != .preflight {
            let message: String
            switch (status.phase == .checking, stage) {
            case (true, _):
                message = "Stopped checking the catalog."
            case (false, .importSubmitted):
                message = "Stopped waiting for verification. Capture One may continue importing."
            case (false, .creatingCatalog):
                let target = status.destination ?? "the Capture One catalog"
                message = "The app stopped while Capture One may have been creating \(target)."
            case (false, .preflight):
                message = ""
            }
            let detail = updateCaptureOneReceiptOrAppendError(status.id, phase: .awaitingVerification, detail: message)
            showJobOutcome(JobStatus(id: status.id, workflow: .captureOneCatalog, phase: .awaitingVerification,
                                     destination: status.destination, message: detail))
        } else {
            let message = "The handoff stopped before the app contacted Capture One."
            showJobOutcome(JobStatus(id: status.id, workflow: .captureOneCatalog, phase: .stopped,
                                     destination: status.destination, message: message))
        }
    }

    private func finishCaptureOneTask(_ id: UUID) {
        guard catalogDelivery.status?.id == id else { return }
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
        await operations?.setCaptureOneProtectedSources(Set(receipts.values.flatMap(\.originals)))
    }

    private func writeCaptureOneReceipts(_ receipts: [UUID: CaptureOneCatalogReceipt]) throws {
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
        receipt.phase = phase == .awaitingVerification && (canRetry || receipt.batchID != nil) ? .needsAttention : phase
        receipt.importNotSubmitted = receipt.batchID == nil && receipt.phase == .needsAttention && canRetry ? true : nil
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
        _ error: Error, jobID: UUID, catalog: URL, duringVerification: Bool,
        updateReceipt: Bool = true, hadPriorReceipt: Bool = false
    ) async {
        var detail = error.localizedDescription
        let phase: JobStatus.Phase
        if error is CaptureOneVerificationPending {
            phase = captureOneCatalogReceipts[jobID]?.batchID == nil ? .awaitingVerification : .needsAttention
            if updateReceipt {
                detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .awaitingVerification, detail: detail)
            }
        } else if error is CaptureOneHandoffNotStarted {
            phase = .needsAttention
            if hadPriorReceipt {
                detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .needsAttention, detail: detail)
            } else if captureOneCatalogReceipts[jobID] != nil {
                do { try await saveCaptureOneReceipt(nil, id: jobID) }
                catch { detail += " \(error.localizedDescription)" }
            }
        } else {
            phase = .needsAttention
            if updateReceipt {
                if duringVerification || hadPriorReceipt || FileManager.default.fileExists(atPath: catalog.path) {
                    detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .needsAttention, detail: detail,
                                                                  importNotSubmitted: error is CaptureOneImportNotSubmitted)
                } else if captureOneCatalogReceipts[jobID] != nil {
                    do { try await saveCaptureOneReceipt(nil, id: jobID) }
                    catch { detail += " \(error.localizedDescription)" }
                }
            }
        }
        guard catalogDelivery.status?.id == jobID, !Task.isCancelled else { return }
        showJobOutcome(JobStatus(id: jobID, workflow: .captureOneCatalog, phase: phase,
                                 destination: catalog.path, message: detail))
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

@MainActor
private final class CaptureOneAttemptState {
    var recorded: Bool

    init(recorded: Bool) {
        self.recorded = recorded
    }
}
