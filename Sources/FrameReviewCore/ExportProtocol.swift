import Foundation

public enum ExportProtocol {
    public static var pluginGuideURL: URL? {
        Bundle.module.url(forResource: "ExportPluginGuide", withExtension: "md", subdirectory: "Resources")
    }

    /// Unversioned Swift callers and existing packages continue to speak v1.
    public static let version = 1
    public static let currentVersion = 2
    public static let maximumEncodedBytes = 32 * 1024 * 1024
    public static let maximumCaptureCount = 50_000
    public static let maximumFilesPerCapture = 16

    public static func httpsURL(_ address: String) -> URL? {
        guard validExportText(address), let url = URL(string: address, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    fileprivate static let maximumTextBytes = 4_096
}

public enum ExportDestinationKind: String, Codable, Equatable, Sendable {
    case folder, text
}

public enum ExportFileKind: String, Codable, Hashable, Sendable {
    case raw, raster, xmp, adjustment, audio

    public init(_ kind: PhotoFile.Kind) {
        switch kind {
        case .raw: self = .raw
        case .raster: self = .raster
        case .xmp: self = .xmp
        case .adjustment: self = .adjustment
        case .audio: self = .audio
        }
    }
}

/// User-facing choices are more precise than the manifest's raster kind.
public enum ExportFileType: String, Codable, CaseIterable, Sendable {
    case jpeg, raw, xmp, otherRaster, adjustment, audio

    public var kind: ExportFileKind { ExportFileKind(mediaKind) }

    var mediaKind: PhotoFile.Kind {
        switch self {
        case .jpeg, .otherRaster: .raster
        case .raw: .raw
        case .xmp: .xmp
        case .adjustment: .adjustment
        case .audio: .audio
        }
    }

    public init(_ file: PhotoFile) {
        self.init(kind: ExportFileKind(file.kind), extension: file.url.pathExtension)
    }

    fileprivate init(kind: ExportFileKind, extension suffix: String) {
        switch kind {
        case .raster: self = PhotoFile.Kind.isJPEGExtension(suffix) ? .jpeg : .otherRaster
        case .raw: self = .raw
        case .xmp: self = .xmp
        case .adjustment: self = .adjustment
        case .audio: self = .audio
        }
    }
}

public enum ExportOptionKind: String, Codable, Equatable, Sendable {
    case text, boolean, choice, subfolder
}

public enum ExportOptionValue: Codable, Equatable, Sendable {
    case text(String)
    case flag(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .flag(value)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value): try container.encode(value)
        case .flag(let value): try container.encode(value)
        }
    }
}

public struct ExportOptionDefinition: Codable, Equatable, Sendable {
    public let key: String
    public let label: String
    public let kind: ExportOptionKind
    public let required: Bool?
    public let choices: [String]?
    public let defaultValue: ExportOptionValue?
    public let allowsVariables: Bool?
    public let noShareValue: String?

    public var isRequired: Bool { required == true }

    public init(key: String, label: String, kind: ExportOptionKind, required: Bool? = nil,
                choices: [String]? = nil, defaultValue: ExportOptionValue? = nil, allowsVariables: Bool? = nil,
                noShareValue: String? = nil) {
        self.key = key
        self.label = label
        self.kind = kind
        self.required = required
        self.choices = choices
        self.defaultValue = defaultValue
        self.allowsVariables = allowsVariables
        self.noShareValue = noShareValue
    }

    fileprivate func accepts(_ value: ExportOptionValue) -> Bool {
        switch (kind, value) {
        case (.text, .text(let text)), (.subfolder, .text(let text)):
            validExportText(text) && (!isRequired || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        case (.choice, .text(let text)):
            choices?.contains(text) == true
        case (.boolean, .flag):
            true
        default:
            false
        }
    }
}

public struct ExportPluginDescriptor: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let identifier: String
    public let displayName: String
    public let destinationLabel: String
    public let destinationKind: ExportDestinationKind?
    public let supportsRetry: Bool?
    /// A successful export includes one verified folder link per group.
    public let providesShareURL: Bool?
    public let acceptedFileKinds: [ExportFileKind]
    public let fileTypes: [ExportFileType]?
    public let defaultFileTypes: [ExportFileType]?
    /// Reserved remote root for direct delivery. A sharing plugin must never publish this root.
    public let directDestination: String?
    public let options: [ExportOptionDefinition]
    public let requestedFields: [ExportMetadataField]?

    public var effectiveDestinationKind: ExportDestinationKind { destinationKind ?? .text }

