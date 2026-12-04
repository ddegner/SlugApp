import Foundation
import FrameReviewCore

enum ReviewMarkValue: Equatable {
    case rating(Int)
    case label(LocalLabel)

    var rating: Int? {
        if case let .rating(number) = self { return number }
        return nil
    }

    func changesSameField(as other: Self) -> Bool {
        switch (self, other) {
        case (.rating, .rating), (.label, .label): true
        default: false
        }
    }

    var patch: XMPPatch {
        switch self {
        case .rating(let number): XMPPatch(rating: .set(number))
        case .label(let label): XMPPatch(label: label == .none ? .clear : .set(label.title))
        }
    }
}

struct ReviewMarkRequest {
    let value: ReviewMarkValue
    let surfaceMode: ReviewMode
    let policy: MetadataWritePolicy
    var isSelection = false
    var presentedRating = false
    var queuedHistory: ReviewHistoryAction?
    var ownsQueuedHistory = false
}

