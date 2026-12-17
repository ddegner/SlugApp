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
        case .invalidSnapshot: "This file is not a Photo Mechanic metadata template snapshot."
        case .missingApplyMask: "This XMP file has no Photo Mechanic template apply mask. Choose a file saved from Metadata (IPTC) Template."
        case .invalidValue(let field): "The Photo Mechanic template has an invalid or missing value for \(field)."
        case .coupledKeywordReplacement:
            "Photo Mechanic replaces flat and hierarchical keywords together. Choose Replace or Clear for both keyword fields before exporting."
        case .unsupported(let fields): "The Photo Mechanic template cannot represent these operations in this app: \(fields.joined(separator: ", "))."
        }
    }
}
