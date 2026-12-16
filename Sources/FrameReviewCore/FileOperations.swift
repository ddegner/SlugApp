import CryptoKit
import Darwin
import Dispatch
import Foundation
import SQLite3
import os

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

public enum FileJobRole: String, Codable, Sendable {
    case primary, backup, rename
}

public enum FileJobStatus: String, Codable, Sendable {
    case pending, complete, failed
}

private enum BatchPublication: String, Codable { case applying, reversing, reversed }

public struct FileJobItem: Identifiable, Codable, Sendable {
    public let id: UUID
    public let group: Int
    public let source: URL
    public let destination: URL
    public let role: FileJobRole
    public fileprivate(set) var status: FileJobStatus = .pending
    public fileprivate(set) var error: String?
    public fileprivate(set) var failure: FileOperationFailure?
    public fileprivate(set) var verifiedSHA256: String?
    public fileprivate(set) var stageCleanupIssue: String?

    fileprivate let sourceVersion: FileVersion
    fileprivate var folderIdentity: FileIdentity
    fileprivate var volumeUUID: String?
    fileprivate var stageIdentity: FileIdentity?
    fileprivate var stageToken: UUID?
    fileprivate var stageVerified: Bool?
    fileprivate var unpublishedStageCleaned: Bool?
    fileprivate var copyMetadata: PreparedCopyMetadata?
    fileprivate var copyImageMetadata: PreparedCopyImageMetadata?
    public fileprivate(set) var metadataIssue: CopyMetadataIssue?
    fileprivate var reviewedCopyOutput: ReviewedCopyOutput?
    fileprivate var reviewedReplacement: FileVersion?
    fileprivate var expectedNoSidecar: URL?
    fileprivate var verifiedOutputByteCount: Int64?
    // The first item carries the transaction marker in the existing durable journal.
    fileprivate var batchPublication: BatchPublication?
    fileprivate var batchStageVersion: FileVersion?
    fileprivate var createdCopyFolder: Bool?
    fileprivate var manualPhotoCopy: Bool?
    fileprivate var reviewHistoryReplay: Bool?
    fileprivate var publishedRenameVersion: FileVersion?
    fileprivate var manualIngest: Bool?
    fileprivate var copyFinishAction: PhotoCopyFinishAction?
    fileprivate var ingestFinishAction: IngestFinishAction?
    fileprivate var autoIngestRuleID: UUID?

    fileprivate var stageName: String { ".frame-review-\((stageToken ?? id).uuidString).partial" }
    public var residualStage: URL? {
        guard stageCleanupIssue != nil, unpublishedStageCleaned != true else { return nil }
        return destination.deletingLastPathComponent().appendingPathComponent(stageName)
    }
    public var possibleResidualStage: URL? {
        guard status != .complete, stageIdentity != nil, unpublishedStageCleaned != true else { return nil }
        return destination.deletingLastPathComponent().appendingPathComponent(stageName)
    }
    fileprivate var plannedCopyBytes: Int64 {
        copyMetadata?.plannedByteCount ?? copyImageMetadata?.savedJPEG?.outputByteCount
            ?? copyImageMetadata?.strictProjection?.byteCount ?? sourceVersion.byteCount
    }
    fileprivate var transformsCopy: Bool { copyMetadata != nil || copyImageMetadata != nil }
    fileprivate var streamsSonyProjection: Bool {
        copyMetadata == nil && copyImageMetadata?.savedJPEG == nil && copyImageMetadata?.projection != nil
            && source.pathExtension.caseInsensitiveCompare("arw") == .orderedSame
    }

    fileprivate func matchesPublishedRename(_ version: FileVersion) -> Bool {
        reviewHistoryReplay == true ? version == publishedRenameVersion : version.matchesAfterRename(sourceVersion)
    }

    fileprivate func matchesPublishedCopy(_ version: FileVersion) -> Bool {
        stageVerified != false && verifiedSHA256 != nil && version.identity == stageIdentity
            && version.byteCount == (verifiedOutputByteCount ?? sourceVersion.byteCount) && version.modified == sourceVersion.modified
    }

    fileprivate func checkPhotoCopySourceVersion() throws {
        if let copyMetadata { try copyMetadata.checkSources() }
        else {
            guard try FileVersion.read(source) == sourceVersion else { throw FileOperationError.changed(source) }
            try copyImageMetadata?.metadataSources.check()
        }
        try checkExpectedSidecarAbsence()
    }

    fileprivate func renderTransformedCopy(streamingFrom file: ReadFile? = nil) throws -> RenderedCopyMetadata {
        if let copyMetadata { return RenderedCopyMetadata(bytes: try copyMetadata.render()) }
        if let copyImageMetadata {
            return try copyImageMetadata.render(source: source, expectedVersion: sourceVersion, streamingFrom: file)
        }
        return RenderedCopyMetadata(issue: metadataIssue)
    }

    fileprivate func checkExpectedSidecarAbsence() throws {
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

fileprivate struct ReviewedCopyOutput: Codable, Sendable {
    let version: FileVersion
    let digest: String
}

fileprivate struct CopyMetadataCompanion: Codable, Equatable, Sendable {
    let image: URL
    let version: FileVersion
}

fileprivate struct PreparedCopyMetadata: Codable, Sendable {
    let image: URL
    let imageVersion: FileVersion
    let sidecar: URL
    let sidecarVersion: FileVersion?
    let companion: CopyMetadataCompanion?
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
            throw FileOperationError.changed(sidecar)
        }
        return bytes
    }

