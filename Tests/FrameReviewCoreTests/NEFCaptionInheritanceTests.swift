import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct NEFCaptionInheritanceTests {
    private static let fixtureDirectory = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF_DIR"]
    private static let cameraCaption = "Camera description"
    private static let physicalCaption = "Physical XMP caption"
    private static let pairedCaption = "Paired JPEG caption"

    @Test func editorialSnapshotRoundTripsBetweenARawPairAndJPEG() async throws {
        let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/"
                     xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:iptc="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/">
              <rdf:Description rdf:about="">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(Self.physicalCaption)</rdf:li></rdf:Alt></dc:description>
                <dc:creator><rdf:Seq><rdf:li>Raw Author</rdf:li><rdf:li>Raw Coauthor</rdf:li></rdf:Seq></dc:creator>
                <xmp:Rating>4</xmp:Rating>
                <iptc:CreatorContactInfo rdf:parseType="Resource"><iptc:CiEmailWork>raw@example.test</iptc:CiEmailWork></iptc:CreatorContactInfo>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rawBytes = metadataOnlyNikon(packet: packet)
        let pairedJPEG = folder.appending(path: "Frame.JPG")
        let standaloneJPEG = folder.appending(path: "Standalone.JPG")
        try writePairedJPEG(to: pairedJPEG)
        let pair = try await writeUndecodableCapture(rawBytes, in: folder)
        try #require(pair.isPair)
        try writePairedJPEG(to: standaloneJPEG)
        let pairedBytes = try Data(contentsOf: pairedJPEG)
        let standaloneBytes = try Data(contentsOf: standaloneJPEG)
        let store = XMPStore()

        func standaloneCapture() async throws -> PhotoCapture {
            for try await scan in PhotoLibrary.scan(folder) where scan.isComplete {
                return try #require(scan.captures.first { $0.filename == standaloneJPEG.lastPathComponent })
            }
            throw XMPStoreError.invalidLocation
        }

        #expect(try await store.readEditorialMetadataSnapshot(for: pair).values.caption == Self.pairedCaption)
        let fromRaw = try await store.readEditorialMetadataSnapshot(for: pair, readOrder: .sidecarRAWJPEG)
        #expect(fromRaw.values.caption == Self.physicalCaption)
        #expect(fromRaw.creators == ["Raw Author", "Raw Coauthor"])
        #expect(try await store.readSelectionEditorialMetadata(for: pair).values.iptc[.contactEmail] == .text("raw@example.test"))
        let jpegPaste = try await store.planEditorialMetadataPaste(fromRaw, to: try await standaloneCapture())
        _ = try await store.apply(jpegPaste)

        let savedJPEG = try await standaloneCapture()
        #expect(try await store.readEditorialMetadataSnapshot(for: savedJPEG) == fromRaw)
        let fromJPEG = try await store.readEditorialMetadataSnapshot(
            for: savedJPEG, applying: XMPPatch(caption: .set("Revised JPEG caption"), iptc: [.contactEmail: .clear])
        )
        let rawPaste = try await store.planEditorialMetadataPaste(fromJPEG, to: pair)
        let savedRaw = try await store.apply(rawPaste)
        let complete = try XMPPacket(Data(contentsOf: pair.sidecar))
        #expect(complete.hasCompleteSelectionEditorialMetadata(savedRaw))
        let selected = try await store.readSelectionEditorialMetadata(for: pair)
        #expect(selected.values.caption == "Revised JPEG caption")
        #expect(selected.values.iptc[.contactEmail] == nil)
        #expect(selected.values.rating == nil)
        #expect(try await store.readReviewMetadata(for: pair).values.rating == 4)

        let contact = try #require(complete.document.nodes(forXPath: "//*[local-name()='CiEmailWork']").first)
        contact.detach()
        try complete.document.xmlData(options: [.nodePreserveAll]).write(to: pair.sidecar)
        let partial = try await store.readSelectionEditorialMetadata(for: pair)
        #expect(partial.version != selected.version)
        #expect(partial.values.caption == "Revised JPEG caption")
        #expect(partial.values.iptc[.contactEmail] == .text("raw@example.test"))
        #expect(try Data(contentsOf: pair.primary.url) == rawBytes)
        #expect(try Data(contentsOf: pairedJPEG) == pairedBytes)
        #expect(try Data(contentsOf: standaloneJPEG) == standaloneBytes)
    }

    @Test func editorialSnapshotRefusesUnreadableEmbeddedRawMetadata() async throws {
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = metadataOnlyNikon(packet: Data("<broken packet".utf8))
        let capture = try await writeUndecodableCapture(raw, in: folder)
        await #expect(throws: XMPStoreError.self) {
            try await XMPStore().readEditorialMetadataSnapshot(for: capture)
        }
    }

    @Test(arguments: [XMPCaptionPlacement.append, .prefix])
    func batchCaptionReadsThePhysicalPacketWhenImageIOHasNoImage(_ placement: FrameReviewMetadata.XMPCaptionPlacement) async throws {
        let packet = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
              <rdf:Description rdf:about="">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(Self.physicalCaption)</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
        let rawBytes = metadataOnlyNikon(packet: packet)
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = try await writeUndecodableCapture(rawBytes, in: folder)
        let image = capture.primary
        #expect(TIFFCaptureMetadata.readEditorialPacket(from: image.url) == packet)

        let store = XMPStore()
        #expect(try await store.readEmbedded(image.url).caption == Self.physicalCaption)
        let addition = " + batch edit + "
        let expected = placement == .append ? Self.physicalCaption + addition : addition + Self.physicalCaption
        let patch = XMPPatch(caption: .set(addition), captionPlacement: placement)
        let sampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: image,
            validatingCapture: capture, includePreview: true
        )
        #expect(sampled.preview?.before.caption == Self.physicalCaption)
        #expect(sampled.preview?.after.caption == expected)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))

        #expect(throws: XMPStoreError.invalidLocation) {
            _ = try XMPStore.renderCopySidecar(
                patch, sourceSidecar: capture.sidecar, sourceImage: image.url,
                metadataReaderVersion: .protectedCreatorIdentityInheritance
            )
        }
        let copy = try #require(try XMPStore.renderCopySidecar(patch, sourceSidecar: capture.sidecar, sourceImage: image.url))
        #expect(try XMPPacket(copy).metadata().caption == expected)
        let unsampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: image,
            validatingCapture: capture
        )
        #expect(try await store.apply(unsampled).metadata.caption == expected)
        #expect(try await store.read(capture.sidecar).metadata.caption == expected)
        #expect(try Data(contentsOf: image.url) == rawBytes)
    }

    @Test(arguments: [false, true])
    func batchCaptionRequiresReadableMetadataBeforeInheriting(_ malformedPacket: Bool) async throws {
        let rawBytes = metadataOnlyNikon(packet: malformedPacket ? Data("<broken packet".utf8) : nil)
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = try await writeUndecodableCapture(rawBytes, in: folder)
        let image = capture.primary
        let store = XMPStore()
        #expect(try await store.readEmbedded(image.url).caption == nil)

        let append = XMPPatch(caption: .set(" + batch edit"), captionPlacement: .append)
        await #expect(throws: XMPStoreError.invalidLocation) {
            _ = try await store.planSidecarWrite(
                append, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: image,
                validatingCapture: capture, includePreview: true
            )
        }
        let unsampled = try await store.planSidecarWrite(
            append, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: image,
            validatingCapture: capture
        )
        do {
            _ = try await store.apply(unsampled)
            Issue.record("Appended a caption without a readable source")
        } catch let failure as XMPSidecarWriteFailure {
            #expect(failure.publication == .notPublished)
            #expect(failure.underlyingError as? XMPStoreError == .invalidLocation)
        }
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        #expect(try Data(contentsOf: image.url) == rawBytes)
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: [true, false])
    func plannedCaptionMatchesFrameDetailsOnPairedD750(withPhysicalCaption: Bool) async throws {
        let samples = URL(filePath: try #require(Self.fixtureDirectory), directoryHint: .isDirectory)
        let original = try Data(contentsOf: samples.appending(path: "Nikon-898.NEF"))
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nef = folder.appending(path: "Frame.NEF")
        let jpeg = folder.appending(path: "Frame.JPG")
        let rawBytes = try withPhysicalCaption ? d750WithConflictingCaptions(original) : original
        try rawBytes.write(to: nef)
        try writePairedJPEG(to: jpeg)
        let jpegBytes = try Data(contentsOf: jpeg)

        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { captures = scan.captures }
        let capture = try #require(captures.first)
        let paired = try #require(capture.raster)
        #expect(capture.isPair)
        #expect(capture.primary.kind == .raw)
        #expect(capture.primary.url.pathExtension == "NEF")

        let store = XMPStore()
        let expectedBefore = withPhysicalCaption ? Self.physicalCaption : nil
        let addition = " + batch edit"
        let patch = XMPPatch(caption: .set(addition), captionPlacement: .append)
        let expectedAfter = (expectedBefore ?? "") + addition
        #expect(try await store.readEmbedded(capture.primary.url).caption == expectedBefore)
        #expect(try await store.readEmbedded(paired.url).caption == Self.pairedCaption)

        let sampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
            validatingCapture: capture, includePreview: true
        )
        let preview = try #require(sampled.preview)
        #expect(preview.before.caption == expectedBefore)
        #expect(preview.after.caption == expectedAfter)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))

        // Already prepared transfer rows retain their old resolver and byte interpretation.
        let replayBytes = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: capture.sidecar, sourceImage: capture.primary.url,
            metadataReaderVersion: .protectedCreatorIdentityInheritance
        ))
        let replayCaption = try XMPPacket(replayBytes).metadata().caption
        #expect(replayCaption == (withPhysicalCaption ? Self.cameraCaption : "") + addition)
        let newCopy = try #require(try XMPStore.renderCopySidecar(
            patch, sourceSidecar: capture.sidecar, sourceImage: capture.primary.url
        ))
        #expect(try XMPPacket(newCopy).metadata().caption == expectedAfter)

        let unsampled = try await store.planSidecarWrite(
            patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
            validatingCapture: capture
        )
        let saved = try await store.apply(unsampled)
        #expect(saved.metadata.caption == expectedAfter)

        if withPhysicalCaption {
            _ = try await store.apply(XMPPatch(caption: .set("")), to: capture.sidecar, expected: saved.version)
            let explicitEmpty = try await store.planSidecarWrite(
                patch, to: capture.sidecar, sourceFiles: capture.files, inheritingKeywordsFrom: capture.primary,
                validatingCapture: capture, includePreview: true
            )
            #expect(explicitEmpty.preview?.before.caption == "")
            #expect(explicitEmpty.preview?.after.caption == addition)
        }
        #expect(try Data(contentsOf: nef) == rawBytes)
        #expect(try Data(contentsOf: jpeg) == jpegBytes)
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: ["Nikon-898.NEF", "Nikon-3581.NEF"])
    func nefReviewLabelParityAfterEmbeddingAClear(_ sample: String) async throws {
        let samples = URL(filePath: try #require(Self.fixtureDirectory), directoryHint: .isDirectory)
        let original = samples.appending(path: sample)
        let originalBytes = try Data(contentsOf: original)
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let nef = folder.appending(path: "Frame.NEF")
        let jpeg = folder.appending(path: "Frame.JPG")
        try FileManager.default.copyItem(at: original, to: nef)
        try writePairedJPEG(to: jpeg, label: "Purple")
        let pairedBytes = try Data(contentsOf: jpeg)
        let store = XMPStore()
        let before = try await readPair(in: folder)
        try #require(try XMPPacket(TIFFCaptureMetadata.readEditorialPacket(from: nef)).labelText() == nil)
        try await checkReviewLabel("Purple", for: before, store: store, context: "\(sample), absent physical label")

        let missing = try await store.read(before.sidecar)
        let saved = try await store.apply(XMPPatch(label: .clear), to: before.sidecar, expected: missing.version)
        try #require(saved.hasExplicitLabel && saved.metadata.label == nil)
        let result = try await store.embedSavedMetadata(from: before.sidecar, in: before.primary,
                                                       sourceFiles: [try #require(before.raster)])
        try #require(result.revision != before.primary.revision)
        try FileManager.default.removeItem(at: before.sidecar)

        let after = try await readPair(in: folder)
        let physicalPacket = try #require(TIFFCaptureMetadata.readEditorialPacket(from: nef))
        #expect(try XMPPacket(physicalPacket).labelText() == "")
        try await checkReviewLabel("", for: after, store: store, context: "\(sample), physical blank label")
        #expect(try Data(contentsOf: jpeg) == pairedBytes)
        #expect(try Data(contentsOf: original) == originalBytes)
    }

    @Test(arguments: [false, true])
    func metadataOnlyNefReviewLabelParityWithAPhysicalBlank(_ padsPacket: Bool) async throws {
        let packet = colorLabelPacket("") + Data(count: padsPacket ? 4 : 0)
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writePairedJPEG(to: folder.appending(path: "Frame.JPG"), label: "Purple")
        let capture = try await writeUndecodableCapture(metadataOnlyNikon(packet: packet), in: folder)
        try #require(capture.isPair && capture.primary.kind == .raw)
        #expect(TIFFCaptureMetadata.readEditorialPacket(from: capture.primary.url) == packet)
        let store = XMPStore()
        try await checkReviewLabel("", for: capture, store: store, context: "metadata-only NEF, physical blank label")
        #expect(try await store.readEmbeddedLabel(capture.primary.url) == "")

        let empty = try await store.read(capture.sidecar)
        _ = try await store.apply(
            XMPPatch(rating: .set(4), iptc: [.photoMechanicColorClass: .set(.text("6"))]),
            to: capture.sidecar, expected: empty.version
        )
        let ratedPair = try await readPair(in: folder)
        let marks = try await store.readReviewMarks(for: [ratedPair])
        let full = try await store.readReviewMetadata(for: ratedPair)
        #expect(marks[0]?.rating == 4)
        #expect(full.values.rating == 4)
        #expect(marks[0]?.label == "Purple")
        #expect(full.portableLabel == "Purple")
        #expect(try await store.readReviewMetadata(for: ratedPair, readOrder: .sidecarRAWJPEG).portableLabel == "")
        #expect(try await store.readRating(sidecar: capture.sidecar, embedded: capture.primary.url) == 4)
    }

    @Test func metadataOnlyNefPreservesPhotoMechanicColorClassFallback() async throws {
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writePairedJPEG(to: folder.appending(path: "Frame.JPG"))
        let raw = metadataOnlyNikon(packet: colorLabelPacket(nil, photoMechanicClass: 4))
        let capture = try await writeUndecodableCapture(raw, in: folder)
        try #require(capture.isPair && capture.primary.kind == .raw)
        let store = XMPStore()

        let initial = try await store.readReviewMarks(for: [capture])
        #expect(initial[0]?.label == "Green")
        #expect(try await store.readReviewMetadata(for: capture).portableLabel == "Green")
        #expect(try await store.readEmbeddedLabel(capture.primary.url) == nil)

        let empty = try await store.read(capture.sidecar)
        _ = try await store.apply(XMPPatch(iptc: [.photoMechanicColorClass: .set(.text("2"))]),
                                  to: capture.sidecar, expected: empty.version)
        let updated = try await readPair(in: folder)
        let latest = try await store.readReviewMarks(for: [updated])
        #expect(latest[0]?.label == "Orange")
        #expect(try await store.readReviewMetadata(for: updated).portableLabel == "Orange")
    }

    @Test(arguments: [String?.none, "0", "4", "-1", "2.5"])
    func metadataOnlyNefUsesTheSameRatingInEveryReviewProjection(_ physicalRating: String?) async throws {
        let folder = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpeg = folder.appending(path: "Frame.JPG")
        try writePairedJPEG(to: jpeg, label: "Purple", rating: "5")
        let packet = colorLabelPacket(nil, rating: physicalRating)
        let capture = try await writeUndecodableCapture(metadataOnlyNikon(packet: packet), in: folder)
        let store = XMPStore()
        let rawRating = physicalRating.flatMap(Int.init)
        for order in [MetadataReadOrder.default, .sidecarRAWJPEG] {
            let expected = order == .default || physicalRating == nil ? 5 : rawRating
            let review = try await store.readReviewMetadata(for: capture, readOrder: order)
            let selected = try await store.readSelectionEditorialMetadata(for: capture, readOrder: order)
            let marks = try await store.readReviewMarks(for: [capture], readOrder: order)
            let direct = try await store.readReviewMarks(sidecar: capture.sidecar, embedded: capture.primary.url,
                                                         pairedJPEG: jpeg, readOrder: order)
            #expect(review.values.rating == expected)
            #expect(review.values.hasExplicitRating)
            #expect(selected.values.rating == expected)
            #expect(marks[0]?.rating == expected)
            #expect(direct.rating == expected)
        }
        #expect(try await store.readRating(sidecar: capture.sidecar, embedded: capture.primary.url) == rawRating)
        let full = try await store.readReviewMetadata(for: capture)
        let batch = try #require(try await store.readReviewMarks(for: [capture]).first ?? nil)
        #expect(batch.label == "Purple" && full.portableLabel == "Purple")

        _ = try await store.apply(XMPPatch(rating: .set(0), label: .clear), to: capture.sidecar, expected: full.snapshot.version)
        let cleared = try await readPair(in: folder)
        let clearedFull = try await store.readReviewMetadata(for: cleared)
        let clearedBatch = try #require(try await store.readReviewMarks(for: [cleared]).first ?? nil)
        #expect(clearedFull.values.rating == 0 && clearedBatch.rating == 0)
        #expect(clearedFull.portableLabel == "" && clearedBatch.label == "")
    }

    private func readPair(in folder: URL) async throws -> PhotoCapture {
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { captures = scan.captures }
        try #require(captures.count == 1)
        let capture = try #require(captures.first)
        try #require(capture.isPair && capture.primary.kind == .raw && capture.raster?.kind == .raster)
        return capture
    }

    private func checkReviewLabel(_ expected: String, for capture: PhotoCapture, store: XMPStore, context: String) async throws {
        let raster = try #require(capture.raster)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        #expect(try await store.readReviewMetadata(for: capture).portableLabel == "Purple")
        let full = try await store.readReviewMetadata(for: capture, readOrder: .sidecarRAWJPEG)
        let lightweight = try await store.readReviewMarks(for: [capture], readOrder: .sidecarRAWJPEG)
        let direct = try await store.readReviewMarks(sidecar: capture.sidecar, embedded: capture.primary.url, pairedJPEG: raster.url, readOrder: .sidecarRAWJPEG)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let imageSource = CGImageSourceCreateWithURL(capture.primary.url as CFURL, options)
        let nativeMetadata = imageSource.flatMap {
            CGImageSourceCopyMetadataAtIndex($0, CGImageSourceGetPrimaryImageIndex($0), options)
        }
        let nativeLabel = nativeMetadata.flatMap {
            CGImageMetadataCopyStringValueWithPath($0, nil, "xmp:Label" as CFString) as String?
        }
        print("NEF-PROBE \(context): RAW ImageIO=\(String(reflecting: nativeLabel)) full=\(String(reflecting: full.portableLabel)) batch=\(String(reflecting: lightweight.first.flatMap { $0?.label })) direct=\(String(reflecting: direct.label))")
        #expect(try await store.readEmbeddedLabel(raster.url) == "Purple")
        #expect(!full.snapshot.hasExplicitLabel)
        #expect(full.portableLabel == expected)
        #expect(lightweight.first.flatMap { $0?.label } == expected)
        #expect(direct.label == expected)
    }

    private func colorLabelPacket(_ label: String?, photoMechanicClass: Int? = nil, rating: String? = nil) -> Data {
        let labelAttribute = label.map { "xmp:Label=\"\($0)\"" } ?? ""
        let classAttribute = photoMechanicClass.map { "pm:ColorClass=\"\($0)\"" } ?? ""
        let ratingAttribute = rating.map { "xmp:Rating=\"\($0)\"" } ?? ""
        return Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                    xmlns:pm="http://ns.camerabits.com/photomechanic/1.0/" \(labelAttribute) \(classAttribute) \(ratingAttribute)/>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
    }

    private func d750WithConflictingCaptions(_ original: Data) throws -> Data {
        // Reuse the D750's 37-byte Artist allocation for ImageDescription. Keep offsets
        // and tag order intact, then fill the existing writable tag-700 packet slot.
        let order = TIFFByteOrder.little
        try #require(original.prefix(8) == Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]))
        let count = original.withUnsafeBytes { Int(order.uint16($0, at: 8)) }
        let range = 10..<(10 + count * 12)
        try #require(range.upperBound <= original.count)
        var entries = stride(from: range.lowerBound, to: range.upperBound, by: 12)
            .map { original.subdata(in: $0..<($0 + 12)) }
        func tag(_ entry: Data) -> UInt16 { entry.withUnsafeBytes { order.uint16($0, at: 0) } }
        let artist = try #require(entries.firstIndex { tag($0) == 315 })
        var description = entries.remove(at: artist)
        let (type, capacity, offset) = description.withUnsafeBytes {
            (order.uint16($0, at: 2), Int(order.uint32($0, at: 4)), Int(order.uint32($0, at: 8)))
        }
        let cameraBytes = Data(Self.cameraCaption.utf8)
        try #require(type == 2 && capacity == 37 && cameraBytes.count < capacity && offset + capacity <= original.count)
        let insertion = try #require(entries.firstIndex { tag($0) > 270 })
        description.replaceSubrange(0..<2, with: order.bytes(UInt16(270)))
        entries.insert(description, at: insertion)
        var changed = original
        changed.replaceSubrange(range, with: entries.joined())
        changed.replaceSubrange(offset..<(offset + capacity), with: cameraBytes + Data(count: capacity - cameraBytes.count))
        let packet = Data("""
            <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
              <rdf:Description rdf:about="">
                <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(Self.physicalCaption)</rdf:li></rdf:Alt></dc:description>
              </rdf:Description>
            </rdf:RDF>
            <?xpacket end="w"?>
            """.utf8)
        return try NikonRAWXMPLayout(changed).replacingPacket(packet, in: changed)
    }

    private func makeFixtureFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "frame-review-nef-caption-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func writeUndecodableCapture(_ data: Data, in folder: URL) async throws -> PhotoCapture {
        let image = folder.appending(path: "Frame.NEF")
        try data.write(to: image)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let imageSource = CGImageSourceCreateWithURL(image as CFURL, options)
        if let imageSource {
            #expect(CGImageSourceGetCount(imageSource) == 0)
            #expect(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, options) == nil)
        }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete { captures = scan.captures }
        return try #require(captures.first)
    }

    // The TIFF directory and editorial packet are complete. There is intentionally no image IFD or pixel data.
    private func metadataOnlyNikon(packet: Data?) -> Data {
        var fields: [(UInt16, UInt16, Data)] = [
            (271, 2, Data("NIKON CORPORATION\0".utf8)), (272, 2, Data("NIKON D750\0".utf8)),
        ]
        if let packet { fields.append((700, 1, packet)) }
        let order = TIFFByteOrder.little
        let start = 8 + 2 + fields.count * 12 + 4
        var bytes = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]) + Data(order.bytes(UInt16(fields.count)))
        var values = Data()
        for (tag, type, value) in fields {
            bytes += Data(order.bytes(tag) + order.bytes(type) + order.bytes(UInt32(value.count)))
            bytes += Data(order.bytes(UInt32(start + values.count)))
            values += value
            if values.count % 2 != 0 { values.append(0) }
        }
        return bytes + Data(count: 4) + values
    }

    private func writePairedJPEG(to url: URL, label: String? = nil, rating: String? = nil) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let editorial = [kCGImagePropertyIPTCCaptionAbstract: Self.pairedCaption] as CFDictionary
        CGImageDestinationAddImage(encoder, image, [kCGImagePropertyIPTCDictionary: editorial] as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
        if label != nil || rating != nil {
            let image = try Data(contentsOf: url)
            try JPEGTestFixture.inserting([try JPEGTestFixture.xmpSegment(colorLabelPacket(label, rating: rating))], in: image).write(to: url)
        }
    }
}
