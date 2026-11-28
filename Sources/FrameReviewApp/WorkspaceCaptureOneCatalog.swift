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
    var name: String

    init(tabID: UUID, window: ReviewWindow, source: FolderLease, captures: [PhotoCapture], files: ExternalEditorFiles) {
        self.tabID = tabID
        self.window = window
        self.source = source
        reviewedCaptures = captures
        let matches = captures.map { ($0, files.files(for: $0)) }.filter { !$0.1.isEmpty }
        self.captures = matches.map(\.0)
        originals = matches.flatMap(\.1)
        unmatchedCount = captures.count - matches.count
        let folderName = source.url.lastPathComponent
        let proposedName = "\(folderName) Selects"
        name = Self.validName(proposedName) ? proposedName : "Selects"
    }

    var catalogName: String? {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".cocatalog") {
            name = String(name.dropLast(".cocatalog".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Self.validName(name) ? name : nil
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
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
    var canBeginCaptureOneCatalog: Bool {
        !isQuitting && !hasReviewModal && !transferReconnectIsKey && transferCommitTask == nil
            && activeTab?.canWrite == true && canHandoff
    }

    func beginCaptureOneCatalog() {
        guard canBeginCaptureOneCatalog, let tab = activeTab else { return }
        let files = externalEditorFiles(for: .captureOne)
        let request = CaptureOneCatalogRequest(
            tabID: tab.id, window: keyReviewWindow, source: tab.lease, captures: currentSelection, files: files
        )
        guard !request.originals.isEmpty else {
            notice = "There are no files matching \(files.title) in the photos you chose."
            return
        }
        captureOneCatalogRequest = request
    }

    @discardableResult
    func createCaptureOneCatalog(
        _ request: CaptureOneCatalogRequest,
        using createCatalog: @escaping @MainActor (String, URL, [URL]) async throws -> URL = CaptureOneCatalog.create
    ) -> Task<Void, Never>? {
        guard !isQuitting, captureOneCatalogStatus == nil else { return nil }
        guard let name = request.catalogName else {
            notice = "Enter a catalog name without slashes, colons, leading periods, or control characters."
            captureOneCatalogRequest = nil
            return nil
        }
        guard dialog == nil, !runningTransfer,
              !exports.isWorking, transferCommitTask == nil, let tab = activeTab,
              tab.id == request.tabID, tab.lease === request.source,
              tab.canReviewPhotos, tab.canWrite, !tab.isLoading else {
            notice = "The source folder or another job changed. Reopen Open Selects in Capture One to try again."
            captureOneCatalogRequest = nil
            return nil
        }
        if let changed = request.reviewedCaptures.first(where: { tab.byID[$0.id] != $0 }) {
            notice = CaptureOneSelectionChanged(filename: changed.filename).localizedDescription
            captureOneCatalogRequest = nil
            return nil
        }
        let folder = request.source.url
        let catalog = folder.appendingPathComponent(name + ".cocatalog", isDirectory: true)
        let pathComparison: String.CompareOptions = PhotoLibrary.caseSensitiveNames(at: folder) ? [] : .caseInsensitive
        if captureOneCatalogReceipts.values.contains(where: {
            $0.phase != .verified && $0.catalog.path.compare(catalog.path, options: pathComparison) == .orderedSame
        }) {
            notice = "This catalog has a previous handoff to check. Use Check Result in the Log."
            captureOneCatalogRequest = nil
            return nil
        }
        do {
            try admitHandoff(request.captures)
        } catch {
            notice = error.localizedDescription
            captureOneCatalogRequest = nil
            return nil
        }

        let destination = catalog.path
        let jobID = UUID()
        let originals = request.originals
        let groups = request.reviewedCaptures
        captureOneCatalogStatus = JobStatus(
            id: jobID, workflow: .captureOneCatalog, phase: .running,
            destination: destination, message: "Checking \(request.selectionLabel) before creating the catalog."
        )
        captureOneCatalogRequest = nil
        recordJobLog(jobID: jobID, workflow: .captureOneCatalog, step: "Started",
                     message: "Creating “\(name)” with \(request.selectionLabel).", affectedPath: destination)

        let lease = request.source
        let count = originals.count
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                finishCaptureOneTask(jobID)
            }
            do {
                let check = Task.detached(priority: .utility) {
                    try CaptureOneSelectionValidation.changedCapture(in: groups, originals: originals)
                }
                if let changed = try await check.value {
                    throw CaptureOneSelectionChanged(filename: changed.filename)
                }
                try Task.checkCancellation()
                let receipt = CaptureOneCatalogReceipt(
                    id: jobID, catalog: catalog, originals: originals.map(\.url),
                    folderBookmark: try? lease.bookmarkData(readOnly: true), startedAt: .now
                )
                try await saveCaptureOneReceipt(receipt, id: jobID)
                try Task.checkCancellation()
                captureOneCatalogSubmitted = true
                captureOneCatalogStatus?.message = "Adding \(request.selectionLabel) by reference."
                let createdCatalog = try await createCatalog(name, folder, receipt.originals)
                try Task.checkCancellation()
                try updateCaptureOneReceipt(jobID, phase: .verified, detail: nil)
                let result: String
                if count == request.captures.count {
                    result = count == 1 ? "1 photo added by reference." : "\(count) photos added by reference."
                } else {
                    result = "\(count) originals added by reference."
                }
                showJobOutcome(JobStatus(id: jobID, workflow: .captureOneCatalog, phase: .done,
                                         destination: createdCatalog.path, message: result + request.unmatchedMessage))
            } catch {
                guard !Task.isCancelled else { return }
                await reportCaptureOneError(error, jobID: jobID, catalog: catalog, duringVerification: false)
            }
        }
        captureOneCatalogTask = task
        return task
    }

    var canCheckCaptureOneResult: Bool {
        !isQuitting && captureOneCatalogStatus == nil && dialog == nil && !hasReviewModal
            && !runningTransfer && transferCommitTask == nil && !exports.isWorking
    }

    @discardableResult
    func checkCaptureOneResult(
        _ id: UUID,
        using checkCatalog: @escaping @MainActor (URL, [URL]) async throws -> URL = CaptureOneCatalog.check
    ) -> Task<Void, Never>? {
        guard canCheckCaptureOneResult, let receipt = captureOneCatalogReceipts[id], receipt.phase != .verified else {
            return nil
        }
        captureOneCatalogStatus = JobStatus(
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
                let catalog = try await checkCatalog(receipt.catalog, receipt.originals)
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
        captureOneCatalogTask = task
        return task
    }

    func endCaptureOneWaitForQuit() async {
        guard let status = captureOneCatalogStatus, let task = captureOneCatalogTask else { return }
        let submitted = captureOneCatalogSubmitted
        task.cancel()
        finishCaptureOneTask(status.id)
        if submitted || status.phase == .checking {
            let message = submitted
                ? "Frame Review stopped waiting for verification. Capture One may continue importing. Use Check Result in the Log."
                : "Frame Review stopped checking the catalog. Use Check Result in the Log."
            let detail = updateCaptureOneReceiptOrAppendError(status.id, phase: .awaitingVerification, detail: message)
            showJobOutcome(JobStatus(id: status.id, workflow: .captureOneCatalog, phase: .awaitingVerification,
                                     destination: status.destination, message: detail))
        } else {
            var message = "The Capture One handoff stopped before Frame Review contacted Capture One."
            if captureOneCatalogReceipts[status.id] != nil {
                do { try await saveCaptureOneReceipt(nil, id: status.id) }
                catch { message += " \(error.localizedDescription)" }
            }
            showJobOutcome(JobStatus(id: status.id, workflow: .captureOneCatalog, phase: .stopped,
                                     destination: status.destination, message: message))
        }
    }

    private func finishCaptureOneTask(_ id: UUID) {
        guard captureOneCatalogStatus?.id == id else { return }
        releaseHandoffAdmission()
        captureOneCatalogStatus = nil
        captureOneCatalogSubmitted = false
        captureOneCatalogTask = nil
        startQueuedAutoIngest()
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
            captureOneCatalogReceipts = receipts
        } catch let error as CaptureOneReceiptWriteError {
            throw error
        } catch {
            throw CaptureOneReceiptWriteError(detail: error.localizedDescription)
        }
    }

    private func updateCaptureOneReceipt(_ id: UUID, phase: CaptureOneCatalogReceipt.Phase, detail: String?) throws {
        guard var receipt = captureOneCatalogReceipts[id] else { return }
        receipt.phase = phase
        receipt.detail = detail
        var receipts = captureOneCatalogReceipts
        receipts[id] = receipt
        try writeCaptureOneReceipts(receipts)
    }

    private func updateCaptureOneReceiptOrAppendError(
        _ id: UUID, phase: CaptureOneCatalogReceipt.Phase, detail: String
    ) -> String {
        do {
            try updateCaptureOneReceipt(id, phase: phase, detail: detail)
            return detail
        } catch {
            return "\(detail) \(error.localizedDescription)"
        }
    }

    private func reportCaptureOneError(_ error: Error, jobID: UUID, catalog: URL, duringVerification: Bool) async {
        var detail = error.localizedDescription
        let phase: JobStatus.Phase
        if error is CaptureOneVerificationPending {
            phase = .awaitingVerification
            detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .awaitingVerification, detail: detail)
        } else {
            phase = .needsAttention
            if duringVerification || FileManager.default.fileExists(atPath: catalog.path) {
                detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .needsAttention, detail: detail)
            } else if captureOneCatalogReceipts[jobID] != nil {
                do { try await saveCaptureOneReceipt(nil, id: jobID) }
                catch { detail += " \(error.localizedDescription)" }
            }
        }
        guard captureOneCatalogStatus?.id == jobID, !Task.isCancelled else { return }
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
