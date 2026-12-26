import Foundation
import Testing
@testable import FrameReviewCore

struct IngestSourceHistoryTests {
    @Test(arguments: ["verified", "different jobs", "failed HIF", "changed RAW", "changed HIF", "changed XMP"])
    func incrementalIngestRequiresBothVerifiedGroupsFromTheSameEarlierJob(_ scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("A.ARW", bytes: Data([1]))
        let hif = try fixture.write("A.HiF", bytes: Data([2]))
        let xmp = try fixture.write("A.xmp", bytes: Data([3]))
        let worker = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if scenario == "failed HIF", item.source == hif, case .beforePublish = checkpoint {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let earlier = [IngestSourceCapture(id: "raw", sourceRoot: fixture.source, members: [raw, xmp]),
                       IngestSourceCapture(id: "hif", sourceRoot: fixture.source, members: [hif])]
        let history = try await worker.ingestSourceHistory(for: earlier, primary: fixture.primary, backup: nil, incremental: false)
        let groups = try earlier.map { capture in
            IngestGroup(files: capture.members, outputStem: capture.id, sourceReceipt: try #require(history[capture.id]?.receipt))
        }
        for batch in scenario == "different jobs" ? groups.map({ [$0] }) : [groups] {
            let preview = try await worker.previewIngest(groups: batch, primary: fixture.primary)
            let job = try await worker.confirmIngest(preview)
            let result = try await worker.run(jobID: job.id)
            try #require(result.isComplete == (scenario != "failed HIF"))
        }
        for (name, url) in [("changed RAW", raw), ("changed HIF", hif), ("changed XMP", xmp)] where scenario == name {
            try Data([9]).write(to: url, options: .atomic)
        }
        let photo = try #require(try PhotoLibrary.currentCapture(containing: hif))
        let pair = IngestSourceCapture(id: photo.id, sourceRoot: fixture.source, members: photo.files.map(\.url))
        let reader = try FileOperations(journalURL: fixture.journal)
        let repeated = try await reader.ingestSourceHistory(for: [pair], primary: fixture.second, backup: nil, incremental: true)
        let entry = try #require(repeated[pair.id])
        #expect(entry.match == (scenario == "verified" ? .completed : .new))
        #expect(entry.receipt?.members.count == 3)
        try entry.receipt?.revalidate()
    }

    @Test func nonincrementalIngestRecordsGlobalHistoryAfterVerification() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", bytes: Data("camera image".utf8))
        let input = IngestSourceCapture(id: "frame", sourceRoot: fixture.source, members: [raw])
        let writer = try FileOperations(journalURL: fixture.journal)
        let history = try await writer.ingestSourceHistory(for: [input], primary: fixture.primary, backup: nil,
                                                          incremental: false)
        let receipt = try #require(history[input.id]?.receipt)
        #expect(history[input.id]?.match == .new)
        let preview = try await writer.previewIngest(groups: [IngestGroup(files: [raw], sourceReceipt: receipt)],
                                                    primary: fixture.primary)
        let job = try await writer.confirmIngest(preview)

        let pending = try await writer.ingestSourceHistory(for: [input], primary: fixture.primary, backup: nil,
                                                          incremental: true)
        #expect(pending[input.id]?.match == .incomplete(jobID: job.id))
        let unrelated = try await writer.ingestSourceHistory(for: [input], primary: fixture.second, backup: nil,
                                                            incremental: true)
        #expect(unrelated[input.id]?.match == .new)

        let complete = try await writer.run(jobID: job.id)
        #expect(complete.isComplete)
        let output = try #require(complete.items.first?.destination)
        try FileManager.default.removeItem(at: output)

        let reader = try FileOperations(journalURL: fixture.journal)
        let repeated = try await reader.ingestSourceHistory(for: [input], primary: fixture.second, backup: fixture.primary,
                                                           incremental: true)
        #expect(repeated[input.id]?.match == .completed)
        try repeated[input.id]?.receipt?.revalidate()
    }

    @Test func successfulCaptureRemainsCompleteWhenAnotherCaptureFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let complete = try fixture.write("Complete.ARW", bytes: Data("first".utf8))
        let failed = try fixture.write("Failed.ARW", bytes: Data("second".utf8))
        let companion = try fixture.write("Failed.HIF", bytes: Data("companion".utf8))
        let first = IngestSourceCapture(id: "complete", sourceRoot: fixture.source, members: [complete])
        let second = IngestSourceCapture(id: "failed", sourceRoot: fixture.source, members: [failed, companion])
        let writer = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source.lastPathComponent == "Failed.HIF", case .beforePublish = checkpoint {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let history = try await writer.ingestSourceHistory(for: [first, second], primary: fixture.primary, backup: nil,
                                                          incremental: false)
        let receipt1 = try #require(history[first.id]?.receipt)
        let receipt2 = try #require(history[second.id]?.receipt)
        let preview = try await writer.previewIngest(groups: [IngestGroup(files: [complete], sourceReceipt: receipt1),
                                                              IngestGroup(files: [failed, companion], sourceReceipt: receipt2)],
                                                    primary: fixture.primary)
        let job = try await writer.confirmIngest(preview)
        let partial = try await writer.run(jobID: job.id)
        #expect(!partial.isComplete)
        let repeated = try await writer.ingestSourceHistory(for: [first, second], primary: fixture.primary, backup: fixture.second,
                                                           incremental: true)
        #expect(repeated[first.id]?.match == .completed)
        #expect(repeated[second.id]?.match == .incomplete(jobID: job.id))
    }

    @Test func legacyJobPromotesOnlyAnExactlyMatchedCapture() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.ARW", bytes: Data("original".utf8))
        let descriptor = IngestSourceCapture(id: "legacy", sourceRoot: fixture.source, members: [source])
        let writer = try FileOperations(journalURL: fixture.journal)
        let previous = try await writer.previewIngest(groups: [IngestGroup(files: [source])], primary: fixture.primary)
        let job = try await writer.confirmIngest(previous)
        #expect(try await writer.run(jobID: job.id).isComplete)

        let first = try await writer.ingestSourceHistory(for: [descriptor], primary: nil, backup: nil, incremental: true)
        #expect(first[descriptor.id]?.match == .completed)
        let reader = try FileOperations(journalURL: fixture.journal)
        let again = try await reader.ingestSourceHistory(for: [descriptor], primary: fixture.second, backup: nil, incremental: true)
        #expect(again[descriptor.id]?.match == .completed)

        let originalDate = try #require(try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try Data("modified".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: source.path)
        let changed = try await reader.ingestSourceHistory(for: [descriptor], primary: fixture.primary, backup: nil, incremental: true)
        #expect(changed[descriptor.id]?.match == .new)
    }

