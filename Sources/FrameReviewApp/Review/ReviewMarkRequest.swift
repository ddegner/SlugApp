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

    func changesSameField(as other: Self) -> Bool {
        switch (self, other) {
        case (.rating, .rating), (.label, .label), (.tag, .tag): true
        default: false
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

/// One writer per capture. Keep at most one pending request per mark field.
@MainActor @Observable
final class ReviewMarkWrite {
    var current: ReviewMarkRequest
    var queued: [ReviewMarkRequest] = []
    @ObservationIgnored var embeddingID: UUID?

    init(_ current: ReviewMarkRequest) { self.current = current }

    var requestedRating: Int? { current.value.rating ?? queued.lazy.compactMap(\.value.rating).first }
}

