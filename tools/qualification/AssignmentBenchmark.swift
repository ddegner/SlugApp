import Foundation
import FrameReviewCore
import FrameReviewMetadata
import os

/// Exercise the real Ingest, sidecar, local delivery and recovery workers.
/// All writes go to a new directory. The supplied fixture folder is read only.
@main
struct AssignmentBenchmark {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { throw failure("Expected FIXTURES and NEW_OUTPUT_DIRECTORY") }
        let fixtures = URL(filePath: args[1], directoryHint: .isDirectory)
        let root = URL(filePath: args[2], directoryHint: .isDirectory)
        let manager = FileManager.default
        func make(_ folder: URL) throws -> URL {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
        _ = try make(root)
        let cards = try ["Card A", "Card B"].map { try make(root.appending(path: $0)) }
        let working = try make(root.appending(path: "Ingest"))
        let journal = root.appending(path: "Jobs.sqlite")
        var inputs = [IngestGroup]()
        for index in 0..<1_500 {
            let name = String(format: "Frame_%06d.jpg", index + 1)
            let card = cards[index / 750]
            let file = card.appending(path: name)
            try manager.copyItem(at: fixtures.appending(path: name), to: file)
            inputs.append(IngestGroup(files: [file], sourceRoot: card))
        }
        let operations = try FileOperations(journalURL: journal)
        let ready = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let start = ContinuousClock.now
        let preview = try await operations.previewIngest(groups: inputs, primary: working, sourceRoots: cards)
        let plan = try await operations.confirmIngest(preview)
        let ingest = try await operations.runReportingProgress(jobID: plan.id) { update in
            if !update.releasedCaptureIDs.isEmpty {
                ready.withLock { if $0 == nil { $0 = start.duration(to: .now) } }
            }
        }.job
        let verified = start.duration(to: .now)
        guard ingest.isComplete, ingest.completedCount == 1_500, let first = ready.withLock({ $0 }) else {
            throw failure("Ingest incomplete or no ready capture")
        }
        print("First verified capture available to the app \(first). All 1,500 verified \(verified).")
        let metadata = XMPStore()
        let photos = try await scan(working)
        guard photos.count == 1_500 else { throw failure("Unexpected count after Ingest") }
        var captions = [String: String]()
        for index in stride(from: 0, to: photos.count, by: 25) {
            let photo = photos[index]
            let caption = "Editorial select \(photo.filename)"
            let before = try await metadata.read(photo.sidecar)
            let saved = try await metadata.apply(XMPPatch(rating: .set(5), caption: .set(caption)),
                                                 to: photo.sidecar, expected: before.version, sourceFiles: [photo.primary])
            captions[photo.filename] = caption
            if index == 0 {
                let correction = caption + " corrected"
                _ = try await metadata.apply(XMPPatch(caption: .set(correction)), to: photo.sidecar,
                                             expected: saved.version, sourceFiles: [photo.primary])
                captions[photo.filename] = correction
            }
        }
        let selects = try await scan(working).filter { captions[$0.filename] != nil }
        guard selects.count == 60 else { throw failure("Expected 60 selects") }
        let groups = selects.map { PhotoCopyGroup(files: $0.files.map(\.url), reviewedCapture: $0) }
        for interrupted in [false, true] {
            let name = interrupted ? "Interrupted" : "Normal"
            let destination = try make(root.appending(path: name))
            let worker = try FileOperations(journalURL: journal) { item, stage in
                if interrupted, item.group == 30, case .beforePublish = stage { throw CocoaError(.fileWriteOutOfSpace) }
            }
            let submitted = ContinuousClock.now
            let draft = try await worker.previewPhotoCopy(groups: groups, destination: destination, conflicts: .fail)
            let delivery = try await worker.confirmPhotoCopy(draft, after: nil)
            let result = try await worker.run(jobID: delivery.id)
            let completed = submitted.duration(to: .now)
            let expected = interrupted ? 30 : 60
            guard result.isComplete != interrupted, result.completedCount == expected * 2 else {
                throw failure("Incorrect delivery counts in \(name)")
            }
            let before = try manager.contentsOfDirectory(atPath: destination.path).sorted()
            let reopened = try FileOperations(journalURL: journal)
            _ = try await reopened.recoverPhotoBatches()
            let after = try manager.contentsOfDirectory(atPath: destination.path).sorted()
            guard before == after, after.count == expected * 2 else { throw failure("Recovery changed published files") }
            for photo in selects.prefix(expected) {
                let output = destination.appending(path: photo.filename)
                let sidecar = destination.appending(path: photo.sidecar.lastPathComponent)
                let readback = try await metadata.read(sidecar).metadata
                guard readback.caption == captions[photo.filename], readback.rating == 5,
                      try Data(contentsOf: output) == Data(contentsOf: fixtures.appending(path: photo.filename)) else {
                    throw failure("Wrong bytes or metadata for \(photo.filename)")
                }
            }
            print("\(name) delivery settled in \(completed). Verified \(expected) of 60 image and caption pairs.")
        }
        for item in ingest.items {
            let original = try Data(contentsOf: fixtures.appending(path: item.source.lastPathComponent))
            guard try Data(contentsOf: item.source) == original, try Data(contentsOf: item.destination) == original else {
                throw failure("Changed image \(item.source.lastPathComponent)")
            }
        }
        print("Verified all 1,500 card and working images against the fixtures.")
    }

    static func scan(_ folder: URL) async throws -> [PhotoCapture] {
        for try await result in PhotoLibrary.scan(folder) where result.isComplete { return result.captures }
        throw failure("Folder enumeration did not finish")
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "AssignmentBenchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
