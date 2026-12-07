import Darwin
import Foundation
import FrameReviewCore

struct IngestGridSlot: Equatable, Sendable {
    let id: String
    let filename: String
    let sortStem: String
    let reservationID: String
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
    private let slotsByReservation: [String: [IngestGridSlot]]

    init(job: FileJob) {
        jobID = job.id
        let images = job.items.filter {
            $0.role == .primary && $0.status != .complete &&
                PhotoFile.Kind.from(extension: $0.destination.pathExtension)?.isImage == true
        }
        var folders: [String: (url: URL, scanURL: URL, caseSensitive: Bool)] = [:]
        var byDirectory: [String: [IngestGridSlot]] = [:]
        var byReservation: [String: [IngestGridSlot]] = [:]
        var firstDirectory: URL?
        let groups = Dictionary(grouping: images, by: \.group)
        for group in groups.keys.sorted() {
            if Task.isCancelled { break }
            guard let items = groups[group], let first = items.first else { continue }
            let parent = first.destination.deletingLastPathComponent()
            let folder: (url: URL, scanURL: URL, caseSensitive: Bool)
            if let known = folders[parent.path] {
                folder = known
            } else {
                let canonical = parent.resolvingSymlinksInPath()
                // The scanner's file URLs carry the physical path, including firmlink aliases such as /tmp.
                guard let scanURL = Self.physicalDirectoryURL(parent) else { continue }
                folder = (canonical, scanURL, PhotoLibrary.caseSensitiveNames(at: canonical))
                folders[parent.path] = folder
            }
            let raw = items.filter { PhotoFile.Kind.from(extension: $0.destination.pathExtension) == .raw }
            let rasterCount = items.count - raw.count
            guard raw.count <= 1, rasterCount <= 1,
                  items.allSatisfy({ $0.destination.deletingLastPathComponent().path == parent.path }) else { continue }
            let filename = (raw.first ?? first).destination.lastPathComponent
            let destination = folder.url.appendingPathComponent(filename)
            let scanDestination = folder.scanURL.appendingPathComponent(filename)
            let id = PhotoLibrary.captureID(for: scanDestination, caseSensitive: folder.caseSensitive)
            let imageURLs = items.map { folder.url.appendingPathComponent($0.destination.lastPathComponent) }
            let reservationID = CopyDestinations.captureID(for: destination)
            guard imageURLs.allSatisfy({ image in
                let url = folder.scanURL.appendingPathComponent(image.lastPathComponent)
                return PhotoLibrary.captureID(for: url, caseSensitive: folder.caseSensitive) == id
            }) else { continue }
            let slot = IngestGridSlot(id: id, filename: filename, sortStem: IngestGridSlot.sortStem(forCaptureID: id),
                                      reservationID: reservationID, directory: folder.url, imageURLs: imageURLs)
            if firstDirectory == nil { firstDirectory = folder.url }
            byDirectory[folder.url.path, default: []].append(slot)
            byReservation[reservationID, default: []].append(slot)
        }
        firstPrimaryDirectory = firstDirectory
        slotsByDirectory = byDirectory.mapValues {
            $0.sorted { PhotoLibrary.filenameStemPrecedes($0.sortStem, $1.sortStem) }
        }
        slotsByReservation = byReservation
    }

    private static func physicalDirectoryURL(_ url: URL) -> URL? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        }
    }

    func slots(for directory: URL) -> [IngestGridSlot] {
        slotsByDirectory[directory.path] ?? slotsByDirectory[directory.resolvingSymlinksInPath().path] ?? []
    }

    func slots(released reservationIDs: Set<String>) -> [IngestGridSlot] {
        reservationIDs.flatMap { slotsByReservation[$0] ?? [] }
    }
}
