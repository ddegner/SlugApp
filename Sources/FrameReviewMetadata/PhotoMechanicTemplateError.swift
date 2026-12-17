import Foundation

public enum PhotoMechanicTemplateError: LocalizedError, Equatable, Sendable {
    case missingFile
    case invalidSnapshot
    case missingApplyMask
    case invalidValue(String)
    case coupledKeywordReplacement
    case unsupported([String])

    public var errorDescription: String? {
        switch self {
        case .missingFile: "The XMP template could not be found."
        case .invalidSnapshot: "Choose a valid XMP metadata template."
        case .missingApplyMask: "This XMP file is missing the template apply mask. Choose a file saved from a batch metadata template."
        case .invalidValue(let field): "The XMP template needs a valid value for \(field)."
        case .coupledKeywordReplacement:
            "XMP template export replaces flat and hierarchical keywords together. Choose Replace or Clear for both keyword fields."
        case .unsupported(let fields): "The XMP template format cannot represent \(fields.joined(separator: ", "))."
        }
    }
}
