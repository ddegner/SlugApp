import Foundation

extension Workspace {
    func publishPreviewTargets() {
        guard let session = previewSession, previewPresentation.isActive,
              let tab = activeTab, tab.canReviewPhotos, tab.mode != .survey else { return }
        let current = tab.focus.flatMap { tab.byID[$0] }
        let stepsInFit = tab.previewMode == .preview && session.magnification == .fit && session.candidate.gestureZoom == nil
        session.updateFitNavigation(stepsInFit ? current.map { PreviewMarkTarget(tab: tab, capture: $0) } : nil)
        session.candidateLoader.accept(current, in: tab, using: media,
                                       isSteppingFit: stepsInFit && session.isSteppingFit)
        if tab.mode != .compare, session.magnification == .fit, session.candidate.gestureZoom == nil,
           let current, let frame = session.candidateLoader.rendered {
            previewPresentation.surface?.showCachedFit(frame, for: current, in: tab)
        }
        session.referenceLoader.accept(tab.mode == .compare ? tab.pinned : nil, in: tab, using: media)
    }
}
