import FrameReviewCore

enum CaptureOneSelectionValidation {
    static func changedCapture(in reviewed: [PhotoCapture], originals: [PhotoFile]) throws -> PhotoCapture? {
        let changedGroups = try PhotoLibrary.changedCaptureGroups(reviewed)
        let selectedOriginals = Set(originals)
        for capture in reviewed {
            try Task.checkCancellation()
            if changedGroups.contains(capture.id) {
                return capture
            }
            if capture.files.contains(where: { selectedOriginals.contains($0) && !$0.isCurrent() }) {
                return capture
            }
        }
        return nil
    }
}
