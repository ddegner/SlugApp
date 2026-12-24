import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct EditorialMetadataSnapshotTests {
    @Test func literalReplacementPreservesDestinationReviewMarksAndTranslations() async throws {
        let source = """
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">From {filename}</rdf:li><rdf:li xml:lang="fr">Texte source</rdf:li></rdf:Alt></dc:description>
          <dc:subject><rdf:Bag><rdf:li>Washington, D.C.</rdf:li><rdf:li>portrait</rdf:li><rdf:li>portrait</rdf:li></rdf:Bag></dc:subject>
          <dc:creator><rdf:Seq><rdf:li>First Author</rdf:li><rdf:li>Second Author</rdf:li></rdf:Seq></dc:creator>
          <photoshop:City>Boston</photoshop:City>
          <xmp:Rating>4</xmp:Rating>
          <xmp:Label>Red</xmp:Label>
        """
        let destination = """
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Old caption</rdf:li><rdf:li xml:lang="fr">Texte destination</rdf:li></rdf:Alt></dc:description>
          <dc:creator><rdf:Seq><rdf:li>Old Author</rdf:li><rdf:li>Extra Author</rdf:li></rdf:Seq></dc:creator>
          <photoshop:Headline>Old headline</photoshop:Headline>
          <xmp:Rating>2.5</xmp:Rating>
          <xmp:Label>Blue</xmp:Label>
          <pm:ColorClass>5</pm:ColorClass>
          <pm:Tagged>true</pm:Tagged>
          <extra:Untouched>Other data</extra:Untouched>
        """

        try await withFrames(source: source, destination: destination) { source, destination in
            let store = XMPStore()
            let imageBytes = try Data(contentsOf: destination.primary.url)
            let sourceBytes = try Data(contentsOf: source.sidecar)
            let snapshot = try await store.readEditorialMetadataSnapshot(for: source)
            #expect(snapshot.creators == ["First Author", "Second Author"])
            #expect(snapshot.values.keywords == ["Washington, D.C.", "portrait", "portrait"])
            #expect(snapshot.values.rating == nil && snapshot.values.label == nil)
            let plan = try await store.planEditorialMetadataPaste(snapshot, to: destination)
            let saved = try await store.applyWithSidecarRevision(plan)
            #expect(saved.sidecarRevision != nil)
            #expect(saved.snapshot.metadata.caption == "From {filename}")
            #expect(saved.snapshot.metadata.headline == "")
            #expect(saved.snapshot.metadata.keywords == snapshot.values.keywords)
            #expect(saved.snapshot.metadata.iptc[.city] == .text("Boston"))
            #expect(saved.snapshot.metadata.ratingText == "2.5")
            #expect(saved.snapshot.metadata.label == "Blue")
            #expect(saved.snapshot.metadata.iptc[.photoMechanicColorClass] == .text("5"))
            #expect(saved.snapshot.metadata.iptc[.photoMechanicTag] == .text("true"))

            let result = try XMPPacket(Data(contentsOf: destination.sidecar))
            #expect(try result.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["First Author", "Second Author"])
            #expect(try result.document.nodes(forXPath: "//*[@xml:lang='fr']").map(\.stringValue) == ["Texte destination"])
            #expect(try result.document.nodes(forXPath: "//*[local-name()='Untouched']").first?.stringValue == "Other data")
            #expect(try Data(contentsOf: destination.primary.url) == imageBytes)
            #expect(try Data(contentsOf: source.sidecar) == sourceBytes)
        }
    }

    @Test func selectivePastePreservesUncheckedBylinesAndLiteralKeywordsAcrossEmbedding() async throws {
        let source = """
          <dc:subject><rdf:Bag><rdf:li>Washington, D.C.</rdf:li><rdf:li>press</rdf:li><rdf:li>press</rdf:li></rdf:Bag></dc:subject>
          <dc:creator><rdf:Seq><rdf:li>Reporter</rdf:li><rdf:li>Contributor</rdf:li></rdf:Seq></dc:creator>
          <photoshop:City>Boston</photoshop:City>
        """
        let destination = """
          <dc:creator><rdf:Seq><rdf:li>Original</rdf:li><rdf:li>Partner</rdf:li></rdf:Seq></dc:creator>
          <photoshop:Headline>Keep this headline</photoshop:Headline>
          <photoshop:City>Cambridge</photoshop:City>
          <xmp:Rating>4</xmp:Rating>
        """
        try await withFrames(source: source, destination: destination, embedDestination: true) { source, destination in
            let store = XMPStore()
            let snapshot = try await store.readEditorialMetadataSnapshot(for: source)
            let patch = XMPPatch(caption: .set("Literal {filename}"), keywords: .replace(snapshot.values.keywords))
            let plan = try await store.planCaptureEditorialPaste(snapshot, fields: patch, to: destination, policy: .sidecarAndJPEG)
            let folder = destination.primary.url.deletingLastPathComponent()
            let writer = CaptureMetadataWriter(store: store, images: store,
                                               folder: folder)
            let (saved, pending) = try await writer.commit(plan, for: destination, jobID: UUID())
            #expect(pending == nil)
            #expect(!FileManager.default.fileExists(atPath: destination.sidecar.path))
            let updated = try #require(saved.imageOnlyCapture?.raster)
            let result = try await store.readJPEG(updated)
            #expect(result.metadata.keywords == snapshot.values.keywords)
            #expect(result.metadata.caption == "Literal {filename}")
            #expect(result.metadata.headline == "Keep this headline")
            #expect(result.metadata.iptc[.city] == .text("Cambridge") && result.metadata.rating == 4)
            let image = try Data(contentsOf: updated.url)
            let packet = try XMPPacket(JPEGXMPLayout(image).packet(in: image))
            #expect(try packet.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["Original", "Partner"])
        }
        try await withFrames(source: source, destination: destination) { source, destination in
            let store = XMPStore()
            let snapshot = try await store.readEditorialMetadataSnapshot(for: source)
            let patch = XMPPatch(creator: .set("Edited reporter"), iptc: [.city: .clear])
            let plan = try await store.planCaptureEditorialPaste(snapshot, fields: patch, to: destination, policy: .sidecar)
            let saved = try await store.applyCaptureSidecar(plan)
            #expect(saved.snapshot.metadata.headline == "Keep this headline")
            #expect(saved.snapshot.metadata.iptc[.city] == .text(""))
            #expect(try await store.readReviewMetadata(for: destination).values.iptc[.city] == nil)
            let packet = try XMPPacket(Data(contentsOf: destination.sidecar))
            #expect(try packet.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["Edited reporter", "Contributor"])
        }
    }

    @Test func blankSourceClearsEmbeddedValuesAndDoesNotCopyReviewMarks() async throws {
        let destination = """
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Embedded caption</rdf:li></rdf:Alt></dc:description>
          <dc:creator><rdf:Seq><rdf:li>Embedded Author</rdf:li></rdf:Seq></dc:creator>
          <photoshop:City>Embedded city</photoshop:City>
          <xmp:Rating>3</xmp:Rating>
        """
        try await withFrames(source: nil, destination: destination, embedDestination: true) { source, destination in
            let store = XMPStore()
            let original = try await store.readReviewMetadata(for: destination)
            #expect(original.values.caption == "Embedded caption")
            #expect(original.values.creator == "Embedded Author")
            #expect(original.values.iptc[.city] == .text("Embedded city"))
            let snapshot = try await store.readEditorialMetadataSnapshot(for: source)
            #expect(snapshot.creators.isEmpty)
            #expect(snapshot.values.caption == nil)
            let paste = try await store.planEditorialMetadataPaste(snapshot, to: destination)
            _ = try await store.apply(paste)
            let result = try await store.readReviewMetadata(for: destination)
            #expect(result.values.caption == "")
            #expect(result.values.creator == nil)
            #expect(result.values.iptc[.city] == nil)
            #expect(result.values.rating == 3)
        }
    }

    @Test func sourceDraftIsFrozenWithoutWritingAndDestinationVersionRemainsGuarded() async throws {
        let source = "<photoshop:Headline>Old headline</photoshop:Headline>"
        let destination = "<photoshop:Headline>Existing headline</photoshop:Headline>"
        try await withFrames(source: source, destination: destination) { source, destination in
            let store = XMPStore()
            let original = try await store.read(source.sidecar)
            let snapshot = try await store.readEditorialMetadataSnapshot(
                for: source, applying: XMPPatch(headline: .set("Draft headline")), expectedSidecarVersion: original.version
            )
            #expect(snapshot.values.headline == "Draft headline")
            #expect(try await store.read(source.sidecar) == original)

            let before = try await store.read(destination.sidecar)
            let plan = try await store.planEditorialMetadataPaste(snapshot, to: destination, expectedSidecarVersion: before.version)
            let external = try await store.apply(XMPPatch(headline: .set("External headline")), to: destination.sidecar,
                                                 expected: before.version)
            await #expect(throws: XMPSidecarWriteFailure.self) { try await store.apply(plan) }
            #expect(try await store.read(destination.sidecar) == external)
        }
    }

    @Test func draftBylinePreservesCoauthorsFromEmbeddedJPEG() async throws {
        let byline = """
          <dc:creator><rdf:Seq><rdf:li>Primary Author</rdf:li><rdf:li>Coauthor</rdf:li></rdf:Seq></dc:creator>
        """
        try await withFrames(source: byline, destination: nil, embedSource: true) { source, destination in
            let store = XMPStore()
            let saved = try await store.read(source.sidecar)
            let snapshot = try await store.readEditorialMetadataSnapshot(
                for: source, applying: XMPPatch(creator: .set("Draft Author")), expectedSidecarVersion: saved.version
            )
            #expect(snapshot.creators == ["Draft Author", "Coauthor"])
            let plan = try await store.planEditorialMetadataPaste(snapshot, to: destination)
            _ = try await store.apply(plan)
            #expect(!FileManager.default.fileExists(atPath: source.sidecar.path))
            let packet = try XMPPacket(Data(contentsOf: destination.sidecar))
            #expect(try packet.document.nodes(forXPath: "//*[local-name()='creator']/*/*").map(\.stringValue) ==
                    ["Draft Author", "Coauthor"])
        }
    }

    @Test func identicalPastePacketsKeepEachTargetVersionAndCheckItsImage() async throws {
        try await withFrames(source: nil, destination: nil) { source, destination in
            let store = XMPStore()
            let clipboard = try await store.readEditorialMetadataSnapshot(
                for: source, applying: XMPPatch(caption: .set("Common caption"))
            )
            let firstPlan = try await store.planEditorialMetadataPaste(clipboard, to: source)
            let secondPlan = try await store.planEditorialMetadataPaste(clipboard, to: destination)
            let first = try await store.apply(firstPlan)
            let second = try await store.apply(secondPlan)
            #expect(try Data(contentsOf: source.sidecar) == Data(contentsOf: destination.sidecar))
            #expect(first.version != second.version)
            let firstRead = try await store.readSelectionEditorialMetadata(for: source)
            let secondRead = try await store.readSelectionEditorialMetadata(for: destination)
            #expect(firstRead.version == first.version && secondRead.version == second.version)
            #expect(firstRead.values == secondRead.values)

            try Data("Replaced after scan".utf8).write(to: destination.primary.url, options: .atomic)
            await #expect(throws: XMPStoreError.sourceChanged) {
                try await store.readSelectionEditorialMetadata(for: destination)
            }
        }
    }

    @Test func ambiguousStoredEditorialFieldCannotBecomeAnAccidentalClear() async throws {
        let duplicate = """
          <photoshop:Headline>First</photoshop:Headline>
          <photoshop:Headline>Second</photoshop:Headline>
        """
        try await withFrames(source: duplicate, destination: nil) { source, _ in
            await #expect(throws: XMPStoreError.self) {
                try await XMPStore().readEditorialMetadataSnapshot(for: source)
            }
        }
    }

    private func withFrames(
        source: String?, destination: String?, embedSource: Bool = false, embedDestination: Bool = false,
        perform: (PhotoCapture, PhotoCapture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try #require(Self.makeJPEG())
        func writeFrame(_ name: String, fields: String?, embedded: Bool) throws {
            let imageURL = root.appending(path: name + ".jpg")
            if embedded, let fields {
                var segment = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
                segment.append(Self.packet(fields))
                let count = segment.count + 2
                let header = Data([0xff, 0xd8, 0xff, 0xe1, UInt8(count >> 8), UInt8(count & 0xff)])
                try (header + segment + image.dropFirst(2)).write(to: imageURL)
            } else {
                try image.write(to: imageURL)
                if let fields { try Self.packet(fields).write(to: root.appending(path: name + ".xmp")) }
            }
        }
        try writeFrame("Source", fields: source, embedded: embedSource)
        try writeFrame("Destination", fields: destination, embedded: embedDestination)
        var captures: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(root) where batch.isComplete { captures = batch.captures }
        let sourceFrame = try #require(captures.first { $0.filename == "Source.jpg" })
        let destinationFrame = try #require(captures.first { $0.filename == "Destination.jpg" })
        try await perform(sourceFrame, destinationFrame)
    }

    private static func packet(_ fields: String) -> Data {
        Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                 xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/"
                 xmlns:extra="urn:editorial-snapshot-test">
          <rdf:Description rdf:about="">\(fields)</rdf:Description>
        </rdf:RDF>
        """.utf8)
    }

    private static func makeJPEG() -> Data? {
        guard let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
