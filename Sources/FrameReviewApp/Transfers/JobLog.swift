import FrameReviewCore

extension FileOperationFailure.Stage {
    var logTitle: String {
        switch self {
        case .plan: "Check plan"
        case .openDestination: "Open destination"
        case .readSource: "Read source"
        case .writeCopy: "Write copy"
        case .verifyCopy: "Verify copy"
        case .publishCopy: "Publish copy"
        case .rename: "Rename files"
        case .verifyMove: "Verify originals before move"
        case .retireSource: "Move originals to Trash"
        case .writeMetadata: "Write metadata"
        case .journal: "Save transfer record"
        }
    }
}
