import Foundation
import FrameReviewCore
import os

enum MetadataEmbeddingFormat: String, CaseIterable {
    case jpeg = "JPEG"
    case dng = "DNG"
    case arw = "Sony ARW"
    case cr3 = "Canon CR3"
    case nef = "Nikon NEF"

    var commandTitle: String { "Embed Saved Metadata in \(rawValue)s…" }
    var confirmationTitle: String { "Embed Saved Metadata in \(rawValue)s?" }

    func member(of capture: PhotoCapture) -> PhotoFile? {
        if self == .jpeg {
            guard let file = capture.raster, ["jpg", "jpeg"].contains(file.url.pathExtension.lowercased()) else { return nil }
            return file
        }
        let file = capture.primary
        guard file.kind == .raw else { return nil }
        return switch (self, file.url.pathExtension.lowercased()) {
        case (.dng, "dng"), (.arw, "arw"), (.cr3, "cr3"), (.nef, "nef"): file
        default: nil
        }
    }
}

struct MetadataEmbeddingRequest {
    let format: MetadataEmbeddingFormat
    let tabID: UUID
    let window: ReviewWindow
    let selectionIDs: [String]
    let captures: [PhotoCapture]

    var scopeText: String {
        let count = captures.count
        let scope = "Write saved ratings, color labels, and editorial metadata into \(count) selected \(format.rawValue)\(count == 1 ? "" : "s")."
        let skipped = selectionIDs.count - count
        let remaining = skipped > 0 ? " \(skipped) selected frame\(skipped == 1 ? " has" : "s have") no \(format.rawValue)." : ""
        let compatibility = switch format {
        case .arw: " Each ARW must use a verified Sony camera layout."
        case .cr3: " Each CR3 must use a verified EOS R or EOS R6 Mark III layout."
        case .nef: " Each NEF must have an existing writable XMP packet in a verified Nikon camera layout."
        default: ""
        }
        return scope + compatibility + remaining + " The XMP sidecars stay with the photos."
    }
}

struct MetadataEmbeddingProgress {
    let tabID: UUID
    let taskID: String
    let format: MetadataEmbeddingFormat
    var processed: Int
    let total: Int
}

struct MetadataEmbeddingRefresh {
    let staged = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
    var deferredTabs: Set<UUID> = []
}

extension Workspace {
    func canEmbedMetadata(in format: MetadataEmbeddingFormat) -> Bool {
        guard let tab = activeTab, !tab.isLoading, tab.canWrite, !runningTransfer,
              metadataEmbeddingProgress == nil else { return false }
        var found = false
        for id in tab.selection where tab.position[id] != nil {
            guard let capture = tab.byID[id], format.member(of: capture) != nil else { continue }
            guard canEmbedMetadata(for: capture, in: tab) else { return false }
            found = true
        }
        return found
    }

    func requestMetadataEmbedding(in format: MetadataEmbeddingFormat) {
        guard canEmbedMetadata(in: format), !hasReviewModal, let tab = activeTab else { return }
        let selection = currentSelection
        let window = keyReviewWindow
        if window == .contactSheet && contactSheetWindow?.isVisible != true { showGrid() }
        metadataEmbeddingRequest = MetadataEmbeddingRequest(
            format: format, tabID: tab.id, window: window, selectionIDs: selection.map(\.id),
            captures: selection.filter { format.member(of: $0) != nil }
        )
    }