    func plannedOutput() throws -> Self? {
        if plannedDigest != nil { return self }
        guard let bytes = try render(includingUnchangedEmptyPacket: false) else {
            guard sidecarVersion == nil else { throw FileOperationError.changed(sidecar) }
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
        let bytes = try XMPStore.renderCopySidecar(patch, sourceSidecar: sidecar, sourceImage: image,
                                                  fixedDateBirthClock: fixedDateBirthClock,
                                                  variableCaptureDayFallback: variableCaptureDayFallback,
                                                  variableCaptureShortDate: variableCaptureShortDate,
                                                  metadataReaderVersion: reader,
                                                  includingUnchangedEmptyPacket: includingUnchangedEmptyPacket)
        try checkSources()
        if let plannedDigest {
            guard let bytes, Self.digest(bytes) == plannedDigest else {
                throw FileOperationError.changed(sidecarVersion == nil ? image : sidecar)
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
            requiresAuthoritativeEmbedding: requiresAuthoritativeEmbedding
        )
        try checkSources()
        guard let bytes = rendered.sidecar else {
            guard sidecarVersion == nil else { throw FileOperationError.changed(sidecar) }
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

fileprivate struct CopyMetadataSources: Codable, Equatable, Sendable {
    let image: URL
    let imageVersion: FileVersion
    let sidecar: URL
    let sidecarVersion: FileVersion?
    var companion: CopyMetadataCompanion? = nil

    func check() throws {
        guard try FileVersion.readIfPresent(image) == imageVersion else { throw FileOperationError.changed(image) }
        guard try FileVersion.readIfPresent(sidecar) == sidecarVersion else { throw FileOperationError.changed(sidecar) }
        if let companion, try FileVersion.readIfPresent(companion.image) != companion.version {
            throw FileOperationError.changed(companion.image)
        }
    }
}

fileprivate struct PreparedCopyImageMetadata: Codable, Sendable {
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
        } else {
            try XMPStore.planSavedJPEGMetadata(from: sources.sidecar, in: image, readerVersion: readerVersion)
        }
        try sources.check()
        return rendered
    }
}

fileprivate struct PreparedStrictCopyProjection: Codable, Sendable {
    let byteCount: Int64
    let digest: String
}

fileprivate struct PreparedSavedJPEGCopy: Codable, Sendable {
    let template: PreparedCopyMetadata?
    let outputByteCount: Int64
    let outputDigest: String
    let readerVersion: ImageMetadataReaderVersion?
}

fileprivate struct RenderedCopyMetadata {
    var bytes: Data?
    var sonyEdit: SonyARWXMPLayout.Edit?
    var issue: CopyMetadataIssue?
}

private func requireMissingCopySidecar(_ sidecar: URL) throws {
    guard try FileVersion.readIfPresent(sidecar) == nil else { throw FileOperationError.changed(sidecar) }
}

/// The actual names and file identities of a completed local move or rename.
public struct ReviewFileHistoryReceipt: Sendable {
    public struct Member: Sendable {
        public let group: Int
        public var original: PhotoFile
        public var moved: PhotoFile
        fileprivate let originalFolder: FolderScanRootIdentity
        fileprivate let movedFolder: FolderScanRootIdentity
        fileprivate let destinationAlreadyExisted: Bool
        fileprivate var openedFile: (version: FileVersion, digest: String)?
    }

    public fileprivate(set) var members: [Member]
    fileprivate let isRename: Bool

    /// A capture already at the destination keeps its own local marks and review position.
    public var relocatedCaptureGroups: Set<Int> {
        let existing = members.lazy.filter { $0.destinationAlreadyExisted && $0.moved.kind.isImage }.map(\.group)
        return Set(members.map(\.group)).subtracting(existing)
    }

    public mutating func rebind(_ expected: PhotoFile, to actual: PhotoFile) {
        guard expected.url == actual.url else { return }
        for index in members.indices {
            if members[index].original == expected { members[index].original = actual }
            if members[index].moved == expected {
                members[index].moved = actual
                members[index].openedFile = nil
            }
        }
    }
}

public struct FileHistoryReplayFailure: LocalizedError, Sendable {
    public enum Outcome: String, Sendable {
        case unchanged = "Unchanged"
        case moved = "Move verified"
        case copied = "Copy verified, source still present"
        case copiedWithSourceAbsent = "Copy verified, source absent"
        case uncertain = "File state could not be verified"
    }

    public struct File: Sendable {
        public let source: URL
        public let destination: URL
        public let outcome: Outcome
    }

    public let reason: String
    public let files: [File]

    public var errorDescription: String? { reason }
}

public struct FileJob: Identifiable, Sendable {
    public let id: UUID
    public let kind: FileJobKind
    public let createdAt: Date
    public fileprivate(set) var items: [FileJobItem]
    fileprivate var recordedManualIngest = false
    var ingestSourceReceipts: [Int: IngestSourceCaptureReceipt] = [:]
    var ingestSourceRoute: IngestSourceRoute?

    public var isComplete: Bool { items.allSatisfy { $0.status == .complete } }
    public var completedCount: Int { items.count { $0.status == .complete } }
    public var failedCount: Int { items.filter { $0.status == .failed }.count }
    fileprivate var isHistoryReplay: Bool { items.first?.reviewHistoryReplay == true }
    public var isPhotoCopy: Bool { items.first?.manualPhotoCopy == true || copyFinishAction != nil }
    public var copyFinishAction: PhotoCopyFinishAction? { items.first?.copyFinishAction }
    public var ingestFinishAction: IngestFinishAction? { items.first?.ingestFinishAction }
    public var autoIngestRuleID: UUID? { items.first?.autoIngestRuleID }

    public var isIngest: Bool {
        kind == .copy && !isPhotoCopy && (isRecordedManualIngest || ingestFinishAction != nil || autoIngestRuleID != nil)
    }

    private var isRecordedManualIngest: Bool {
        recordedManualIngest || items.first?.manualIngest == true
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
                              isPhotoCopy: isPhotoCopy, copyFinishAction: copyFinishAction,
                              ingestFinishAction: ingestFinishAction, autoIngestRuleID: autoIngestRuleID,
                              manualIngest: isRecordedManualIngest)
    }

    public var copyDestinations: CopyDestinations {
        guard kind == .copy else { return .empty }
        var waitingGroups: [FileJobRole: Set<Int>] = [:]
        var total: [FileJobRole: Int] = [:]
        var completed: [FileJobRole: Int] = [:]
        for item in items {
            total[item.role, default: 0] += 1
            if item.status == .complete { completed[item.role, default: 0] += 1 }
            else { waitingGroups[item.role, default: []].insert(item.group) }
        }
        var waitingCaptureIDs: Set<String> = []
        var verifiedPrimaryDirectory: URL?
        for item in items {
            if waitingGroups[item.role]?.contains(item.group) == true {
                waitingCaptureIDs.insert(CopyDestinations.captureID(for: item.destination))
            } else if item.role == .primary, verifiedPrimaryDirectory == nil {
                verifiedPrimaryDirectory = item.destination.deletingLastPathComponent()
            }
        }
        return CopyDestinations(waitingCaptureIDs: waitingCaptureIDs, verifiedPrimaryDirectory: verifiedPrimaryDirectory,
                                primary: TransferFileProgress(completed: completed[.primary, default: 0], total: total[.primary, default: 0]),
                                backup: TransferFileProgress(completed: completed[.backup, default: 0], total: total[.backup, default: 0]))
    }

    public var isManagedBatch: Bool { items.first?.batchPublication != nil }
    public var wasReversed: Bool { items.first?.batchPublication == .reversed }

    public var unfinishedRenameItems: [FileJobItem] {
        guard kind == .rename, !wasReversed else { return [] }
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
    public let isPhotoCopy: Bool
    public let copyFinishAction: PhotoCopyFinishAction?
    public let ingestFinishAction: IngestFinishAction?
    public let autoIngestRuleID: UUID?
    fileprivate let manualIngest: Bool

    public var isComplete: Bool { completedCount == totalCount }
    public var isIngest: Bool {
        kind == .copy && !isPhotoCopy && (manualIngest || ingestFinishAction != nil || autoIngestRuleID != nil)
    }
    public var isManualIngest: Bool { isIngest && autoIngestRuleID == nil }
}

/// Committed history on its own query-only connection, independent of the transfer executor.
public actor FileTransferHistoryReader {
    private nonisolated let queue = DispatchSerialQueue(label: "FrameReview.TransferHistory", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    @TaskLocal static var onJournalWait: (@Sendable () -> Void)?

    private let journalURL: URL
    private var connection: OperationJournal?

    fileprivate init(journalURL: URL) { self.journalURL = journalURL }

    public func job(id: UUID) throws -> FileJob? {
        try Task.checkCancellation()
        return try journal().load(id)
    }

    public func jobSummaries() throws -> [FileJobSummary] { try journal().summaries(migrating: false) }

    private func journal() throws -> OperationJournal {
        if let connection { return connection }
        let connection = try OperationJournal(url: journalURL, readOnly: true)
        self.connection = connection
        return connection
    }
}

public struct CopyDestinations: Sendable {
    public let waitingCaptureIDs: Set<String>
    public let verifiedPrimaryDirectory: URL?
    public let primary: TransferFileProgress
    public let backup: TransferFileProgress
    public var hasVerifiedPrimaryCapture: Bool { verifiedPrimaryDirectory != nil }

    fileprivate static let empty = Self(waitingCaptureIDs: [], verifiedPrimaryDirectory: nil, primary: .empty, backup: .empty)

    /// Mutations use a conservative match across case aliases. Supply a path with a resolved parent directory.
    public static func captureID(for file: URL) -> String {
        PhotoLibrary.captureID(for: file, caseSensitive: false)
    }
}

public struct TransferFileProgress: Sendable {
    public let completed: Int
    public let total: Int

    fileprivate static let empty = Self(completed: 0, total: 0)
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

    /// Primary folders whose first image capture cleared all companion reservations, in readiness order.
    /// Includes already verified folders in the initial update; each folder is reported once per run.
    public let newlyVerifiedPrimaryDirectories: [URL]

    /// The copy job's waiting reservations at the start of this run. Nil on subsequent updates and for renames.
    public let initialWaitingCaptureIDs: Set<String>?
    /// Reservations whose last waiting group verified since the previous update.
    public let releasedCaptureIDs: Set<String>
    /// The latest durable status for each item that changed since the previous update.
    public let updatedItems: [FileJobItem]
}

public struct PhotoCopyGroup: Sendable {
    public let files: [URL]
    public let outputStem: String?
    public let metadata: PhotoCopyMetadata?
    public let expectedNoSidecar: URL?
    public let reviewedCapture: PhotoCapture?
    public let embedSavedJPEG: Bool

    public init(files: [URL], outputStem: String? = nil, metadata: PhotoCopyMetadata? = nil,
                expectedNoSidecar: URL? = nil, reviewedCapture: PhotoCapture? = nil, embedSavedJPEG: Bool = false) {
        self.files = files
        self.outputStem = outputStem
        self.metadata = metadata
        self.expectedNoSidecar = expectedNoSidecar
        self.reviewedCapture = reviewedCapture
        self.embedSavedJPEG = embedSavedJPEG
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

    fileprivate let job: FileJob
    fileprivate let destinationIdentity: FileIdentity
    fileprivate let volumeUUID: String?
    fileprivate let reviewedCaptures: [Int: PhotoCapture]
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
    public let items: [PhotoCopyItem]
    public var alreadyPresentFileCount: Int { items.count(where: \.isAlreadyPresent) }
    /// Contiguous ranges of file actions that belong to one capture, in plan order.
    public let captureRanges: [Range<Int>]
    public let destination: URL
    public let skippedGroups: [Int]
    /// Nonempty when a review found conflicts that must be resolved before copying.
    public let nameConflicts: [PhotoCopyNameConflict]

    fileprivate let job: FileJob
    fileprivate let root: URL
    fileprivate let rootIdentity: FileIdentity
    fileprivate let volumeUUID: String?
    fileprivate let subfolder: String?
    fileprivate let destinationIdentity: FileIdentity?
    fileprivate let absentSidecars: [URL]
    fileprivate let reviewedCaptures: [PhotoCapture]
}

public struct IngestGroup: Sendable {
    public let copy: PhotoCopyGroup
    public let relativeDirectory: [String]
    public let sourceRoot: URL?
    let sourceReceipt: IngestSourceCaptureReceipt?
    let incompleteJobs: Set<UUID>

    public init(
        files: [URL], relativeDirectory: [String] = [], outputStem: String? = nil,
        metadata: PhotoCopyMetadata? = nil, expectedNoSidecar: URL? = nil, sourceRoot: URL? = nil,
        reviewedCapture: PhotoCapture? = nil, sourceReceipt: IngestSourceCaptureReceipt? = nil,
        incompleteJobs: Set<UUID> = []
    ) {
        copy = PhotoCopyGroup(files: files, outputStem: outputStem, metadata: metadata, expectedNoSidecar: expectedNoSidecar,
                              reviewedCapture: reviewedCapture)
        self.relativeDirectory = relativeDirectory
        self.sourceRoot = sourceRoot
        self.sourceReceipt = sourceReceipt
        self.incompleteJobs = incompleteJobs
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
    public let items: [IngestPreviewItem]
    /// Contiguous ranges of file actions that belong to one capture, in plan order.
    public let captureRanges: [Range<Int>]
    public let primary: URL
    public let backup: URL?
    public let captureCount: Int
    public let skippedCaptureCount: Int

    fileprivate let job: FileJob
    fileprivate let targets: [IngestTargetTree]
    fileprivate let absentSidecars: [URL]
    fileprivate let proofs: [IngestCaptureProof]
    fileprivate let skippedSourceReceipts: [IngestSourceCaptureReceipt]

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
    case afterStageSync, beforePublish, afterPublish
}

public struct PhotoTrashResult: Sendable {
    public let movedFileCount: Int
    public let failure: String?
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
    case unfinishedIngestFolder(URL)
    case changed(URL)
    case changedRenameSelection(URL)
    case changedCopySelection(URL)
    case originalSourceRequired(URL)
    case unverified(URL)
    case unknownJob(UUID)
    case journal(String)

    fileprivate var diagnosticCode: String {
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
        case .unfinishedIngestFolder: "unfinishedIngestFolder"
        case .changed, .changedRenameSelection, .changedCopySelection: "fileChanged"
        case .originalSourceRequired: "originalSourceRequired"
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
        case let .companionDestinationConflict(destination, existing): "\(destination.lastPathComponent) would share a capture name with \(existing.lastPathComponent). Choose a different name or destination, or move the conflicting file before continuing."
        case let .unplannedSourceCompanion(source, existing): "\(existing.lastPathComponent) is outside the rename plan for \(source.deletingPathExtension().lastPathComponent). Move it to a safe location before continuing."
        case let .duplicateSource(url): "The selection contains \(url.lastPathComponent) more than once."
        case .overlappingDestinations: "Can’t copy to two destinations on the same volume."
        case let .ingestDestinationWithinSource(destination, source):
            "The destination “\(destination.lastPathComponent)” is inside the ingest source “\(source.lastPathComponent)”. Choose a different destination."
        case let .unfinishedIngestFolder(folder):
            "An earlier ingest left files in “\(folder.lastPathComponent)”. Choose a fresh job folder and start a new ingest from the original card or folder."
        case let .changed(url): "\(url.lastPathComponent) changed since the operation was planned. Review the files and make a new plan."
        case let .changedRenameSelection(url): "\(url.lastPathComponent) changed. Review the current files and reopen Rename."
        case let .changedCopySelection(url): "\(url.lastPathComponent) changed. Review the current files and reopen Copy Photos."
        case let .originalSourceRequired(url): "Reconnect the original source for \(url.lastPathComponent), then resume. The verified copy’s contents have changed."
        case let .unverified(url): "The contents of \(url.lastPathComponent) could not be verified."
        case let .unknownJob(id): "File operation \(id.uuidString) could not be found."
        case let .journal(why): "The file-operation journal could not be saved or read. \(why)"
        }
    }
}

public actor FileOperations {
    public typealias FaultInjection = @Sendable (FileJobItem, FileOperationCheckpoint) throws -> Void

    private nonisolated let queue = DispatchSerialQueue(label: "FrameReview.FileOperations", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let journal: OperationJournal
    public nonisolated let historyReader: FileTransferHistoryReader
    private let fault: FaultInjection
    private let templateClock: @Sendable () -> (Date, TimeZone)
    private var captureOneProtectedPaths: (exact: Set<String>, folded: Set<String>)?

    public init(
        journalURL: URL, captureOneProtectedSources: Set<URL>? = [], fault: @escaping FaultInjection = { _, _ in }
    ) throws {
        try self.init(journalURL: journalURL, templateClock: { (Date(), .current) },
                      captureOneProtectedSources: captureOneProtectedSources, fault: fault)
    }

    init(
        journalURL: URL, templateClock: @escaping @Sendable () -> (Date, TimeZone),
        captureOneProtectedSources: Set<URL>? = [],
        fault: @escaping FaultInjection = { _, _ in }
    ) throws {
        journal = try OperationJournal(url: journalURL)
        historyReader = FileTransferHistoryReader(journalURL: journalURL)
        self.fault = fault
        self.templateClock = templateClock
        captureOneProtectedPaths = captureOneProtectedSources.map(Self.captureOnePaths)
    }

    public func setCaptureOneProtectedSources(_ sources: Set<URL>) {
        captureOneProtectedPaths = Self.captureOnePaths(sources)
    }

    private static func captureOnePaths(_ sources: Set<URL>) -> (exact: Set<String>, folded: Set<String>) {
        let exact = Set(sources.lazy.filter(\.isFileURL).map { source in
            let directory = source.deletingLastPathComponent().resolvingSymlinksInPath()
            let path = directory.appendingPathComponent(source.lastPathComponent, isDirectory: false).path
            return PhotoLibrary.identifierComponent(path, caseSensitive: true)
        })
        return (exact, Set(exact.lazy.map { PhotoLibrary.identifierComponent($0, caseSensitive: false) }))
    }

    private func checkCaptureOneProtectionAvailable() throws {
        guard captureOneProtectedPaths != nil else { throw FileOperationError.captureOneProtectionUnavailable }
    }

    private func checkCaptureOneSource(_ source: URL, in folder: JobDirectory) throws {
        guard let protected = captureOneProtectedPaths else { throw FileOperationError.captureOneProtectionUnavailable }
        let paths = folder.caseSensitive ? protected.exact : protected.folded
        guard !paths.isEmpty else { return }
        let url = folder.url.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        let key = PhotoLibrary.identifierComponent(url.path, caseSensitive: folder.caseSensitive)
        if paths.contains(key) { throw FileOperationError.captureOneReferencedOriginal(source) }
    }

    public func previewCopy(
        groups: [[URL]], primary: URL, backup: URL? = nil, rename: RenameRecipe? = nil
    ) throws -> FileJob {
        let first = try JobDirectory(url: primary, writable: true)
        let second = try backup.map { try JobDirectory(url: $0, writable: true) }
        if let second, first.device == second.device || first.volumeUUID == second.volumeUUID {
            throw FileOperationError.overlappingDestinations
        }
        var destinations: [(FileJobRole, JobDirectory)] = [(.primary, first)]
        if let second { destinations.append((.backup, second)) }
        return try makePlan(groups: groups, kind: .copy, destinationFolders: destinations, recipe: rename)
    }

    public func previewPhotoCopy(
        groups: [PhotoCopyGroup], destination: URL, subfolder: String? = nil, conflicts: PhotoCopyCollisionPolicy
    ) throws -> PhotoCopyPreview {
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(groups.compactMap(\.reviewedCapture)) {
            throw FileOperationError.changedCopySelection(changed.primary.url)
        }
        let templateDate = copyTemplateDate()
        let root = try JobDirectory(url: destination, writable: true)
        let output: JobDirectory?
        let target: URL
        if let subfolder {
            guard Self.validCopyLeaf(subfolder) else { throw FileOperationError.invalidRecipe }
            output = try root.openSubfolderIfPresent(subfolder)
            target = output?.url ?? root.url.appendingPathComponent(subfolder, isDirectory: true)
        } else {
            output = root
            target = root.url
        }
        let (job, skipped, nameConflicts, metadataWrites) = try preparePhotoCopy(
            groups, at: target, in: output, on: root, conflicts: conflicts, templateDate: templateDate
        )
        let included = Set(job.items.map(\.group))
        let absentSidecars = try groups.enumerated().compactMap { index, group -> URL? in
            guard included.contains(index), let sidecar = group.expectedNoSidecar else { return nil }
            try requireMissingCopySidecar(sidecar)
            return sidecar
        }
        return PhotoCopyPreview(
            items: job.items.map {
                PhotoCopyItem(id: $0.id, group: $0.group, source: $0.source, destination: $0.destination,
                              isAlreadyPresent: $0.reviewedCopyOutput != nil,
                              embedsMetadata: $0.copyImageMetadata != nil && $0.metadataIssue == nil,
                              metadataIssue: $0.metadataIssue, metadataWrite: metadataWrites[$0.id])
            },
            captureRanges: captureRanges(in: job.items),
            destination: target, skippedGroups: skipped, nameConflicts: nameConflicts,
            job: job, root: root.url, rootIdentity: root.identity,
            volumeUUID: root.volumeUUID, subfolder: subfolder, destinationIdentity: output?.identity,
            absentSidecars: absentSidecars,
            reviewedCaptures: groups.enumerated().compactMap { included.contains($0.offset) ? $0.element.reviewedCapture : nil }
        )
    }

    /// Binds the reviewed paths to an actual directory at commit. Persist and run the returned job normally.
    public func materializePhotoCopy(_ preview: PhotoCopyPreview) throws -> FileJob {
        if let conflict = preview.nameConflicts.first { throw conflict.reason }
        var job = preview.job
        guard !job.items.isEmpty else { throw FileOperationError.noFiles }
        let root = try JobDirectory(url: preview.root, writable: true)
        guard root.url.path == preview.root.path,
              root.identity == preview.rootIdentity, root.volumeUUID == preview.volumeUUID else {
            throw FileOperationError.changed(preview.root)
        }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(preview.reviewedCaptures) {
            throw FileOperationError.changedCopySelection(changed.primary.url)
        }
        try checkReviewedSourceVersions(job.items)
        try checkAbsentSidecars(preview.absentSidecars)
        try Task.checkCancellation()
        let output: JobDirectory
        if let subfolder = preview.subfolder {
            if let identity = preview.destinationIdentity {
                guard let opened = try root.openSubfolderIfPresent(subfolder), opened.identity == identity else {
                    throw FileOperationError.changed(preview.destination)
                }
                output = opened
            } else {
                output = try root.createSubfolder(subfolder)
                job.items[0].createdCopyFolder = true
            }
        } else {
            output = root
        }
        guard output.url.path == preview.destination.path,
              output.volumeUUID == preview.volumeUUID else { throw FileOperationError.changed(preview.destination) }
        try checkPhotoCopyTargets(&job.items, in: output)
        return job
    }

    private func checkPhotoCopyTargets(_ items: inout [FileJobItem], in output: JobDirectory) throws {
        for index in items.indices {
            let item = items[index]
            let name = item.destination.lastPathComponent
            if let reviewed = item.reviewedCopyOutput?.version ?? item.reviewedReplacement {
                guard try output.version(name) == reviewed else { throw FileOperationError.changed(item.destination) }
            } else if try output.contains(name) {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            items[index].folderIdentity = output.identity
            items[index].volumeUUID = output.volumeUUID
        }
        var captures = DestinationCaptureIndex(items: items)
        try captures.checkPlan(in: output, kind: .copy, items: items)
        try output.checkPathIdentity()
    }

    public func confirmPhotoCopy(
        _ preview: PhotoCopyPreview, after finish: PhotoCopyFinishAction?,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> FileJob {
        // The caller can check in-memory state after waiting for the file actor and before any irreversible work.
        try Task.checkCancellation()
        if let beforeCommit { try await beforeCommit() }
        var job = try materializePhotoCopy(preview)
        job.items[0].manualPhotoCopy = true
        job.items[0].copyFinishAction = finish
        try persist(job)
        return job
    }

    /// Plan one verified move, even when a template splits the selection into
    /// several folders. No file is published until all groups pass preflight.
    public func previewPhotoMove(
        _ destinations: [(folder: URL, captures: [PhotoCapture])], under root: URL,
        expectedRoot: FolderScanRootIdentity
    ) throws -> FileJob {
        try checkCaptureOneProtectionAvailable()
        let root = root.resolvingSymlinksInPath()
        guard FolderScanRootIdentity.identity(at: root) == expectedRoot else { throw FileOperationError.changed(root) }
        let captures = destinations.flatMap(\.captures)
        guard !captures.isEmpty else { throw FileOperationError.noFiles }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(captures) {
            throw FileOperationError.changed(changed.primary.url)
        }
        var sources = Set<URL>()
        var items: [FileJobItem] = []
        var offset = 0
        var plannedFolders = Set<String>()
        for (folder, photos) in destinations {
            try Task.checkCancellation()
            let output = try JobDirectory(url: folder, writable: true)
            guard PhotoLibrary.canonicalPath(for: output.url) == folder.path else { throw FileOperationError.changed(folder) }
            guard plannedFolders.insert("\(output.device):\(output.identity.inode)").inserted else {
                throw FileOperationError.duplicateDestination(folder)
            }
            var reviewed: [URL: PhotoFile] = [:]
            let groups = try photos.map { capture in
                try Task.checkCancellation()
                guard !capture.hasAmbiguousCompanions else { throw FileOperationError.changed(capture.primary.url) }
                return try capture.files.map { file in
                    let source = resolveCopyPath(file.url)
                    guard sources.insert(source).inserted else { throw FileOperationError.duplicateSource(file.url) }
                    reviewed[source] = file
                    return source
                }
            }
            let plan = try makePlan(groups: groups, kind: .copy,
                                    destinationFolders: [(.primary, output)], recipe: nil,
                                    reviewedFiles: reviewed, startingGroup: offset)
            for (parent, members) in Dictionary(grouping: plan.items, by: { $0.source.deletingLastPathComponent() }) {
                let source = try JobDirectory(url: parent, writable: true)
                guard source.url.pathComponents.starts(with: root.pathComponents),
                      FileManager.default.isWritableFile(atPath: source.url.path) else {
                    throw FileOperationError.unavailable(parent, "Choose a writable source folder.")
                }
                try source.checkCaptureOne()
                for member in members {
                    try checkCaptureOneSource(member.source, in: source)
                    guard let file = reviewed[member.source] else { throw FileOperationError.changed(member.source) }
                    try checkTrashSource(file, in: source)
                }
            }
            try output.checkPathIdentity()
            items += plan.items
            offset += photos.count
        }
        items[0].manualPhotoCopy = true
        return FileJob(id: UUID(), kind: .copy, createdAt: Date(), items: items)
    }

    public func previewPhotoTransfer(groups: [PhotoCopyGroup], destination: URL) throws -> PhotoTransferPreview {
        let captures = Dictionary(uniqueKeysWithValues: groups.enumerated().compactMap { index, group in
            group.reviewedCapture.map { (index, $0) }
        })
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(Array(captures.values)) {
            throw FileOperationError.changed(changed.primary.url)
        }
        let output = try JobDirectory(url: destination, writable: true)
        let date = copyTemplateDate()
        var names = try PhotoCopyNameIndex(output: output, destination: output.url, caseSensitive: output.caseSensitive)
        var conflicts: [PhotoTransferConflict] = []
        var seen = Set<URL>()
        var items: [FileJobItem] = []
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            guard group.metadata == nil, !group.embedSavedJPEG, group.expectedNoSidecar == nil else {
                throw FileOperationError.invalidRecipe
            }
            let reviewedInput: CopyCaptureInput?
            do {
                reviewedInput = try prepareCopyCapture(group, seen: &seen, templateDate: date)
            } catch FileOperationError.changedRenameSelection(let url) {
                throw FileOperationError.changed(url)
            }
            guard let input = reviewedInput else { continue }
            let leaves = try Self.copyNames(for: input.members, stem: input.stem(for: group.outputStem, caseSensitive: output.caseSensitive))
            var planned: [FileJobItem] = []
            appendCopyFiles(input, names: leaves, group: index, role: .primary, at: output.url,
                            identity: output.identity, volumeUUID: output.volumeUUID, metadata: nil, items: &planned)
            var replacementBlock = try names.conflict(leaves, allowsMatchingLeaves: true)
            var hasMatch = false
            for offset in planned.indices {
                let item = planned[offset]
                guard let state = try output.state(item.destination.lastPathComponent) else { continue }
                hasMatch = true
                guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                    replacementBlock = .duplicateDestination(item.destination)
                    continue
                }
                let version = try FileVersion(state: state, url: item.destination)
                if version.identity == item.sourceVersion.identity {
                    var source = stat()
                    guard lstat(item.source.path, &source) == 0 else { throw ioError(item.source) }
                    if source.st_dev == output.device { replacementBlock = .duplicateDestination(item.destination) }
                }
                planned[offset].reviewedReplacement = version
            }
            if hasMatch || replacementBlock != nil {
                conflicts.append(PhotoTransferConflict(id: index, filename: input.members.first(where: {
                    PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true
                })?.lastPathComponent ?? leaves[0], replacementBlock: replacementBlock))
            }
            names.reserve(leaves)
            items.append(contentsOf: planned)
        }
        guard !items.isEmpty else { throw FileOperationError.noFiles }
        let job = FileJob(id: UUID(), kind: .copy, createdAt: Date(), items: items)
        return PhotoTransferPreview(destination: output.url, conflicts: conflicts, job: job,
                                destinationIdentity: output.identity, volumeUUID: output.volumeUUID, reviewedCaptures: captures)
    }

    public func confirmPhotoTransfer(_ preview: PhotoTransferPreview, choices: [Int: PhotoTransferConflictChoice]) throws -> FileJob? {
        try Task.checkCancellation()
        let conflicts = Set(preview.conflicts.map(\.id))
        guard Set(choices.keys) == conflicts else { throw FileOperationError.invalidRecipe }
        for conflict in preview.conflicts where choices[conflict.id] == .replace {
            if let block = conflict.replacementBlock { throw block }
        }
        let active = preview.job.items.filter { choices[$0.group] != .skip }
        guard !active.isEmpty else { return nil }
        let output = try JobDirectory(url: preview.destination, writable: true)
        guard output.url.path == preview.destination.path, output.identity == preview.destinationIdentity,
              output.volumeUUID == preview.volumeUUID else { throw FileOperationError.changed(preview.destination) }
        let groups = Dictionary(grouping: active, by: \.group)
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(groups.keys.compactMap { preview.reviewedCaptures[$0] }) {
            throw FileOperationError.changed(changed.primary.url)
        }
        try checkReviewedSourceVersions(active)
        if active.contains(where: { choices[$0.group] == .replace }) { try output.checkCaptureOne() }
        var names = try PhotoCopyNameIndex(output: output, destination: output.url, caseSensitive: output.caseSensitive)
        for item in active where choices[item.group] != .keepBoth {
            names.reserve([item.destination.lastPathComponent])
            if item.reviewedReplacement != nil {
                try checkCaptureOneSource(item.destination, in: output)
            }
        }
        var job = preview.job
        job.items.removeAll(keepingCapacity: true)
        for group in groups.keys.sorted() {
            let items = groups[group, default: []]
            guard choices[group] == .keepBoth else {
                job.items.append(contentsOf: items)
                continue
            }
            let destinations = items.map(\.destination)
            let renamed = try finderCopyNames(for: destinations, checking: names)
            names.reserve(renamed)
            for (item, leaf) in zip(items, renamed) {
                job.items.append(FileJobItem(id: item.id, group: group, source: item.source,
                                             destination: output.url.appendingPathComponent(leaf), role: item.role,
                                             sourceVersion: item.sourceVersion, folderIdentity: output.identity, volumeUUID: output.volumeUUID))
            }
        }
        try checkPhotoCopyTargets(&job.items, in: output)
        job.items[0].manualPhotoCopy = true
        try persist(job)
        return job
    }

    /// Plans one resumable job across all selected sources and both destination volumes.
    public func previewIngest(
        groups: [IngestGroup], primary: URL, backup: URL? = nil, incremental: Bool = false,
        sourceRoots: [URL] = [], sourceHistorySkippedReceipts: [IngestSourceCaptureReceipt] = [], renamesNewConflicts: Bool = false,
        date: Date? = nil,
        onCheckingCaptures: (@Sendable (_ checked: Int, _ total: Int) -> Void)? = nil
    ) throws -> IngestPreview {
        let templateDate = copyTemplateDate(on: date)
        var targets = try Self.ingestTargets(primary: primary, backup: backup)
        let rootURLs = Set(groups.compactMap { $0.sourceRoot ?? $0.copy.files.first?.deletingLastPathComponent() } + sourceRoots)
        let sourceRoots = try Self.ingestSourceRoots(rootURLs)
        for target in targets { try Self.checkIngestSourceOverlap(target.root, sources: sourceRoots) }
        // Reserve planned subfolders before assigning any file names, even if a later capture needs them.
        let reservedFolders: [String: Set<String>]
        if renamesNewConflicts {
            for group in groups {
                try Task.checkCancellation()
                guard group.relativeDirectory.allSatisfy(Self.validCopyLeaf) else { throw FileOperationError.invalidRecipe }
                for index in targets.indices { _ = try targets[index].resolve(group.relativeDirectory) }
            }
            reservedFolders = Self.reservedIngestFolders(in: targets)
        } else {
            reservedFolders = [:]
        }
        var receipts: IngestVerificationIndex?
        let needsUnifiedStems = targets.contains(where: \.caseSensitive)
        var seen = Set<URL>()
        var absentSidecars: [URL] = []
        var items: [FileJobItem] = []
        var proofs: [IngestCaptureProof] = []
        var sourceReceipts: [Int: IngestSourceCaptureReceipt] = [:]
        var nameIndexes: [String: PhotoCopyNameIndex] = [:]
        var checkedFolders = Set<URL>()
        var incompleteFolders: [UUID: Set<URL>] = [:]
        var plannedCaptures = 0
        var nextCheckingUpdate = ContinuousClock.now
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            if let onCheckingCaptures, ContinuousClock.now >= nextCheckingUpdate {
                onCheckingCaptures(index, groups.count)
                nextCheckingUpdate = .now + .milliseconds(250)
            }
            guard let input = try prepareCopyCapture(group.copy, seen: &seen, templateDate: templateDate) else { continue }
            guard group.relativeDirectory.allSatisfy(Self.validCopyLeaf) else { throw FileOperationError.invalidRecipe }
            let stem = input.stem(for: group.copy.outputStem, caseSensitive: needsUnifiedStems)
            let outputs = try targets.indices.map { try targets[$0].resolve(group.relativeDirectory) }
            for id in group.incompleteJobs {
                let folders: Set<URL>
                if let cached = incompleteFolders[id] {
                    folders = cached
                } else {
                    let prior = try journal.load(id)
                    folders = Set((prior?.items ?? []).lazy.filter {
                        FileManager.default.fileExists(atPath: $0.destination.path)
                    }.map { $0.destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL })
                    incompleteFolders[id] = folders
                }
                if let conflict = outputs.first(where: { folders.contains($0.url.resolvingSymlinksInPath().standardizedFileURL) }) {
                    throw FileOperationError.unfinishedIngestFolder(conflict.url)
                }
            }
            let names = if renamesNewConflicts {
                try allocateIngestNames(for: input, stem: stem, outputs: outputs, targets: targets,
                                        reservedFolders: reservedFolders, indexes: &nameIndexes)
            } else {
                try Self.copyNames(for: input.members, stem: stem)
            }
            let metadata = try input.metadata?.plannedOutput()
            var capture: [FileJobItem] = []
            for roleIndex in targets.indices {
                let output = outputs[roleIndex]
                if checkedFolders.insert(output.url).inserted {
                    try Self.checkIngestSourceOverlap(output.url, sources: sourceRoots)
                }
                appendCopyFiles(
                    input, names: names, group: index, role: targets[roleIndex].role, at: output.url,
                    identity: output.identity ?? targets[roleIndex].rootIdentity, volumeUUID: targets[roleIndex].volumeUUID,
                    metadata: metadata, items: &capture
                )
            }
            if let sidecar = group.copy.expectedNoSidecar {
                try requireMissingCopySidecar(sidecar)
                absentSidecars.append(sidecar)
            }
            // A capture can only be skipped when every destination file already exists.
            // A fresh job folder therefore needs no historical transfer records at all.
            if incremental, receipts == nil, let first = capture.first,
               FileManager.default.fileExists(atPath: first.destination.path) {
                receipts = IngestVerificationIndex(jobs: try jobs())
            }
            if let proof = try receipts?.prove(capture) {
                proofs.append(proof)
            } else {
                // A capture with an occupied path and incomplete proof cannot be copied.
                // Stop here before reading the rest of the card to prove later captures.
                if receipts != nil, let occupied = capture.first(where: {
                    FileManager.default.fileExists(atPath: $0.destination.path)
                }) {
                    throw FileOperationError.duplicateDestination(occupied.destination)
                }
                items.append(contentsOf: capture)
                sourceReceipts[index] = group.sourceReceipt
                plannedCaptures += 1
            }
        }
        guard !items.isEmpty || !proofs.isEmpty || !sourceHistorySkippedReceipts.isEmpty else { throw FileOperationError.noFiles }
        try Self.checkIngestDestinations(items.map { ($0.destination, $0.group) }, targets: targets)
        // An all-skipped preview is the final decision. Mixed jobs recheck content at confirmation.
        for receipt in sourceHistorySkippedReceipts { try receipt.revalidate(verifyContents: items.isEmpty) }
        onCheckingCaptures?(groups.count, groups.count)
        var job = FileJob(id: UUID(), kind: .copy, createdAt: Date(), items: items)
        job.ingestSourceReceipts = sourceReceipts
        return IngestPreview(
            items: items.map {
                IngestPreviewItem(id: $0.id, group: $0.group, role: $0.role, source: $0.source,
                                  destination: $0.destination, bytes: $0.plannedCopyBytes,
                                  embedsMetadata: $0.copyImageMetadata != nil, metadataIssue: $0.metadataIssue)
            },
            captureRanges: captureRanges(in: items),
            primary: targets[0].root, backup: targets.dropFirst().first?.root, captureCount: plannedCaptures,
            skippedCaptureCount: sourceHistorySkippedReceipts.count + proofs.count,
            job: job, targets: targets, absentSidecars: absentSidecars, proofs: proofs,
            skippedSourceReceipts: sourceHistorySkippedReceipts
        )
    }

    private func allocateIngestNames(
        for input: CopyCaptureInput, stem: String?, outputs: [IngestTargetTree.Node], targets: [IngestTargetTree],
        reservedFolders: [String: Set<String>], indexes: inout [String: PhotoCopyNameIndex]
    ) throws -> [String] {
        let paths = outputs.map(\.url.path)
        for index in paths.indices where indexes[paths[index]] == nil {
            let output = outputs[index]
            let folder = try targets[index].openIfPlanned(output)
            indexes[paths[index]] = try PhotoCopyNameIndex(output: folder, destination: output.url,
                caseSensitive: targets[index].caseSensitive, reservedLeaves: reservedFolders[paths[index], default: []])
        }
        var names = try Self.copyNames(for: input.members, stem: stem)
        let extensionBytes = input.members.map { $0.pathExtension.utf8.count }.max() ?? 0
        var suffix = 2
        while try paths.contains(where: { try indexes[$0]?.conflict(names) != nil }) {
            try Task.checkCancellation()
            names = try numberedCopyNames(for: input.members, stem: stem ?? input.imageStem,
                                          extensionBytes: extensionBytes, number: suffix)
            guard suffix < Int.max else { throw FileOperationError.invalidRecipe }
            suffix += 1
        }
        for path in paths { indexes[path]?.reserve(names) }
        return names
    }

    public func previewIngestSample(
        _ group: IngestGroup, primary: URL, backup: URL?, renamesNewConflicts: Bool, date: Date
    ) throws -> (sourceName: String, relativeName: String, patch: XMPPatch?)? {
        let preview = try previewIngest(groups: [group], primary: primary, backup: backup,
                                        renamesNewConflicts: renamesNewConflicts, date: date)
        guard let item = preview.items.first(where: {
            $0.role == .primary && PhotoFile.Kind.from(extension: $0.destination.pathExtension)?.isImage == true
        }) else { return nil }
        let path = item.destination.pathComponents.dropFirst(preview.primary.pathComponents.count).joined(separator: "/")
        return (item.source.lastPathComponent, path, try preview.firstCaptureMetadata())
    }

    private func captureRanges(in items: [FileJobItem]) -> [Range<Int>] {
        guard !items.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var start = 0
        for index in items.indices.dropFirst() where items[index].group != items[start].group {
            ranges.append(start..<index)
            start = index
        }
        ranges.append(start..<items.endIndex)
        return ranges
    }

    public func confirmIngest(
        _ preview: IngestPreview, after finish: IngestFinishAction? = nil, autoIngestRuleID: UUID? = nil
    ) throws -> FileJob {
        var job = preview.job
        for proof in preview.proofs { try proof.revalidate() }
        for receipt in preview.skippedSourceReceipts { try receipt.revalidate(verifyContents: true) }
        try checkAbsentSidecars(preview.absentSidecars)
        guard !job.items.isEmpty else { throw FileOperationError.noFiles }
        for receipt in job.ingestSourceReceipts.values { try receipt.revalidate() }
        try checkReviewedSourceVersions(job.items)
        // Validate both trees first so a stale source or destination cannot create any folders.
        for target in preview.targets { try target.revalidate() }
        try Self.checkIngestDestinations(job.items.map { ($0.destination, $0.group) }, targets: preview.targets)
        var created: [CreatedIngestFolder] = []
        do {
            var folders: [String: FileIdentity] = [:]
            for target in preview.targets {
                try target.materialize(in: &folders, created: &created)
            }
            for index in job.items.indices {
                let parent = job.items[index].destination.deletingLastPathComponent()
                guard let identity = folders[parent.path] else { throw FileOperationError.changed(parent) }
                job.items[index].folderIdentity = identity
            }
            job.items[0].manualIngest = autoIngestRuleID == nil ? true : nil
            job.items[0].ingestFinishAction = finish
            job.items[0].autoIngestRuleID = autoIngestRuleID
            job.ingestSourceRoute = IngestSourceRoute(primary: preview.primary, backup: preview.backup)
            try persist(job)
            return job
        } catch {
            for folder in created.reversed() { folder.removeIfEmpty() }
            throw error
        }
    }

    private func checkAbsentSidecars(_ sidecars: [URL]) throws {
        for sidecar in sidecars {
            try Task.checkCancellation()
            try requireMissingCopySidecar(sidecar)
        }
    }

    private func checkReviewedSourceVersions(_ items: [FileJobItem]) throws {
        for item in items {
            try Task.checkCancellation()
            try item.checkPhotoCopySourceVersion()
        }
    }

    private static func ingestTargets(primary: URL, backup: URL?) throws -> [IngestTargetTree] {
        let first = try JobDirectory(url: primary, writable: true)
        var targets = [IngestTargetTree(role: .primary, root: first)]
        if let backup {
            let second = try JobDirectory(url: backup, writable: true)
            guard first.device != second.device, first.volumeUUID != second.volumeUUID else {
                throw FileOperationError.overlappingDestinations
            }
            targets.append(IngestTargetTree(role: .backup, root: second))
        }
        return targets
    }

    private static func ingestSourceRoots(_ roots: Set<URL>) throws -> [(url: URL, path: String)] {
        try roots.map { source in
            guard source.isFileURL else { throw FileOperationError.unavailable(source, "Choose a local folder.") }
            let resolved = source.resolvingSymlinksInPath()
            return (resolved, PhotoLibrary.identifierComponent(resolved.path, caseSensitive: false))
        }
    }

    private static func checkIngestSourceOverlap(_ output: URL, sources: [(url: URL, path: String)]) throws {
        let path = PhotoLibrary.identifierComponent(output.path, caseSensitive: false)
        if let source = sources.first(where: { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) {
            throw FileOperationError.ingestDestinationWithinSource(destination: output, source: source.url)
        }
    }

    /// Checks names and reports the first estimated space shortfall without opening source image contents.
    /// Incremental conflicts with files on disk are decided during verified planning.
    public static func inspectIngestDestinations(
        groups: [IngestGroup], sources: [URL], primary: URL, backup: URL?, incremental: Bool, incomingBytes: Int64?,
        renamesNewConflicts: Bool = false
    ) throws -> (role: FileJobRole, missingBytes: Int64)? {
        var targets = try ingestTargets(primary: primary, backup: backup)
        let sourceRoots = try ingestSourceRoots(Set(sources))
        for target in targets { try checkIngestSourceOverlap(target.root, sources: sourceRoots) }
        let unified = targets.contains(where: \.caseSensitive)
        var names: [(destination: URL, group: Int)] = []
        var checkedFolders = Set<URL>()
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            guard group.relativeDirectory.allSatisfy(validCopyLeaf) else { throw FileOperationError.invalidRecipe }
            let members = group.copy.files
            guard let image = members.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else { continue }
            let stem = CopyCaptureInput.stem(for: group.copy.outputStem, members: members,
                                             imageStem: image.deletingPathExtension().lastPathComponent, caseSensitive: unified)
            let leaves = try copyNames(for: members, stem: stem)
            for target in targets.indices {
                let output = try targets[target].resolve(group.relativeDirectory)
                if checkedFolders.insert(output.url).inserted { try checkIngestSourceOverlap(output.url, sources: sourceRoots) }
                names += leaves.map { (output.url.appendingPathComponent($0), index) }
            }
        }
        if !renamesNewConflicts { try checkIngestDestinations(names, targets: targets, checkExisting: !incremental) }
        guard !incremental, let incomingBytes, incomingBytes > 0 else { return nil }
        for target in targets {
            guard let values = try? target.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                         .volumeAvailableCapacityKey]),
                  let capacity = values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init),
                  capacity >= 0, capacity < incomingBytes else { continue }
            return (target.role, incomingBytes - capacity)
        }
        return nil
    }

    private static func checkIngestDestinations(
        _ items: [(destination: URL, group: Int)], targets: [IngestTargetTree], checkExisting: Bool = true
    ) throws {
        let byFolder = Dictionary(grouping: items.indices) { items[$0].destination.deletingLastPathComponent().path }
        let reservedFolders = reservedIngestFolders(in: targets)
        for tree in targets {
            for node in tree.nodes {
                try Task.checkCancellation()
                guard let indexes = byFolder[node.url.path] else { continue }
                let folder = try checkExisting ? tree.openIfPlanned(node) : nil
                var names = try PhotoCopyNameIndex(output: folder, destination: node.url, caseSensitive: tree.caseSensitive,
                                                   reservedLeaves: reservedFolders[node.url.path, default: []])
                // The per-folder indexes preserve capture order because preview appends one group at a time.
                var start = 0
                while start < indexes.count {
                    let capture = items[indexes[start]].group
                    var end = start + 1
                    while end < indexes.count, items[indexes[end]].group == capture { end += 1 }
                    let leaves = indexes[start..<end].map { items[$0].destination.lastPathComponent }
                    if let conflict = try names.conflict(leaves) { throw conflict }
                    names.reserve(leaves)
                    start = end
                }
            }
        }
    }

    private static func reservedIngestFolders(in targets: [IngestTargetTree]) -> [String: Set<String>] {
        var reservedFolders: [String: Set<String>] = [:]
        for tree in targets {
            for node in tree.nodes.dropFirst() {
                let parent = node.url.deletingLastPathComponent().path
                let name = PhotoLibrary.identifierComponent(node.url.lastPathComponent, caseSensitive: false)
                    .precomposedStringWithCanonicalMapping
                reservedFolders[parent, default: []].insert(name)
            }
        }
        return reservedFolders
    }

    public func previewRename(groups: [[URL]], recipe: RenameRecipe) throws -> FileJob {
        try makePlan(groups: groups, kind: .rename, destinationFolders: [], recipe: recipe)
    }

    public func previewRename(captures: [PhotoCapture], recipe: RenameRecipe) throws -> FileJob {
        var reviewedFiles: [URL: PhotoFile] = [:]
        let groups = try captures.map { capture -> [URL] in
            try Task.checkCancellation()
            guard !capture.hasAmbiguousCompanions else { throw FileOperationError.changedRenameSelection(capture.primary.url) }
            for file in capture.files {
                guard reviewedFiles.updateValue(file, forKey: file.url) == nil else {
                    throw FileOperationError.duplicateSource(file.url)
                }
            }
            var urls = capture.files.map(\.url)
            let sidecar = capture.sidecar
            if !urls.contains(sidecar), FileManager.default.fileExists(atPath: sidecar.path) {
                urls.append(sidecar)
            }
            return urls
        }
        return try makePlan(groups: groups, kind: .rename, destinationFolders: [], recipe: recipe,
                            reviewedFiles: reviewedFiles, originalStems: captures.map(\.storageStem))
    }

    public func confirmRename(_ plan: FileJob) throws {
        guard plan.kind == .rename, !plan.items.isEmpty else { throw FileOperationError.invalidRecipe }
        try Task.checkCancellation()
        try checkCaptureOneProtectionAvailable()
        let directories = Dictionary(grouping: plan.items) { $0.source.deletingLastPathComponent() }
        var captures = DestinationCaptureIndex(items: plan.items)
        for items in directories.values {
            try Task.checkCancellation()
            guard let first = items.first else { continue }
            let folder = try validatedDirectory(for: first)
            try folder.checkCaptureOne()
            for item in items {
                try Task.checkCancellation()
                guard item.status == .pending else { throw FileOperationError.invalidRecipe }
                guard try folder.version(item.source.lastPathComponent) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                if item.source.path != item.destination.path {
                    try checkCaptureOneSource(item.source, in: folder)
                    if try folder.contains(item.destination.lastPathComponent, distinctFrom: item.source.lastPathComponent) {
                        throw FileOperationError.duplicateDestination(item.destination)
                    }
                }
            }
            try captures.checkPlan(in: folder, kind: .rename, items: plan.items)
            try folder.checkPathIdentity()
        }
        try Task.checkCancellation()
        try persist(plan)
    }

    public func persist(_ plan: FileJob) throws {
        try journal.insert(plan)
    }

    public func planCopy(
        groups: [[URL]], primary: URL, backup: URL? = nil, rename: RenameRecipe? = nil
    ) throws -> FileJob {
        let job = try previewCopy(groups: groups, primary: primary, backup: backup, rename: rename)
        try persist(job)
        return job
    }

    public func renameReviewFolder(_ source: URL, to destination: URL, identity: FolderScanRootIdentity) throws {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: true)
        let oldLeaf = source.lastPathComponent
        let newLeaf = destination.lastPathComponent
        guard destination.deletingLastPathComponent() == source.deletingLastPathComponent(),
              !newLeaf.isEmpty, !newLeaf.hasPrefix("."), !newLeaf.contains(":"), newLeaf.utf8.count <= Int(NAME_MAX) else {
            throw FileOperationError.invalidRecipe
        }
        let (sourceFolder, state) = try checkedReviewFolder(source, in: parent, identity: identity)
        try checkUnfinishedJobs(affecting: sourceFolder,
                                message: "Finish the interrupted transfer in Log before renaming this folder.")
        try checkCaptureOneReferences(in: sourceFolder)
        try parent.move(oldLeaf, to: newLeaf, expectedSource: FileIdentity(state))
        guard FolderScanRootIdentity.identity(at: destination) == identity else {
            throw FileOperationError.changed(destination)
        }
    }

    private func checkedReviewFolder(_ source: URL, in parent: JobDirectory,
                                     identity: FolderScanRootIdentity) throws -> (URL, stat) {
        let leaf = source.lastPathComponent
        guard source.path != "/", source.path != "/Volumes", !leaf.isEmpty, leaf != ".", leaf != ".." else {
            throw FileOperationError.unavailable(source, "Choose a folder inside a writable volume.")
        }
        let folder = parent.url.appendingPathComponent(leaf, isDirectory: true)
        guard let state = try parent.state(leaf), state.st_mode & S_IFMT == S_IFDIR,
              FolderScanRootIdentity.identity(at: folder) == identity else {
            throw FileOperationError.changed(source)
        }
        let values = try folder.resourceValues(forKeys: [.isVolumeKey, .isPackageKey])
        guard state.st_dev == parent.device, values.isVolume != true, values.isPackage != true else {
            throw FileOperationError.unavailable(source, "Choose a folder inside a writable volume.")
        }
        return (folder, state)
    }

    private func checkCaptureOneReferences(in folder: URL) throws {
        try checkCaptureOneProtectionAvailable()
        let sourcePath = PhotoLibrary.identifierComponent(folder.path, caseSensitive: false)
        if let reference = captureOneProtectedPaths?.folded.first(where: { $0.hasPrefix(sourcePath + "/") }) {
            throw FileOperationError.captureOneReferencedOriginal(URL(fileURLWithPath: reference))
        }
    }

    private func checkUnfinishedJobs(affecting folder: URL, message: String) throws {
        for job in try journal.unfinished(kind: nil) {
            if job.items.contains(where: {
                PhotoLibrary.fileURL($0.source, isWithin: folder)
                    || PhotoLibrary.fileURL($0.destination, isWithin: folder)
            }) {
                throw FileOperationError.unavailable(folder, message)
            }
        }
    }

    /// A folder move uses an exclusive rename within a writable volume.
    public nonisolated static func previewReviewFolderMove(_ source: URL, into folder: URL) throws -> ReviewFolderTransfer {
        try previewReviewFolderTransfer(source, into: folder, action: .move)
    }

    public nonisolated static func previewReviewFolderTransfer(
        _ source: URL, into folder: URL, action: FileTransferAction
    ) throws -> ReviewFolderTransfer {
        try checkedReviewFolderTransfer(source, into: folder, action: action).plan
    }

    private nonisolated static func checkedReviewFolderTransfer(
        _ source: URL, into folder: URL, action: FileTransferAction
    ) throws -> (plan: ReviewFolderTransfer, parent: JobDirectory?, output: JobDirectory, state: stat) {
        guard source.isFileURL, folder.isFileURL else { throw FileOperationError.invalidRecipe }
        let moving = action == .move
        let sourceParent = source.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let parent = moving ? try JobDirectory(url: sourceParent, writable: true) : nil
        let output = try JobDirectory(url: folder, writable: true)
        let leaf = source.lastPathComponent
        let source = sourceParent.appendingPathComponent(leaf, isDirectory: true)
        let destination = output.url.appendingPathComponent(leaf, isDirectory: true)
        let values = try source.resourceValues(forKeys: [.isPackageKey, .isSymbolicLinkKey])
        let outputValues = try output.url.resourceValues(forKeys: [.isPackageKey])
        var state = stat()
        guard !leaf.isEmpty, leaf != "/", leaf != ".", leaf != "..",
              values.isPackage != true, values.isSymbolicLink != true, outputValues.isPackage != true,
              lstat(source.path, &state) == 0, state.st_mode & S_IFMT == S_IFDIR,
              !output.url.pathComponents.starts(with: source.pathComponents),
              access(output.url.path, W_OK | X_OK) == 0,
              let sourceIdentity = FolderScanRootIdentity.identity(at: source),
              let parentIdentity = FolderScanRootIdentity.identity(at: sourceParent),
              let outputIdentity = FolderScanRootIdentity.identity(at: output.url), parentIdentity != outputIdentity else {
            throw FileOperationError.invalidRecipe
        }
        guard try output.state(leaf) == nil else { throw FileOperationError.duplicateDestination(destination) }
        if let parent {
            guard state.st_dev == parent.device, parent.device == output.device, access(parent.url.path, W_OK | X_OK) == 0 else {
                throw FileOperationError.invalidRecipe
            }
            try parent.checkCaptureOne()
            try output.checkCaptureOne()
            try JobDirectory(url: source, writable: true).checkCaptureOne()
        }
        return (ReviewFolderTransfer(source: source, destination: destination, action: action, sourceIdentity: sourceIdentity,
                                     sourceParentIdentity: parentIdentity, destinationParentIdentity: outputIdentity),
                parent, output, state)
    }

    public func moveReviewFolder(_ plan: ReviewFolderTransfer) throws {
        let checked = try Self.checkedReviewFolderTransfer(plan.source, into: plan.destination.deletingLastPathComponent(), action: .move)
        guard checked.plan == plan, let parent = checked.parent else { throw FileOperationError.changed(plan.source) }
        // An unopened folder can still contain sources or outputs reserved by an interrupted job.
        try checkUnfinishedJobs(affecting: plan.source,
                                message: "Finish the interrupted transfer in Log before moving this folder.")
        try checkCaptureOneReferences(in: plan.source)
        try parent.checkCaptureOne()
        try checked.output.checkCaptureOne()
        try Task.checkCancellation()
        try parent.checkPathIdentity()
        try checked.output.checkPathIdentity()
        guard let current = try parent.state(plan.source.lastPathComponent),
              FileIdentity(current) == FileIdentity(checked.state) else { throw FileOperationError.changed(plan.source) }
        guard renameatx_np(parent.descriptor, plan.source.lastPathComponent,
                           checked.output.descriptor, plan.destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw FileOperationError.duplicateDestination(plan.destination) }
            throw ioError(plan.destination, code)
        }
        guard FolderScanRootIdentity.identity(at: plan.destination) == plan.sourceIdentity else {
            throw FileOperationError.changed(plan.destination)
        }
    }

