import CoreGraphics
import Darwin
import Foundation
import FrameReviewCore
import ImageIO
import UniformTypeIdentifiers

private let visibleCount = 24
private let stepCount = 40
private let thumbnailPixels = 384
private let fitPixels = 1_600

private struct Viewport: Codable {
    let firstDecodedMS: Double?
    let allRequestsFinishedMS: Double
    let decoded: Int
    let requested: Int
}

private struct Samples: Codable {
    let medianMS: Double?
    let p95MS: Double?
    let maximumMS: Double?
    let decoded: Int
    let requested: Int

    init(_ values: [Double], requested: Int) {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.isEmpty {
            medianMS = nil
            p95MS = nil
        } else {
            medianMS = sorted.count.isMultiple(of: 2)
                ? (sorted[middle - 1] + sorted[middle]) / 2
                : sorted[middle]
            p95MS = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        }
        maximumMS = sorted.last
        decoded = values.count
        self.requested = requested
    }
}

private struct Trial: Codable {
    let captures: Int
    let totalSourceBytes: Int64
    let firstResultsMS: Double
    let scanCompleteMS: Double
    let viewport: Viewport
    let uncachedSequentialFit: Samples
    let repeatedSequentialFit: Samples
}

private struct Report: Codable {
    let folder: String
    let macOS: String
    let viewportThumbnailPixels: Int
    let sequentialFitPixels: Int
    let prefersPairedJPEG: Bool
    let processPeakResidentBytes: Int
    let trials: [Trial]
}

private enum CopyWorkload: String, Codable {
    case numbered, matched

    var captureCount: Int { self == .numbered ? 24 : 1_000 }
    var rawBytes: Int { self == .numbered ? 16 * 1_024 * 1_024 : 4_096 }
    var jpegBytes: Int { self == .numbered ? 256 * 1_024 : 2_048 }
}

private struct CopyTrial: Codable {
    let previewMS: Double
    let confirmationMS: Double
    let runMS: Double
}

private struct CopyReport: Codable {
    let workload: CopyWorkload
    let macOS: String
    let captures: Int
    let files: Int
    let sourceBytes: Int
    let trials: [CopyTrial]
}

private enum BenchmarkError: LocalizedError {
    case usage
    case outputExists
    case fixtureEncoding
    case noCaptures
    case copyVerification

    var errorDescription: String? {
        switch self {
        case .usage:
            """
            Usage:
              FrameReviewBenchmark generate <new-folder> <photo-count>
              FrameReviewBenchmark measure <photo-folder> [trial-count] [--embedded-raw]
              FrameReviewBenchmark measure-copy <numbered|matched> [trial-count]
            """
        case .outputExists:
            "Choose a new path for the generated fixture folder."
        case .fixtureEncoding:
            "The synthetic JPEG fixture could not be encoded."
        case .noCaptures:
            "The folder contains no supported photo captures."
        case .copyVerification:
            "The repeat Copy did not verify all expected destination files."
        }
    }
}

private func ms(since start: ContinuousClock.Instant) -> Double {
    let elapsed = start.duration(to: .now).components
    return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
}

private func request(
    _ capture: PhotoCapture, as representation: ReviewImageRepresentation, pixels: Int, pairedJPEG: Bool
) -> ReviewImageRequest {
    let file = pairedJPEG ? capture.raster ?? capture.primary : capture.primary
    return ReviewImageRequest(
        url: file.url, revision: file.revision, isRAW: file.kind == .raw,
        representation: representation, maximumPixelSize: pixels
    )
}

private func decodeViewport(
    _ images: [PhotoCapture], media: MediaPipeline, since start: ContinuousClock.Instant, pairedJPEG: Bool
) async -> Viewport {
    await withTaskGroup(of: Double?.self) { results in
        for capture in images {
            let image = request(capture, as: .thumbnail, pixels: thumbnailPixels, pairedJPEG: pairedJPEG)
            results.addTask {
                guard (try? await media.image(for: image, priority: .visible)) != nil else { return nil }
                return ms(since: start)
            }
        }
        var first: Double?
        var decoded = 0
        for await result in results {
            if let value = result {
                first = min(first ?? value, value)
                decoded += 1
            }
        }
        return Viewport(
            firstDecodedMS: first, allRequestsFinishedMS: ms(since: start),
            decoded: decoded, requested: images.count
        )
    }
}

