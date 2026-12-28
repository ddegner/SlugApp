import Foundation
import FrameReviewCore

enum ExternalEditorTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case photoshop, captureOne, wordPress, other

    var bundleIdentifier: String? {
        switch self {
        case .photoshop: "com.adobe.Photoshop"
        case .captureOne: CaptureOneCatalog.bundleIdentifier
        case .wordPress: "com.degner.WordpressMediaUploader"
        case .other: nil
        }
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .photoshop: "Adobe Photoshop"
        case .captureOne: "Capture One"
        case .wordPress: "WP Media Uploader"
        case .other: "Other App"
        }
    }
}

enum ExternalEditorFiles: String, Codable, CaseIterable, Identifiable, Sendable {
    case primaryOriginal, rawOnly, developedOnly, jpegOnly, allImageOriginals

    var id: Self { self }

    var title: String {
        switch self {
        case .primaryOriginal: "Primary File"
        case .rawOnly: MetadataReadOrder.Source.raw.title
        case .developedOnly: MetadataReadOrder.Source.developedImage.title
        case .jpegOnly: CopyPhotoComponents.jpegOnly.title
        case .allImageOriginals: "All Images"
        }
    }

    func files(for capture: PhotoCapture) -> [PhotoFile] {
        switch self {
        case .primaryOriginal:
            [capture.primary]
        case .rawOnly:
            capture.files(matching: [.raw])
        case .developedOnly:
            capture.files(matching: [.jpeg, .otherRaster])
        case .jpegOnly:
            capture.files(matching: [.jpeg])
        case .allImageOriginals:
            [capture.primary] + capture.files.filter { $0.kind.isImage && $0 != capture.primary }
        }
    }
}

struct ExternalEditorPreferences: Codable, Equatable, Sendable {
    private struct Options: Codable, Equatable, Sendable {
        var files: ExternalEditorFiles?
    }

    var target: ExternalEditorTarget = .other
    private var optionsByApp: [String: Options] = [:]

    func files(for target: ExternalEditorTarget, customPath: String?) -> ExternalEditorFiles {
        optionsByApp[appKey(for: target, customPath: customPath)]?.files ?? .primaryOriginal
    }

    mutating func setFiles(_ files: ExternalEditorFiles, for target: ExternalEditorTarget, customPath: String?) {
        optionsByApp[appKey(for: target, customPath: customPath), default: Options()].files = files
    }

    private func appKey(for target: ExternalEditorTarget, customPath: String?) -> String {
        if target == .other, let customPath { return "other:\(customPath)" }
        return target.rawValue
    }
}