    @Test func fullDigestDetectsChangesOutsideTheFormerSampleWithoutAPathSizeOrMtimeChange() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var content = Data(repeating: 0x2b, count: 512 * 1024)
        let source = try fixture.write("Sample.ARW", bytes: content)
        let descriptor = IngestSourceCapture(id: "sample", sourceRoot: fixture.source, members: [source])
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let earlier = try #require(try IngestSourceCaptureReceipt.capture(descriptor, hashLocalFiles: true))
        try earlier.revalidate()

        content[128 * 1024] = 0x2c
        try content.write(to: source)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let later = try #require(try IngestSourceCaptureReceipt.capture(descriptor, hashLocalFiles: true))
        #expect(earlier.sourceKey == later.sourceKey)
        #expect(earlier.members[0].version.hasSameModification(as: later.members[0].version))
        #expect(earlier.members[0].contentSHA256 != later.members[0].contentSHA256)
        #expect(!later.matches(earlier))
        #expect(throws: FileOperationError.self) { try earlier.revalidate() }

        let original = earlier.members[0]
        let legacyMember = IngestSourceCaptureReceipt.Member(
            url: original.url, relativePath: original.relativePath, version: original.version,
            contentSHA256: nil, fingerprint: Data(repeating: 0, count: 32)
        )
        let legacy = IngestSourceCaptureReceipt(volumeUUID: earlier.volumeUUID, sourceRoot: earlier.sourceRoot,
                                               trustedLocalVersion: false, members: [legacyMember])
        #expect(!earlier.matches(legacy))
        #expect(earlier.matches(legacy, legacyDigest: { _ in original.contentSHA256 }))
        #expect(!later.matches(legacy, legacyDigest: { _ in original.contentSHA256 }))

