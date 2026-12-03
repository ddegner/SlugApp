import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore

/// Opt-in qualification on two explicitly supplied, disposable APFS volumes.
struct APFSIngestQualificationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_INGEST_QUALIFICATION_PRIMARY"] != nil))
    func independentlyVerifiesEverySourceOnBothDestinations() async throws {
        let env = ProcessInfo.processInfo.environment
        let primaryRoot = URL(filePath: try #require(env["FRAME_REVIEW_INGEST_QUALIFICATION_PRIMARY"]))
        let backupRoot = URL(filePath: try #require(env["FRAME_REVIEW_INGEST_QUALIFICATION_BACKUP"]))
        let photos = URL(filePath: try #require(env["FRAME_REVIEW_INGEST_QUALIFICATION_PHOTOS"]))
        let report = URL(filePath: try #require(env["FRAME_REVIEW_INGEST_QUALIFICATION_REPORT"]))
        let duration = Double(env["FRAME_REVIEW_INGEST_QUALIFICATION_SECONDS"] ?? "0") ?? 0
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeLocalizedFormatDescriptionKey]
        let primaryVolume = try primaryRoot.resourceValues(forKeys: keys)
        let backupVolume = try backupRoot.resourceValues(forKeys: keys)
        try #require(primaryVolume.volumeUUIDString != backupVolume.volumeUUIDString)
        try #require(primaryVolume.volumeLocalizedFormatDescription?.uppercased().contains("APFS") == true)
        try #require(backupVolume.volumeLocalizedFormatDescription?.uppercased().contains("APFS") == true)
        let id = UUID().uuidString
        let primary = primaryRoot.appending(path: "ReviewQualification-" + id)
        let backup = backupRoot.appending(path: "ReviewQualification-" + id)
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-IngestQualification-" + id)
        let source = root.appending(path: "Card")
        for folder in [primary, backup, source] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let inputs = try FileManager.default.contentsOfDirectory(at: photos, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(32)
        try #require(inputs.count == 32)
        var groups: [IngestGroup] = [], sourceHashes: [URL: String] = [:]
        func hash(_ url: URL) throws -> String {
            SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        for input in inputs {
            let image = source.appending(path: input.lastPathComponent)
            try FileManager.default.copyItem(at: input, to: image)
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            try Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:description><rdf:Alt><rdf:li xml:lang="x-default">Independent ingest qualification</rdf:li></rdf:Alt></dc:description></rdf:Description></rdf:RDF></x:xmpmeta>
                """.utf8).write(to: sidecar)
            sourceHashes[image] = try hash(image); sourceHashes[sidecar] = try hash(sidecar)
            groups.append(IngestGroup(files: [image, sidecar], sourceRoot: source))
        }
        let operations = try FileOperations(journalURL: root.appending(path: "Transfers.sqlite"))
        let started = Date()
        let pauseFile = env["FRAME_REVIEW_INGEST_QUALIFICATION_PAUSE"].map { URL(filePath: $0) }
        var activeSeconds: Double = 0
        var cycles: [[String: Any]] = [], cycle = 0
        repeat {
            while pauseFile.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
                try await Task.sleep(for: .milliseconds(100))
            }
            let cycleStarted = Date()
            cycle += 1
            let directory = "Round-" + String(cycle)
            let cycleGroups = groups.map { IngestGroup(files: $0.copy.files, relativeDirectory: [directory], sourceRoot: source) }
            let preview = try await operations.previewIngest(groups: cycleGroups, primary: primary, backup: backup)
            let job = try await operations.confirmIngest(preview, after: .openAtCompletion)
            let complete = try await operations.run(jobID: job.id)
            try #require(complete.isComplete)
            try #require(complete.items.count == 128)
            var files: [[String: String]] = []
            for item in complete.items {
                let expected = try #require(sourceHashes[item.source])
                let readback = try hash(item.destination)
                #expect(readback == expected)
                #expect(try hash(item.source) == expected)
                #expect(item.verifiedSHA256 == expected)
                files.append(["source": item.source.path, "destination": item.destination.path,
                              "role": item.role.rawValue, "expectedSHA256": expected, "readbackSHA256": readback])
            }
            activeSeconds += Date().timeIntervalSince(cycleStarted)
            cycles.append(["cycle": cycle, "job": job.id.uuidString, "files": files,
                           "elapsedSeconds": Date().timeIntervalSince(started)])
            let result: [String: Any] = ["completed": duration == 0 || activeSeconds >= duration,
                "requestedSeconds": duration, "activeSeconds": activeSeconds, "elapsedSeconds": Date().timeIntervalSince(started),
                "primaryVolumeUUID": primaryVolume.volumeUUIDString ?? "", "backupVolumeUUID": backupVolume.volumeUUIDString ?? "",
                "primary": primary.path, "backup": backup.path, "source": source.path, "cycles": cycles]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                .write(to: report, options: .atomic)
            if duration > 0 {
                // Cadence is the sustained workload; explicit benchmark pauses do not count.
                let rest = min(30, max(0, duration - activeSeconds))
                var waited: Double = 0
                while waited < rest {
                    let before = Date()
                    try await Task.sleep(for: .milliseconds(100))
                    if pauseFile.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
                        let elapsed = Date().timeIntervalSince(before)
                        waited += elapsed; activeSeconds += elapsed
                    }
                }
                if activeSeconds < duration {
                    for destination in [primary, backup] {
                        try FileManager.default.removeItem(at: destination.appending(path: directory))
                    }
                }
            }
        } while activeSeconds < duration
        var final = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        final["completed"] = true
        final["activeSeconds"] = activeSeconds
        final["elapsedSeconds"] = Date().timeIntervalSince(started)
        try JSONSerialization.data(withJSONObject: final, options: [.prettyPrinted, .sortedKeys]).write(to: report, options: .atomic)
    }
}
