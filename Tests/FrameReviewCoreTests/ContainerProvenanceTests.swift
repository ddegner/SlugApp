import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore

struct ContainerProvenanceTests {
    enum Format: String, CaseIterable {
        case heic, avif
    }

    enum Descriptions: CaseIterable {
        case uniquePrimary, thumbnailOnly, ambiguousPrimary
    }

    @Test(arguments: Format.allCases, Descriptions.allCases)
    func usesOnlyEditorialMetadataAssociatedWithTheUniquePrimary(
        format: Format, descriptions: Descriptions
    ) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try writeImage(format, descriptions: descriptions, in: directory)
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let trusted = descriptions == .uniquePrimary
        let container = try #require(BMFFCaptureMetadata(image: image))
        #expect((container.editorialPacket(from: image) != nil) == trusted)

        let source = try #require(CGImageSourceCreateWithURL(image as CFURL, nil))
        let index = CGImageSourceGetPrimaryImageIndex(source)
        #expect(CGImageSourceCreateImageAtIndex(source, index, nil) != nil)

        let store = XMPStore()
        let embedded = try await store.readEmbedded(image)
        let marks = try await store.readReviewMarks(sidecar: sidecar, embedded: image)
        let expectedLabel: String? = trusted ? "Blue" : nil
        let expectedRating: Int? = trusted ? 2 : nil
        #expect(marks.rating == expectedRating)
        #expect(marks.label == expectedLabel)
        #expect(try await store.readRating(sidecar: sidecar, embedded: image) == expectedRating)
        #expect(try await store.readEmbeddedLabel(image) == expectedLabel)
        #expect(embedded.rating == expectedRating)
        #expect(embedded.label == expectedLabel)
        #expect(embedded.caption == (trusted ? "Primary caption" : nil))
        #expect(embedded.iptc[.personsShown] == (trusted ? .list(["Primary Person"]) : nil))
    }

    @Test(arguments: Format.allCases)
    func preservesSidecarAndCompanionPrecedenceWithAmbiguousPrimary(format: Format) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try writeImage(format, descriptions: .ambiguousPrimary, in: directory)
        let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
        let companion = directory.appendingPathComponent("Companion.jpg")
        try writeCompanionJPEG(companion)

        let store = XMPStore()
        let inherited = try await store.readReviewMarks(sidecar: sidecar, embedded: image, pairedJPEG: companion)
        #expect(inherited.rating == nil)
        #expect(inherited.label == "Yellow")

        let missing = try await store.read(sidecar)
        let rated = try await store.apply(XMPPatch(rating: .set(4)), to: sidecar, expected: missing.version)
        let overridden = try await store.readReviewMarks(sidecar: sidecar, embedded: image, pairedJPEG: companion)
        #expect(overridden.rating == 4)
        #expect(overridden.label == "Yellow")

        _ = try await store.apply(XMPPatch(label: .clear), to: sidecar, expected: rated.version)
        let cleared = try await store.readReviewMarks(sidecar: sidecar, embedded: image, pairedJPEG: companion)
        #expect(cleared.rating == 4)
        #expect(cleared.label == "")
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func writeImage(_ format: Format, descriptions: Descriptions, in directory: URL) throws -> URL {
        let base64 = format == .heic ? Self.heicFixture : Self.avifFixture
        var data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        // Description items 3 and 4 initially target the primary image (1). Repoint
        // the selected descriptions to its thumbnail (2) without altering the image data.
        let thumbnailDescriptions: [UInt8] = switch descriptions {
        case .uniquePrimary: [4]
        case .thumbnailOnly: [3, 4]
        case .ambiguousPrimary: []
        }
        for id in thumbnailDescriptions {
            let link = Data([0, 0, 0, 14]) + Data("cdsc".utf8) + Data([0, id, 0, 1, 0, 1])
            let range = try #require(data.range(of: link))
            data[range.upperBound - 1] = 2
        }
        let image = directory.appendingPathComponent("Still", isDirectory: false).appendingPathExtension(format.rawValue)
        try data.write(to: image)
        return image
    }

    private func writeCompanionJPEG(_ url: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Yellow" xmp:Rating="5"/>
            </rdf:RDF>
            """.utf8)
        let bytes = try Data(contentsOf: url)
        try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(packet)], in: bytes).write(to: url)
    }

    // libheif-encoded 64 × 64 solid-color images, each with a 32 × 32 thumbnail.
    // Two XMP packets describe the primary image and disagree on its editorial fields.
    private static let heicFixture = """
        AAAAHGZ0eXBoZWljAAAAAG1pZjFoZWljbWlhZgAAArxtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABw
        aWN0AAAAAAAAAAAAAAAAAAAAAFhpbG9jAAAAAERAAAQAAQAAAAAC4AABAAAAAAAAABYAAgAAAAAC
        9gABAAAAAAAAABYAAwAAAAADDAABAAAAAAAAAY8ABAAAAAAEmwABAAAAAAAAAZgAAACMaWluZgAA
        AAAABAAAABVpbmZlAgAAAAABAABodmMxAAAAABVpbmZlAgAAAAACAABodmMxAAAAACppbmZlAgAA
        AQADAABtaW1lAGFwcGxpY2F0aW9uL3JkZit4bWwAAAAAACppbmZlAgAAAQAEAABtaW1lAGFwcGxp
        Y2F0aW9uL3JkZit4bWwAAAAAAA5waXRtAAAAAAABAAABZ2lwcnAAAAFCaXBjbwAAAHhodmNDAQNw
        AAAAAAAAAAAAHvAA/P34+AAADwNgAAEAGEABDAH//wNwAAADAJAAAAMAAAMAHroCQGEAAQArQgEB
        A3AAAAMAkAAAAwAAAwAeoCCBBZbqSSmubgIaDAgAAAMAyAAAAwAIQGIAAQAHRAHBcrAiQAAAABRp
        c3BlAAAAAAAAAEAAAABAAAAAEHBpeGkAAAAAAwgICAAAAHZodmNDAQNwAAAAAAAAAAAAHvAA/P34
        +AAADwNgAAEAGEABDAH//wNwAAADAJAAAAMAAAMAHroCQGEAAQAqQgEBA3AAAAMAkAAAAwAAAwAe
        oCCBBZbq5Ka5uAhoMCAAAAMDIAAAAwAhYgABAAZEAcFzwIkAAAAoY2xhcAAAACAAAAABAAAAIAAA
        AAH////gAAAAAv///+AAAAACAAAAHWlwbWEAAAAAAAAAAgABA4ECAwACBIQCA4UAAAA2aXJlZgAA
        AAAAAAAOdGhtYgACAAEAAQAAAA5jZHNjAAMAAQABAAAADmNkc2MABAABAAEAAANbbWRhdAAAABIo
        Aa8FuFbyurnP+iT6yWIB7P8AAAASKAGvBbiGXXVsh5lJzJ7mYEb4PHJkZjpSREYgeG1sbnM6cmRm
        PSJodHRwOi8vd3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj48cmRmOkRlc2Ny
        aXB0aW9uIHhtbG5zOnhtcD0iaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wLyIgeG1sbnM6ZGM9
        Imh0dHA6Ly9wdXJsLm9yZy9kYy9lbGVtZW50cy8xLjEvIiB4bWxuczppPSJodHRwOi8vaXB0Yy5v
        cmcvc3RkL0lwdGM0eG1wRXh0LzIwMDgtMDItMjkvIiB4bXA6TGFiZWw9IkJsdWUiIHhtcDpSYXRp
        bmc9IjIiIGRjOmRlc2NyaXB0aW9uPSJQcmltYXJ5IGNhcHRpb24iPjxpOlBlcnNvbkluSW1hZ2U+
        PHJkZjpCYWc+PHJkZjpsaT5QcmltYXJ5IFBlcnNvbjwvcmRmOmxpPjwvcmRmOkJhZz48L2k6UGVy
        c29uSW5JbWFnZT48L3JkZjpEZXNjcmlwdGlvbj48L3JkZjpSREY+PHJkZjpSREYgeG1sbnM6cmRm
        PSJodHRwOi8vd3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj48cmRmOkRlc2Ny
        aXB0aW9uIHhtbG5zOnhtcD0iaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wLyIgeG1sbnM6ZGM9
        Imh0dHA6Ly9wdXJsLm9yZy9kYy9lbGVtZW50cy8xLjEvIiB4bWxuczppPSJodHRwOi8vaXB0Yy5v
        cmcvc3RkL0lwdGM0eG1wRXh0LzIwMDgtMDItMjkvIiB4bXA6TGFiZWw9IkdyZWVuIiB4bXA6UmF0
        aW5nPSI0IiBkYzpkZXNjcmlwdGlvbj0iQ29uZmxpY3RpbmcgY2FwdGlvbiI+PGk6UGVyc29uSW5J
        bWFnZT48cmRmOkJhZz48cmRmOmxpPkNvbmZsaWN0aW5nIFBlcnNvbjwvcmRmOmxpPjwvcmRmOkJh
        Zz48L2k6UGVyc29uSW5JbWFnZT48L3JkZjpEZXNjcmlwdGlvbj48L3JkZjpSREY+
        """

    private static let avifFixture = """
        AAAAHGZ0eXBhdmlmAAAAAG1pZjFhdmlmbWlhZgAAAcVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABw
        aWN0AAAAAAAAAAAAAAAAAAAAAFhpbG9jAAAAAERAAAQAAQAAAAAB6QABAAAAAAAAACYAAgAAAAAC
        DwABAAAAAAAAACIAAwAAAAACMQABAAAAAAAAAY8ABAAAAAADwAABAAAAAAAAAZgAAACMaWluZgAA
        AAAABAAAABVpbmZlAgAAAAABAABhdjAxAAAAABVpbmZlAgAAAAACAABhdjAxAAAAACppbmZlAgAA
        AQADAABtaW1lAGFwcGxpY2F0aW9uL3JkZit4bWwAAAAAACppbmZlAgAAAQAEAABtaW1lAGFwcGxp
        Y2F0aW9uL3JkZit4bWwAAAAAAA5waXRtAAAAAAABAAAAcGlwcnAAAABMaXBjbwAAAAxhdjFDgQAM
        AAAAABRpc3BlAAAAAAAAAEAAAABAAAAAEHBpeGkAAAAAAwgICAAAABRpc3BlAAAAAAAAACAAAAAg
        AAAAHGlwbWEAAAAAAAAAAgABA4ECAwACA4EEAwAAADZpcmVmAAAAAAAAAA50aG1iAAIAAQABAAAA
        DmNkc2MAAwABAAEAAAAOY2RzYwAEAAEAAQAAA3dtZGF0EgAKCRgVf/2iAhoNCDIXEwe3tmkBBBBe
        EAAAAMIQzLWa+uUS4EASAAoJGBE/9ogIaDQgMhMTB7e2aQEEEF4QAAAARdJ9JI0ePHJkZjpSREYg
        eG1sbnM6cmRmPSJodHRwOi8vd3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj48
        cmRmOkRlc2NyaXB0aW9uIHhtbG5zOnhtcD0iaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wLyIg
        eG1sbnM6ZGM9Imh0dHA6Ly9wdXJsLm9yZy9kYy9lbGVtZW50cy8xLjEvIiB4bWxuczppPSJodHRw
        Oi8vaXB0Yy5vcmcvc3RkL0lwdGM0eG1wRXh0LzIwMDgtMDItMjkvIiB4bXA6TGFiZWw9IkJsdWUi
        IHhtcDpSYXRpbmc9IjIiIGRjOmRlc2NyaXB0aW9uPSJQcmltYXJ5IGNhcHRpb24iPjxpOlBlcnNv
        bkluSW1hZ2U+PHJkZjpCYWc+PHJkZjpsaT5QcmltYXJ5IFBlcnNvbjwvcmRmOmxpPjwvcmRmOkJh
        Zz48L2k6UGVyc29uSW5JbWFnZT48L3JkZjpEZXNjcmlwdGlvbj48L3JkZjpSREY+PHJkZjpSREYg
        eG1sbnM6cmRmPSJodHRwOi8vd3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj48
        cmRmOkRlc2NyaXB0aW9uIHhtbG5zOnhtcD0iaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wLyIg
        eG1sbnM6ZGM9Imh0dHA6Ly9wdXJsLm9yZy9kYy9lbGVtZW50cy8xLjEvIiB4bWxuczppPSJodHRw
        Oi8vaXB0Yy5vcmcvc3RkL0lwdGM0eG1wRXh0LzIwMDgtMDItMjkvIiB4bXA6TGFiZWw9IkdyZWVu
        IiB4bXA6UmF0aW5nPSI0IiBkYzpkZXNjcmlwdGlvbj0iQ29uZmxpY3RpbmcgY2FwdGlvbiI+PGk6
        UGVyc29uSW5JbWFnZT48cmRmOkJhZz48cmRmOmxpPkNvbmZsaWN0aW5nIFBlcnNvbjwvcmRmOmxp
        PjwvcmRmOkJhZz48L2k6UGVyc29uSW5JbWFnZT48L3JkZjpEZXNjcmlwdGlvbj48L3JkZjpSREY+
        """
}
