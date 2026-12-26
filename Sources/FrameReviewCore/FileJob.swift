import CryptoKit
import Darwin
import Dispatch
import Foundation
import FrameReviewMetadata

/// The number belongs to a capture. Every companion uses the same offset.
public struct FilenameSequence: Equatable, Sendable {
    public let start: Int
    public let digits: Int

    public init(start: Int, digits: Int) {
        self.start = start
        self.digits = digits
    }

    public init?(_ text: String) {
        let width = text.utf8.count
        guard (1...12).contains(width), text.utf8.allSatisfy({ (48...57).contains($0) }),
              let start = Int(text) else { return nil }
        self.init(start: start, digits: width)
    }

    public func number(at offset: Int = 0) throws -> String {
        let (number, overflow) = start.addingReportingOverflow(offset)
        guard !overflow, number >= 0, (1...12).contains(digits) else { throw FileOperationError.invalidRecipe }
        let text = String(number)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }
}

public struct RenameRecipe: Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case literal(String), original, sequence
    }

    public let parts: [Part]
    public let start: Int
    public let padding: Int
    public let exactStem: String?

    public var prefix: String {
        if case let .literal(value) = parts.first { return value }
        return ""
    }

    public init(prefix: String, start: Int = 1, padding: Int = 4, exactStem: String? = nil) {
        self.parts = [.literal(prefix), .sequence]
        self.start = start
        self.padding = padding
        self.exactStem = exactStem
    }

    public init(parts: [Part], sequence: FilenameSequence) {
        self.parts = parts
        self.start = sequence.start
        self.padding = sequence.digits
        self.exactStem = nil
    }

    public func filename(groupOffset: Int, extension fileExtension: String, original: String = "") throws -> String {
        var stem = ""
        if let exactStem {
            guard groupOffset == 0 else { throw FileOperationError.invalidRecipe }
            stem = exactStem
        } else {
            for part in parts {
                switch part {
                case .literal(let text): stem += text
                case .original:
                    guard !original.isEmpty else { throw FileOperationError.invalidRecipe }
                    stem += original
                case .sequence: stem += try FilenameSequence(start: start, digits: padding).number(at: groupOffset)
                }
            }
        }
        let name = stem + (fileExtension.isEmpty ? "" : ".\(fileExtension)")
        guard !stem.isEmpty, !stem.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil, name.utf8.count <= Int(NAME_MAX) else {
            throw FileOperationError.invalidRecipe
        }
        return name
    }
}

public enum FileJobKind: String, Codable, Sendable {
    case copy, rename
}

/// Resolve the first member's persisted markers identically for execution,
/// history projections and recovery. An unmarked legacy copy is never Ingest.
enum FileJobPurpose: Sendable {
    case rename, copy, photoCopy, ingest, autoIngest

    init(kind: FileJobKind, photoCopy: Bool, copyFinish: Bool, manualIngest: Bool, ingestFinish: Bool, automatic: Bool) {
        if kind == .rename { self = .rename }
        else if photoCopy || copyFinish { self = .photoCopy }
        else if automatic { self = .autoIngest }
        else if manualIngest || ingestFinish { self = .ingest }
        else { self = .copy }
    }

    var isIngest: Bool { self == .ingest || self == .autoIngest }

    var workflow: JobLogWorkflow {
        switch self {
        case .rename: .rename
        case .copy, .photoCopy: .copyPhotos
        case .ingest: .ingest
        case .autoIngest: .autoIngest
        }
    }
}

public enum FileJobRole: String, Codable, Sendable {
    case primary, backup, rename
}

public enum FileJobStatus: String, Codable, Sendable {
    case pending, complete, failed
}

enum BatchPublication: String, Codable { case applying, reversing, reversed, retained }

public enum IngestEnding: String, Codable, Sendable { case stopped, failed, interrupted }

public struct FileJobItem: Identifiable, Codable, Sendable {
    public let id: UUID
    public internal(set) var group: Int
    public let source: URL
    public let destination: URL
    public let role: FileJobRole
    public internal(set) var trashLocation: URL?
    public internal(set) var status: FileJobStatus = .pending
    public internal(set) var error: String?
    public internal(set) var failure: FileOperationFailure?
    public internal(set) var verifiedSHA256: String?
    public internal(set) var stageCleanupIssue: String?

    let sourceVersion: FileVersion
    var folderIdentity: FileIdentity
    var volumeUUID: String?
    var stageIdentity: FileIdentity?
    var stageToken: UUID?
    var stageVerified: Bool?
    var unpublishedStageCleaned: Bool?
    var copyMetadata: PreparedCopyMetadata?
    var copyImageMetadata: PreparedCopyImageMetadata?
    public internal(set) var metadataIssue: CopyMetadataIssue?
    var reviewedCopyOutput: ReviewedCopyOutput?
    var reviewedReplacement: FileVersion?
    var displacedDestination: FileLocationReceipt?
    public var restoredByLocation: Bool { displacedDestination != nil }
    /// A file drop names the exact files. An absent value keeps older jobs' whole-photo move checks.
    var explicitFile: Bool?
    var expectedNoSidecar: URL?
    var verifiedOutputByteCount: Int64?
    // The first item carries the transaction marker in the existing durable journal.
    var batchPublication: BatchPublication?
    var started: Bool?
    // Reporting and publication safety are independent. A partial pair can still
    // require protection after its one terminal event has reached the Log.
    var ingestEnding: IngestEnding?
    var continuedFrom: UUID?
    var ingestReportPending: Bool?
    var needsIngestInspection: Bool?
    var publicationUncertain: Bool?
    var retirementPending: Bool?
    var sourceRetirement: FileLocationReceipt?