    public var availableTypes: Set<ExportFileType> {
        Set(fileTypes ?? ExportFileType.allCases.filter { acceptedFileKinds.contains($0.kind) })
    }

    public var defaultTypes: Set<ExportFileType> {
        if let defaultFileTypes { return Set(defaultFileTypes) }
        return availableTypes
    }

    public func validateSelection(_ selection: Set<ExportFileType>) throws {
        guard !selection.isEmpty, selection.isSubset(of: availableTypes) else {
            throw ExportProtocolError.invalidManifest("Select at least one supported file type.")
        }
    }

    public init(protocolVersion: Int = ExportProtocol.version, identifier: String, displayName: String,
                destinationLabel: String, destinationKind: ExportDestinationKind? = nil,
                acceptedFileKinds: [ExportFileKind], options: [ExportOptionDefinition] = [], supportsRetry: Bool? = nil,
                requestedFields: [ExportMetadataField]? = nil, providesShareURL: Bool? = nil,
                fileTypes: [ExportFileType]? = nil, defaultFileTypes: [ExportFileType]? = nil,
                directDestination: String? = nil) {
        self.protocolVersion = protocolVersion
        self.identifier = identifier
        self.displayName = displayName
        self.destinationLabel = destinationLabel
        self.destinationKind = destinationKind
        self.supportsRetry = supportsRetry
        self.providesShareURL = providesShareURL
        self.requestedFields = requestedFields
        self.acceptedFileKinds = acceptedFileKinds
        self.fileTypes = fileTypes
        self.defaultFileTypes = defaultFileTypes
        self.directDestination = directDestination
        self.options = options
    }

    public func validate() throws {
        try validateExportVersion(protocolVersion)
        guard validExportKey(identifier), validExportLabel(displayName), validExportLabel(destinationLabel) else {
            throw ExportProtocolError.invalidDescriptor("The extension needs a stable identifier, name, and destination label.")
        }
        let fields = requestedFields ?? []
        if providesShareURL == true, protocolVersion != 2 {
            throw ExportProtocolError.invalidDescriptor("Required share links need protocol 2.")
        }
        if let root = directDestination {
            guard protocolVersion == 2, effectiveDestinationKind == .text, root.hasPrefix("/"),
                  validExportLabel(root), !root.contains("{"), !root.contains("}"),
                  !root.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw ExportProtocolError.invalidDescriptor("Choose a fixed remote root for direct delivery.")
            }
        }
        guard options.filter({ $0.kind == .subfolder }).count <= 1,
              options.allSatisfy({ $0.kind != .subfolder || (protocolVersion == 2 && effectiveDestinationKind == .text && directDestination == nil && !$0.isRequired) }),
              options.filter({ $0.noShareValue != nil }).count <= 1,
              options.allSatisfy({ option in
                  guard let value = option.noShareValue else { return true }
                  return providesShareURL == true && option.kind == .choice && option.isRequired
                      && option.choices?.contains(value) == true
              }) else {
            throw ExportProtocolError.invalidDescriptor("Check the optional subfolder and link settings.")
        }
        guard (protocolVersion == 2 || fields.isEmpty), Set(fields).count == fields.count,
              options.allSatisfy({ $0.allowsVariables != true || (protocolVersion == 2 && $0.kind == .text) }) else {
            throw ExportProtocolError.invalidDescriptor("Metadata requests and text templates require protocol 2 and distinct fields.")
        }
        guard !acceptedFileKinds.isEmpty, Set(acceptedFileKinds).count == acceptedFileKinds.count else {
            throw ExportProtocolError.invalidDescriptor("List each accepted file type once.")
        }
        if let fileTypes {
            guard protocolVersion == 2, Set(fileTypes).count == fileTypes.count,
                  Set(fileTypes.map(\.kind)) == Set(acceptedFileKinds) else {
                throw ExportProtocolError.invalidDescriptor("File choices must match the accepted file kinds.")
            }
        }
        if let defaultFileTypes {
            guard protocolVersion == 2, !defaultFileTypes.isEmpty, defaultTypes.count == defaultFileTypes.count,
                  defaultTypes.isSubset(of: availableTypes) else {
                throw ExportProtocolError.invalidDescriptor("Choose supported default file types.")
            }
        }
        guard options.count <= 64 else {
            throw ExportProtocolError.invalidDescriptor("The extension declares too many options.")
        }
        var keys: Set<String> = []
        for option in options {
            guard validExportKey(option.key), validExportLabel(option.label), keys.insert(option.key).inserted else {
                throw ExportProtocolError.invalidDescriptor("Each option needs a valid, unique key and label.")
            }
            let choices = option.choices ?? []
            if option.kind == .choice {
                guard (1...128).contains(choices.count), Set(choices).count == choices.count,
                      choices.allSatisfy(validExportLabel) else {
                    throw ExportProtocolError.invalidDescriptor("Option \(option.key) needs distinct choice values.")
                }
            } else if !choices.isEmpty {
                throw ExportProtocolError.invalidDescriptor("Option \(option.key) cannot declare choices.")
            }
            if let value = option.defaultValue, !option.accepts(value) {
                throw ExportProtocolError.invalidDescriptor("Option \(option.key) has an invalid default value.")
            }
        }
    }

    public func validateOptions(_ values: [String: ExportOptionValue]) throws {
        try validate()
        let definitions = Dictionary(uniqueKeysWithValues: options.map { ($0.key, $0) })
        for (key, value) in values {
            guard let definition = definitions[key], definition.accepts(value) else {
                throw ExportProtocolError.invalidManifest("Invalid export option \(key).")
            }
        }
        if let missing = options.first(where: { $0.isRequired && values[$0.key] == nil }) {
            throw ExportProtocolError.invalidManifest("Enter a value for \(missing.label).")
        }
    }
}

