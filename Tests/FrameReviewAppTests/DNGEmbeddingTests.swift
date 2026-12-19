import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct DNGEmbeddingTests {
    @Test func mixedSelectionPreflightsAllDNGsBeforeWritingAndKeepsReviewIdentity() async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "frame-review-dng-embedding-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dng = photos.appending(path: "A.DNG")
        let pairedJPEG = photos.appending(path: "A.JPG")
        let arw = photos.appending(path: "B.ARW")
        let standaloneJPEG = photos.appending(path: "C.jpg")
        let unsupportedDNG = photos.appending(path: "D.DNG")
        let originalDNG = makeDNG()
        try originalDNG.write(to: dng)
        try makeJPEG(at: pairedJPEG)
        try Data("Synthetic proprietary RAW".utf8).write(to: arw)
        try makeJPEG(at: standaloneJPEG)
        try makeDNG(version: 2).write(to: unsupportedDNG)

        let store = XMPStore()
        let supportedSidecar = sidecar(for: dng)
        for image in [dng, arw, standaloneJPEG, unsupportedDNG] {
            let target = sidecar(for: image)
            let prior = try await store.read(target)
            _ = try await store.apply(
                XMPPatch(rating: .set(5), label: .set("Purple"), caption: .set("Saved for delivery"),
                         keywords: .replace(["Editorial", "Portrait"]),
                         iptc: [.jobIdentifier: .set(.text("Desk assignment"))]),
                to: target, expected: prior.version
            )
        }
        let untouched = [pairedJPEG, arw, standaloneJPEG, unsupportedDNG, supportedSidecar,
                         sidecar(for: arw), sidecar(for: standaloneJPEG), sidecar(for: unsupportedDNG)]
        let untouchedBytes = try untouched.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await open(photos, in: root)
        defer { workspace.close(tab) }
        let originalCaptures = tab.captures
        try #require(originalCaptures.map(\.filename) == ["A.DNG", "B.ARW", "C.jpg", "D.DNG"])
        let originalPair = originalCaptures[0]
        try #require(originalPair.isPair)
        workspace.selectAll()
        tab.focus = originalPair.id

        workspace.requestMetadataEmbedding(in: .dng)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.selectionIDs == originalCaptures.map(\.id))
        #expect(request.captures.map(\.id) == [originalPair.id, originalCaptures[3].id])
        let operation = try #require(workspace.embedMetadata(request))
        #expect(workspace.metadataEmbeddingProgress?.format == .dng)
        #expect(workspace.metadataEmbeddingProgress?.total == 2)
        #expect(workspace.metadataPending == Set([originalPair.id, originalCaptures[3].id]))
        await operation.value
        await workspace.focusedMetadataTask?.value

        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(workspace.displayedJobStatus?.phase == .needsAttention)
        #expect(workspace.displayedJobStatus?.message?.contains("D.DNG") == true)
        #expect(tab.captures.map(\.id) == request.selectionIDs)
        #expect(tab.selection == Set(request.selectionIDs))
        #expect(try Data(contentsOf: dng) == originalDNG)
        #expect(try untouched.map { try Data(contentsOf: $0) } == untouchedBytes)
        tab.choose(originalPair.id, extending: false, toggling: false)
        workspace.requestMetadataEmbedding(in: .dng)
        let fresh = try #require(workspace.metadataEmbeddingRequest)
        try await #require(workspace.embedMetadata(fresh)).value
        let refreshed = try #require(tab.byID[originalPair.id])
        #expect(tab.focused == refreshed)
        #expect(refreshed.primary.revision != originalPair.primary.revision)
        #expect(refreshed.raster == originalPair.raster)
        #expect(try untouched.map { try Data(contentsOf: $0) } == untouchedBytes)

        let embedded = try await store.readDNG(refreshed.primary)
        #expect(embedded.hasExplicitLabel)
        #expect(embedded.metadata.label == "Purple")
        #expect(embedded.metadata.rating == 5)
        #expect(embedded.metadata.caption == "Saved for delivery")
        #expect(embedded.metadata.keywords == ["Editorial", "Portrait"])
        #expect(embedded.metadata.iptc[.jobIdentifier] == .text("Desk assignment"))
        let updatedDNG = try Data(contentsOf: dng)
        try #require(updatedDNG.count > originalDNG.count)
        #expect(updatedDNG.prefix(4) == originalDNG.prefix(4))
        #expect(updatedDNG[8..<originalDNG.count] == originalDNG[8...])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"] != nil))
    func imageOnlyEditReadsBackFromACameraDNG() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let photos = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = photos.appendingPathComponent("Frame.DNG")
        try FileManager.default.copyItem(at: URL(filePath: path), to: image)

        let (workspace, tab) = try await open(photos, in: root)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .raw
        let capture = try #require(tab.captures.first)
        workspace.select(capture.id)
        // The fixture may already have four stars. Exercise an actual edit.
        let existing = try await workspace.metadata.readDNG(capture.primary).metadata.rating
        let requested = existing == 4 ? 3 : 4
        try await #require(workspace.rate(requested)).value

        let updated = try #require(tab.byID[capture.id])
        #expect(updated.primary.isCurrent())
        #expect(updated.primary.revision != capture.primary.revision)
        #expect(try await workspace.metadata.readReviewMetadata(for: updated).values.rating == requested)
        #expect(try await workspace.metadata.readDNG(updated.primary).metadata.rating == requested)
        #expect(!FileManager.default.fileExists(atPath: updated.sidecar.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"] != nil))
    func verifiedCameraDNGKeepsItsDecodedPreviewsAvailable() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"])
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "frame-review-dng-preview-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = photos.appending(path: "Frame.DNG")
        try FileManager.default.copyItem(at: URL(filePath: path), to: image)
        let sidecar = sidecar(for: image)
        let store = XMPStore()
        let prior = try await store.read(sidecar)
        _ = try await store.apply(XMPPatch(caption: .set("Camera DNG preview check")), to: sidecar, expected: prior.version)

        let (workspace, tab) = try await open(photos, in: root)
        defer { workspace.close(tab) }
        let capture = try #require(tab.captures.first)
        let sizes: [(ReviewImageRepresentation, Int)] = [(.thumbnail, 384), (.fit, 1600)]
        var originalPreviews: [CGImage] = []
        for (representation, pixels) in sizes {
            let request = reviewRequest(capture, representation: representation, pixels: pixels, pairedJPEG: false)
            let decoded = try await workspace.media.image(for: request, priority: .preview)
            #expect(decoded.source == .embeddedRAW)
            originalPreviews.append(decoded.image)
        }

        workspace.select(capture.id)
        workspace.requestMetadataEmbedding(in: .dng)
        let request = try #require(workspace.metadataEmbeddingRequest)
        await (try #require(workspace.embedMetadata(request))).value
        while let scan = tab.scanTask { await scan.value }
        let refreshed = try #require(tab.byID[capture.id])
        #expect(refreshed.primary.revision != capture.primary.revision)
        #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
        let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
        #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 DNG updated, 0 unchanged, 0 couldn’t be updated." })

        let independent = MediaPipeline()
        for ((representation, pixels), previous) in zip(sizes, originalPreviews) {
            let request = reviewRequest(refreshed, representation: representation, pixels: pixels, pairedJPEG: false)
            #expect(workspace.media.peekCachedImage(for: request)?.image === previous)
            let decoded = try await independent.image(for: request, priority: .preview)
            #expect(decoded.source == .embeddedRAW)
            let beforeBytes = try #require(previous.dataProvider?.data) as Data
            let afterBytes = try #require(decoded.image.dataProvider?.data) as Data
            #expect(beforeBytes == afterBytes)
        }
    }

    private func open(_ photos: URL, in root: URL) async throws -> (Workspace, ReviewTab) {
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        workspace.scan(tab)
        await tab.scanTask?.value
        try #require(tab.canWrite)
        return (workspace, tab)
    }

    private func sidecar(for image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("xmp")
    }

    private func makeJPEG(at url: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
    }

    private func makeDNG(version: UInt8 = 1) -> Data {
        // Minimal 2×2 CFA payload in a sorted classic TIFF IFD.
        let entries: [(tag: UInt16, type: UInt16, count: UInt32, value: UInt32)] = [
            (256, 4, 1, 2), (257, 4, 1, 2), (258, 3, 1, 16), (259, 3, 1, 1), (262, 3, 1, 32803),
            (273, 4, 1, 0), (274, 3, 1, 1), (277, 3, 1, 1), (278, 4, 1, 2), (279, 4, 1, 8),
            (284, 3, 1, 1), (33421, 3, 2, 0x0002_0002), (33422, 1, 4, 0x0201_0100),
            (50706, 1, 4, 0x0400 | UInt32(version)), (50707, 1, 4, 0x0101)
        ]
        let stripOffset = UInt32(8 + 2 + entries.count * 12 + 4)
        var data = Data([0x49, 0x49])
        appendLE(UInt16(42), to: &data)
        appendLE(UInt32(8), to: &data)
        appendLE(UInt16(entries.count), to: &data)
        for entry in entries {
            appendLE(entry.tag, to: &data)
            appendLE(entry.type, to: &data)
            appendLE(entry.count, to: &data)
            appendLE(entry.tag == 273 ? stripOffset : entry.value, to: &data)
        }
        appendLE(UInt32(0), to: &data)
        for sample: UInt16 in [100, 200, 300, 400] { appendLE(sample, to: &data) }
        return data
    }

    private func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