    public func copyReviewFolder(_ plan: ReviewFolderTransfer) throws {
        let outputURL = plan.destination.deletingLastPathComponent()
        let checked = try Self.checkedReviewFolderTransfer(plan.source, into: outputURL, action: .copy)
        guard checked.plan == plan else { throw FileOperationError.changed(plan.source) }
        try copyReviewFolder(plan, into: checked.output)
    }

    public func duplicateReviewFolder(_ source: URL, identity: FolderScanRootIdentity) throws -> URL {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: true)
        let (folder, _) = try checkedReviewFolder(source, in: parent, identity: identity)
        guard let parentIdentity = FolderScanRootIdentity.identity(at: parent.url) else {
            throw FileOperationError.changed(parent.url)
        }
        var number = 1
        while true {
            try Task.checkCancellation()
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let prefix = copyStemPrefix(folder.lastPathComponent, extensionBytes: 0, suffixBytes: suffix.utf8.count)
            let leaf = prefix + suffix
            if try parent.state(leaf) == nil {
                let destination = parent.url.appendingPathComponent(leaf, isDirectory: true)
                let plan = ReviewFolderTransfer(source: folder, destination: destination, action: .copy,
                    sourceIdentity: identity, sourceParentIdentity: parentIdentity, destinationParentIdentity: parentIdentity)
                try copyReviewFolder(plan, into: parent)
                return destination
            }
            number += 1
        }
    }

    public func trashReviewFolder(_ source: URL, identity: FolderScanRootIdentity) throws {
        let parent = try JobDirectory(url: source.deletingLastPathComponent(), writable: false)
        let (folder, state) = try checkedReviewFolder(source, in: parent, identity: identity)
        try checkUnfinishedJobs(affecting: folder,
                                message: "Finish the interrupted transfer in Log before moving this folder to the Trash.")
        try checkCaptureOneReferences(in: folder)
        try parent.checkWritableMount()
        try parent.checkCaptureOne()
        try JobDirectory(url: folder, writable: false).checkCaptureOne()
        try Task.checkCancellation()
        try parent.checkPathIdentity()
        guard let current = try parent.state(folder.lastPathComponent), FileIdentity(current) == FileIdentity(state) else {
            throw FileOperationError.changed(source)
        }
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
    }

    private func copyReviewFolder(_ plan: ReviewFolderTransfer, into output: JobDirectory) throws {
        try Task.checkCancellation()
        let temporaryName = ".frame-review-folder-copy-\(UUID().uuidString)"
        let staging = try output.createSubfolder(temporaryName)
        let leaf = plan.destination.lastPathComponent
        let staged = staging.url.appendingPathComponent(leaf, isDirectory: true)
        defer {
            if (try? staging.checkPathIdentity()) != nil { try? FileManager.default.removeItem(at: staged) }
            output.removeEmptySubfolder(temporaryName, identity: staging.identity)
        }
        try FileManager.default.copyItem(at: plan.source, to: staged)
        try Task.checkCancellation()
        guard plan.isCurrent, let copied = try staging.state(leaf), copied.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FileOperationError.changed(plan.destination)
        }
        try staging.move(leaf, to: leaf, expectedSource: FileIdentity(copied), in: output)
        try output.sync()
    }

    /// Capture the original file identities before a rename changes their revisions.
    public func fileHistorySources(for plan: FileJob) throws -> [URL: PhotoFile] {
        var result: [URL: PhotoFile] = [:]
        for item in plan.items where item.source != item.destination {
            try Task.checkCancellation()
            guard let kind = PhotoFile.Kind.from(extension: item.source.pathExtension),
                  let file = PhotoFile(url: item.source, kind: kind),
                  try FileVersion.read(item.source, matching: file) == item.sourceVersion else {
                throw FileOperationError.changed(item.source)
            }
            result[item.source] = file
        }
        return result
    }

    public func fileHistoryReceipt(for completed: FileJob, groups: Set<Int>? = nil,
                                   renameSources: [URL: PhotoFile] = [:],
                                   opening: Set<URL> = []) throws -> ReviewFileHistoryReceipt {
        guard completed.isComplete else { throw FileOperationError.invalidRecipe }
        let isRename = completed.kind == .rename
        let items = completed.items.filter { (groups?.contains($0.group) ?? true) && $0.source != $0.destination }
        let members = try items.map { item -> ReviewFileHistoryReceipt.Member in
            guard let kind = PhotoFile.Kind.from(extension: item.source.pathExtension),
                  let moved = PhotoFile(url: item.destination, kind: kind),
                  let originalFolder = FolderScanRootIdentity.identity(at: item.source.deletingLastPathComponent()),
                  let movedFolder = FolderScanRootIdentity.identity(at: item.destination.deletingLastPathComponent()) else {
                throw FileOperationError.changed(item.destination)
            }
            let original: PhotoFile
            if isRename {
                guard let source = renameSources[item.source],
                      try FileVersion.read(item.destination, matching: moved).matchesAfterRename(item.sourceVersion),
                      try validatedDirectory(for: item).version(item.source.lastPathComponent, distinctFrom: item.destination.lastPathComponent) == nil else {
                    throw FileOperationError.changed(item.destination)
                }
                original = source
            } else {
                guard try item.completedCopyProof() != nil, moved.isCurrent() else {
                    throw FileOperationError.changed(item.destination)
                }
                guard let file = PhotoFile(url: item.source, kind: kind),
                      try FileVersion.read(item.source, matching: file) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                original = file
            }
            var member = ReviewFileHistoryReceipt.Member(group: item.group, original: original, moved: moved,
                originalFolder: originalFolder, movedFolder: movedFolder,
                destinationAlreadyExisted: item.reviewedCopyOutput != nil)
            if opening.contains(item.destination), let digest = item.verifiedSHA256 {
                member.openedFile = (try FileVersion.read(item.destination, matching: moved), digest)
            }
            return member
        }
        return ReviewFileHistoryReceipt(members: members, isRename: isRename)
    }

    /// Run one reversal using a fresh, journaled plan. Failed reversals are terminal.
    public func replayFileHistory(
        _ receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection, jobID: UUID,
        progress: @escaping @Sendable (TransferProgressUpdate) -> Void,
        didRetire: (@Sendable (FileJobItem) -> Void)? = nil
    ) throws -> (job: FileJob, receipt: ReviewFileHistoryReceipt) {
        let plan: FileJob
        do {
            plan = try planFileHistoryReplay(receipt, direction: direction, jobID: jobID)
        } catch {
            throw FileHistoryReplayFailure(reason: "0 files changed. \(error.localizedDescription)", files: [])
        }
        var latest = plan
        do {
            latest = try run(jobID: plan.id, callback: .updates(progress),
                             stopOnCopyFailure: true, historyReplay: true).job
            guard latest.isComplete else {
                let item = latest.items.first { $0.status == .failed }
                throw FileOperationError.unavailable(item?.source ?? plan.items[0].source,
                    item?.error ?? "The file reversal did not finish.")
            }
            return (latest, try finishFileHistoryReplay(latest, receipt: receipt, direction: direction, didRetire: didRetire))
        } catch {
            let recorded = (try? journal.load(jobID)) ?? latest
            let files = zip(recorded.items, receipt.members).map { item, member in
                FileHistoryReplayFailure.File(source: item.source, destination: item.destination,
                    outcome: observedReversalOutcome(item, member: member, direction: direction, kind: recorded.kind))
            }
            let reason = error is CancellationError ? "The file reversal was interrupted." : error.localizedDescription
            throw FileHistoryReplayFailure(reason: reason, files: files)
        }
    }

    private func planFileHistoryReplay(
        _ receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection, jobID: UUID
    ) throws -> FileJob {
        guard !receipt.members.isEmpty else { throw FileOperationError.noFiles }
        let kind: FileJobKind = receipt.isRename ? .rename : .copy
        try checkCaptureOneProtectionAvailable()
        var destinations: [URL: JobDirectory] = [:]
        var sources: [URL: JobDirectory] = [:]
        var items: [FileJobItem] = []
        items.reserveCapacity(receipt.members.count)
        for member in receipt.members {
            let source = direction == .undo ? member.moved : member.original
            let destination = direction == .undo ? member.original : member.moved
            let sourceParent = source.url.deletingLastPathComponent()
            let destinationParent = destination.url.deletingLastPathComponent()
            guard FolderScanRootIdentity.identity(at: sourceParent) == (direction == .undo ? member.movedFolder : member.originalFolder),
                  FolderScanRootIdentity.identity(at: destinationParent) == (direction == .undo ? member.originalFolder : member.movedFolder) else {
                throw FileOperationError.changed(source.url)
            }
            let input = try sources[sourceParent] ?? JobDirectory(url: sourceParent, writable: true)
            let output = try destinations[destinationParent] ?? JobDirectory(url: destinationParent, writable: true)
            sources[sourceParent] = input
            destinations[destinationParent] = output
            try input.checkCaptureOne()
            try output.checkCaptureOne()
            try checkCaptureOneSource(source.url, in: input)
            let version: FileVersion
            if direction == .undo, let opened = member.openedFile, !source.isCurrent() {
                // Launch Services updates last-used attributes, changing ctime.
                // Only accept the same physical file with unchanged time, size and bytes.
                let file = try ReadFile(folder: input, name: source.url.lastPathComponent)
                guard file.version.matchesAfterRename(opened.version),
                      try file.consume(overlapHashing: true) == opened.digest,
                      try FileVersion.read(source.url) == file.version else {
                    throw FileOperationError.changed(source.url)
                }
                version = file.version
            } else {
                version = try FileVersion.read(source.url, matching: source)
            }
            var item = FileJobItem(id: UUID(), group: member.group, source: source.url, destination: destination.url,
                                   role: receipt.isRename ? .rename : .primary, sourceVersion: version,
                                   folderIdentity: output.identity, volumeUUID: output.volumeUUID,
                                   manualPhotoCopy: !receipt.isRename, reviewHistoryReplay: true)
            if direction == .redo, member.destinationAlreadyExisted {
                let expected = try FileVersion.read(destination.url, matching: destination)
                var candidates = [item]
                var sourceProofs: [Int: IngestSourceProof] = [:]
                if let conflict = try matchExistingCopyOutputs(&candidates, in: output, sourceProofs: &sourceProofs) {
                    throw conflict
                }
                guard candidates[0].reviewedCopyOutput?.version == expected else {
                    throw FileOperationError.changed(destination.url)
                }
                item = candidates[0]
            } else if try output.contains(destination.url.lastPathComponent, distinctFrom: receipt.isRename ? source.url.lastPathComponent : nil) {
                throw FileOperationError.duplicateDestination(destination.url)
            }
            items.append(item)
        }
        let plan = FileJob(id: jobID, kind: kind, createdAt: Date(), items: items)
        if receipt.isRename {
            try confirmRename(plan)
        } else {
            var index = DestinationCaptureIndex(items: items)
            for folder in destinations.values {
                try index.checkPlan(in: folder, kind: .copy, items: items)
                try folder.checkPathIdentity()
            }
            try persist(plan)
        }
        return plan
    }

    private func reversalFoldersMatch(
        _ item: FileJobItem, member: ReviewFileHistoryReceipt.Member, direction: ReviewHistoryDirection
    ) -> Bool {
        FolderScanRootIdentity.identity(at: item.source.deletingLastPathComponent()) ==
            (direction == .undo ? member.movedFolder : member.originalFolder)
        && FolderScanRootIdentity.identity(at: item.destination.deletingLastPathComponent()) ==
            (direction == .undo ? member.originalFolder : member.movedFolder)
    }

    private func observedReversalOutcome(
        _ item: FileJobItem, member: ReviewFileHistoryReceipt.Member, direction: ReviewHistoryDirection, kind: FileJobKind
    ) -> FileHistoryReplayFailure.Outcome {
        guard reversalFoldersMatch(item, member: member, direction: direction) else { return .uncertain }
        do {
            if kind == .rename {
                let folder = try validatedDirectory(for: item)
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                let source = try folder.version(from, distinctFrom: to)
                let destination = try folder.version(to, distinctFrom: from)
                if source == item.sourceVersion, destination == nil { return .unchanged }
                if source == nil, let destination, item.matchesPublishedRename(destination) { return .moved }
                return .uncertain
            }
            let source = try FileVersion.readIfPresent(item.source)
            if source == item.sourceVersion, try FileVersion.readIfPresent(item.destination) == nil { return .unchanged }
            if try item.completedCopyProof() != nil {
                if source == item.sourceVersion { return .copied }
                if source == nil { return .copiedWithSourceAbsent }
            }
            return .uncertain
        } catch {
            return .uncertain
        }
    }

    private func finishFileHistoryReplay(
        _ job: FileJob, receipt: ReviewFileHistoryReceipt, direction: ReviewHistoryDirection,
        didRetire: (@Sendable (FileJobItem) -> Void)?
    ) throws -> ReviewFileHistoryReceipt {
        guard job.isComplete, job.isHistoryReplay, job.items.count == receipt.members.count else {
            throw FileOperationError.invalidRecipe
        }
        var copies: [UUID: IngestFileProof] = [:]
        var preservedSources = Set<UUID>()
        for (item, member) in zip(job.items, receipt.members) {
            try Task.checkCancellation()
            let source = direction == .undo ? member.moved : member.original
            let destination = direction == .undo ? member.original : member.moved
            guard source.url == item.source, destination.url == item.destination,
                  reversalFoldersMatch(item, member: member, direction: direction) else {
                throw FileOperationError.changed(item.source)
            }
            if job.kind == .copy {
                let version = try FileVersion.readIfPresent(item.source)
                guard let copy = try item.completedCopyProof() else { throw FileOperationError.changed(item.destination) }
                guard version == item.sourceVersion else { throw FileOperationError.changed(item.source) }
                copies[item.id] = copy
                if direction == .undo, member.destinationAlreadyExisted { preservedSources.insert(item.id) }
            } else {
                let folder = try validatedDirectory(for: item)
                guard try folder.version(item.source.lastPathComponent, distinctFrom: item.destination.lastPathComponent) == nil,
                      try item.matchesPublishedRename(FileVersion.read(item.destination)) else {
                    throw FileOperationError.changed(item.destination)
                }
            }
        }
        if job.kind == .copy {
            try retirePhotoCopySources(job, groups: nil, skipping: preservedSources, copies: copies, didRetire: didRetire)
        }
        var result = receipt
        for (index, item) in job.items.enumerated() {
            let member = result.members[index]
            let expected = direction == .undo ? member.original : member.moved
            guard let restored = PhotoFile(url: expected.url, kind: expected.kind) else {
                throw FileOperationError.changed(item.destination)
            }
            if let copy = copies[item.id] {
                try copy.revalidate()
                guard restored.isCurrent() else { throw FileOperationError.changed(item.destination) }
            } else if try !item.matchesPublishedRename(FileVersion.read(restored.url, matching: restored)) {
                throw FileOperationError.changed(item.destination)
            }
            if direction == .undo { result.members[index].original = restored }
            else {
                result.members[index].moved = restored
                result.members[index].openedFile = nil
            }
        }
        return result
    }

    /// Move exactly the files reviewed for Trash, including the companions of each capture.
    public func movePhotosToTrash(
        _ captures: [PhotoCapture], under root: URL, expectedRoot: FolderScanRootIdentity?
    ) throws -> PhotoTrashResult {
        guard !captures.isEmpty else { throw FileOperationError.noFiles }
        try checkCaptureOneProtectionAvailable()
        let root = root.resolvingSymlinksInPath()
        if let expectedRoot, FolderScanRootIdentity.identity(at: root) != expectedRoot {
            throw FileOperationError.changed(root)
        }
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(captures) {
            throw FileOperationError.changed(changed.primary.url)
        }

        let files = captures.flatMap(\.files)
        var folders: [URL: JobDirectory] = [:]
        var sources = Set<URL>()
        var reviewed: [(file: PhotoFile, folder: JobDirectory, source: URL)] = []
        reviewed.reserveCapacity(files.count)
        for file in files {
            try Task.checkCancellation()
            let parent = file.url.deletingLastPathComponent()
            let folder: JobDirectory
            if let previouslyChecked = folders[parent] {
                folder = previouslyChecked
            } else {
                folder = try JobDirectory(url: parent, writable: false)
                guard folder.url.pathComponents.starts(with: root.pathComponents),
                      FileManager.default.isWritableFile(atPath: folder.url.path) else {
                    throw FileOperationError.unavailable(parent, "\(AppMetadata.displayName) can’t move files to the Trash from this folder.")
                }
                try folder.checkCaptureOne()
                folders[parent] = folder
            }
            let source = folder.url.appendingPathComponent(file.url.lastPathComponent, isDirectory: false)
            guard sources.insert(source).inserted else { throw FileOperationError.duplicateSource(source) }
            try checkCaptureOneSource(source, in: folder)
            try checkTrashSource(file, in: folder)
            reviewed.append((file, folder, source))
        }

        var movedFileCount = 0
        for (file, folder, source) in reviewed {
            do {
                try Task.checkCancellation()
                try checkTrashSource(file, in: folder)
                try FileManager.default.trashItem(at: source, resultingItemURL: nil)
                movedFileCount += 1
            } catch {
                return PhotoTrashResult(movedFileCount: movedFileCount,
                                        failure: "\(file.url.lastPathComponent). \(error.localizedDescription)")
            }
        }
        return PhotoTrashResult(movedFileCount: movedFileCount, failure: nil)
    }

    private func checkTrashSource(_ file: PhotoFile, in folder: JobDirectory) throws {
        try folder.checkPathIdentity()
        guard let state = try folder.state(file.url.lastPathComponent), state.st_mode & S_IFMT == S_IFREG,
              PhotoFile(url: file.url, kind: file.kind, fileState: state) == file else {
            throw FileOperationError.changed(file.url)
        }
        guard state.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
            throw FileOperationError.unavailable(file.url, "Unlock this file in Finder before moving it to the Trash.")
        }
    }

    /// A requested move can retire the originals only after proving every copy and source again.
    public func trashVerifiedCopySources(_ completed: FileJob, groups: Set<Int>? = nil,
                                         skipping retired: Set<UUID> = [],
                                         didRetire: (@Sendable (FileJobItem) -> Void)? = nil) throws {
        try retirePhotoCopySources(completed, groups: groups, skipping: retired, copies: [:], didRetire: didRetire)
    }

    private func retirePhotoCopySources(_ completed: FileJob, groups: Set<Int>?, skipping retired: Set<UUID>,
                                        copies: [UUID: IngestFileProof], didRetire: (@Sendable (FileJobItem) -> Void)?) throws {
        guard completed.kind == .copy, completed.isComplete, !completed.items.isEmpty,
              completed.items.allSatisfy({ !$0.transformsCopy && $0.role == .primary }) else {
            throw FileOperationError.invalidRecipe
        }
        let originals = completed.items.filter { (groups?.contains($0.group) ?? true) && !retired.contains($0.id) }
        guard !originals.isEmpty else { return }
        try checkCaptureOneProtectionAvailable()
        let groupsByIndex = Dictionary(grouping: completed.items.indices) { completed.items[$0].group }
        var verifiedStems = Set<String>()
        var outputs: [IngestFileProof] = []
        outputs.reserveCapacity(originals.count)
        for item in originals {
            try Task.checkCancellation()
            let folder = try JobDirectory(url: item.source.deletingLastPathComponent(), writable: true)
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.source, in: folder)
            try item.checkPhotoCopySourceVersion()
            if let indices = groupsByIndex[item.group], verifiedStems.insert(CopyDestinations.captureID(for: item.source)).inserted {
                try checkRenameSource(item, indexes: indices, in: completed, folder: folder)
            }
            guard let copy = try copies[item.id] ?? item.completedCopyProof() else {
                throw FileOperationError.changed(item.destination)
            }
            outputs.append(copy)
        }
        for (item, copy) in zip(originals, outputs) {
            try Task.checkCancellation()
            try copy.revalidate()
            try item.checkPhotoCopySourceVersion()
            try FileManager.default.trashItem(at: item.source, resultingItemURL: nil)
            guard try FileVersion.readIfPresent(item.source) == nil else { throw FileOperationError.changed(item.source) }
            didRetire?(item)
        }
        for copy in outputs { try copy.revalidate() }
    }

    public func planRename(groups: [[URL]], recipe: RenameRecipe) throws -> FileJob {
        let job = try previewRename(groups: groups, recipe: recipe)
        try persist(job)
        return job
    }

    public func jobs() throws -> [FileJob] { try journal.list() }

    static func ingestSourceDigest(_ url: URL, version: IngestSourceFileVersion) throws -> String {
        let file = try ReadFile(url: url)
        var state = stat()
        guard fstat(file.descriptor, &state) == 0, IngestSourceFileVersion(state) == version else {
            throw FileOperationError.changed(url)
        }
        let digest = try file.consume(overlapHashing: true)
        guard try IngestSourceFileVersion.read(url) == version else { throw FileOperationError.changed(url) }
        return digest
    }

    /// Classifies sources independently of output naming and metadata conversion.
    public func ingestSourceHistory(
        for captures: [IngestSourceCapture], primary: URL?, backup: URL?, incremental: Bool
    ) throws -> [String: IngestSourceHistoryEntry] {
        var history: [String: IngestSourceHistoryEntry] = [:]
        var observed: [(capture: IngestSourceCapture, receipt: IngestSourceCaptureReceipt)] = []
        var sourceContexts: [URL: IngestSourceCaptureReceipt.SourceContext?] = [:]
        for capture in captures {
            try Task.checkCancellation()
            if sourceContexts[capture.sourceRoot] == nil {
                sourceContexts.updateValue(try IngestSourceCaptureReceipt.SourceContext(capture.sourceRoot),
                                           forKey: capture.sourceRoot)
            }
            let context = sourceContexts[capture.sourceRoot] ?? nil
            let receipt = try context.flatMap { try IngestSourceCaptureReceipt.capture(capture, context: $0) }
            history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: .new)
            if let receipt { observed.append((capture, receipt)) }
        }
        guard incremental, !observed.isEmpty else { return history }

        let records = try journal.ingestSourceRecords(for: observed.map(\.receipt.sourceKey))
        let outputIDs = Set(records.values.joined().flatMap(\.itemIDs))
        let outputs = try journal.ingestSourceOutputs(for: outputIDs)
        var withoutReceipt: [(capture: IngestSourceCapture, receipt: IngestSourceCaptureReceipt)] = []
        for (capture, receipt) in observed {
            try Task.checkCancellation()
            var match = IngestSourceHistoryMatch.new
            var incompleteJobs = Set<UUID>()
            for record in records[receipt.sourceKey] ?? [] {
                try Task.checkCancellation()
                let items = record.itemIDs.compactMap { outputs[$0] }
                guard items.count == record.itemIDs.count, !items.isEmpty else { continue }
                let completed = Self.isCompletedIngestCapture(items)
                let hasSamples = record.receipt.members.contains(where: \.hasPartialFingerprint)
                let legacyInputs = hasSamples ? Self.legacyIngestSourceVersions(items) : nil
                let matches = receipt.matches(record.receipt) { legacyInputs?[$0.url.path]?.originalDigest }
                if !matches {
                    // An unfinished legacy job still owns its reviewed sources on the same route.
                    guard hasSamples, !completed,
                          Self.overlapsIngestRoute(record.route, items: items, primary: primary, backup: backup),
                          try Self.matchesLegacyIngestCapture(receipt, items, forRecovery: true) else { continue }
                }
                if completed {
                    match = .completed
                    break
                }
                if Self.overlapsIngestRoute(record.route, items: items, primary: primary, backup: backup) {
                    incompleteJobs.insert(record.jobID)
                    if match == .new { match = .incomplete(jobID: record.jobID) }
                }
            }
            if match != .new {
                history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: match,
                                                             incompleteJobs: match == .completed ? [] : incompleteJobs)
            } else {
                withoutReceipt.append((capture, receipt))
            }
        }

        guard !withoutReceipt.isEmpty else { return history }
        let legacyPaths = Set(withoutReceipt.flatMap { capture, receipt in
            capture.members.map(\.absoluteString) + receipt.members.map(\.url.absoluteString)
        })
        let legacy = try journal.legacyIngestSourceGroups(matching: legacyPaths)
        var promotions: [IngestJournalSourceRecord] = []
        for (capture, receipt) in withoutReceipt {
            try Task.checkCancellation()
            let candidates = receipt.members.lazy.compactMap { legacy[$0.url.path] }.first ?? []
            var match = IngestSourceHistoryMatch.new
            var incompleteJobs = Set<UUID>()
            for candidate in candidates {
                try Task.checkCancellation()
                let completed = Self.isCompletedIngestCapture(candidate.items)
                let overlapsRoute = Self.overlapsIngestRoute(nil, items: candidate.items, primary: primary, backup: backup)
                guard completed || overlapsRoute,
                      try Self.matchesLegacyIngestCapture(receipt, candidate.items, forRecovery: !completed) else { continue }
                if completed {
                    try receipt.revalidate()
                    match = .completed
                    promotions.append(IngestJournalSourceRecord(jobID: candidate.jobID, group: candidate.group,
                                                               receipt: receipt, route: nil,
                                                               itemIDs: candidate.items.map(\.id)))
                    break
                }
                incompleteJobs.insert(candidate.jobID)
                if match == .new { match = .incomplete(jobID: candidate.jobID) }
            }
            history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: match,
                                                         incompleteJobs: match == .completed ? [] : incompleteJobs)
        }
        try journal.promoteIngestSourceRecords(promotions)
        return history
    }

    private static func isCompletedIngestCapture(_ items: [FileJobItem]) -> Bool {
        items.contains { $0.role == .primary } && items.allSatisfy { item in
            item.status == .complete && item.stageVerified != false
                && item.verifiedSHA256 != nil && item.stageIdentity != nil
        }
    }

    private static func overlapsIngestRoute(
        _ route: IngestSourceRoute?, items: [FileJobItem], primary: URL?, backup: URL?
    ) -> Bool {
        if let route { return route.overlaps(primary: primary, backup: backup) }
        let selected = [primary, backup].compactMap { $0 }
        return items.contains { item in
            selected.contains { IngestSourceRoute.pathsOverlap(item.destination.deletingLastPathComponent(), $0) }
        }
    }

    private static func legacyIngestSourceVersions(
        _ items: [FileJobItem]
    ) -> [String: (version: FileVersion, originalDigest: String?)]? {
        var inputs: [String: (version: FileVersion, originalDigest: String?)] = [:]
        func record(_ url: URL, version: FileVersion, digest: String? = nil) -> Bool {
            let path = url.resolvingSymlinksInPath().path
            if let previous = inputs[path] {
                guard previous.version == version,
                      previous.originalDigest == nil || digest == nil || previous.originalDigest == digest else { return false }
                inputs[path] = (version, previous.originalDigest ?? digest)
            } else {
                inputs[path] = (version, digest)
            }
            return true
        }
        func recordMetadata(_ sources: CopyMetadataSources) -> Bool {
            guard record(sources.image, version: sources.imageVersion) else { return false }
            if let version = sources.sidecarVersion {
                return record(sources.sidecar, version: version)
            }
            return true
        }
        for item in items {
            if let generated = item.copyMetadata {
                guard recordMetadata(generated.sources) else { return nil }
            } else {
                let bytePreserving = item.copyImageMetadata == nil || item.metadataIssue?.isSkipped == true
                let digest = bytePreserving && item.status == .complete && item.stageVerified != false
                    ? item.verifiedSHA256 : nil
                guard record(item.source, version: item.sourceVersion, digest: digest) else { return nil }
                if let sources = item.copyImageMetadata?.metadataSources,
                   !recordMetadata(sources) { return nil }
            }
        }
        return inputs
    }

    private static func matchesLegacyIngestCapture(
        _ receipt: IngestSourceCaptureReceipt, _ items: [FileJobItem], forRecovery: Bool
    ) throws -> Bool {
        guard let inputs = legacyIngestSourceVersions(items), inputs.count == receipt.members.count else { return false }
        for member in receipt.members {
            try Task.checkCancellation()
            guard let prior = inputs[member.url.path], prior.version.byteCount == member.version.byteCount else { return false }
            let fileVersion = try FileVersion.read(member.url)
            if receipt.trustedLocalVersion || forRecovery, fileVersion == prior.version { continue }
            guard let expected = prior.originalDigest else { return false }
            if let digest = member.completeDigest {
                guard expected == digest else { return false }
                continue
            }
            let file = try ReadFile(url: member.url)
            guard file.version == fileVersion, try file.consume(overlapHashing: true) == expected else { return false }
            guard try IngestSourceFileVersion.read(member.url) == member.version else {
                throw FileOperationError.changed(member.url)
            }
        }
        return true
    }

    /// The primary output of the latest verified ingest of each source file, keyed by source path.
    /// A file counts only while its size and modification time still match the ingested copy, so
    /// a photo on a reformatted card that reuses an old path is treated as new.
    public func verifiedIngestOutputs(for sources: [URL]) throws -> [String: URL] {
        // The journal can spell a source differently from a scan, as /tmp and /private/tmp.
        let wanted = Dictionary(sources.flatMap { [($0.path, $0.path), ($0.resolvingSymlinksInPath().path, $0.path)] },
                                uniquingKeysWith: { first, _ in first })
        guard !wanted.isEmpty else { return [:] }
        var outputs: [String: (date: Date, url: URL)] = [:]
        var current: [String: FileVersion?] = [:]
        for job in try journal.ingestJobs() {
            for item in job.items where item.role == .primary && item.status == .complete && item.verifiedSHA256 != nil {
                guard let path = wanted[item.source.path] else { continue }
                try Task.checkCancellation()
                if let previous = outputs[path], previous.date >= job.createdAt { continue }
                let version: FileVersion?
                if let known = current[path] {
                    version = known
                } else {
                    version = try? FileVersion.readIfPresent(item.source)
                    current[path] = version
                }
                guard let version, version.byteCount == item.sourceVersion.byteCount,
                      version.modified == item.sourceVersion.modified else { continue }
                outputs[path] = (job.createdAt, item.destination)
            }
        }
        return outputs.mapValues(\.url)
    }

    public func jobSummaries() throws -> [FileJobSummary] { try journal.summaries(migrating: true) }

    /// Loads only unfinished jobs. Verified siblings within those jobs remain available for recovery.
    public func unfinishedJobs(kind: FileJobKind? = nil) throws -> [FileJob] {
        try journal.unfinished(kind: kind)
    }

    public func job(id: UUID) throws -> FileJob? { try journal.load(id) }

    public func run(jobID: UUID, progress: @escaping @Sendable (FileJob) -> Void = { _ in }) throws -> FileJob {
        try run(jobID: jobID, callback: .job(progress)).job
    }

    public func runReportingDestinations(
        jobID: UUID, progress: @escaping @Sendable (FileJob, CopyDestinations) -> Void
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        try run(jobID: jobID, callback: .destinations(progress))
    }

    /// Delivers the starting summary, coalesced item changes, and a final summary on successful return.
    /// Reports updates without retaining the full job between callbacks.
    public func runReportingProgress(
        jobID: UUID, stopOnCopyFailure: Bool = false, reverseOnFailure: Bool = false,
        progress: @escaping @Sendable (TransferProgressUpdate) -> Void
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        try run(jobID: jobID, callback: .updates(progress), stopOnCopyFailure: stopOnCopyFailure, reverseOnFailure: reverseOnFailure)
    }

    private typealias VerifiedCopyCompletion = (index: Int, digest: String)

    private func run(
        jobID: UUID, callback: ProgressReporter.Callback, stopOnCopyFailure: Bool = false, historyReplay: Bool = false,
        reverseOnFailure: Bool = false
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        guard var job = try journal.load(jobID) else { throw FileOperationError.unknownJob(jobID) }
        guard job.isHistoryReplay == historyReplay, !job.isManagedBatch else { throw FileOperationError.invalidRecipe }
        if reverseOnFailure {
            guard !historyReplay, (job.isPhotoCopy || job.kind == .rename),
                  job.items.allSatisfy({ $0.reviewedReplacement == nil && $0.status == .pending }) else {
                throw FileOperationError.invalidRecipe
            }
            job.items[0].batchPublication = .applying
            try journal.update(job.items[0], jobID: jobID)
        }
        do {
            let result = try execute(&job, callback: callback, stopOnCopyFailure: stopOnCopyFailure || reverseOnFailure,
                                     historyReplay: historyReplay)
            guard reverseOnFailure, !job.isComplete else { return result }
        } catch {
            guard reverseOnFailure else { throw error }
            if !job.items.contains(where: { $0.error != nil }) {
                job.items[0].error = error is CancellationError ? "Operation interrupted." : error.localizedDescription
            }
        }
        try reverseBatch(&job)
        return (job, job.copyDestinations)
    }

    private func execute(
        _ job: inout FileJob, callback: ProgressReporter.Callback, stopOnCopyFailure: Bool, historyReplay: Bool
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        var reporter = ProgressReporter(job: job, callback: callback)
        reporter.report(job, force: true)
        var captures = DestinationCaptureIndex(items: job.items)

        switch job.kind {
        case .copy:
            // Each source, including a transformed sidecar, is consumed once for the missing copies.
            func copyInput(_ item: FileJobItem) -> CopyInputKey {
                item.copyMetadata == nil ? .original(item.source) : .templatedSidecar(item.group)
            }
            let bySource = Dictionary(grouping: job.items.indices) { copyInput(job.items[$0]) }
            let inputs = job.items.indices.compactMap { index -> [Int]? in
                guard let indexes = bySource[copyInput(job.items[index])], indexes.first == index else { return nil }
                return indexes
            }
            var copyDirectories: [URL: JobDirectory] = [:]
            var reviewedCompletions: [VerifiedCopyCompletion] = []
            var publishedCompletions: [VerifiedCopyCompletion] = []
            var nextCompletionFlush = ContinuousClock.now.advanced(by: .milliseconds(150))
            do {
                for (position, indexes) in inputs.enumerated() {
                    try Task.checkCancellation()
                    let index = indexes[0]
                    let item = job.items[index]
                    if indexes.count == 1, let reviewed = item.reviewedCopyOutput {
                        guard item.status != .complete else { continue }
                        try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                        do {
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            try verifyReviewedCopy(index, reviewed: reviewed, in: job, folder: folder, captures: &captures)
                        } catch {
                            try finishReviewedCopies(&reviewedCompletions, in: &job, reporter: &reporter)
                            try recordFailure(error, stage: .verifyCopy, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                            if stopOnCopyFailure { break }
                            continue
                        }
                        reviewedCompletions.append((index, reviewed.digest))
                        if reviewedCompletions.count == 32 {
                            try finishReviewedCopies(&reviewedCompletions, in: &job, reporter: &reporter)
                        }
                        continue
                    }
                    try finishReviewedCopies(&reviewedCompletions, in: &job, reporter: &reporter)
                    copyDirectories.removeAll(keepingCapacity: true)
                    // A generated sidecar can sit between successive reads from the card.
                    let nextInput = job.isIngest ? inputs.dropFirst(position + 1).prefix(2)
                        .map { job.items[$0[0]] }.first { !$0.isIngestTemplateSidecar } : nil
                    try runCopies(indexes, in: &job, captures: &captures, reporter: &reporter,
                                  stopOnFailure: stopOnCopyFailure, publishedCompletions: &publishedCompletions,
                                  nextInput: nextInput)
                    if stopOnCopyFailure, indexes.contains(where: { job.items[$0].status == .failed }) { break }
                    // Commit a newly cullable ingest folder before starting the next input.
                    if publishedCompletions.count >= 32 || ContinuousClock.now >= nextCompletionFlush
                        || (job.isIngest && reporter.completesNewPrimaryDirectory(publishedCompletions.map(\.index))) {
                        try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                        nextCompletionFlush = .now.advanced(by: .milliseconds(150))
                    }
                }
                try finishReviewedCopies(&reviewedCompletions, in: &job, reporter: &reporter)
                // Manual Copy verifies every hidden stage before publishing the first new file.
                if job.isManagedBatch && job.failedCount == 0 {
                    for (index, item) in job.items.enumerated() {
                        do {
                            try Task.checkCancellation()
                            try item.checkPhotoCopySourceVersion()
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            if let reviewed = item.reviewedCopyOutput {
                                guard try folder.version(item.destination.lastPathComponent) == reviewed.version else {
                                    throw FileOperationError.changed(item.destination)
                                }
                            } else {
                                guard let stage = item.batchStageVersion, try folder.version(item.stageName) == stage,
                                      try !folder.contains(item.destination.lastPathComponent) else {
                                    throw FileOperationError.changed(item.destination)
                                }
                            }
                        } catch {
                            try recordFailure(error, stage: .publishCopy, at: index, in: &job, reporter: &reporter)
                            throw error
                        }
                    }
                    for index in job.items.indices where job.items[index].reviewedCopyOutput == nil {
                        do {
                            try Task.checkCancellation()
                            let item = job.items[index]
                            guard let stage = item.batchStageVersion else { throw FileOperationError.unverified(item.destination) }
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            try publishCopy(index, in: &job, folder: folder, verifiedVersion: stage, captures: &captures,
                                            revalidateProjectedImage: true)
                            try markComplete(index, in: &job, reporter: &reporter)
                        } catch {
                            try recordFailure(error, stage: .publishCopy, at: index, in: &job, reporter: &reporter)
                            throw error
                        }
                    }
                }
            } catch is CancellationError {
                try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                throw CancellationError()
            }
            try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
        case .rename:
            let groups = Dictionary(grouping: job.items.indices, by: { job.items[$0].group })
            var captureOneCatalogs: [URL: Bool] = [:]
            for key in groups.keys.sorted() {
                try Task.checkCancellation()
                guard let indexes = groups[key] else { continue }
                try runRenames(indexes, in: &job, captures: &captures, reporter: &reporter,
                               captureOneCatalogs: &captureOneCatalogs)
                if historyReplay || job.isManagedBatch, indexes.contains(where: { job.items[$0].status == .failed }) { break }
            }
        }
        return (job, reporter.finish(job))
    }

    /// Never restart an interrupted batch. On a later mount reverse only journal-owned changes.
    public func recoverPhotoBatches() throws -> [FileJob] {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        var recovered: [FileJob] = []
        for var job in try journal.unfinished(kind: nil, batchesOnly: true) {
            if job.items[0].batchPublication == .applying {
                job.items[0].error = "The operation was interrupted."
            }
            try reverseBatch(&job)
            recovered.append(job)
        }
        return recovered
    }

    private func reverseBatch(_ job: inout FileJob) throws {
        guard job.isManagedBatch, !job.wasReversed else { return }
        job.items[0].batchPublication = .reversing
        try journal.update(job.items[0], jobID: job.id)
        var blocked = false
        for index in job.items.indices.reversed() {
            let item = job.items[index]
            job.items[index].status = .failed
            do {
                if job.kind == .rename { try reverseRename(item) }
                else { try reverseCopy(item) }
                job.items[index].unpublishedStageCleaned = true
                job.items[index].stageCleanupIssue = nil
            } catch {
                blocked = true
                job.items[index].stageCleanupIssue = "Could not undo \(item.destination.lastPathComponent). \(error.localizedDescription)"
            }
        }
        if !blocked {
            job.items[0].batchPublication = .reversed
            let first = job.items[0]
            if first.createdCopyFolder == true {
                let url = first.destination.deletingLastPathComponent()
                let root = try? JobDirectory(url: url.deletingLastPathComponent(), writable: true)
                root?.removeEmptySubfolder(url.lastPathComponent, identity: first.folderIdentity)
            }
        }
        try journal.updateBatch(job.items, jobID: job.id)
    }

    private func reverseRename(_ item: FileJobItem) throws {
        let from = item.source.lastPathComponent
        let to = item.destination.lastPathComponent
        guard from != to else { return }
        let folder = try validatedDirectory(for: item)
        if let original = try folder.version(from, distinctFrom: to), original.matchesAfterRename(item.sourceVersion) { return }
        guard let published = try folder.version(to, distinctFrom: from),
              published.matchesAfterRename(item.sourceVersion),
              item.publishedRenameVersion == nil || item.publishedRenameVersion == published else {
            throw FileOperationError.changed(item.destination)
        }
        try folder.move(to, to: from, expectedSource: published.identity)
        try folder.sync()
        guard try folder.version(from, distinctFrom: to)?.matchesAfterRename(item.sourceVersion) == true else {
            throw FileOperationError.unverified(item.source)
        }
    }

    private func reverseCopy(_ item: FileJobItem) throws {
        guard item.reviewedCopyOutput == nil, item.reviewedReplacement == nil, let identity = item.stageIdentity else { return }
        let folder = try validatedDirectory(for: item)
        let output = item.destination.lastPathComponent
        if let version = try folder.version(output), version.identity == identity {
            guard item.matchesPublishedCopy(version), let digest = item.verifiedSHA256,
                  try ReadFile(folder: folder, name: output).consume(cancellable: false) == digest,
                  try folder.version(output) == version else { throw FileOperationError.changed(item.destination) }
            // Quarantine under our unique stage name before removing anything. Never unlink a user's output path.
            try folder.move(output, to: item.stageName, expectedSource: identity)
        }
        if let state = try folder.state(item.stageName) {
            guard state.st_nlink == 1, FileIdentity(state) == identity else { throw FileOperationError.changed(item.destination) }
            if let digest = item.verifiedSHA256, item.stageVerified == true {
                let file = try ReadFile(folder: folder, name: item.stageName)
                guard try file.consume(cancellable: false) == digest, try folder.version(item.stageName) == file.version else {
                    throw FileOperationError.changed(item.destination)
                }
            }
            guard unlinkat(folder.descriptor, item.stageName, 0) == 0 else { throw ioError(item.destination) }
            try folder.sync()
        }
    }

    private func makePlan(
        groups: [[URL]], kind: FileJobKind, destinationFolders: [(FileJobRole, JobDirectory)], recipe: RenameRecipe?,
        reviewedFiles: [URL: PhotoFile] = [:], originalStems: [String]? = nil, startingGroup: Int = 0
    ) throws -> FileJob {
        if kind == .rename { try checkCaptureOneProtectionAvailable() }
        var items: [FileJobItem] = []
        var sources = Set<URL>()
        var destinationNames = Set<DestinationName>()
        var openedRenameFolders: [URL: JobDirectory] = [:]

        for (index, files) in groups.enumerated() {
            let group = startingGroup + index
            for original in files {
                try Task.checkCancellation()
                let (source, version) = try readPlannedSource(original, seen: &sources, reviewed: reviewedFiles[original])
                let parent = source.deletingLastPathComponent()
                let name = try recipe?.filename(groupOffset: group, extension: source.pathExtension,
                                                original: originalStems?[index] ?? files[0].deletingPathExtension().lastPathComponent)
                    ?? source.lastPathComponent
                let folders: [(FileJobRole, JobDirectory)]
                if kind == .rename {
                    if let folder = openedRenameFolders[parent] {
                        folders = [(.rename, folder)]
                    } else {
                        let folder = try JobDirectory(url: parent, writable: true)
                        try folder.checkCaptureOne()
                        if openedRenameFolders.count >= 64 { openedRenameFolders.removeAll(keepingCapacity: true) }
                        openedRenameFolders[parent] = folder
                        folders = [(.rename, folder)]
                    }
                } else {
                    folders = destinationFolders
                }

                for (role, folder) in folders {
                    let destination = folder.url.appendingPathComponent(name, isDirectory: false)
                    let folded = PhotoLibrary.identifierComponent(name, caseSensitive: false)
                    let unique = DestinationName(directory: folder.url, foldedLeaf: folded.precomposedStringWithCanonicalMapping)
                    guard destinationNames.insert(unique).inserted else {
                        throw FileOperationError.duplicateDestination(destination)
                    }
                    let unchanged = kind == .rename && source.path == destination.path
                    if kind == .rename && !unchanged { try checkCaptureOneSource(source, in: folder) }
                    if !unchanged, try folder.contains(name, distinctFrom: kind == .rename ? source.lastPathComponent : nil) {
                        throw FileOperationError.duplicateDestination(destination)
                    }
                    items.append(FileJobItem(
                        id: UUID(), group: group, source: source, destination: destination, role: role,
                        sourceVersion: version, folderIdentity: folder.identity, volumeUUID: folder.volumeUUID
                    ))
                }
            }
        }

        guard !items.isEmpty else { throw FileOperationError.noFiles }
        var captures = DestinationCaptureIndex(items: items)
        for directory in captures.directories {
            try Task.checkCancellation()
            let folder = destinationFolders.first { $0.1.url.path == directory }?.1
            let url = URL(filePath: directory, directoryHint: .isDirectory)
            let opened = try folder ?? openedRenameFolders[url] ?? JobDirectory(url: url, writable: true)
            try captures.checkPlan(in: opened, kind: kind, items: items)
        }
        return FileJob(id: UUID(), kind: kind, createdAt: Date(), items: items)
    }

    private func readPlannedSource(
        _ original: URL, seen: inout Set<URL>, reviewed: PhotoFile? = nil
    ) throws -> (URL, FileVersion) {
        guard original.isFileURL, !original.lastPathComponent.isEmpty,
              !original.lastPathComponent.utf8.contains(0) else {
            throw FileOperationError.unavailable(original, "Choose a local file.")
        }
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        let source = parent.appendingPathComponent(original.lastPathComponent, isDirectory: false)
        guard seen.insert(source).inserted else { throw FileOperationError.duplicateSource(source) }
        return (source, try FileVersion.read(source, matching: reviewed))
    }

    private func preparePhotoCopy(
        _ groups: [PhotoCopyGroup], at destination: URL, in output: JobDirectory?,
        on root: JobDirectory, conflicts: PhotoCopyCollisionPolicy, templateDate: CopyTemplateDate
    ) throws -> (FileJob, [Int], [PhotoCopyNameConflict], [UUID: MetadataProjectionRecipe]) {
        let identity = output?.identity ?? root.identity
        var names = try PhotoCopyNameIndex(output: output, destination: destination, caseSensitive: root.caseSensitive)
        var seen = Set<URL>()
        var skipped: [Int] = []
        var nameConflicts: [PhotoCopyNameConflict] = []
        var items: [FileJobItem] = []
        var metadataWrites: [UUID: MetadataProjectionRecipe] = [:]
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            let reviewedInput: CopyCaptureInput?
            do {
                reviewedInput = try prepareCopyCapture(group, seen: &seen, templateDate: templateDate, reviewsMetadata: true)
            } catch FileOperationError.changedRenameSelection(let url) {
                throw FileOperationError.changedCopySelection(url)
            }
            guard let input = reviewedInput else { continue }
            var destinations = try Self.copyNames(
                for: input.members, stem: input.stem(for: group.outputStem, caseSensitive: output?.caseSensitive ?? root.caseSensitive)
            )
            let alternateStem = group.outputStem ?? input.imageStem
            let extensionBytes = input.members.map { $0.pathExtension.utf8.count }.max() ?? 0
            var metadata = input.metadata
            var sourceProofs: [Int: IngestSourceProof] = [:]

            func planItems(_ leaves: [String]) throws -> [FileJobItem] {
                metadata = try metadata?.plannedOutput()
                var planned: [FileJobItem] = []
                appendCopyFiles(input, names: leaves, group: index, role: .primary, at: destination,
                                identity: identity, volumeUUID: root.volumeUUID, metadata: metadata, items: &planned)
                return planned
            }

            func check(_ leaves: [String]) throws -> (items: [FileJobItem], conflict: FileOperationError?) {
                if let conflict = try names.conflict(leaves, allowsMatchingLeaves: true) { return ([], conflict) }
                var planned = try planItems(leaves)
                let conflict = try output.flatMap { try matchExistingCopyOutputs(&planned, in: $0, sourceProofs: &sourceProofs) }
                return (planned, conflict)
            }

            var (groupItems, conflict) = try check(destinations)
            if conflict != nil {
                var bestCount = 0
                // A previous Unique Names copy may have used a numbered stem. Search existing names
                // before allocating any free suffix, including one below a verified alternate.
                for number in names.existingSuffixNumbers(for: alternateStem, extensionBytes: extensionBytes) {
                    try Task.checkCancellation()
                    let alternate = try numberedCopyNames(for: input.members, stem: alternateStem,
                                                          extensionBytes: extensionBytes, number: number)
                    let candidate = try check(alternate)
                    guard candidate.conflict == nil else { continue }
                    let count = candidate.items.count { $0.reviewedCopyOutput != nil }
                    guard count > bestCount else { continue }
                    destinations = alternate
                    groupItems = candidate.items
                    conflict = nil
                    bestCount = count
                    if count == groupItems.count { break }
                }
                if case .unique = conflicts, conflict != nil {
                    destinations = try uniqueCopyNames(for: input.members, stem: alternateStem,
                                                       extensionBytes: extensionBytes, checking: names)
                    groupItems = try planItems(destinations)
                    conflict = nil
                }
            }
            if let conflict {
                switch conflicts {
                case .fail, .unique: throw conflict
                case .skip:
                    skipped.append(index)
                    continue
                case .review:
                    nameConflicts.append(PhotoCopyNameConflict(
                        group: index, proposedDestinations: destinations.map { destination.appendingPathComponent($0, isDirectory: false) },
                        reason: conflict
                    ))
                    continue
                }
            }
            names.reserve(destinations)
            for index in groupItems.indices where groupItems[index].reviewedCopyOutput == nil {
                try Task.checkCancellation()
                let id = groupItems[index].id
                metadataWrites[id] = try reviewCopyMetadata(for: &groupItems[index], input: input)
            }
            items.append(contentsOf: groupItems)
        }

        guard !items.isEmpty || !skipped.isEmpty || !nameConflicts.isEmpty else { throw FileOperationError.noFiles }
        return (FileJob(id: UUID(), kind: .copy, createdAt: Date(), items: items), skipped, nameConflicts, metadataWrites)
    }

    private func reviewCopyMetadata(for item: inout FileJobItem, input: CopyCaptureInput) throws -> MetadataProjectionRecipe? {
        if item.copyMetadata != nil { return input.sidecarWrite }
        guard let imagePlan = item.copyImageMetadata else { return nil }
        if let saved = input.imageMetadata[item.source]?.savedWrite { return saved }
        guard let projection = imagePlan.projection else { return nil }
        if imagePlan.strictProjection != nil { return projection }

        let rendered = try item.renderTransformedCopy()
        guard let bytes = rendered.bytes else {
            item.copyImageMetadata = nil
            if let issue = rendered.issue { item.metadataIssue = issue }
            return nil
        }
        // Keep a successful projection tied to the reviewed output. A known skip copies the original instead.
        item.copyImageMetadata?.strictProjection = PreparedStrictCopyProjection(byteCount: Int64(bytes.count),
                                                                                digest: PreparedCopyMetadata.digest(bytes))
        return projection
    }

    private func matchExistingCopyOutputs(
        _ items: inout [FileJobItem], in folder: JobDirectory, sourceProofs: inout [Int: IngestSourceProof]
    ) throws -> FileOperationError? {
        var matchingSizes: [(index: Int, version: FileVersion)] = []
        for index in items.indices {
            try Task.checkCancellation()
            let item = items[index]
            let name = item.destination.lastPathComponent
            guard let state = try folder.state(name) else { continue }
            let byteCount = item.plannedCopyBytes
            let conflict = FileOperationError.duplicateDestination(item.destination)
            guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  item.copyImageMetadata != nil || state.st_size == byteCount else { return conflict }
            if FileIdentity(state) == item.sourceVersion.identity {
                var source = stat()
                guard lstat(item.source.path, &source) == 0 else { throw ioError(item.source) }
                if source.st_dev == folder.device { return conflict }
            }
            matchingSizes.append((index, try FileVersion(state: state, url: item.destination)))
        }

        // A smaller companion can rule out a numbered alternative before the RAW is read.
        for (index, version) in matchingSizes.sorted(by: { $0.version.byteCount < $1.version.byteCount }) {
            try Task.checkCancellation()
            let item = items[index]
            let name = item.destination.lastPathComponent
            let file = try ReadFile(folder: folder, name: name)
            guard file.version == version else { throw FileOperationError.changed(item.destination) }
            let proof = try sourceProofs[index] ?? item.ingestSourceProof()
            sourceProofs[index] = proof
            guard try file.consume() == proof.digest else { return .duplicateDestination(item.destination) }
            try proof.revalidate()
            guard try folder.version(name) == version else { throw FileOperationError.changed(item.destination) }
            items[index].reviewedCopyOutput = ReviewedCopyOutput(version: version, digest: proof.digest)
            if let issue = proof.metadataIssue { items[index].metadataIssue = issue }
        }
        return nil
    }

    private struct CopyTemplateDate {
        let timeZone: TimeZone
        let today: String
    }

    private func copyTemplateDate(on date: Date? = nil) -> CopyTemplateDate {
        let (instant, timeZone) = templateClock()
        return CopyTemplateDate(timeZone: timeZone, today: XMPDateCreatedSource.localDay(date ?? instant, in: timeZone))
    }

    private func prepareCopyCapture(
        _ group: PhotoCopyGroup, seen: inout Set<URL>, templateDate: CopyTemplateDate, reviewsMetadata: Bool = false
    ) throws -> CopyCaptureInput? {
        func reviewedFile(at url: URL) -> PhotoFile? {
            group.reviewedCapture?.files.first { $0.url.path == url.path }
        }
        if group.metadata == nil, !group.embedSavedJPEG, group.files.count == 1, let image = group.files.first,
           PhotoFile.Kind.from(extension: image.pathExtension)?.isImage == true {
            let source = try readPlannedSource(image, seen: &seen, reviewed: reviewedFile(at: image))
            return CopyCaptureInput(sources: [source], members: [source.0],
                                    imageStem: source.0.deletingPathExtension().lastPathComponent,
                                    metadata: nil, imageMetadata: [:], expectedNoSidecar: group.expectedNoSidecar)
        }
        let strictEmbedding = group.metadata?.writePolicy.writesSidecar == false
        var originalFiles = group.files.filter {
            strictEmbedding || group.metadata == nil || PhotoFile.Kind.from(extension: $0.pathExtension) != .xmp
        }
        if strictEmbedding, let sidecar = group.metadata?.sidecar, !originalFiles.contains(sidecar),
           try FileVersion.readIfPresent(resolveCopyPath(sidecar)) != nil {
            originalFiles.append(sidecar)
        }
        guard !originalFiles.isEmpty else { return nil }
        let sources = try originalFiles.map { try readPlannedSource($0, seen: &seen, reviewed: reviewedFile(at: $0)) }
        let files = sources.map(\.0)
        guard let image = files.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else {
            throw FileOperationError.noFiles
        }
        var members = files
        var preparedMetadata: PreparedCopyMetadata?
        var sidecarWrite: MetadataProjectionRecipe?
        var deliveryMetadata: PreparedCopyMetadata?
        var imageMetadata: [URL: CopyImageMetadataPlan] = [:]
        var expectedNoSidecar = group.expectedNoSidecar
        let deliveryJPEG: (file: PhotoFile, path: URL, version: FileVersion, sidecar: URL)?
        if group.embedSavedJPEG {
            guard let capture = group.reviewedCapture, !capture.hasAmbiguousCompanions,
                  let raster = capture.raster, MetadataEmbeddingFormat(image: raster) == .jpeg,
                  let source = sources.first(where: { $0.0 == resolveCopyPath(raster.url) }) else {
                throw FileOperationError.invalidRecipe
            }
            deliveryJPEG = (raster, source.0, source.1, capture.sidecar)
        } else {
            deliveryJPEG = nil
        }
        if let metadata = group.metadata {
            let metadataImage = resolveCopyPath(metadata.image)
            let sidecar = resolveCopyPath(metadata.sidecar)
            guard metadata.image.isFileURL, metadata.sidecar.isFileURL,
                  metadataImage.deletingLastPathComponent() == image.deletingLastPathComponent(),
                  PhotoFile.Kind.from(extension: metadataImage.pathExtension)?.isImage == true,
                  PhotoFile.Kind.from(extension: sidecar.pathExtension) == .xmp,
                  sidecar.deletingLastPathComponent() == image.deletingLastPathComponent(),
                  CopyDestinations.captureID(for: metadataImage) == CopyDestinations.captureID(for: image),
                  CopyDestinations.captureID(for: sidecar) == CopyDestinations.captureID(for: metadataImage) else {
                throw FileOperationError.invalidRecipe
            }
            let metadataVersion: FileVersion
            if let selected = sources.first(where: { $0.0 == metadataImage }) {
                metadataVersion = selected.1
            } else if let reviewed = reviewedFile(at: metadata.image), reviewed.kind == .raw {
                // The RAW can seed a JPEG-only copy. It is still a reviewed input and never an output.
                metadataVersion = try FileVersion.read(metadataImage, matching: reviewed)
            } else {
                throw FileOperationError.invalidRecipe
            }
            var patch = metadata.patch
            let companion: CopyMetadataCompanion?
            if patch.captureTemplateContext?.readsCompanion == true, let raster = group.reviewedCapture?.raster,
               raster.url != metadata.image {
                let path = resolveCopyPath(raster.url)
                guard path.deletingLastPathComponent() == metadataImage.deletingLastPathComponent(),
                      CopyDestinations.captureID(for: path) == CopyDestinations.captureID(for: metadataImage) else {
                    throw FileOperationError.invalidRecipe
                }
                companion = try CopyMetadataCompanion(image: path, version: FileVersion.read(path, matching: raster))
            } else {
                companion = nil
            }
            if patch.dateCreatedSource == .today {
                patch.dateCreatedSource = .fixedDay(templateDate.today)
            }
            let birth = metadataVersion.identity.created
            let fixedDateBirthClock: String?
            if case .fixedDay? = patch.dateCreatedSource, patch.captureTemplateContext?.clock == nil {
                fixedDateBirthClock = XMPDateCreatedSource.birthClock(
                    seconds: birth.seconds, nanoseconds: birth.nanoseconds, in: templateDate.timeZone
                )
            } else {
                fixedDateBirthClock = nil
            }
            let dateNeeds = patch.templateVariableDateNeeds
            let variableCaptureDayFallback: String?
            if dateNeeds.fallbackDay, patch.captureTemplateContext?.clock == nil {
                variableCaptureDayFallback = XMPDateCreatedSource.birthDay(
                    seconds: birth.seconds, nanoseconds: birth.nanoseconds, in: templateDate.timeZone
                )
            } else {
                variableCaptureDayFallback = nil
            }
            let variableCaptureShortDate: String?
            if dateNeeds.shortDate, patch.captureTemplateContext?.clock == nil {
                let captureDay = PhotoLibrary.captureDateCreatedText(for: metadataImage).map { String($0.prefix(10)) }
                variableCaptureShortDate = XMPDateCreatedSource.shortCaptureDay(captureDay ?? variableCaptureDayFallback) ?? ""
            } else {
                variableCaptureShortDate = nil
            }
            let sidecarVersion: FileVersion?
            if let reviewed = reviewedFile(at: metadata.sidecar) {
                sidecarVersion = try FileVersion.read(sidecar, matching: reviewed)
            } else if group.reviewedCapture != nil {
                try requireMissingCopySidecar(sidecar)
                sidecarVersion = nil
            } else {
                sidecarVersion = try FileVersion.readIfPresent(sidecar)
            }
            let projectionSources = sources.filter { source, _ in
                guard source != deliveryJPEG?.path else { return false }
                let ext = source.pathExtension
                guard let kind = PhotoFile.Kind.from(extension: ext) else { return false }
                return metadata.writePolicy.requestsProjection(of: kind, extension: ext)
            }
            let candidate = PreparedCopyMetadata(
                image: metadataImage, imageVersion: metadataVersion, sidecar: sidecar,
                sidecarVersion: sidecarVersion, companion: companion, patch: patch,
                fixedDateBirthClock: fixedDateBirthClock, variableCaptureDayFallback: variableCaptureDayFallback,
                variableCaptureShortDate: variableCaptureShortDate,
                readsContainerMetadata: true, metadataReaderVersion: .current
            )
            if strictEmbedding {
                do {
                    let plan = try candidate.planWithImageProjection(requiresAuthoritativeEmbedding: true)
                    if !plan.projection.isEmpty {
                        guard projectionSources.contains(where: { $0.0 == image }) || deliveryJPEG?.path == image else {
                            throw XMPStoreError.requiresAuthoritativeEmbedding(image.pathExtension)
                        }
                        for (source, _) in projectionSources {
                            if let bytes = try XMPStore.renderMetadataProjection(plan.projection, in: source,
                                                                                verifiesAuthority: source == image) {
                                let proof = PreparedStrictCopyProjection(byteCount: Int64(bytes.count),
                                                                         digest: PreparedCopyMetadata.digest(bytes))
                                imageMetadata[source] = CopyImageMetadataPlan(prepared: PreparedCopyImageMetadata(
                                    metadataSources: candidate.sources, projection: plan.projection, strictProjection: proof
                                ))
                            }
                        }
                        deliveryMetadata = plan.sidecar
                    }
                } catch let error as XMPStoreError {
                    throw FileOperationError.unavailable(image, error.localizedDescription)
                }
                if sidecarVersion == nil { expectedNoSidecar = sidecar }
            } else if projectionSources.isEmpty, !reviewsMetadata {
                // Existing sidecars always contribute a destination. Resolve absent candidates to know whether to add one.
                preparedMetadata = try candidate.sidecarVersion == nil ? candidate.plannedOutput() : candidate
            } else {
                let plan = try candidate.planWithImageProjection()
                preparedMetadata = plan.sidecar
                if reviewsMetadata, plan.rewritesSidecar, !plan.projection.isEmpty { sidecarWrite = plan.projection }
                for (source, _) in projectionSources {
                    imageMetadata[source] = planCopyImageMetadata(plan.projection, for: source, metadataSources: candidate.sources)
                }
            }
            if !strictEmbedding {
                if preparedMetadata == nil { expectedNoSidecar = sidecar }
                else { members.append(sidecar) }
            }
        }
        if let deliveryJPEG {
            let sidecar = resolveCopyPath(deliveryJPEG.sidecar)
            let sidecarVersion: FileVersion?
            if let reviewed = reviewedFile(at: deliveryJPEG.sidecar) {
                sidecarVersion = try FileVersion.read(sidecar, matching: reviewed)
            } else {
                try requireMissingCopySidecar(sidecar)
                sidecarVersion = nil
                expectedNoSidecar = sidecar
            }
            let template = deliveryMetadata ?? preparedMetadata
            let inputs = template?.sources
                ?? CopyMetadataSources(image: deliveryJPEG.path, imageVersion: deliveryJPEG.version,
                                       sidecar: sidecar, sidecarVersion: sidecarVersion)
            do {
                let rendered = try PreparedCopyImageMetadata.planSavedJPEG(
                    in: deliveryJPEG.file, sources: inputs, template: template, readerVersion: .current
                )
                if let bytes = rendered.bytes {
                    let saved = PreparedSavedJPEGCopy(template: template, outputByteCount: Int64(bytes.count),
                                                     outputDigest: PreparedCopyMetadata.digest(bytes), readerVersion: .current)
                    imageMetadata[deliveryJPEG.path] = CopyImageMetadataPlan(
                        prepared: PreparedCopyImageMetadata(metadataSources: inputs, savedJPEG: saved), savedWrite: rendered.projection
                    )
                }
            } catch let error as XMPStoreError where !strictEmbedding && members.contains(sidecar) && error.usesJPEGSidecarFallback {
                imageMetadata[deliveryJPEG.path] = CopyImageMetadataPlan(
                    issue: CopyMetadataIssue(reason: error.localizedDescription, isSkipped: true)
                )
            }
        }
        var kinds = Set<PhotoFile.Kind>()
        let capture = CopyDestinations.captureID(for: image)
        let sourceFolder = image.deletingLastPathComponent()
        for member in members {
            guard let kind = PhotoFile.Kind.from(extension: member.pathExtension), kinds.insert(kind).inserted,
                  member.deletingLastPathComponent() == sourceFolder,
                  CopyDestinations.captureID(for: member) == capture else {
                throw FileOperationError.invalidRecipe
            }
        }
        return CopyCaptureInput(sources: sources, members: members, imageStem: image.deletingPathExtension().lastPathComponent,
                                metadata: preparedMetadata, imageMetadata: imageMetadata, expectedNoSidecar: expectedNoSidecar,
                                sidecarWrite: sidecarWrite)
    }

    private func planCopyImageMetadata(
        _ projection: MetadataProjectionRecipe, for source: URL, metadataSources: CopyMetadataSources
    ) -> CopyImageMetadataPlan? {
        guard !projection.isEmpty else { return nil }
        let ext = source.pathExtension
        guard let kind = PhotoFile.Kind.from(extension: ext), MetadataEmbeddingFormat(fileExtension: ext, kind: kind) != nil else {
            return CopyImageMetadataPlan(issue: CopyMetadataIssue(reason: "Embedded metadata is unavailable for this format.", isSkipped: true))
        }
        return CopyImageMetadataPlan(prepared: PreparedCopyImageMetadata(metadataSources: metadataSources, projection: projection))
    }

    private func appendCopyFiles(
        _ input: CopyCaptureInput, names: [String], group: Int, role: FileJobRole, at destination: URL,
        identity: FileIdentity, volumeUUID: String?, metadata: PreparedCopyMetadata?, items: inout [FileJobItem]
    ) {
        for ((source, version), leaf) in zip(input.sources, names) {
            let embedded = input.imageMetadata[source]
            items.append(FileJobItem(
                id: UUID(), group: group, source: source,
                destination: destination.appendingPathComponent(leaf, isDirectory: false), role: role,
                sourceVersion: version, folderIdentity: identity, volumeUUID: volumeUUID,
                copyImageMetadata: embedded?.prepared, metadataIssue: embedded?.issue,
                expectedNoSidecar: input.expectedNoSidecar
            ))
        }
        if let metadata, let leaf = names.last {
            items.append(FileJobItem(
                id: UUID(), group: group, source: metadata.sidecarVersion == nil ? metadata.image : metadata.sidecar,
                destination: destination.appendingPathComponent(leaf, isDirectory: false), role: role,
                sourceVersion: metadata.sidecarVersion ?? metadata.imageVersion,
                folderIdentity: identity, volumeUUID: volumeUUID, copyMetadata: metadata
            ))
        }
    }

    private static func copyNames(for members: [URL], stem: String?) throws -> [String] {
        guard let stem else { return members.map(\.lastPathComponent) }
        guard validCopyLeaf(stem) else { throw FileOperationError.invalidRecipe }
        return try members.map { file in
            let leaf = stem + "." + file.pathExtension
            guard validCopyLeaf(leaf) else { throw FileOperationError.invalidRecipe }
            return leaf
        }
    }

    private func uniqueCopyNames(
        for members: [URL], stem: String, extensionBytes: Int, checking names: PhotoCopyNameIndex
    ) throws -> [String] {
        var number = 2
        while true {
            try Task.checkCancellation()
            let candidate = try numberedCopyNames(for: members, stem: stem, extensionBytes: extensionBytes, number: number)
            if try names.conflict(candidate) == nil { return candidate }
            number += 1
        }
    }

    private func numberedCopyNames(for members: [URL], stem: String, extensionBytes: Int, number: Int) throws -> [String] {
        let digits = String(number)
        let prefix = numberedCopyPrefix(stem, extensionBytes: extensionBytes, digitCount: digits.utf8.count)
        return try Self.copyNames(for: members, stem: prefix + "_" + digits)
    }

    private func finderCopyNames(for destinations: [URL], checking names: PhotoCopyNameIndex) throws -> [String] {
        guard let anchor = destinations.first(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else {
            throw FileOperationError.invalidRecipe
        }
        let stem = anchor.deletingPathExtension().lastPathComponent
        let extensionBytes = destinations.map { $0.pathExtension.utf8.count }.max() ?? 0
        var number = 1
        while true {
            try Task.checkCancellation()
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let prefix = copyStemPrefix(stem, extensionBytes: extensionBytes, suffixBytes: suffix.utf8.count)
            let leaves = try Self.copyNames(for: destinations, stem: prefix + suffix)
            if try names.conflict(leaves) == nil { return leaves }
            number += 1
        }
    }

    private static func validCopyLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
            && !name.utf8.contains(0) && name.utf8.count <= Int(NAME_MAX)
    }

    private func resolveCopyPath(_ url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent, isDirectory: false)
    }

    private func runCopies(
        _ indexes: [Int], in job: inout FileJob, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter, stopOnFailure: Bool, publishedCompletions: inout [VerifiedCopyCompletion],
        nextInput: FileJobItem?
    ) throws {
        var writers: [Int: CopyWriter] = [:]
        defer {
            if stopOnFailure {
                for index in indexes {
                    guard let writer = writers[index] else { continue }
                    do {
                        try writer.removeUnpublishedStage()
                        job.items[index].unpublishedStageCleaned = true
                    } catch {
                        job.items[index].stageCleanupIssue = "Couldn’t remove the temporary copy. \(error.localizedDescription)"
                    }
                    do {
                        try journal.update(job.items[index], jobID: job.id)
                    } catch {
                        let message = "Couldn’t save the temporary-copy cleanup in the transfer journal. \(error.localizedDescription)"
                        let cleanup = job.items[index].stageCleanupIssue
                        job.items[index].stageCleanupIssue = [cleanup, message].compactMap { $0 }.joined(separator: " ")
                    }
                    if job.items[index].stageCleanupIssue != nil {
                        reporter.reportCleanupIssue(job, at: index)
                    }
                }
            }
        }
        for index in indexes where job.items[index].status != .complete {
            try Task.checkCancellation()
            do {
                let folder = try validatedDirectory(for: job.items[index])
                if try reconcileCopy(index, in: &job, folder: folder, captures: &captures, reporter: &reporter) { continue }
                try job.items[index].checkExpectedSidecarAbsence()

                if job.items[index].stageIdentity == nil, try folder.contains(job.items[index].stageName) {
                    // A previous process may have stopped before recording the file it created.
                    // Leave the unowned path untouched and reserve a different staging name.
                    job.items[index].stageToken = UUID()
                    try journal.update(job.items[index], jobID: job.id)
                }
                let item = job.items[index]
                let writer = try CopyWriter(folder: folder, item: item)
                writers[index] = writer
                job.items[index].stageIdentity = writer.identity
                job.items[index].stageVerified = false
                job.items[index].unpublishedStageCleaned = nil
                job.items[index].stageCleanupIssue = nil
                job.items[index].status = .pending
                job.items[index].error = nil
                job.items[index].failure = nil
                try journal.update(job.items[index], jobID: job.id)
                if item.status == .failed {
                    reporter.record(job, at: index, previousStatus: item.status, reportLegacy: false)
                }
            } catch {
                try recordFailure(error, stage: .openDestination, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                if stopOnFailure { return }
            }
        }
        guard let firstIndex = indexes.first, !writers.isEmpty else { return }

        let sourceItem = job.items[firstIndex]
        let digest: String
        let revalidatesProjectedImage: Bool
        let metadataIssue: CopyMetadataIssue?
        let streamedSonyEdit: SonyARWXMPLayout.Edit?
        do {
            let sibling: FileJobItem? = stopOnFailure ? nil : indexes.first(where: {
                job.items[$0].status == .complete && job.items[$0].verifiedSHA256 != nil
            }).map { job.items[$0] }
            var rendered: RenderedCopyMetadata
            var canReadOriginal: Bool
            let sonySource: ReadFile?
            if job.isIngest, sourceItem.streamsSonyProjection,
               !indexes.contains(where: { job.items[$0].verifiedSHA256 != nil }) {
                let input = try ReadFile(url: sourceItem.source)
                guard input.version == sourceItem.sourceVersion else { throw FileOperationError.changed(sourceItem.source) }
                sonySource = input
            } else {
                sonySource = nil
            }
            do {
                rendered = try sourceItem.renderTransformedCopy(streamingFrom: sonySource)
                canReadOriginal = sourceItem.copyMetadata == nil
            } catch {
                if error is CancellationError || sibling == nil { throw error }
                rendered = RenderedCopyMetadata()
                canReadOriginal = false
            }
            var generatedDigest = rendered.bytes.map {
                sourceItem.copyMetadata?.plannedDigest ?? PreparedCopyMetadata.digest($0)
            }
            if sourceItem.copyImageMetadata != nil, let sibling, generatedDigest != sibling.verifiedSHA256 {
                // Once a destination verifies, any later backup must use its exact bytes and record the same skip.
                rendered = RenderedCopyMetadata(issue: sibling.metadataIssue)
                generatedDigest = nil
                canReadOriginal = sibling.metadataIssue?.isSkipped == true
            }
            streamedSonyEdit = rendered.sonyEdit
            if let bytes = rendered.bytes, let generatedDigest {
                revalidatesProjectedImage = sourceItem.copyImageMetadata != nil
                metadataIssue = rendered.issue
                for index in indexes {
                    try Task.checkCancellation()
                    guard let writer = writers[index] else { continue }
                    do {
                        try bytes.withUnsafeBytes { try writer.write($0) }
                    } catch {
                        if stopOnFailure { throw CopyWriteFailure(index: index, error: error) }
                        writers[index] = nil
                        try recordFailure(error, stage: .writeCopy, at: index, in: &job, reporter: &reporter)
                    }
                }
                digest = generatedDigest
            } else {
                let source: ReadFile
                let requiredDigest: String?
                if stopOnFailure || sonySource != nil, canReadOriginal {
                    source = try sonySource ?? ReadFile(url: sourceItem.source)
                    guard source.version == sourceItem.sourceVersion else { throw FileOperationError.changed(sourceItem.source) }
                    requiredDigest = sonySource == nil ? indexes.compactMap { job.items[$0].verifiedSHA256 }.first
                        : sourceItem.copyImageMetadata?.strictProjection?.digest
                    revalidatesProjectedImage = sourceItem.copyImageMetadata != nil
                    metadataIssue = rendered.issue
                } else if canReadOriginal, let original = try? ReadFile(url: sourceItem.source),
                   original.version == sourceItem.sourceVersion {
                    source = original
                    requiredDigest = indexes.compactMap { job.items[$0].verifiedSHA256 }.first
                    revalidatesProjectedImage = sourceItem.copyImageMetadata != nil && sibling == nil
                    metadataIssue = rendered.issue
                } else if let existing = sibling {
                    source = try ReadFile(url: existing.destination)
                    requiredDigest = existing.verifiedSHA256
                    revalidatesProjectedImage = false
                    metadataIssue = existing.metadataIssue
                } else {
                    throw FileOperationError.changed(sourceItem.source)
                }
                var failures: [Int: FileOperationError] = [:]
                let orderedWriters = indexes.compactMap { index in writers[index].map { (index, $0) } }
                digest = try source.consume(writers: orderedWriters, failures: &failures, stopOnFailure: stopOnFailure,
                                            overlapHashing: job.isIngest, sonyEdit: streamedSonyEdit)
                if let plannedDigest = sourceItem.copyMetadata?.plannedDigest, digest != plannedDigest {
                    throw FileOperationError.originalSourceRequired(sourceItem.source)
                }
                if let requiredDigest, digest != requiredDigest {
                    if source.url != sourceItem.source { throw FileOperationError.originalSourceRequired(sourceItem.source) }
                    throw FileOperationError.changed(source.url)
                }
                if source.url == sourceItem.source, try FileVersion.read(source.url) != sourceItem.sourceVersion {
                    throw FileOperationError.changed(source.url)
                }
                for (index, failure) in failures {
                    writers[index] = nil
                    try recordFailure(failure, stage: .writeCopy, at: index, in: &job, reporter: &reporter)
                }
                // Keep the source volume reading while the destination stages are synchronized and checked.
                if let nextInput, nextInput.status == .pending, nextInput.stageIdentity == nil, nextInput.reviewedCopyOutput == nil,
                   !nextInput.transformsCopy || nextInput.streamsSonyProjection, !Task.isCancelled, !writers.isEmpty,
                   writers.values.allSatisfy({ $0.folder.device != source.device }),
                   let next = try? ReadFile(url: nextInput.source), next.version == nextInput.sourceVersion,
                   next.device == source.device {
                    next.adviseReadAhead()
                }
            }
        } catch let failure as CopyWriteFailure {
            try recordFailure(failure.error, stage: .writeCopy, at: failure.index, in: &job, reporter: &reporter)
            return
        } catch {
            if error is CancellationError { throw error }
            for index in indexes where writers[index] != nil {
                try recordFailure(error, stage: .readSource, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                if stopOnFailure { return }
            }
            reporter.report(job)
            return
        }

        for index in indexes {
            guard let writer = writers[index] else { continue }
            try Task.checkCancellation()
            var stage = FileOperationFailure.Stage.writeCopy
            do {
                let synchronized = try writer.sync(modified: sourceItem.sourceVersion.modified)
                stage = .verifyCopy
                try fault(job.items[index], .afterStageSync)
                let staged = try ReadFile(folder: writer.folder, name: job.items[index].stageName)
                guard staged.version == synchronized,
                      sourceItem.copyMetadata?.plannedByteCount == nil || synchronized.byteCount == sourceItem.plannedCopyBytes,
                      try staged.consume(overlapHashing: job.isIngest) == digest else {
                    throw FileOperationError.unverified(job.items[index].destination)
                }
                if let streamedSonyEdit {
                    try streamedSonyEdit.verify(in: staged.metadataFile)
                    try XMPStore.checkSonyARWProjectionAllowed(at: sourceItem.source)
                }
                job.items[index].stageIdentity = synchronized.identity
                job.items[index].verifiedSHA256 = digest
                job.items[index].metadataIssue = metadataIssue
                if sourceItem.transformsCopy { job.items[index].verifiedOutputByteCount = synchronized.byteCount }
                job.items[index].stageVerified = true
                if job.isManagedBatch {
                    if let metadataIssue { throw FileOperationError.unavailable(sourceItem.source, metadataIssue.reason) }
                    job.items[index].batchStageVersion = staged.version
                    try journal.update(job.items[index], jobID: job.id)
                    writers[index] = nil
                    continue
                }
                try journal.update(job.items[index], jobID: job.id)
                stage = .publishCopy
                try publishCopy(index, in: &job, folder: writer.folder, verifiedVersion: staged.version,
                                captures: &captures, revalidateProjectedImage: revalidatesProjectedImage)
                if reporter.hasVerifiedPrimaryCapture {
                    // The verified-stage receipt already supports recovery from a published file.
                    publishedCompletions.append((index, digest))
                } else {
                    try markComplete(index, in: &job, reporter: &reporter)
                }
                writers[index] = nil
            } catch {
                try recordFailure(error, stage: stage, at: index, in: &job, reporter: &reporter)
                if stopOnFailure { return }
            }
        }
    }

    private func reconcileCopy(
        _ index: Int, in job: inout FileJob, folder: JobDirectory, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter
    ) throws -> Bool {
        let item = job.items[index]
        let outputName = item.destination.lastPathComponent
        if let reviewed = item.reviewedCopyOutput {
            try verifyReviewedCopy(index, reviewed: reviewed, in: job, folder: folder, captures: &captures)
            job.items[index].verifiedSHA256 = reviewed.digest
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }
        let existing = try folder.state(outputName)
        let replacement = try item.reviewedReplacement.map { expected in
            guard let existing else { throw FileOperationError.changed(item.destination) }
            return try FileVersion(state: existing, url: item.destination) == expected
        } ?? false
        if existing != nil, !replacement {
            guard item.stageVerified != false, let digest = item.verifiedSHA256, let identity = item.stageIdentity else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            let output = try ReadFile(folder: folder, name: outputName)
            guard output.version.identity == identity, try output.consume() == digest else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            try folder.sync()
            try captures.check(index, in: folder, job: job)
            guard try folder.version(outputName) == output.version else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            try trashReplacedCopy(item, in: folder)
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }

        if item.stageVerified != false, let digest = item.verifiedSHA256,
           let identity = item.stageIdentity, try folder.contains(item.stageName) {
            let staged = try ReadFile(folder: folder, name: item.stageName)
            guard staged.version.identity == identity, try staged.consume() == digest else {
                throw FileOperationError.unverified(item.destination)
            }
            try publishCopy(index, in: &job, folder: folder, verifiedVersion: staged.version, captures: &captures)
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }
        return false
    }

    private func verifyReviewedCopy(
        _ index: Int, reviewed: ReviewedCopyOutput, in job: FileJob, folder: JobDirectory,
        captures: inout DestinationCaptureIndex
    ) throws {
        let item = job.items[index]
        try item.checkPhotoCopySourceVersion()
        try captures.check(index, in: folder, job: job)
        guard try folder.version(item.destination.lastPathComponent) == reviewed.version else {
            throw FileOperationError.changed(item.destination)
        }
        try folder.checkPathIdentity()
    }

    private func finishReviewedCopies(
        _ verified: inout [VerifiedCopyCompletion], in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        guard !verified.isEmpty else { return }
        try Task.checkCancellation()
        try finishCopyCompletions(&verified, in: &job, reporter: &reporter)
    }

    private func finishCopyCompletions(
        _ verified: inout [VerifiedCopyCompletion], in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        guard !verified.isEmpty else { return }
        let completed = verified.map { index, digest in
            var item = job.items[index]
            item.status = .complete
            item.error = nil
            item.failure = nil
            item.verifiedSHA256 = digest
            return item
        }
        try journal.updateBatch(completed, jobID: job.id)
        for (verification, item) in zip(verified, completed) {
            let index = verification.index
            let previousStatus = job.items[index].status
            job.items[index] = item
            reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: true)
        }
        verified.removeAll(keepingCapacity: true)
    }

    private func publishCopy(
        _ index: Int, in job: inout FileJob, folder: JobDirectory, verifiedVersion: FileVersion,
        captures: inout DestinationCaptureIndex, revalidateProjectedImage: Bool = false
    ) throws {
        let item = job.items[index]
        try fault(item, .beforePublish)
        guard try folder.version(item.stageName) == verifiedVersion else {
            throw FileOperationError.unverified(item.destination)
        }
        let outputName = item.destination.lastPathComponent
        try captures.check(index, in: folder, job: job)
        if revalidateProjectedImage {
            do {
                try item.checkPhotoCopySourceVersion()
            } catch {
                // This stage failed source verification and must not be reused by recovery.
                job.items[index].stageVerified = false
                job.items[index].verifiedSHA256 = nil
                throw error
            }
        }
        try item.checkExpectedSidecarAbsence()
        if let replaced = item.reviewedReplacement {
            try item.checkPhotoCopySourceVersion()
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.destination, in: folder)
            try folder.exchange(item.stageName, verifiedVersion, with: outputName, replaced)
        } else {
            try folder.move(item.stageName, to: outputName, expectedSource: verifiedVersion.identity)
        }
        try folder.sync()
        try fault(item, .afterPublish)
        try captures.check(index, in: folder, job: job)
        guard try folder.version(outputName)?.matchesAfterRename(verifiedVersion) == true else {
            throw FileOperationError.unverified(item.destination)
        }
        try trashReplacedCopy(item, in: folder)
    }

    private func trashReplacedCopy(_ item: FileJobItem, in folder: JobDirectory) throws {
        guard let replaced = item.reviewedReplacement else { return }
        let archiveName = ".frame-review-replaced-\(item.id.uuidString)"
        let leaf = item.destination.lastPathComponent
        let stage = try folder.version(item.stageName)
        let priorArchive = try folder.openSubfolderIfPresent(archiveName)
        guard stage != nil || priorArchive != nil else { return }
        var previousFile = folder.url.appendingPathComponent(item.stageName)
        do {
            let archive = try priorArchive ?? folder.createSubfolder(archiveName)
            if let stage {
                guard stage.matchesAfterRename(replaced) else { throw FileOperationError.changed(previousFile) }
                try folder.move(item.stageName, to: leaf, expectedSource: replaced.identity, in: archive)
                previousFile = archive.url.appendingPathComponent(leaf)
                try folder.sync()
                try archive.sync()
            } else {
                previousFile = archive.url.appendingPathComponent(leaf)
            }
            if let archived = try archive.version(leaf) {
                guard archived.matchesAfterRename(replaced) else { throw FileOperationError.changed(previousFile) }
                try archive.checkPathIdentity()
                try FileManager.default.trashItem(at: previousFile, resultingItemURL: nil)
            }
            folder.removeEmptySubfolder(archiveName, identity: archive.identity)
        } catch {
            throw FileOperationError.unavailable(item.destination, "The earlier version may be at \(previousFile.path). \(error.localizedDescription)")
        }
    }

    private func runRenames(
        _ indexes: [Int], in job: inout FileJob, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter, captureOneCatalogs: inout [URL: Bool]
    ) throws {
        // Validate every remaining companion before moving any member of its group.
        let pending = indexes.filter { job.items[$0].status != .complete }
        var work: [(Int, JobDirectory)] = []
        var checkedSourceStems: Set<String> = []
        var checkedStems: Set<String> = []
        do {
            try checkCaptureOneProtectionAvailable()
            for index in pending {
                let item = job.items[index]
                let folder = try validatedDirectory(for: item)
                try folder.checkCaptureOneSettings()
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                let stem = PhotoLibrary.captureID(for: item.destination, caseSensitive: folder.caseSensitive)
                let old = try folder.version(from, distinctFrom: to)
                let new = from == to ? old : try folder.version(to, distinctFrom: from)
                if from != to, checkedSourceStems.insert(
                    PhotoLibrary.captureID(for: item.source, caseSensitive: folder.caseSensitive)
                ).inserted {
                    try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                }
                if old == nil, let new, new.matchesAfterRename(item.sourceVersion) {
                    guard item.matchesPublishedRename(new) else { throw FileOperationError.changed(item.destination) }
                    try folder.sync()
                    try captures.check(index, in: folder, job: job)
                    guard try folder.version(to, distinctFrom: from) == new else { throw FileOperationError.changed(item.destination) }
                    checkedStems.insert(stem)
                    try markComplete(index, in: &job, reporter: &reporter, reportLegacy: false)
                    continue
                }
                if checkedStems.insert(stem).inserted {
                    try captures.check(index, in: folder, job: job)
                }
                guard old == item.sourceVersion else { throw FileOperationError.changed(item.source) }
                if from == to {
                    guard try folder.version(from) == old else { throw FileOperationError.changed(item.source) }
                    try markComplete(index, in: &job, reporter: &reporter, reportLegacy: false)
                    continue
                }
                guard new == nil else { throw FileOperationError.duplicateDestination(item.destination) }
                try checkCaptureOneSource(item.source, in: folder)
                let hasCatalog: Bool
                if let checked = captureOneCatalogs[folder.url] {
                    hasCatalog = checked
                } else {
                    hasCatalog = try folder.containsCaptureOneCatalog()
                    captureOneCatalogs[folder.url] = hasCatalog
                }
                if hasCatalog { throw FileOperationError.dirtyCaptureOneFolder(folder.url) }
                work.append((index, folder))
            }
        } catch {
            for index in pending where job.items[index].status != .complete {
                try recordFailure(error, stage: .plan, at: index, in: &job, reporter: &reporter, reportLegacy: false)
            }
            return
        }

        for (index, folder) in work {
            try Task.checkCancellation()
            let item = job.items[index]
            do {
                try fault(item, .beforePublish)
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                guard try folder.version(from, distinctFrom: to) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                try captures.check(index, in: folder, job: job)
                try folder.move(from, to: to, expectedSource: item.sourceVersion.identity)
                try folder.sync()
                if item.reviewHistoryReplay == true || job.isManagedBatch {
                    guard let published = try folder.version(to, distinctFrom: from), published.matchesAfterRename(item.sourceVersion) else {
                        throw FileOperationError.unverified(item.destination)
                    }
                    // Pin the exact revision before another member can move or the failure is reported.
                    job.items[index].publishedRenameVersion = published
                    try journal.update(job.items[index], jobID: job.id)
                }
                try fault(item, .afterPublish)
                try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                try captures.check(index, in: folder, job: job)
                guard let published = try folder.version(to, distinctFrom: from), job.items[index].matchesPublishedRename(published) else {
                    throw FileOperationError.unverified(item.destination)
                }
                try markComplete(index, in: &job, reporter: &reporter)
            } catch {
                try recordFailure(error, stage: .rename, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                // Stop the group here. The enclosing batch reverses any published members.
                break
            }
        }
    }

    private func checkRenameSource(_ item: FileJobItem, indexes: [Int], in job: FileJob, folder: JobDirectory) throws {
        let leaf = item.source.lastPathComponent
        guard let stem = folder.captureStem(leaf) else { return }

        func checkCandidate(_ candidate: String) throws {
            guard let state = try folder.regularState(candidate) else { return }
            let url = folder.url.appendingPathComponent(candidate)
            guard let planned = indexes.lazy.map({ job.items[$0] }).first(where: {
                $0.source.deletingLastPathComponent().path == folder.url.path &&
                    folder.matches(candidate, $0.source.lastPathComponent)
            }) else {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: url)
            }
            let from = planned.source.lastPathComponent
            let to = planned.destination.lastPathComponent
            if from != to, folder.matches(from, to), try folder.version(from, distinctFrom: to) == nil,
               let moved = try folder.version(to, distinctFrom: from), planned.matchesPublishedRename(moved) { return }
            if try FileVersion(state: state, url: url) == planned.sourceVersion { return }
            if planned.source != planned.destination,
               let published = try folder.regularState(planned.destination.lastPathComponent),
               try FileVersion(state: published, url: planned.destination).matchesAfterRename(planned.sourceVersion) {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: url)
            }
            throw FileOperationError.changed(planned.source)
        }

        try checkCandidate(leaf)
        try folder.forEachOtherCompanion(of: leaf, stem: stem, checkCandidate)
    }

    private func validatedDirectory(for item: FileJobItem) throws -> JobDirectory {
        let url = item.destination.deletingLastPathComponent()
        let folder = try JobDirectory(url: url, writable: true)
        guard folder.identity == item.folderIdentity, folder.volumeUUID == item.volumeUUID else {
            throw FileOperationError.changed(url)
        }
        return folder
    }

    private func validatedCopyDirectory(for item: FileJobItem, using directories: inout [URL: JobDirectory]) throws -> JobDirectory {
        let url = item.destination.deletingLastPathComponent()
        if let folder = directories[url] {
            guard folder.identity == item.folderIdentity, folder.volumeUUID == item.volumeUUID else {
                throw FileOperationError.changed(url)
            }
            do {
                try folder.checkPathIdentity()
                try folder.checkWritableMount()
                return folder
            } catch {
                directories[url] = nil
            }
        }

        let folder = try validatedDirectory(for: item)
        if directories.count == 8 { directories.removeAll(keepingCapacity: true) }
        directories[url] = folder
        return folder
    }

    private func markComplete(
        _ index: Int, in job: inout FileJob, reporter: inout ProgressReporter, reportLegacy: Bool = true
    ) throws {
        let previousStatus = job.items[index].status
        job.items[index].status = .complete
        job.items[index].error = nil
        job.items[index].failure = nil
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: reportLegacy)
    }

    private func recordFailure(
        _ error: any Error, stage: FileOperationFailure.Stage, at index: Int, in job: inout FileJob, reporter: inout ProgressReporter,
        reportLegacy: Bool = true
    ) throws {
        if error is CancellationError { throw error }
        if let operationError = error as? FileOperationError, case .journal = operationError { throw error }
        let previousStatus = job.items[index].status
        job.items[index].status = .failed
        job.items[index].error = error.localizedDescription
        job.items[index].failure = FileOperationFailure(stage: stage, error: error)
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: reportLegacy)
    }
}