public struct ExportPreparedFile: Codable, Equatable, Sendable {
    public let path: String
    public let kind: ExportFileKind
    public let byteCount: Int64

    public init(path: String, kind: ExportFileKind, byteCount: Int64) {
        self.path = path
        self.kind = kind
        self.byteCount = byteCount
    }
}

public struct ExportPreparedCapture: Codable, Equatable, Sendable {
    public let id: UUID
    public let files: [ExportPreparedFile]
    public let metadata: [String: [String]]?
    // Keep the spelling an independent writer used for the directory name.
    fileprivate let directoryID: String

    private static let imageKinds = Set(PhotoFile.Kind.allCases.filter(\.isImage).map(ExportFileKind.init))

    public var displayFilename: String? {
        let file = files.first { Self.imageKinds.contains($0.kind) } ?? files.first
        return file?.path.split(separator: "/").last.map(String.init)
    }

    public init(id: UUID, files: [ExportPreparedFile], metadata: [String: [String]]? = nil) {
        self.metadata = metadata
        self.id = id
        self.files = files
        directoryID = id.uuidString
    }

    private enum CodingKeys: String, CodingKey { case id, files, metadata }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let identifier = try values.decode(String.self, forKey: .id)
        guard let id = UUID(uuidString: identifier), identifier.uppercased() == id.uuidString else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "Expected a capture UUID.")
        }
        self.id = id
        files = try values.decode([ExportPreparedFile].self, forKey: .files)
        metadata = try values.decodeIfPresent([String: [String]].self, forKey: .metadata)
        directoryID = identifier
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(directoryID, forKey: .id)
        try values.encode(files, forKey: .files)
        try values.encodeIfPresent(metadata, forKey: .metadata)
    }
}

