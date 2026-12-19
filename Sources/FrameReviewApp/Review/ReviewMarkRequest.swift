import Foundation
import FrameReviewCore
import Observation

enum ReviewMarkValue: Equatable {
    case rating(Int)
    case label(LocalLabel)
    case tag(Bool)

    var rating: Int? {
        if case let .rating(number) = self { return number }
        return nil
    }

    var tag: Bool? {
        if case .tag(let picked) = self { return picked }
        return nil
    }

    var fieldName: String {
        switch self {
        case .rating: "rating"
        case .label: "color label"
        case .tag: "tag"
        }
    }

    @MainActor func hidesFrame(in tab: ReviewTab) -> Bool {
        switch self {
        case .rating(let rating): !tab.includesRating(rating)
        case .label(let label): !tab.includesColor(label == .none ? "" : label.title, local: .none, isKnown: true)
        case .tag(let tagged): tab.scope.filtersByTag && tagged != (tab.scope == .picks)
        }
    }

    var patch: XMPPatch {
        switch self {
        case .rating(let number): XMPPatch(rating: .set(number))
        case .label(let label): XMPPatch(label: label == .none ? .clear : .set(label.title))
        case .tag(let picked): XMPPatch(iptc: [.photoMechanicTag: .set(.text(picked ? "True" : "False"))])
        }
    }
}

struct ReviewMarkRequest {
    let value: ReviewMarkValue
    let surfaceMode: ReviewMode
    let policy: MetadataWritePolicy
    let readOrder: MetadataReadOrder
    let history: History

    /// Each accepted command owns its Undo receipt. Group commands share one receipt.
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

/// Every accepted edit is written in order. Only presentation looks ahead.
@MainActor @Observable
final class ReviewMarkWrite {
    var current: ReviewMarkRequest
    var queued: [ReviewMarkRequest] = []
    @ObservationIgnored var embeddingID: UUID?

    init(_ current: ReviewMarkRequest) { self.current = current }

    var requestedRating: Int? { queued.reversed().lazy.compactMap(\.value.rating).first ?? current.value.rating }
}

