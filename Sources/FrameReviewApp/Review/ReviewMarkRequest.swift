import Foundation
import FrameReviewCore
import Observation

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
    let isSelection: Bool
    let presentedRating: Bool
    let history: History

    /// A correction keeps the original undo owner, even if the selection has changed.
    enum History {
        case individual(ReviewHistoryAction)
        case selection(ReviewHistoryAction)

        var action: ReviewHistoryAction {
            switch self {
            case .individual(let action), .selection(let action): action
            }
        }
    }
}

/// One writer per capture. Only the other mark field can wait behind the current one.
@MainActor @Observable
final class ReviewMarkWrite {
    var current: ReviewMarkRequest
    var following: ReviewMarkRequest?
    @ObservationIgnored var embeddingID: UUID?

    init(_ current: ReviewMarkRequest) { self.current = current }

    var requestedRating: Int? { current.value.rating ?? following?.value.rating }
}

