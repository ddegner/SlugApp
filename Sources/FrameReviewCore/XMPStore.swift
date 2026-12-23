import CryptoKit
import Darwin
import Dispatch
import Foundation
import FrameReviewMetadata
import ImageIO

extension XMPStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidLocation:
            "Choose a regular metadata file in an accessible folder."
        case .readOnlyVolume:
            "\(AppMetadata.displayName) saves metadata on writable local APFS volumes."
        case .tooLarge:
            "This XMP packet exceeds the 16 MiB limit."
        case .unsupportedJPEG:
            "This JPEG layout cannot be edited safely. Save its metadata in an XMP sidecar."
        case .malformedJPEG:
            "This JPEG contains truncated or invalid image data."
        case .ambiguousJPEGXMP:
            "This JPEG has multiple standard XMP packets or a standard packet outside its primary image header."
        case .invalidStandardJPEGXMP:
            "This JPEG’s embedded standard XMP packet is unreadable."
        case .unsupportedNamedJPEGXMPSubject:
            "This JPEG’s embedded XMP identifies the image with a named RDF subject. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .ambiguousNamedJPEGXMPSubject:
            "This JPEG’s named XMP does not identify a single RDF image subject. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .invalidNamedJPEGXMPSubject:
            "This JPEG’s named XMP subject is outside the supported UUID format. \(AppMetadata.displayName) keeps these edits in an XMP sidecar."
        case .unindexedJPEGTrailingData:
            "This JPEG contains unindexed data after the primary image."
        case .protectedJPEG:
            "This JPEG contains or refers to protected metadata that can bind to the original image."
        case .unqualifiedJPEGLayout(let layout):
            "JPEG metadata embedding for \(layout) is awaiting release qualification."
        case .invalidExtendedJPEGXMP:
            "\(AppMetadata.displayName) could not validate the JPEG’s standard and extended XMP packets."
        case .jpegXMPRepackagingChangesMetadata:
            "Repackaging this JPEG’s XMP would change unrelated metadata."
        case .unsupportedHDRJPEG:
            "\(AppMetadata.displayName) could not qualify this JPEG’s HDR gain map for metadata embedding."
        case .multiPictureJPEG:
            "This JPEG contains a Multi-Picture Format (MPF) index. \(AppMetadata.displayName) cannot safely update that index."
        case .multiPictureJPEGFixedOffsets:
            "This JPEG contains a Multi-Picture Format (MPF) index. The edit could not fit in place while preserving the camera data’s offsets."
        case .unsupportedLegacyIPTC(let field):
            "Legacy IPTC for \(field) cannot store the new value safely. Keep the saved XMP sidecar."
        case .legacyIPTCRoutingFieldTooLong(let field, let limit):
            "\(field) exceeds the \(limit)-byte UTF-8 limit for legacy IPTC. XMP can keep the full value."
        case .jpegTooLarge:
            "This JPEG exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedTIFF:
            "This TIFF layout cannot be edited safely."
        case .protectedTIFF:
            "Embedding could invalidate this TIFF’s Content Credentials. No metadata was written to this TIFF."
        case .independentImageRequiresEmbedding:
            "The JPEG and TIFF have the same name. To edit each photo independently, select JPEG & TIFF in Metadata settings."
        case .tiffTooLarge:
            "This TIFF exceeds the 512 MiB limit for embedding metadata."
        case .unsupportedDNG:
            "This DNG layout cannot be edited safely. Save its metadata in an XMP sidecar."
        case .dngTooLarge:
            "This DNG exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedARW:
            "\(AppMetadata.displayName) cannot safely embed metadata in this Sony RAW layout. Keep its XMP sidecar."
        case .arwTooLarge:
            "This ARW exceeds the 128 MiB limit for embedding metadata."
        case .unsupportedCR3:
            "This CR3 is outside the supported Canon EOS R and EOS R6 Mark III layouts. Keep its XMP sidecar."
        case .cr3TooLarge:
            "The CR3 exceeds the 128 MiB file limit or the new XMP exceeds the camera’s 64 KiB packet capacity."
        case .unsupportedNEF:
            "\(AppMetadata.displayName) couldn’t confirm a writable XMP slot in this Nikon NEF. Keep its XMP sidecar."
        case .nefTooLarge:
            "The Nikon NEF exceeds the 128 MiB file limit or the new XMP exceeds the camera’s packet capacity."
        case .unsupportedRAWLayout(let detail), .rawPacketDoesNotFit(let detail):
            detail
        case .unsupportedMetadataProjection(let fileExtension):
            "\(AppMetadata.displayName) uses an XMP sidecar for \(fileExtension.uppercased()) files."
        case .requiresAuthoritativeEmbedding(let fileExtension):
            "Enable embedding for the primary \(fileExtension.uppercased()) image or turn on Write XMP Sidecars."
        case .sidecarOverridesEmbeddedMetadata:
            "The XMP sidecar supplies fields in this edit. In Metadata settings, include XMP Sidecar under Save Metadata To or change the Read Order."
        case .metadataSourceOverridesSave(let source):
            "\(source) supplies fields in this edit. In Metadata settings, include that source under Save Metadata To or change the Read Order."
        case .ineffectiveEmbeddedMetadata:
            "\(AppMetadata.displayName) couldn’t confirm the embedded fields in the photo’s review information. Turn on Write XMP Sidecars to change them."
        case .embeddedPacketTooLarge:
            "This XMP packet exceeds the capacity of a standard JPEG metadata segment."
        case .invalidPacket:
            "The file does not contain a supported XMP packet."
        case .unsupportedProperty(let field):
            "The XMP representation for \(field) could not be edited safely."
        case .missingTemplateVariable(let name):
            "Provide a value for “{\(name)}” to apply this metadata template."
        case .recursiveTemplateVariable:
            "Metadata fields in the template refer to each other in a loop."
        case .circularIngestFields(let fields):
            "These metadata fields refer to each other: \(fields.joined(separator: ", ")). Change one of the expressions."
        case .invalidRating:
            "An XMP rating must be between −1 and 5."
        case .invalidText:
            "The metadata contains text that cannot be saved in XML."
        case .conflict:
            "The metadata file changed. Reload it before saving your draft."
        case .sourceChanged:
            "The source image changed. Review the new frame before saving metadata."
        case .recoveryCopy(let url):
            "The file changed while saving. A displaced version was retained at \(url.path)."
        case .io(let operation, let code):
            "\(operation) failed (\(POSIXErrorCode(rawValue: code).map { String(describing: $0) } ?? String(code)))."
        }
    }
}

public struct XMPSidecarWritePreview: Sendable {
    public let before: XMPMetadata
    public let after: XMPMetadata
    public let sidecarBefore: XMPSnapshot
    public let sidecarAfter: XMPSnapshot
    public let embedded: XMPMetadata?
    public let willWrite: Bool
}

/// A read-only plan ties a patch to the file and image revisions used for review.
public struct XMPSidecarWritePlan: Sendable {
    public let sidecar: URL
    public let expectedVersion: XMPVersion
    public let preview: XMPSidecarWritePreview?
    fileprivate let folderIdentity: MetadataDirectoryIdentity
    fileprivate let patch: XMPPatch
    fileprivate let sources: [PhotoFile]
    fileprivate let image: PhotoFile?
    fileprivate let fixedDateTimeZone: TimeZone
    fileprivate let locale: Locale
    fileprivate let calendar: Calendar
    fileprivate let validatingCapture: PhotoCapture?
    fileprivate let prepared: PreparedSidecarWrite?
    fileprivate let preparesProjection: Bool
    fileprivate let preservesInheritedCreators: Bool
}

public struct XMPSidecarWriteFailure: LocalizedError, Sendable {
    public enum Publication: Equatable, Sendable {
        case notPublished
        case uncertain
    }

    public let publication: Publication
    public let underlyingError: any Error
    public let intendedVersion: XMPVersion?
    public var errorDescription: String? { underlyingError.localizedDescription }
}

public struct CaptureMetadataWritePlan: Sendable {
    public enum Mode: Equatable, Sendable {
        case sidecar(targets: [PhotoFile])
        case verifyImageOnly
        case embedImages([CaptureMetadataProjection])
    }

    fileprivate let sidecarWrite: XMPSidecarWritePlan
    fileprivate let readOrder: MetadataReadOrder
    public let mode: Mode

    public var destinationURLs: [URL] { MetadataBatchJournal.targets(for: self).map(\.url) }

    public var sidecar: URL { sidecarWrite.sidecar }
    public var expectedVersion: XMPVersion { sidecarWrite.expectedVersion }
}

public enum PairedJPEGMetadataImportMode: String, CaseIterable, Identifiable, Sendable {
    case fillMissing = "Fill Missing Fields"
    case overwritePopulated = "Overwrite from JPEG"

    public var id: Self { self }
}

public struct PairedJPEGMetadataImportPlan: Sendable {
    public struct Change: Sendable {
        public let field: String
        public let before: String?
        public let after: String
    }

    public let write: CaptureMetadataWritePlan
    public let patch: XMPPatch
    public let changes: [Change]
}

public struct CaptureMetadataProjection: Codable, Equatable, Sendable {
    public let image: PhotoFile
    public let sidecar: URL?
    public let sidecarVersion: XMPVersion
    public let recipe: MetadataProjectionRecipe
}

public struct CaptureMetadataSidecarResult: Sendable {
    public let snapshot: XMPSnapshot
    public let previousVersion: XMPVersion
    public let previousSidecar: PhotoFile?
    public let sidecarFile: PhotoFile?
    public let projections: [CaptureMetadataProjection]
    public let imageOnlyCapture: PhotoCapture?
    public let imageFilesChanged: Bool

    public var sidecarRevision: String? { sidecarFile?.revision }
}

public struct MetadataProjectionWriteFailure: LocalizedError, Sendable {
    public let publication: XMPSidecarWriteFailure.Publication
    public let underlyingError: any Error
    public var errorDescription: String? { underlyingError.localizedDescription }
}

fileprivate struct PreparedSidecarWrite: Sendable {
    let before: XMPSnapshot
    let replacement: XMPPacketReplacement?
    let projection: MetadataProjectionRecipe?
}

fileprivate struct MetadataDirectoryIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

public struct MetadataFileChange: Sendable {
    public struct State: Equatable, Sendable {
        public let version: XMPVersion
        public let file: PhotoFile?
    }

    public let url: URL
    public private(set) var before: State
    public private(set) var after: State
    fileprivate let kind: MetadataFileDirectory.Kind
    fileprivate let directoryIdentity: MetadataDirectoryIdentity
    fileprivate let bytes: MetadataByteChanges

    public var byteCount: Int { bytes.byteCount }

    public func source(for direction: ReviewHistoryDirection) -> State { direction == .undo ? after : before }
    public func destination(for direction: ReviewHistoryDirection) -> State { direction == .undo ? before : after }

    /// A verified replay replaces the inode while restoring the same bytes. Older entries then use the new receipt.
    public mutating func rebind(_ expected: State, to verified: State) {
        guard expected.version.exists, expected.version.digest == verified.version.digest else { return }
        if before == expected { before = verified }
        if after == expected { after = verified }
    }

    fileprivate init(url: URL, before: MetadataFileContents, after: MetadataFileContents,
                     kind: MetadataFileDirectory.Kind, identity: MetadataDirectoryIdentity, bytes: MetadataByteChanges) {
        self.url = url
        self.before = Self.state(before, at: url, kind: kind)
        self.after = Self.state(after, at: url, kind: kind)
        self.kind = kind
        directoryIdentity = identity
        self.bytes = bytes
    }

    fileprivate static func state(_ contents: MetadataFileContents, at url: URL, kind: MetadataFileDirectory.Kind) -> State {
        State(version: contents.version,
              file: contents.state.map { PhotoFile(url: url, kind: kind.imageKind ?? .xmp, fileState: $0) })
    }
}

/// Store only the evidence required to inspect an interruption. Undo belongs to the live session.
/// Only UUID directories represent open actions. A single directory rename commits the entire action.
public struct MetadataBatchJournal: Sendable {
    private struct Receipt: Codable {
        let url: URL
        let parent: MetadataDirectoryIdentity
        let kind: MetadataFileDirectory.Kind
        let before: XMPVersion
        let intended: XMPVersion
    }

    public let id: UUID
    public let folder: URL
    private let directory: URL

    public init(root: URL, folder: URL, id: UUID) {
        self.id = id
        self.folder = folder.standardizedFileURL
        directory = Self.jobs(root, folder).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public struct Result: Sendable {
        public let url: URL
        public let outcome: OperationOutcome
        public let detail: String
    }

    fileprivate struct Target: Codable {
        let url: URL
        let sidecar: XMPVersion?
        let image: PhotoFile?
    }

    private var manifest: URL { directory.appending(path: "targets.plist") }
    private var cursor: URL { directory.appending(path: "started") }

    /// The live result and the recovery manifest must describe the same files in publication order.
    fileprivate static func targets(for plan: CaptureMetadataWritePlan) -> [Target] {
        func image(_ file: PhotoFile) -> Target { Target(url: file.url, sidecar: nil, image: file) }
        switch plan.mode {
        case .sidecar(let images):
            return [Target(url: plan.sidecar, sidecar: plan.expectedVersion, image: nil)] + images.map(image)
        case .embedImages(let projections): return projections.map { image($0.image) }
        case .verifyImageOnly: return plan.sidecarWrite.sources.map(image)
        }
    }

    fileprivate func prepare(_ plans: [CaptureMetadataWritePlan]) throws {
        let targets = plans.map(Self.targets(for:))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try PropertyListEncoder().encode(targets).write(to: manifest, options: .atomic)
    }

    fileprivate func start(_ index: Int) throws {
        try Data(String(index).utf8).write(to: cursor, options: .atomic)
    }

    /// An intent is written before exchange. Its presence alone proves no change.
    /// Never replay a write or reconstruct session history during inspection.
    fileprivate func inspect() throws -> [Result] {
        let manager = FileManager.default
        let decoder = PropertyListDecoder()
        let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var receipts = [URL: Receipt]()
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            try Task.checkCancellation()
            let receipt = try decoder.decode(Receipt.self, from: Data(contentsOf: entry))
            guard receipts.updateValue(receipt, forKey: receipt.url) == nil else { throw XMPStoreError.conflict }
        }
        let targets: [[Target]]
        if manager.fileExists(atPath: manifest.path) {
            targets = try decoder.decode([[Target]].self, from: Data(contentsOf: manifest))
        } else {
            // Journals created before the target manifest contain only attempted writes.
            targets = receipts.keys.sorted { $0.path < $1.path }.map { [Target(url: $0, sidecar: nil, image: nil)] }
        }
        var last = -1
        if manager.fileExists(atPath: cursor.path) {
            guard let index = Int(try String(contentsOf: cursor, encoding: .utf8)), targets.indices.contains(index) else {
                throw XMPStoreError.conflict
            }
            last = index
        }
        var results: [Result] = []
        for (index, group) in targets.enumerated() {
            for target in group {
                try Task.checkCancellation()
                let url = target.url
                guard url.isFileURL, url.standardizedFileURL.pathComponents.starts(with: folder.pathComponents) else {
                    throw XMPStoreError.invalidLocation
                }
                func report(_ outcome: OperationOutcome, _ detail: String) {
                    results.append(Result(url: url, outcome: outcome, detail: detail))
                }
                do {
                    if let receipt = receipts.removeValue(forKey: url) {
                        let file = try MetadataFileDirectory(url, kind: receipt.kind)
                        guard try file.identity() == receipt.parent else { throw XMPStoreError.sourceChanged }
                        let version = try file.read(keepingData: false).version
                        if version == receipt.intended { report(.verified, "The saved change matches the requested edit.") }
                        else if version == receipt.before { report(.failed, "The original version is still in place.") }
                        else { report(.uncertain, "The file changed or was replaced.") }
                    } else if index > last {
                        report(.unattempted, "The batch stopped before this photo.")
                    } else if index == last {
                        report(.uncertain, "The write was interrupted before it could be confirmed.")
                    } else {
                        // Reaching the next target proves the preceding one completed.
                        // A no-op has no exchange receipt. Recheck its original version.
                        if let before = target.sidecar {
                            _ = try MetadataFileDirectory(url).checked(before, keepingData: false)
                        } else if target.image?.isCurrent() != true { throw XMPStoreError.sourceChanged }
                        report(.verified, "No change was needed.")
                    }
                } catch {
                    report(.uncertain, error.localizedDescription)
                }
            }
        }
        guard receipts.isEmpty else { throw XMPStoreError.conflict }
        return results
    }

    private static func jobs(_ root: URL, _ folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: key, directoryHint: .isDirectory)
    }

    fileprivate static func pending(root: URL, folder: URL) throws -> [Self] {
        let location = jobs(root, folder)
        guard FileManager.default.fileExists(atPath: location.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil).compactMap {
            guard let id = UUID(uuidString: $0.lastPathComponent) else { return nil }
            return Self(root: root, folder: folder, id: id)
        }
    }

    fileprivate func checkpoint(_ url: URL, parent: MetadataDirectoryIdentity, kind: MetadataFileDirectory.Kind,
                                before: XMPVersion, intended: XMPVersion) throws {
        let receipt = Receipt(url: url, parent: parent, kind: kind, before: before, intended: intended)
        try PropertyListEncoder().encode(receipt).write(to: directory.appending(path: UUID().uuidString), options: .atomic)
    }

    fileprivate func finish() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        let closed = directory.appendingPathExtension("closed")
        try manager.moveItem(at: directory, to: closed)
        try? manager.removeItem(at: closed)
    }
}