    /// Preserve original status values for old journals and summary triggers.
    public var outcome: OperationOutcome {
        if status == .complete { return .verified }
        if let observedRename { return observedRename }
        if publicationUncertain == true || residualStage != nil { return .uncertain }
        if status == .failed { return .failed }
        return stageIdentity != nil && unpublishedStageCleaned != true ? .uncertain : .unattempted
    }
    var batchStageVersion: FileVersion?
    var publishedCopyVersion: FileVersion?
    var createdCopyFolder: Bool?
    var manualPhotoCopy: Bool?
    var reviewHistoryReplay: Bool?
    var publishedRenameVersion: FileVersion?
    // An interrupted rename can leave companions at the name Undo will restore.
    var rejoining: [PhotoFile]?
    var observedRename: OperationOutcome?
    var ingestContext: ExportIngestContext?
    var manualIngest: Bool?
    var copyFinishAction: PhotoCopyFinishAction?
    var ingestFinishAction: IngestFinishAction?
    var autoIngestRuleID: UUID?

    var stageName: String { ".frame-review-\((stageToken ?? id).uuidString).partial" }
    public var residualStage: URL? {
        guard stageCleanupIssue != nil, unpublishedStageCleaned != true else { return nil }
        return destination.deletingLastPathComponent().appendingPathComponent(stageName)
    }
    public var possibleResidualStage: URL? {
        guard status != .complete, stageIdentity != nil, unpublishedStageCleaned != true else { return nil }
        return destination.deletingLastPathComponent().appendingPathComponent(stageName)
    }
    var plannedCopyBytes: Int64 {
        copyMetadata?.plannedByteCount ?? copyImageMetadata?.savedJPEG?.outputByteCount
            ?? copyImageMetadata?.strictProjection?.byteCount ?? sourceVersion.byteCount
    }
    var transformsCopy: Bool { copyMetadata != nil || copyImageMetadata != nil }
    var streamsSonyProjection: Bool {
        copyMetadata == nil && copyImageMetadata?.savedJPEG == nil && copyImageMetadata?.projection != nil
            && MetadataEmbeddingFormat(fileExtension: source.pathExtension, kind: .raw) == .arw
    }

    func matchesPublishedRename(_ version: FileVersion) -> Bool {
        if let publishedRenameVersion { return version == publishedRenameVersion }
        return reviewHistoryReplay != true && version.matchesAfterRename(sourceVersion)
    }

    func matchesPublishedCopy(_ version: FileVersion) -> Bool {
        stageVerified != false && verifiedSHA256 != nil && version.identity == stageIdentity
            && version.byteCount == (verifiedOutputByteCount ?? sourceVersion.byteCount) && version.modified == sourceVersion.modified
    }

    /// A Move and its Undo use this job's already verified bytes. A new Ingest
    /// or Copy request must independently establish equality with its own inputs.
    var verifiedCopyVersion: FileVersion? {
        guard status == .complete, verifiedSHA256 != nil, stageVerified != false else { return nil }
        return publishedCopyVersion ?? reviewedCopyOutput?.version
    }

    func checkPhotoCopySourceVersion() throws {
        if let copyMetadata { try copyMetadata.checkSources() }
        else {
            guard try FileVersion.read(source) == sourceVersion else { throw FileOperationError.changed(source) }
            try copyImageMetadata?.metadataSources.check()
        }
        try checkExpectedSidecarAbsence()
    }

    func renderTransformedCopy(streamingFrom file: ReadFile? = nil) throws -> RenderedCopyMetadata {
        if let copyMetadata { return RenderedCopyMetadata(bytes: try copyMetadata.render()) }
        if let copyImageMetadata {
            return try copyImageMetadata.render(source: source, expectedVersion: sourceVersion, streamingFrom: file)
        }
        return RenderedCopyMetadata(issue: metadataIssue)
    }

    func checkExpectedSidecarAbsence() throws {
        if let expectedNoSidecar { try requireMissingCopySidecar(expectedNoSidecar) }
    }

    func ingestSourceProof() throws -> IngestSourceProof {
        try checkPhotoCopySourceVersion()
        let rendered = try copyMetadata?.plannedDigest == nil ? renderTransformedCopy() : RenderedCopyMetadata()
        let digest: String
        if let planned = copyMetadata?.plannedDigest {
            digest = planned
        } else if let data = rendered.bytes {
            digest = PreparedCopyMetadata.digest(data)
        } else {
            let file = try ReadFile(url: source)
            guard file.version == sourceVersion else { throw FileOperationError.changed(source) }
            digest = try file.consume(overlapHashing: true)
        }
        try checkPhotoCopySourceVersion()
        return IngestSourceProof(digest: digest, revalidate: { try checkPhotoCopySourceVersion() }, metadataIssue: rendered.issue)
    }

