import Foundation

public enum ExportProtocol {
    public static let version = 1
    public static let maximumEncodedBytes = 32 * 1024 * 1024
    public static let maximumCaptureCount = 50_000
    public static let maximumFilesPerCapture = 16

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

public enum ExportOptionKind: String, Codable, Equatable, Sendable {
    case text, boolean, choice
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

    public var isRequired: Bool { required == true }

    public init(key: String, label: String, kind: ExportOptionKind, required: Bool? = nil,
                choices: [String]? = nil, defaultValue: ExportOptionValue? = nil) {
        self.key = key
        self.label = label
        self.kind = kind
        self.required = required
        self.choices = choices
        self.defaultValue = defaultValue
    }

    fileprivate func accepts(_ value: ExportOptionValue) -> Bool {
        switch (kind, value) {
        case (.text, .text(let text)):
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
    public let acceptedFileKinds: [ExportFileKind]
    public let options: [ExportOptionDefinition]

    public var effectiveDestinationKind: ExportDestinationKind { destinationKind ?? .text }

    public init(protocolVersion: Int = ExportProtocol.version, identifier: String, displayName: String,
                destinationLabel: String, destinationKind: ExportDestinationKind? = nil,
                acceptedFileKinds: [ExportFileKind], options: [ExportOptionDefinition] = [], supportsRetry: Bool? = nil) {
        self.protocolVersion = protocolVersion
        self.identifier = identifier
        self.displayName = displayName
        self.destinationLabel = destinationLabel
        self.destinationKind = destinationKind
        self.supportsRetry = supportsRetry
        self.acceptedFileKinds = acceptedFileKinds
        self.options = options
    }

    public func validate() throws {
        try validateExportVersion(protocolVersion)
        guard validExportKey(identifier), validExportLabel(displayName), validExportLabel(destinationLabel) else {
            throw ExportProtocolError.invalidDescriptor("The extension needs a stable identifier, name, and destination label.")
        }
        guard !acceptedFileKinds.isEmpty, Set(acceptedFileKinds).count == acceptedFileKinds.count else {
            throw ExportProtocolError.invalidDescriptor("List each accepted file type once.")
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
    // Keep the spelling an independent writer used for the directory name.
    fileprivate let directoryID: String

    public init(id: UUID, files: [ExportPreparedFile]) {
        self.id = id
        self.files = files
        directoryID = id.uuidString
    }

    private enum CodingKeys: String, CodingKey { case id, files }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let identifier = try values.decode(String.self, forKey: .id)
        guard let id = UUID(uuidString: identifier), identifier.uppercased() == id.uuidString else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "Expected a capture UUID.")
        }
        self.id = id
        files = try values.decode([ExportPreparedFile].self, forKey: .files)
        directoryID = identifier
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(directoryID, forKey: .id)
        try values.encode(files, forKey: .files)
    }
}

public struct ExportJobManifest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let jobID: UUID
    public let extensionIdentifier: String
    public let destination: String
    public let options: [String: ExportOptionValue]
    public let captures: [ExportPreparedCapture]

    public init(protocolVersion: Int = ExportProtocol.version, jobID: UUID, extensionIdentifier: String,
                destination: String, options: [String: ExportOptionValue] = [:], captures: [ExportPreparedCapture]) {
        self.protocolVersion = protocolVersion
        self.jobID = jobID
        self.extensionIdentifier = extensionIdentifier
        self.destination = destination
        self.options = options
        self.captures = captures
    }

    public func validate(against descriptor: ExportPluginDescriptor) throws {
        try validateExportVersion(protocolVersion)
        guard extensionIdentifier == descriptor.identifier else {
            throw ExportProtocolError.invalidManifest("The extension identifier does not match the selected extension.")
        }
        guard validExportText(destination), !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExportProtocolError.invalidManifest("Enter a destination for the export.")
        }
        if descriptor.effectiveDestinationKind == .folder {
            guard destination.hasPrefix("/"), !destination.split(separator: "/").contains("..") else {
                throw ExportProtocolError.invalidManifest("The destination must be an absolute folder path.")
            }
        }
        try descriptor.validateOptions(options)
        guard (1...ExportProtocol.maximumCaptureCount).contains(captures.count) else {
            throw ExportProtocolError.invalidManifest("The export has an invalid capture count.")
        }

        let acceptedKinds = Set(descriptor.acceptedFileKinds)
        let portableLocale = Locale(identifier: "en_US_POSIX")
        var captureIDs: Set<UUID> = []
        for capture in captures {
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

    public init(protocolVersion: Int = ExportProtocol.version, jobID: UUID, extensionIdentifier: String,
                captures: [ExportCaptureResult]) {
        self.protocolVersion = protocolVersion
        self.jobID = jobID
        self.extensionIdentifier = extensionIdentifier
        self.captures = captures
    }

    /// Missing captures have no reported outcome and remain pending in the caller.
    public func validate(against manifest: ExportJobManifest) throws {
        try validateExportVersion(protocolVersion)
        try validateExportVersion(manifest.protocolVersion)
        guard jobID == manifest.jobID, extensionIdentifier == manifest.extensionIdentifier else {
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
        case .unsupportedVersion(let version): "Frame Review does not support export protocol version \(version)."
        case .invalidDescriptor(let message), .invalidManifest(let message), .invalidResult(let message): message
        }
    }
}

private func validateExportVersion(_ version: Int) throws {
    guard version == ExportProtocol.version else { throw ExportProtocolError.unsupportedVersion(version) }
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

private func validExportText(_ text: String) -> Bool {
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
