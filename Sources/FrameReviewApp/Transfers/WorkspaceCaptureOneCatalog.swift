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
        let folderEntries = (try? FileManager.default.contentsOfDirectory(
            at: source.url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        )) ?? []
        existingCatalogs = folderEntries.filter(Self.isAvailableCatalog).map {
            source.url.appendingPathComponent($0.lastPathComponent, isDirectory: true)
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let folderName = source.url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = Self.validName(folderName) ? folderName : "Catalog"
        let existingNames = Set(folderEntries.map { $0.lastPathComponent.lowercased() })
        var availableName = baseName
        var suffix = 2
        while existingNames.contains(availableName.lowercased() + ".cocatalog") {
            availableName = "\(baseName) \(suffix)"
            suffix += 1
        }
        name = availableName
    }

    var defaultExistingCatalog: URL? {
        let folderName = source.url.lastPathComponent
        return existingCatalogs.first { $0.deletingPathExtension().lastPathComponent == folderName } ?? existingCatalogs.first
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
        let pending = captureOneCatalogReceipts.values.filter {
            $0.phase != .verified
                && CaptureOneCatalog.canonicalPath($0.catalog).compare(catalogPath, options: pathComparison) == .orderedSame
        }
        if !pending.isEmpty && (!addingToExisting || pending.contains(where: { !$0.canRetryImport })) {
            notice = "This catalog has a previous handoff to check. Use Check Result in the Log."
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
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                finishCaptureOneTask(jobID)
            }
            @MainActor func receipt(phase: CaptureOneCatalogReceipt.Phase) -> CaptureOneCatalogReceipt {
                let existing = captureOneCatalogReceipts[jobID]
                return CaptureOneCatalogReceipt(
                    id: jobID, catalog: catalog, originals: originalURLs,
                    folderBookmark: existing?.folderBookmark ?? folderBookmark, startedAt: startedAt,
                    phase: phase, allowOtherImages: addingToExisting || existing?.allowOtherImages == true ? true : nil
                )
            }
            let recordStage: @MainActor (CaptureOneSubmissionStage) async throws -> Void = { stage in
                try Task.checkCancellation()
                // Persist a fresh verification state before any import, including a retry.
                if stage == .importSubmitted || self.captureOneCatalogReceipts[jobID] == nil {
                    try await self.saveCaptureOneReceipt(receipt(phase: .awaitingVerification), id: jobID)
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
                if captureOneCatalogReceipts[jobID] == nil {
                    // Add can verify that the catalog already references every original.
                    try await saveCaptureOneReceipt(receipt(phase: .verified), id: jobID)
                    try Task.checkCancellation()
                } else {
                    try updateCaptureOneReceipt(jobID, phase: .verified, detail: nil)
                }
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
                                            hadPriorReceipt: hadPriorReceipt)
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
        guard canCheckCaptureOneResult, let receipt = captureOneCatalogReceipts[id], receipt.phase != .verified else {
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
                message = "Frame Review stopped checking the catalog. Use Check Result in the Log."
            case (false, .importSubmitted):
                message = "Frame Review stopped waiting for verification. Capture One may continue importing. Use Check Result in the Log."
            case (false, .creatingCatalog):
                let target = status.destination ?? "the Capture One catalog"
                message = "Frame Review stopped while Capture One may have been creating \(target). Use Check Result in the Log."
            case (false, .preflight):
                message = ""
            }
            let detail = updateCaptureOneReceiptOrAppendError(status.id, phase: .awaitingVerification, detail: message)
            showJobOutcome(JobStatus(id: status.id, workflow: .captureOneCatalog, phase: .awaitingVerification,
                                     destination: status.destination, message: detail))
        } else {
            let message = "The Capture One handoff stopped before Frame Review contacted Capture One."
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
        receipt.importNotSubmitted = phase != .verified && canRetry ? true : nil
        receipt.phase = phase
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
        hadPriorReceipt: Bool = false
    ) async {
        var detail = error.localizedDescription
        let phase: JobStatus.Phase
        let hasReceipt = captureOneCatalogReceipts[jobID] != nil
        if error is CaptureOneVerificationPending, hasReceipt {
            phase = .awaitingVerification
            detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .awaitingVerification, detail: detail)
        } else if error is CaptureOneHandoffNotStarted {
            phase = .needsAttention
            if hadPriorReceipt {
                detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .needsAttention, detail: detail)
            } else if hasReceipt {
                do { try await saveCaptureOneReceipt(nil, id: jobID) }
                catch { detail += " \(error.localizedDescription)" }
            }
        } else {
            phase = .needsAttention
            if hasReceipt {
                if duringVerification || hadPriorReceipt || catalogDelivery.stage == .importSubmitted
                    || FileManager.default.fileExists(atPath: catalog.path) {
                    detail = updateCaptureOneReceiptOrAppendError(jobID, phase: .needsAttention, detail: detail,
                                                                  importNotSubmitted: error is CaptureOneImportNotSubmitted)
                } else {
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