    func completedCopyProof(includingReviewedOutput: Bool = true) throws -> IngestFileProof? {
        let reviewed = includingReviewedOutput ? reviewedCopyOutput : nil
        guard status == .complete, stageVerified != false, let digest = verifiedSHA256,
              reviewed != nil || stageIdentity != nil else { return nil }
        let parent = destination.deletingLastPathComponent()
        let name = destination.lastPathComponent
        let folder = try JobDirectory(url: parent, writable: false)
        guard folder.url.path == parent.path, folder.identity == folderIdentity, folder.volumeUUID == volumeUUID else {
            return nil
        }
        let output = try ReadFile(folder: folder, name: name)
        let version = output.version
        if let reviewed {
            guard version == reviewed.version, digest == reviewed.digest else { return nil }
        } else {
            guard version.identity == stageIdentity,
                  explicitFile != true || version == publishedCopyVersion,
                  version.byteCount == (verifiedOutputByteCount ?? sourceVersion.byteCount) else { return nil }
        }
        guard try output.consume(overlapHashing: true) == digest, try folder.version(name) == version else { return nil }
        try folder.checkPathIdentity()
        return IngestFileProof(digest: digest, revalidate: {
            let folder = try JobDirectory(url: parent, writable: false)
            guard folder.url.path == parent.path, folder.identity == folderIdentity, folder.volumeUUID == volumeUUID,
                  try folder.version(name) == version else { throw FileOperationError.changed(destination) }
            try folder.checkPathIdentity()
        })
    }

    var isIngestTemplateSidecar: Bool { copyMetadata != nil }

    func matchesIngestTemplate(of other: Self) -> Bool {
        guard let earlier = copyMetadata, let current = other.copyMetadata else { return false }
        return earlier.sources == current.sources && earlier.patch == current.patch
            && earlier.fixedDateBirthClock == current.fixedDateBirthClock
            && earlier.variableCaptureDayFallback == current.variableCaptureDayFallback
            && earlier.variableCaptureShortDate == current.variableCaptureShortDate
    }

    func isIngestMediaWithDifferentEmbedding(from other: Self) -> Bool {
        guard copyMetadata == nil, other.copyMetadata == nil, source == other.source,
              sourceVersion == other.sourceVersion else { return false }
        return (copyImageMetadata == nil) != (other.copyImageMetadata == nil)
    }
}

public struct CopyMetadataIssue: Codable, Sendable {
    public let reason: String
    public let isSkipped: Bool
}

struct ReviewedCopyOutput: Codable, Sendable {
    let version: FileVersion
    let digest: String
}

struct CopyMetadataCompanion: Codable, Equatable, Sendable {
    let image: URL
    let version: FileVersion
}

struct PreparedCopyMetadata: Codable, Sendable {
    let image: URL
    let imageVersion: FileVersion
    let sidecar: URL?
    let sidecarVersion: FileVersion?
    let companion: CopyMetadataCompanion?
    // Absent in older journals. Replay those with the original primary-only resolver.
    var readOrder: MetadataReadOrder? = nil
    let patch: XMPPatch
    // A reopened job uses the preview's creation clock and day even if the Mac's time zone changed.
    let fixedDateBirthClock: String?
    let variableCaptureDayFallback: String?
    let variableCaptureShortDate: String?
    // The former flag is needed for journals written before the reader version was recorded.
    let readsContainerMetadata: Bool?
    let metadataReaderVersion: ImageMetadataReaderVersion?
    var plannedDigest: String?
    var plannedByteCount: Int64?

    var sources: CopyMetadataSources {
        CopyMetadataSources(image: image, imageVersion: imageVersion, sidecar: sidecar, sidecarVersion: sidecarVersion,
                            companion: companion)
    }

    func checkSources() throws {
        try sources.check()
    }

    func render() throws -> Data {
        // Older accepted jobs can contain an empty sidecar. They must still produce their planned bytes.
        guard let bytes = try render(includingUnchangedEmptyPacket: true) else {
            throw FileOperationError.changed(sidecar ?? image)
        }
        return bytes
    }

    func plannedOutput() throws -> Self? {
        if plannedDigest != nil { return self }
        guard let bytes = try render(includingUnchangedEmptyPacket: false) else {
            guard sidecarVersion == nil else { throw FileOperationError.changed(sidecar ?? image) }
            return nil
        }
        var planned = self
        planned.plannedDigest = Self.digest(bytes)
        planned.plannedByteCount = Int64(bytes.count)
        return planned
    }

    private func render(includingUnchangedEmptyPacket: Bool) throws -> Data? {
        try checkSources()
        let reader = metadataReaderVersion ?? (readsContainerMetadata == true ? .containerClocks : .original)
        let bytes = try XMPStore.renderCopyMetadata(
            patch, sourceSidecar: sidecar, sourceImage: image, fixedDateBirthClock: fixedDateBirthClock,
            variableCaptureDayFallback: variableCaptureDayFallback, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: reader, includingUnchangedEmptyPacket: includingUnchangedEmptyPacket,
            projectsImages: false, readOrder: readOrder, companion: companion?.image
        ).sidecar
        try checkSources()
        if let plannedDigest {
            guard let bytes, Self.digest(bytes) == plannedDigest else {
                throw FileOperationError.changed(sidecarVersion == nil ? image : sidecar ?? image)
            }
        }
        return bytes
    }

