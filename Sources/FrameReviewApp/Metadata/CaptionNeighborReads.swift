import Foundation
import FrameReviewCore

/// A read belongs to one capture revision, folder access grant, and write generation.
/// It cannot change the editor until claimed by the normal focused metadata loader.
@MainActor
final class CaptionDestinationRead {
    let capture: PhotoCapture
    let generation: Int
    let readOrder: MetadataReadOrder
    private weak var lease: FolderLease?
    private(set) var pending: Task<XMPReviewMetadata, Error>?

    init(capture: PhotoCapture, generation: Int, lease: FolderLease, reader: XMPStore, readOrder: MetadataReadOrder) {
        self.capture = capture
        self.generation = generation
        self.lease = lease
        self.readOrder = readOrder
        pending = Task.immediate {
            defer { withExtendedLifetime(lease) {} }
            return try await reader.readReviewMetadata(for: capture, readOrder: readOrder)
        }
    }

    deinit { pending?.cancel() }

    func matches(_ candidate: PhotoCapture, generation: Int, lease: FolderLease, readOrder: MetadataReadOrder) -> Bool {
        capture == candidate && self.generation == generation && self.lease === lease && self.readOrder == readOrder
    }

    func take() -> Task<XMPReviewMetadata, Error>? {
        defer { pending = nil }
        return pending
    }

    @concurrent static func filesAreCurrent(_ capture: PhotoCapture) async -> Bool {
        capture.metadataFilesAreCurrent()
    }
}

extension Workspace {
    /// Only the active single-photo editor warms neighbors. No reads are started by
    /// ordinary grid scrolling, held arrows, or multi-photo editing.
    func prepareCaptionNeighbors(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode) {
        guard tab === activeTab, tab.focused(in: surfaceMode)?.id == id else { return }
        var neighbors: [String: CaptionDestinationRead] = [:]
        for direction in [1, -1] {
            guard let candidate = captionDestination(in: tab, from: id, surfaceMode: surfaceMode, direction: direction),
                  let read = captionRead(for: candidate, in: tab) else { continue }
            neighbors[candidate.id] = read
        }
        captionNeighbors = neighbors
    }

    func captionDestination(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> PhotoCapture? {
        tab.captionDestination(from: id, surfaceMode: surfaceMode, direction: direction) {
            canAdvanceMetadata(to: $0, in: tab)
        }
    }

    func canAdvanceMetadata(to candidate: PhotoCapture, in tab: ReviewTab) -> Bool {
        !marksStore.entry(for: candidate.id).isPending && canWriteMetadata(for: candidate, in: tab)
    }

    func captionRead(for candidate: PhotoCapture, in tab: ReviewTab) -> CaptionDestinationRead? {
        guard inspectorDraft(for: candidate) == nil, !draftStore.recoveredIDs.contains(candidate.id) else { return nil }
        let generation = metadataSaves.generations[candidate.id, default: 0]
        let order = preferences.metadataReadOrder
        if let existing = captionNeighbors.removeValue(forKey: candidate.id),
           existing.matches(candidate, generation: generation, lease: tab.lease, readOrder: order) {
            return existing
        }
        return CaptionDestinationRead(capture: candidate, generation: generation,
                                      lease: tab.lease, reader: focusedMetadataReader, readOrder: order)
    }
}
