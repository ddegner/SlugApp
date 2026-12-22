import FrameReviewCore

enum CaptureOneSelectionValidation {
    static func changedCapture(in reviewed: [PhotoCapture], readsXMP: Bool = false) throws -> PhotoCapture? {
        if readsXMP { return try PhotoLibrary.firstChangedReviewedCapture(reviewed) }
        // The group scan compares every original's revision and detects new companions.
        let changedGroups = try PhotoLibrary.changedCaptureGroups(reviewed)
        return reviewed.first { changedGroups.contains($0.id) }
    }
}