private struct DestinationName: Hashable {
    let directory: URL
    let foldedLeaf: String
}

private struct CopyCaptureInput {
    let sources: [(URL, FileVersion)]
    let members: [URL]
    let imageStem: String
    let metadata: PreparedCopyMetadata?
    let imageMetadata: [URL: CopyImageMetadataPlan]
    let expectedNoSidecar: URL?
    var sidecarWrite: MetadataProjectionRecipe? = nil

    func stem(for requested: String?, caseSensitive: Bool) -> String? {
        Self.stem(for: requested, members: members, imageStem: imageStem, caseSensitive: caseSensitive)
    }

    static func stem(for requested: String?, members: [URL], imageStem: String, caseSensitive: Bool) -> String? {
        if let requested { return requested }
        // Keep a pair together when output distinguishes source stem case aliases.
        if caseSensitive, members.contains(where: { $0.deletingPathExtension().lastPathComponent != imageStem }) {
            return imageStem
        }
        return nil
    }
}

private struct CopyImageMetadataPlan {
    var prepared: PreparedCopyImageMetadata?
    var issue: CopyMetadataIssue?
    var savedWrite: MetadataProjectionRecipe?
}

private enum CopyInputKey: Hashable {
    case original(URL)
    case templatedSidecar(Int)
}