private func stepThrough(
    _ images: [PhotoCapture], media: MediaPipeline, pairedJPEG: Bool
) async -> Samples {
    var latencies: [Double] = []
    latencies.reserveCapacity(images.count)
    for capture in images {
        let image = request(capture, as: .fit, pixels: fitPixels, pairedJPEG: pairedJPEG)
        let start = ContinuousClock.now
        if (try? await media.image(for: image, priority: .preview)) != nil {
            latencies.append(ms(since: start))
        }
    }
    return Samples(latencies, requested: images.count)
}

private func runTrial(_ folder: URL, cache: URL, pairedJPEG: Bool) async throws -> Trial {
    let media = MediaPipeline(cacheDirectory: cache)
    let start = ContinuousClock.now
    var first: Double?
    var viewportTask: Task<Viewport, Never>?
    var complete: [PhotoCapture] = []
    var completeMS = 0.0
    for try await scan in PhotoLibrary.scan(folder) {
        guard !scan.captures.isEmpty else { continue }
        if first == nil {
            first = ms(since: start)
            let viewport = Array(scan.captures.prefix(visibleCount))
            viewportTask = Task {
                await decodeViewport(viewport, media: media, since: start, pairedJPEG: pairedJPEG)
            }
        }
        if scan.isComplete {
            complete = scan.captures
            completeMS = ms(since: start)
        }
    }
    guard let first, let viewportTask else { throw BenchmarkError.noCaptures }
    let viewport = await viewportTask.value
    let count = min(stepCount, complete.count)
    // Spread samples across the folder to exercise distinct paths and revisions.
    let sequence = (0..<count).map { complete[$0 * complete.count / count] }
    let uncached = await stepThrough(sequence, media: media, pairedJPEG: pairedJPEG)
    let repeated = await stepThrough(sequence, media: media, pairedJPEG: pairedJPEG)
    return Trial(
        captures: complete.count, totalSourceBytes: complete.reduce(0) { $0 + $1.totalBytes },
        firstResultsMS: first, scanCompleteMS: completeMS, viewport: viewport,
        uncachedSequentialFit: uncached, repeatedSequentialFit: repeated
    )
}

private func generate(_ folder: URL, count: Int) throws {
    guard !FileManager.default.fileExists(atPath: folder.path) else { throw BenchmarkError.outputExists }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let variants = try (0..<12).map(makeJPEG)
    for number in 1...count {
        let name = String(format: "Frame_%06d.jpg", number)
        try variants[number % variants.count].write(
            to: folder.appendingPathComponent(name), options: .withoutOverwriting
        )
    }
    print("Generated \(count) synthetic JPEGs in \(folder.path)")
}

private func makeJPEG(_ variant: Int) throws -> Data {
    let width = 1_800
    let height = 1_200
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let canvas = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { throw BenchmarkError.fixtureEncoding }
    for row in 0..<12 {
        for column in 0..<18 {
            let red = CGFloat((column * 11 + row * 7 + variant * 13) % 255) / 255
            let green = CGFloat((column * 17 + row * 13 + variant * 9) % 255) / 255
            let blue = CGFloat((column * 7 + row * 23 + variant * 11) % 255) / 255
            canvas.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            canvas.fill(CGRect(x: column * 100, y: row * 100, width: 100, height: 100))
        }
    }
    let bytes = NSMutableData()
    guard let image = canvas.makeImage(),
          let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw BenchmarkError.fixtureEncoding }
    CGImageDestinationAddImage(
        encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary
    )
    guard CGImageDestinationFinalize(encoder) else { throw BenchmarkError.fixtureEncoding }
    return bytes as Data
}