    func planWithImageProjection(
        requiresAuthoritativeEmbedding: Bool = false
    ) throws -> (sidecar: Self?, projection: MetadataProjectionRecipe, rewritesSidecar: Bool) {
        try checkSources()
        let rendered = try XMPStore.renderCopyMetadata(
            patch, sourceSidecar: sidecar, sourceImage: image, fixedDateBirthClock: fixedDateBirthClock,
            variableCaptureDayFallback: variableCaptureDayFallback, variableCaptureShortDate: variableCaptureShortDate,
            metadataReaderVersion: metadataReaderVersion ?? .current,
            requiresAuthoritativeEmbedding: requiresAuthoritativeEmbedding, readOrder: readOrder, companion: companion?.image
        )
        try checkSources()
        guard let bytes = rendered.sidecar else {
            guard sidecarVersion == nil else { throw FileOperationError.changed(sidecar ?? image) }
            return (nil, rendered.projection, false)
        }
        var planned = self
        planned.plannedDigest = Self.digest(bytes)
        planned.plannedByteCount = Int64(bytes.count)
        return (planned, rendered.projection, rendered.rewritesSidecar)
    }

    static func digest(_ bytes: Data) -> String {
        transferDigestHex(SHA256.hash(data: bytes))
    }
}

struct CopyMetadataSources: Codable, Equatable, Sendable {
    let image: URL
    let imageVersion: FileVersion
    let sidecar: URL?
    let sidecarVersion: FileVersion?
    var companion: CopyMetadataCompanion? = nil

    func check() throws {
        guard try FileVersion.readIfPresent(image) == imageVersion else { throw FileOperationError.changed(image) }
        if let sidecar, try FileVersion.readIfPresent(sidecar) != sidecarVersion { throw FileOperationError.changed(sidecar) }
        if let companion, try FileVersion.readIfPresent(companion.image) != companion.version {
            throw FileOperationError.changed(companion.image)
        }
    }
}

struct PreparedCopyImageMetadata: Codable, Sendable {
    let metadataSources: CopyMetadataSources
    var projection: MetadataProjectionRecipe?
    var savedJPEG: PreparedSavedJPEGCopy?
    var strictProjection: PreparedStrictCopyProjection?

    func render(source: URL, expectedVersion: FileVersion, streamingFrom file: ReadFile?) throws -> RenderedCopyMetadata {
        try metadataSources.check()
        guard try FileVersion.read(source) == expectedVersion else { throw FileOperationError.changed(source) }
        let output: RenderedCopyMetadata
        if let savedJPEG {
            guard let image = PhotoFile(url: source, kind: .raster),
                  let bytes = try Self.planSavedJPEG(
                    in: image, sources: metadataSources, template: savedJPEG.template,
                    readerVersion: savedJPEG.readerVersion ?? .captureMetadataWritePolicy
                  ).bytes,
                  Int64(bytes.count) == savedJPEG.outputByteCount,
                  PreparedCopyMetadata.digest(bytes) == savedJPEG.outputDigest else {
                throw FileOperationError.changed(source)
            }
            output = RenderedCopyMetadata(bytes: bytes)
        } else if let projection {
            do {
                if let file {
                    let edit = try XMPStore.planSonyARWProjection(projection, at: source, reading: file.metadataFile)
                    if let strictProjection, edit?.outputByteCount != strictProjection.byteCount {
                        throw FileOperationError.changed(source)
                    }
                    output = RenderedCopyMetadata(sonyEdit: edit)
                } else {
                    let bytes = try XMPStore.renderMetadataProjection(projection, in: source)
                    if let strictProjection {
                        guard let bytes, bytes.count == strictProjection.byteCount,
                              PreparedCopyMetadata.digest(bytes) == strictProjection.digest else {
                            throw FileOperationError.changed(source)
                        }
                    }
                    output = RenderedCopyMetadata(bytes: bytes)
                }
            } catch let error as XMPStoreError where strictProjection == nil && error.isUnsupportedMetadataEmbedding {
                output = RenderedCopyMetadata(issue: CopyMetadataIssue(reason: error.localizedDescription, isSkipped: true))
            }
        } else {
            throw FileOperationError.invalidRecipe
        }
        guard try FileVersion.read(source) == expectedVersion else { throw FileOperationError.changed(source) }
        try metadataSources.check()
        return output
    }

    static func planSavedJPEG(
        in image: PhotoFile, sources: CopyMetadataSources, template: PreparedCopyMetadata?,
        readerVersion: ImageMetadataReaderVersion
    ) throws -> (bytes: Data?, projection: MetadataProjectionRecipe?) {
        try sources.check()
        let rendered = if let template {
            try XMPStore.planSavedJPEGMetadata(packet: template.render(), in: image, readerVersion: readerVersion)
        } else if let sidecar = sources.sidecar {
            try XMPStore.planSavedJPEGMetadata(from: sidecar, in: image, readerVersion: readerVersion)
        } else {
            throw FileOperationError.invalidRecipe
        }
        try sources.check()
        return rendered
    }
}

struct PreparedStrictCopyProjection: Codable, Sendable {
    let byteCount: Int64
    let digest: String
}

struct PreparedSavedJPEGCopy: Codable, Sendable {
    let template: PreparedCopyMetadata?
    let outputByteCount: Int64
    let outputDigest: String
    let readerVersion: ImageMetadataReaderVersion?
}

struct RenderedCopyMetadata {
    var bytes: Data?
    var sonyEdit: SonyARWXMPLayout.Edit?
    var issue: CopyMetadataIssue?
}

func requireMissingCopySidecar(_ sidecar: URL) throws {
    guard try FileVersion.readIfPresent(sidecar) == nil else { throw FileOperationError.changed(sidecar) }
}

/// The actual names and file identities of a completed local move or rename.
public struct ReviewFileHistoryReceipt: Sendable {
    public struct Member: Sendable {
        public let group: Int
        public var original: PhotoFile
        public var moved: PhotoFile
        let originalFolder: FolderScanRootIdentity
        let movedFolder: FolderScanRootIdentity
        let destinationAlreadyExisted: Bool
        let digest: String?
        var rejoining: [PhotoFile]?