public struct ExportJobManifest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let jobID: UUID
    public let extensionIdentifier: String
    public let destination: String
    public let options: [String: ExportOptionValue]
    public let captures: [ExportPreparedCapture]
    public let context: [String: String]?
    public let batchID: UUID?

    public init(protocolVersion: Int = ExportProtocol.version, jobID: UUID, extensionIdentifier: String,
                destination: String, options: [String: ExportOptionValue] = [:], captures: [ExportPreparedCapture],
                context: [String: String]? = nil, batchID: UUID? = nil) {
        self.context = context
        self.batchID = batchID
        self.protocolVersion = protocolVersion
        self.jobID = jobID
        self.extensionIdentifier = extensionIdentifier
        self.destination = destination
        self.options = options
        self.captures = captures
    }

    public func validate(against descriptor: ExportPluginDescriptor) throws {
        try validateExportVersion(protocolVersion)
        guard protocolVersion == descriptor.protocolVersion, extensionIdentifier == descriptor.identifier else {
            throw ExportProtocolError.invalidManifest("The extension identifier does not match the selected extension.")
        }
        guard validExportText(destination), !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExportProtocolError.invalidManifest("Enter a destination for the export.")
        }
        if let direct = descriptor.directDestination, destination != direct && destination.contains("/") {
            throw ExportProtocolError.invalidManifest("Use one folder name for this delivery.")
        }
        if descriptor.effectiveDestinationKind == .folder {
            guard destination.hasPrefix("/"), !destination.split(separator: "/").contains("..") else {
                throw ExportProtocolError.invalidManifest("The destination must be an absolute folder path.")
            }
        }
        try descriptor.validateOptions(options)
        let requested = Set(descriptor.requestedFields ?? [])
        guard protocolVersion == 2 || (context == nil && batchID == nil),
              (context ?? [:]).allSatisfy({ key, value in
                  guard let field = ExportMetadataField(rawValue: key) else { return false }
                  return requested.contains(field) && field.isBatch && validExportText(value)
              }) else { throw ExportProtocolError.invalidManifest("Unexpected export context.") }
        guard (1...ExportProtocol.maximumCaptureCount).contains(captures.count) else {
            throw ExportProtocolError.invalidManifest("The export has an invalid capture count.")
        }

        let acceptedKinds = Set(descriptor.acceptedFileKinds)
        let acceptedTypes = descriptor.fileTypes.map { Set($0) }
        let portableLocale = Locale(identifier: "en_US_POSIX")
        var captureIDs: Set<UUID> = []
        for capture in captures {
            guard protocolVersion == 2 || capture.metadata == nil,
                  (capture.metadata ?? [:]).allSatisfy({ key, values in
                      guard let field = ExportMetadataField(rawValue: key) else { return false }
                      return requested.contains(field) && field.isPhoto && values.allSatisfy(validExportText)
                  }) else { throw ExportProtocolError.invalidManifest("Unexpected photo metadata.") }
            guard captureIDs.insert(capture.id).inserted else {
                throw ExportProtocolError.invalidManifest("The export contains a repeated capture ID.")
            }
            guard (1...ExportProtocol.maximumFilesPerCapture).contains(capture.files.count) else {
                throw ExportProtocolError.invalidManifest("A capture has an invalid file count.")
            }
            let directoryPrefix = "files/\(capture.directoryID)/".utf8
            var outputNames: Set<String> = []
            for file in capture.files {
                guard let leaf = preparedLeaf(file.path, under: directoryPrefix) else {
                    throw ExportProtocolError.invalidManifest("Prepared paths must use files/<capture ID>/<filename>.")
                }
                let normalized = leaf.folding(options: .caseInsensitive, locale: portableLocale)
                guard outputNames.insert(normalized).inserted else {
                    throw ExportProtocolError.invalidManifest("A capture contains duplicate prepared filenames.")
                }
                guard file.byteCount >= 0, acceptedKinds.contains(file.kind) else {
                    throw ExportProtocolError.invalidManifest("A prepared file has an invalid byte count or unsupported file type.")
                }
                if let acceptedTypes {
                    let type = ExportFileType(kind: file.kind, extension: (leaf as NSString).pathExtension)
                    guard acceptedTypes.contains(type) else {
                        throw ExportProtocolError.invalidManifest("Unsupported image format.")
                    }
                }
            }
        }
    }
}

public enum ExportCaptureStatus: String, Codable, Equatable, Sendable {
    case accepted, failed, pending
}

public struct ExportCaptureResult: Codable, Equatable, Sendable {
    public let id: UUID
    public let status: ExportCaptureStatus
    public let outputIdentifier: String?
    public let message: String?

    public init(id: UUID, status: ExportCaptureStatus, outputIdentifier: String? = nil, message: String? = nil) {
        self.id = id
        self.status = status
        self.outputIdentifier = outputIdentifier
        self.message = message
    }
}

