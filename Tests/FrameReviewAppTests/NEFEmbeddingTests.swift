import CoreGraphics
import CryptoKit
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct NEFEmbeddingTests {
    @Test func unsupportedNEFKeepsTheSelectionAndAllFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unsupported = try fixture.makeFile("A.NEF")
        let jpeg = try fixture.makeJPEG("A.JPG")
        let withoutSidecar = try fixture.makeFile("B.nef")
        let nrw = try fixture.makeFile("C.NRW")
        let sidecar = try await fixture.writeSidecar(for: unsupported)
        let files = [unsupported, jpeg, withoutSidecar, nrw, sidecar]
        let before = try files.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        try #require(tab.captures.map(\.filename) == ["A.NEF", "B.nef", "C.NRW"])
        let focused = tab.captures[0]
        workspace.selectAll()
        tab.focus = focused.id
        workspace.requestMetadataEmbedding(in: .nef)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.format.commandTitle == "Embed Saved Metadata in Nikon NEFs…")
        #expect(request.format.confirmationTitle == "Embed Saved Metadata in Nikon NEFs?")
        #expect(request.scopeText.contains("existing writable XMP packet in a verified Nikon camera layout"))
        #expect(request.scopeText.contains("1 selected frame has no Nikon NEF"))
        #expect(request.captures.map(\.primary.url) == [unsupported, withoutSidecar])
        #expect(request.captures.first?.raster?.url == jpeg)

        let operation = try #require(workspace.embedMetadata(request))
        #expect(workspace.metadataEmbeddingProgress?.total == 2)
        await operation.value

        #expect(workspace.displayedJobStatus?.message?.contains("0 Nikon NEFs updated, 0 unchanged, 1 couldn’t be updated. 1 not attempted.") == true)
        #expect(workspace.displayedJobStatus?.message?.contains("A.NEF.") == true)
        #expect(workspace.metadataPending.isEmpty)
        #expect(workspace.metadataEmbeddingProgress == nil)
        #expect(tab.selection == Set(request.selectionIDs))
        #expect(tab.focus == focused.id)
        #expect(try files.map { try Data(contentsOf: $0) } == before)
    }

    @Test(arguments: [ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF"]].compactMap { $0 })
    func updatesOnlyThePublicZ6PacketAndKeepsPixels(_ path: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let publicFixture = URL(filePath: path)
        let nef = fixture.photos.appending(path: "Frame.NEF")
        try FileManager.default.copyItem(at: publicFixture, to: nef)
        let original = try Data(contentsOf: nef)
        // The camera's original TIFF tag 700 stores 12,288 bytes starting at 0x228 in this fixture.
        let slot = 0x228..<(0x228 + 12_288)
        let marker = Data("<?xpacket begin=".utf8)
        try #require(slot.upperBound <= original.count)
        try #require(original[slot].starts(with: marker))
        let clock = try #require(PhotoLibrary.captureDateCreatedText(for: nef))
        let jpeg = try fixture.makeJPEG("Frame.JPG")
        let sidecar = try await fixture.writeSidecar(for: nef)
        let companionFiles = [jpeg, sidecar]
        let companions = try companionFiles.map { try Data(contentsOf: $0) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.captures.first)
        try #require(pair.isPair)
        workspace.select(pair.id)
        let sources = try await renditions(for: pair, pipeline: workspace.media)
        workspace.requestMetadataEmbedding(in: .nef)
        let request = try #require(workspace.metadataEmbeddingRequest)
        #expect(request.captures == [pair])
        await (try #require(workspace.embedMetadata(request))).value
        while let scan = tab.scanTask { await scan.value }

        #expect(workspace.jobOutcomes.allSatisfy { $0.workflow != .embedMetadata || $0.phase != .done })
        let embeddingLog = await workspace.jobLog.snapshot(matching: .init(workflow: .embedMetadata))
        #expect(embeddingLog.entries.contains { $0.step == "Done" && $0.message == "1 Nikon NEF updated, 0 unchanged, 0 couldn’t be updated." })
        #expect(workspace.metadataPending.isEmpty)
        #expect(tab.selection == [pair.id])
        #expect(tab.focus == pair.id)
        let refreshed = try #require(tab.byID[pair.id])
        #expect(refreshed.primary.revision != pair.primary.revision)
        #expect(refreshed.raster == pair.raster)
        for (source, request) in zip(sources, requests(for: refreshed)) where request.representation != .detail {
            #expect(workspace.media.peekCachedImage(for: request)?.image === source.image)
        }
        let embedded = try await workspace.metadata.readEmbedded(nef)
        #expect(embedded.rating == 4)
        #expect(embedded.caption == "Saved Nikon caption")
        #expect(embedded.keywords == ["Cambridge", "MA"])
        #expect(embedded.label == "Yellow")
        #expect(embedded.iptc[.city] == .text("Cambridge"))
        #expect(PhotoLibrary.captureDateCreatedText(for: nef) == clock)

        let updated = try Data(contentsOf: nef)
        try #require(updated.count == original.count)
        #expect(updated[..<slot.lowerBound] == original[..<slot.lowerBound])
        #expect(updated[slot] != original[slot])
        #expect(updated[slot.upperBound...] == original[slot.upperBound...])
        #expect(try companionFiles.map { try Data(contentsOf: $0) } == companions)
        #expect(try Data(contentsOf: publicFixture) == original)
        let freshlyDecoded = try await renditions(for: refreshed, pipeline: MediaPipeline())
        for (before, after) in zip(sources, freshlyDecoded) {
            #expect(before.pixelWidth == after.pixelWidth)
            #expect(before.pixelHeight == after.pixelHeight)
            #expect(try pixelDigest(before.image) == pixelDigest(after.image))
        }
        #expect(try await workspace.metadata.embedSavedMetadata(from: sidecar, in: refreshed.primary) == refreshed.primary)
    }

    @Test(arguments: [ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF_DIR"]].compactMap { $0 })
    func readsTheSavedBylineAheadOfTheD750CameraArtist(_ directory: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = URL(filePath: directory, directoryHint: .isDirectory).appending(path: "Nikon-898.NEF")
        let nef = fixture.photos.appending(path: "Frame.NEF")
        try FileManager.default.copyItem(at: original, to: nef)
        let store = XMPStore()
        let before = try #require(try await store.readEmbedded(nef).creator)
        let byline = "Saved Nikon byline"
        try #require(before != byline)
        let sidecar = try await fixture.writeSidecar(for: nef, creator: .set(byline))
        let saved = try Data(contentsOf: sidecar)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let image = try #require(tab.captures.first?.primary)

        _ = try await store.embedSavedMetadata(from: sidecar, in: image)

        #expect(try await store.readEmbedded(nef).creator == byline)
        #expect(try Data(contentsOf: sidecar) == saved)
    }

    private func requests(for capture: PhotoCapture) -> [ReviewImageRequest] {
        [reviewRequest(capture, representation: .thumbnail, pixels: 384, pairedJPEG: false),
         reviewRequest(capture, representation: .fit, pixels: 1600, pairedJPEG: false),
         reviewRequest(capture, representation: .detail, pixels: 1600, pairedJPEG: false)]
    }

    private func renditions(for capture: PhotoCapture, pipeline: MediaPipeline) async throws -> [ReviewImage] {
        var images: [ReviewImage] = []
        for request in requests(for: capture) {
            let image = try await pipeline.image(for: request, priority: .preview)
            #expect(image.source == (request.representation == .detail ? .renderedRAW : .embeddedRAW))
            images.append(image)
        }
        return images
    }

    private func pixelDigest(_ image: CGImage) throws -> SHA256.Digest {
        let data = try #require(image.dataProvider?.data)
        return SHA256.hash(data: data as Data)
    }

    private struct Fixture {
        let root: URL
        let photos: URL

        init() throws {
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-nef-embedding-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func makeFile(_ name: String) throws -> URL {
            let url = photos.appending(path: name)
            try Data(name.utf8).write(to: url)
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

        func writeSidecar(for image: URL, creator: XMPChange<String> = .unchanged) async throws -> URL {
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let store = XMPStore()
            let patch = XMPPatch(rating: .set(4), label: .set("Yellow"), caption: .set("Saved Nikon caption"),
                                 keywords: .replace(["Cambridge", "MA"]), creator: creator,
                                 iptc: [.city: .set(.text("Cambridge"))])
            _ = try await store.apply(patch, to: sidecar, expected: try await store.read(sidecar).version)
            return sidecar
        }

        @MainActor
        func open() async throws -> (Workspace, ReviewTab) {
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
            workspace.transferWorkflow.reservations = [:]
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.completedOnce && tab.canWrite)
            return (workspace, tab)
        }
    }
}
