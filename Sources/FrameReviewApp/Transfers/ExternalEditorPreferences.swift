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
        case .primaryOriginal: "Primary Original"
        case .rawOnly: "RAW Only"
        case .developedOnly: "Developed Image Only"
        case .jpegOnly: "JPEG Only"
        case .allImageOriginals: "All Image Originals"
        }
    }

    func files(for capture: PhotoCapture) -> [PhotoFile] {
        switch self {
        case .primaryOriginal:
            [capture.primary]
        case .rawOnly:
            capture.files.filter { $0.role == .raw }
        case .developedOnly:
            capture.files.filter { $0.role == .developedImage }
        case .jpegOnly:
            capture.files.filter {
                $0.role == .developedImage && PhotoFile.Kind.isJPEGExtension($0.url.pathExtension)
            }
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