fileprivate struct IngestTargetTree: Sendable {
    struct Node: Sendable {
        let url: URL
        let identity: FileIdentity?
        let parent: Int?
    }

    private struct Child: Hashable, Sendable {
        let parent: Int
        let name: String
    }

    let role: FileJobRole
    let root: URL
    let rootIdentity: FileIdentity
    let volumeUUID: String?
    let caseSensitive: Bool
    private(set) var nodes: [Node]
    private var requestedChildren: [Child: Int] = [:]
    private var destinationChildren: [Child: Int] = [:]

    init(role: FileJobRole, root: JobDirectory) {
        self.role = role
        self.root = root.url
        rootIdentity = root.identity
        volumeUUID = root.volumeUUID
        caseSensitive = root.caseSensitive
        nodes = [Node(url: root.url, identity: root.identity, parent: nil)]
    }

    mutating func resolve(_ components: [String]) throws -> Node {
        var index = 0
        for name in components {
            let request = Child(parent: index, name: name)
            if let existing = requestedChildren[request] {
                index = existing
                continue
            }
            let parent = nodes[index]
            let folder = try openIfPlanned(parent)?.openSubfolderIfPresent(name)
            let url = folder?.url ?? parent.url.appendingPathComponent(name, isDirectory: true)
            let destination = Child(
                parent: index,
                name: PhotoLibrary.identifierComponent(url.lastPathComponent, caseSensitive: caseSensitive)
            )
            if let existing = destinationChildren[destination] {
                let planned = nodes[existing]
                guard let folder, planned.identity == folder.identity, planned.url.path == folder.url.path else {
                    throw FileOperationError.duplicateDestination(url)
                }
                // Different requested spellings may share an existing, verified APFS directory.
                requestedChildren[request] = existing
                index = existing
                continue
            }
            requestedChildren[request] = nodes.count
            destinationChildren[destination] = nodes.count
            nodes.append(Node(url: url, identity: folder?.identity, parent: index))
            index = nodes.count - 1
        }
        return nodes[index]
    }

    func openIfPlanned(_ node: Node) throws -> JobDirectory? {
        guard let identity = node.identity else { return nil }
        return try open(node.url, expected: identity)
    }

    func revalidate() throws {
        for node in nodes {
            try Task.checkCancellation()
            guard let parent = node.parent else {
                _ = try open(root, expected: rootIdentity)
                continue
            }
            guard let folder = try openIfPlanned(nodes[parent]) else { continue }
            let child = try folder.openSubfolderIfPresent(node.url.lastPathComponent)
            guard child?.identity == node.identity, child == nil || child?.url.path == node.url.path else {
                throw FileOperationError.changed(node.url)
            }
        }
    }

    func materialize(in folders: inout [String: FileIdentity], created: inout [CreatedIngestFolder]) throws {
        for node in nodes {
            try Task.checkCancellation()
            guard let parent = node.parent else {
                folders[root.path] = try open(root, expected: rootIdentity).identity
                continue
            }
            let parentURL = nodes[parent].url
            guard let expected = folders[parentURL.path] else { throw FileOperationError.changed(parentURL) }
            let folder = try open(parentURL, expected: expected)
            let name = node.url.lastPathComponent
            if let identity = node.identity {
                guard let existing = try folder.openSubfolderIfPresent(name),
                      existing.identity == identity, existing.url.path == node.url.path else {
                    throw FileOperationError.changed(node.url)
                }
                folders[node.url.path] = existing.identity
            } else {
                let new = try folder.createSubfolder(name)
                folders[node.url.path] = new.identity
                created.append(CreatedIngestFolder(parent: parentURL, parentIdentity: expected, name: name, identity: new.identity))
            }
        }
    }

    private func open(_ url: URL, expected: FileIdentity) throws -> JobDirectory {
        let folder = try JobDirectory(url: url, writable: true)
        guard folder.url.path == url.path, folder.identity == expected, folder.volumeUUID == volumeUUID else {
            throw FileOperationError.changed(url)
        }
        return folder
    }
}

