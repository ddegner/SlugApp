import Foundation

extension ReviewMarksEntry {
    func accessibilityValue(selected: Bool?) -> String {
        let stars = switch displayedRating {
        case nil: "Rating unread"
        case .some(..<0): "Rejected"
        case .some(0): "Unrated"
        case .some(1): "1 star"
        case .some(let number): "\(number) stars"
        }
        let label = displayedLabel
        return [selected.map { $0 ? "Selected" : "Unselected" }, displayedTag ? "Tagged" : "Untagged", stars,
                label.isEmpty ? "No color label" : "\(label) label"].compactMap { $0 }.joined(separator: ", ")
    }
}
