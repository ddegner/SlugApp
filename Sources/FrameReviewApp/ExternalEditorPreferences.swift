import Foundation
import FrameReviewCore

enum ExternalEditorTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case photoshop, captureOne, other

    var id: Self { self }

    var title: String {
        switch self {
        case .photoshop: "Adobe Photoshop"
        case .captureOne: "Capture One"
        case .other: "Other App"
        }
    }
}

enum ExternalEditorFiles: String, Codable, CaseIterable, Identifiable, Sendable {
    case primaryOriginal, rawOnly, jpegOnly, allImageOriginals

    var id: Self { self }

    var title: String {
        switch self {
        case .primaryOriginal: "Primary Original"
        case .rawOnly: "RAW Only"
        case .jpegOnly: "JPEG Only"
        case .allImageOriginals: "All Image Originals"
        }
    }

    func files(for capture: PhotoCapture) -> [PhotoFile] {
        switch self {
        case .primaryOriginal:
            [capture.primary]
        case .rawOnly:
            capture.files.filter { $0.kind == .raw }
        case .jpegOnly:
            capture.files.filter {
                $0.kind == .raster && ["jpg", "jpeg"].contains($0.url.pathExtension.lowercased())
            }
        case .allImageOriginals:
            [capture.primary] + capture.files.filter { $0.kind.isImage && $0 != capture.primary }
        }
    }
}

enum ExternalEditorScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case focusedPhoto, selectedPhotos

    var id: Self { self }

    var title: String {
        switch self {
        case .focusedPhoto: "Focused Photo"
        case .selectedPhotos: "Selected Photos"
        }
    }
}

struct ExternalEditorPreferences: Codable, Equatable, Sendable {
    private struct Options: Codable, Equatable, Sendable {
        var files: ExternalEditorFiles?
        var scope: ExternalEditorScope?
    }

    var target: ExternalEditorTarget = .other
    private var optionsByApp: [String: Options] = [:]

    func files(for target: ExternalEditorTarget, customPath: String?) -> ExternalEditorFiles {
        optionsByApp[appKey(for: target, customPath: customPath)]?.files ?? .primaryOriginal
    }

    mutating func setFiles(_ files: ExternalEditorFiles, for target: ExternalEditorTarget, customPath: String?) {
        optionsByApp[appKey(for: target, customPath: customPath), default: Options()].files = files
    }

    func scope(for target: ExternalEditorTarget, customPath: String?) -> ExternalEditorScope {
        if target == .captureOne { return .selectedPhotos }
        return optionsByApp[appKey(for: target, customPath: customPath)]?.scope ?? .focusedPhoto
    }

    mutating func setScope(_ scope: ExternalEditorScope, for target: ExternalEditorTarget, customPath: String?) {
        guard target != .captureOne else { return }
        optionsByApp[appKey(for: target, customPath: customPath), default: Options()].scope = scope
    }

    private func appKey(for target: ExternalEditorTarget, customPath: String?) -> String {
        if target == .other, let customPath { return "other:\(customPath)" }
        return target.rawValue
    }
}
