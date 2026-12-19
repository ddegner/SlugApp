import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct ARWEmbeddingTests {
    @Test func unsupportedARWReportsFailureAndKeepsAllSelectedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unsupported = try fixture.makeFile("A.ARW")
        let pairedJPEG = try fixture.makeJPEG("A.JPG")
        let noSidecar = try fixture.makeFile("B.arw")
        let other = try fixture.makeFile("C.DNG")
        let savedSidecar = try await fixture.writeSidecar(for: unsupported)
        let untouched = [unsupported, pairedJPEG, noSidecar, other, savedSidecar]
        let before = try untouched.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let captures = tab.captures
        try #require(captures.map(\.filename) == ["A.ARW", "B.arw", "C.DNG"])
        #expect(captures[0].raster?.url == pairedJPEG)
        workspace.selectAll()
        tab.focus = captures[0].id
        workspace.requestMetadataEmbedding(in: .arw)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.format.commandTitle == "Embed Saved Metadata in Sony ARWs…")
        #expect(request.format.confirmationTitle == "Embed Saved Metadata in Sony ARWs?")
        #expect(request.scopeText.contains("verified Sony camera layout"))
        #expect(request.scopeText.contains("1 selected frame has no Sony ARW"))
        #expect(request.selectionIDs == captures.map(\.id))
        let candidates = [captures[0].id, captures[1].id]
        #expect(request.captures.map(\.id) == candidates)

        let operation = try #require(workspace.embedMetadata(request))
        #expect(workspace.metadataEmbeddingProgress?.format == .arw)
        #expect(workspace.metadataEmbeddingProgress?.total == 2)
        #expect(workspace.metadataPending == Set(candidates))
        await operation.value
        await workspace.focusedMetadataTask?.value

        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.displayedJobStatus?.message?.contains("0 Sony ARWs updated, 0 unchanged, 1 couldn’t be updated. 1 not attempted.") == true)
        #expect(workspace.displayedJobStatus?.message?.contains("A.ARW.") == true)
        #expect(try untouched.map { try Data(contentsOf: $0) } == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.sidecar(for: noSidecar).path))
        #expect(tab.selection == Set(request.selectionIDs))
        #expect(tab.focus == captures[0].id)
    }

    @Test func staleARWConfirmationDoesNotUseANewEligibleSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.makeFile("A.ARW")
        let second = try fixture.makeFile("B.ARW")
        let sidecars = try await [fixture.writeSidecar(for: first), fixture.writeSidecar(for: second)]
        let files = [first, second] + sidecars
        let originals = try files.map { try Data(contentsOf: $0) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let captures = tab.captures
        try #require(captures.map(\.filename) == ["A.ARW", "B.ARW"])
        workspace.select(captures[0].id)
        workspace.requestMetadataEmbedding(in: .arw)
        let request = try #require(workspace.metadataEmbeddingRequest)

        workspace.select(captures[1].id)
        #expect(workspace.canEmbedMetadata(in: .arw))
        #expect(workspace.embedMetadata(request) == nil)
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.metadataEmbeddingRequest == nil)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(workspace.notice?.contains("The selected files changed") == true)
        #expect(try files.map { try Data(contentsOf: $0) } == originals)
    }

    @Test(.serialized, arguments: ["FRAME_REVIEW_TEST_SONY_ARW", "FRAME_REVIEW_TEST_SONY_A1_ARW",
                                  "FRAME_REVIEW_TEST_SONY_A7IV_ARW"]
        .compactMap { ProcessInfo.processInfo.environment[$0] })
    func embedsSavedMetadataIntoDisposableCopyOfSupportedARW(_ path: String) async throws {
        let publicFixture = URL(filePath: path)
        let fixture = try Fixture()
        defer { fixture.remove() }
        let arw = fixture.photos.appending(path: "A.ARW")
        try FileManager.default.copyItem(at: publicFixture, to: arw)
        let original = try Data(contentsOf: arw)
        let xmpValueLocation = try xmpCountAndOffsetLocation(in: original)
        let pairedJPEG = try fixture.makeJPEG("A.JPG")
        let standalone = try fixture.makeJPEG("B.jpg")
        let savedSidecar = try await fixture.writeSidecar(for: arw)
        let untouched = [pairedJPEG, standalone, savedSidecar]
        let before = try untouched.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.captures.first { $0.primary.url == arw })
        try #require(pair.isPair)
        let originalPreviews = try await loadEmbeddedPreviews(for: pair, from: workspace.media)
        let originalDetail = try await workspace.media.image(
            for: reviewRequest(pair, representation: .detail, pixels: 1600, pairedJPEG: false), priority: .preview
        )
        let originalPixelDigest = try rawDetailPixelDigest(originalDetail)
        workspace.selectAll()
        tab.focus = pair.id
        let selected = tab.selection
        workspace.requestMetadataEmbedding(in: .arw)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.captures == [pair])
        let operation = try #require(workspace.embedMetadata(request))
        await operation.value
        await workspace.focusedMetadataTask?.value

        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
        let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
        #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 Sony ARW updated, 0 unchanged, 0 couldn’t be updated." })
        #expect(tab.selection == selected)
        #expect(tab.focus == pair.id)
        let refreshed = try #require(tab.byID[pair.id])
        #expect(refreshed.primary.revision != pair.primary.revision)
        #expect(refreshed.raster == pair.raster)
        expectCachedPreviews(originalPreviews, for: refreshed, in: workspace)
        let embedded = try await workspace.metadata.readARW(refreshed.primary)
        #expect(embedded.metadata.rating == 4)
        #expect(embedded.metadata.label == "Purple")
        #expect(embedded.metadata.caption == "Saved Sony RAW caption")
        #expect(embedded.metadata.keywords == ["Desk, editorial"])
        #expect(embedded.metadata.iptc[.city] == .text("Cambridge"))
        let updated = try Data(contentsOf: arw)
        try #require(updated.count > original.count)
        #expect(updated[..<xmpValueLocation.lowerBound] == original[..<xmpValueLocation.lowerBound])
        #expect(updated[xmpValueLocation.upperBound..<original.count] == original[xmpValueLocation.upperBound...])
        let writtenPacket = updated.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let count = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: xmpValueLocation.lowerBound, as: UInt32.self)))
            let offset = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: xmpValueLocation.lowerBound + 4, as: UInt32.self)))
            return (count: count, offset: offset)
        }
        #expect(writtenPacket.count > 4)
        #expect(writtenPacket.offset >= original.count)
        #expect(writtenPacket.offset + writtenPacket.count <= updated.count)
        #expect(try Data(contentsOf: publicFixture) == original)
        #expect(try untouched.map { try Data(contentsOf: $0) } == before)

        let independent = MediaPipeline()
        let refreshedPreviews = try await loadEmbeddedPreviews(for: refreshed, from: independent)
        for (before, after) in zip(originalPreviews, refreshedPreviews) {
            let beforeBytes = try #require(before.dataProvider?.data) as Data
            let afterBytes = try #require(after.dataProvider?.data) as Data
            #expect(beforeBytes == afterBytes)
        }
        let refreshedDetail = try await independent.image(
            for: reviewRequest(refreshed, representation: .detail, pixels: 1600, pairedJPEG: false), priority: .preview
        )
        #expect(refreshedDetail.pixelWidth == originalDetail.pixelWidth)
        #expect(refreshedDetail.pixelHeight == originalDetail.pixelHeight)
        #expect(try rawDetailPixelDigest(refreshedDetail) == originalPixelDigest)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil),
          .serialized, arguments: [false, true])
    func folderRefreshDuringARWPublicationRetainsOnlyVerifiedPixels(replaceDuringPublication: Bool) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
        let fixture = try Fixture()
        defer { fixture.remove() }
        let arw = fixture.photos.appending(path: "A.ARW")
        try FileManager.default.copyItem(at: URL(filePath: path), to: arw)
        let originalBytes = try Data(contentsOf: arw)
        _ = try await fixture.writeSidecar(for: arw)

        let exchanged = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            exchanged.withLock { $0 = true }
            _ = release.wait(timeout: .now() + .seconds(15))
        })
        let (workspace, tab) = try await fixture.open(embeddingMetadataWriter: writer)
        defer { workspace.close(tab) }
        let before = try #require(tab.captures.first)
        let originalPreviews = try await loadEmbeddedPreviews(for: before, from: workspace.media)

        workspace.select(before.id)
        workspace.requestMetadataEmbedding(in: .arw)
        let request = try #require(workspace.metadataEmbeddingRequest)
        let task = try #require(workspace.embedMetadata(request))
        defer { release.signal() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !exchanged.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(exchanged.withLock { $0 })
        let staged = try #require(PhotoFile(url: arw, kind: .raw))
        #expect(staged.revision != before.primary.revision)

        _ = try fixture.makeJPEG("B.jpg")
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        #expect(workspace.metadataEmbeddingProgress?.processed == 0)
        #expect(Set(tab.captures.map(\.filename)) == ["A.ARW", "B.jpg"])
        let during = try #require(tab.byID[before.id])
        #expect(during.primary == before.primary)
        expectCachedPreviews(originalPreviews, for: during, in: workspace)

        if replaceDuringPublication {
            // Reintroduce a valid camera file on a different inode while verification is paused.
            try originalBytes.write(to: arw, options: .atomic)
            workspace.scan(tab)
            while let scan = tab.scanTask { await scan.value }
            let outside = try #require(tab.byID[before.id])
            #expect(outside.primary.revision != staged.revision)
            #expect(outside.primary.revision != before.primary.revision)
            for request in embeddedPreviewRequests(for: outside) {
                #expect(workspace.media.peekCachedImage(for: request) == nil)
            }
            let outsidePreviews = try await loadEmbeddedPreviews(for: outside, from: workspace.media)
            for (old, fresh) in zip(originalPreviews, outsidePreviews) { #expect(old !== fresh) }

            #expect(workspace.metadataEmbeddingProgress?.processed == 0)
            release.signal()
            await task.value
            #expect(workspace.displayedJobStatus?.message?.contains("0 Sony ARWs updated, 0 unchanged, 1 couldn’t be verified.") == true)
            #expect(tab.byID[before.id]?.primary == outside.primary)
            expectCachedPreviews(outsidePreviews, for: outside, in: workspace)
            #expect(try Data(contentsOf: arw) == originalBytes)
        } else {
            release.signal()
            await task.value
            let completed = try #require(tab.byID[before.id])
            #expect(completed.primary == staged)
            expectCachedPreviews(originalPreviews, for: completed, in: workspace)
            #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
            let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
            #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 Sony ARW updated, 0 unchanged, 0 couldn’t be updated." })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func fixedDateUsesPhysicalSonyEditorialAndEXIFClocks() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.photos.appending(path: "Date.ARW")
        try FileManager.default.copyItem(at: URL(filePath: path), to: source)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        let sidecar = capture.sidecar
        let physicalClock = try #require(PhotoLibrary.captureDateCreatedText(for: source))
        let fixedDay = "2009-07-08"
        let patch = XMPPatch(dateCreatedSource: .fixedDay(fixedDay))
        let initialVersion = try await workspace.metadata.read(sidecar).version
        let fromEXIF = try await workspace.metadata.apply(
            patch, to: sidecar, expected: initialVersion, inheritingKeywordsFrom: capture.primary
        )
        #expect(fromEXIF.metadata.iptc[.dateCreated] == .text(fixedDay + physicalClock.dropFirst(10)))
        try FileManager.default.removeItem(at: sidecar)

        let embedded = try await workspace.metadata.readARW(capture.primary)
        let editorialClock = "12:34:56.0023-09:00"
        let authored = XMPPatch(iptc: [.dateCreated: .set(.text("2031-10-20T" + editorialClock))])
        let updated = try await workspace.metadata.embedARW(authored, in: capture.primary, expected: embedded.version).image
        let fromEditorial = try await workspace.metadata.apply(
            patch, to: sidecar, expected: initialVersion, inheritingKeywordsFrom: updated
        )
        #expect(fromEditorial.metadata.iptc[.dateCreated] == .text(fixedDay + "T" + editorialClock))
        #expect(PhotoLibrary.captureDateCreatedText(for: source) == physicalClock)
    }

    private func embeddedPreviewRequests(for capture: PhotoCapture) -> [ReviewImageRequest] {
        [reviewRequest(capture, representation: .thumbnail, pixels: 384, pairedJPEG: false),
         reviewRequest(capture, representation: .fit, pixels: 1600, pairedJPEG: false)]
    }

    private func loadEmbeddedPreviews(for capture: PhotoCapture, from pipeline: MediaPipeline) async throws -> [CGImage] {
        var previews: [CGImage] = []
        for request in embeddedPreviewRequests(for: capture) {
            let image = try await pipeline.image(
                for: request, priority: request.representation == .thumbnail ? .visible : .preview
            )
            #expect(image.source == .embeddedRAW)
            previews.append(image.image)
        }
        return previews
    }

    private func expectCachedPreviews(_ previews: [CGImage], for capture: PhotoCapture, in workspace: Workspace) {
        for (request, pixels) in zip(embeddedPreviewRequests(for: capture), previews) {
            #expect(workspace.media.peekCachedImage(for: request)?.image === pixels)
        }
    }

    private func rawDetailPixelDigest(_ detail: ReviewImage) throws -> SHA256.Digest {
        try #require(detail.source == .renderedRAW)
        let width = detail.pixelWidth
        let height = detail.pixelHeight
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(detail.image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let buffer = try #require(context.data)
        let bytes = Data(bytes: buffer, count: context.bytesPerRow * height)
        try #require(stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] != bytes[0] })
        return SHA256.hash(data: bytes)
    }

    private func xmpCountAndOffsetLocation(in data: Data) throws -> Range<Int> {
        let entry = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
            // The camera IFD0 begins at byte 8 in this little-endian fixture.
            guard bytes.count >= 14, bytes.prefix(8).elementsEqual([0x49, 0x49, 42, 0, 8, 0, 0, 0]) else { return nil }
            let count = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt16.self)))
            let end = 10 + count * 12
            guard end + 4 <= bytes.count else { return nil }
            return stride(from: 10, to: end, by: 12).first { row in
                UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: row, as: UInt16.self)) == 700
            }
        }
        let row = try #require(entry)
        return (row + 4)..<(row + 12)
    }

    private struct Fixture {
        let root: URL
        let photos: URL

        init() throws {
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-arw-embedding-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func makeFile(_ name: String) throws -> URL {
            let url = photos.appending(path: name)
            try Data("Disposable \(name)".utf8).write(to: url)
            return url
        }

        func makeJPEG(_ name: String) throws -> URL {
            let context = try #require(CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            let image = try #require(context.makeImage())
            let url = photos.appending(path: name)
            let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(encoder, image, nil)
            try #require(CGImageDestinationFinalize(encoder))
            return url
        }

        func sidecar(for image: URL) -> URL {
            image.deletingPathExtension().appendingPathExtension("xmp")
        }

        func writeSidecar(for image: URL) async throws -> URL {
            let url = sidecar(for: image)
            let store = XMPStore()
            let start = try await store.read(url)
            _ = try await store.apply(
                XMPPatch(rating: .set(4), label: .set("Purple"), caption: .set("Saved Sony RAW caption"),
                         keywords: .replace(["Desk, editorial"]), iptc: [.city: .set(.text("Cambridge"))]),
                to: url, expected: start.version
            )
            return url
        }

        @MainActor
        func open(embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility)) async throws -> (Workspace, ReviewTab) {
            let workspace = testWorkspace(
                supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
                embeddingMetadataWriter: embeddingMetadataWriter
            )
            workspace.transferWorkflow.reservations = [:]
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.canWrite)
            try #require(tab.completedOnce)
            return (workspace, tab)
        }
    }
}
