import Foundation
import FrameReviewCore

enum ExportMixedValues: String, Codable, Sendable {
    case ask, separate
}

enum ApplicationFileAction: String, Codable, Sendable {
    case openInPlace, moveAndOpen
}

enum CatalogBehavior: String, Codable, Sendable {
    case ask, addOrCreate
}

/// A package can configure one host action. It cannot supply code or choose an arbitrary application.
struct ExportNativePackage: Codable, Equatable, Identifiable, Sendable {
    struct Preset: Codable, Equatable, Sendable {
        let name: String
        let files: ExternalEditorFiles?
        let location: String?
        let catalogName: String?
        let behavior: CatalogBehavior?
        let mixedValues: ExportMixedValues?
        let client: String?
        var mode: ApplicationFileAction?
        var url: String?
    }

    let protocolVersion: Int
    let identifier: String
    let displayName: String
    let type: String
    let action: NativeExportPlugin
    let presets: [Preset]
    var id: String { identifier }

    static func bundled(_ name: String) throws -> Self {
        guard let base = ExportProtocol.pluginGuideURL?.deletingLastPathComponent() else { throw CocoaError(.fileNoSuchFile) }
        let url = base.appending(path: "ExportPlugins/\(name)/extension.json")
        let item = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try item.validate()
        return item
    }

    func validate() throws {
        // Use the same identifier and label rules as script packages.
        try ExportPluginDescriptor(protocolVersion: protocolVersion, identifier: identifier, displayName: displayName,
                                   destinationLabel: "Destination", acceptedFileKinds: [.raw]).validate()
        guard type == "nativeAction", protocolVersion == 2, (1...32).contains(presets.count),
              Set(presets.map { $0.name.lowercased() }).count == presets.count else {
            throw ExportProtocolError.invalidDescriptor("Use protocol 2 and distinct native preset names.")
        }
        for preset in presets {
            guard !preset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, preset.name.utf8.count <= 256 else {
                throw ExportProtocolError.invalidDescriptor("Enter a valid preset name.")
            }
            switch action {
            case .captureOneCatalog:
                guard preset.files != nil, preset.url == nil, preset.mode == nil, preset.location == "currentFolder",
                      let pattern = preset.catalogName, !pattern.isEmpty, preset.behavior != nil else {
                    throw ExportProtocolError.invalidDescriptor("Supply a currentFolder catalog name and behavior.")
                }
                try ExportNaming.validateCatalog(pattern)
            case .openInApplication:
                guard preset.files != nil, preset.url == nil, preset.location == nil,
                      preset.catalogName == nil, preset.behavior == nil else {
                    throw ExportProtocolError.invalidDescriptor("Application presets need a file selection and use an app you choose.")
                }
            case .openWebsite:
                guard let url = preset.url, ExportProtocol.httpsURL(url) != nil, preset.files == nil,
                      preset.location == nil, preset.catalogName == nil, preset.behavior == nil,
                      preset.mixedValues == nil, preset.client == nil, preset.mode == nil else {
                    throw ExportProtocolError.invalidDescriptor("Website presets need a name and an HTTPS upload URL.")
                }
            }
        }
    }

    func destination(_ preset: Preset, application: URL? = nil) throws -> ExportDestination {
        try validate()
        guard presets.contains(preset) else { throw ExportProtocolError.invalidDescriptor("Unknown preset.") }
        var item: ExportDestination
        switch action {
        case .captureOneCatalog: item = action.preset(preferences: nil)
        case .openInApplication:
            guard let application else { throw HandoffAdmissionError(reason: "Choose an application.") }
            item = try ExportDestination.application(application)
            if preset.mode == .moveAndOpen { item.applicationMove = .init() }
        case .openWebsite:
            item = ExportDestination(name: preset.name, target: .website(preset.url ?? ""))
        }
        item.name = preset.name
        item.files = preset.files
        item.catalogName = preset.catalogName
        item.catalogBehavior = preset.behavior
        item.mixedValues = preset.mixedValues
        item.client = preset.client
        item.nativePackage = self
        return item
    }
}