        public func replayFiles(_ direction: ReviewHistoryDirection) -> (source: PhotoFile, destination: PhotoFile) {
            direction == .undo ? (moved, original) : (original, moved)
        }
    }

    public internal(set) var members: [Member]
    let isRename: Bool
    let reviewDirectories: [URL: URL]

    /// Earlier metadata may use the scanner's directory spelling while a
    /// transfer used Foundation's resolved path (e.g. /private/var and /var).
    public func restorations(from before: PhotoFile, to after: PhotoFile) -> [FileLocationReceipt.Restoration] {
        guard !reviewDirectories.isEmpty, let folder = reviewDirectories[before.url.deletingLastPathComponent()] else {
            return [(before, after)]
        }
        let url = folder.appendingPathComponent(before.url.lastPathComponent, isDirectory: false)
        return [(before, after), (before.usingPath(url), after.usingPath(url))]
    }

    /// Redo may repeat a complete change, but must never recreate a split photograph.
    public mutating func excludeRepairedGroups() {
        members.removeAll { $0.rejoining != nil }
    }

    /// A capture already at the destination keeps its own local marks and review position.
    public var relocatedCaptureGroups: Set<Int> {
        let existing = members.lazy.filter { $0.rejoining != nil || ($0.destinationAlreadyExisted && $0.moved.kind.isImage) }.map(\.group)
        return Set(members.map(\.group)).subtracting(existing)
    }

    public mutating func rebind(_ expected: PhotoFile, to actual: PhotoFile) {
        guard expected.url == actual.url else { return }
        for index in members.indices {
            if members[index].original == expected { members[index].original = actual }
            if members[index].moved == expected { members[index].moved = actual }
        }
    }
}

public struct FileHistoryReplayFailure: LocalizedError, Sendable {
    public enum Outcome: String, Sendable {
        case unchanged = "Unchanged"
        case moved = "Moved"
        case copied = "Copied, source still present"
        case copiedWithSourceAbsent = "Copied, source absent"
        case uncertain = "File state could not be confirmed"
    }

    public struct File: Sendable {
        public let source: URL
        public let destination: URL
        public let outcome: Outcome
    }

    public let reason: String
    public let files: [File]
    public let stopped: Bool
    public let verifiedRenames: ReviewFileHistoryReceipt?
    public let verifiedLocations: [FileLocationReceipt]
    /// A Move replay writes new copies, even when only part of the job finishes.
    public let verifiedCopies: [FileLocationReceipt.Restoration]

    public var errorDescription: String? { reason }
}

public struct FileJob: Identifiable, Sendable {
    public let id: UUID
    public let kind: FileJobKind
    public let createdAt: Date
    public internal(set) var items: [FileJobItem]
    var recordedManualIngest = false
    var ingestSourceReceipts: [Int: IngestSourceCaptureReceipt] = [:]
    var ingestSourceRoute: IngestSourceRoute?

    public var isComplete: Bool { items.allSatisfy { $0.status == .complete } }
    public var completedCount: Int { items.count { $0.status == .complete } }
    public var failedCount: Int { items.filter { $0.status == .failed }.count }
    var isHistoryReplay: Bool { items.first?.reviewHistoryReplay == true }
    public var isFileDrop: Bool { !items.isEmpty && items.allSatisfy { $0.explicitFile == true } }
    public var isPhotoCopy: Bool { purpose == .photoCopy }
    public var copyFinishAction: PhotoCopyFinishAction? { items.first?.copyFinishAction }
    public var ingestFinishAction: IngestFinishAction? { items.first?.ingestFinishAction }
    public var autoIngestRuleID: UUID? { items.first?.autoIngestRuleID }

    public var ingestEnding: IngestEnding? { items.first?.ingestEnding }

    public var isIngest: Bool { purpose.isIngest }

    /// Only affected outputs need inspection. The source remains usable for a new, verified copy.
    public var unresolvedIngestDestinations: [URL] {
        guard isIngest else { return [] }
        return items.compactMap { $0.needsIngestInspection == true ? $0.destination : nil }
    }

    private var purpose: FileJobPurpose {
        FileJobPurpose(kind: kind, photoCopy: items.first?.manualPhotoCopy == true, copyFinish: copyFinishAction != nil,
                       manualIngest: recordedManualIngest || items.first?.manualIngest == true,
                       ingestFinish: ingestFinishAction != nil, automatic: autoIngestRuleID != nil)
    }

    public var summary: FileJobSummary {
        var completed = 0
        var failed = 0
        var primary: URL?
        var backup: URL?
        for item in items {
            if item.status == .complete { completed += 1 }
            if item.status == .failed { failed += 1 }
            if item.role == .backup {
                if backup == nil { backup = item.destination.deletingLastPathComponent() }
            } else if primary == nil {
                primary = item.destination.deletingLastPathComponent()
            }
        }
        return FileJobSummary(id: id, kind: kind, createdAt: createdAt, completedCount: completed, failedCount: failed,
                              totalCount: items.count, primaryDirectory: primary, backupDirectory: backup,
                              purpose: purpose, copyFinishAction: copyFinishAction,
                              ingestFinishAction: ingestFinishAction, autoIngestRuleID: autoIngestRuleID)
    }