    @discardableResult
    func embedMetadata(_ request: MetadataEmbeddingRequest) -> Task<Void, Never>? {
        guard canEmbedMetadata(in: request.format), let tab = activeTab, tab.id == request.tabID,
              currentSelection.map(\.id) == request.selectionIDs,
              request.captures.allSatisfy({ tab.byID[$0.id] == $0 }) else {
            metadataEmbeddingRequest = nil
            notice = "The selected files changed. Review the selection and reopen the Embed Saved Metadata command."
            return nil
        }
        let lease = tab.lease
        let ids = request.captures.map(\.id)
        guard let taskID = ids.first else { return nil }
        metadataPending.formUnion(ids)
        for id in ids { metadataWriteGeneration[id, default: 0] += 1 }
        metadataEmbeddingProgress = MetadataEmbeddingProgress(
            tabID: tab.id, taskID: taskID, format: request.format, processed: 0, total: ids.count
        )
        metadataEmbeddingRequest = nil
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataEmbeddingProgress = nil
                focusedMetadataWrites.removeValue(forKey: taskID)
                metadataPending.subtract(ids)
                loadFocusedMetadata()
            }
            var written = 0
            var unchanged = 0
            var failures: [String] = []
            await prepareArrangementForEmbedding(in: tab, lease: lease)
            for capture in request.captures {
                guard !Task.isCancelled else { break }
                guard let file = request.format.member(of: capture) else { continue }
                do {
                    let updated = try await embedSavedMetadata(from: capture, in: file, tab: tab, lease: lease)
                    if updated == file {
                        unchanged += 1
                    } else {
                        written += 1
                        setMetadataDraft(nil, for: capture.id)
                        draftVersions.removeValue(forKey: capture.id)
                        ratingVersions.removeValue(forKey: capture.id)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    failures.append("\(file.url.lastPathComponent). \(error.localizedDescription)")
                }
                metadataEmbeddingProgress?.processed += 1
            }
            if (written > 0 || !failures.isEmpty), tab.lease === lease, tabs.contains(where: { $0 === tab }) {
                scan(tab)
                // A folder scan already in progress can schedule the current scan when it finishes.
                await tab.scanTask?.value
                await tab.scanTask?.value
            }
            let stopped = (metadataEmbeddingProgress?.processed ?? 0) < ids.count
            if stopped, written == 0, failures.isEmpty { return }
            let noun = request.format.rawValue + (written == 1 ? "" : "s")
            let summary = "\(written) \(noun) updated, \(unchanged) unchanged, \(failures.count) couldn’t be updated."
            let result = stopped ? "Embedding stopped. " + summary : summary
            if !Task.isCancelled, contactSheetWindow?.isVisible != true, previewWindow?.isVisible != true { showGrid() }
            notice = failures.isEmpty ? result : result + "\n\n" + failures.prefix(8).joined(separator: "\n")
        }
        focusedMetadataWrites[taskID] = task
        return task
    }

    private func embedSavedMetadata(
        from capture: PhotoCapture, in file: PhotoFile, tab: ReviewTab, lease: FolderLease
    ) async throws -> PhotoFile {
        let sourceFiles = capture.files.filter { $0.kind.isImage && $0 != file }
        let refresh = MetadataEmbeddingRefresh()
        metadataEmbeddingRefresh = refresh
        defer {
            let deferredTabs = metadataEmbeddingRefresh?.deferredTabs ?? []
            metadataEmbeddingRefresh = nil
            for tab in tabs where deferredTabs.contains(tab.id) { scan(tab) }
        }
        let updated = try await embeddingMetadataWriter.embedSavedMetadata(
            from: capture.sidecar, in: file, sourceFiles: sourceFiles
        ) { [staged = refresh.staged] candidate in
            staged.withLock { $0 = candidate }
        }
        if let staged = refresh.staged.withLock({ $0 }) {
            media.promoteCachedRenditions(from: staged, to: updated)
            if staged.representsExchange(from: file, to: updated) {
                retainArrangementAfterEmbedding(original: file, published: updated, capture: capture, in: tab, lease: lease)
            }
        }
        return updated
    }

    func retainingStagedMetadataFile(in captures: [PhotoCapture], for tab: ReviewTab) -> [PhotoCapture]? {
        guard let staged = metadataEmbeddingRefresh?.staged.withLock({ $0 }) else { return nil }
        for index in captures.indices {
            let capture = captures[index]
            guard let previous = tab.byID[capture.id],
                  let prior = staged.retainingOriginal(in: capture, from: previous) else { continue }
            // Keep the last published member visible while all other changes enter the review normally.
            metadataEmbeddingRefresh?.deferredTabs.insert(tab.id)
            var visible = captures
            visible[index] = prior
            return visible
        }
        return nil
    }

    func cancelMetadataEmbedding(for tab: ReviewTab) {
        if let progress = metadataEmbeddingProgress, progress.tabID == tab.id {
            focusedMetadataWrites[progress.taskID]?.cancel()
        }
        if metadataEmbeddingRequest?.tabID == tab.id { metadataEmbeddingRequest = nil }
    }

    private func canEmbedMetadata(for capture: PhotoCapture, in tab: ReviewTab) -> Bool {
        canWriteMetadata(for: capture, in: tab) && !metadataPending.contains(capture.id)
            && drafts[capture.id]?.isDirty != true
    }
}
