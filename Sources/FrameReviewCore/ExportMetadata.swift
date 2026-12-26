import Foundation
import FrameReviewMetadata

/// Names in protocol 2. Source paths are never implicit in a file entry.
public enum ExportMetadataField: String, Codable, Sendable, CaseIterable {
    case presetName, folder, parentfolder, folderPath, client, slug, templateName
    case original, originalPaths, capturedate, jobid, city, state, country, event
    case creator, caption, headline, keywords, credit, copyright, rating, label, gps

    /// This catalog also drives the validator and the published JSON schemas.
    private static let catalog: [String: [String]] = {
        guard let url = Bundle.module.url(forResource: "ExportFields", withExtension: "json", subdirectory: "Resources"),
              let data = try? Data(contentsOf: url),
              let fields = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return fields
    }()

    public var isBatch: Bool { Self.catalog["context"]?.contains(rawValue) == true }
    public var isPhoto: Bool { Self.catalog["photo"]?.contains(rawValue) == true }
}

/// A description of the confirmed Ingest choices, never a delivery instruction.
public struct ExportIngestContext: Codable, Equatable, Sendable {
    public let slug: String?
    public let templateName: String?

    public init(slug: String?, templateName: String?) {
        self.slug = slug
        self.templateName = templateName
    }

    func value(for field: ExportMetadataField) -> String? {
        switch field {
        case .slug: slug
        case .templateName: templateName
        default: nil
        }
    }
}

extension FileTransferHistoryReader {
    /// Disclose a field only when every selected image has a matching publication
    /// and all publications agree. A recent preset or a shared folder proves nothing.
    public func exportContext(for captures: [PhotoCapture], enabled: Set<ExportMetadataField>) throws -> [String: String] {
        let fields = enabled.intersection([.slug, .templateName])
        guard !fields.isEmpty, !captures.isEmpty else { return [:] }
        var requested: [URL: FileVersion] = [:]
        for capture in captures {
            for file in capture.files where file.kind.isImage {
                try Task.checkCancellation()
                requested[file.url.standardizedFileURL] = try FileVersion.read(file.url, matching: file)
            }
        }
        guard !requested.isEmpty else { return [:] }
        var sources: [URL: ExportIngestContext] = [:]
        for (item, context) in try journal().ingestContextItems(for: Set(requested.keys)) {
            try Task.checkCancellation()
            guard let revision = requested[item.destination], item.matchesPublishedCopy(revision),
                  try item.completedCopyProof() != nil else { continue }
            if let previous = sources[item.destination], previous != context { return [:] }
            sources[item.destination] = context
        }
        guard sources.count == requested.count, let first = sources.values.first else { return [:] }
        var shared: [String: String] = [:]
        for field in fields {
            guard let value = first.value(for: field), validExportText(value),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sources.values.allSatisfy({ $0.value(for: field) == value }) else { continue }
            shared[field.rawValue] = value
        }
        return shared
    }
}

/// Metadata is keyed by the host's capture ID only until staging generates job-local IDs.
public struct ExportDisclosure: Sendable {
    public let enabled: Set<ExportMetadataField>
    public let context: [String: String]
    public let photos: [String: [String: [String]]]

    public init(enabled: Set<ExportMetadataField> = [], context: [String: String] = [:],
                photos: [String: [String: [String]]] = [:]) {
        self.enabled = enabled
        self.context = context
        self.photos = photos
    }

    func validate(_ descriptor: ExportPluginDescriptor) throws {
        let keys = Set(enabled.map(\.rawValue))
        guard enabled.isSubset(of: Set(descriptor.requestedFields ?? [])),
              keys.isSuperset(of: context.keys), photos.values.allSatisfy({ keys.isSuperset(of: $0.keys) }) else {
            throw ExportProtocolError.invalidManifest("Check the metadata fields allowed by this destination.")
        }
    }
}

public extension ExportMetadataField {
    private static let locations: Set<Self> = [.city, .state, .country, .gps]
    private static let editorial: Set<Self> = [.creator, .caption, .headline, .keywords, .credit, .copyright,
                                               .rating, .label, .jobid, .event]

    static func readsXMP(_ fields: Set<Self>) -> Bool {
        !fields.isDisjoint(with: locations) || !fields.isDisjoint(with: editorial)
    }

    static func readsOriginalImages(_ fields: Set<Self>) -> Bool {
        !fields.isDisjoint(with: [.capturedate, .slug, .templateName])
    }

    /// Read only data used by the approved fields or by a name template.
    static func photoValues(_ fields: Set<Self>, for capture: PhotoCapture, accepted: Set<ExportFileKind>,
                            date: Date, timeZone: TimeZone, reader: XMPStore,
                            fileTypes: Set<ExportFileType>? = nil,
                            readOrder: MetadataReadOrder = .default) async throws -> [String: [String]] {
        var values: [String: [String]] = [:]
        func put(_ field: Self, _ value: String?) {
            if fields.contains(field), let value, !value.isEmpty { values[field.rawValue] = [value] }
        }
        if fields.contains(.original) { put(.original, capture.storageStem) }
        if fields.contains(.originalPaths) {
            values[Self.originalPaths.rawValue] = capture.files.filter {
                accepted.contains(ExportFileKind($0.kind)) && fileTypes?.contains(ExportFileType($0)) != false
            }.map(\.url.path)
        }
        if fields.contains(.capturedate) { put(.capturedate, CaptureTemplateDate(capture).day(on: date, timeZone: timeZone)) }
        if !fields.isDisjoint(with: locations) {
            let report = try CaptureGPSReport.read(for: capture, includesGPS: fields.contains(.gps), readOrder: readOrder)
            if !report.hasConflictingLocations {
                put(.city, report.savedPlaceValue(for: .city))
                put(.state, report.savedPlaceValue(for: .stateOrProvince))
                put(.country, report.savedPlaceValue(for: .country))
            }
            if let coordinate = report.coordinate {
                put(.gps, "\(coordinate.latitude),\(coordinate.longitude)")
            }
        }
        if !fields.isDisjoint(with: editorial) {
            let review = try await reader.readReviewMetadata(for: capture, readOrder: readOrder)
            if let error = review.sidecarWriteError { throw error }
            let xmp = review.values
            if case let .text(job) = xmp.iptc[.jobIdentifier] { put(.jobid, job) }
            if case let .text(event) = xmp.iptc[.event] { put(.event, event) }
            put(.creator, xmp.creator)
            put(.caption, xmp.caption)
            put(.headline, xmp.headline)
            put(.credit, xmp.credit)
            put(.copyright, xmp.copyright)
            put(.rating, xmp.ratingText)
            put(.label, review.portableLabel ?? xmp.label)
            if fields.contains(.keywords) { values[Self.keywords.rawValue] = xmp.keywords }
        }
        return values
    }
}