    public var copyDestinations: CopyDestinations {
        kind == .copy ? CopyDestinationIndex(job: self).destinations : .empty
    }

    public var isManagedBatch: Bool { items.first?.batchPublication != nil }
    public var wasReversed: Bool { items.first?.batchPublication == .reversed }

    public var unfinishedRenameItems: [FileJobItem] {
        guard kind == .rename, !wasReversed, items.first?.batchPublication != .retained else { return [] }
        if isManagedBatch, !isComplete { return items }
        let incompleteGroups = Set(items.lazy.filter { $0.status != .complete }.map(\.group))
        return items.filter { incompleteGroups.contains($0.group) }
    }

    public var renameReservations: Set<String> {
        var captureIDs: Set<String> = []
        for item in unfinishedRenameItems {
            captureIDs.insert(CopyDestinations.captureID(for: item.source))
            captureIDs.insert(CopyDestinations.captureID(for: item.destination))
        }
        return captureIDs
    }
}

public struct FileJobSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let kind: FileJobKind
    public let createdAt: Date
    public let completedCount: Int
    public let failedCount: Int
    public let totalCount: Int
    public let primaryDirectory: URL?
    public let backupDirectory: URL?
    let purpose: FileJobPurpose
    public let copyFinishAction: PhotoCopyFinishAction?
    public let ingestFinishAction: IngestFinishAction?
    public let autoIngestRuleID: UUID?

    public var workflow: JobLogWorkflow { purpose.workflow }
    public var isComplete: Bool { completedCount == totalCount }
    public var isPhotoCopy: Bool { purpose == .photoCopy }
    public var isIngest: Bool { purpose.isIngest }
    public var isManualIngest: Bool { purpose == .ingest }

    /// The journal separately checks that no newer Ingest has been accepted.
    public func canContinueIngest(ending: IngestEnding?) -> Bool {
        isIngest && ending == .stopped && !isComplete && failedCount == 0
    }
}

/// Committed history on its own query-only connection, independent of the transfer executor.
public actor FileTransferHistoryReader {
    nonisolated let queue = DispatchSerialQueue(label: "FrameReview.TransferHistory", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    @TaskLocal static var onJournalWait: (@Sendable () -> Void)?

    let journalURL: URL
    var connection: OperationJournal?

    init(journalURL: URL) { self.journalURL = journalURL }

    public func job(id: UUID) throws -> FileJob? {
        try Task.checkCancellation()
        return try journal().load(id)
    }

    public func jobSummaries() throws -> [FileJobSummary] { try journal().summaries(migrating: false) }

    func journal() throws -> OperationJournal {
        if let connection { return connection }
        let connection = try OperationJournal(url: journalURL, readOnly: true)
        self.connection = connection
        return connection
    }
}

public struct CopyDestinations: Sendable {
    public let waitingCaptureIDs: Set<String>
    /// Review waits for the exact image files in each unfinished group.
    public let waitingImages: Set<URL>
    public let verifiedPrimaryDirectory: URL?
    public let primary: TransferFileProgress
    public let backup: TransferFileProgress
    public var hasVerifiedPrimaryCapture: Bool { verifiedPrimaryDirectory != nil }

    static let empty = Self(waitingCaptureIDs: [], waitingImages: [], verifiedPrimaryDirectory: nil, primary: .empty, backup: .empty)

    /// Mutations use a conservative match across case aliases. Supply a path with a resolved parent directory.
    public static func captureID(for file: URL) -> String {
        PhotoLibrary.captureID(for: file, caseSensitive: false)
    }
}

public struct TransferFileProgress: Sendable {
    public let completed: Int
    public let total: Int

    static let empty = Self(completed: 0, total: 0)
}

/// An absolute progress summary and the changes published since the previous update.
public struct TransferProgressUpdate: Sendable {
    public let jobID: UUID
    public let primary: TransferFileProgress
    public let backup: TransferFileProgress
    public let completedCount: Int
    public let failedCount: Int
    public let totalCount: Int
    public let verifiedPrimaryDirectory: URL?

    /// Primary folders ready for review, in order. Ingest releases each image group independently.
    /// Each folder is reported once per run.
    public let newlyVerifiedPrimaryDirectories: [URL]

    /// Reservations whose last waiting group verified since the previous update.
    public let releasedCaptureIDs: Set<String>
    /// A verified photo may still share a write reservation with another photo.
    public let releasedImages: [URL]
    /// The latest durable status for each item that changed since the previous update.
    public let updatedItems: [FileJobItem]
}

public struct PhotoCopyGroup: Sendable {
    public let files: [URL]
    public let outputStem: String?
    public let metadata: PhotoCopyMetadata?
    public let expectedNoSidecar: URL?
    public let reviewedCapture: PhotoCapture?
    let requestsSavedJPEG: Bool
    public var embedSavedJPEG: Bool { requestsSavedJPEG && expectedNoSidecar == nil }
    var transformsMetadata: Bool { metadata != nil || embedSavedJPEG }

    public init(files: [URL], outputStem: String? = nil, metadata: PhotoCopyMetadata? = nil,
                expectedNoSidecar: URL? = nil, reviewedCapture: PhotoCapture? = nil, embedSavedJPEG: Bool = false) {
        self.files = files
        self.outputStem = outputStem
        self.metadata = metadata
        self.expectedNoSidecar = expectedNoSidecar
        self.reviewedCapture = reviewedCapture
        requestsSavedJPEG = embedSavedJPEG
    }
}

public enum PhotoCopyFinishAction: String, Codable, Sendable {
    case open, reveal
}

public enum PhotoCopyCollisionPolicy: Sendable {
    case fail, skip, unique, review
}

public enum PhotoTransferConflictChoice: Equatable, Sendable {
    case keepBoth, replace, skip
}

public struct PhotoTransferConflict: Identifiable, Sendable {
    public let id: Int
    public let filename: String
    public let replacementBlock: FileOperationError?
}

public struct PhotoTransferPreview: Sendable {
    public let destination: URL
    public let conflicts: [PhotoTransferConflict]

    let job: FileJob
    let destinationIdentity: FileIdentity
    let volumeUUID: String?

    public var keepBothChoices: [Int: PhotoTransferConflictChoice] {
        Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .keepBoth) })
    }
}

