import Foundation
import FrameReviewCore

struct IngestGridSlot: Equatable, Sendable {
    let id: String
    let filename: String
    let sortStem: String
    let directory: URL
    let imageURLs: [URL]

    static func sortStem(forCaptureID id: String) -> String {
        String(id.split(separator: "/").last ?? "")
    }
}

/// A display projection of the accepted manual job. Captures still come from the folder scanner.
struct IngestGridPlan: Sendable {
    let jobID: UUID
    let firstPrimaryDirectory: URL?
    private let slotsByDirectory: [String: [IngestGridSlot]]

    init(job: FileJob) {
        jobID = job.id
        let images = job.items.filter {
            $0.role == .primary && $0.status != .complete &&
                PhotoFile.Kind.from(extension: $0.destination.pathExtension)?.isImage == true
        }
        var folders: [String: (url: URL, caseSensitive: Bool)] = [:]
        var byDirectory: [String: [IngestGridSlot]] = [:]
        var firstDirectory: URL?
        let groups = Dictionary(grouping: images, by: \.group)
        for group in groups.keys.sorted() {
            if Task.isCancelled { break }
            guard let items = groups[group], let first = items.first else { continue }
            let parent = first.destination.deletingLastPathComponent()
            let folder: (url: URL, caseSensitive: Bool)
            if let known = folders[parent.path] {
                folder = known
            } else {
                let canonical = parent.resolvingSymlinksInPath()
                folder = (canonical, PhotoLibrary.caseSensitiveNames(at: canonical))
                folders[parent.path] = folder
            }
            let raw = items.filter { PhotoFile.Kind.from(extension: $0.destination.pathExtension) == .raw }
            let rasterCount = items.count - raw.count
            guard raw.count <= 1, rasterCount <= 1,
                  items.allSatisfy({ $0.destination.deletingLastPathComponent().path == parent.path }) else { continue }
            let filename = (raw.first ?? first).destination.lastPathComponent
            let destination = folder.url.appendingPathComponent(filename)
            let stem = PhotoLibrary.captureID(for: destination, caseSensitive: folder.caseSensitive)
            let imageURLs = items.map { folder.url.appendingPathComponent($0.destination.lastPathComponent) }
            guard imageURLs.allSatisfy({ PhotoLibrary.captureID(for: $0, caseSensitive: folder.caseSensitive) == stem }) else { continue }
            // Two independent photos can have the same sort stem.
            let slot = IngestGridSlot(id: "ingest:\(job.id):\(group)", filename: filename,
                                      sortStem: IngestGridSlot.sortStem(forCaptureID: stem),
                                      directory: folder.url, imageURLs: imageURLs)
            if firstDirectory == nil { firstDirectory = folder.url }
            byDirectory[folder.url.path, default: []].append(slot)
        }
        firstPrimaryDirectory = firstDirectory
        slotsByDirectory = byDirectory.mapValues {
            $0.sorted { PhotoLibrary.filenameStemPrecedes($0.sortStem, $1.sortStem) }
        }
    }

    func slots(for directory: URL) -> [IngestGridSlot] {
        slotsByDirectory[directory.path] ?? slotsByDirectory[directory.resolvingSymlinksInPath().path] ?? []
    }
}
