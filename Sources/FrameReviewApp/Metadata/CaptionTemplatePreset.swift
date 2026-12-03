import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct CaptionTemplatePreset: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var template: CaptionTemplate
    var ingestLayout: MetadataTemplateLayout? = nil
    var ingestReverseGeocodesGPS: Bool? = nil
}

enum CaptionTemplateLibraryError: LocalizedError, Equatable {
    case invalidName
    case duplicateName
    case emptyTemplate
    case missing

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a template name without line breaks or control characters."
        case .duplicateName: "A saved template already has that name."
        case .emptyTemplate: "Add a metadata value or choose Clear before saving a named template."
        case .missing: "This saved caption template is unavailable. Choose another template."
        }
    }
}
