import Foundation
import FrameReviewCore

/// Only the focused loader can publish a read. Replacing the two neighbors
/// cancels any unclaimed work, without creating drafts for passing photos.
@MainActor
final class MetadataReadCache {
    // A slow speculative read must not queue an unrelated focused read behind it.
    private let background = XMPStore(qos: .utility)
    private(set) var neighbors: [String: Read] = [:]

    @MainActor
    final class Read {
        private let capture: PhotoCapture
        private let generation: Int
        private let order: MetadataReadOrder
        private weak var lease: FolderLease?
        let pending: Task<XMPReviewMetadata, Error>

        fileprivate init(_ capture: PhotoCapture, lease: FolderLease, workspace: Workspace, reader: XMPStore) {
            self.capture = capture
            self.lease = lease
            generation = workspace.metadataSaves.generation(for: capture.id)
            order = workspace.preferences.metadataReadOrder
            pending = Task.immediate { [order] in
                defer { withExtendedLifetime(lease) {} }
                return try await reader.readReviewMetadata(for: capture, readOrder: order)
            }
        }

        deinit { pending.cancel() }

        fileprivate func matches(_ photo: PhotoCapture, lease: FolderLease, workspace: Workspace) -> Bool {
            capture == photo && self.lease === lease && order == workspace.preferences.metadataReadOrder
                && generation == workspace.metadataSaves.generation(for: photo.id)
        }

        func value() async -> XMPReviewMetadata? {
            let pending = pending
            // A speculative failure is a miss. Only the focused read can report an error.
            let result = await withTaskCancellationHandler {
                try? await pending.value
            } onCancel: { [pending] in
                pending.cancel()
            }
            return result?.sidecarWriteError == nil ? result : nil
        }
    }

    func clear() {
        neighbors.removeAll()
        recentCameraInfo.removeAll()
    }

    struct CameraRequest: Equatable {
        let source: PhotoFile
        let includeImageFacts: Bool
        let leaseID: ObjectIdentifier

        func covers(_ request: Self) -> Bool {
            source == request.source && leaseID == request.leaseID && (includeImageFacts || !request.includeImageFacts)
        }

        @concurrent func isCurrent() async -> Bool { source.isCurrent() }
    }

    // Camera facts are read only on demand. Keep the last two for backtracking.
    private var recentCameraInfo: [(request: CameraRequest, info: CaptureInfo)] = []

    func cameraInfo(for request: CameraRequest, lease: FolderLease) async -> CaptureInfo {
        guard request.leaseID == ObjectIdentifier(lease) else { return .empty }
        defer { withExtendedLifetime(lease) {} }
        if let hit = recentCameraInfo.first(where: { $0.request.covers(request) }) {
            return await request.isCurrent() ? hit.info : .empty
        }
        do { try await Task.sleep(for: .milliseconds(65)) } catch { return .empty }
        let info = await CaptureInfo.read(for: request.source.url, includeImageFacts: request.includeImageFacts)
        guard !Task.isCancelled, info != .empty, await request.isCurrent() else { return .empty }
        recentCameraInfo.removeAll { $0.request.source == request.source }
        recentCameraInfo.insert((request, info), at: 0)
        if recentCameraInfo.count > 2 { recentCameraInfo.removeLast() }
        return info
    }

    fileprivate func prepare(_ photos: [PhotoCapture], in tab: ReviewTab, workspace: Workspace) {
        var next: [String: Read] = [:]
        for photo in photos where !photo.hasAmbiguousCompanions && !workspace.marksStore.isWriting(photo.id)
            && !workspace.draftStore.hasDraft(for: photo.id) {
            next[photo.id] = take(photo, lease: tab.lease, workspace: workspace)
                ?? Read(photo, lease: tab.lease, workspace: workspace, reader: background)
        }
        neighbors = next
    }

    func take(_ photo: PhotoCapture, lease: FolderLease, workspace: Workspace) -> Read? {
        let cached = neighbors.removeValue(forKey: photo.id)
        guard let cached, cached.matches(photo, lease: lease, workspace: workspace) else { return nil }
        return cached
    }

    @concurrent static func filesAreCurrent(_ capture: PhotoCapture) async -> Bool {
        capture.metadataFilesAreCurrent()
    }
}

extension Workspace {
    func prepareMetadataNeighbors(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, editingCaption: Bool) {
        guard tab === activeTab, tab.editingTarget(in: surfaceMode).photo?.id == id else { return }
        let photos = [1, -1].compactMap { direction in
            editingCaption
                ? captionDestination(in: tab, from: id, surfaceMode: surfaceMode, direction: direction)
                : tab.navigationTarget(by: direction, surfaceMode: surfaceMode, from: id)
        }
        if let server = serverReview, server.tab === tab {
            server.prepareNeighbors(photos.map(\.id))
        } else if !tab.isRemote {
            metadataReads.prepare(photos, in: tab, workspace: self)
        }
    }

    func captionDestination(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> PhotoCapture? {
        tab.captionDestination(from: id, surfaceMode: surfaceMode, direction: direction) {
            canAdvanceMetadata(to: $0, in: tab)
        }
    }

    func canAdvanceMetadata(to candidate: PhotoCapture, in tab: ReviewTab) -> Bool {
        guard !marksStore.entry(for: candidate.id).isPending else { return false }
        if let server = serverReview, server.tab === tab {
            return server.canAdvance(to: candidate.id)
        }
        return canWriteMetadata(for: candidate, in: tab)
    }
}
