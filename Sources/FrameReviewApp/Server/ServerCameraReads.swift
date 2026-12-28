import FrameReviewCore
import Foundation

struct ServerCameraReads {
    struct Entry {
        let source: PhotoFile
        let facts: RemoteCameraFacts
    }

    var recent: [Entry] = []
    // Retain a folder's facts only while a sort needs them. Each key has at most one source.
    var sorted: [String: Entry] = [:]

    func lookup(_ key: String, source: PhotoFile) -> RemoteCameraFacts? {
        if let entry = sorted[key], entry.source == source { return entry.facts }
        return recent.first { $0.source == source }?.facts
    }
}

extension ServerReview {
    func cameraInfo(for request: MetadataReadCache.CameraRequest) async -> CaptureInfo {
        let file = request.source
        let key = file.url.deletingLastPathComponent().lastPathComponent
        let token = generation
        guard request.leaseID == ObjectIdentifier(tab.lease), tab.byID[key]?.primary == file,
              supportsCameraInfo, connected, !loading, let row = rows[key] else { return .empty }
        let facts: RemoteCameraFacts
        if let cached = cameraReads.lookup(key, source: file) {
            facts = cached
        } else {
            do {
                try await Task.sleep(for: .milliseconds(65))
                guard generation == token, rows[key] == row else { return .empty }
                if let cached = cameraReads.lookup(key, source: file) {
                    facts = cached
                } else {
                    let response = try await cameraBatch([row.id], preferJPEG: false)
                    guard !Task.isCancelled, generation == token, rows[key] == row,
                          let value = response[row.id] else { return .empty }
                    facts = value
                }
            } catch { return .empty }
        }
        cameraReads.recent.removeAll { $0.source == file }
        cameraReads.recent.insert(.init(source: file, facts: facts), at: 0)
        if cameraReads.recent.count > 2 { cameraReads.recent.removeLast() }
        return .remote(file.bytes, facts: facts)
    }

    /// Use the same primary or paired member as the local sort. Yield the connection
    /// between small batches so a new focus, a preview or a save gets a turn.
    func sortCameraFacts(_ photos: [PhotoCapture], sort: ReviewCustomSort? = nil) async throws -> [String: RemoteCameraFacts] {
        let token = generation
        var result = [String: RemoteCameraFacts]()
        for start in stride(from: 0, to: photos.count, by: 12) {
            try Task.checkCancellation()
            guard token == generation, connected, !loading else { throw CancellationError() }
            var batch: [(key: String, row: RemotePhoto, source: PhotoFile)] = []
            for photo in photos[start..<min(start + 12, photos.count)] {
                guard let row = rows[photo.id], tab.byID[photo.id]?.files == photo.files else { continue }
                let source = sort?.imageFactsSource(for: photo) ?? photo.primary
                if let facts = cameraReads.lookup(photo.id, source: source) {
                    result[photo.id] = facts
                } else {
                    batch.append((photo.id, row, source))
                }
            }
            guard !batch.isEmpty else { continue }
            let response = try await cameraBatch(batch.map(\.row.id), preferJPEG: sort?.prefersPairedJPEG == true)
            try Task.checkCancellation()
            for (key, row, source) in batch where rows[key] == row {
                if let facts = response[row.id] {
                    cameraReads.sorted[key] = .init(source: source, facts: facts)
                    result[key] = facts
                }
            }
            await Task.yield()
        }
        return result
    }

    func synchronizeCaptureDates() {
        guard tab.sort == .captured else {
            tab.dateTask?.cancel()
            tab.dateTask = nil
            if tab.sort != .custom { cameraReads.sorted.removeAll() }
            return
        }
        guard connected, !loading, queued == 0, tab.dateTask == nil else { return }
        guard supportsCameraInfo else {
            tab.sort = .filename
            workspace?.notice = "Update Slug Server to sort by capture time. Sorting by filename."
            return
        }
        let pending = tab.captures.filter { tab.datedRevisions[$0.id] != $0.primary.revision }
        guard !pending.isEmpty else { return }
        let token = generation
        tab.dateTask = Task(priority: .utility) { [weak self, weak tab] in
            guard let self, let tab else { return }
            defer { if !Task.isCancelled { tab.dateTask = nil } }
            guard let facts = try? await sortCameraFacts(pending) else { return }
            let dates = await Self.captureDates(pending, facts: facts)
            guard !Task.isCancelled, token == generation, self.tab === tab, tab.sort == .captured,
                  let workspace, workspace.activeTab === tab else { return }
            let previousFocus = tab.focus
            for photo in pending where tab.byID[photo.id]?.primary == photo.primary {
                tab.dates[photo.id] = dates[photo.id]
                tab.datedRevisions[photo.id] = photo.primary.revision
            }
            tab.dateTask = nil
            workspace.updateVisible(in: tab)
            let restored = workspace.resolveReviewPosition(in: tab)
            if restored || tab.focus != previousFocus { workspace.loadFocusedMetadata() }
        }
    }

    @concurrent nonisolated private static func captureDates(
        _ photos: [PhotoCapture], facts: [String: RemoteCameraFacts]
    ) async -> [String: Date] {
        PhotoLibrary.captureDates(for: photos, camera: facts)
    }
}
