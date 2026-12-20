import Foundation

/// Shared status vocabulary for native grid tiles and SwiftUI filmstrip tiles.
struct PhotoAccessibilityDescription {
    let filename: String
    let format: String
    let selected: Bool?
    let tagged: Bool
    let rating: Int?
    let label: String

    var value: String {
        let stars = switch rating {
        case nil: "Rating unread"
        case .some(..<0): "Rejected"
        case .some(0): "Unrated"
        case .some(1): "1 star"
        case .some(let number): "\(number) stars"
        }
        return [selected.map { $0 ? "Selected" : "Unselected" }, tagged ? "Tagged" : "Untagged", stars,
                label.isEmpty ? "No color label" : "\(label) label"].compactMap { $0 }.joined(separator: ", ")
    }

    var summary: String { [filename, format, value].joined(separator: ", ") }
}