private struct CreatedIngestFolder {
    let parent: URL
    let parentIdentity: FileIdentity
    let name: String
    let identity: FileIdentity

    func removeIfEmpty() {
        guard let folder = try? JobDirectory(url: parent, writable: true), folder.url.path == parent.path,
              folder.identity == parentIdentity else { return }
        folder.removeEmptySubfolder(name, identity: identity)
    }
}

private func numberedCopyPrefix(_ stem: String, extensionBytes: Int, digitCount: Int) -> String {
    copyStemPrefix(stem, extensionBytes: extensionBytes, suffixBytes: 1 + digitCount)
}

private func copyStemPrefix(_ stem: String, extensionBytes: Int, suffixBytes: Int) -> String {
    let available = Int(NAME_MAX) - extensionBytes - 1 - suffixBytes
    var prefix = stem
    while prefix.utf8.count > available, !prefix.isEmpty { prefix.removeLast() }
    return prefix
}

private struct PhotoCopyNameIndex {
    private let output: JobDirectory?
    private let destination: URL
    private let caseSensitive: Bool
    private var existingCompanions: [String: [String]] = [:]
    private var existingNumbersByPrefix: [String: [Int]] = [:]
    private var reservedLeaves: Set<String>
    private var reservedCompanions: [String: URL] = [:]

    init(output: JobDirectory?, destination: URL, caseSensitive: Bool, reservedLeaves: Set<String> = []) throws {
        self.output = output
        self.destination = destination
        self.caseSensitive = output?.caseSensitive ?? caseSensitive
        self.reservedLeaves = reservedLeaves
        if let output {
            try output.forEachLeaf { name in
                try Task.checkCancellation()
                if let stem = output.captureStem(name) { existingCompanions[stem, default: []].append(name) }
            }
            for stem in existingCompanions.keys {
                try Task.checkCancellation()
                guard let separator = stem.lastIndex(of: "_") else { continue }
                let suffix = stem[stem.index(after: separator)...]
                guard let number = Int(suffix), number >= 2, String(number) == String(suffix) else { continue }
                existingNumbersByPrefix[String(stem[..<separator]), default: []].append(number)
            }
        }
    }

    func existingSuffixNumbers(for stem: String, extensionBytes: Int) -> [Int] {
        guard !existingNumbersByPrefix.isEmpty else { return [] }
        let maxDigits = String(Int.max).utf8.count
        if stem.utf8.count <= Int(NAME_MAX) - extensionBytes - 2 - maxDigits {
            let key = PhotoLibrary.identifierComponent(stem, caseSensitive: caseSensitive)
            return existingNumbersByPrefix[key, default: []].sorted()
        }
        var prefixes = Set<String>()
        var numbers = Set<Int>()
        for digitCount in 1...maxDigits {
            let prefix = numberedCopyPrefix(stem, extensionBytes: extensionBytes, digitCount: digitCount)
            let key = PhotoLibrary.identifierComponent(prefix, caseSensitive: caseSensitive)
            if prefixes.insert(key).inserted {
                numbers.formUnion(existingNumbersByPrefix[key, default: []])
            }
        }
        return numbers.sorted()
    }

    func conflict(_ leaves: [String], allowsMatchingLeaves: Bool = false) throws -> FileOperationError? {
        let matchingLeaves = allowsMatchingLeaves ? Set(leaves.map {
            PhotoLibrary.identifierComponent($0, caseSensitive: caseSensitive)
        }) : []
        for leaf in leaves {
            let target = destination.appendingPathComponent(leaf)
            if reservedLeaves.contains(folded(leaf)) { return .duplicateDestination(target) }
            if !allowsMatchingLeaves, let output, try output.contains(leaf) { return .duplicateDestination(target) }
            guard let stem = stem(for: leaf) else { continue }
            if let existing = reservedCompanions[stem] {
                return .companionDestinationConflict(destination: target, existing: existing)
            }
            if let output, let candidates = existingCompanions[stem] {
                for candidate in candidates where !matchingLeaves.contains(output.normalizedName(candidate)) {
                    if try output.regularState(candidate) != nil {
                        return .companionDestinationConflict(
                            destination: target, existing: output.url.appendingPathComponent(candidate)
                        )
                    }
                }
            }
        }
        return nil
    }

    mutating func reserve(_ leaves: [String]) {
        for leaf in leaves {
            reservedLeaves.insert(folded(leaf))
            if let stem = stem(for: leaf) { reservedCompanions[stem] = destination.appendingPathComponent(leaf) }
        }
    }

    private func folded(_ leaf: String) -> String {
        PhotoLibrary.identifierComponent(leaf, caseSensitive: false).precomposedStringWithCanonicalMapping
    }

    private func stem(for leaf: String) -> String? {
        JobDirectory.captureStem(leaf, caseSensitive: caseSensitive)
    }
}

private struct DestinationCaptureIndex {
    private let byDirectory: [String: [Int]]
    private var byStem: [String: [String: [Int]]] = [:]
    private var checkedGroups: Set<Int> = []

    var directories: Dictionary<String, [Int]>.Keys { byDirectory.keys }

    init(items: [FileJobItem]) {
        byDirectory = Dictionary(grouping: items.indices) { items[$0].destination.deletingLastPathComponent().path }
    }

    private mutating func groups(
        at path: String, in folder: JobDirectory, items: [FileJobItem], checkingCancellation: Bool = false
    ) throws -> [String: [Int]] {
        if let groups = byStem[path] { return groups }
        var groups: [String: [Int]] = [:]
        for index in byDirectory[path, default: []] {
            if checkingCancellation { try Task.checkCancellation() }
            if let stem = folder.captureStem(items[index].destination.lastPathComponent) {
                groups[stem, default: []].append(index)
            }
        }
        byStem[path] = groups
        return groups
    }

    mutating func checkPlan(in folder: JobDirectory, kind: FileJobKind, items: [FileJobItem]) throws {
        let groups = try groups(at: folder.url.path, in: folder, items: items, checkingCancellation: true)
        let sourceGroups = kind == .rename ? try renameSources(in: folder, items: items) : [:]
        guard !groups.isEmpty || !sourceGroups.isEmpty else { return }
        for group in groups.values {
            try Task.checkCancellation()
            try checkGroup(group, items: items)
        }
        try folder.forEachLeaf { leaf in
            try Task.checkCancellation()
            guard let stem = folder.captureStem(leaf), groups[stem] != nil || sourceGroups[stem] != nil,
                  try folder.regularState(leaf) != nil else { return }
            if let source = sourceGroups[stem], !source.leaves.contains(folder.normalizedName(leaf)) {
                throw FileOperationError.unplannedSourceCompanion(
                    source: source.representative, existing: folder.url.appendingPathComponent(leaf)
                )
            }
            guard let group = groups[stem], let first = group.first else { return }
            if kind == .rename, isUnchanged(group, items: items) || group.contains(where: {
                let item = items[$0]
                return folder.matches(item.source.lastPathComponent, item.destination.lastPathComponent)
                    && folder.matches(leaf, item.source.lastPathComponent)
            }) { return }
            if kind == .copy, let owner = group.first(where: { folder.matches(leaf, items[$0].destination.lastPathComponent) }),
               let reviewed = items[owner].reviewedCopyOutput?.version ?? items[owner].reviewedReplacement,
               try folder.version(leaf) == reviewed { return }
            throw FileOperationError.companionDestinationConflict(
                destination: items[first].destination, existing: folder.url.appendingPathComponent(leaf)
            )
        }
    }

    private func renameSources(in folder: JobDirectory, items: [FileJobItem])
        throws -> [String: (representative: URL, leaves: Set<String>)] {
        var byStem: [String: [FileJobItem]] = [:]
        for index in byDirectory[folder.url.path, default: []] {
            try Task.checkCancellation()
            let item = items[index]
            if let stem = folder.captureStem(item.source.lastPathComponent) { byStem[stem, default: []].append(item) }
        }
        return try byStem.compactMapValues { members in
            try Task.checkCancellation()
            guard let moving = members.first(where: { $0.source != $0.destination }) else { return nil }
            let leaves = members.lazy.filter { $0.group == moving.group }.map {
                folder.normalizedName($0.source.lastPathComponent)
            }
            return (moving.source, Set(leaves))
        }
    }

    mutating func check(_ index: Int, in folder: JobDirectory, job: FileJob) throws {
        let item = job.items[index]
        let leaf = item.destination.lastPathComponent
        guard let stem = folder.captureStem(leaf) else { return }
        let path = item.destination.deletingLastPathComponent().path
        guard let group = try groups(at: path, in: folder, items: job.items)[stem] else {
            throw FileOperationError.changed(folder.url)
        }
        try checkGroup(group, items: job.items)
        if job.kind == .rename, isUnchanged(group, items: job.items) { return }
        for index in group {
            let member = job.items[index]
            if let reviewed = member.reviewedCopyOutput {
                try member.checkPhotoCopySourceVersion()
                guard try folder.version(member.destination.lastPathComponent) == reviewed.version else {
                    throw FileOperationError.changed(member.destination)
                }
            } else if let replaced = member.reviewedReplacement {
                guard let current = try folder.version(member.destination.lastPathComponent),
                      member.matchesPublishedCopy(current) || (member.status != .complete && current == replaced) else {
                    throw FileOperationError.changed(member.destination)
                }
            }
        }
        func checkCandidate(_ candidate: String) throws {
            guard let state = try folder.regularState(candidate) else { return }
            if let owner = group.first(where: { folder.matches(candidate, job.items[$0].destination.lastPathComponent) }) {
                let expected = job.items[owner]
                let version = try FileVersion(state: state, url: expected.destination)
                if job.kind == .rename {
                    if version.matchesAfterRename(expected.sourceVersion) { return }
                } else if let reviewed = expected.reviewedCopyOutput {
                    if version == reviewed.version { return }
                } else if expected.matchesPublishedCopy(version) || (expected.status != .complete && version == expected.reviewedReplacement) {
                    return
                }
            }
            throw FileOperationError.companionDestinationConflict(
                destination: item.destination, existing: folder.url.appendingPathComponent(candidate)
            )
        }

        try folder.forEachOtherCompanion(of: leaf, stem: stem, checkCandidate)
    }

    private func isUnchanged(_ group: [Int], items: [FileJobItem]) -> Bool {
        group.allSatisfy { items[$0].source.path == items[$0].destination.path }
    }

    private mutating func checkGroup(_ group: [Int], items: [FileJobItem]) throws {
        guard group.count > 1, let first = group.first, !checkedGroups.contains(first) else { return }
        var kinds: [PhotoFile.Kind: URL] = [:]
        for index in group {
            let item = items[index]
            guard item.group == items[first].group,
                  let kind = PhotoFile.Kind.from(extension: item.destination.pathExtension) else {
                throw FileOperationError.companionDestinationConflict(
                    destination: item.destination, existing: items[first].destination
                )
            }
            if let existing = kinds.updateValue(item.destination, forKey: kind) {
                throw FileOperationError.companionDestinationConflict(destination: item.destination, existing: existing)
            }
        }
        checkedGroups.insert(first)
    }
}

private struct CopyDestinationIndex {
    private struct Key: Hashable {
        let role: FileJobRole
        let group: Int
    }

    private struct Group {
        let role: FileJobRole
        let directory: URL
        var remaining = 0
        var hasPrimaryImage = false
        var captureIDs: Set<String> = []
    }

    private let itemGroups: [Int]
    private var groups: [Group]
    private var waitingReferences: [String: Int] = [:]
    private var firstVerifiedPrimaryGroup: Int?
    private var primaryImageDirectories: [String: URL] = [:]
    private var verifiedPrimaryDirectories: Set<URL> = []
    private var newlyVerifiedPrimaryDirectories: [URL] = []
    private let primaryTotal: Int
    private let backupTotal: Int
    private var primaryCompleted = 0
    private var backupCompleted = 0

