import Foundation
import FrameReviewMetadata

/// Names in protocol 2. Source paths are never implicit in a file entry.
public enum ExportMetadataField: String, Codable, Sendable, CaseIterable {
    case presetName, folder, parentfolder, folderPath, client
    case original, originalPaths, capturedate, jobid, city, state, country, event
    case creator, caption, headline, keywords, credit, copyright, rating, label, gps

    public var isBatch: Bool {
        switch self {
        case .presetName, .folder, .parentfolder, .folderPath, .client: true
        default: false
        }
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
        if !fields.isDisjoint(with: [.city, .state, .country, .gps]) {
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
        if !fields.isDisjoint(with: [.creator, .caption, .headline, .keywords, .credit, .copyright,
                                     .rating, .label, .jobid, .event]) {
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
