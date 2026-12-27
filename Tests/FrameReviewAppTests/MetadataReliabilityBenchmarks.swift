import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct MetadataReliabilityBenchmarks {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_METADATA_BENCHMARK"] == "1"))
    func applyingACaptionTemplateToFiveHundredPhotos() async throws {
        try await withFrames(count: 500, writer: XMPStore()) { workspace, tab, frames in
            workspace.preferences.metadataWriteMode = .sidecar
            tab.mode = .grid
            tab.selection = Set(frames.map(\.id))
            let template = CaptionTemplate(caption: "Assignment")
            let start = ContinuousClock.now
            let execution = try workspace.startBatchTemplate(template)
            let accepted = start.duration(to: .now)
            await workspace.metadataSaves.drainWrites()
            let completed = start.duration(to: .now)
            print("SLUG template 500 accepted \(accepted) completed \(completed)")
            #expect(execution.result?.isSuccessful == true)
            #expect(execution.verified == frames.count)
            for frame in frames {
                #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "Assignment")
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_METADATA_BENCHMARK"] == "1"), arguments: [false, true])
    func twoThousandPhotoWorkload(existingXMP: Bool) async throws {
        try await withFrames(count: 2_000, writer: XMPStore(), existingXMP: existingXMP) { workspace, tab, frames in
            workspace.preferences.autoAdvance = false
            tab.mode = .grid
            let clock = ContinuousClock()
            var navigation: [Double] = [], marking: [Double] = [], editing: [Double] = []
            func ms(_ start: ContinuousClock.Instant) -> Double {
                let d = start.duration(to: clock.now).components
                return Double(d.seconds) * 1_000 + Double(d.attoseconds) / 1e15
            }
            func report(_ key: String, _ times: [Double]) {
                let sorted = times.sorted()
                print("SLUG \(key) median \(sorted[sorted.count / 2]) p95 \(sorted[sorted.count * 95 / 100])")
            }
            tab.choose(frames[0].id, extending: false, toggling: false)
            for i in 1...500 {
                let start = clock.now
                workspace.moveFocus(by: 1, surfaceMode: .grid)
                navigation.append(ms(start))
                if i % 10 == 0 { await Task.yield() }
            }
            try #require(tab.focus == frames[500].id)
            let begin = clock.now
            for i in 500..<700 {
                tab.choose(frames[i].id, extending: false, toggling: false)
                let start = clock.now
                workspace.reviewCommandAction(i.isMultiple(of: 2) ? .rate4 : .colorRed, surfaceMode: .grid).perform()
                marking.append(ms(start))
                if i % 10 == 0 { await Task.yield() }
            }
            let drain = clock.now
            await workspace.metadataSaves.drainWrites()
            print("SLUG markDrain \(ms(drain)) markTotal \(ms(begin))")
            let captions = clock.now
            for i in 700..<760 {
                let frame = frames[i]
                tab.choose(frame.id, extending: false, toggling: false)
                workspace.loadFocusedMetadata()
                await workspace.focusedMetadataTask?.value
                try #require(workspace.inspectorDraft(for: frame) != nil)
                let start = clock.now
                workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.caption = "Caption \(i)" }
                workspace.finishMetadataAutosave(for: frame.id)
                editing.append(ms(start))
            }
            let finish = clock.now
            await workspace.metadataSaves.drainWrites()
            print("SLUG captionDrain \(ms(finish)) captionTotal \(ms(captions))")
            report("navigation", navigation)
            report("marking", marking)
            report("editing", editing)
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("SLUG peakBytes \(usage.ru_maxrss)")
            let reader = XMPStore()
            for i in 500..<760 {
                let frame = frames[i]
                try #require(FileManager.default.fileExists(atPath: frame.sidecar.path) == existingXMP)
                var saved = [try await reader.readEmbedded(frame.primary.url)]
                if existingXMP { saved.append(try await reader.read(frame.sidecar).metadata) }
                for data in saved {
                    if i >= 700 { try #require(data.caption == "Caption \(i)") }
                    else if i.isMultiple(of: 2) { try #require(data.rating == 4) }
                    else { try #require(data.label == "Red") }
                }
            }
            workspace.close(tab)
        }
    }

    // Hold independent edits behind a read so this measures revision propagation
    // through a full queue without timing the filesystem or view rendering.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_METADATA_BENCHMARK"] == "1"))
    func advancingQueuedMetadataCaptures() async throws {
        try await withFrames(count: 500, writer: XMPStore()) { workspace, tab, frames in
            let saves = workspace.metadataSaves
            let barrier = saves.worker.acceptFileBarrier(captures: frames)
            for photo in frames {
                workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: [photo]) { _ in }
            }
            let start = ContinuousClock.now
            for photo in frames {
                workspace.advanceHandoffMetadataCapture(photo.id) { $0 }
            }
            let elapsed = start.duration(to: .now)
            let waiting = saves.acceptedEdits.count
            saves.worker.finishFileBarrier(barrier)
            await saves.drainWrites()
            #expect(waiting == frames.count)
            #expect(!saves.hasWork)
            print("SLUG advance 500 \(elapsed)")
            workspace.close(tab)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_CACHE_BENCHMARK"] == "1"))
    func cacheWorkloads() async throws {
        let clock = ContinuousClock()
        func elapsed(_ start: ContinuousClock.Instant) -> Double {
            let duration = start.duration(to: clock.now).components
            return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
        }
        let workspace = testWorkspace()
        workspace.saveIngestCreatorDefaults(CaptionTemplate(creator: "Photographer", credit: "Agency", copyright: "Studio"),
                                             fields: IngestMetadataPresets.defaultsFields)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        defer { workspace.cancelTransferDraft(draft) }
        draft.ingestOptions = .initialDefaults
        var matches = 0
        let ingest = clock.now
        for index in 0..<500 {
            draft.ingestOptions.metadata.editTemplateText("Assignment \(index)", for: .headline)
            for _ in 0..<8 {
                let rules = workspace.ingestMetadataRules(for: draft)
                if rules.patch?.credit == .set("Agency") && rules.patch?.headline == .set("Assignment \(index)") {
                    matches += 1
                }
            }
        }
        print("CACHE ingest \(elapsed(ingest))")
        try #require(matches == 4_000)
        let writer = XMPStore()
        try await withFrames(count: 1_000, writer: writer) { _, _, frames in
            let start = clock.now
            for frame in frames {
                let plan = try await writer.planCaptureWrite(XMPPatch(rating: .set(4)), to: frame, policy: .sidecar)
                _ = try await writer.applyCaptureSidecar(plan)
            }
            print("CACHE xmp \(elapsed(start))")
            let reader = XMPStore()
            for frame in frames {
                try #require(try await reader.read(frame.sidecar).metadata.rating == 4)
            }
        }
    }

    private func withFrames(
        count: Int, writer: XMPStore, existingXMP: Bool = false,
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let context = try #require(CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        CGImageDestinationAddImage(encoder, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(encoder))
        for index in 0..<count {
            let image = photos.appending(path: String(format: "%04d.jpg", index))
            try (data as Data).write(to: image)
            if existingXMP {
                _ = try await writer.apply(.init(rating: .set(1)), to: image.appendingPathExtension("xmp"), expected: .missing)
            }
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), embeddingMetadataWriter: writer)
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(photos) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        let frames = tab.visible
        try #require(frames.count == count)
        try await test(workspace, tab, frames)
    }

}
