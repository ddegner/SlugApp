import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum CaptionTemplateAction: String, Codable {
    case leaveAsIs = "Leave As Is"
    case replace = "Replace"
    case prefix = "Prefix"
    case append = "Append"
    case clear = "Clear"
}

enum CaptionTemplateField: String, CaseIterable, Codable, CodingKeyRepresentable, Identifiable {
    case caption, headline, keywords, creator, credit, copyright

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var text: WritableKeyPath<CaptionTemplate, String> {
        switch self {
        case .caption: \.caption
        case .headline: \.headline
        case .keywords: \.keywordText
        case .creator: \.creator
        case .credit: \.credit
        case .copyright: \.copyright
        }
    }

    var actions: [CaptionTemplateAction] {
        switch self {
        case .caption: [.leaveAsIs, .replace, .prefix, .append, .clear]
        case .keywords: [.leaveAsIs, .replace, .append, .clear]
        default: [.leaveAsIs, .replace, .clear]
        }
    }
}

enum IPTCTemplateAction: String {
    case leaveAsIs = "Leave As Is"
    case set = "Set"
    case fixedDay = "Fixed Date"
    case today = "Today"
    case captureTime = "Capture Time"
    case append = "Append"
    case clear = "Clear"
    case slots = "Slots"

    static func supportsAppend(_ field: IPTCField) -> Bool {
        field.supportsTemplateAppend
    }

    static func choices(for field: IPTCField) -> [Self] {
        if field == .dateCreated { return [.leaveAsIs, .set, .fixedDay, .today, .captureTime, .clear] }
        return supportsAppend(field) ? [.leaveAsIs, .set, .append, .clear] : [.leaveAsIs, .set, .clear]
    }
}

extension IPTCFieldKind {
    var emptyValue: IPTCValue {
        switch self {
        case .orderedList, .unorderedList: .list([])
        case .orderedRecords, .unorderedRecords: .records([])
        default: .text("")
        }
    }
}

func normalizeCaptionLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
}
