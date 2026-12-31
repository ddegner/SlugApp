import Foundation

/// One Preview window owns the repeat history. A new input wakes a pending read,
/// and the normal focused-request checks decide whether it still belongs to this photo.
@MainActor
struct PreviewNavigationKeys {
    private static let interval: Duration = .milliseconds(70)
    private var previous: ReviewKeyEvent?
    private(set) var pause: Task<Void, Never>?

    mutating func press(_ event: ReviewKeyEvent) {
        let last = previous
        end()
        previous = event
        guard event.repeating, last?.chord == event.chord,
              let start = last?.timestamp, let now = event.timestamp, now > start else { return }
        // Round the native timestamps' difference so an exact 70 ms gap stays a normal step.
        let elapsed = Duration.microseconds(((now - start) * 1_000_000).rounded())
        guard elapsed < Self.interval else { return }
        // A lost key-up must never leave the final caption waiting.
        pause = Task.immediate { try? await Task.sleep(for: Self.interval) }
    }

    mutating func end() {
        previous = nil
        pause?.cancel()
        pause = nil
    }
}

extension Workspace {
    func publishPreviewTargets() {
        guard let session = previewSession, previewPresentation.isActive,
              let tab = activeTab, tab.canReviewPhotos, tab.mode != .survey else { return }
        let current = tab.focus.flatMap { tab.byID[$0] }
        let stepsInFit = tab.previewMode == .preview && session.magnification == .fit && session.candidate.gestureZoom == nil
        session.updateFitNavigation(stepsInFit ? current.map { PreviewMarkTarget(tab: tab, capture: $0) } : nil)
        session.candidateLoader.accept(current, in: tab, using: media,
                                       fitMode: session.fitMode(for: tab.lease, allowsBrowsing: stepsInFit))
        if tab.mode != .compare, session.magnification == .fit, session.candidate.gestureZoom == nil,
           let current, let frame = session.candidateLoader.rendered {
            previewPresentation.surface?.showCachedFit(frame, for: current, in: tab)
        }
        session.filmstrip.follow(tab)
        session.referenceLoader.accept(tab.mode == .compare ? tab.pinned : nil, in: tab, using: media)
    }
}