@main
private struct FrameReviewBenchmark {
    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else { throw BenchmarkError.usage }
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
        switch arguments[0] {
        case "generate":
            guard arguments.count == 3, let count = Int(arguments[2]), (1...100_000).contains(count)
            else { throw BenchmarkError.usage }
            try generate(folder, count: count)
        case "measure":
            var inputs = Array(arguments.dropFirst(2))
            let pairedJPEG = inputs.last != "--embedded-raw"
            if !pairedJPEG { inputs.removeLast() }
            let trials = inputs.isEmpty ? 3 : Int(inputs[0])
            guard inputs.count <= 1, let trials, (1...20).contains(trials)
            else { throw BenchmarkError.usage }
            try await measure(folder, trials: trials, pairedJPEG: pairedJPEG)
        case "measure-copy":
            let trials = arguments.count == 2 ? 3 : Int(arguments[2])
            guard arguments.count <= 3, let workload = CopyWorkload(rawValue: arguments[1]),
                  let trials, (1...20).contains(trials) else { throw BenchmarkError.usage }
            try await measureCopy(workload, trials: trials)
        default:
            throw BenchmarkError.usage
        }
    }

    private static func measure(_ folder: URL, trials: Int, pairedJPEG: Bool) async throws {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameReviewBenchmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cache) }

        var results: [Trial] = []
        for number in 1...trials {
            results.append(try await runTrial(
                folder, cache: cache.appendingPathComponent(String(number)), pairedJPEG: pairedJPEG
            ))
        }
        var processUsage = rusage()
        getrusage(RUSAGE_SELF, &processUsage)
        let report = Report(
            folder: folder.path, macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            viewportThumbnailPixels: thumbnailPixels, sequentialFitPixels: fitPixels,
            prefersPairedJPEG: pairedJPEG, processPeakResidentBytes: processUsage.ru_maxrss,
            trials: results
        )
        try writeReport(report)
    }

    private static func measureCopy(_ workload: CopyWorkload, trials: Int) async throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appending(path: "FrameReviewCopyBenchmark-\(UUID().uuidString)")
        let source = scratch.appending(path: "Source", directoryHint: .isDirectory)
        let destination = scratch.appending(path: "Destination", directoryHint: .isDirectory)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        try files.createDirectory(at: source, withIntermediateDirectories: false)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)

        let raw = Data(repeating: 0x63, count: workload.rawBytes)
        let jpeg = Data(repeating: 0x54, count: workload.jpegBytes)
        let differentJPEG = Data(repeating: 0x45, count: workload.jpegBytes)
        let sidecar = Data("Synthetic XMP fixture".utf8)
        let sourceMembers = [("ARW", raw), ("JPG", jpeg), ("xmp", sidecar)]
        var groups: [PhotoCopyGroup] = []
        for index in 0..<workload.captureCount {
            let name = "Frame-\(index)"
            var members: [URL] = []
            for (ext, data) in sourceMembers {
                let input = source.appending(path: "\(name).\(ext)")
                try data.write(to: input)
                members.append(input)
                let suffix = workload == .numbered ? "_3" : ""
                try files.copyItem(at: input, to: destination.appending(path: "\(name)\(suffix).\(ext)"))
                if workload == .numbered {
                    for competingSuffix in ["", "_2"] {
                        let competing = destination.appending(path: "\(name)\(competingSuffix).\(ext)")
                        if ext == "JPG" {
                            let bytes = competingSuffix.isEmpty ? differentJPEG.dropLast() : differentJPEG
                            try bytes.write(to: competing)
                        } else {
                            try files.copyItem(at: input, to: competing)
                        }
                    }
                }
            }
            groups.append(PhotoCopyGroup(files: members))
        }

        let fileCount = groups.count * sourceMembers.count
        var results: [CopyTrial] = []
        for trial in 1...trials {
            let journal = scratch.appending(path: "trial-\(trial).sqlite")
            let operations = try FileOperations(journalURL: journal)
            let previewStart = ContinuousClock.now
            let preview = try await operations.previewPhotoCopy(groups: groups, destination: destination, conflicts: .review)
            let previewMS = ms(since: previewStart)
            guard preview.nameConflicts.isEmpty, preview.alreadyPresentFileCount == fileCount,
                  preview.items.count == fileCount, preview.captureRanges.count == groups.count else {
                throw BenchmarkError.copyVerification
            }
            let confirmationStart = ContinuousClock.now
            let job = try await operations.confirmPhotoCopy(preview, after: nil)
            let confirmationMS = ms(since: confirmationStart)
            let runStart = ContinuousClock.now
            let result = try await operations.runReportingProgress(jobID: job.id) { _ in }
            let runMS = ms(since: runStart)
            guard result.job.isComplete, result.job.completedCount == fileCount else {
                throw BenchmarkError.copyVerification
            }
            results.append(CopyTrial(previewMS: previewMS, confirmationMS: confirmationMS, runMS: runMS))
        }
        try writeReport(CopyReport(
            workload: workload, macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            captures: groups.count, files: fileCount,
            sourceBytes: groups.count * sourceMembers.reduce(0) { $0 + $1.1.count }, trials: results
        ))
    }

    private static func writeReport(_ report: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