public struct PhotoCopyItem: Identifiable, Sendable {
    public let id: UUID
    public let group: Int
    public let source: URL
    public let destination: URL
    public let isAlreadyPresent: Bool
    public let embedsMetadata: Bool
    public let metadataIssue: CopyMetadataIssue?
    /// Resolved metadata applied to this output by the reviewed copy.
    public let metadataWrite: MetadataProjectionRecipe?
}

public struct PhotoCopyNameConflict: Identifiable, Sendable {
    public let group: Int
    public let proposedDestinations: [URL]
    public let reason: FileOperationError

    public var id: Int { group }
}

public struct PhotoCopyPreview: Sendable {
    public var jobID: UUID { job.id }
    public let items: [PhotoCopyItem]
    public var alreadyPresentFileCount: Int { items.count(where: \.isAlreadyPresent) }
    /// Contiguous ranges of file actions that belong to one capture, in plan order.
    public let captureRanges: [Range<Int>]
    public let destination: URL
    public let skippedGroups: [Int]
    /// Nonempty when a review found conflicts that must be resolved before copying.
    public let nameConflicts: [PhotoCopyNameConflict]

    let job: FileJob
    let root: URL
    let rootIdentity: FileIdentity
    let volumeUUID: String?
    let subfolder: String?
    let destinationIdentity: FileIdentity?
    let reviewedCaptures: [PhotoCapture]
    let metadataCaptures: [PhotoCapture]
    let fileTypes: Set<ExportFileType>?
    let metadataGroups: Set<Int>
}

public struct IngestGroup: Sendable {
    public let copy: PhotoCopyGroup
    public let relativeDirectory: [String]
    public let sourceRoot: URL?
    let sourceReceipt: IngestSourceCaptureReceipt?

    public init(
        copy: PhotoCopyGroup, relativeDirectory: [String], sourceRoot: URL?, sourceReceipt: IngestSourceCaptureReceipt?
    ) {
        self.copy = copy
        self.relativeDirectory = relativeDirectory
        self.sourceRoot = sourceRoot
        self.sourceReceipt = sourceReceipt
    }

    public init(
        files: [URL], relativeDirectory: [String] = [], outputStem: String? = nil,
        metadata: PhotoCopyMetadata? = nil, expectedNoSidecar: URL? = nil, sourceRoot: URL? = nil,
        reviewedCapture: PhotoCapture? = nil, sourceReceipt: IngestSourceCaptureReceipt? = nil
    ) {
        self.init(copy: PhotoCopyGroup(files: files, outputStem: outputStem, metadata: metadata,
                                        expectedNoSidecar: expectedNoSidecar, reviewedCapture: reviewedCapture),
                  relativeDirectory: relativeDirectory, sourceRoot: sourceRoot, sourceReceipt: sourceReceipt)
    }
}

public enum IngestFinishAction: String, Codable, Sendable {
    case openFirst, openAtCompletion, openFirstInBackground, openAtCompletionInBackground
}

public struct IngestPreviewItem: Identifiable, Sendable {
    public let id: UUID
    public let group: Int
    public let role: FileJobRole
    public let source: URL
    public let destination: URL
    public let bytes: Int64
    public let embedsMetadata: Bool
    public let metadataIssue: CopyMetadataIssue?
}

public struct IngestPreview: Sendable {
    public var jobID: UUID { job.id }
    public let items: [IngestPreviewItem]
    /// Contiguous ranges of file actions that belong to one capture, in plan order.
    public let captureRanges: [Range<Int>]
    public let primary: URL
    public let backup: URL?
    public let captureCount: Int
    public let skippedCaptureCount: Int

    let job: FileJob
    let targets: [IngestTargetTree]
    let proofs: [IngestCaptureProof]
    let skippedSourceReceipts: [IngestSourceCaptureReceipt]

    /// The actual changes for the first planned capture, using the same writer as the transfer.
    public func firstCaptureMetadata() throws -> XMPPatch? {
        guard let first = captureRanges.first else { return nil }
        for item in job.items[first] where item.role == .primary {
            if let projection = item.copyImageMetadata?.projection { return projection.patch }
            if let metadata = item.copyMetadata { return try metadata.planWithImageProjection().projection.patch }
        }
        return nil
    }
}

public enum FileOperationCheckpoint: Sendable {
    case afterStageSync, beforePublish, afterPublish, afterSourceTrash
}

public enum OperationOutcome: String, Codable, Sendable {
    case verified, failed, uncertain, unattempted

    /// The stored value stays the same so existing job records still open.
    public var label: String { self == .verified ? "done" : rawValue }
}