    init(job: FileJob, tracksReservations: Bool) {
        var groupIndexes: [Key: Int] = [:]
        var itemGroups: [Int] = []
        var groups: [Group] = []
        var primaryTotal = 0
        var backupTotal = 0
        itemGroups.reserveCapacity(job.items.count)
        for item in job.items {
            let key = Key(role: item.role, group: item.group)
            let index = groupIndexes[key] ?? groups.count
            if index == groups.count {
                groupIndexes[key] = index
                groups.append(Group(role: item.role, directory: item.destination.deletingLastPathComponent()))
            }
            if item.role == .primary { primaryTotal += 1 }
            if item.role == .backup { backupTotal += 1 }
            itemGroups.append(index)
            if tracksReservations, item.role == .primary,
               PhotoFile.Kind.from(extension: item.destination.pathExtension)?.isImage == true {
                groups[index].hasPrimaryImage = true
                primaryImageDirectories[CopyDestinations.captureID(for: item.destination)] = groups[index].directory
            }
            if item.status == .complete {
                if item.role == .primary { primaryCompleted += 1 }
                if item.role == .backup { backupCompleted += 1 }
            } else {
                groups[index].remaining += 1
            }
        }
        if tracksReservations {
            for (index, item) in job.items.enumerated() where groups[itemGroups[index]].remaining > 0 {
                // A completed companion is still protected by its waiting group.
                groups[itemGroups[index]].captureIDs.insert(CopyDestinations.captureID(for: item.destination))
            }
            for group in groups {
                for captureID in group.captureIDs { waitingReferences[captureID, default: 0] += 1 }
            }
        }
        self.itemGroups = itemGroups
        self.groups = groups
        firstVerifiedPrimaryGroup = groups.firstIndex { $0.role == .primary && $0.remaining == 0 }
        self.primaryTotal = primaryTotal
        self.backupTotal = backupTotal
        for (index, item) in job.items.enumerated() where groups[itemGroups[index]].remaining == 0 {
            let id = CopyDestinations.captureID(for: item.destination)
            if waitingReferences[id] == nil { recordVerifiedPrimaryDirectory(for: id) }
        }
    }

    var waitingCaptureIDs: Set<String> { Set(waitingReferences.keys) }
    var verifiedPrimaryDirectory: URL? { firstVerifiedPrimaryGroup.map { groups[$0].directory } }
    var primary: TransferFileProgress { .init(completed: primaryCompleted, total: primaryTotal) }
    var backup: TransferFileProgress { .init(completed: backupCompleted, total: backupTotal) }

    var destinations: CopyDestinations {
        CopyDestinations(waitingCaptureIDs: waitingCaptureIDs, verifiedPrimaryDirectory: verifiedPrimaryDirectory,
                         primary: primary, backup: backup)
    }

    mutating func takeNewlyVerifiedPrimaryDirectories() -> [URL] {
        let directories = newlyVerifiedPrimaryDirectories
        newlyVerifiedPrimaryDirectories.removeAll(keepingCapacity: true)
        return directories
    }

    func completesNewPrimaryDirectory(_ itemIndices: [Int]) -> Bool {
        var completedByGroup: [Int: Int] = [:]
        for index in itemIndices {
            let group = itemGroups[index]
            guard groups[group].hasPrimaryImage, !verifiedPrimaryDirectories.contains(groups[group].directory) else { continue }
            completedByGroup[group, default: 0] += 1
            if completedByGroup[group] == groups[group].remaining { return true }
        }
        return false
    }

    private mutating func recordVerifiedPrimaryDirectory(for captureID: String) {
        guard let directory = primaryImageDirectories[captureID], verifiedPrimaryDirectories.insert(directory).inserted else { return }
        newlyVerifiedPrimaryDirectories.append(directory)
    }

    /// Requests immediate progress when the first primary capture or a new output folder verifies.
    mutating func complete(_ itemIndex: Int, releases: inout Set<String>?) -> Bool {
        let groupIndex = itemGroups[itemIndex]
        let role = groups[groupIndex].role
        if role == .primary { primaryCompleted += 1 }
        if role == .backup { backupCompleted += 1 }
        groups[groupIndex].remaining -= 1
        guard groups[groupIndex].remaining == 0 else { return false }

        let directoryCount = newlyVerifiedPrimaryDirectories.count
        for captureID in groups[groupIndex].captureIDs {
            let references = waitingReferences[captureID, default: 0]
            if references == 1 {
                waitingReferences[captureID] = nil
                releases?.insert(captureID)
                recordVerifiedPrimaryDirectory(for: captureID)
            } else {
                waitingReferences[captureID] = references - 1
            }
        }
        groups[groupIndex].captureIDs = []
        let opensDirectory = newlyVerifiedPrimaryDirectories.count > directoryCount
        guard role == .primary else { return opensDirectory }
        let previous = firstVerifiedPrimaryGroup
        firstVerifiedPrimaryGroup = min(previous ?? groupIndex, groupIndex)
        return previous == nil || opensDirectory
    }
}

private struct ProgressReporter {
    enum Callback {
        case job(@Sendable (FileJob) -> Void)
        case destinations(@Sendable (FileJob, CopyDestinations) -> Void)
        case updates(@Sendable (TransferProgressUpdate) -> Void)
    }

    private static let itemLimit = 256
    private let callback: Callback
    private var destinationIndex: CopyDestinationIndex?
    private var lastReport: ContinuousClock.Instant?
    private var reportedDestinations: CopyDestinations = .empty
    private var completedCount = 0
    private var failedCount = 0
    private var releasedCaptureIDs: Set<String>?
    private var updatedItems: [Int: FileJobItem] = [:]

    var hasVerifiedPrimaryCapture: Bool { destinationIndex?.verifiedPrimaryDirectory != nil }

    func completesNewPrimaryDirectory(_ itemIndices: [Int]) -> Bool {
        destinationIndex?.completesNewPrimaryDirectory(itemIndices) == true
    }

    init(job: FileJob, callback: Callback) {
        self.callback = callback
        if job.kind == .copy {
            let tracksReservations: Bool
            if case .job = callback { tracksReservations = false }
            else { tracksReservations = true }
            destinationIndex = CopyDestinationIndex(job: job, tracksReservations: tracksReservations)
        }
        if case .updates = callback {
            releasedCaptureIDs = []
            for item in job.items {
                if item.status == .complete { completedCount += 1 }
                if item.status == .failed { failedCount += 1 }
            }
        }
    }

    mutating func report(_ job: FileJob, force: Bool = false) {
        let now = ContinuousClock().now
        let initial = lastReport == nil
        guard force || (lastReport?.duration(to: now) ?? .zero) >= .milliseconds(150) else { return }
        switch callback {
        case let .job(receive):
            receive(job)
        case let .destinations(receive):
            reportedDestinations = destinationIndex?.destinations ?? .empty
            receive(job, reportedDestinations)
        case let .updates(receive):
            guard force || !updatedItems.isEmpty else { return }
            receive(TransferProgressUpdate(
                jobID: job.id,
                primary: destinationIndex?.primary ?? .empty,
                backup: destinationIndex?.backup ?? .empty,
                completedCount: completedCount,
                failedCount: failedCount,
                totalCount: job.items.count,
                verifiedPrimaryDirectory: destinationIndex?.verifiedPrimaryDirectory,
                newlyVerifiedPrimaryDirectories: destinationIndex?.takeNewlyVerifiedPrimaryDirectories() ?? [],
                initialWaitingCaptureIDs: initial ? destinationIndex?.waitingCaptureIDs : nil,
                releasedCaptureIDs: releasedCaptureIDs ?? [],
                updatedItems: Array(updatedItems.values)
            ))
            updatedItems.removeAll(keepingCapacity: true)
            releasedCaptureIDs = []
        }
        lastReport = now
    }

    mutating func record(_ job: FileJob, at index: Int, previousStatus: FileJobStatus, reportLegacy: Bool) {
        let item = job.items[index]
        let justCompleted = item.status == .complete && previousStatus != .complete
        let primaryBecameReady = justCompleted && destinationIndex?.complete(index, releases: &releasedCaptureIDs) == true

        if case .updates = callback {
            guard item.status != previousStatus || item.status == .failed else { return }
            if justCompleted { completedCount += 1 }
            if item.status != previousStatus {
                if item.status == .failed { failedCount += 1 }
                if previousStatus == .failed { failedCount -= 1 }
            }
            updatedItems[index] = item
            report(job, force: primaryBecameReady || updatedItems.count >= Self.itemLimit)
        } else if reportLegacy {
            report(job, force: primaryBecameReady)
        }
    }

    mutating func reportCleanupIssue(_ job: FileJob, at index: Int) {
        updatedItems[index] = job.items[index]
        report(job, force: true)
    }

    mutating func finish(_ job: FileJob) -> CopyDestinations {
        report(job, force: true)
        if case .updates = callback { return destinationIndex?.destinations ?? .empty }
        return reportedDestinations
    }
}

private struct FileTimestamp: Codable, Equatable {
    let seconds: Int
    let nanoseconds: Int

    init(_ time: timespec) {
        seconds = time.tv_sec
        nanoseconds = time.tv_nsec
    }

    var raw: timespec { timespec(tv_sec: seconds, tv_nsec: nanoseconds) }
}

private struct FileIdentity: Codable, Equatable {
    let inode: UInt64
    let created: FileTimestamp

    init(_ state: stat) {
        inode = state.st_ino
        created = FileTimestamp(state.st_birthtimespec)
    }

    func matchesStage(_ stage: FileIdentity, restoredModification: FileTimestamp) -> Bool {
        // APFS can also move birth time back when restoring an earlier modification time.
        inode == stage.inode && (created == stage.created || created == restoredModification)
    }
}

private struct FileVersion: Codable, Equatable {
    let identity: FileIdentity
    let byteCount: Int64
    let modified: FileTimestamp
    let changed: FileTimestamp

    init(state: stat, url: URL) throws {
        guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileOperationError.unavailable(url, "The selection is not a regular file.")
        }
        identity = FileIdentity(state)
        byteCount = state.st_size
        modified = FileTimestamp(state.st_mtimespec)
        changed = FileTimestamp(state.st_ctimespec)
    }

    static func read(_ url: URL) throws -> FileVersion {
        try read(url, matching: nil)
    }

    static func read(_ url: URL, matching reviewed: PhotoFile?) throws -> FileVersion {
        var state = stat()
        guard lstat(url.path, &state) == 0 else {
            if reviewed != nil, errno == ENOENT || errno == ENOTDIR {
                throw FileOperationError.changedRenameSelection(url)
            }
            throw ioError(url)
        }
        // Bind the frozen review identity and the worker's persisted version to the same filesystem observation.
        if let reviewed {
            guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  PhotoFile(url: url, kind: reviewed.kind, fileState: state).revision == reviewed.revision else {
                throw FileOperationError.changedRenameSelection(url)
            }
        }
        return try FileVersion(state: state, url: url)
    }

    static func readIfPresent(_ url: URL) throws -> FileVersion? {
        var state = stat()
        if lstat(url.path, &state) == 0 { return try FileVersion(state: state, url: url) }
        let code = errno
        if code == ENOENT { return nil }
        throw ioError(url, code)
    }

    func matchesAfterRename(_ original: FileVersion) -> Bool {
        identity == original.identity && byteCount == original.byteCount && modified == original.modified
    }
}

private final class JobDirectory {
    let url: URL
    let descriptor: Int32
    let identity: FileIdentity
    let device: Int32
    let volumeUUID: String?
    let caseSensitive: Bool

    static let maximumCompanionSuffixUnits = PhotoFile.Kind.extensions.map { $0.utf16.count }.max() ?? 0

    convenience init(url: URL, writable: Bool) throws {
        guard url.isFileURL else { throw FileOperationError.unavailable(url, "Choose a local folder.") }
        let resolved = url.resolvingSymlinksInPath()
        let descriptor = open(resolved.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        try self.init(resolvedURL: resolved, descriptor: descriptor, writable: writable)
    }

    private init(resolvedURL resolved: URL, descriptor: Int32, writable: Bool) throws {
        guard descriptor >= 0 else { throw ioError(resolved) }
        do {
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { throw ioError(resolved) }
            var fs = statfs()
            guard fstatfs(descriptor, &fs) == 0 else { throw ioError(resolved) }
            let fileSystem = withUnsafeBytes(of: fs.f_fstypename) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            let values = try resolved.resourceValues(forKeys: [
                .volumeUUIDStringKey, .volumeSupportsExclusiveRenamingKey, .volumeSupportsCaseSensitiveNamesKey,
            ])
            if writable {
                guard fileSystem == "apfs", fs.f_flags & UInt32(MNT_RDONLY) == 0,
                      values.volumeSupportsExclusiveRenaming == true else {
                    throw FileOperationError.requiresAPFS(resolved)
                }
            }
            self.url = resolved
            self.descriptor = descriptor
            identity = FileIdentity(status)
            device = status.st_dev
            volumeUUID = values.volumeUUIDString
            caseSensitive = values.volumeSupportsCaseSensitiveNames ?? true
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func openSubfolderIfPresent(_ name: String) throws -> JobDirectory? {
        try checkPathIdentity()
        let child = url.appendingPathComponent(name, isDirectory: true)
        let descriptor = openat(self.descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw ioError(child) }
        let actualChild: URL
        do {
            let physicalParent = try Self.descriptorURL(self.descriptor, directory: url)
            let physicalChild = try Self.descriptorURL(descriptor, directory: child)
            guard physicalChild.deletingLastPathComponent().path == physicalParent.path else {
                throw FileOperationError.changed(child)
            }
            // Anchor the kernel's actual leaf spelling under the pinned parent's reviewed path.
            actualChild = url.appendingPathComponent(physicalChild.lastPathComponent, isDirectory: true)
        } catch {
            _ = close(descriptor)
            throw error
        }
        let folder = try JobDirectory(resolvedURL: actualChild, descriptor: descriptor, writable: true)
        guard folder.device == device, let current = try state(name), FileIdentity(current) == folder.identity else {
            throw FileOperationError.changed(child)
        }
        try checkPathIdentity()
        try folder.checkPathIdentity()
        return folder
    }

    private static func descriptorURL(_ descriptor: Int32, directory: URL) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw ioError(directory) }
        return path.withUnsafeBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: true, relativeTo: nil)
        }
    }

    func createSubfolder(_ name: String) throws -> JobDirectory {
        let destination = url.appendingPathComponent(name, isDirectory: true)
        if try contains(name) { throw FileOperationError.duplicateDestination(destination) }
        let staging = ".frame-review-folder-\(UUID().uuidString)"
        guard mkdirat(descriptor, staging, 0o777) == 0 else { throw ioError(destination) }
        var cleanup: (String, FileIdentity)?
        defer {
            if let (leaf, identity) = cleanup { removeEmptySubfolder(leaf, identity: identity) }
        }
        guard let stagedState = try state(staging), stagedState.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FileOperationError.changed(destination)
        }
        let created = FileIdentity(stagedState)
        cleanup = (staging, created)
        guard let staged = try openSubfolderIfPresent(staging), staged.identity == created else {
            throw FileOperationError.changed(destination)
        }
        try move(staging, to: name, expectedSource: staged.identity)
        cleanup = (name, created)
        guard let opened = try openSubfolderIfPresent(name), opened.identity == created,
              opened.url.path == destination.path else {
            throw FileOperationError.changed(destination)
        }
        try sync()
        try opened.checkPathIdentity()
        cleanup = nil
        return opened
    }

    func removeEmptySubfolder(_ name: String, identity: FileIdentity) {
        // Cleanup stays relative to the pinned parent, even if a lookup by its old path would fail.
        guard let current = try? state(name), current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              FileIdentity(current) == identity else { return }
        if unlinkat(descriptor, name, AT_REMOVEDIR) == 0 { try? sync() }
    }

    func contains(_ name: String, distinctFrom other: String? = nil) throws -> Bool {
        try state(name, distinctFrom: other) != nil
    }

    func version(_ name: String, distinctFrom other: String? = nil) throws -> FileVersion? {
        guard let state = try state(name, distinctFrom: other) else { return nil }
        return try FileVersion(state: state, url: url.appendingPathComponent(name))
    }

    func regularState(_ name: String) throws -> stat? {
        guard let state = try state(name), state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return state
    }

    func forEachLeaf(_ visit: (String) throws -> Void) throws {
        // Open an independent cursor without following a possibly changed path to this directory.
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { throw ioError(url) }
        guard let entries = fdopendir(listing) else {
            let code = errno
            _ = close(listing)
            throw ioError(url, code)
        }
        defer { _ = closedir(entries) }
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw ioError(url) }
                break
            }
            let nameLength = Int(entry.pointee.d_namlen)
            let leaf = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(nameLength), encoding: .utf8)
            }
            if let leaf { try visit(leaf) }
        }
    }

    func captureStem(_ leaf: String) -> String? {
        Self.captureStem(leaf, caseSensitive: caseSensitive)
    }

    static func captureStem(_ leaf: String, caseSensitive: Bool) -> String? {
        let name = leaf as NSString
        guard !leaf.hasPrefix("."), PhotoFile.Kind.from(extension: name.pathExtension) != nil else { return nil }
        return PhotoLibrary.identifierComponent(name.deletingPathExtension, caseSensitive: caseSensitive)
    }

    func forEachOtherCompanion(of leaf: String, stem: String, _ visit: (String) throws -> Void) throws {
        let name = leaf as NSString
        let basename = name.deletingPathExtension.precomposedStringWithCanonicalMapping
        // A shorter folded alias can fit when appending a suffix would exceed APFS's name limit.
        let stemUnits = max(basename.utf16.count, stem.utf16.count)
        if stemUnits + 1 + Self.maximumCompanionSuffixUnits > Int(NAME_MAX) {
            try forEachLeaf { candidate in
                if captureStem(candidate) == stem, !matches(candidate, leaf) {
                    try visit(candidate)
                }
            }
        } else {
            let ownSuffix = caseSensitive ? name.pathExtension : name.pathExtension.lowercased()
            let prefix = basename + "."
            for suffix in PhotoFile.Kind.companionExtensions(caseSensitive: caseSensitive) {
                let candidate = prefix + suffix
                if suffix == ownSuffix, matches(candidate, leaf) { continue }
                try visit(candidate)
            }
        }
    }

    func matches(_ lhs: String, _ rhs: String) -> Bool {
        normalizedName(lhs) == normalizedName(rhs)
    }

    func normalizedName(_ name: String) -> String {
        PhotoLibrary.identifierComponent(name, caseSensitive: caseSensitive)
    }

    func state(_ name: String, distinctFrom other: String? = nil) throws -> stat? {
        var state = stat()
        if fstatat(descriptor, name, &state, AT_SYMLINK_NOFOLLOW) == 0 {
            // Both spellings resolve on case-insensitive APFS. Only the recorded leaf has been published.
            if let other, !caseSensitive, name != other, matches(name, other) {
                let recorded = try PhotoLibrary.recordedCaptureMemberName(name, directory: url, descriptor: descriptor)
                if recorded == other { return nil }
                guard recorded == name else { throw FileOperationError.changed(url.appendingPathComponent(name)) }
            }
            return state
        }
        let code = errno
        if code == ENOENT { return nil }
        throw ioError(url.appendingPathComponent(name), code)
    }

    func move(_ source: String, to destination: String, expectedSource: FileIdentity? = nil, in target: JobDirectory? = nil) throws {
        try checkPathIdentity()
        try target?.checkPathIdentity()
        if let expectedSource {
            guard let sourceState = try state(source), FileIdentity(sourceState) == expectedSource else {
                throw FileOperationError.changed(url.appendingPathComponent(source))
            }
        }
        let output = target ?? self
        guard renameatx_np(descriptor, source, output.descriptor, destination, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            let path = output.url.appendingPathComponent(destination)
            if code == EEXIST { throw FileOperationError.duplicateDestination(path) }
            throw ioError(path, code)
        }
    }

    func exchange(_ source: String, _ incoming: FileVersion, with destination: String, _ replaced: FileVersion) throws {
        let path = url.appendingPathComponent(destination)
        try checkPathIdentity()
        guard try version(source) == incoming else { throw FileOperationError.unverified(path) }
        guard try version(destination) == replaced else { throw FileOperationError.changed(path) }
        guard renameatx_np(descriptor, source, descriptor, destination, UInt32(RENAME_SWAP)) == 0 else { throw ioError(path) }
        guard try version(source)?.matchesAfterRename(replaced) == true else {
            // Give an unexpected file back its original name while the incoming inode is still ours.
            if try version(destination)?.matchesAfterRename(incoming) == true {
                _ = renameatx_np(descriptor, source, descriptor, destination, UInt32(RENAME_SWAP))
                try? sync()
            }
            throw FileOperationError.changed(path)
        }
    }

    func checkPathIdentity() throws {
        var live = stat()
        guard lstat(url.path, &live) == 0, FileIdentity(live) == identity, live.st_dev == device else {
            throw FileOperationError.changed(url)
        }
    }

    func checkWritableMount() throws {
        var fs = statfs()
        guard fstatfs(descriptor, &fs) == 0 else { throw ioError(url) }
        guard fs.f_flags & UInt32(MNT_RDONLY) == 0 else { throw FileOperationError.requiresAPFS(url) }
    }

    func sync() throws {
        if let code = syncDirectoryDescriptor(descriptor) { throw ioError(url, code) }
    }

    func checkCaptureOne() throws {
        try checkCaptureOneSettings()
        if try containsCaptureOneCatalog() {
            throw FileOperationError.dirtyCaptureOneFolder(url)
        }
    }

    func checkCaptureOneSettings() throws {
        if try contains("CaptureOne") {
            throw FileOperationError.dirtyCaptureOneFolder(url)
        }
    }

    func containsCaptureOneCatalog() throws -> Bool {
        var found = false
        try forEachLeaf { leaf in
            if !found, leaf.lowercased().hasSuffix(".cocatalog") { found = true }
        }
        return found
    }
}

private let transferHexDigits = Array("0123456789abcdef".utf8)

private func transferDigestHex(_ digest: SHA256.Digest) -> String {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(SHA256.byteCount * 2)
    for byte in digest {
        bytes.append(transferHexDigits[Int(byte >> 4)])
        bytes.append(transferHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: bytes, as: UTF8.self)
}

private final class CopyHashWorker: Sendable {
    private let hash = OSAllocatedUnfairLock(initialState: SHA256())
    private let pending = DispatchGroup()

    func submit(_ bytes: UnsafeMutableRawPointer, count: Int) {
        wait()
        let chunk = Data(bytesNoCopy: bytes, count: count, deallocator: .none)
        DispatchQueue.global(qos: .utility).async(group: pending) { [hash] in
            hash.withLock { $0.update(data: chunk) }
        }
    }

    func wait() { pending.wait() }

    func finish() -> SHA256.Digest {
        wait()
        return hash.withLock { $0.finalize() }
    }
}

private final class ReadFile {
    let url: URL
    let descriptor: Int32
    let device: dev_t
    let version: FileVersion

    var metadataFile: CaptureMetadataFile {
        CaptureMetadataFile(length: UInt64(version.byteCount), borrowing: descriptor)
    }

    convenience init(url: URL) throws {
        try self.init(url: url, descriptor: open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK))
    }

    convenience init(folder: JobDirectory, name: String) throws {
        let descriptor = openat(folder.descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        try self.init(url: folder.url.appendingPathComponent(name), descriptor: descriptor)
    }

    private init(url: URL, descriptor: Int32) throws {
        guard descriptor >= 0 else { throw ioError(url) }
        do {
            var state = stat()
            guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
            self.version = try FileVersion(state: state, url: url)
            self.descriptor = descriptor
            self.device = state.st_dev
            self.url = url
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func adviseReadAhead() {
        guard version.byteCount > 0 else { return }
        var advisory = radvisory(ra_offset: 0, ra_count: Int32(min(version.byteCount, 16 * 1024 * 1024)))
        _ = fcntl(descriptor, F_RDADVISE, &advisory)
    }

    func consume(overlapHashing: Bool = false, cancellable: Bool = true) throws -> String {
        var failures: [Int: FileOperationError] = [:]
        return try consume(writers: [], failures: &failures, overlapHashing: overlapHashing, cancellable: cancellable)
    }

    func consume(
        writers: [(index: Int, writer: CopyWriter)], failures: inout [Int: FileOperationError],
        stopOnFailure: Bool = false, overlapHashing: Bool = false, sonyEdit: SonyARWXMPLayout.Edit? = nil,
        cancellable: Bool = true
    ) throws -> String {
        let bufferSize = Int(min(1_048_576, max(4_096, version.byteCount)))
        let hashWorker = overlapHashing && version.byteCount >= 8 * 1024 * 1024 ? CopyHashWorker() : nil
        var buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: MemoryLayout<UInt64>.alignment)
        var spare = hashWorker.map { _ in
            UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: MemoryLayout<UInt64>.alignment)
        }
        defer {
            hashWorker?.wait()
            buffer.deallocate()
            spare?.deallocate()
        }

        var hash = SHA256()
        func emit(_ count: Int) throws {
            let chunk = UnsafeRawBufferPointer(start: buffer.baseAddress, count: count)
            if let hashWorker, let bytes = buffer.baseAddress {
                // The worker borrows one buffer at a time while reads continue into the spare.
                hashWorker.submit(bytes, count: count)
            } else {
                hash.update(bufferPointer: chunk)
            }
            for (index, writer) in writers where failures[index] == nil {
                do throws(FileOperationError) {
                    try writer.write(chunk)
                } catch {
                    if stopOnFailure { throw CopyWriteFailure(index: index, error: error) }
                    failures[index] = error
                }
            }
            if let nextBuffer = spare {
                spare = buffer
                buffer = nextBuffer
            }
        }

        var total: Int64 = 0
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = read(descriptor, buffer.baseAddress, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ioError(url)
            }
            if count == 0 { break }
            guard Int64(count) <= version.byteCount - total else { throw FileOperationError.changed(url) }
            if let sonyEdit {
                sonyEdit.apply(to: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(count)), at: Int(total))
            }
            try emit(count)
            total += Int64(count)
        }
        guard total == version.byteCount else { throw FileOperationError.changed(url) }
        if let sonyEdit {
            try sonyEdit.appendedBytes.withUnsafeBytes { packet in
                for offset in stride(from: 0, to: packet.count, by: bufferSize) {
                    if cancellable { try Task.checkCancellation() }
                    let count = min(bufferSize, packet.count - offset)
                    buffer.copyBytes(from: packet[offset..<(offset + count)])
                    try emit(count)
                }
            }
        }

        let digest = hashWorker?.finish() ?? hash.finalize()
        if cancellable { try Task.checkCancellation() }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
        guard try FileVersion(state: state, url: url) == version else {
            throw FileOperationError.changed(url)
        }
        return transferDigestHex(digest)
    }
}

private struct CopyWriteFailure: Error {
    let index: Int
    let error: any Error
}

private final class CopyWriter {
    let folder: JobDirectory
    let identity: FileIdentity
    let url: URL
    let descriptor: Int32
    private let ownsThisAttempt: Bool

