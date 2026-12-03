import Foundation
import FrameReviewCore

struct MetadataDraft: Codable, Equatable, Sendable {
    let source: PhotoFile
    var snapshot: XMPSnapshot
    var baseline: XMPMetadata
    var value: XMPMetadata
    var invalidKeywordInput: String? = nil

    var changedKeywords: [String]? {
        func nonblank(_ values: [String]) -> [String] {
            values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let edited = nonblank(value.keywords)
        return edited == nonblank(baseline.keywords) ? nil : edited
    }

    var isDirty: Bool {
        var comparison = value
        comparison.keywords = baseline.keywords
        return invalidKeywordInput != nil || comparison != baseline || changedKeywords != nil
    }
}

