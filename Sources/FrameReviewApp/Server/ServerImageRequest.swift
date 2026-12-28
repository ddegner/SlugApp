import Foundation
import FrameReviewCore

/// Print and Preview track the chosen image. Export can also read other
/// companions, so only verified edits may advance the entire capture.
@MainActor
final class ServerImageRequest {
    let inputs: PhotoFileSelection
    let prefersPairedJPEG: Bool
    private let wholeCapture: Bool
    var failedSave = false

    init(_ inputs: PhotoFileSelection, prefersPairedJPEG: Bool, wholeCapture: Bool = false) {
        self.inputs = inputs
        self.wholeCapture = wholeCapture
        self.prefersPairedJPEG = prefersPairedJPEG
    }

    @discardableResult
    func advance(_ prior: PhotoCapture, updating update: (PhotoCapture) -> PhotoCapture) -> PhotoCapture? {
        guard inputs.contains(prior) else { return nil }
        return inputs.advance(prior.id) { approved in
            if wholeCapture { return approved == prior ? update(approved) : approved }
            guard reviewSource(approved, pairedJPEG: prefersPairedJPEG) == reviewSource(prior, pairedJPEG: prefersPairedJPEG)
            else { return approved }
            return update(approved)
        }?.1
    }

    func download(at index: Int, from server: ServerReview) -> RemoteDownload? {
        let approved = inputs.captures[index]
        let file = reviewSource(approved, pairedJPEG: prefersPairedJPEG)
        guard server.tab.lease === inputs.lease, let current = server.tab.byID[approved.id],
              current.primary == approved.primary, !current.hasAmbiguousCompanions,
              reviewSource(current, pairedJPEG: prefersPairedJPEG) == file,
              let row = server.rows[approved.id] else { return nil }
        return RemoteDownload(row, image: file)
    }
}

extension ServerReview {
    var imageRequests: [ServerImageRequest] {
        [workspace?.printLayout.selection?.remote, previewHandoff?.request,
         workspace?.exports.draft?.remote?.request, finderHandoff?.source.request, exportRead].compactMap { $0 }.filter { $0.inputs.lease === tab.lease }
    }

    func imageReadProblem(for targets: [PhotoCapture], allowing request: ServerImageRequest? = nil) -> String? {
        guard connected, !loading else { return "Connect to the server." }
        guard !transferring, !renderingPrint, previewHandoff == nil, exportRead == nil,
              finderHandoff == nil || finderHandoff?.source.request === request else {
            return "Wait for the current transfer to finish."
        }
        guard !targets.isEmpty else { return "Select photos or inspect a photo." }
        guard !targets.contains(where: \.hasAmbiguousCompanions) else {
            return "Resolve the ambiguous companions first."
        }
        guard unresolved == nil, pending == nil || queued > 0 else { return "Resolve the pending server save first." }
        let keys = Set(targets.map(\.id))
        if !keys.isDisjoint(with: draftTargets), dirty,
           draft.isPaste || draftTargets.count > 1 || draftBlocked || draft.hasInvalidKeywords {
            return "Apply or discard the pending metadata changes first."
        }
        if unfinishedEdits.contains(where: { keys.contains($0.key) }) { return "Resolve the failed edit first." }
        return nil
    }
}
