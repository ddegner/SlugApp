import Foundation
import FrameReviewCore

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
        case .label(let label): !tab.includesColor(label.reviewLabel, local: .none)
        case .tag(let tagged): tab.scope.filtersByTag && tagged != (tab.scope == .picks)
        }
    }

    var patch: XMPPatch {
        switch self {
        case .rating(let number): XMPPatch(rating: .set(number))
        case .label(let label): XMPPatch(label: label == .none ? .clear : .set(label.portableValue))
        case .tag(let picked): XMPPatch(iptc: [.photoMechanicTag: .set(.text(picked ? "True" : "False"))])
        }
    }

    var coreValue: MetadataMarkValue {
        switch self {
        case .rating(let number): .rating(number)
        case .label(let label): .label(label == .none ? nil : label.portableValue)
        case .tag(let picked): .tag(picked)
        }
    }
}