public actor XMPStore {
    public func prepareBatch(_ batch: MetadataBatchJournal, plans: [CaptureMetadataWritePlan]) throws {
        try batch.prepare(plans)
    }

    public func startBatchTarget(_ index: Int, in batch: MetadataBatchJournal) throws { try batch.start(index) }

    public func inspectBatch(_ batch: MetadataBatchJournal) throws -> [MetadataBatchJournal.Result] {
        try batch.inspect()
    }

    public func finishBatch(_ batch: MetadataBatchJournal) throws { try batch.finish() }

    public func pendingBatches(root: URL, folder: URL) throws -> [MetadataBatchJournal] {
        try MetadataBatchJournal.pending(root: root, folder: folder)
    }

    private let queue: DispatchSerialQueue
    private let beforePublish: (@Sendable () throws -> Void)?
    private let afterExchange: (@Sendable () -> Void)?
    private var selectionEditorialCache: (digest: Data, values: XMPMetadata, snapshot: XMPSnapshot)?
    private var emptyEditorialPasteCache: (patch: XMPPatch, creators: [String], write: PreparedSidecarWrite)?
    private var emptyLiteralSidecarCache: (patch: XMPPatch, preparesProjection: Bool, write: PreparedSidecarWrite)?

    nonisolated public var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    public init(qos: DispatchQoS = .userInitiated) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: qos)
        beforePublish = nil
        afterExchange = nil
    }

    init(beforePublish: @escaping @Sendable () throws -> Void) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: .userInitiated)
        self.beforePublish = beforePublish
        afterExchange = nil
    }

    init(beforePublish: @escaping @Sendable () throws -> Void, afterExchange: @escaping @Sendable () -> Void) {
        queue = DispatchSerialQueue(label: "FrameReviewCore.XMP", qos: .userInitiated)
        self.beforePublish = beforePublish
        self.afterExchange = afterExchange
    }

    public func read(_ sidecar: URL) throws -> XMPSnapshot {
        try Task.checkCancellation()
        let directory = try MetadataFileDirectory(sidecar)
        let contents = try directory.read()
        try Task.checkCancellation()
        return try contents.snapshot()
    }

    public func readReviewSidecar(for capture: PhotoCapture) throws -> XMPSnapshot {
        try reviewSidecarContents(for: ReviewMetadataSources(capture)).snapshot()
    }

    /// Reads Camera Raw crop metadata through the capture's sidecar and image members.
    public static func readCrop(for capture: PhotoCapture, readOrder: MetadataReadOrder = .default) -> Bool? {
        do {
            try Task.checkCancellation()
            let sources = ReviewMetadataSources(capture)
            for source in readOrder.sources {
                if source == .sidecar {
                    if let sidecar = sources.sidecar, let data = try XMPPacket.readFile(sidecar),
                       let state = try PhotoCropMetadata.state(in: XMPPacket(data)) { return state }
                } else if let url = sources.image(for: source), let image = capture.files.first(where: { $0.url == url }),
                          let state = try PhotoCropMetadata.embeddedState(image) {
                    return state
                }
            }
            return false
        } catch {
            return nil
        }
    }

    public func readReviewMetadata(
        for capture: PhotoCapture, requiresExistingSidecar: Bool = true, readOrder: MetadataReadOrder = .default
    ) throws -> XMPReviewMetadata {
        ReviewTrace.record("metadata_read_begin")
        defer { ReviewTrace.record("metadata_read_end") }
        return try readReviewMetadata(for: capture, requiresExistingSidecar: requiresExistingSidecar,
                                      metadataReaderVersion: .current, readOrder: readOrder)
    }

    private func readReviewMetadata(
        for capture: PhotoCapture, requiresExistingSidecar: Bool = true, metadataReaderVersion: ImageMetadataReaderVersion,
        readOrder: MetadataReadOrder
    ) throws -> XMPReviewMetadata {
        let sources = ReviewMetadataSources(capture, requiresExistingSidecar: requiresExistingSidecar)
        let contents = try reviewSidecarContents(for: sources)
        let (packet, snapshot, sidecarWriteError) = try parseReviewPacket(contents, version: metadataReaderVersion)
        var values: XMPMetadata
        let marks: ReviewMarks
        if sidecarWriteError != nil {
            // Preserve readable fields and ownership without substituting older marks.
            values = snapshot.metadata
            marks = ReviewMarks(rating: try? packet.imageRating(), label: try? packet.labelText(),
                                tagged: packet.photoMechanicReviewTag())
        } else if sources.needsOrderedRead(readOrder) {
            values = try Self.readOrderedValues(from: sources, sidecar: packet, snapshot: snapshot,
                                                order: readOrder, version: metadataReaderVersion)
            marks = try resolveReviewMarks(from: sources, sidecar: packet, readsLabel: true, readsTag: true,
                                           order: readOrder, metadataReaderVersion: metadataReaderVersion)
        } else {
            let embedded = try Self.readEmbeddedReviewProjection(sources.primary, metadataReaderVersion: metadataReaderVersion)
            values = packet.overlay(snapshot, on: embedded.values)
            marks = try resolveReviewMarks(from: sources, sidecar: packet, readsLabel: true, readsTag: true,
                                           order: readOrder,
                                           primaryTIFFPacket: embedded.tiffPacket, primaryNativeImage: embedded.nativeImage,
                                           metadataReaderVersion: metadataReaderVersion)
        }
        marks.apply(to: &values)
        values.iptc[.photoMechanicTag] = marks.tagged.map { .text($0 ? "True" : "False") }
        try Task.checkCancellation()
        let blockedSidecarRevision: String?
        if sidecarWriteError != nil, let url = sources.sidecar, let state = contents.state {
            blockedSidecarRevision = PhotoFile(url: url, kind: .xmp, fileState: state).revision
        } else {
            blockedSidecarRevision = nil
        }
        return XMPReviewMetadata(
            snapshot: snapshot, values: values, portableLabel: marks.portableLabel,
            sidecarWriteError: sidecarWriteError, blockedSidecarRevision: blockedSidecarRevision
        )
    }

    public struct VerifiedInterruptedSidecar: Sendable {
        public let review: XMPReviewMetadata
        public let sidecar: PhotoFile
    }

    public func verifyInterruptedSidecar(
        for capture: PhotoCapture, intended: XMPVersion, readOrder: MetadataReadOrder = .default
    ) throws -> VerifiedInterruptedSidecar {
        guard intended.exists else { throw XMPStoreError.conflict }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let review = try readReviewMetadata(for: capture, requiresExistingSidecar: false, readOrder: readOrder)
        guard review.snapshot.version == intended, review.sidecarWriteError == nil else { throw XMPStoreError.conflict }
        let directory = try MetadataFileDirectory(capture.sidecar)
        let contents = try directory.checked(intended, keepingData: false)
        guard let state = contents.state, try !PhotoLibrary.captureGroupHasChanged(capture) else {
            throw XMPStoreError.sourceChanged
        }
        _ = try MetadataFileDirectory(capture.sidecar).checked(intended, keepingData: false)
        return VerifiedInterruptedSidecar(review: review, sidecar: PhotoFile(url: capture.sidecar, kind: .xmp, fileState: state))
    }

    /// Reads editable editorial fields and the sidecar version for selection editing.
    /// The returned metadata's review marks may be incomplete.
    public func readSelectionEditorialMetadata(
        for capture: PhotoCapture, readOrder: MetadataReadOrder = .default
    ) throws -> (values: XMPMetadata, version: XMPVersion, sidecarWriteError: XMPStoreError?, snapshot: XMPSnapshot) {
        if readOrder.sources.first != .sidecar {
            let review = try readReviewMetadata(for: capture, readOrder: readOrder)
            return (review.values, review.snapshot.version, review.sidecarWriteError, review.snapshot)
        }
        let sources = ReviewMetadataSources(capture)
        let contents = try reviewSidecarContents(for: sources)
        let digest = contents.version.digest
        if let digest, let cached = selectionEditorialCache, cached.digest == digest {
            try Self.requireReadableImage(capture.primary.url, expected: capture.primary)
            try Task.checkCancellation()
            let snapshot = XMPSnapshot(metadata: cached.snapshot.metadata, version: contents.version,
                                       hasExplicitKeywords: cached.snapshot.hasExplicitKeywords,
                                       hasExplicitLabel: cached.snapshot.hasExplicitLabel)
            return (cached.values, contents.version, nil, snapshot)
        }
        let (packet, snapshot, sidecarWriteError) = try parseReviewPacket(contents)
        if let digest, sidecarWriteError == nil, packet.hasCompleteSelectionEditorialMetadata(snapshot) {
            try Self.requireReadableImage(capture.primary.url, expected: capture.primary)
            let values = packet.overlay(snapshot, on: XMPMetadata())
            try Task.checkCancellation()
            selectionEditorialCache = (digest: digest, values: values, snapshot: snapshot)
            return (values, contents.version, nil, snapshot)
        }
        if capture.isPair {
            let values = try Self.readOrderedValues(from: sources, sidecar: packet, snapshot: snapshot, order: readOrder)
            return (values, snapshot.version, sidecarWriteError, snapshot)
        }
        let embedded = try readEmbedded(sources.primary)
        try Task.checkCancellation()
        return (packet.overlay(snapshot, on: embedded), snapshot.version, sidecarWriteError, snapshot)
    }

    private func parseReviewPacket(
        _ current: MetadataFileContents, version: ImageMetadataReaderVersion = .current
    ) throws -> (XMPPacket, XMPSnapshot, XMPStoreError?) {
        let packet = try XMPPacket(current.data, metadataReaderVersion: version)
        do {
            return (packet, try packet.snapshot(version: current.version), nil)
        } catch let error as XMPStoreError {
            let snapshot = XMPSnapshot(
                metadata: packet.readableAuthoritativeFields(), version: current.version,
                hasExplicitKeywords: packet.owns(.keywords), hasExplicitLabel: packet.owns(.label)
            )
            return (packet, snapshot, error)
        }
    }

    /// Copies literal editorial values. A supplied inspector patch is staged in memory against its saved version.
    public func readEditorialMetadataSnapshot(
        for capture: PhotoCapture, applying patch: XMPPatch? = nil, expectedSidecarVersion: XMPVersion? = nil,
        readOrder: MetadataReadOrder = .default
    ) throws -> EditorialMetadataSnapshot {
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let sources = ReviewMetadataSources(capture)
        let contents = try reviewSidecarContents(for: sources)
        try contents.checkSidecar(of: capture, expected: expectedSidecarVersion)
        let packet = try XMPPacket(contents.data)
        var snapshot = EditorialMetadataSnapshot(values: XMPMetadata(), creators: [])
        for source in readOrder.sources.reversed() {
            if source == .sidecar {
                snapshot = try packet.editorialSnapshot(over: snapshot)
            } else if let image = sources.image(for: source) {
                snapshot = try Self.readEditorialEmbeddedSnapshot(image, fallingBackTo: snapshot)
            }
        }
        if let patch {
            let draftPacket = try XMPPacket(nil)
            let before = try draftPacket.snapshot(version: .missing)
            var creators: [String]?
            if patch.creator != .unchanged, snapshot.creators.count > 1 {
                guard case .set(let first) = patch.creator, !first.isEmpty else { throw XMPProperty.creator.unsupported }
                creators = [first] + snapshot.creators.dropFirst()
            }
            _ = try MetadataRenderer.replacementPacket(MetadataRules.captureClears(in: patch), packet: draftPacket,
                                                        before: before, creatorSequence: creators)
            snapshot = try draftPacket.editorialSnapshot(over: snapshot)
        }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        let version = try reviewSidecarContents(for: sources).version
        guard version == contents.version else { throw XMPStoreError.conflict }
        return snapshot
    }

    private struct ReviewMetadataSources {
        let sidecar: URL?
        let primary: URL
        let pairedRaster: URL?
        let expectsSidecar: Bool

        init(_ capture: PhotoCapture, requiresExistingSidecar: Bool = true) {
            self.init(sidecar: capture.reviewSidecar, primary: capture.primary.url,
                      pairedRaster: capture.isPair ? capture.raster?.url : nil,
                      expectsSidecar: requiresExistingSidecar && capture.files.contains { $0.kind == .xmp })
        }

        init(sidecar: URL?, primary: URL, pairedRaster: URL?, expectsSidecar: Bool = false) {
            self.sidecar = sidecar
            self.primary = primary
            self.pairedRaster = pairedRaster == primary ? nil : pairedRaster
            self.expectsSidecar = expectsSidecar
        }

        func needsOrderedRead(_ order: MetadataReadOrder) -> Bool {
            // A single original with a sidecar can reuse its already decoded projection.
            order.sources.first != .sidecar || pairedRaster != nil
        }

        enum Layer {
            case sidecar
            case image(URL)
        }

        func layers(in order: MetadataReadOrder) -> [Layer] {
            var layers: [Layer] = []
            layers.reserveCapacity(3)
            for source in order.sources {
                if source == .sidecar {
                    layers.append(.sidecar)
                } else if let image = image(for: source) {
                    layers.append(.image(image))
                    // Explicit raster companions follow their primary within the JPEG source.
                    if source == .jpeg, let pairedRaster, pairedRaster != image {
                        layers.append(.image(pairedRaster))
                    }
                }
            }
            return layers
        }

        func image(for source: MetadataReadOrder.Source) -> URL? {
            let primaryIsJPEG = JPEGXMPLayout.hasJPEGExtension(primary)
            switch source {
            case .sidecar: return nil
            case .raw: return primaryIsJPEG ? nil : primary
            case .jpeg: return primaryIsJPEG ? primary : pairedRaster
            }
        }
    }

    private static func readOrderedValues(
        from sources: ReviewMetadataSources, sidecar: XMPPacket, snapshot: XMPSnapshot,
        order: MetadataReadOrder, inheriting patch: XMPPatch? = nil, version: ImageMetadataReaderVersion = .current
    ) throws -> XMPMetadata {
        var layers: [(XMPPacket, XMPSnapshot)] = []
        var caption = patch?.captionPlacement != nil
        var keywords = false
        if case .append? = patch?.keywords { keywords = true }
        var appends = patch?.iptcAppends ?? [:]
        var positions = patch?.supplementalCategoryEdits.isEmpty == false
        for source in sources.layers(in: order) {
            let packet: XMPPacket
            let layer: XMPSnapshot
            switch source {
            case .sidecar:
                (packet, layer) = (sidecar, snapshot)
            case .image(let image):
                let inheritance = caption || keywords || positions || !appends.isEmpty
                    ? EmbeddedTemplateInheritance(caption: caption, keywords: keywords, editorial: Set(appends.keys),
                                                  creatorIdentityAppend: nil, supplementalCategoryPositions: positions,
                                                  protectedAppends: appends)
                    : nil
                (packet, layer) = try readEmbeddedSource(image, inheriting: inheritance, version: version)
            }
            if caption && (packet.owns(.caption) || layer.metadata.caption != nil) { caption = false }
            if keywords && layer.hasExplicitKeywords { keywords = false }
            if positions && (packet.ownsEditorialField(.supplementalCategories) || layer.metadata.iptc[.supplementalCategories] != nil) {
                positions = false
            }
            appends = appends.filter { !packet.ownsEditorialField($0.key) && layer.metadata.iptc[$0.key] == nil }
            layers.append((packet, layer))
        }
        return layers.reversed().reduce(XMPMetadata()) { $1.0.overlay($1.1, on: $0) }
    }

    /// A malformed stored packet must not turn into an empty, inheritable layer.
    /// Ordered field reads, delivery checks and GPS enrichment use the same parser.
    static func storedImagePacket(_ image: URL, version: ImageMetadataReaderVersion = .current) throws -> XMPPacket? {
        if JPEGXMPLayout.hasJPEGExtension(image) {
            return try readStoredJPEGEditorial(image, version: version).packet
        }
        if let container = BMFFCaptureMetadata(image: image, version: version) {
            return try storedContainerEditorial(container, image: image, includesAttribution: false,
                                                 metadataReaderVersion: version, requiresReadablePacket: true).packet
        }
        return try TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true)
            .map { try XMPPacket($0, metadataReaderVersion: version) }
    }

    private static func readEmbeddedSource(
        _ image: URL, inheriting: EmbeddedTemplateInheritance? = nil, version: ImageMetadataReaderVersion = .current
    ) throws -> (packet: XMPPacket, snapshot: XMPSnapshot) {
        let embedded = try readEmbeddedReviewProjection(image, metadataReaderVersion: version, inheriting: inheriting)
        var packet: XMPPacket?
        do {
            packet = try embedded.tiffPacket ?? storedImagePacket(image, version: version)
        } catch XMPStoreError.unsupportedJPEG where inheriting == nil {
            // An opaque companion can still travel unchanged with its sidecar.
            // Never treat an actual JPEG with unreadable metadata as empty.
            let jpeg = try CaptureMetadataFile.withFile(image) { file in
                guard file.length >= 2 else { return false }
                return try JPEGXMPLayout.hasJPEGSignature(file.read(0..<2))
            }
            guard jpeg == false else { throw XMPStoreError.unsupportedJPEG }
            packet = nil
        }
        if packet == nil, !JPEGXMPLayout.hasJPEGExtension(image),
           BMFFCaptureMetadata(image: image, version: version) == nil,
           let metadata = embedded.nativeImage.metadata, let data = CGImageMetadataCreateXMPData(metadata, nil) {
            packet = try XMPPacket(data as Data, metadataReaderVersion: version)
        }
        let values = embedded.values
        return (try packet ?? XMPPacket(nil, metadataReaderVersion: version), XMPSnapshot(
            metadata: values, version: .missing,
            hasExplicitKeywords: packet?.owns(.keywords) == true || !values.keywords.isEmpty,
            hasExplicitLabel: packet?.owns(.label) == true || values.label != nil
        ))
    }

    private func reviewSidecarContents(for sources: ReviewMetadataSources) throws -> MetadataFileContents {
        try Task.checkCancellation()
        guard let sidecar = sources.sidecar else { return .missing }
        let contents = try MetadataFileDirectory(sidecar).read()
        try Task.checkCancellation()
        if sources.expectsSidecar, !contents.version.exists {
            throw XMPStoreError.sourceChanged
        }
        return contents
    }

    /// Looks up one rating without decoding image pixels.
    public func readRating(sidecar: URL, embedded image: URL) throws -> Int? {
        let sources = ReviewMetadataSources(sidecar: sidecar, primary: image, pairedRaster: nil)
        return try readReviewMarks(from: sources, readsLabel: false).rating
    }

    /// An empty label is explicit. A nil label was absent from all supplied sources.
    public func readReviewMarks(
        sidecar: URL, embedded image: URL, pairedJPEG: URL? = nil, readOrder: MetadataReadOrder = .default
    ) throws -> XMPReviewMarks {
        let sources = ReviewMetadataSources(sidecar: sidecar, primary: image, pairedRaster: pairedJPEG)
        return try readReviewMarks(from: sources, readsLabel: true, readOrder: readOrder)
    }

    /// An unavailable capture returns nil, so callers can retry without discarding any known marks.
    public func readReviewMarks(
        for captures: [PhotoCapture], readOrder: MetadataReadOrder = .default, forEdit: Bool = false
    ) throws -> [XMPReviewMarks?] {
        let results = try captures.map { capture -> XMPReviewMarks? in
            try Task.checkCancellation()
            do {
                return try readReviewMarks(from: ReviewMetadataSources(capture), readsLabel: true,
                                           readOrder: readOrder, forEdit: forEdit)
            } catch XMPStoreError.unsupportedProperty where !forEdit {
                // A damaged field must not hide independent, readable marks.
                // Use the inspector's partial read without caching a false clear.
                guard let review = try? readReviewMetadata(for: capture, readOrder: readOrder) else { return nil }
                try Task.checkCancellation()
                let tag = review.values.iptc[.photoMechanicTag]
                return XMPReviewMarks(rating: review.values.rating, label: review.portableLabel,
                                      tagged: tag.map { $0 == .text("True") })
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }
        try Task.checkCancellation()
        return results
    }

    private func readReviewMarks(
        from sources: ReviewMetadataSources, readsLabel: Bool, readOrder: MetadataReadOrder = .default,
        forEdit: Bool = false
    ) throws -> XMPReviewMarks {
        try Task.checkCancellation()
        let contents: MetadataFileContents
        do {
            contents = try sources.sidecar.map(MetadataFileDirectory.readSelectedXMP) ?? .missing
        } catch XMPStoreError.invalidLocation where !forEdit && !sources.expectsSidecar {
            contents = .missing
        }
        if contents.data == nil, sources.expectsSidecar {
            throw XMPStoreError.sourceChanged
        }
        let packet = try contents.data.map { try XMPPacket($0) }
        let marks = try resolveReviewMarks(from: sources, sidecar: packet, readsLabel: readsLabel,
                                           readsTag: readsLabel, order: readOrder)
        return XMPReviewMarks(rating: marks.rating?.integer, label: marks.portableLabel, tagged: marks.tagged)
    }

    private struct ReviewMarks {
        var rating: XMPPacket.ImageRating?
        var label: String?
        var classLabel: String?
        var tagged: Bool?
        var blocksLabelFallback = false
        var blocksRatingFallback = false

        var portableLabel: String? { label ?? classLabel }

        func applyRating(to values: inout XMPMetadata) {
            values.rating = rating?.integer
            if case .fractional(let text) = rating {
                values.fractionalRating = text
            } else {
                values.fractionalRating = nil
            }
        }

        func apply(to values: inout XMPMetadata) {
            applyRating(to: &values)
            values.label = label.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// Both the inspector and the lightweight mark reader stop at the first
    /// owner of each field. Reuse an already decoded primary when available.
    private func resolveReviewMarks(
        from sources: ReviewMetadataSources, sidecar: XMPPacket?,
        readsLabel: Bool, readsTag: Bool = false,
        order: MetadataReadOrder = .default, primaryTIFFPacket: XMPPacket? = nil,
        primaryNativeImage: NativeReviewImage? = nil, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> ReviewMarks {
        try Task.checkCancellation()
        var result = ReviewMarks()
        for source in sources.layers(in: order) {
            let needsRating = !result.blocksRatingFallback
            let needsLabel = readsLabel && !result.blocksLabelFallback
            let needsTag = readsTag && result.tagged == nil
            guard needsRating || needsLabel || needsTag else { break }
            let marks: ReviewMarks
            switch source {
            case .sidecar:
                guard let sidecar else { continue }
                let label = needsLabel ? try sidecar.labelText() : nil
                let ownsLabel = needsLabel && sidecar.owns(.label)
                marks = ReviewMarks(rating: needsRating ? try sidecar.imageRating() : nil,
                                    label: label ?? (ownsLabel ? "" : nil),
                                    classLabel: needsLabel ? sidecar.photoMechanicReviewLabel() : nil,
                                    tagged: needsTag ? sidecar.photoMechanicReviewTag() : nil,
                                    blocksLabelFallback: label != nil || ownsLabel,
                                    blocksRatingFallback: needsRating && sidecar.owns(.rating))
            case .image(let image):
                marks = try readEmbeddedReviewMarks(image, readsRating: needsRating, readsLabel: needsLabel,
                                                   readsColorClass: needsLabel && result.classLabel == nil, readsTag: needsTag,
                                                   tiffPacket: image == sources.primary ? primaryTIFFPacket : nil,
                                                   nativeImage: image == sources.primary ? primaryNativeImage : nil,
                                                   metadataReaderVersion: metadataReaderVersion)
            }
            if needsRating {
                result.rating = marks.rating
                result.blocksRatingFallback = marks.rating != nil || marks.blocksRatingFallback
            }
            if needsLabel {
                result.label = marks.label
                result.classLabel = result.classLabel ?? marks.classLabel
                result.blocksLabelFallback = marks.label != nil || marks.blocksLabelFallback
            }
            if needsTag { result.tagged = marks.tagged }
        }
        return result
    }

    private func readEmbeddedReviewMarks(
        _ image: URL, readsRating: Bool, readsLabel: Bool, readsColorClass: Bool, readsTag: Bool = false,
        tiffPacket: XMPPacket? = nil,
        nativeImage: NativeReviewImage? = nil, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> ReviewMarks {
        try Task.checkCancellation()
        let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion)
        let jpegVersion = metadataReaderVersion.jpegHeaders
        let isJPEG = JPEGXMPLayout.hasJPEGExtension(image)
        let packet: XMPPacket?
        if let container {
            packet = try Self.storedContainerEditorial(container, image: image, includesAttribution: false,
                                                       metadataReaderVersion: metadataReaderVersion).packet
        } else if isJPEG {
            packet = try? Self.standardJPEGPacket(JPEGXMPLayout.readHeaderPacket(image, version: jpegVersion),
                                                  metadataReaderVersion: metadataReaderVersion)
        } else {
            // ImageIO can omit TIFF-based RAW marks even when their complete XMP packet is readable.
            packet = tiffPacket ?? Self.storedTIFFReviewPacket(from: image, version: metadataReaderVersion)
        }
        try Task.checkCancellation()
        var marks = ReviewMarks()
        if readsTag { marks.tagged = packet?.photoMechanicReviewTag() }
        if readsRating {
            marks.rating = try? packet?.imageRating()
            if marks.rating == nil {
                marks.rating = Self.storedRAFRating(image, nativeImage: nativeImage, version: metadataReaderVersion)
            }
        }
        if readsLabel {
            marks.label = try? packet?.labelText()
            marks.blocksLabelFallback = marks.label != nil || packet?.owns(.label) == true
            if marks.label == nil, readsColorClass { marks.classLabel = packet?.photoMechanicReviewLabel() }
        }
        let needsNativeRating = readsRating && marks.rating == nil && packet?.owns(.rating) != true
        marks.blocksRatingFallback = readsRating && !needsNativeRating
        let needsNativeLabel = readsLabel && !marks.blocksLabelFallback
            && !(isJPEG && marks.classLabel != nil)
        if container == nil, needsNativeRating || needsNativeLabel {
            try Self.fillImageIOReviewMarks(in: image, rating: &marks.rating, label: &marks.label,
                                           classLabel: &marks.classLabel, readsRating: needsNativeRating,
                                           readsLabel: needsNativeLabel, readsColorClass: readsColorClass,
                                           nativeImage: nativeImage)
        }
        try Task.checkCancellation()
        return marks
    }

    public func readEmbeddedLabel(_ image: URL) throws -> String? {
        try readEmbeddedReviewMarks(image, readsRating: false, readsLabel: true, readsColorClass: false).label
    }

    private final class NativeReviewImage {
        private let image: URL
        private let options = [kCGImageSourceShouldCache: false] as CFDictionary
        lazy var source = CGImageSourceCreateWithURL(image as CFURL, options)
        private lazy var index = source.map(CGImageSourceGetPrimaryImageIndex) ?? 0
        lazy var metadata = source.flatMap { CGImageSourceCopyMetadataAtIndex($0, index, options) }
        lazy var properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, index, options) as? [String: Any] }
        lazy var rafRatingPacket = RAFCameraJPEG.readRatingPacket(image)

        init(_ image: URL) { self.image = image }
    }

    private static func fillImageIOReviewMarks(
        in image: URL, rating: inout XMPPacket.ImageRating?, label: inout String?, classLabel: inout String?,
        readsRating: Bool, readsLabel: Bool, readsColorClass: Bool, nativeImage: NativeReviewImage?
    ) throws {
        let native = nativeImage ?? NativeReviewImage(image)
        guard let source = native.source else {
            try requireReadableImage(image)
            return
        }
        try Task.checkCancellation()
        let metadata = native.metadata
        if let metadata {
            let embedded = embeddedMarks(in: metadata, needsRating: readsRating, needsLabel: readsLabel,
                                         needsColorClass: readsLabel && readsColorClass && classLabel == nil)
            rating = rating ?? embedded.rating
            label = label ?? embedded.label
            classLabel = classLabel ?? embedded.classLabel
        }
        try Task.checkCancellation()
        let properties = readsRating && rating == nil ? native.properties : nil
        if let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
            rating = decodedRating(iptc[kCGImagePropertyIPTCStarRating as String])?.integer.map(XMPPacket.ImageRating.whole)
        }
        if metadata == nil, properties == nil, CGImageSourceGetCount(source) == 0 {
            try requireReadableImage(image)
        }
    }

    private static func storedContainerEditorial(
        _ container: BMFFCaptureMetadata, image: URL, includesAttribution: Bool,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, requiresReadablePacket: Bool = false
    ) throws -> (packet: XMPPacket?, attribution: TIFFCaptureMetadata.Attribution) {
        let stored: BMFFCaptureMetadata.StoredEditorial?
        do {
            stored = try container.storedEditorial(from: image, version: metadataReaderVersion, includesAttribution: includesAttribution,
                                                  requiresReadablePacket: requiresReadablePacket)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw XMPStoreError.invalidPacket
        }
        try Task.checkCancellation()
        guard let stored else { throw XMPStoreError.invalidLocation }
        let packet = try stored.packet.flatMap {
            if requiresReadablePacket { return try XMPPacket($0, metadataReaderVersion: metadataReaderVersion) }
            return try? XMPPacket($0, metadataReaderVersion: metadataReaderVersion)
        }
        try Task.checkCancellation()
        return (packet, stored.attribution)
    }

    private static func usesStoredTIFFReviewLabels(_ fileExtension: String) -> Bool {
        switch fileExtension {
        case "arw", "dng", "nef": true
        default: TIFFCaptureMetadata.usesStoredRAWEditorial(for: fileExtension)
        }
    }

    private static func storedTIFFReviewPacket(from image: URL, version: ImageMetadataReaderVersion) -> XMPPacket? {
        guard usesStoredTIFFReviewLabels(image.pathExtension.lowercased()),
              let data = TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true)
        else { return nil }
        return try? XMPPacket(data, metadataReaderVersion: version)
    }

    private static func standardJPEGPacket(
        _ data: Data?, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPPacket? {
        guard let data else { return nil }
        let packet = try XMPPacket(data, metadataReaderVersion: metadataReaderVersion,
                                   jpegSubjectPolicy: MetadataRenderer.readsNamedJPEGSubjects(metadataReaderVersion) ? .singleUUID : .ordinary)
        guard try !packet.referencesExtendedJPEGPacket() else { return nil }
        return packet
    }

    private static func storedRAFRating(
        _ image: URL, nativeImage: NativeReviewImage?, version: ImageMetadataReaderVersion
    ) -> XMPPacket.ImageRating? {
        guard image.pathExtension.lowercased() == "raf" else { return nil }
        let data: Data?
        if let nativeImage { data = nativeImage.rafRatingPacket }
        else { data = RAFCameraJPEG.readRatingPacket(image) }
        guard let data, let packet = try? XMPPacket(data, metadataReaderVersion: version),
              (try? packet.referencesExtendedJPEGPacket()) == false else { return nil }
        return try? packet.imageRating()
    }

    private static func readJPEGEditorialHeader(
        _ image: URL, version: ImageMetadataReaderVersion = .current,
        preservesSupplementalCategoryPositions: Bool = false, requiresUnambiguousMetadata: Bool = false
    ) throws -> JPEGXMPLayout.HeaderMetadata? {
        try JPEGXMPLayout.readHeaderMetadata(
            image, version: version.jpegHeaders, includesAllLegacyFields: version.readsAllLegacyJPEGFields,
            usesAuthoritativeLegacyFields: version.usesAuthoritativeJPEGFields,
            preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions,
            requiresUnambiguousMetadata: requiresUnambiguousMetadata
        )
    }

    private static func readStoredJPEGEditorial(
        _ image: URL, version: ImageMetadataReaderVersion = .current
    ) throws -> (header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?) {
        guard let header = try readJPEGEditorialHeader(
            image, version: version, preservesSupplementalCategoryPositions: true, requiresUnambiguousMetadata: true
        ), !header.hasUnreadableLegacyMetadata, header.legacyUnreadableDatasets.isEmpty else {
            throw XMPStoreError.unsupportedJPEG
        }
        let packet = try standardJPEGPacket(header.packet, metadataReaderVersion: version)
        if header.packet != nil, packet == nil { throw XMPStoreError.unsupportedJPEG }
        return (header, packet)
    }

    private static func embeddedMarks(
        in metadata: CGImageMetadata, needsRating: Bool, needsLabel: Bool, needsColorClass: Bool = false
    ) -> (rating: XMPPacket.ImageRating?, label: String?, classLabel: String?) {
        var rating = needsRating
            ? decodedRating(CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString))
            : nil
        var label = needsLabel
            ? CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Label" as CFString) as String?
            : nil
        let classProperty = XMPProperty.photoMechanicColorClass
        var classLabel = needsColorClass && label == nil
            ? PhotoMechanicReviewClass.label(
                CGImageMetadataCopyStringValueWithPath(metadata, nil, classProperty.qualifiedName as CFString) as String?
            )
            : nil
        guard (needsRating && rating == nil) || (needsLabel && label == nil),
              let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return (rating, label, classLabel) }
        for tag in tags {
            let namespace = CGImageMetadataTagCopyNamespace(tag) as String?
            if namespace == XMPProperty.xmp {
                let name = CGImageMetadataTagCopyName(tag) as String?
                if needsRating, rating == nil, name == XMPProperty.rating.name {
                    rating = decodedRating(CGImageMetadataTagCopyValue(tag))
                }
                if needsLabel, label == nil, name == XMPProperty.label.name {
                    label = CGImageMetadataTagCopyValue(tag) as? String
                }
            } else if needsColorClass, label == nil, classLabel == nil,
                      namespace == classProperty.namespace, CGImageMetadataTagCopyName(tag) as String? == classProperty.name {
                classLabel = PhotoMechanicReviewClass.label(CGImageMetadataTagCopyValue(tag) as? String)
            }
            if (!needsRating || rating != nil) && (!needsLabel || label != nil) { break }
        }
        return (rating, label, classLabel)
    }

    private static func decodedRating(_ value: Any?) -> XMPPacket.ImageRating? {
        if let number = value as? NSNumber { return XMPPacket.parseRating(number.stringValue) }
        return (value as? String).flatMap(XMPPacket.parseRating)
    }

    public func readEmbedded(_ image: URL) throws -> XMPMetadata {
        try Self.readEmbeddedForReview(image)
    }

    private static func readEditorialEmbeddedSnapshot(
        _ image: URL, fallingBackTo fallback: EditorialMetadataSnapshot
    ) throws -> EditorialMetadataSnapshot {
        try Task.checkCancellation()
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let projected = try readStoredRAWEditorial(stored, version: .current, requiresReadablePacket: true)
            let legacyCreators = stored.legacy?.creators ?? []
            let creators = legacyCreators.isEmpty ? projected.values.creator.map { [$0] } ?? [] : legacyCreators
            return try mergeEditorialSource(projected.values, creators: creators, packet: projected.packet, fallback: fallback)
        }
        let nativeImage: NativeReviewImage
        var values: XMPMetadata
        let jpeg: (header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?)?

        if JPEGXMPLayout.hasJPEGExtension(image) {
            nativeImage = NativeReviewImage(image)
            guard nativeImage.source != nil else { throw XMPStoreError.invalidLocation }
            let stored = try readStoredJPEGEditorial(image)
            jpeg = stored
            values = try readAuthoritativeJPEGValues(
                stored.header, packet: stored.packet, nativeImage: nativeImage, metadataReaderVersion: .current, inheriting: nil
            )
        } else {
            let embedded = try readEmbeddedReviewProjection(image, requiresReadableMetadata: true)
            nativeImage = embedded.nativeImage
            values = embedded.values
            jpeg = nil
        }

        let iptc = nativeImage.properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
        var creators = values.creator.map { [$0] } ?? []
        let nativeCreators = imageIOStrings(iptc[kCGImagePropertyIPTCByline as String])
        if nativeCreators.first == values.creator && !nativeCreators.isEmpty { creators = nativeCreators }

        let packet: XMPPacket?
        if let jpeg {
            packet = jpeg.packet
            if !jpeg.header.legacyCreators.isEmpty { creators = jpeg.header.legacyCreators }
            if let categories = jpeg.header.legacyEditorial[.supplementalCategories] {
                values.iptc[.supplementalCategories] = categories
            }
        } else if let container = BMFFCaptureMetadata(image: image) {
            packet = try storedContainerEditorial(
                container, image: image, includesAttribution: false, requiresReadablePacket: true
            ).packet
        } else if let data = try TIFFCaptureMetadata.readEditorialPacketForInheritance(from: image) {
            packet = try XMPPacket(data)
        } else if let metadata = nativeImage.metadata, let data = CGImageMetadataCreateXMPData(metadata, nil) {
            packet = try XMPPacket(data as Data)
        } else {
            packet = nil
        }
        return try mergeEditorialSource(values, creators: creators, packet: packet, fallback: fallback)
    }

    private static func mergeEditorialSource(
        _ values: XMPMetadata, creators: [String], packet: XMPPacket?, fallback: EditorialMetadataSnapshot
    ) throws -> EditorialMetadataSnapshot {
        let parsed = try packet ?? XMPPacket(nil)
        let snapshot = XMPSnapshot(metadata: values, version: .missing,
                                   hasExplicitKeywords: parsed.owns(.keywords) || !values.keywords.isEmpty)
        let merged = parsed.overlay(snapshot, on: fallback.values)
        let byline = creators.isEmpty && !parsed.owns(.creator) ? fallback.creators : creators
        return try parsed.editorialSnapshot(over: EditorialMetadataSnapshot(values: merged, creators: byline))
    }

    private static func readEmbeddedForReview(
        _ image: URL, requiresReadableMetadata: Bool = false, metadataReaderVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPMetadata {
        try readEmbeddedReviewProjection(image, requiresReadableMetadata: requiresReadableMetadata,
                                        metadataReaderVersion: metadataReaderVersion).values
    }

    private static func readEmbeddedReviewProjection(
        _ image: URL, requiresReadableMetadata: Bool = false, metadataReaderVersion: ImageMetadataReaderVersion = .current,
        inheriting: EmbeddedTemplateInheritance? = nil
    ) throws -> (values: XMPMetadata, tiffPacket: XMPPacket?, nativeImage: NativeReviewImage) {
        try Task.checkCancellation()
        let nativeImage = NativeReviewImage(image)
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let result = try readStoredRAWEditorial(stored, version: metadataReaderVersion,
                                                    requiresReadablePacket: requiresReadableMetadata || inheriting?.requiresReadablePacket == true,
                                                    inheriting: inheriting)
            return (result.values, result.packet, nativeImage)
        }
        let fileExtension = image.pathExtension.lowercased()
        let usesStoredLabels = usesStoredTIFFReviewLabels(fileExtension)
        var storedTIFFPacket: XMPPacket?
        var storedTIFFDate: TIFFCaptureMetadata.EditorialDate?
        if BMFFCaptureMetadata(image: image, version: metadataReaderVersion) == nil,
           TIFFCaptureMetadata.mayContainClassicTIFF(image) {
            storedTIFFDate = TIFFCaptureMetadata.readEditorialDate(from: image) { data in
                let packet = try? XMPPacket(data, metadataReaderVersion: metadataReaderVersion)
                if usesStoredLabels { storedTIFFPacket = packet }
                return try? packet?.editorialValue(.dateCreated)
            }
        }
        // ImageIO can omit editorial data even when the RAW's on-disk XMP is readable.
        let storedSnapshot = storedTIFFPacket.flatMap { try? $0.snapshot(version: .missing) }
        var result = try Self.readEmbeddedIfAvailable(image, metadataReaderVersion: metadataReaderVersion, requiresStoredJPEGDate: true,
                                                       storedNikonPacket: fileExtension == "nef" ? storedTIFFPacket : nil,
                                                       requiresReadableMetadata: requiresReadableMetadata && storedSnapshot == nil,
                                                       nativeImage: nativeImage, inheriting: inheriting)
        if let packet = storedTIFFPacket {
            if let inheriting {
                try packet.validateJPEGInheritance(caption: inheriting.caption, keywords: inheriting.keywords, editorial: inheriting.editorial)
                _ = try packet.inheritedEditorialAppends(inheriting.protectedAppends, version: metadataReaderVersion)
            }
            if let storedSnapshot { result = packet.overlay(storedSnapshot, on: result) }
            if let label = try? packet.labelText() { result.label = label }
            if let colorClass = try? packet.editorialValue(.photoMechanicColorClass),
               case .text(let number) = colorClass, PhotoMechanicReviewClass.label(number) != nil {
                result.iptc[.photoMechanicColorClass] = colorClass
            }
        }
        if let storedTIFFDate { result.iptc[.dateCreated] = storedTIFFDate.value }
        try Task.checkCancellation()
        return (result, storedTIFFPacket, nativeImage)
    }

    private static func readEmbeddedIfAvailable(
        _ image: URL, metadataReaderVersion: ImageMetadataReaderVersion = .current,
        requiresStoredJPEGDate: Bool = false, storedNikonPacket: XMPPacket? = nil,
        requiresReadableMetadata: Bool = false, nativeImage: NativeReviewImage? = nil,
        inheriting: EmbeddedTemplateInheritance? = nil
    ) throws -> XMPMetadata {
        do {
            return try Self.readEmbeddedValues(image, metadataReaderVersion: metadataReaderVersion,
                                               requiresStoredJPEGDate: requiresStoredJPEGDate,
                                               storedNikonPacket: storedNikonPacket,
                                               requiresReadableMetadata: requiresReadableMetadata, inheriting: inheriting, nativeImage: nativeImage)
        } catch XMPStoreError.invalidLocation {
            if requiresReadableMetadata || (inheriting != nil && storedNikonPacket == nil && JPEGXMPLayout.hasJPEGExtension(image))
                || (metadataReaderVersion.usesStoredContainerEditorial
                && BMFFCaptureMetadata(image: image, version: metadataReaderVersion) != nil) {
                throw XMPStoreError.invalidLocation
            }
            try Self.requireReadableImage(image)
            return XMPMetadata()
        }
    }

    // A readable capture can still have useful sidecar metadata without an ImageIO decoder.
    private static func requireReadableImage(_ image: URL, expected: PhotoFile? = nil) throws {
        try Task.checkCancellation()
        guard image.isFileURL, PhotoFile.Kind.from(extension: image.pathExtension)?.isImage == true else {
            throw XMPStoreError.invalidLocation
        }
        let descriptor = image.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw XMPStoreError.invalidLocation }
        defer { close(descriptor) }
        var state = stat()
        guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFREG else {
            throw XMPStoreError.invalidLocation
        }
        if let expected, PhotoFile(url: image, kind: expected.kind, fileState: state) != expected {
            throw XMPStoreError.sourceChanged
        }
    }

    private static func readStoredRAWEditorial(
        _ stored: TIFFCaptureMetadata.StoredRAWEditorial, version: ImageMetadataReaderVersion,
        requiresReadablePacket: Bool, inheriting: EmbeddedTemplateInheritance? = nil
    ) throws -> (values: XMPMetadata, packet: XMPPacket?) {
        try Task.checkCancellation()
        let packet = stored.packet.flatMap { try? XMPPacket($0, metadataReaderVersion: version) }
        if requiresReadablePacket, stored.hasXMPTag, packet == nil { throw XMPStoreError.invalidPacket }
        if let packet, let inheriting {
            try packet.validateJPEGInheritance(caption: inheriting.caption, keywords: inheriting.keywords,
                                               editorial: inheriting.editorial)
        }
        if let inheriting {
            let neededDatasets = Set(inheriting.editorial.compactMap { field in
                packet?.ownsEditorialField(field) == true ? nil : field.descriptor.legacyDataset?.dataset
            }).union(inheriting.caption && packet?.owns(.caption) != true ? [120] : [])
                .union(inheriting.keywords && packet?.owns(.keywords) != true ? [25] : [])
            let unreadable = (stored.legacy?.unreadableDatasets ?? [])
                .union(stored.legacy?.imageIORecordCounts.keys.map { $0 } ?? [])
            if !neededDatasets.isEmpty, stored.hasUnreadableIPTC || !neededDatasets.isDisjoint(with: unreadable) {
                throw XMPStoreError.invalidPacket
            }
        }
        let legacy = stored.legacy?.fields ?? XMPMetadata()
        var values = packet?.readableAuthoritativeFields() ?? XMPMetadata()
        if packet?.owns(.caption) != true { values.caption = legacy.caption ?? stored.attribution.caption }
        if packet?.owns(.headline) != true { values.headline = legacy.headline }
        if packet?.owns(.keywords) != true { values.keywords = legacy.keywords }
        if packet?.owns(.creator) != true { values.creator = legacy.creator ?? stored.attribution.creator }
        if packet?.owns(.credit) != true { values.credit = legacy.credit }
        if packet?.owns(.copyright) != true { values.copyright = legacy.copyright ?? stored.attribution.copyright }
        for (field, value) in legacy.iptc where packet?.ownsEditorialField(field) != true {
            values.iptc[field] = value
        }
        if let packet, let inheriting {
            if let addition = inheriting.creatorIdentityAppend {
                values.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: addition)
            }
            if inheriting.supplementalCategoryPositions, packet.ownsEditorialField(.supplementalCategories) {
                values.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
            }
            values.iptc.merge(try packet.inheritedEditorialAppends(inheriting.protectedAppends, version: version)) { _, stored in stored }
        }
        try Task.checkCancellation()
        return (values, packet)
    }

    private static func readEmbeddedValues(
        _ image: URL, metadataReaderVersion: ImageMetadataReaderVersion,
        requiresStoredJPEGDate: Bool = false, storedNikonPacket: XMPPacket? = nil,
        requiresReadableMetadata: Bool = false, inheriting: EmbeddedTemplateInheritance? = nil,
        nativeImage: NativeReviewImage? = nil
    ) throws -> XMPMetadata {
        try Task.checkCancellation()
        let creatorIdentityAppend = inheriting?.creatorIdentityAppend
        let inheritsSupplemental = inheriting?.supplementalCategoryPositions == true
        let protectedAppends = inheriting?.protectedAppends ?? [:]
        let requiresReadablePacket = inheriting?.requiresReadablePacket == true
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            return try readStoredRAWEditorial(stored, version: metadataReaderVersion,
                                              requiresReadablePacket: requiresReadablePacket || requiresReadableMetadata,
                                              inheriting: inheriting).values
        }
        if metadataReaderVersion.usesStoredContainerEditorial, let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion) {
            let stored = try storedContainerEditorial(
                container, image: image, includesAttribution: true,
                metadataReaderVersion: metadataReaderVersion, requiresReadablePacket: requiresReadablePacket
            )
            var result = XMPPacket.containerMetadata(stored.packet, attribution: stored.attribution)
            if let packet = stored.packet {
                if let creatorIdentityAppend {
                    result.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: creatorIdentityAppend)
                }
                if inheritsSupplemental {
                    result.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
                }
                result.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
            return result
        }
        // ImageIO can omit fields or normalize their positions and qualifiers.
        let inheritancePacket: XMPPacket?
        if requiresReadablePacket {
            inheritancePacket = try TIFFCaptureMetadata.readEditorialPacketForInheritance(from: image).map {
                try XMPPacket($0, metadataReaderVersion: metadataReaderVersion)
            }
        } else if creatorIdentityAppend != nil,
                  let data = TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true) {
            inheritancePacket = try? XMPPacket(data, metadataReaderVersion: metadataReaderVersion)
        } else {
            inheritancePacket = nil
        }
        let tiffCreatorIdentity = try creatorIdentityAppend.flatMap { try inheritancePacket?.creatorIdentity(beforeAppending: $0) }
        let tiffSupplemental = inheritsSupplemental
            ? try inheritancePacket?.editorialValue(.supplementalCategories, forEmbedding: true) : nil
        let tiffAppends = try inheritancePacket?.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion) ?? [:]
        // A readable Nikon XMP packet survives missing or damaged image data.
        let storedNikonMetadata = try? storedNikonPacket?.metadata(normalizesEmptyLabel: false)
        let native = nativeImage ?? NativeReviewImage(image)
        let rafRating = storedRAFRating(image, nativeImage: native, version: metadataReaderVersion)
        guard let source = native.source else {
            if let storedNikonMetadata { return storedNikonMetadata }
            if let rafRating {
                var metadata = XMPMetadata()
                ReviewMarks(rating: rafRating).applyRating(to: &metadata)
                return metadata
            }
            throw XMPStoreError.invalidLocation
        }
        try Task.checkCancellation()
        var result = XMPMetadata()
        var hasStoredKeywords = false
        var hasDecodedMetadata = false
        let readsAllLegacyJPEGFields = metadataReaderVersion.readsAllLegacyJPEGFields
        let jpegHeader = try? readJPEGEditorialHeader(
            image, version: metadataReaderVersion, preservesSupplementalCategoryPositions: inheritsSupplemental,
            requiresUnambiguousMetadata: !protectedAppends.isEmpty
        )
        try Task.checkCancellation()
        if requiresReadablePacket, JPEGXMPLayout.hasJPEGExtension(image), jpegHeader == nil {
            throw XMPStoreError.unsupportedJPEG
        }
        let packet = try? standardJPEGPacket(jpegHeader?.packet, metadataReaderVersion: metadataReaderVersion)
        if metadataReaderVersion.usesAuthoritativeJPEGFields, let jpegHeader {
            return try readAuthoritativeJPEGValues(jpegHeader, packet: packet, nativeImage: native,
                                                   metadataReaderVersion: metadataReaderVersion, inheriting: inheriting)
        }
        // Prefer stored Nikon XMP because ImageIO can substitute the camera's EXIF Artist.
        let rawPacket = storedNikonPacket ?? packet
        let rawMetadata = storedNikonMetadata ?? (try? rawPacket?.metadata(normalizesEmptyLabel: false))
        let rawEditorial = rawMetadata?.iptc ?? [:]
        if let rawPacket, let values = rawMetadata {
            result = values
            hasStoredKeywords = try rawPacket.hasExplicitKeywords()
        } else if let metadata = native.metadata {
            let packet = CGImageMetadataCreateXMPData(metadata, nil).flatMap {
                try? XMPPacket($0 as Data, metadataReaderVersion: metadataReaderVersion)
            }
            if let packet, let values = try? packet.metadata(normalizesEmptyLabel: false) {
                result = values
                if let creatorIdentityAppend, tiffCreatorIdentity == nil {
                    result.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: creatorIdentityAppend)
                }
                if inheritsSupplemental, tiffSupplemental == nil {
                    result.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
                }
                hasStoredKeywords = try packet.hasExplicitKeywords()
                hasDecodedMetadata = true
            } else {
                result.label = Self.embeddedMarks(in: metadata, needsRating: false, needsLabel: true).label
            }
            if inheritancePacket == nil, let packet {
                result.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
        }
        if let tiffCreatorIdentity { result.iptc[.creatorIdentity] = tiffCreatorIdentity }
        if let tiffSupplemental { result.iptc[.supplementalCategories] = tiffSupplemental }
        result.iptc.merge(tiffAppends) { _, stored in stored }
        if result.label == nil { result.label = try? rawPacket?.labelText() }
        let storedJPEG = readsAllLegacyJPEGFields && jpegHeader != nil
            ? rawPacket?.readableJPEGFields(from: rawMetadata) : nil
        let hasStoredJPEGCreator = storedJPEG?.hasCreator == true
        let usesStoredJPEGDate = requiresStoredJPEGDate && JPEGXMPLayout.hasJPEGExtension(image)
        if usesStoredJPEGDate {
            // ImageIO merges EXIF capture time into the editorial field even when the image has no editorial date.
            result.iptc[.dateCreated] = (try? rawPacket?.editorialValue(.dateCreated)) ?? jpegHeader?.legacyEditorial[.dateCreated]
        }
        if let jpegHeader {
            if !usesStoredJPEGDate, let date = rawEditorial[.dateCreated] ?? jpegHeader.legacyEditorial[.dateCreated] {
                result.iptc[.dateCreated] = date
            }
            // Read repeated Writer/Editor records directly, including extended IIM length headers.
            if let writers = rawEditorial[.captionWriter] ?? jpegHeader.legacyEditorial[.captionWriter] {
                result.iptc[.captionWriter] = writers
            }
            let taxonomyFields: [IPTCField] = [.subjectCodes, .intellectualGenre]
            for field in taxonomyFields {
                result.iptc[field] = rawEditorial[field] ?? jpegHeader.legacyEditorial[field]
            }
            if readsAllLegacyJPEGFields {
                // ImageIO can synthesize an incomplete field from only the short IIM datasets.
                let legacy = jpegHeader.legacy
                let stored = storedJPEG?.metadata
                result.caption = stored?.caption ?? legacy.caption ?? result.caption
                result.headline = stored?.headline ?? legacy.headline ?? result.headline
                result.creator = hasStoredJPEGCreator ? stored?.creator : legacy.creator ?? result.creator
                result.credit = stored?.credit ?? legacy.credit ?? result.credit
                result.copyright = stored?.copyright ?? legacy.copyright ?? result.copyright
                if let storedJPEG, storedJPEG.hasKeywords {
                    result.keywords = storedJPEG.metadata.keywords
                    hasStoredKeywords = true
                } else if !legacy.keywords.isEmpty {
                    result.keywords = legacy.keywords
                    hasStoredKeywords = true
                }
                if let stored, rawMetadata == nil { result.iptc.merge(stored.iptc) { _, explicit in explicit } }
                for (field, value) in legacy.iptc where stored?.iptc[field] == nil {
                    result.iptc[field] = value
                }
            }
        }
        try Task.checkCancellation()
        if let rafRating {
            ReviewMarks(rating: rafRating).applyRating(to: &result)
        }
        let properties = native.properties
        if properties == nil, jpegHeader == nil, storedNikonMetadata == nil, rafRating == nil,
           requiresReadableMetadata ? !hasDecodedMetadata : CGImageSourceGetCount(source) == 0 {
            throw XMPStoreError.invalidLocation
        }
        guard let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] else {
            return result
        }
        let text = iptc.compactMapValues { value in
            return (value as? String) ?? (value as? [String])?.first
        }
        if !result.hasExplicitRating {
            let legacy = (iptc[kCGImagePropertyIPTCStarRating as String] as? Int)
                ?? text[kCGImagePropertyIPTCStarRating as String].flatMap(Int.init)
            result.rating = legacy.flatMap { (-1...5).contains($0) ? $0 : nil }
        }
        if !hasStoredKeywords {
            result.keywords = (iptc[kCGImagePropertyIPTCKeywords as String] as? [String])
                ?? text[kCGImagePropertyIPTCKeywords as String].map { [$0] }
                ?? []
        }
        result.caption = result.caption ?? text[kCGImagePropertyIPTCCaptionAbstract as String]
        result.headline = result.headline ?? text[kCGImagePropertyIPTCHeadline as String]
        if !hasStoredJPEGCreator { result.creator = result.creator ?? text[kCGImagePropertyIPTCByline as String] }
        result.credit = result.credit ?? text[kCGImagePropertyIPTCCredit as String]
        result.copyright = result.copyright ?? text[kCGImagePropertyIPTCCopyrightNotice as String]
        var editorial = result.iptc
        for (field, key, parentKey, kind) in IPTCField.imageIOFields where editorial[field] == nil {
            if usesStoredJPEGDate, field == .dateCreated { continue }
            if jpegHeader != nil, field == .subjectCodes || field == .intellectualGenre { continue }
            editorial[field] = imageIOEditorialValue(field, key: key, parentKey: parentKey, kind: kind, in: iptc)
        }
        result.iptc = editorial
        return result
    }

    private static func imageIOValue(_ key: String, parentKey: String? = nil, in iptc: [String: Any]) -> Any? {
        let source = parentKey.map { iptc[$0] as? [String: Any] ?? [:] } ?? iptc
        return source[key]
    }

    private static func imageIOStrings(_ value: Any?) -> [String] {
        (value as? [String]) ?? (value as? String).map { [$0] } ?? []
    }

    private static func imageIOEditorialValue(
        _ field: IPTCField, key: String, parentKey: String?, kind: IPTCFieldKind, in iptc: [String: Any]
    ) -> IPTCValue? {
        let value = imageIOValue(key, parentKey: parentKey, in: iptc)
        let strings = imageIOStrings(value)
        switch field {
        case .subjectCodes:
            var seen = Set<String>()
            let codes = strings.compactMap(JPEGIPTC.subjectCode(from:)).filter { seen.insert($0).inserted }
            return codes.isEmpty ? nil : .list(codes)
        case .intellectualGenre:
            let genres = Set(strings.compactMap(JPEGIPTC.intellectualGenre(from:)))
            return genres.count == 1 ? genres.first.map(IPTCValue.text) : nil
        case .captionWriter:
            return strings.isEmpty ? nil : .text(strings.joined(separator: "; "))
        default:
            break
        }
        switch kind {
        case .orderedList, .unorderedList:
            return strings.isEmpty ? nil : .list(strings)
        case .dateTime:
            let time = iptc[kCGImagePropertyIPTCTimeCreated as String] as? String
            return strings.first.flatMap { IPTCLegacyDate.xmpValue(date: $0, time: time) }.map(IPTCValue.text)
        default:
            return (strings.first ?? (value as? NSNumber)?.stringValue).map(IPTCValue.text)
        }
    }

    private static func readAuthoritativeJPEGValues(
        _ header: JPEGXMPLayout.HeaderMetadata, packet: XMPPacket?, nativeImage: NativeReviewImage,
        metadataReaderVersion: ImageMetadataReaderVersion, inheriting: EmbeddedTemplateInheritance?,
        physicallyStoredOnly: Bool = false
    ) throws -> XMPMetadata {
        let inheritsSupplemental = inheriting?.supplementalCategoryPositions == true
        let protectedAppends = inheriting?.protectedAppends ?? [:]
        if inheriting?.requiresReadablePacket == true, header.packet != nil, packet == nil {
            throw XMPStoreError.unsupportedJPEG
        }
        if header.hasUnreadableLegacyMetadata, protectedAppends.keys.contains(where: {
            $0.descriptor.legacyDataset != nil && packet?.ownsEditorialField($0) != true
        }) {
            throw XMPStoreError.unsupportedJPEG
        }
        if let packet, let inheriting {
            try packet.validateJPEGInheritance(caption: inheriting.caption, keywords: inheriting.keywords,
                                               editorial: inheriting.editorial)
        }
        var stored = packet?.readableAuthoritativeFields() ?? XMPMetadata()
        if let packet {
            stored.iptc.merge(try packet.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, value in value }
        }
        if let addition = inheriting?.creatorIdentityAppend, let packet {
            stored.iptc[.creatorIdentity] = try packet.creatorIdentity(beforeAppending: addition)
        }
        if inheritsSupplemental, let packet {
            stored.iptc[.supplementalCategories] = try packet.editorialValue(.supplementalCategories, forEmbedding: true)
        }
        var fallback = XMPMetadata()
        if !physicallyStoredOnly, packet == nil, let native = nativeImage.metadata {
            let xmp = CGImageMetadataCreateXMPData(native, nil).flatMap {
                try? XMPPacket($0 as Data, metadataReaderVersion: metadataReaderVersion)
            }
            if let xmp, let parsed = try? xmp.metadata(normalizesEmptyLabel: false) {
                fallback = parsed
                if let addition = inheriting?.creatorIdentityAppend {
                    fallback.iptc[.creatorIdentity] = try xmp.creatorIdentity(beforeAppending: addition)
                }
                if inheritsSupplemental, header.legacy.iptc[.supplementalCategories] == nil {
                    fallback.iptc[.supplementalCategories] = try xmp.editorialValue(.supplementalCategories, forEmbedding: true)
                }
            } else {
                fallback.label = embeddedMarks(in: native, needsRating: false, needsLabel: true).label
            }
            if let xmp {
                fallback.iptc.merge(try xmp.inheritedEditorialAppends(protectedAppends, version: metadataReaderVersion)) { _, stored in stored }
            }
        }
        try Task.checkCancellation()
        let properties = physicallyStoredOnly && header.legacyImageIORecordCounts.isEmpty ? nil : nativeImage.properties
        let iptc = properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]

        func permitsImageIO(_ id: UInt8, strings: [String], inheriting: Bool) throws -> Bool {
            if header.legacyOwnedDatasets.contains(id) {
                if inheriting, header.legacyUnreadableDatasets.contains(id) { throw XMPStoreError.invalidText }
                return false
            }
            guard let count = header.legacyImageIORecordCounts[id] else { return !physicallyStoredOnly }
            let values = strings.filter { !$0.isEmpty }
            let complete = values.count == count && values.allSatisfy { $0.unicodeScalars.allSatisfy(XMPPacket.isXMLCharacter) }
            if inheriting, !complete { throw XMPStoreError.invalidText }
            return complete
        }

        func choose<T>(
            _ property: XMPProperty, _ id: UInt8, _ stored: T?, _ legacy: T?, _ normalized: T?,
            _ imageIOKey: CFString, inheriting: Bool = false, values: ([String]) -> T?
        ) throws -> T? {
            if packet?.owns(property) == true { return stored }
            if let legacy { return legacy }
            let strings = imageIOStrings(iptc[imageIOKey as String])
            guard try permitsImageIO(id, strings: strings, inheriting: inheriting) else { return nil }
            if header.legacyImageIORecordCounts[id] != nil { return values(strings.filter { !$0.isEmpty }) }
            // With a standard packet, a caption or creator outside XMP and physical IIM can be synthesized from EXIF.
            if packet != nil, id == 120 || id == 80 { return nil }
            return normalized ?? values(strings)
        }

        let legacy = header.legacy
        var result = stored
        if !physicallyStoredOnly, packet?.owns(.rating) != true {
            result.rating = fallback.rating ?? decodedRating(iptc[kCGImagePropertyIPTCStarRating as String])?.integer
            result.fractionalRating = fallback.fractionalRating
        }
        if packet?.owns(.label) != true { result.label = fallback.label }

        result.caption = try choose(.caption, 120, stored.caption, legacy.caption, fallback.caption,
                                    kCGImagePropertyIPTCCaptionAbstract, inheriting: inheriting?.caption == true) { $0.first }
        result.headline = try choose(.headline, 105, stored.headline, legacy.headline, fallback.headline,
                                  kCGImagePropertyIPTCHeadline) { $0.first }
        result.creator = try choose(.creator, 80, stored.creator, legacy.creator, fallback.creator,
                                 kCGImagePropertyIPTCByline) { $0.first }
        result.credit = try choose(.credit, 110, stored.credit, legacy.credit, fallback.credit,
                                kCGImagePropertyIPTCCredit) { $0.first }
        result.copyright = try choose(.copyright, 116, stored.copyright, legacy.copyright, fallback.copyright,
                                   kCGImagePropertyIPTCCopyrightNotice) { $0.first }
        let legacyKeywords = legacy.keywords.isEmpty ? nil : legacy.keywords
        let normalizedKeywords = fallback.keywords.isEmpty ? nil : fallback.keywords
        result.keywords = try choose(.keywords, 25, stored.keywords, legacyKeywords, normalizedKeywords,
                                     kCGImagePropertyIPTCKeywords, inheriting: inheriting?.keywords == true) {
            $0.filter { !$0.isEmpty }
        } ?? []

        var editorial = stored.iptc
        let legacyEditorial = legacy.iptc
        let nativeEditorial = fallback.iptc
        if physicallyStoredOnly {
            for (field, value) in legacyEditorial where packet?.ownsEditorialField(field) != true {
                editorial[field] = value
            }
        }
        for (field, key, parentKey, kind) in IPTCField.imageIOFields
            where editorial[field] == nil && packet?.ownsEditorialField(field) != true {
            if let value = legacyEditorial[field] {
                editorial[field] = value
                continue
            }
            // ImageIO can substitute the EXIF capture date for a missing editorial date.
            if field == .dateCreated { continue }
            if let id = field.descriptor.legacyDataset?.dataset {
                let strings = imageIOStrings(imageIOValue(key, parentKey: parentKey, in: iptc))
                guard try permitsImageIO(id, strings: strings, inheriting: inheriting?.editorial.contains(field) == true)
                else { continue }
                if header.legacyImageIORecordCounts[id] != nil {
                    let filtered = [key: strings.filter { !$0.isEmpty }]
                    editorial[field] = imageIOEditorialValue(field, key: key, parentKey: nil, kind: kind, in: filtered)
                    continue
                }
            }
            editorial[field] = nativeEditorial[field]
                ?? imageIOEditorialValue(field, key: key, parentKey: parentKey, kind: kind, in: iptc)
        }
        for (field, value) in nativeEditorial where editorial[field] == nil && field.imageIOKey == nil {
            editorial[field] = value
        }
        result.iptc = editorial
        return result
    }

    static func renderCopySidecar(
        _ patch: XMPPatch, sourceSidecar: URL, sourceImage: URL, fixedDateBirthClock: String? = nil,
        variableCaptureDayFallback: String? = nil, variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current,
        includingUnchangedEmptyPacket: Bool = false
    ) throws -> Data? {
        try renderCopyMetadata(
            patch, sourceSidecar: sourceSidecar, sourceImage: sourceImage, fixedDateBirthClock: fixedDateBirthClock,
            variableCaptureDayFallback: variableCaptureDayFallback, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: metadataReaderVersion, includingUnchangedEmptyPacket: includingUnchangedEmptyPacket,
            projectsImages: false
        ).sidecar
    }

    static func renderCopyMetadata(
        _ patch: XMPPatch, sourceSidecar: URL?, sourceImage: URL, fixedDateBirthClock: String? = nil,
        variableCaptureDayFallback: String? = nil, variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current, includingUnchangedEmptyPacket: Bool = false,
        projectsImages: Bool = true, requiresAuthoritativeEmbedding: Bool = false,
        readOrder: MetadataReadOrder? = nil, companion: URL? = nil
    ) throws -> (sidecar: Data?, projection: MetadataProjectionRecipe, rewritesSidecar: Bool) {
        let current = try sourceSidecar.map { try MetadataFileDirectory($0).read() } ?? .missing
        let packet = try XMPPacket(current.data, metadataReaderVersion: metadataReaderVersion)
        let before = try packet.snapshot(version: current.version)
        let resolved = try resolvingTemplateActions(
            in: metadataReaderVersion.usesCaptureMetadataWritePolicy ? MetadataRules.captureClears(in: patch) : patch,
            packet: packet, before: before.metadata, sourceImage: sourceImage,
            fixedDateBirthClock: { fixedDateBirthClock },
            variableCaptureDayFallback: { variableCaptureDayFallback }, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: metadataReaderVersion,
            prefersNikonReviewCaption: metadataReaderVersion.usesCaptureMetadataWritePolicy,
            ordered: readOrder.map { (ReviewMetadataSources(sidecar: sourceSidecar, primary: sourceImage, pairedRaster: companion), $0) }
        )
        let replacement = try MetadataRenderer.replacementPacket(resolved, packet: packet, before: before, metadataReaderVersion: metadataReaderVersion)
        let sidecar = replacement?.data ?? current.data
            ?? (includingUnchangedEmptyPacket ? packet.preservedData : nil)
        let projection = if projectsImages {
            MetadataRules.resolvedProjection(resolved, snapshot: replacement?.snapshot ?? before, creatorSequence: nil,
                               readerVersion: metadataReaderVersion)
        } else {
            MetadataProjectionRecipe(patch: XMPPatch(), creatorSequence: nil, readerVersion: metadataReaderVersion)
        }
        if requiresAuthoritativeEmbedding {
            try MetadataRules.validateEmbeddedAuthority(projection, sidecar: XMPPacket(current.data, metadataReaderVersion: metadataReaderVersion))
        }
        return (sidecar, projection, replacement != nil)
    }

    private static func resolvingTemplateActions(
        in patch: XMPPatch, packet: XMPPacket, before: XMPMetadata, sourceImage: URL?,
        fixedDateBirthClock: () -> String?, variableCaptureDayFallback: () -> String?,
        variableCaptureShortDate: String? = nil,
        metadataReaderVersion: ImageMetadataReaderVersion = .current,
        locale: Locale = .current, calendar: Calendar = .current,
        prefersNikonReviewCaption: Bool = false, ordered: (ReviewMetadataSources, MetadataReadOrder)? = nil
    ) throws -> XMPPatch {
        let source = sourceImage.map { url in
            TemplateImageSource(
                filenameBase: url.deletingPathExtension().lastPathComponent,
                isJPEG: JPEGXMPLayout.hasJPEGExtension(url),
                isNEF: url.pathExtension.caseInsensitiveCompare("nef") == .orderedSame,
                captureTime: { PhotoLibrary.captureDateCreatedText(for: url, version: metadataReaderVersion) },
                editorialDate: { embeddedEditorialDate(in: url, metadataReaderVersion: metadataReaderVersion) },
                readValues: { try readEmbeddedValues(url, metadataReaderVersion: metadataReaderVersion, inheriting: $0) },
                availableValues: { try readEmbeddedIfAvailable(url, metadataReaderVersion: metadataReaderVersion) },
                reviewCaption: {
                    try readEmbeddedForReview(url, requiresReadableMetadata: true, metadataReaderVersion: metadataReaderVersion).caption
                }
            )
        }
        // Resolve inheritance once against the review sources. The destination packet
        // remains the unmodified basis for field-level replacement and verification.
        let base: XMPMetadata?
        if let (sources, order) = ordered, sources.needsOrderedRead(order), !isSourceIndependentSidecarPatch(patch) {
            base = try readOrderedValues(from: sources, sidecar: packet, snapshot: packet.snapshot(version: .missing),
                                         order: order, inheriting: patch, version: metadataReaderVersion)
        } else {
            base = nil
        }
        return try MetadataRules.resolvingTemplateActions(
            in: patch, packet: packet, before: base ?? before, sourceImage: source,
            fixedDateBirthClock: fixedDateBirthClock, variableCaptureDayFallback: variableCaptureDayFallback,
            variableCaptureShortDate: variableCaptureShortDate, metadataReaderVersion: metadataReaderVersion,
            locale: locale, calendar: calendar, prefersNikonReviewCaption: prefersNikonReviewCaption, hasOrderedBase: base != nil
        )
    }

    private static func embeddedEditorialDate(in image: URL, metadataReaderVersion: ImageMetadataReaderVersion) -> IPTCValue? {
        if JPEGXMPLayout.hasJPEGExtension(image) {
            let usesOwnership = metadataReaderVersion.usesAuthoritativeJPEGFields
            guard let header = try? JPEGXMPLayout.readHeaderMetadata(
                image, version: metadataReaderVersion.jpegHeaders, usesAuthoritativeLegacyFields: usesOwnership
            ) else { return nil }
            let packet = try? standardJPEGPacket(header.packet, metadataReaderVersion: metadataReaderVersion)
            let date = try? packet?.editorialValue(.dateCreated)
            if usesOwnership, packet?.ownsEditorialField(.dateCreated) == true { return date }
            return date ?? header.legacyEditorial[.dateCreated]
        }
        if metadataReaderVersion != .original, let container = BMFFCaptureMetadata(image: image, version: metadataReaderVersion) {
            return packetEditorialDate(container.editorialPacket(from: image, version: metadataReaderVersion), version: metadataReaderVersion)
        }
        if let stored = TIFFCaptureMetadata.readStoredRAWEditorial(from: image) {
            let projection = try? readStoredRAWEditorial(stored, version: metadataReaderVersion, requiresReadablePacket: false)
            return projection?.values.iptc[.dateCreated]
        }
        if TIFFCaptureMetadata.mayContainClassicTIFF(image) {
            // ImageIO synthesizes Photoshop DateCreated from EXIF for some RAWs and drops their original offset.
            if metadataReaderVersion.readsTIFFEditorialDate {
                return TIFFCaptureMetadata.readEditorialDate(from: image) {
                    packetEditorialDate($0, version: metadataReaderVersion)
                }?.value
            }
            return packetEditorialDate(TIFFCaptureMetadata.readEditorialPacket(from: image),
                                       version: metadataReaderVersion)
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options),
              let data = CGImageMetadataCreateXMPData(metadata, nil) else { return nil }
        return packetEditorialDate(data as Data, version: metadataReaderVersion)
    }

    private static func packetEditorialDate(_ data: Data?, version: ImageMetadataReaderVersion) -> IPTCValue? {
        guard let data, let packet = try? XMPPacket(data, metadataReaderVersion: version) else { return nil }
        return try? packet.editorialValue(.dateCreated)
    }

    private static func birthTime(in image: URL) -> timespec? {
        var state = stat()
        let result = image.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &state) } ?? -1
        }
        guard result == 0, state.st_mode & S_IFMT == S_IFREG else { return nil }
        return state.st_birthtimespec
    }

    private static func birthClock(in image: URL, timeZone: TimeZone) -> String? {
        birthTime(in: image).flatMap {
            XMPDateCreatedSource.birthClock(seconds: $0.tv_sec, nanoseconds: $0.tv_nsec, in: timeZone)
        }
    }

    private static func birthDay(in image: URL, timeZone: TimeZone) -> String? {
        birthTime(in: image).flatMap {
            XMPDateCreatedSource.birthDay(seconds: $0.tv_sec, nanoseconds: $0.tv_nsec, in: timeZone)
        }
    }

    public func save(_ metadata: XMPMetadata, to sidecar: URL, expected: XMPVersion) throws -> XMPSnapshot {
        let directory = try MetadataFileDirectory(sidecar)
        let current = try directory.checked(expected)
        let packet = try XMPPacket(current.data)
        let original = try packet.metadata()
        return try write(
            XMPPatch(from: original, to: metadata),
            packet: packet,
            before: original,
            directory: directory,
            current: current
        ).snapshot
    }

    public func apply(
        _ patch: XMPPatch, to sidecar: URL, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current
    ) throws -> XMPSnapshot {
        try applyWithSidecarRevision(
            patch, to: sidecar, expected: expected, sourceFiles: sourceFiles,
            inheritingKeywordsFrom: image, fixedDateTimeZone: fixedDateTimeZone
        ).snapshot
    }

    /// Also returns the scan revision of the file read back by the writer.
    public func applyWithSidecarRevision(
        _ patch: XMPPatch, to sidecar: URL, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current
    ) throws -> (snapshot: XMPSnapshot, sidecarRevision: String?) {
        let directory = try MetadataFileDirectory(sidecar)
        let current = try directory.checked(expected)
        let packet = try XMPPacket(current.data)
        let sources = Self.sidecarSources(sourceFiles, including: image)
        try Self.requireCurrentSources(sources)
        let before = try packet.metadata()
        let effectivePatch = try Self.resolveSidecarPatch(
            patch.resolvingToday(in: fixedDateTimeZone), packet: packet, before: before,
            image: image, timeZone: fixedDateTimeZone
        )
        let creators = try Self.inheritedJPEGCreators(
            for: effectivePatch.creator, into: packet, sidecar: sidecar, sources: sources
        )
        let saved = try write(
            effectivePatch, packet: packet, before: before, directory: directory, current: current,
            sourceFiles: sources, creatorSequence: creators
        )
        let revision = saved.state.map { PhotoFile(url: sidecar, kind: .xmp, fileState: $0).revision }
        return (saved.snapshot, revision)
    }

    public func planSidecarWrite(
        _ patch: XMPPatch, to sidecar: URL, sourceFiles: [PhotoFile] = [],
        inheritingKeywordsFrom image: PhotoFile? = nil, fixedDateTimeZone: TimeZone = .current,
        locale: Locale = .current, calendar: Calendar = .current, requiresExistingSidecar: Bool = false,
        validatingCapture: PhotoCapture? = nil, includePreview: Bool = false,
        prepareReplacement: Bool = false, expectedSidecarVersion: XMPVersion? = nil
    ) throws -> XMPSidecarWritePlan {
        try planSidecarWrite(
            patch, to: sidecar, sourceFiles: sourceFiles, inheritingKeywordsFrom: image,
            fixedDateTimeZone: fixedDateTimeZone, locale: locale, calendar: calendar,
            requiresExistingSidecar: requiresExistingSidecar, validatingCapture: validatingCapture,
            includePreview: includePreview, prepareReplacement: prepareReplacement, creatorSequence: nil,
            expectedSidecarVersion: expectedSidecarVersion
        )
    }

    public func planEditorialMetadataPaste(
        _ snapshot: EditorialMetadataSnapshot, to capture: PhotoCapture, expectedSidecarVersion: XMPVersion? = nil
    ) throws -> XMPSidecarWritePlan {
        try planSidecarWrite(
            snapshot.replacement, to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind.isImage },
            inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: .current, locale: .current, calendar: .current,
            requiresExistingSidecar: capture.files.contains { $0.kind == .xmp }, validatingCapture: capture,
            includePreview: false, prepareReplacement: true, creatorSequence: snapshot.creators,
            expectedSidecarVersion: expectedSidecarVersion
        )
    }

    public func planCaptureWrite(
        _ patch: XMPPatch, to capture: PhotoCapture, policy: MetadataWritePolicy,
        fixedDateTimeZone: TimeZone = .current, locale: Locale = .current, calendar: Calendar = .current,
        expectedSidecarVersion: XMPVersion? = nil, baseline: XMPSnapshot? = nil, readOrder: MetadataReadOrder = .default
    ) throws -> CaptureMetadataWritePlan {
        try planCaptureWrite(
            patch, to: capture, policy: policy, fixedDateTimeZone: fixedDateTimeZone, locale: locale,
            calendar: calendar, creatorSequence: nil, expectedSidecarVersion: expectedSidecarVersion,
            baseline: baseline, readOrder: readOrder
        )
    }

    /// A selective paste supplies the checked fields as literal replacements, including any edits.
    /// An unchecked creator leaves the destination's entire byline alone.
    public func planCaptureEditorialPaste(
        _ snapshot: EditorialMetadataSnapshot, fields: XMPPatch? = nil, to capture: PhotoCapture, policy: MetadataWritePolicy,
        expectedSidecarVersion: XMPVersion? = nil, baseline: XMPSnapshot? = nil, readOrder: MetadataReadOrder = .default
    ) throws -> CaptureMetadataWritePlan {
        var patch = fields ?? snapshot.replacement
        let creators: [String]?
        switch fields?.creator {
        case nil: creators = snapshot.creators
        case .unchanged: creators = nil
        case .set(let first) where !first.isEmpty: creators = [first] + snapshot.creators.dropFirst()
        case .set, .clear: creators = []
        }
        patch.creator = .unchanged
        return try planCaptureWrite(
            patch, to: capture, policy: policy, fixedDateTimeZone: .current, locale: .current,
            calendar: .current, creatorSequence: creators, expectedSidecarVersion: expectedSidecarVersion,
            baseline: baseline, literalPaste: true, readOrder: readOrder
        )
    }

    /// Plan an explicitly requested transfer from the stored JPEG metadata to its paired capture.
    /// This reads the bounded JPEG header and never treats ImageIO's synthesized EXIF attribution as JPEG editorial data.
    public func planPairedJPEGMetadataImport(
        _ mode: PairedJPEGMetadataImportMode, to capture: PhotoCapture, policy: MetadataWritePolicy
    ) throws -> PairedJPEGMetadataImportPlan {
        guard !capture.hasAmbiguousCompanions, capture.primary.kind == .raw,
              let jpeg = capture.raster, JPEGXMPLayout.hasJPEGExtension(jpeg.url) else {
            throw XMPStoreError.invalidLocation
        }
        try Task.checkCancellation()
        let sources = [capture.primary, jpeg]
        try Self.requireCurrentSources(sources)
        let requiresExistingSidecar = capture.files.contains { $0.kind == .xmp }
        let current = try reviewSidecarContents(for: ReviewMetadataSources(capture))
        try current.checkSidecar(of: capture)
        let destination = try XMPPacket(current.data)
        let sidecar = try destination.snapshot(version: current.version)
        let raw = try Self.readEmbeddedReviewProjection(capture.primary.url)
        let rawSources = ReviewMetadataSources(sidecar: nil, primary: capture.primary.url, pairedRaster: nil)
        let rawMarks = try resolveReviewMarks(from: rawSources, sidecar: nil, readsLabel: true,
                                              primaryTIFFPacket: raw.tiffPacket, primaryNativeImage: raw.nativeImage)
        var rawValues = raw.values
        rawMarks.apply(to: &rawValues)
        let existing = destination.overlay(sidecar, on: rawValues)
        let rawPacket: XMPPacket?
        if let stored = raw.tiffPacket {
            rawPacket = stored
        } else if let container = BMFFCaptureMetadata(image: capture.primary.url) {
            rawPacket = try Self.storedContainerEditorial(container, image: capture.primary.url, includesAttribution: false).packet
        } else if let metadata = raw.nativeImage.metadata, let data = CGImageMetadataCreateXMPData(metadata, nil) {
            rawPacket = try? XMPPacket(data as Data)
        } else {
            rawPacket = nil
        }

        let (header, source) = try Self.readStoredJPEGEditorial(jpeg.url)
        let stored = try source?.metadata(normalizesEmptyLabel: false, forEmbedding: true) ?? XMPMetadata()
        let jpegImage = NativeReviewImage(jpeg.url)
        let legacy = try Self.readAuthoritativeJPEGValues(
            header, packet: source, nativeImage: jpegImage, metadataReaderVersion: .current, inheriting: nil,
            physicallyStoredOnly: true
        )
        let storedCreators = try source?.creatorSequenceForEmbedding()
        var legacyCreators = header.legacyCreators
        if storedCreators == nil, legacyCreators.isEmpty, let count = header.legacyImageIORecordCounts[80] {
            let iptc = jpegImage.properties?[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
            let names = Self.imageIOStrings(iptc[kCGImagePropertyIPTCByline as String]).filter { !$0.isEmpty }
            if names.count == count, names.first == legacy.creator { legacyCreators = names }
        }
        let imageCreators = (storedCreators ?? legacyCreators).filter { !$0.isEmpty }
        let imageLanguages = try source?.languagesForEmbedding() ?? []
        let destinationLanguages = try destination.languagesForEmbedding()
        let primaryLanguages = (try? rawPacket?.languagesForEmbedding()) ?? []
        try Self.requireCurrentSources(sources)
        try Task.checkCancellation()

        var patch = XMPPatch()
        var changes: [PairedJPEGMetadataImportPlan.Change] = []
        var creators: [String]?
        var fractionalRating: String?
        var languages: [SavedLanguageProperty] = []

        func permits(_ key: XMPProperty, before: String?) -> Bool {
            mode == .overwritePopulated || (before == nil && !destination.owns(key) && rawPacket?.owns(key) != true)
        }
        func select<T>(_ key: XMPProperty, _ storedValue: T?, _ legacyValue: T?) -> T? {
            source?.owns(key) == true ? storedValue : legacyValue
        }
        func accept(_ field: String, before: String?, after: String?, includeEqual: Bool = false) -> Bool {
            guard let after, !after.isEmpty, includeEqual || before != after else { return false }
            changes.append(.init(field: field, before: before, after: after))
            return true
        }
        func localizedText(_ field: SavedLanguageProperty) -> String {
            field.entries.map { $0.identifier == "x-default" ? $0.value : "[\($0.language)] \($0.value)" }.joined(separator: "\n")
        }
        func importLanguages(
            _ field: SavedLanguageProperty.Field, title: String, before: String?
        ) -> Bool {
            guard let stored = imageLanguages.first(where: { $0.field == field }) else { return false }
            var entries = stored.entries.filter { !$0.value.isEmpty }
            guard !entries.isEmpty else { return true }
            let previous = destinationLanguages.first(where: { $0.field == field })
                ?? (destination.owns(field.key) ? nil : primaryLanguages.first(where: { $0.field == field }))
            var previousEntries = previous?.entries ?? []
            if let before, !previousEntries.contains(where: { $0.identifier == "x-default" }) {
                previousEntries.insert(.init(language: "x-default", value: before), at: 0)
            }
            var updatedEntries = previousEntries
            for entry in entries {
                if let index = updatedEntries.firstIndex(where: { $0.identifier == entry.identifier }) {
                    updatedEntries[index] = .init(language: updatedEntries[index].language, value: entry.value)
                } else {
                    updatedEntries.append(entry)
                }
            }
            guard previousEntries != updatedEntries else { return true }
            if !destination.owns(field.key), !entries.contains(where: { $0.identifier == "x-default" }),
               let originalDefault = previousEntries.first(where: { $0.identifier == "x-default" }) {
                // Adding an XMP language alternative takes ownership of the field. Preserve the
                // inherited default so the new sidecar does not hide it.
                entries.insert(originalDefault, at: 0)
            }
            let previousText = previousEntries.isEmpty ? before : localizedText(.init(field: field, entries: previousEntries))
            let updatedText = localizedText(.init(field: field, entries: updatedEntries))
            if accept(title, before: previousText, after: updatedText, includeEqual: true) {
                languages.append(.init(field: field, entries: entries, preservesDefault: true))
            }
            return true
        }

        if permits(.rating, before: existing.ratingText),
           accept("Rating", before: existing.ratingText, after: stored.ratingText) {
            if let rating = stored.rating { patch.rating = .set(rating) }
            fractionalRating = stored.fractionalRating
        }
        if permits(.label, before: existing.label ?? rawMarks.portableLabel),
           accept("Color Label", before: existing.label, after: stored.label), let label = stored.label {
            patch.label = .set(label)
        }
        if permits(.creator, before: existing.creator), !imageCreators.isEmpty {
            let oldCreators = try destination.creatorSequenceForEmbedding()
                ?? ((try? rawPacket?.creatorSequenceForEmbedding()) ?? existing.creator.map { [$0] })
            if oldCreators != imageCreators,
               accept("Byline", before: oldCreators?.joined(separator: ", "), after: imageCreators.joined(separator: ", "),
                      includeEqual: true) {
                creators = imageCreators
            }
        }
        if permits(.keywords, before: existing.keywords.isEmpty ? nil : existing.keywords.joined(separator: ", ")) {
            let keywords = source?.owns(.keywords) == true ? stored.keywords : legacy.keywords
            if !keywords.isEmpty, keywords != existing.keywords,
               accept("Keywords", before: existing.keywords.isEmpty ? nil : existing.keywords.joined(separator: ", "),
                      after: keywords.joined(separator: ", "), includeEqual: true) {
                patch.keywords = .replace(keywords)
            }
        }
        let textFields: [(String, XMPProperty, String?, String?, String?, WritableKeyPath<XMPPatch, XMPChange<String>>, SavedLanguageProperty.Field?)] = [
            ("Caption", .caption, existing.caption, stored.caption, legacy.caption, \.caption, .caption),
            ("Headline", .headline, existing.headline, stored.headline, legacy.headline, \.headline, nil),
            ("Credit", .credit, existing.credit, stored.credit, legacy.credit, \.credit, nil),
            ("Copyright", .copyright, existing.copyright, stored.copyright, legacy.copyright, \.copyright, .copyright)
        ]
        for (title, key, before, storedValue, legacyValue, field, languageField) in textFields where permits(key, before: before) {
            if let languageField, importLanguages(languageField, title: title, before: before) { continue }
            if let value = select(key, storedValue, legacyValue), accept(title, before: before, after: value) {
                patch[keyPath: field] = .set(value)
            }
        }
        for field in IPTCField.allCases {
            let before = existing.iptc[field]
            let owns = destination.ownsEditorialField(field) || rawPacket?.ownsEditorialField(field) == true
            guard mode == .overwritePopulated || (before == nil && !owns) else { continue }
            if field == .photoMechanicColorClass, mode == .fillMissing,
               existing.label != nil || destination.owns(.label) || rawPacket?.owns(.label) == true
                || rawMarks.portableLabel != nil { continue }
            if field.kind == .localizedText,
               importLanguages(.editorial(field), title: field.title, before: before.map(Self.pairedImportText)) { continue }
            let candidate = source?.ownsEditorialField(field) == true ? stored.iptc[field] : legacy.iptc[field]
            if let candidate, candidate != before,
               accept(field.title, before: before.map(Self.pairedImportText),
                      after: Self.pairedImportText(candidate), includeEqual: true) {
                patch.iptc[field] = .set(candidate)
            }
        }

        // The JPEG already holds the imported values. Only an opted-in RAW needs a projection.
        let targets = policy.projectionTargets(in: capture).filter { $0.kind == .raw }
        let write = try planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: sources, inheritingKeywordsFrom: capture.primary,
            fixedDateTimeZone: .current, locale: .current, calendar: .current, requiresExistingSidecar: requiresExistingSidecar,
            validatingCapture: capture, includePreview: false, prepareReplacement: true, creatorSequence: creators,
            expectedSidecarVersion: sidecar.version, preparesProjection: !targets.isEmpty || !policy.writesSidecar,
            fractionalRating: fractionalRating, localized: languages, preservesKeywordEntries: true
        )
        let plan = try captureWritePlan(write, targets: targets, capture: capture, policy: policy)
        return PairedJPEGMetadataImportPlan(write: plan, patch: patch, changes: changes)
    }

    private static func pairedImportText(_ value: IPTCValue) -> String {
        switch value {
        case .text(let text): text
        case .list(let entries): entries.filter { !$0.isEmpty }.joined(separator: ", ")
        case .records(let records):
            records.map { record in
                record.fields.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { key, value in
                    let text = pairedImportText(value)
                    return text.isEmpty ? nil : "\(key.title): \(text)"
                }.joined(separator: " · ")
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private func planCaptureWrite(
        _ patch: XMPPatch, to capture: PhotoCapture, policy: MetadataWritePolicy,
        fixedDateTimeZone: TimeZone, locale: Locale, calendar: Calendar, creatorSequence: [String]?,
        expectedSidecarVersion: XMPVersion?, baseline: XMPSnapshot?, literalPaste: Bool = false, readOrder: MetadataReadOrder
    ) throws -> CaptureMetadataWritePlan {
        ReviewTrace.record("metadata_plan_begin")
        defer { ReviewTrace.record("metadata_plan_end") }
        if capture.usesEmbeddedMetadataOnly, !policy.embedsJPEG { throw XMPStoreError.independentImageRequiresEmbedding }
        let policy: MetadataWritePolicy = capture.usesEmbeddedMetadataOnly ? .jpeg : policy
        let targets = policy.projectionTargets(in: capture)
        let checksAuthority = !policy.writesSidecar || readOrder.sources.first != .sidecar
        let plan = try planSidecarWrite(
            MetadataRules.captureClears(in: patch), to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind.isImage },
            inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: fixedDateTimeZone, locale: locale, calendar: calendar,
            requiresExistingSidecar: capture.files.contains { $0.kind == .xmp }, validatingCapture: capture,
            includePreview: false, prepareReplacement: !targets.isEmpty || literalPaste || checksAuthority,
            creatorSequence: creatorSequence,
            expectedSidecarVersion: expectedSidecarVersion ?? baseline?.version, preparesProjection: !targets.isEmpty || checksAuthority,
            baseline: policy.writesSidecar ? baseline : nil,
            preservesInheritedCreators: !literalPaste, preservesKeywordEntries: literalPaste, readOrder: readOrder
        )
        return try captureWritePlan(plan, targets: targets, capture: capture, policy: policy, readOrder: readOrder)
    }

    static func copySidecarData(at sidecar: URL) throws -> Data? {
        try MetadataFileDirectory(sidecar).read().data
    }

    /// Check only sources that would outrank the first actual destination.
    /// The returned image must be able to represent the change on its own.
    static func validatePriority(
        _ recipe: MetadataProjectionRecipe, order: MetadataReadOrder, primary: URL, paired: URL?,
        targets: Set<URL>, writesSidecar: Bool, sidecarData: () throws -> Data?
    ) throws -> URL? {
        guard !recipe.isEmpty else { return nil }
        let sources = ReviewMetadataSources(sidecar: nil, primary: primary, pairedRaster: paired)
        for source in order.sources {
            if source == .sidecar {
                if writesSidecar { return nil }
                try MetadataRules.validateEmbeddedAuthority(recipe, sidecar: XMPPacket(sidecarData()))
            } else if let image = sources.image(for: source) {
                if targets.contains(image) { return image }
                let embedded = try readEmbeddedSource(image)
                if MetadataRules.ownsEditedFields(recipe, packet: embedded.packet, values: embedded.snapshot.metadata) {
                    throw XMPStoreError.metadataSourceOverridesSave(source.rawValue)
                }
            }
        }
        throw XMPStoreError.requiresAuthoritativeEmbedding(primary.pathExtension)
    }

    private func captureWritePlan(
        _ sidecarWrite: XMPSidecarWritePlan, targets: [PhotoFile], capture: PhotoCapture, policy: MetadataWritePolicy,
        readOrder: MetadataReadOrder = .default
    ) throws -> CaptureMetadataWritePlan {
        let sidecarPlan = CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, readOrder: readOrder, mode: .sidecar(targets: targets))
        if let unsupported = capture.files.first(where: {
            policy.requestsProjection(of: $0, in: capture) && MetadataEmbeddingFormat(image: $0) == nil
        }) {
            throw XMPStoreError.unsupportedMetadataProjection(unsupported.url.pathExtension)
        }
        if policy.writesSidecar, readOrder.sources.first == .sidecar, targets.isEmpty { return sidecarPlan }
        guard let recipe = sidecarWrite.prepared?.projection, !recipe.isEmpty else {
            return policy.writesSidecar ? sidecarPlan
                : CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, readOrder: readOrder, mode: .verifyImageOnly)
        }
        guard policy.writesSidecar || !targets.isEmpty else {
            throw XMPStoreError.requiresAuthoritativeEmbedding(capture.primary.url.pathExtension)
        }
        let firstImage = try Self.validatePriority(
            recipe, order: readOrder, primary: capture.primary.url, paired: capture.isPair ? capture.raster?.url : nil,
            targets: Set(targets.map(\.url)), writesSidecar: policy.writesSidecar
        ) {
            guard capture.reviewSidecar != nil else { return nil }
            let directory = try Self.reviewedDirectory(for: sidecarWrite)
            return try directory.checked(sidecarWrite.expectedVersion).data
        }
        if policy.writesSidecar {
            // A sidecar must not conceal an unsupported or unwritable requested image.
            for target in targets {
                _ = try Self.renderMetadataProjection(recipe, in: target.url, requiresWritableTarget: true,
                                                      verifiesAuthority: target.url == firstImage)
            }
            return sidecarPlan
        }
        let projections = try targets.map { image in
            _ = try Self.renderMetadataProjection(recipe, in: image.url, requiresWritableTarget: true,
                                                  verifiesAuthority: image.url == firstImage)
            return CaptureMetadataProjection(image: image, sidecar: capture.reviewSidecar,
                                             sidecarVersion: sidecarWrite.expectedVersion, recipe: recipe)
        }
        return CaptureMetadataWritePlan(sidecarWrite: sidecarWrite, readOrder: readOrder, mode: .embedImages(projections))
    }

    public func validate(_ plan: CaptureMetadataWritePlan) throws {
        try validate(plan.sidecarWrite)
    }

    public func applyCaptureSidecar(
        _ plan: CaptureMetadataWritePlan, recordingChanges: MetadataChangeRecorder? = nil,
        beforeSidecarPublish: (@Sendable ([CaptureMetadataProjection]) throws -> Void)? = nil
    ) throws -> CaptureMetadataSidecarResult {
        ReviewTrace.record("sidecar_apply_begin")
        defer { ReviewTrace.record("sidecar_apply_end") }
        guard case .sidecar(let targets) = plan.mode else {
            throw XMPStoreError.requiresAuthoritativeEmbedding(plan.sidecarWrite.image?.url.pathExtension ?? "")
        }
        func projections(for recipe: MetadataProjectionRecipe?, version: XMPVersion) -> [CaptureMetadataProjection] {
            guard let recipe, !recipe.isEmpty else { return [] }
            return targets.map {
                CaptureMetadataProjection(image: $0, sidecar: plan.sidecar, sidecarVersion: version, recipe: recipe)
            }
        }
        let result = try applySidecar(plan.sidecarWrite, recordingChanges: recordingChanges) { recipe, version in
            guard let beforeSidecarPublish else { return }
            let pending = projections(for: recipe, version: version)
            if !pending.isEmpty { try beforeSidecarPublish(pending) }
        }
        return CaptureMetadataSidecarResult(
            snapshot: result.snapshot, previousVersion: plan.expectedVersion,
            previousSidecar: result.previousSidecar, sidecarFile: result.sidecarFile,
            projections: projections(for: result.projection, version: result.snapshot.version),
            imageOnlyCapture: nil, imageFilesChanged: false
        )
    }

    private func planSidecarWrite(
        _ patch: XMPPatch, to sidecar: URL, sourceFiles: [PhotoFile], inheritingKeywordsFrom image: PhotoFile?,
        fixedDateTimeZone: TimeZone, locale: Locale, calendar: Calendar, requiresExistingSidecar: Bool,
        validatingCapture: PhotoCapture?, includePreview: Bool, prepareReplacement: Bool, creatorSequence: [String]?,
        expectedSidecarVersion: XMPVersion?, preparesProjection: Bool = false,
        baseline: XMPSnapshot? = nil, preservesInheritedCreators: Bool = false,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = [], preservesKeywordEntries: Bool? = nil,
        readOrder: MetadataReadOrder? = nil
    ) throws -> XMPSidecarWritePlan {
        try Task.checkCancellation()
        let sources = Self.sidecarSources(sourceFiles, including: image)
        try Self.requireCurrentSources(sources)
        let directory = try MetadataFileDirectory(sidecar)
        let folderIdentity = try directory.identity()
        if let validatingCapture {
            let reviewedSidecar = validatingCapture.sidecar
            guard !validatingCapture.hasAmbiguousCompanions, reviewedSidecar.lastPathComponent == sidecar.lastPathComponent else {
                throw XMPStoreError.sourceChanged
            }
            if reviewedSidecar != sidecar, try MetadataFileDirectory(reviewedSidecar).identity() != folderIdentity {
                throw XMPStoreError.sourceChanged
            }
        }
        let ordered = validatingCapture.flatMap { capture in
            readOrder.map { (ReviewMetadataSources(capture), $0) }
        }
        let needsBase = ordered.map { $0.0.needsOrderedRead($0.1) && !Self.isSourceIndependentSidecarPatch(patch) } ?? false
        let preparesReplacement = includePreview || prepareReplacement || needsBase
        // The projection builder also handles image-only edits. Never use
        // another photograph's packet as the baseline for those edits.
        let independent = validatingCapture?.usesEmbeddedMetadataOnly == true
        if independent && !preparesProjection { throw XMPStoreError.independentImageRequiresEmbedding }
        let current = independent ? MetadataFileContents.missing
            : try directory.read(keepingData: preparesReplacement || baseline != nil)
        if requiresExistingSidecar && !current.version.exists { throw XMPStoreError.sourceChanged }
        // Fresh edits use the packet opened here. A draft can depend on a value read earlier.
        let changedBaseline = baseline?.version == current.version ? nil : baseline
        if let baseline = changedBaseline {
            // A queued edit may have a newer, verified predecessor. That revision is exact.
            guard expectedSidecarVersion == baseline.version || expectedSidecarVersion == current.version,
                  baseline.version.exists, current.version.exists, Self.isSourceIndependentSidecarPatch(patch),
                  creatorSequence == nil, fractionalRating == nil, localized.isEmpty else { throw XMPStoreError.conflict }
        } else if let expectedSidecarVersion, expectedSidecarVersion != current.version {
            throw XMPStoreError.conflict
        }
        let patch = patch.resolvingToday(in: fixedDateTimeZone)
        var prepared: PreparedSidecarWrite?
        var preview: XMPSidecarWritePreview?
        // An exact literal paste to a missing sidecar doesn't inherit from the target.
        let reusableCreators = !includePreview && !preparesProjection && !current.version.exists &&
            fractionalRating == nil && localized.isEmpty ? creatorSequence : nil
        if let reusableCreators, let cached = emptyEditorialPasteCache,
           cached.patch == patch, cached.creators == reusableCreators {
            prepared = cached.write
        } else if preparesReplacement || changedBaseline != nil {
            let packet: XMPPacket
            let before: XMPSnapshot
            do {
                packet = try XMPPacket(current.data)
                before = try packet.snapshot(version: current.version)
            } catch is XMPStoreError where changedBaseline != nil {
                // An unreadable replacement cannot prove the edits are disjoint.
                // Rechecking the draft reports the specific malformed property.
                throw XMPStoreError.conflict
            }
            // Compare and prepare against the same parsed packet. Publication requires this exact version.
            if let changedBaseline, !MetadataRules.matchesEditedFields(patch, baseline: changedBaseline, packet: packet, current: before) {
                throw XMPStoreError.conflict
            }
            let embedded = try includePreview ? previewEmbeddedMetadata(before: before, image: image, sources: sources) : nil
            let base = embedded ?? XMPMetadata()
            let beforeValues = includePreview ? packet.overlay(before, on: base) : nil
            let creators = try creatorSequence ?? (preservesInheritedCreators
                ? Self.inheritedJPEGCreators(for: patch.creator, into: packet, sidecar: sidecar, sources: sources) : nil)
            let write = try Self.prepareSidecarWrite(
                patch, packet: packet, before: before, image: image, timeZone: fixedDateTimeZone,
                locale: locale, calendar: calendar, creatorSequence: creators,
                preparesProjection: preparesProjection, preservesKeywordEntries: preservesKeywordEntries ?? (creatorSequence != nil),
                fractionalRating: fractionalRating, localized: localized, ordered: needsBase ? ordered : nil
            )
            if let beforeValues {
                let after = write.replacement?.snapshot ?? before
                preview = XMPSidecarWritePreview(
                    // The prepared write has updated the parsed packet used to project the after state.
                    before: beforeValues, after: packet.overlay(after, on: base),
                    sidecarBefore: before, sidecarAfter: after, embedded: embedded, willWrite: write.replacement != nil
                )
            }
            prepared = write
            if let reusableCreators { emptyEditorialPasteCache = (patch, reusableCreators, write) }
        }
        try Task.checkCancellation()
        return XMPSidecarWritePlan(
            sidecar: sidecar, expectedVersion: current.version, preview: preview, folderIdentity: folderIdentity,
            patch: patch, sources: sources, image: image, fixedDateTimeZone: fixedDateTimeZone, locale: locale,
            calendar: calendar, validatingCapture: validatingCapture, prepared: prepared,
            preparesProjection: preparesProjection, preservesInheritedCreators: preservesInheritedCreators
        )
    }

    /// Checks a reviewed target without resolving metadata or creating a file.
    public func validate(_ plan: XMPSidecarWritePlan) throws {
        try Task.checkCancellation()
        let directory = try Self.reviewedDirectory(for: plan)
        if plan.validatingCapture?.usesEmbeddedMetadataOnly != true {
            _ = try directory.checked(plan.expectedVersion, keepingData: false)
        }
        try Self.checkSidecarSources(plan)
    }

    /// The group check includes exact image revisions. A standalone sidecar
    /// plan can also depend on files outside the capture.
    private static func checkSidecarSources(_ plan: XMPSidecarWritePlan) throws {
        if let capture = plan.validatingCapture {
            guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
            try requireCurrentSources(plan.sources.filter { !capture.files.contains($0) })
        } else {
            try requireCurrentSources(plan.sources)
        }
    }

    public func apply(_ plan: XMPSidecarWritePlan) throws -> XMPSnapshot {
        try applyWithSidecarRevision(plan).snapshot
    }

    public func applyWithSidecarRevision(_ plan: XMPSidecarWritePlan) throws -> (snapshot: XMPSnapshot, sidecarRevision: String?) {
        let result = try applySidecar(plan)
        return (result.snapshot, result.sidecarFile?.revision)
    }

    private func applySidecar(
        _ plan: XMPSidecarWritePlan, recordingChanges: MetadataChangeRecorder? = nil,
        beforePublishProjection: ((MetadataProjectionRecipe, XMPVersion) throws -> Void)? = nil
    ) throws -> (snapshot: XMPSnapshot, previousSidecar: PhotoFile?, sidecarFile: PhotoFile?,
                 projection: MetadataProjectionRecipe?) {
        guard plan.validatingCapture?.usesEmbeddedMetadataOnly != true else { throw XMPStoreError.independentImageRequiresEmbedding }
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        var intendedVersion: XMPVersion?
        do {
            try Task.checkCancellation()
            let directory = try Self.reviewedDirectory(for: plan)
            let current = try directory.checked(plan.expectedVersion, keepingData: plan.prepared == nil || recordingChanges != nil)
            let previous = current.state.map { PhotoFile(url: plan.sidecar, kind: .xmp, fileState: $0) }
            let prepared: PreparedSidecarWrite
            let canReuse = !current.version.exists && Self.isSourceIndependentSidecarPatch(plan.patch)
            if let planned = plan.prepared {
                prepared = planned
            } else if canReuse, let cached = emptyLiteralSidecarCache,
                      cached.patch == plan.patch, cached.preparesProjection == plan.preparesProjection {
                prepared = cached.write
            } else {
                let packet = try XMPPacket(current.data)
                let before = try packet.snapshot(version: current.version)
                let creators = try plan.preservesInheritedCreators
                    ? Self.inheritedJPEGCreators(for: plan.patch.creator, into: packet, sidecar: plan.sidecar, sources: plan.sources)
                    : nil
                prepared = try Self.prepareSidecarWrite(
                    plan.patch, packet: packet, before: before, image: plan.image, timeZone: plan.fixedDateTimeZone,
                    locale: plan.locale, calendar: plan.calendar, creatorSequence: creators,
                    preparesProjection: plan.preparesProjection, preservesKeywordEntries: false
                )
                if canReuse { emptyLiteralSidecarCache = (plan.patch, plan.preparesProjection, prepared) }
            }
            try Task.checkCancellation()
            guard let replacement = prepared.replacement else {
                try Self.checkSidecarSources(plan)
                if let projection = prepared.projection, let beforePublishProjection {
                    try beforePublishProjection(projection, current.version)
                    _ = try directory.checked(current.version, keepingData: false)
                }
                return (prepared.before, previous, previous, prepared.projection)
            }
            let history = try recordingChanges?.prepareRequired(from: current.data, to: replacement.data)
            let saved = try directory.publish(
                replacement.data, replacing: current, keepingData: false,
                didPublish: { publication = .uncertain },
                didRestoreDisplacedVersion: { publication = .notPublished }, afterExchange: afterExchange,
                beforeExchange: { version in
                    intendedVersion = version
                    try recordingChanges?.batch?.checkpoint(plan.sidecar, parent: plan.folderIdentity, kind: .sidecar,
                                                             before: current.version, intended: version)
                    if let projection = prepared.projection { try beforePublishProjection?(projection, version) }
                }
            ) { [beforePublish] in
                try beforePublish?()
                _ = try Self.reviewedDirectory(for: plan)
                try Self.checkSidecarSources(plan)
            }
            _ = try Self.reviewedDirectory(for: plan)
            let verified = replacement.snapshot
            let snapshot = XMPSnapshot(
                metadata: verified.metadata, version: saved.version, hasExplicitKeywords: verified.hasExplicitKeywords,
                hasExplicitLabel: verified.hasExplicitLabel
            )
            let published = saved.state.map { PhotoFile(url: plan.sidecar, kind: .xmp, fileState: $0) }
            if let history, let recordingChanges {
                recordingChanges.record(MetadataFileChange(url: plan.sidecar, before: current, after: saved,
                                                            kind: .sidecar, identity: plan.folderIdentity, bytes: history))
            }
            return (snapshot, previous, published, prepared.projection)
        } catch {
            throw XMPSidecarWriteFailure(publication: publication, underlyingError: error, intendedVersion: intendedVersion)
        }
    }

    private static func reviewedDirectory(for plan: XMPSidecarWritePlan) throws -> MetadataFileDirectory {
        let directory = try MetadataFileDirectory(plan.sidecar)
        guard try directory.identity() == plan.folderIdentity else { throw XMPStoreError.conflict }
        return directory
    }

    private static func isSourceIndependentSidecarPatch(_ patch: XMPPatch) -> Bool {
        if case .append = patch.keywords { return false }
        return patch.creator == .unchanged && patch.captionPlacement == nil && patch.dateCreatedSource == nil
            && patch.templateVariableStyle == nil && patch.iptcAppends.isEmpty && patch.supplementalCategoryEdits.isEmpty
            && patch.captureTemplateContext == nil
    }

    private static func sidecarSources(_ files: [PhotoFile], including image: PhotoFile?) -> [PhotoFile] {
        guard let image, !files.contains(image) else { return files }
        return files + [image]
    }

    private static func inheritedJPEGCreators(
        for change: XMPChange<String>, into packet: XMPPacket, sidecar: URL, sources: [PhotoFile]
    ) throws -> [String]? {
        guard change != .unchanged, sources.count == 1, let image = sources.first, image.kind == .raster,
              image.url.deletingLastPathComponent().standardizedFileURL.path
                  == sidecar.deletingLastPathComponent().standardizedFileURL.path,
              image.url.deletingPathExtension().lastPathComponent.lowercased()
                  == sidecar.deletingPathExtension().lastPathComponent.lowercased(),
              try !packet.hasExplicitCreator(),
              let header = try? JPEGXMPLayout.readHeaderMetadata(image.url, includesAllLegacyFields: true) else {
            return nil
        }
        guard !header.hasPhotoshopXMP else { throw XMPProperty.creator.unsupported }
        if let stored = header.packet {
            guard let storedPacket = try standardJPEGPacket(stored) else { throw XMPProperty.creator.unsupported }
            if try storedPacket.hasExplicitCreator() {
                return try MetadataRenderer.replacingFirstJPEGCreator(change, in: storedPacket.creatorSequenceForEmbedding() ?? [])
            }
        }
        return try MetadataRenderer.replacingFirstJPEGCreator(change, in: header.legacyCreators)
    }

    private static func requireCurrentSources(_ files: [PhotoFile]) throws {
        guard files.allSatisfy({ $0.isCurrent() }) else { throw XMPStoreError.sourceChanged }
    }

    private static func resolveSidecarPatch(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPMetadata, image: PhotoFile?, timeZone: TimeZone,
        locale: Locale = .current, calendar: Calendar = .current,
        ordered: (ReviewMetadataSources, MetadataReadOrder)? = nil
    ) throws -> XMPPatch {
        try resolvingTemplateActions(
            in: patch, packet: packet, before: before, sourceImage: image?.url,
            fixedDateBirthClock: { image.flatMap { Self.birthClock(in: $0.url, timeZone: timeZone) } },
            variableCaptureDayFallback: { image.flatMap { Self.birthDay(in: $0.url, timeZone: timeZone) } },
            locale: locale, calendar: calendar, prefersNikonReviewCaption: true, ordered: ordered
        )
    }

    private static func prepareSidecarWrite(
        _ patch: XMPPatch, packet: XMPPacket, before: XMPSnapshot, image: PhotoFile?, timeZone: TimeZone,
        locale: Locale, calendar: Calendar, creatorSequence: [String]? = nil,
        preparesProjection: Bool = false, preservesKeywordEntries: Bool? = nil,
        fractionalRating: String? = nil, localized: [SavedLanguageProperty] = [],
        ordered: (ReviewMetadataSources, MetadataReadOrder)? = nil
    ) throws -> PreparedSidecarWrite {
        let resolved = try resolveSidecarPatch(
            patch, packet: packet, before: before.metadata, image: image, timeZone: timeZone,
            locale: locale, calendar: calendar, ordered: ordered
        )
        let replacement = try MetadataRenderer.replacementPacket(
            resolved, packet: packet, before: before, fractionalRating: fractionalRating,
            creatorSequence: creatorSequence, localized: localized,
            preservesKeywordEntries: preservesKeywordEntries ?? (creatorSequence != nil)
        )
        let projection = preparesProjection
            ? MetadataRules.resolvedProjection(resolved, snapshot: replacement?.snapshot ?? before, creatorSequence: creatorSequence,
                                 readerVersion: .current, fractionalRating: fractionalRating, localized: localized)
            : nil
        return PreparedSidecarWrite(before: before, replacement: replacement, projection: projection)
    }

    private func previewEmbeddedMetadata(
        before: XMPSnapshot, image: PhotoFile?, sources: [PhotoFile]
    ) throws -> XMPMetadata? {
        guard let image, let projection = try? Self.readEmbeddedReviewProjection(image.url) else {
            try Task.checkCancellation()
            return nil
        }
        var embedded = projection.values
        let pairedRaster = image.kind == .raw ? sources.first(where: { $0.kind == .raster })?.url : nil
        let readSources = ReviewMetadataSources(sidecar: nil, primary: image.url, pairedRaster: pairedRaster)
        if let marks = try? resolveReviewMarks(from: readSources, sidecar: nil, readsLabel: !before.hasExplicitLabel,
                                               primaryTIFFPacket: projection.tiffPacket, primaryNativeImage: projection.nativeImage) {
            marks.apply(to: &embedded)
            embedded.label = before.hasExplicitLabel ? projection.values.label : marks.label
        }
        try Task.checkCancellation()
        return embedded
    }

    /// Reads the writable XMP packet and captures the entire JPEG revision.
    public func readJPEG(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .jpeg)
    }

    /// Embeds XMP and synchronizes the same authored fields in supported legacy JPEG IPTC.
    public func embedJPEG(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .jpeg, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    /// Reads the conventional top-level XMP packet from a supported classic DNG.
    public func readDNG(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .dng)
    }

    /// Appends a new XMP packet and IFD0, keeping the existing DNG payload at its original offsets.
    public func embedDNG(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .dng, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    /// Reads the writable top-level packet and captures the entire revision of a supported Sony ARW.
    public func readARW(_ image: PhotoFile) throws -> XMPSnapshot {
        try readImageXMP(image, kind: .arw)
    }

    /// Embeds XMP in a supported Sony ARW while retaining the sensor and camera data at their original offsets.
    public func embedARW(
        _ patch: XMPPatch, in image: PhotoFile, expected: XMPVersion, sourceFiles: [PhotoFile] = [],
        expectedSidecar: (url: URL, version: XMPVersion)? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        try embedImageXMP(patch, in: image, kind: .arw, expected: expected,
                          sourceFiles: sourceFiles, expectedSidecar: expectedSidecar)
    }

    public func checkSavedEmbedding(in image: PhotoFile, capture: PhotoCapture, render: Bool = true) throws -> XMPVersion {
        try Task.checkCancellation()
        guard image.isCurrent(), try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        guard let sidecar = capture.reviewSidecar else { throw XMPStoreError.invalidLocation }
        let source = try MetadataFileDirectory(sidecar).read()
        try source.checkSidecar(of: capture)
        if render, let (patch, fields) = try Self.savedEmbedding(source.data) {
            _ = try Self.renderMetadataProjection(patch, in: image, fields: fields, readerVersion: .current,
                                                  requiresWritableTarget: true)
        }
        return source.version
    }

    /// Embeds a saved sidecar into a supported image while checking the selected revision.
    /// Returns the original image revision when no metadata changes.
    public func embedSavedMetadata(
        from sidecar: URL, in image: PhotoFile, sourceFiles: [PhotoFile] = [],
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> PhotoFile {
        try embedSavedMetadata(from: sidecar, in: image, sourceFiles: sourceFiles, willExchange: willExchange,
                               validatingCapture: nil, didPublish: nil, didRestoreDisplacedVersion: nil)
    }

    public func embedSavedMetadata(
        to image: PhotoFile, capture: PhotoCapture, recordingChanges: MetadataChangeRecorder? = nil,
        expectedSidecar: XMPVersion? = nil, willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> PhotoFile {
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        do {
            let sources = capture.files.filter { $0.kind.isImage && $0 != image }
            guard let sidecar = capture.reviewSidecar else { throw XMPStoreError.invalidLocation }
            return try embedSavedMetadata(from: sidecar, in: image, sourceFiles: sources, willExchange: willExchange,
                                          validatingCapture: capture, didPublish: { publication = .uncertain },
                                          didRestoreDisplacedVersion: { publication = .notPublished }, recordingChanges: recordingChanges,
                                          reviewedSidecar: expectedSidecar)
        } catch {
            throw MetadataProjectionWriteFailure(publication: publication, underlyingError: error)
        }
    }

    private func embedSavedMetadata(
        from sidecar: URL, in image: PhotoFile, sourceFiles: [PhotoFile],
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)?, validatingCapture: PhotoCapture?,
        didPublish: (() -> Void)?, didRestoreDisplacedVersion: (() -> Void)?,
        recordingChanges: MetadataChangeRecorder? = nil, reviewedSidecar: XMPVersion? = nil
    ) throws -> PhotoFile {
        guard let format = MetadataEmbeddingFormat(image: image) else { throw XMPStoreError.invalidLocation }
        let kind = MetadataFileDirectory.Kind(format)
        try Task.checkCancellation()
        let sidecarContents = try MetadataFileDirectory(sidecar).read()
        try sidecarContents.checkSidecar(of: validatingCapture, expected: reviewedSidecar)
        try Task.checkCancellation()
        guard let (patch, fields) = try Self.savedEmbedding(sidecarContents.data) else {
            try Self.requireCurrentSources([image] + sourceFiles)
            return image
        }
        return try embedImageXMP(patch, in: image, kind: kind, expected: nil, sourceFiles: sourceFiles,
                                 expectedSidecar: (sidecar, sidecarContents.version), savedFields: fields,
                                 willExchange: willExchange, validatingCapture: validatingCapture,
                                 didPublish: didPublish, didRestoreDisplacedVersion: didRestoreDisplacedVersion,
                                 recordingChanges: recordingChanges).image
    }

    /// Renders a reviewed saved sidecar into a deliverable without exchanging the source JPEG.
    static func renderSavedJPEGMetadata(
        from sidecar: URL, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> Data? {
        try planSavedJPEGMetadata(from: sidecar, in: image, readerVersion: readerVersion).bytes
    }

    static func planSavedJPEGMetadata(
        from sidecar: URL, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion
    ) throws -> (bytes: Data?, projection: MetadataProjectionRecipe?) {
        let directory = try MetadataFileDirectory(sidecar)
        let contents = try directory.read()
        let output = try planSavedJPEGMetadata(packet: contents.data, in: image, readerVersion: readerVersion)
        _ = try directory.checked(contents.version, keepingData: false)
        return output
    }

    /// The packet may also be the already-reviewed output of a transfer template.
    static func planSavedJPEGMetadata(
        packet bytes: Data?, in image: PhotoFile, readerVersion: ImageMetadataReaderVersion
    ) throws -> (bytes: Data?, projection: MetadataProjectionRecipe?) {
        guard MetadataEmbeddingFormat(image: image) == .jpeg else { throw XMPStoreError.invalidLocation }
        guard let (patch, fields) = try savedEmbedding(bytes, readerVersion: readerVersion),
              let output = try renderMetadataProjection(patch, in: image, fields: fields, readerVersion: readerVersion) else {
            return (nil, nil)
        }
        let projection = MetadataProjectionRecipe(patch: patch, creatorSequence: fields.creatorSequence, readerVersion: readerVersion,
                                                  fractionalRating: fields.fractionalRating, localized: fields.localized)
        return (output, projection)
    }

    private static func savedEmbedding(
        _ bytes: Data?, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> (XMPPatch, SavedEmbeddingFields)? {
        guard let bytes else { return nil }
        let sourcePacket = try XMPPacket(bytes, metadataReaderVersion: readerVersion)
        let saved = try sourcePacket.snapshot(version: .missing, forEmbedding: true)
        let localized = try sourcePacket.languagesForEmbedding()
        var patch = saved.embeddingPatch
        for property in localized where property.defaultText == nil {
            switch property.field {
            case .caption: patch.caption = .clear
            case .copyright: patch.copyright = .clear
            case .editorial(let field): patch.iptc[field] = .clear
            }
        }
        let fields = try SavedEmbeddingFields(fractionalRating: saved.metadata.fractionalRating,
                                              creatorSequence: sourcePacket.creatorSequenceForEmbedding(),
                                              localized: localized)
        guard patch != XMPPatch() || fields.fractionalRating != nil || fields.creatorSequence != nil else { return nil }
        return (patch, fields)
    }

    public func applyCaptureProjection(
        _ projection: CaptureMetadataProjection, capture: PhotoCapture,
        recordingChanges: MetadataChangeRecorder? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil,
        recordIntendedImageVersion: (@Sendable (XMPVersion) throws -> Void)? = nil
    ) throws -> PhotoFile {
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        do {
            let image = projection.image
            guard capture.reviewSidecar == projection.sidecar, capture.files.contains(image),
                  let format = MetadataEmbeddingFormat(image: image) else { throw XMPStoreError.sourceChanged }
            let sources = capture.files.filter { $0.kind.isImage && $0 != image }
            let recipe = projection.recipe
            try MetadataRules.validateLiteralRecipe(recipe)
            let result = try embedImageXMP(
                recipe.patch, in: image, kind: .init(format), expected: nil, sourceFiles: sources,
                expectedSidecar: projection.sidecar.map { ($0, projection.sidecarVersion) },
                savedFields: SavedEmbeddingFields(fractionalRating: recipe.fractionalRating,
                                                  creatorSequence: recipe.creatorSequence, localized: recipe.localized ?? []),
                willExchange: willExchange, resolvedReaderVersion: recipe.readerVersion, validatingCapture: capture,
                didPublish: { publication = .uncertain }, didRestoreDisplacedVersion: { publication = .notPublished },
                beforeExchange: recordIntendedImageVersion,
                recordingChanges: recordingChanges
            )
            return result.image
        } catch {
            throw MetadataProjectionWriteFailure(publication: publication, underlyingError: error)
        }
    }

    public func historyState(at url: URL, matching file: PhotoFile) throws -> MetadataFileChange.State {
        guard file.url == url else { throw XMPStoreError.sourceChanged }
        let kind: MetadataFileDirectory.Kind
        if file.kind == .xmp {
            kind = .sidecar
        } else if let format = MetadataEmbeddingFormat(image: file) {
            kind = .init(format)
        } else {
            throw XMPStoreError.invalidLocation
        }
        let current = try MetadataFileDirectory(url, kind: kind).read(keepingData: false)
        let state = MetadataFileChange.state(current, at: url, kind: kind)
        guard state.file == file else { throw XMPStoreError.sourceChanged }
        return state
    }

    public func validateHistoryChange(_ change: MetadataFileChange, direction: ReviewHistoryDirection) throws {
        let directory = try historyDirectory(for: change)
        let source = change.source(for: direction)
        let current = try directory.checked(source.version, keepingData: false)
        guard MetadataFileChange.state(current, at: change.url, kind: change.kind) == source else {
            throw XMPStoreError.sourceChanged
        }
    }

    /// Replays only bytes captured from an actual verified writer. In particular, this does not
    /// derive an inverse from the merged editor metadata or synchronize independent JPEG blocks.
    public func restoreHistoryChange(
        _ change: MetadataFileChange, direction: ReviewHistoryDirection, matching capture: PhotoCapture? = nil,
        beforeExchange: (@Sendable (XMPVersion) throws -> Void)? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil
    ) throws -> MetadataFileChange.State {
        let directory = try historyDirectory(for: change)
        let source = change.source(for: direction)
        let target = change.destination(for: direction)
        let current = try directory.checked(source.version)
        guard MetadataFileChange.state(current, at: change.url, kind: change.kind) == source else {
            throw XMPStoreError.sourceChanged
        }
        let preflight: @Sendable () throws -> Void = {
            let currentPath = try MetadataFileDirectory(change.url, kind: change.kind)
            guard try currentPath.identity() == change.directoryIdentity else { throw XMPStoreError.sourceChanged }
            if change.kind.imageKind != nil { try currentPath.checkForManifestSidecars() }
            if let capture, try PhotoLibrary.captureGroupHasChanged(capture) { throw XMPStoreError.sourceChanged }
            let checked = try currentPath.checked(source.version, keepingData: false)
            guard MetadataFileChange.state(checked, at: change.url, kind: change.kind) == source else {
                throw XMPStoreError.sourceChanged
            }
        }
        var publication = XMPSidecarWriteFailure.Publication.notPublished
        var intended: XMPVersion?
        let recordIntent: (XMPVersion) throws -> Void = { version in
            intended = version
            try beforeExchange?(version)
        }
        do {
            let saved: MetadataFileContents
            if target.version.exists {
                let replacement = try change.bytes.applying(direction, to: current.data ?? Data())
                guard target.version.digest == Data(SHA256.hash(data: replacement)) else { throw XMPStoreError.conflict }
                let observeStaged: (@Sendable (stat) -> Void)?
                if let willExchange, let file = source.file {
                    observeStaged = { willExchange(StagedMetadataEmbedding(original: file, staged: $0)) }
                } else {
                    observeStaged = nil
                }
                saved = try directory.publish(
                    replacement, replacing: current, keepingData: false, willExchange: observeStaged,
                    didPublish: { publication = .uncertain }, didRestoreDisplacedVersion: { publication = .notPublished },
                    afterExchange: afterExchange, beforeExchange: recordIntent
                ) { [beforePublish] in
                    try beforePublish?()
                    try preflight()
                }
            } else {
                guard change.kind == .sidecar else { throw XMPStoreError.conflict }
                try recordIntent(.missing)
                try directory.removeVerifiedSidecar(
                    current, didPublish: { publication = .uncertain },
                    didRestoreDisplacedVersion: { publication = .notPublished }, afterMove: afterExchange
                ) { [beforePublish] in
                    try beforePublish?()
                    try preflight()
                }
                saved = try directory.checked(.missing, keepingData: false)
            }
            let visible = try historyDirectory(for: change).checked(saved.version, keepingData: false)
            return MetadataFileChange.state(visible, at: change.url, kind: change.kind)
        } catch {
            throw XMPSidecarWriteFailure(publication: publication, underlyingError: error, intendedVersion: intended)
        }
    }

    private func historyDirectory(for change: MetadataFileChange) throws -> MetadataFileDirectory {
        let directory = try MetadataFileDirectory(change.url, kind: change.kind)
        guard try directory.identity() == change.directoryIdentity else { throw XMPStoreError.sourceChanged }
        if change.kind.imageKind != nil { try directory.checkForManifestSidecars() }
        return directory
    }

    public func publishedImageVersion(for image: PhotoFile) throws -> XMPVersion {
        guard let format = MetadataEmbeddingFormat(image: image), image.isCurrent() else { throw XMPStoreError.sourceChanged }
        let contents = try MetadataFileDirectory(image.url, kind: .init(format)).read(keepingData: false)
        guard let state = contents.state, PhotoFile(url: image.url, kind: image.kind, fileState: state) == image,
              image.isCurrent() else { throw XMPStoreError.sourceChanged }
        return contents.version
    }

    /// Checks an accepted sidecar-backed edit without rewriting the image.
    public func isCaptureProjectionApplied(_ projection: CaptureMetadataProjection, capture: PhotoCapture) throws -> Bool {
        let image = projection.image
        guard capture.files.contains(image), capture.reviewSidecar == projection.sidecar,
              let format = MetadataEmbeddingFormat(image: image),
              try !PhotoLibrary.captureGroupHasChanged(capture),
              try readReviewSidecar(for: capture).version == projection.sidecarVersion else { throw XMPStoreError.sourceChanged }
        guard try Self.renderMetadataProjection(projection.recipe, in: image.url) == nil else { return false }
        let embedded = try readImageXMP(image, kind: .init(format), readerVersion: projection.recipe.readerVersion)
        let effective = try Self.readEmbeddedForReview(image.url, metadataReaderVersion: projection.recipe.readerVersion)
        try MetadataRules.verifyEffectiveEmbedding(projection.recipe, embedded: embedded.metadata, effective: effective)
        guard try !PhotoLibrary.captureGroupHasChanged(capture),
              try readReviewSidecar(for: capture).version == projection.sidecarVersion else { throw XMPStoreError.sourceChanged }
        return true
    }

    public func verifyInterruptedImageProjection(
        _ projection: CaptureMetadataProjection, published image: PhotoFile, expected: XMPVersion, in capture: PhotoCapture
    ) throws {
        guard projection.image.url == image.url, capture.files.contains(image),
              capture.reviewSidecar == projection.sidecar, try !PhotoLibrary.captureGroupHasChanged(capture),
              try publishedImageVersion(for: image) == expected else { throw XMPStoreError.sourceChanged }
        guard try readReviewSidecar(for: capture).version == projection.sidecarVersion else { throw XMPStoreError.conflict }
        if let format = MetadataEmbeddingFormat(image: image) {
            let embedded = try readImageXMP(image, kind: .init(format), readerVersion: projection.recipe.readerVersion)
            let effective = try Self.readEmbeddedForReview(image.url, metadataReaderVersion: projection.recipe.readerVersion)
            try MetadataRules.verifyEffectiveEmbedding(projection.recipe, embedded: embedded.metadata, effective: effective)
        }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
    }

    public func readVerifiedImageOnlySave(
        _ plan: CaptureMetadataWritePlan, capture: PhotoCapture, original: PhotoCapture
    ) throws -> CaptureMetadataSidecarResult {
        let projections: [CaptureMetadataProjection] = switch plan.mode {
        case .sidecar: throw XMPStoreError.sourceChanged
        case .verifyImageOnly: []
        case .embedImages(let images): images
        }
        let review = try readReviewMetadata(for: capture, metadataReaderVersion: projections.first?.recipe.readerVersion ?? .current,
                                          readOrder: plan.readOrder)
        guard review.snapshot.version == plan.expectedVersion, review.sidecarWriteError == nil else { throw XMPStoreError.conflict }
        var embedded: XMPSnapshot?
        let sources = ReviewMetadataSources(capture)
        let writtenFirst = plan.readOrder.sources.lazy.compactMap { source in
            projections.first { $0.image.url == sources.image(for: source) }
        }.first
        if let writtenFirst, let image = capture.files.first(where: { $0.url == writtenFirst.image.url }),
           let format = MetadataEmbeddingFormat(image: image) {
            let snapshot = try readImageXMP(image, kind: .init(format), readerVersion: writtenFirst.recipe.readerVersion)
            try MetadataRules.verifyEffectiveEmbedding(writtenFirst.recipe, embedded: snapshot.metadata, effective: review.values)
            embedded = snapshot
        }
        let snapshot = XMPSnapshot(metadata: review.values, version: review.snapshot.version,
                                  hasExplicitKeywords: review.snapshot.hasExplicitKeywords || embedded?.hasExplicitKeywords == true,
                                  hasExplicitLabel: review.snapshot.hasExplicitLabel || embedded?.hasExplicitLabel == true)
        let sidecar = capture.files.first { $0.kind == .xmp }
        guard try !PhotoLibrary.captureGroupHasChanged(capture) else { throw XMPStoreError.sourceChanged }
        return CaptureMetadataSidecarResult(snapshot: snapshot, previousVersion: plan.expectedVersion,
                                           previousSidecar: sidecar, sidecarFile: sidecar,
                                           projections: [], imageOnlyCapture: capture,
                                           imageFilesChanged: capture != original)
    }

    /// Renders a transfer's accepted edit into source bytes without modifying the original.
    static func renderMetadataProjection(
        _ recipe: MetadataProjectionRecipe, in url: URL, requiresWritableTarget: Bool = false,
        verifiesAuthority: Bool = false
    ) throws -> Data? {
        try MetadataRules.validateLiteralRecipe(recipe)
        if recipe.isEmpty { return nil }
        let fileExtension = url.pathExtension
        guard let fileKind = PhotoFile.Kind.from(extension: fileExtension),
              MetadataEmbeddingFormat(fileExtension: fileExtension, kind: fileKind) != nil else {
            throw XMPStoreError.unsupportedMetadataProjection(fileExtension)
        }
        guard let image = PhotoFile(url: url, kind: fileKind) else { throw XMPStoreError.sourceChanged }
        let fields = SavedEmbeddingFields(fractionalRating: recipe.fractionalRating,
                                          creatorSequence: recipe.creatorSequence, localized: recipe.localized ?? [])
        return try renderMetadataProjection(recipe.patch, in: image, fields: fields, readerVersion: recipe.readerVersion,
                                            requiresWritableTarget: requiresWritableTarget,
                                            authorityRecipe: verifiesAuthority ? recipe : nil)
    }

    static func planSonyARWProjection(
        _ recipe: MetadataProjectionRecipe, at url: URL, reading file: CaptureMetadataFile
    ) throws -> SonyARWXMPLayout.Edit? {
        try MetadataRules.validateLiteralRecipe(recipe)
        if recipe.isEmpty { return nil }
        let directory = try MetadataFileDirectory(url, kind: .arw)
        try directory.checkForManifestSidecars()
        let layout = try SonyARWXMPLayout(file)
        let packet = try MetadataRenderer.imageXMPPacket(layout.packet(in: file), layout: .arw(layout), kind: .arw,
                                       readerVersion: recipe.readerVersion, checksManifestReferences: true)
        let before = try packet.snapshot(version: .missing)
        let replacement = try MetadataRenderer.replacementPacket(
            recipe.patch, packet: packet, before: before, forTIFF: true,
            fractionalRating: recipe.fractionalRating, creatorSequence: recipe.creatorSequence,
            localized: recipe.localized ?? [], metadataReaderVersion: recipe.readerVersion, preservesKeywordEntries: true
        )
        try directory.checkForManifestSidecars()
        return try replacement.map { try layout.edit(replacingPacket: $0.data, originalByteCount: Int(file.length)) }
    }

    static func checkSonyARWProjectionAllowed(at url: URL) throws {
        try MetadataFileDirectory(url, kind: .arw).checkForManifestSidecars()
    }

    private static func renderMetadataProjection(
        _ patch: XMPPatch, in image: PhotoFile, fields: SavedEmbeddingFields,
        readerVersion: ImageMetadataReaderVersion, requiresWritableTarget: Bool = false,
        authorityRecipe: MetadataProjectionRecipe? = nil
    ) throws -> Data? {
        guard let format = MetadataEmbeddingFormat(image: image) else { throw XMPStoreError.sourceChanged }
        let url = image.url
        let kind = MetadataFileDirectory.Kind(format)
        let directory = try MetadataFileDirectory(url, kind: kind)
        try directory.checkForManifestSidecars()
        let current = try directory.read(matching: image)
        if requiresWritableTarget, current.state?.st_nlink != 1 { throw kind.formatError }
        let (data, packet, layout) = try readImageXMPContents(
            current, image: image, kind: kind, readerVersion: readerVersion, checksManifestReferences: true
        )
        let before = try packet.snapshot(version: current.version)
        let output = try MetadataRenderer.renderImageXMP(
            patch, data: data, packet: packet, layout: layout, before: before, kind: kind,
            inheritsJPEGCreators: true, savedFields: fields, metadataReaderVersion: readerVersion,
            preservesKeywordEntries: true
        )
        if let authorityRecipe {
            let embedded = try output.packet.snapshot(version: .missing).metadata
            let effective: XMPMetadata
            if let rendered = output.data {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let staged = directory.appendingPathComponent(url.lastPathComponent)
                try rendered.write(to: staged)
                effective = try readEmbeddedForReview(staged, metadataReaderVersion: readerVersion)
            } else {
                effective = try readEmbeddedForReview(url, metadataReaderVersion: readerVersion)
            }
            try MetadataRules.verifyEffectiveEmbedding(authorityRecipe, embedded: embedded, effective: effective)
        }
        return output.data
    }

    private func readImageXMP(
        _ image: PhotoFile, kind: MetadataFileDirectory.Kind, readerVersion: ImageMetadataReaderVersion = .current
    ) throws -> XMPSnapshot {
        let directory = try MetadataFileDirectory(image.url, kind: kind)
        if kind.writesRAWPacket { try directory.checkForManifestSidecars() }
        let current = try directory.read(matching: image)
        let (_, packet, _) = try Self.readImageXMPContents(current, image: image, kind: kind, readerVersion: readerVersion)
        return try packet.snapshot(version: current.version)
    }

    private func embedImageXMP(
        _ patch: XMPPatch, in image: PhotoFile, kind: MetadataFileDirectory.Kind, expected: XMPVersion?,
        sourceFiles: [PhotoFile], expectedSidecar: (url: URL, version: XMPVersion)?, savedFields: SavedEmbeddingFields? = nil,
        willExchange: (@Sendable (StagedMetadataEmbedding) -> Void)? = nil,
        resolvedReaderVersion: ImageMetadataReaderVersion? = nil, validatingCapture: PhotoCapture? = nil,
        didPublish: (() -> Void)? = nil, didRestoreDisplacedVersion: (() -> Void)? = nil,
        beforeExchange: ((XMPVersion) throws -> Void)? = nil,
        recordingChanges: MetadataChangeRecorder? = nil
    ) throws -> (snapshot: XMPSnapshot, image: PhotoFile) {
        let directory = try MetadataFileDirectory(image.url, kind: kind)
        let checksManifestSidecars = kind.imageKind != nil || resolvedReaderVersion != nil
        let current = try directory.read(matching: image)
        let (data, packet, layout) = try Self.readImageXMPContents(
            current, image: image, kind: kind, readerVersion: resolvedReaderVersion ?? .current,
            checksManifestReferences: resolvedReaderVersion != nil
        )
        if let expected, current.version != expected { throw XMPStoreError.conflict }
        guard let state = current.state, state.st_nlink == 1 else { throw kind.formatError }
        // Validate once, against the paths that will receive the result. The packet
        // and image revision have already been checked while opening the source.
        let validateSources: @Sendable () throws -> Void = {
            if let validatingCapture {
                guard try !PhotoLibrary.captureGroupHasChanged(validatingCapture) else { throw XMPStoreError.sourceChanged }
            } else {
                guard image.isCurrent() else { throw XMPStoreError.sourceChanged }
                try Self.requireCurrentSources(sourceFiles)
            }
            if checksManifestSidecars { try MetadataFileDirectory(image.url, kind: kind).checkForManifestSidecars() }
            if let expectedSidecar {
                _ = try MetadataFileDirectory(expectedSidecar.url).checked(expectedSidecar.version, keepingData: false)
            }
        }
        let before = try packet.snapshot(version: current.version)
        let effectivePatch: XMPPatch
        if resolvedReaderVersion != nil {
            effectivePatch = patch
        } else {
            let fixedDateTimeZone = TimeZone.current
            effectivePatch = try Self.resolvingTemplateActions(
                in: patch.resolvingToday(in: fixedDateTimeZone), packet: packet, before: before.metadata, sourceImage: image.url,
                fixedDateBirthClock: { Self.birthClock(in: image.url, timeZone: fixedDateTimeZone) },
                variableCaptureDayFallback: { Self.birthDay(in: image.url, timeZone: fixedDateTimeZone) }
            )
        }
        let rendered = try MetadataRenderer.renderImageXMP(
            effectivePatch, data: data, packet: packet, layout: layout, before: before, kind: kind,
            inheritsJPEGCreators: resolvedReaderVersion != nil || !sourceFiles.contains { $0.kind == .raw },
            savedFields: savedFields, metadataReaderVersion: resolvedReaderVersion ?? .current,
            preservesKeywordEntries: resolvedReaderVersion != nil
        )
        // Manual Embed and every save policy share the same effective-value check.
        // A journal callback records intent only. It never controls verification.
        func verifyEmbedding(_ snapshot: XMPSnapshot, in updated: PhotoFile) throws {
            guard let savedFields else { return }
            let version = resolvedReaderVersion ?? .current
            let recipe = MetadataProjectionRecipe(patch: effectivePatch, creatorSequence: savedFields.creatorSequence,
                                                  readerVersion: version, fractionalRating: savedFields.fractionalRating,
                                                  localized: savedFields.localized)
            let effective = try Self.readEmbeddedForReview(updated.url, requiresReadableMetadata: true, metadataReaderVersion: version)
            guard updated.isCurrent() else { throw XMPStoreError.sourceChanged }
            try MetadataRules.verifyEffectiveEmbedding(recipe, embedded: snapshot.metadata, effective: effective)
        }
        guard let output = rendered.data else {
            try validateSources()
            try verifyEmbedding(before, in: image)
            return (before, image)
        }
        let observeStagedFile: (@Sendable (stat) -> Void)?
        if let willExchange {
            observeStagedFile = { willExchange(StagedMetadataEmbedding(original: image, staged: $0)) }
        } else {
            observeStagedFile = nil
        }
        let verifyStaged = MetadataRenderer.stagedVerification(
            layout: layout, kind: kind, original: data, packet: rendered.packet, verifiesStagedJPEG: rendered.verifiesStagedJPEG,
            fileExtension: image.url.pathExtension, readerVersion: resolvedReaderVersion ?? .current
        )
        let history = try recordingChanges?.prepareRequired(from: data, to: output)
        let saved = try directory.publish(
            output, replacing: current, keepingData: true, willExchange: observeStagedFile, didPublish: didPublish,
            didRestoreDisplacedVersion: didRestoreDisplacedVersion, afterExchange: afterExchange,
            beforeExchange: { version in
                try recordingChanges?.batch?.checkpoint(image.url, parent: directory.identity(), kind: kind,
                                                         before: current.version, intended: version)
                try beforeExchange?(version)
            }, verifyStaged: verifyStaged
        ) { [beforePublish] in
            try beforePublish?()
            try validateSources()
        }
        guard let savedState = saved.state else { throw XMPStoreError.conflict }
        let updated = PhotoFile(url: image.url, kind: image.kind, fileState: savedState)
        let intended = try rendered.packet.snapshot(version: saved.version)
        let (_, publishedPacket, _) = try Self.readImageXMPContents(
            saved, image: updated, kind: kind, readerVersion: resolvedReaderVersion ?? .current, checksManifestReferences: true
        )
        let actual = try publishedPacket.snapshot(version: saved.version)
        guard actual == intended else { throw XMPStoreError.conflict }
        try verifyEmbedding(actual, in: updated)
        if let history, let recordingChanges {
            recordingChanges.record(MetadataFileChange(url: image.url, before: current, after: saved,
                                                        kind: kind, identity: try directory.identity(), bytes: history))
        }
        return (intended, updated)
    }

    private static func readImageXMPContents(
        _ contents: MetadataFileContents, image: PhotoFile, kind: MetadataFileDirectory.Kind,
        readerVersion: ImageMetadataReaderVersion = .current, checksManifestReferences: Bool = false
    ) throws -> (Data, XMPPacket, ImageXMPLayout) {
        guard let data = contents.data else { throw XMPStoreError.sourceChanged }
        return try MetadataRenderer.parse(data, fileExtension: image.url.pathExtension, kind: kind,
                                          readerVersion: readerVersion, checksManifestReferences: checksManifestReferences)
    }

    private func write(
        _ patch: XMPPatch,
        packet: XMPPacket,
        before: XMPMetadata,
        directory: MetadataFileDirectory,
        current: MetadataFileContents,
        sourceFiles: [PhotoFile] = [],
        creatorSequence: [String]? = nil
    ) throws -> (snapshot: XMPSnapshot, state: stat?) {
        let previous = try XMPSnapshot(
            metadata: before, version: current.version,
            hasExplicitKeywords: packet.hasExplicitKeywords(), hasExplicitLabel: packet.hasExplicitLabel()
        )
        guard let replacement = try MetadataRenderer.replacementPacket(
            patch, packet: packet, before: previous, creatorSequence: creatorSequence
        ) else { return (previous, current.state) }

        let saved = try directory.publish(replacement.data, replacing: current) { [beforePublish] in
            try beforePublish?()
            guard sourceFiles.allSatisfy({ $0.isCurrent() }) else { throw XMPStoreError.sourceChanged }
        }
        return (try saved.snapshot(), saved.state)
    }

}

extension XMPPacket {
    static func readFile(_ url: URL) throws -> Data? {
        try MetadataFileDirectory.readSelectedXMP(url).data
    }
}

private struct MetadataFileContents {
    let data: Data?
    let version: XMPVersion
    let state: stat?

    static let missing = MetadataFileContents(data: nil, version: .missing, state: nil)

    /// A draft or a verified predecessor knows the exact packet. For a first edit use
    /// the reviewed directory entry (including absence) against the descriptor we read.
    /// Never adopt a different sidecar just because the inspector hasn't opened yet.
    func checkSidecar(of capture: PhotoCapture?, expected: XMPVersion? = nil) throws {
        if let expected {
            guard version == expected else { throw XMPStoreError.conflict }
        } else if let capture {
            let reviewed = capture.files.first { $0.kind == .xmp }
            let opened = state.map { PhotoFile(url: capture.sidecar, kind: .xmp, fileState: $0) }
            guard opened == reviewed else { throw XMPStoreError.conflict }
        }
    }

    func snapshot() throws -> XMPSnapshot {
        try XMPPacket(data).snapshot(version: version)
    }
}

private final class MetadataFileDirectory: Sendable {
    typealias Kind = MetadataImageKind
    private let descriptor: Int32
    private let parent: URL
    private let name: String
    private let kind: Kind

    init(_ url: URL, kind: Kind = .sidecar) throws {
        let supported = switch kind {
        case .sidecar: url.pathExtension.caseInsensitiveCompare("xmp") == .orderedSame
        case .jpeg: PhotoFile.Kind.isJPEGExtension(url.pathExtension)
        case .tiff: PhotoFile.Kind.isTIFFExtension(url.pathExtension)
        case .dng: url.pathExtension.caseInsensitiveCompare("dng") == .orderedSame
        case .arw: url.pathExtension.caseInsensitiveCompare("arw") == .orderedSame
        case .cr3: url.pathExtension.caseInsensitiveCompare("cr3") == .orderedSame
        case .nef: url.pathExtension.caseInsensitiveCompare("nef") == .orderedSame
        case .qualifiedRAW(let format): url.pathExtension.lowercased() == format.rawValue
        }
        guard url.isFileURL, supported else { throw kind.formatError }
        self.kind = kind
        parent = url.deletingLastPathComponent()
        name = url.lastPathComponent
        guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0) else {
            throw XMPStoreError.invalidLocation
        }
        descriptor = parent.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw XMPStoreError.io("Open metadata folder", errno) }
    }

    deinit { close(descriptor) }

    func identity() throws -> MetadataDirectoryIdentity {
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw XMPStoreError.io("Inspect metadata folder", errno) }
        return MetadataDirectoryIdentity(device: state.st_dev, inode: state.st_ino)
    }

    func read(keepingData: Bool = true, matching image: PhotoFile? = nil) throws -> MetadataFileContents {
        try read(name, keepingData: keepingData, matching: image)
    }

    func checked(_ expected: XMPVersion, keepingData: Bool = true) throws -> MetadataFileContents {
        let current = try read(keepingData: keepingData)
        guard current.version == expected else { throw XMPStoreError.conflict }
        return current
    }

    func checkForManifestSidecars() throws {
        // The validator may locate an external manifest beside either the full name or the stem.
        let stem = (name as NSString).deletingPathExtension
        for basename in [name, stem] {
            for suffix in [".c2pa", ".C2PA"] {
                var state = stat()
                if fstatat(descriptor, basename + suffix, &state, AT_SYMLINK_NOFOLLOW) == 0 {
                    throw kind.protectedFileError
                }
                let code = errno
                // An overlong leaf cannot exist. The alternate filename may still fit.
                if code != ENOENT, code != ENAMETOOLONG { throw XMPStoreError.io("Check content credentials", code) }
            }
        }
    }

    func publish(
        _ data: Data,
        replacing current: MetadataFileContents,
        keepingData: Bool = true,
        willExchange: (@Sendable (stat) -> Void)? = nil,
        didPublish: (() -> Void)? = nil,
        didRestoreDisplacedVersion: (() -> Void)? = nil,
        afterExchange: (@Sendable () -> Void)? = nil,
        beforeExchange: ((XMPVersion) throws -> Void)? = nil,
        verifyStaged: ((Data) throws -> Void)? = nil,
        beforePublish: (@Sendable () throws -> Void)?
    ) throws -> MetadataFileContents {
        try requireWritableAPFS()
        let temporary = ".frame-review-xmp-\(UUID().uuidString).tmp"
        let stage = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard stage >= 0 else { throw XMPStoreError.io("Create XMP staging file", errno) }
        var cleanup = true
        defer {
            close(stage)
            if cleanup { unlinkat(descriptor, temporary, 0) }
        }
        if current.version.exists, kind == .sidecar { try copyPermissionsAndAttributes(to: stage, expected: current.version) }
        try write(data, to: stage)
        if kind.imageKind != nil { try copyPermissionsAndAttributes(to: stage, expected: current.version) }
        guard fsync(stage) == 0 else { throw XMPStoreError.io("Sync XMP staging file", errno) }
        let staged = try read(temporary, keepingData: verifyStaged != nil)
        let newVersion = staged.version
        guard let stagedState = staged.state, newVersion.digest == Data(SHA256.hash(data: data)) else {
            throw XMPStoreError.conflict
        }
        if let verifyStaged {
            guard let data = staged.data else { throw XMPStoreError.conflict }
            try verifyStaged(data)
        }
        try beforeExchange?(newVersion)
        let checked = try checked(current.version, keepingData: false)
        if kind.imageKind != nil, checked.state?.st_nlink != 1 { throw kind.formatError }
        try beforePublish?()
        try Task.checkCancellation()
        let flags = current.version.exists ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        willExchange?(stagedState)
        guard renameatx_np(descriptor, temporary, descriptor, name, flags) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOENT { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Publish metadata file", code)
        }
        didPublish?()
        // The staging name now contains the previous revision after an exchange.
        // Keep it if validation fails so another writer's data stays recoverable.
        cleanup = !current.version.exists
        afterExchange?()
        if current.version.exists {
            let displaced = try recoveryRead(temporary)
            guard displaced.version == current.version else {
                do {
                    try restoreDisplacedVersion(displaced.version, published: newVersion, using: temporary)
                } catch {
                    throw recoveryError(temporary)
                }
                cleanup = true
                didRestoreDisplacedVersion?()
                throw XMPStoreError.conflict
            }
        }
        let saved: MetadataFileContents
        do {
            saved = try read(keepingData: keepingData)
            guard saved.version == newVersion else { throw XMPStoreError.conflict }
            if let imageKind = kind.imageKind, let state = saved.state {
                let url = parent.appendingPathComponent(name)
                guard PhotoFile(url: url, kind: imageKind, fileState: state).isCurrent() else {
                    throw XMPStoreError.conflict
                }
            }
            if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
        } catch {
            if current.version.exists { throw recoveryError(temporary) }
            throw error
        }
        cleanup = true
        return saved
    }

    func removeVerifiedSidecar(
        _ current: MetadataFileContents,
        didPublish: () -> Void,
        didRestoreDisplacedVersion: () -> Void,
        afterMove: (@Sendable () -> Void)?,
        beforeRemove: @Sendable () throws -> Void
    ) throws {
        try requireWritableAPFS()
        guard current.version.exists else { throw XMPStoreError.conflict }
        _ = try checked(current.version, keepingData: false)
        try beforeRemove()
        try Task.checkCancellation()
        let temporary = ".frame-review-xmp-\(UUID().uuidString).tmp"
        guard renameatx_np(descriptor, name, descriptor, temporary, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOENT { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Move sidecar for removal", code)
        }
        didPublish()
        afterMove?()
        let displaced = try recoveryRead(temporary)
        guard displaced.version.exists else { throw XMPStoreError.conflict }
        if displaced.version != current.version {
            var restoredName = false
            do {
                try requireCurrentDirectory()
                _ = try checked(.missing, keepingData: false)
                guard try read(temporary, keepingData: false).version == displaced.version,
                      renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw XMPStoreError.conflict
                }
                restoredName = true
                if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
                _ = try checked(displaced.version, keepingData: false)
                try requireCurrentDirectory()
            } catch {
                if restoredName { throw error }
                throw recoveryError(temporary)
            }
            didRestoreDisplacedVersion()
            throw XMPStoreError.conflict
        }

        do {
            try requireCurrentDirectory()
            _ = try checked(.missing, keepingData: false)
            if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
            guard try read(temporary, keepingData: false).version == current.version,
                  unlinkat(descriptor, temporary, 0) == 0 else { throw XMPStoreError.conflict }
        } catch {
            throw recoveryError(temporary)
        }
        _ = try checked(.missing, keepingData: false)
    }

    private func restoreDisplacedVersion(_ displaced: XMPVersion, published: XMPVersion, using temporary: String) throws {
        try requireCurrentDirectory()
        guard displaced.exists, try read(temporary, keepingData: false).version == displaced,
              try read(keepingData: false).version == published else {
            throw XMPStoreError.conflict
        }
        guard renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_SWAP)) == 0 else {
            throw XMPStoreError.io("Restore displaced metadata file", errno)
        }
        if let code = syncDirectoryDescriptor(descriptor) { throw XMPStoreError.io("Sync XMP folder", code) }
        guard try read(temporary, keepingData: false).version == published,
              try read(keepingData: false).version == displaced else {
            throw XMPStoreError.conflict
        }
        try requireCurrentDirectory()
    }

    private func requireCurrentDirectory() throws {
        let visible = try MetadataFileDirectory(parent.appendingPathComponent(name), kind: kind)
        guard try visible.identity() == identity() else { throw XMPStoreError.conflict }
    }

    private func requireWritableAPFS() throws {
        var information = statfs()
        guard fstatfs(descriptor, &information) == 0 else {
            throw XMPStoreError.io("Inspect metadata volume", errno)
        }
        let fileSystem = withUnsafeBytes(of: &information.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard fileSystem == "apfs", information.f_flags & UInt32(MNT_LOCAL) != 0,
              information.f_flags & UInt32(MNT_RDONLY) == 0 else {
            throw XMPStoreError.readOnlyVolume
        }
    }

    private func recoveryRead(_ name: String) throws -> MetadataFileContents {
        do { return try read(name, keepingData: false) }
        catch { throw recoveryError(name) }
    }

    private func recoveryError(_ name: String) -> XMPStoreError {
        .recoveryCopy(parent.appendingPathComponent(name))
    }

    private func read(_ name: String, keepingData: Bool, matching image: PhotoFile? = nil) throws -> MetadataFileContents {
        let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        return try Self.readContents(from: file, kind: kind, keepingData: keepingData, matching: image)
    }

    static func readSelectedXMP(_ url: URL) throws -> MetadataFileContents {
        // Read-only callers need no directory descriptor for sibling lookup or publication.
        guard url.isFileURL, url.pathExtension.caseInsensitiveCompare("xmp") == .orderedSame else {
            throw XMPStoreError.invalidLocation
        }
        return try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw XMPStoreError.invalidLocation }
            let file = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            return try readContents(from: file, kind: .sidecar, keepingData: true)
        }
    }

    private static func readContents(from file: Int32, kind: Kind, keepingData: Bool,
                                     matching image: PhotoFile? = nil) throws -> MetadataFileContents {
        guard file >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            if code == ELOOP { throw XMPStoreError.invalidLocation }
            throw XMPStoreError.io("Open metadata file", code)
        }
        defer { close(file) }

        let before = try fileState(file)
        // Reuse the open descriptor's stat before allocating or reading a replacement image.
        if let image {
            guard image.kind == kind.imageKind,
                  PhotoFile(url: image.url, kind: image.kind, fileState: before).revision == image.revision
            else { throw XMPStoreError.sourceChanged }
        }
        let limit = kind.limit
        guard before.st_size <= limit else { throw kind.sizeError }
        var data = Data()
        if keepingData { data.reserveCapacity(Int(before.st_size)) }
        var hash = SHA256()
        var bytesRead = 0
        let bufferSize = Int(min(1_048_576, max(4_096, before.st_size)))
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while true {
            let count = Darwin.read(file, buffer, bufferSize)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw XMPStoreError.io("Read metadata file", errno)
            }
            bytesRead += count
            guard bytesRead <= limit else { throw kind.sizeError }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            if keepingData { data.append(buffer, count: count) }
        }
        let after = try fileState(file)
        guard before.st_size == after.st_size, bytesRead == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw XMPStoreError.conflict
        }
        return MetadataFileContents(data: keepingData ? data : nil, version: XMPVersion(
            digest: Data(hash.finalize()),
            device: after.st_dev,
            inode: after.st_ino
        ), state: after)
    }

    private static func fileState(_ file: Int32) throws -> stat {
        var information = stat()
        guard fstat(file, &information) == 0 else { throw XMPStoreError.io("Inspect metadata file", errno) }
        guard information.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
            throw XMPStoreError.invalidLocation
        }
        return information
    }

    private func copyPermissionsAndAttributes(to stage: Int32, expected: XMPVersion) throws {
        if kind.imageKind != nil, faccessat(descriptor, name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) != 0 {
            throw XMPStoreError.io("Check permission to edit image metadata", errno)
        }
        // A write-open can update the original's quarantine attributes in the app sandbox.
        let accessMode = kind.imageKind == nil ? O_RDWR : O_RDONLY
        let file = openat(descriptor, name, accessMode | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            let code = errno
            if code == ENOENT || code == ELOOP { throw XMPStoreError.conflict }
            throw XMPStoreError.io("Open existing metadata file", code)
        }
        defer { close(file) }
        let information = try Self.fileState(file)
        guard information.st_dev == expected.device, information.st_ino == expected.inode else {
            throw XMPStoreError.conflict
        }
        if kind.imageKind != nil {
            guard fcopyfile(file, stage, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw XMPStoreError.io("Preserve image file attributes", errno)
            }
            // COPYFILE_STAT preserves the modification time but leaves creation time at staging.
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
            var creationTime = information.st_birthtimespec
            guard fsetattrlist(stage, &attributes, &creationTime, MemoryLayout<timespec>.size, 0) == 0 else {
                throw XMPStoreError.io("Preserve image creation time", errno)
            }
            let copy = try Self.fileState(stage)
            guard copy.st_mode == information.st_mode, copy.st_uid == information.st_uid,
                  copy.st_gid == information.st_gid, copy.st_flags == information.st_flags,
                  copy.st_mtimespec.tv_sec == information.st_mtimespec.tv_sec,
                  copy.st_mtimespec.tv_nsec == information.st_mtimespec.tv_nsec,
                  copy.st_birthtimespec.tv_sec == information.st_birthtimespec.tv_sec,
                  copy.st_birthtimespec.tv_nsec == information.st_birthtimespec.tv_nsec else {
                throw XMPStoreError.io("Check preserved image file attributes", EPERM)
            }
            return
        }
        guard fchmod(stage, information.st_mode & UInt16(0o777)) == 0,
              fcopyfile(file, stage, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else {
            throw XMPStoreError.io("Preserve XMP file attributes", errno)
        }
    }

    private func write(_ bytes: Data, to file: Int32) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let position = start.advanced(by: buffer.count - remaining)
                let count = Darwin.write(file, position, remaining)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw XMPStoreError.io("Write XMP staging file", count == 0 ? EIO : errno) }
                remaining -= count
            }
        }
    }
}

extension PhotoMechanicTemplate {
    public static func encode(_ patch: XMPPatch) throws -> Data {
        try encode(patch, applicationName: AppMetadata.displayName)
    }

    public static func read(from url: URL) throws -> XMPPatch {
        guard let data = try XMPPacket.readFile(url) else { throw PhotoMechanicTemplateError.missingFile }
        return try decode(data)
    }
}
