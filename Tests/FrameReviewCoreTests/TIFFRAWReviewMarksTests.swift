import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore

struct TIFFRAWReviewMarksTests {
    @Test(arguments: GeneratedLayout.allCases)
    func generatedRAWLabelClearMasksPairedJPEG(_ layout: GeneratedLayout) async throws {
        try await checkPair(format: layout.format) { raw in
            try layout.data.write(to: raw)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func cameraARWLabelClearMasksPairedJPEG() async throws {
        try await checkCameraPair(.arw, variable: "FRAME_REVIEW_TEST_SONY_ARW")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_DNG"] != nil))
    func cameraDNGLabelClearMasksPairedJPEG() async throws {
        try await checkCameraPair(.dng, variable: "FRAME_REVIEW_TEST_DNG")
    }

    private func checkCameraPair(_ format: Format, variable: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment[variable])
        try await checkPair(format: format, hasCameraImage: true) { raw in
            try FileManager.default.copyItem(at: URL(filePath: path), to: raw)
            let source = try #require(CGImageSourceCreateWithURL(raw as CFURL, nil))
            try #require(CGImageSourceGetCount(source) > 0)
        }
    }

    private func checkPair(
        format: Format, hasCameraImage: Bool = false, writeRAW: (URL) throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "FrameReview-RAW-Label-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let raw = folder.appending(path: "Frame.\(format.rawValue)")
        let jpeg = folder.appending(path: "Frame.JPG")
        try writeRAW(raw)
        try writeJPEG(jpeg)
        let store = XMPStore()
        let raster = try #require(PhotoFile(url: jpeg, kind: .raster))
        let originalJPEG = try await store.readJPEG(raster)
        let purple = try await store.embedJPEG(
            XMPPatch(rating: .set(4), label: .set("Purple")), in: raster, expected: originalJPEG.version
        )
        #expect(purple.snapshot.metadata.label == "Purple")

        let original = try await scanPair(folder)
        let originalRAW = try await physicalSnapshot(store, image: original.primary, format: format)
        #expect(!originalRAW.hasExplicitLabel)
        try await checkReaders(store, capture: original, label: nil, pairedLabel: "Purple")

        let sidecar = try await store.read(original.sidecar)
        let caption = "Explicit primary RAW label clear"
        let saved = try await store.apply(
            XMPPatch(rating: .set(2), label: .clear, caption: .set(caption)),
            to: original.sidecar, expected: sidecar.version, sourceFiles: original.files
        )
        #expect(saved.hasExplicitLabel)
        _ = try await store.embedSavedMetadata(from: original.sidecar, in: original.primary, sourceFiles: [purple.image])
        try FileManager.default.removeItem(at: original.sidecar)

        let embedded = try await scanPair(folder)
        let embeddedRAW = try await physicalSnapshot(store, image: embedded.primary, format: format)
        #expect(embeddedRAW.hasExplicitLabel)
        #expect(embeddedRAW.metadata.label == nil)
        #expect(embeddedRAW.metadata.rating == 2)
        #expect(embeddedRAW.metadata.caption == caption)
        try await checkReaders(store, capture: embedded, label: "", pairedLabel: "")
        if hasCameraImage {
            let details = try await store.readReviewMetadata(for: embedded, readOrder: .sidecarRAWJPEG)
            #expect(details.values.rating == 2)
            #expect(details.values.caption == caption)
        }
    }

    private func checkReaders(
        _ store: XMPStore, capture: PhotoCapture, label: String?, pairedLabel: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let jpeg = try #require(capture.raster)
        let unpaired = try await store.readEmbedded(capture.primary.url)
        let labelOnly = try await store.readEmbeddedLabel(capture.primary.url)
        let first = try await store.readReviewMetadata(for: capture)
        #expect(first.portableLabel == "Purple" && first.values.rating == 4, sourceLocation: sourceLocation)
        let details = try await store.readReviewMetadata(for: capture, readOrder: .sidecarRAWJPEG)
        let direct = try await store.readReviewMarks(sidecar: capture.sidecar, embedded: capture.primary.url, pairedJPEG: jpeg.url, readOrder: .sidecarRAWJPEG)
        let batch = try await store.readReviewMarks(for: [capture], readOrder: .sidecarRAWJPEG)
        let batchMark = try #require(batch.first ?? nil, sourceLocation: sourceLocation)
        #expect(!details.snapshot.version.exists, sourceLocation: sourceLocation)
        #expect(unpaired.label == label, sourceLocation: sourceLocation)
        #expect(labelOnly == label, sourceLocation: sourceLocation)
        #expect(details.portableLabel == pairedLabel, sourceLocation: sourceLocation)
        #expect(direct.label == pairedLabel, sourceLocation: sourceLocation)
        #expect(batchMark.label == pairedLabel, sourceLocation: sourceLocation)
    }

    private func scanPair(_ folder: URL) async throws -> PhotoCapture {
        for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
            try #require(batch.captures.count == 1)
            let capture = try #require(batch.captures.first)
            try #require(capture.isPair)
            try #require(!capture.files.contains { $0.kind == .xmp })
            return capture
        }
        throw CocoaError(.fileReadUnknown)
    }

    private func physicalSnapshot(_ store: XMPStore, image: PhotoFile, format: Format) async throws -> XMPSnapshot {
        switch format {
        case .arw: try await store.readARW(image)
        case .dng: try await store.readDNG(image)
        }
    }

    private func writeJPEG(_ url: URL) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.1, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    enum Format: String, Sendable {
        case arw = "ARW"
        case dng = "DNG"
    }

    enum GeneratedLayout: CaseIterable, Sendable {
        case sony, littleEndianDNG, bigEndianDNG

        var format: Format { self == .sony ? .arw : .dng }

        var data: Data {
            switch self {
            case .sony: SonyARWFixture().file(packet: SonyARWFixture.reservedPacket)
            case .littleEndianDNG: DNGFixture(order: .little).file()
            case .bigEndianDNG: DNGFixture(order: .big).file()
            }
        }
    }
}
