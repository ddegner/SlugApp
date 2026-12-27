import Foundation
import FrameReviewCore

typealias BatchMetadataEdit = MetadataBatchEdit
typealias BatchTemplateResult = MetadataBatch.Result

extension MetadataBatch.Outcome.Status {
    var title: String {
        switch self {
        case .saved: "Saved"
        case .unchanged: "Unchanged"
        case .conflict: "Conflict"
        case .failed: "Failed"
        case .unwritten: "Unwritten"
        case .uncertain: "Check Manually"
        case .partial: "Partially Saved"
        }
    }
}