public struct ExportJobResult: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let jobID: UUID
    public let extensionIdentifier: String
    public let captures: [ExportCaptureResult]
    public let shareURL: String?
    public let shareURLs: [String]?
    public let outputIssue: String?
    public let galleryURL: String?
    public let catalogPath: String?
    public let values: [String: String]?

    public init(protocolVersion: Int = ExportProtocol.version, jobID: UUID, extensionIdentifier: String,
                captures: [ExportCaptureResult], shareURL: String? = nil, shareURLs: [String]? = nil,
                galleryURL: String? = nil, catalogPath: String? = nil, values: [String: String]? = nil,
                outputIssue: String? = nil) {
        self.outputIssue = outputIssue
        self.galleryURL = galleryURL
        self.catalogPath = catalogPath
        self.values = values
        self.protocolVersion = protocolVersion
        self.jobID = jobID
        self.extensionIdentifier = extensionIdentifier
        self.captures = captures
        self.shareURL = shareURL
        self.shareURLs = shareURLs
    }

    public var validatedShareURL: String? { shareURLs == nil ? Self.https(shareURL) : nil }

    /// An ordered link for every file, never a partial set or a link to a shared parent.
    public func validatedShareURLs(for manifest: ExportJobManifest) -> [String]? {
        guard let shareURLs, protocolVersion == 2, shareURL == nil, !shareURLs.isEmpty,
              shareURLs.count == manifest.captures.reduce(0, { $0 + $1.files.count }),
              Set(shareURLs).count == shareURLs.count, shareURLs.allSatisfy({ Self.https($0) != nil }) else { return nil }
        return shareURLs
    }
    public var validatedOutputIssue: String? {
        guard protocolVersion == 2, let outputIssue, validExportLabel(outputIssue) else { return nil }
        return outputIssue
    }
    public var validatedGalleryURL: String? { protocolVersion == 2 ? Self.https(galleryURL) : nil }
    public var validatedCatalogPath: String? {
        guard protocolVersion == 2, let path = catalogPath, validExportText(path), path.hasPrefix("/"),
              !path.split(separator: "/").contains(".."), path.lowercased().hasSuffix(".cocatalog") else { return nil }
        return path
    }
    public var validatedValues: [String: String]? {
        guard protocolVersion == 2, let values, values.count <= 64,
              values.allSatisfy({ validExportKey($0.key) && validExportText($0.value) }) else { return nil }
        return values
    }
    public var hasInvalidOutputs: Bool {
        (shareURL != nil && validatedShareURL == nil) || (galleryURL != nil && validatedGalleryURL == nil)
            || (catalogPath != nil && validatedCatalogPath == nil) || (values != nil && validatedValues == nil)
            || (outputIssue != nil && validatedOutputIssue == nil)
    }

    private static func https(_ address: String?) -> String? {
        guard let address, ExportProtocol.httpsURL(address) != nil else { return nil }
        return address
    }

    public func validate(against manifest: ExportJobManifest) throws {
        try validateDelivery(against: manifest)
        if hasInvalidOutputs || (shareURLs != nil && validatedShareURLs(for: manifest) == nil) {
            throw ExportProtocolError.invalidResult("The exporter returned an invalid HTTPS sharing link.")
        }
    }

    /// A bad optional link must not make a confirmed upload eligible for another attempt.
    public func validateDelivery(against manifest: ExportJobManifest) throws {
        try validateExportVersion(protocolVersion)
        try validateExportVersion(manifest.protocolVersion)
        guard protocolVersion == manifest.protocolVersion, jobID == manifest.jobID, extensionIdentifier == manifest.extensionIdentifier else {
            throw ExportProtocolError.invalidResult("The receipt does not match the approved export job and extension.")
        }
        var remaining = Set(manifest.captures.map(\.id))
        for capture in captures {
            guard remaining.remove(capture.id) != nil else {
                throw ExportProtocolError.invalidResult("The receipt contains a repeated or unknown capture ID.")
            }
            if let identifier = capture.outputIdentifier, !validExportText(identifier) {
                throw ExportProtocolError.invalidResult("A receipt output identifier is invalid.")
            }
            if let message = capture.message, !validExportText(message) {
                throw ExportProtocolError.invalidResult("A receipt message is invalid.")
            }
        }
    }
}

public enum ExportProtocolError: LocalizedError, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidDescriptor(String)
    case invalidManifest(String)
    case invalidResult(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): "\(AppMetadata.displayName) does not support export protocol version \(version)."
        case .invalidDescriptor(let message), .invalidManifest(let message), .invalidResult(let message): message
        }
    }
}

private func validateExportVersion(_ version: Int) throws {
    guard version == ExportProtocol.version || version == ExportProtocol.currentVersion else { throw ExportProtocolError.unsupportedVersion(version) }
}

private func validExportKey(_ key: String) -> Bool {
    guard (1...128).contains(key.utf8.count) else { return false }
    return key.utf8.allSatisfy { byte in
        switch byte {
        case 45, 46, 48...57, 65...90, 95, 97...122: true
        default: false
        }
    }
}

private func validExportLabel(_ text: String) -> Bool {
    validExportText(text) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

func validExportText(_ text: String) -> Bool {
    text.utf8.count <= ExportProtocol.maximumTextBytes && !text.utf8.contains(0)
}

private func preparedLeaf(_ path: String, under prefix: String.UTF8View) -> String? {
    let bytes = path.utf8
    guard bytes.starts(with: prefix) else { return nil }
    let suffix = bytes.dropFirst(prefix.count)
    // A slash or colon can share a Swift Character with a following combining mark.
    guard (1...255).contains(suffix.count), suffix.allSatisfy({ $0 != 0 && $0 != 47 && $0 != 58 }) else { return nil }
    let name = String(decoding: suffix, as: UTF8.self)
    return name == "." || name == ".." ? nil : name
}