public struct PhotoTrashResult: Sendable {
    /// The groups the worker actually planned, in move order.
    public let captures: [PhotoCapture]
    public let receipts: [FileLocationReceipt]
    public let failure: String?
    public var movedFileCount: Int { receipts.count }
    public internal(set) var stopped = false
    var uncertain = false

    /// The worker stops at the first interruption. Only the next file could
    /// have reached Finder without a receipt.
    public func outcome(at index: Int) -> OperationOutcome {
        if index < movedFileCount { return .verified }
        guard index == movedFileCount, !stopped, failure != nil else { return .unattempted }
        return uncertain ? .uncertain : .failed
    }
}

public struct FileOperationFailure: Codable, Hashable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case plan, openDestination, readSource, writeCopy, verifyCopy, publishCopy, rename, verifyMove, retireSource
        case writeMetadata, journal
    }

    public let stage: Stage
    public let code: String
    public let systemDomain: String?
    public let systemCode: Int?

    public init(stage: Stage, error: any Error) {
        self.stage = stage
        if let operation = error as? FileOperationError {
            code = operation.diagnosticCode
            if case let .io(_, errno) = operation {
                systemDomain = NSPOSIXErrorDomain
                systemCode = Int(errno)
            } else {
                systemDomain = nil
                systemCode = nil
            }
        } else {
            let underlying = error as NSError
            code = "underlyingError"
            systemDomain = underlying.domain
            systemCode = underlying.code
        }
    }
}

public enum FileOperationError: LocalizedError, Sendable {
    case noFiles
    case invalidRecipe
    case unavailable(URL, String)
    case io(URL, Int32)
    case requiresAPFS(URL)
    case dirtyCaptureOneFolder(URL)
    case captureOneReferencedOriginal(URL)
    case captureOneProtectionUnavailable
    case duplicateDestination(URL)
    case companionDestinationConflict(destination: URL, existing: URL)
    case unplannedSourceCompanion(source: URL, existing: URL)
    case duplicateSource(URL)
    case overlappingDestinations
    case ingestDestinationWithinSource(destination: URL, source: URL)
    case changed(URL)
    case changedRenameSelection(URL)
    case changedCopySelection(URL)
    case unverified(URL)
    case unknownJob(UUID)
    case journal(String)

    var diagnosticCode: String {
        switch self {
        case .noFiles: "noFiles"
        case .invalidRecipe: "invalidRecipe"
        case .unavailable: "unavailable"
        case .io: "fileIO"
        case .requiresAPFS: "requiresAPFS"
        case .dirtyCaptureOneFolder, .captureOneReferencedOriginal, .captureOneProtectionUnavailable: "captureOneProtection"
        case .duplicateDestination, .companionDestinationConflict: "destinationConflict"
        case .unplannedSourceCompanion: "unplannedSourceCompanion"
        case .duplicateSource: "duplicateSource"
        case .overlappingDestinations, .ingestDestinationWithinSource: "overlappingFolders"
        case .changed, .changedRenameSelection, .changedCopySelection: "fileChanged"
        case .unverified: "verificationFailed"
        case .unknownJob: "unknownJob"
        case .journal: "journal"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .noFiles: "Choose at least one file."
        case .invalidRecipe: "The naming prefix, sequence or resulting filename is invalid."
        case let .unavailable(url, why): "\(url.lastPathComponent): \(why)"
        case let .io(url, code): "\(url.lastPathComponent): \(String(cString: strerror(code)))"
        case let .requiresAPFS(url): "Choose a writable APFS folder. \(url.lastPathComponent) cannot publish files safely."
        case let .dirtyCaptureOneFolder(url): "Capture One may depend on the original filenames in \(url.lastPathComponent). Use Copy Photos to create renamed copies."
        case let .captureOneReferencedOriginal(url): "A Capture One catalog may reference “\(url.lastPathComponent)”. Use Copy Photos to create a renamed copy."
        case .captureOneProtectionUnavailable: "\(AppMetadata.displayName) couldn’t read its Capture One catalog protections. Rename the files in Capture One or use Copy Photos to create renamed copies."
        case let .duplicateDestination(url): "A destination named \(url.lastPathComponent) already exists or was planned twice."
        case let .companionDestinationConflict(destination, existing): "\(destination.lastPathComponent) would conflict with \(existing.lastPathComponent). Choose a different name or destination, or move the conflicting file before continuing."
        case let .unplannedSourceCompanion(source, existing): "\(existing.lastPathComponent) is outside the rename plan for \(MediaFileKind.captureStem(source.lastPathComponent as NSString)). Move it to a safe location before continuing."
        case let .duplicateSource(url): "The selection contains \(url.lastPathComponent) more than once."
        case .overlappingDestinations: "Can’t copy to two destinations on the same volume."
        case let .ingestDestinationWithinSource(destination, source):
            "The destination “\(destination.lastPathComponent)” is inside the ingest source “\(source.lastPathComponent)”. Choose a different destination."
        case let .changed(url): "\(url.lastPathComponent) changed since the operation was planned. Review the files and make a new plan."
        case let .changedRenameSelection(url): "\(url.lastPathComponent) changed. Review the current files and reopen Rename."
        case let .changedCopySelection(url): "\(url.lastPathComponent) changed. Review the current files and reopen Copy Photos."
        case let .unverified(url): "The contents of \(url.lastPathComponent) could not be confirmed."
        case let .unknownJob(id): "File operation \(id.uuidString) could not be found."
        case let .journal(why): "The file-operation journal could not be saved or read. \(why)"
        }
    }
}