        // A card can report the same file version for different contents.
        let current = later.members[0]
        let stale = IngestSourceCaptureReceipt.Member(
            url: current.url, relativePath: current.relativePath, version: current.version,
            contentSHA256: original.contentSHA256, fingerprint: nil
        )
        let skipped = IngestSourceCaptureReceipt(volumeUUID: later.volumeUUID, sourceRoot: later.sourceRoot,
                                                trustedLocalVersion: false, members: [stale])
        #expect(throws: FileOperationError.self) { try skipped.revalidate(verifyContents: true) }
    }

    @Test func onlyTheLatestAcceptedIngestCanContinue() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let worker = try FileOperations(journalURL: f.journal) { _, point in
            if case .afterPublish = point { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let source = try f.write("A.JPG", bytes: Data([1]))
        let other = try f.write("B.JPG", bytes: Data([2]))
        let plan = try await worker.previewIngest(groups: [IngestGroup(files: [source]), IngestGroup(files: [other])],
                                                   primary: f.primary)
        let job = try await worker.confirmIngest(plan)
        let run = Task { try await worker.run(jobID: job.id) }
        await #expect(throws: CancellationError.self) { try await run.value }
        let stopped = try #require(try await worker.job(id: job.id))
        _ = try await worker.planCopy(groups: [[other]], primary: f.second)
        _ = try await worker.planRename(groups: [[other]], recipe: .init(prefix: "Renamed_"))
        let fresh = try await worker.previewIngest(groups: [IngestGroup(files: [source])], primary: f.second)
        let continuation = try await worker.prepareIngestContinuation(stopped)
        #expect(try await worker.stoppedIngest()?.id == job.id)
        _ = try await worker.confirmIngest(fresh)
        #expect(try await worker.stoppedIngest() == nil)
        await #expect(throws: FileOperationError.self) { try await worker.confirmIngest(continuation) }
        #expect(!FileManager.default.fileExists(atPath: f.primary.appending(path: "B.JPG").path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_MEASURE_INGEST"] == "1"),
          arguments: [250, 500, 1000, 1500])
    func continuationPlanning(size: Int) async throws {
        let f = try Fixture()
        defer { f.remove() }
        let worker = try FileOperations(journalURL: f.journal) { _, point in
            if case .afterPublish = point { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let captures = try (0..<size).map { index in
            let file = try f.write("Photo_\(index).JPG", bytes: Data(String(index).utf8))
            return IngestSourceCapture(id: String(index), sourceRoot: f.source, members: [file])
        }
        let history = try await worker.ingestSourceHistory(for: captures, primary: f.primary, backup: nil, incremental: true)
        let groups = captures.map { IngestGroup(files: $0.members, sourceRoot: f.source, sourceReceipt: history[$0.id]?.receipt) }
        let start = ContinuousClock.now
        let preview = try await worker.previewIngest(groups: groups, primary: f.primary, renamesNewConflicts: true)
        let fresh = ContinuousClock.now - start
        let job = try await worker.confirmIngest(preview)
        let run = Task { try await worker.run(jobID: job.id) }
        await #expect(throws: CancellationError.self) { try await run.value }
        let resume = ContinuousClock.now
        let stopped = try #require(try await worker.job(id: job.id))
        let continued = try await worker.prepareIngestContinuation(stopped)
        let elapsed = ContinuousClock.now - resume
        #expect(continued.items.map(\.destination) == preview.items.map(\.destination))
        print("Ingest planning for \(size) captures, fresh \(fresh), Continue including journal read \(elapsed)")
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FrameReviewSourceHistory-" + UUID().uuidString, isDirectory: true)

        var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
        var primary: URL { root.appendingPathComponent("Primary", isDirectory: true) }
        var second: URL { root.appendingPathComponent("Second", isDirectory: true) }
        var journal: URL { root.appendingPathComponent("Journal/operations.sqlite3") }

        init() throws {
            for directory in [source, primary, second] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func write(_ name: String, bytes: Data) throws -> URL {
            let url = source.appendingPathComponent(name, isDirectory: false)
            try bytes.write(to: url)
            return url
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
