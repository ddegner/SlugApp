import Foundation
import FrameReviewCore

struct PreviewLookaheadWork: Equatable {
    struct Scope: Equatable {
        let tabID: UUID
        let leaseID: ObjectIdentifier
        let layout: Int
        let mode: ReviewMode
        let prefersPairedJPEG: Bool
        let pixels: Int
    }

    let scope: Scope
    let position: Int
    let current: ReviewImageRequest
    let forward: [ReviewImageRequest]
    let backward: [ReviewImageRequest]
}

@MainActor
final class PreviewLookahead {
    static let thumbnailDistance = 3
    // One small group in the travel direction and the step back. Local
    // decoding keeps its deeper window without tying up an ordered SSH stream.
    static func fitWindow(remote: Bool) -> (ahead: Int, behind: Int) {
        remote ? (thumbnailDistance, 1) : (36, 5)
    }

    enum Kind { case thumbnail, fit }

    private let kind: Kind
    private var previous: (scope: PreviewLookaheadWork.Scope, position: Int)?
    private var forwardFirst = true
    private var queued: [ReviewImageRequest] = []
    private var active: [ReviewImageRequest: (id: UUID, task: Task<Void, Never>)] = [:]

    init(_ kind: Kind) { self.kind = kind }

    func update(_ work: PreviewLookaheadWork?, using media: MediaPipeline, lease: FolderLease) {
        guard let work else { cancel(); return }
        if let previous, previous.scope == work.scope {
            if previous.position != work.position { forwardFirst = work.position > previous.position }
        } else {
            cancel()
        }
        previous = (work.scope, work.position)
        let preferForward = work.backward.isEmpty || (forwardFirst && !work.forward.isEmpty)
        let ahead = preferForward ? work.forward : work.backward
        let behind = preferForward ? work.backward : work.forward
        switch kind {
        case .fit:
            let window = Self.fitWindow(remote: lease.url.scheme == "slug")
            queued = Array(ahead.prefix(window.ahead)) + behind.prefix(window.behind)
        case .thumbnail:
            queued = [ahead.first, behind.first].compactMap { $0 } + ahead.dropFirst() + behind.dropFirst()
        }

        // Preserve work that the new selection can join, then replan the unstarted requests.
        for request in Array(active.keys) where request != work.current && !queued.contains(request) {
            active.removeValue(forKey: request)?.task.cancel()
        }
        drain(using: media, lease: lease)
    }

    func cancel() {
        for worker in active.values { worker.task.cancel() }
        active.removeAll()
        previous = nil
        queued.removeAll()
        forwardFirst = true
    }

    private func drain(using media: MediaPipeline, lease: FolderLease) {
        // Give the server queue one batch of neighbors to choose from.
        let workers = switch kind {
        case .thumbnail: lease.url.scheme == "slug" ? ServerPreviewQueue.thumbnailBatchSize : 1
        case .fit: MediaPipeline.previewFitLookaheadWorkerLimit
        }
        let priority: ReviewImagePriority = kind == .fit ? .previewFitLookahead : .previewLookahead
        while active.count < workers, !queued.isEmpty {
            let request = queued.removeFirst()
            let isCached =
                if media.peekCachedImage(for: request) != nil {
                    true
                } else if kind == .thumbnail {
                    media.peekCachedThumbnail(for: request).map {
                        max($0.pixelWidth, $0.pixelHeight) >= request.maximumPixelSize
                    } ?? false
                } else {
                    false
                }
            guard active[request] == nil, !isCached else { continue }
            let id = UUID()
            let task = Task(priority: .utility) { [weak self] in
                do {
                    _ = try await media.image(for: request, priority: priority)
                } catch is CancellationError {
                    withExtendedLifetime(lease) {}
                    if self?.active[request]?.id == id { self?.active.removeValue(forKey: request) }
                    return
                } catch {}
                withExtendedLifetime(lease) {}
                guard let self, active[request]?.id == id else { return }
                active.removeValue(forKey: request)
                drain(using: media, lease: lease)
            }
            active[request] = (id, task)
        }
    }

    isolated deinit { cancel() }
}