    init(folder: JobDirectory, item: FileJobItem) throws {
        self.folder = folder
        url = folder.url.appendingPathComponent(item.stageName)
        let flags = O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let created = openat(folder.descriptor, item.stageName, flags | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
        let isNew = created >= 0
        ownsThisAttempt = isNew
        let descriptor: Int32
        if isNew {
            descriptor = created
        } else {
            let code = errno
            guard code == EEXIST, item.stageIdentity != nil else { throw ioError(url, code) }
            descriptor = openat(folder.descriptor, item.stageName, flags)
            guard descriptor >= 0 else { throw ioError(url) }
        }
        do {
            var state = stat()
            guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
            let version = try FileVersion(state: state, url: url)
            if !isNew {
                guard let recorded = item.stageIdentity,
                      version.identity.matchesStage(recorded, restoredModification: item.sourceVersion.modified),
                      state.st_nlink == 1 else {
                    throw FileOperationError.changed(url)
                }
                guard ftruncate(descriptor, 0) == 0 else { throw ioError(url) }
            }
            self.identity = version.identity
            self.descriptor = descriptor
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func removeUnpublishedStage() throws {
        guard ownsThisAttempt else { throw FileOperationError.changed(url) }
        try folder.checkPathIdentity()
        let name = url.lastPathComponent
        guard let current = try folder.state(name) else { return }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw ioError(url) }
        guard current.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              current.st_dev == opened.st_dev, FileIdentity(current) == FileIdentity(opened),
              current.st_nlink == 1, opened.st_nlink == 1 else { throw FileOperationError.changed(url) }
        guard unlinkat(folder.descriptor, name, 0) == 0 else { throw ioError(url) }
        try folder.sync()
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws(FileOperationError) {
        guard let start = bytes.baseAddress else { return }
        var index = 0
        while index < bytes.count {
            let count = Darwin.write(descriptor, start.advanced(by: index), bytes.count - index)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw ioError(url) }
            index += count
        }
    }

    func sync(modified: FileTimestamp) throws -> FileVersion {
        let timestamps = [modified.raw, modified.raw]
        guard futimens(descriptor, timestamps) == 0, fsync(descriptor) == 0 else { throw ioError(url) }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
        return try FileVersion(state: state, url: url)
    }
}

private func ioError(_ url: URL, _ code: Int32 = errno) -> FileOperationError {
    .io(url, code)
}

private struct IngestJournalSourceRecord {
    let jobID: UUID
    let group: Int
    let receipt: IngestSourceCaptureReceipt
    let route: IngestSourceRoute?
    let itemIDs: [UUID]
}

private struct IngestJournalSourcePayload: Codable {
    let receipt: IngestSourceCaptureReceipt
    let route: IngestSourceRoute?
    let itemIDs: [UUID]
}

private struct LegacyIngestSourceGroup {
    let jobID: UUID
    let group: Int
    var items: [FileJobItem]
}

private final class OperationJournal {
    let connection: OpaquePointer
    let leaseURL: URL
    private let isReadOnly: Bool
    private var hasSummaryProjection = false
    private var hasIngestSourceProjection = false

    init(url: URL, readOnly: Bool = false) throws {
        if !readOnly {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var pointer: OpaquePointer?
        // Match the writer's descriptor access to avoid intermittent macOS SQLite lock failures.
        // SQLite falls back to a read-only descriptor if the existing file is write-protected.
        let access = SQLITE_OPEN_READWRITE | (readOnly ? 0 : SQLITE_OPEN_CREATE)
        let flags = access | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw FileOperationError.journal("Could not open the database.")
        }
        connection = pointer
        leaseURL = url.appendingPathExtension("lock")
        isReadOnly = readOnly
        do {
            if readOnly {
                try execute("PRAGMA query_only = ON")
                try configureCancellableReads()
                return
            }
            try execute("PRAGMA busy_timeout = 5000")
            try execute("PRAGMA journal_mode = DELETE")
            try execute("PRAGMA synchronous = FULL")
            try execute("PRAGMA fullfsync = ON")
            try execute("PRAGMA foreign_keys = ON")
            try execute("""
                CREATE TABLE IF NOT EXISTS file_jobs (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    created REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS file_job_items (
                    id TEXT PRIMARY KEY,
                    job_id TEXT NOT NULL REFERENCES file_jobs(id),
                    ordinal INTEGER NOT NULL,
                    payload BLOB NOT NULL,
                    UNIQUE (job_id, ordinal)
                );
                """)
        } catch {
            sqlite3_close(pointer)
            throw error
        }
    }

    deinit { sqlite3_close(connection) }

    private func configureCancellableReads() throws {
        // SQLite calls both handlers synchronously on the task performing this read.
        try check(sqlite3_busy_handler(connection, { _, attempts in
            guard !Task.isCancelled, attempts < 500 else { return 0 }
            if attempts == 0 { FileTransferHistoryReader.onJournalWait?() }
            sqlite3_sleep(10)
            return Task.isCancelled ? 0 : 1
        }, nil))
        sqlite3_progress_handler(connection, 1_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    func acquireExecutionLease() throws -> JournalExecutionLease {
        try JournalExecutionLease(url: leaseURL)
    }

    func list() throws -> [FileJob] {
        let marker = try manualIngestColumn()
        return try list("SELECT id, kind, created, \(marker) FROM file_jobs ORDER BY created DESC, rowid")
    }

    func ingestJobs() throws -> [FileJob] {
        // Old journals can lack the summary projection. Keep their original classification.
        guard try summaryProjectionExists() else { return try list().filter(\.isIngest) }
        return try list("""
            SELECT j.id, j.kind, j.created, s.manual_ingest FROM file_job_summaries AS s JOIN file_jobs AS j ON j.id = s.job_id
            WHERE j.kind = 'copy' AND s.manual_photo_copy = 0 AND s.copy_finish_action IS NULL
              AND (s.manual_ingest = 1 OR s.ingest_finish_action IS NOT NULL OR s.auto_ingest_rule_id IS NOT NULL)
            ORDER BY j.created DESC, j.rowid
            """)
    }

    func ingestSourceRecords(for keys: [String]) throws -> [String: [IngestJournalSourceRecord]] {
        guard !keys.isEmpty, try ingestSourceProjectionExists() else { return [:] }
        let encodedKeys = try JSONEncoder().encode(Array(Set(keys)))
        let decoder = JSONDecoder()
        return try statement("""
            SELECT r.source_key, r.job_id, r.capture_group, r.payload
            FROM json_each(?) AS wanted JOIN file_ingest_source_receipts AS r ON r.source_key = wanted.value
            JOIN file_jobs AS j ON j.id = r.job_id
            ORDER BY j.created DESC, j.rowid
            """) { stmt in
            try bind(String(decoding: encodedKeys, as: UTF8.self), to: stmt, at: 1)
            var records: [String: [IngestJournalSourceRecord]] = [:]
            while try next(stmt) {
                try Task.checkCancellation()
                guard let rawKey = sqlite3_column_text(stmt, 0),
                      let rawID = sqlite3_column_text(stmt, 1), let id = UUID(uuidString: String(cString: rawID)),
                      let bytes = sqlite3_column_blob(stmt, 3) else {
                    throw FileOperationError.journal("Invalid Ingest source receipt.")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 3)))
                let payload = try decoder.decode(IngestJournalSourcePayload.self, from: data)
                records[String(cString: rawKey), default: []].append(IngestJournalSourceRecord(
                    jobID: id, group: Int(sqlite3_column_int64(stmt, 2)), receipt: payload.receipt, route: payload.route,
                    itemIDs: payload.itemIDs
                ))
            }
            return records
        }
    }

    func ingestSourceOutputs(for ids: Set<UUID>) throws -> [UUID: FileJobItem] {
        guard !ids.isEmpty else { return [:] }
        let encodedIDs = try JSONEncoder().encode(ids.map(\.uuidString))
        let decoder = JSONDecoder()
        return try statement("""
            SELECT i.payload FROM json_each(?) AS wanted JOIN file_job_items AS i ON i.id = wanted.value
            """) { stmt in
            try bind(String(decoding: encodedIDs, as: UTF8.self), to: stmt, at: 1)
            var outputs: [UUID: FileJobItem] = [:]
            while try next(stmt) {
                try Task.checkCancellation()
                guard let bytes = sqlite3_column_blob(stmt, 0) else {
                    throw FileOperationError.journal("Invalid Ingest job item.")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                let item = try decoder.decode(FileJobItem.self, from: data)
                outputs[item.id] = item
            }
            return outputs
        }
    }

    func legacyIngestSourceGroups(matching paths: Set<String>) throws -> [String: [LegacyIngestSourceGroup]] {
        guard !paths.isEmpty else { return [:] }
        let projection = try summaryProjectionExists() ? "file_job_summaries" : "(\(Self.summaryBackfillSQL))"
        let excludesTracked = try ingestSourceProjectionExists() ? """
            AND NOT EXISTS (
                SELECT 1 FROM file_ingest_source_receipts AS r
                WHERE r.job_id = i.job_id AND r.capture_group = json_extract(CAST(i.payload AS TEXT), '$.group')
            )
            """ : ""
        let encodedPaths = try JSONEncoder().encode(Array(paths))
        let decoder = JSONDecoder()
        let groups: [LegacyIngestSourceGroup] = try statement("""
            WITH wanted_groups AS MATERIALIZED (
                SELECT DISTINCT i.job_id, json_extract(CAST(i.payload AS TEXT), '$.group') AS capture_group
                FROM \(projection) AS s JOIN file_jobs AS j ON j.id = s.job_id
                JOIN file_job_items AS i ON i.job_id = j.id
                WHERE j.kind = 'copy' AND s.manual_photo_copy = 0 AND s.copy_finish_action IS NULL
                  AND (s.manual_ingest = 1 OR s.ingest_finish_action IS NOT NULL OR s.auto_ingest_rule_id IS NOT NULL)
                  AND json_extract(CAST(i.payload AS TEXT), '$.source') IN (SELECT value FROM json_each(?))
                  \(excludesTracked)
            )
            SELECT w.job_id, w.capture_group, i.payload FROM wanted_groups AS w
            JOIN file_jobs AS j ON j.id = w.job_id
            JOIN file_job_items AS i ON i.job_id = w.job_id
                AND json_extract(CAST(i.payload AS TEXT), '$.group') = w.capture_group
            ORDER BY j.created DESC, j.rowid, w.capture_group, i.ordinal
            """) { stmt in
            try bind(String(decoding: encodedPaths, as: UTF8.self), to: stmt, at: 1)
            var groups: [LegacyIngestSourceGroup] = []
            while try next(stmt) {
                try Task.checkCancellation()
                guard let rawID = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: rawID)),
                      let bytes = sqlite3_column_blob(stmt, 2) else {
                    throw FileOperationError.journal("Invalid Ingest job item.")
                }
                let group = Int(sqlite3_column_int64(stmt, 1))
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
                let item = try decoder.decode(FileJobItem.self, from: data)
                if groups.last?.jobID == id, groups.last?.group == group {
                    groups[groups.count - 1].items.append(item)
                } else {
                    groups.append(LegacyIngestSourceGroup(jobID: id, group: group, items: [item]))
                }
            }
            return groups
        }
        var index: [String: [LegacyIngestSourceGroup]] = [:]
        for group in groups {
            let paths = Set(group.items.map { $0.source.resolvingSymlinksInPath().path })
            for path in paths { index[path, default: []].append(group) }
        }
        return index
    }

    func unfinished(kind: FileJobKind?, batchesOnly: Bool = false) throws -> [FileJob] {
        try ensureSummaryProjection()
        let publication = batchesOnly ? "IN ('applying','reversing')" : "!= 'reversed'"
        let kindFilter = kind.map { " AND j.kind = '\($0.rawValue)'" } ?? ""
        return try list("""
            SELECT j.id, j.kind, j.created, s.manual_ingest FROM file_job_summaries AS s JOIN file_jobs AS j ON j.id = s.job_id
            WHERE s.completed_count < s.total_count\(kindFilter)
              AND COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.batchPublication')
                    FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), '') \(publication)
              AND COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.reviewHistoryReplay')
                    FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), 0) = 0
            ORDER BY j.created DESC, j.rowid
            """)
    }

    private func list(_ sql: String) throws -> [FileJob] {
        try statement(sql) { stmt in
            var results: [FileJob] = []
            while try next(stmt) {
                results.append(try decodedJob(header(stmt), manualIngest: sqlite3_column_int(stmt, 3) != 0))
            }
            return results
        }
    }

    func load(_ id: UUID) throws -> FileJob? {
        let marker = try manualIngestColumn()
        let sql = "SELECT id, kind, created, \(marker) FROM file_jobs WHERE id = ?"
        if !isReadOnly {
            return try statement(sql) { stmt in
                try bind(id.uuidString, to: stmt, at: 1)
                return try next(stmt) ? decodedJob(header(stmt), manualIngest: sqlite3_column_int(stmt, 3) != 0) : nil
            }
        }
        let record = try statement(sql) { stmt -> (JobHeader, Bool, [Data])? in
            try bind(id.uuidString, to: stmt, at: 1)
            guard try next(stmt) else { return nil }
            let header = try header(stmt)
            return (header, sqlite3_column_int(stmt, 3) != 0, try readPayloads(for: header.id) { $0 })
        }
        // Release the SQLite read lock before decoding the selected job.
        guard let (header, manualIngest, payloads) = record else { return nil }
        let decoder = JSONDecoder()
        let items = try payloads.map { payload in
            try Task.checkCancellation()
            return try decoder.decode(FileJobItem.self, from: payload)
        }
        return FileJob(id: header.id, kind: header.kind, createdAt: header.createdAt, items: items,
                       recordedManualIngest: manualIngest)
    }

    private func manualIngestColumn() throws -> String {
        // An older writer can omit this item field when it re-encodes a status update.
        if try summaryProjectionExists() {
            return "COALESCE((SELECT manual_ingest FROM file_job_summaries WHERE job_id = file_jobs.id), 0)"
        }
        return "0"
    }

    func summaries(migrating: Bool) throws -> [FileJobSummary] {
        try Task.checkCancellation()
        if migrating { try ensureSummaryProjection() }
        let projection = try summaryProjectionExists() ? "file_job_summaries" : "(\(Self.summaryBackfillSQL))"
        return try statement("""
            SELECT j.id, j.kind, j.created, p.total_count, p.completed_count, p.failed_count,
                   p.primary_destination, p.backup_destination, p.manual_photo_copy, p.copy_finish_action,
                   p.ingest_finish_action, p.auto_ingest_rule_id, p.manual_ingest
            FROM file_jobs AS j JOIN \(projection) AS p ON j.id = p.job_id
            WHERE COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.reviewHistoryReplay')
                    FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), 0) = 0
            ORDER BY j.created DESC, j.rowid
            """) { stmt in
            var results: [FileJobSummary] = []
            while try next(stmt) {
                try Task.checkCancellation()
                results.append(try summary(stmt))
            }
            return results
        }
    }

    func insert(_ job: FileJob) throws {
        try ensureSummaryProjection()
        if !job.ingestSourceReceipts.isEmpty { try ensureIngestSourceProjection() }
        try transaction {
            try statement("INSERT INTO file_jobs(id, kind, created) VALUES (?, ?, ?)") { stmt in
                try bind(job.id.uuidString, to: stmt, at: 1)
                try bind(job.kind.rawValue, to: stmt, at: 2)
                try check(sqlite3_bind_double(stmt, 3, job.createdAt.timeIntervalSince1970))
                try done(stmt)
            }
            try statement("INSERT INTO file_job_items(id, job_id, ordinal, payload) VALUES (?, ?, ?, ?)") { stmt in
                for (ordinal, item) in job.items.enumerated() {
                    try bind(item.id.uuidString, to: stmt, at: 1)
                    try bind(job.id.uuidString, to: stmt, at: 2)
                    try check(sqlite3_bind_int64(stmt, 3, Int64(ordinal)))
                    try bind(item, to: stmt, at: 4)
                    try done(stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
            if !job.ingestSourceReceipts.isEmpty {
                let itemsByGroup = Dictionary(grouping: job.items, by: \.group)
                try insertIngestSourceRecords(job.ingestSourceReceipts.map { group, receipt in
                    IngestJournalSourceRecord(jobID: job.id, group: group, receipt: receipt, route: job.ingestSourceRoute,
                                              itemIDs: itemsByGroup[group, default: []].map(\.id))
                })
            }
        }
    }

    func promoteIngestSourceRecords(_ records: [IngestJournalSourceRecord]) throws {
        guard !records.isEmpty else { return }
        try ensureIngestSourceProjection()
        try transaction { try insertIngestSourceRecords(records) }
    }

    private func insertIngestSourceRecords(_ records: [IngestJournalSourceRecord]) throws {
        guard !records.isEmpty else { return }
        let encoder = JSONEncoder()
        try statement("""
            INSERT INTO file_ingest_source_receipts (job_id, capture_group, source_key, payload)
            VALUES (?, ?, ?, ?) ON CONFLICT(job_id, capture_group) DO NOTHING
            """) { stmt in
            for record in records {
                try Task.checkCancellation()
                try bind(record.jobID.uuidString, to: stmt, at: 1)
                try check(sqlite3_bind_int64(stmt, 2, Int64(record.group)))
                try bind(record.receipt.sourceKey, to: stmt, at: 3)
                let data = try encoder.encode(IngestJournalSourcePayload(receipt: record.receipt, route: record.route,
                                                                       itemIDs: record.itemIDs))
                try bind(data, to: stmt, at: 4)
                try done(stmt)
                try check(sqlite3_reset(stmt))
                try check(sqlite3_clear_bindings(stmt))
            }
        }
    }

    private static let updateItemSQL = "UPDATE file_job_items SET payload = ? WHERE id = ? AND job_id = ?"

    func update(_ item: FileJobItem, jobID: UUID) throws {
        try ensureSummaryProjection()
        try statement(Self.updateItemSQL) { stmt in
            try update(item, jobID: jobID, using: stmt)
        }
    }

    func updateBatch(_ items: [FileJobItem], jobID: UUID) throws {
        if items.count == 1, let item = items.first {
            try update(item, jobID: jobID)
            return
        }
        try ensureSummaryProjection()
        try transaction {
            try statement(Self.updateItemSQL) { stmt in
                for item in items {
                    try update(item, jobID: jobID, using: stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
        }
    }

    private func update(_ item: FileJobItem, jobID: UUID, using stmt: OpaquePointer) throws {
        try bind(item, to: stmt, at: 1)
        try bind(item.id.uuidString, to: stmt, at: 2)
        try bind(jobID.uuidString, to: stmt, at: 3)
        try done(stmt)
        guard sqlite3_changes(connection) == 1 else { throw FileOperationError.journal("Missing job item.") }
    }

    private func summaryProjectionExists() throws -> Bool {
        if !hasSummaryProjection {
            hasSummaryProjection = try statement("""
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'file_job_summaries'
                """) { try next($0) }
        }
        return hasSummaryProjection
    }

    private func ensureSummaryProjection() throws {
        guard try !summaryProjectionExists() else { return }
        try transaction {
            // Another writer can complete the migration while we wait for its transaction.
            guard try !summaryProjectionExists() else { return }
            try execute(Self.summarySchema)
            try execute("INSERT INTO file_job_summaries \(Self.summaryBackfillSQL)")
            try execute(Self.summaryTriggers)
        }
        hasSummaryProjection = true
    }

    private func ingestSourceProjectionExists() throws -> Bool {
        if !hasIngestSourceProjection {
            hasIngestSourceProjection = try statement("""
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'file_ingest_source_receipts'
                """) { try next($0) }
        }
        return hasIngestSourceProjection
    }

    private func ensureIngestSourceProjection() throws {
        guard try !ingestSourceProjectionExists() else { return }
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS file_ingest_source_receipts (
                    job_id TEXT NOT NULL REFERENCES file_jobs(id),
                    capture_group INTEGER NOT NULL,
                    source_key TEXT NOT NULL,
                    payload BLOB NOT NULL,
                    PRIMARY KEY(job_id, capture_group)
                );
                CREATE INDEX IF NOT EXISTS file_ingest_source_lookup ON file_ingest_source_receipts(source_key);
                """)
        }
        hasIngestSourceProjection = true
    }

    private static let summarySchema = """
        CREATE TABLE file_job_summaries (
            job_id TEXT PRIMARY KEY REFERENCES file_jobs(id),
            total_count INTEGER NOT NULL DEFAULT 0,
            completed_count INTEGER NOT NULL DEFAULT 0,
            failed_count INTEGER NOT NULL DEFAULT 0,
            primary_destination TEXT,
            backup_destination TEXT,
            manual_photo_copy INTEGER NOT NULL DEFAULT 0,
            copy_finish_action TEXT,
            ingest_finish_action TEXT,
            auto_ingest_rule_id TEXT,
            manual_ingest INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX file_job_summaries_unfinished ON file_job_summaries(job_id)
            WHERE completed_count < total_count;
        """

    private static let summaryBackfillSQL = """
        WITH item_counts AS (
            SELECT job_id, COUNT(*) AS total,
                   SUM(json_extract(CAST(payload AS TEXT), '$.status') = 'complete') AS completed,
                   SUM(json_extract(CAST(payload AS TEXT), '$.status') = 'failed') AS failed,
                   MIN(CASE WHEN json_extract(CAST(payload AS TEXT), '$.role') IN ('primary', 'rename')
                            THEN ordinal END) AS primary_ordinal,
                   MIN(CASE WHEN json_extract(CAST(payload AS TEXT), '$.role') = 'backup'
                            THEN ordinal END) AS backup_ordinal
            FROM file_job_items GROUP BY job_id
        )
        SELECT j.id AS job_id, COALESCE(c.total, 0) AS total_count, COALESCE(c.completed, 0) AS completed_count,
               COALESCE(c.failed, 0) AS failed_count,
               json_extract(CAST(p.payload AS TEXT), '$.destination') AS primary_destination,
               json_extract(CAST(b.payload AS TEXT), '$.destination') AS backup_destination,
               COALESCE(json_extract(CAST(f.payload AS TEXT), '$.manualPhotoCopy'), 0) AS manual_photo_copy,
               json_extract(CAST(f.payload AS TEXT), '$.copyFinishAction') AS copy_finish_action,
               json_extract(CAST(f.payload AS TEXT), '$.ingestFinishAction') AS ingest_finish_action,
               json_extract(CAST(f.payload AS TEXT), '$.autoIngestRuleID') AS auto_ingest_rule_id,
               COALESCE(json_extract(CAST(f.payload AS TEXT), '$.manualIngest'), 0) AS manual_ingest
        FROM file_jobs AS j
        LEFT JOIN item_counts AS c ON c.job_id = j.id
        LEFT JOIN file_job_items AS p ON p.job_id = j.id AND p.ordinal = c.primary_ordinal
        LEFT JOIN file_job_items AS b ON b.job_id = j.id AND b.ordinal = c.backup_ordinal
        LEFT JOIN file_job_items AS f ON f.job_id = j.id AND f.ordinal = 0
        """

    // Item roles and finish actions are fixed at insertion. Only the item status changes while a job runs.
    // Triggers keep summary updates in the same transaction, including writes from older app builds.
    private static let summaryTriggers = """
        CREATE TRIGGER file_job_summary_insert AFTER INSERT ON file_jobs
        BEGIN
            INSERT INTO file_job_summaries(job_id) VALUES (NEW.id);
        END;
        CREATE TRIGGER file_job_summary_item_insert AFTER INSERT ON file_job_items
        BEGIN
            UPDATE file_job_summaries
            SET total_count = total_count + 1,
                completed_count = completed_count + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'complete', 0),
                failed_count = failed_count + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'failed', 0),
                primary_destination = COALESCE(primary_destination, CASE
                    WHEN json_extract(CAST(NEW.payload AS TEXT), '$.role') IN ('primary', 'rename')
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.destination') END),
                backup_destination = COALESCE(backup_destination, CASE
                    WHEN json_extract(CAST(NEW.payload AS TEXT), '$.role') = 'backup'
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.destination') END),
                manual_photo_copy = CASE WHEN NEW.ordinal = 0
                    THEN COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.manualPhotoCopy'), 0) ELSE manual_photo_copy END,
                manual_ingest = CASE WHEN NEW.ordinal = 0
                    THEN COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.manualIngest'), 0) ELSE manual_ingest END,
                copy_finish_action = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.copyFinishAction') ELSE copy_finish_action END,
                ingest_finish_action = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.ingestFinishAction') ELSE ingest_finish_action END,
                auto_ingest_rule_id = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.autoIngestRuleID') ELSE auto_ingest_rule_id END
            WHERE job_id = NEW.job_id;
        END;
        CREATE TRIGGER file_job_summary_item_status AFTER UPDATE OF payload ON file_job_items
        WHEN json_extract(CAST(OLD.payload AS TEXT), '$.status') IS NOT json_extract(CAST(NEW.payload AS TEXT), '$.status')
        BEGIN
            UPDATE file_job_summaries
            SET completed_count = completed_count
                    + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'complete', 0)
                    - COALESCE(json_extract(CAST(OLD.payload AS TEXT), '$.status') = 'complete', 0),
                failed_count = failed_count
                    + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'failed', 0)
                    - COALESCE(json_extract(CAST(OLD.payload AS TEXT), '$.status') = 'failed', 0)
            WHERE job_id = NEW.job_id;
        END;
        """

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private typealias JobHeader = (id: UUID, kind: FileJobKind, createdAt: Date)

    private func header(_ stmt: OpaquePointer) throws -> JobHeader {
        guard let rawID = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: rawID)),
              let rawKind = sqlite3_column_text(stmt, 1), let kind = FileJobKind(rawValue: String(cString: rawKind)) else {
            throw FileOperationError.journal("Invalid job record.")
        }
        let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        return (id, kind, date)
    }

    private func readPayloads<Value>(for id: UUID, transform: (Data) throws -> Value) throws -> [Value] {
        try statement("SELECT payload FROM file_job_items WHERE job_id = ? ORDER BY ordinal") { itemStmt in
            try bind(id.uuidString, to: itemStmt, at: 1)
            var items: [Value] = []
            while try next(itemStmt) {
                if isReadOnly { try Task.checkCancellation() }
                guard let bytes = sqlite3_column_blob(itemStmt, 0) else {
                    throw FileOperationError.journal("Invalid job item.")
                }
                let size = Int(sqlite3_column_bytes(itemStmt, 0))
                items.append(try transform(Data(bytes: bytes, count: size)))
            }
            return items
        }
    }

    private func decodedJob(_ header: JobHeader, manualIngest: Bool) throws -> FileJob {
        let decoder = JSONDecoder()
        let items = try readPayloads(for: header.id) { try decoder.decode(FileJobItem.self, from: $0) }
        return FileJob(id: header.id, kind: header.kind, createdAt: header.createdAt, items: items,
                       recordedManualIngest: manualIngest)
    }

    private func summary(_ stmt: OpaquePointer) throws -> FileJobSummary {
        let header = try header(stmt)
        let total = Int(sqlite3_column_int64(stmt, 3))
        let completed = Int(sqlite3_column_int64(stmt, 4))
        let failed = Int(sqlite3_column_int64(stmt, 5))
        let primary = try optionalColumn(stmt, 6) { URL(string: $0)?.deletingLastPathComponent() }
        let backup = try optionalColumn(stmt, 7) { URL(string: $0)?.deletingLastPathComponent() }
        let copyFinish = try optionalColumn(stmt, 9, PhotoCopyFinishAction.init(rawValue:))
        let ingestFinish = try optionalColumn(stmt, 10, IngestFinishAction.init(rawValue:))
        let ruleID = try optionalColumn(stmt, 11, UUID.init(uuidString:))
        guard completed >= 0, failed >= 0, total >= completed, total - completed >= failed else {
            throw FileOperationError.journal("Invalid transfer summary counts.")
        }
        return FileJobSummary(id: header.id, kind: header.kind, createdAt: header.createdAt,
                              completedCount: completed, failedCount: failed, totalCount: total,
                              primaryDirectory: primary, backupDirectory: backup,
                              isPhotoCopy: sqlite3_column_int(stmt, 8) != 0 || copyFinish != nil,
                              copyFinishAction: copyFinish, ingestFinishAction: ingestFinish, autoIngestRuleID: ruleID,
                              manualIngest: sqlite3_column_int(stmt, 12) != 0)
    }

    private func optionalColumn<Value>(_ stmt: OpaquePointer, _ column: Int32, _ parse: (String) -> Value?) throws -> Value? {
        guard let raw = sqlite3_column_text(stmt, column) else { return nil }
        guard let value = parse(String(cString: raw)) else { throw FileOperationError.journal("Invalid transfer summary.") }
        return value
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &stmt, nil))
        guard let stmt else { throw FileOperationError.journal("Could not prepare a statement.") }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(connection, sql, nil, nil, nil))
    }

    private func bind(_ text: String, to stmt: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text(stmt, index, text, -1, transient))
    }

    private func bind(_ item: FileJobItem, to stmt: OpaquePointer, at index: Int32) throws {
        try bind(JSONEncoder().encode(item), to: stmt, at: index)
    }

    private func bind(_ payload: Data, to stmt: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try payload.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(bytes.count), transient))
        }
    }

    private func next(_ stmt: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(stmt)
        if status == SQLITE_ROW { return true }
        try check(status, expected: SQLITE_DONE)
        return false
    }

    private func done(_ stmt: OpaquePointer) throws {
        try check(sqlite3_step(stmt), expected: SQLITE_DONE)
    }

    private func check(_ status: Int32, expected: Int32 = SQLITE_OK) throws {
        guard status == expected else {
            if isReadOnly, status == SQLITE_BUSY || status == SQLITE_INTERRUPT {
                try Task.checkCancellation()
            }
            throw FileOperationError.journal(String(cString: sqlite3_errmsg(connection)))
        }
    }
}

private final class JournalExecutionLease {
    let descriptor: Int32

    init(url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw ioError(url) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            throw FileOperationError.journal("A file operation is already running in another window or process.")
        }
        self.descriptor = descriptor
    }

    deinit { _ = close(descriptor) }
}
