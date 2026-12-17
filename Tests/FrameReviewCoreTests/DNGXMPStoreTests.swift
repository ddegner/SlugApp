import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct DNGXMPStoreTests {
    @Test(arguments: [DNGFixture.Order.little, .big], [false, true])
    func editsTopLevelXMPWithoutMovingImageOrPrivateData(order: DNGFixture.Order, hasXMP: Bool) async throws {
        let fixture = DNGFixture(order: order)
        let original = fixture.file(packet: hasXMP ? DNGFixture.packet : nil)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Original.DNG")
        try original.write(to: url)
        let image = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore()
        let before = try await store.readDNG(image)
        #expect(before.metadata.label == (hasXMP ? "Green" : nil))

        let saved = try await store.embedDNG(
            XMPPatch(rating: .set(4), label: .set("Purple"), caption: .set("São Paulo editorial")),
            in: image, expected: before.version
        )
        #expect(saved.image.kind == .raw)
        #expect(saved.image.isCurrent())
        #expect(!image.isCurrent())
        #expect(saved.snapshot.metadata.rating == 4)
        #expect(saved.snapshot.metadata.label == "Purple")
        #expect(saved.snapshot.metadata.caption == "São Paulo editorial")
        let output = try Data(contentsOf: url)
        #expect(output.count > original.count)
        #expect(output.prefix(4) == original.prefix(4))
        #expect(output[4..<8] != original[4..<8])
        #expect(output[8..<original.count] == original[8..<original.count])
        #expect(try await store.readDNG(saved.image) == saved.snapshot)

        let layout = try DNGXMPLayout(output)
        let packet = try #require(layout.packet(in: output))
        #expect(packet.starts(with: Data("<?xpacket begin=".utf8)))
        #expect(String(decoding: packet, as: UTF8.self).hasSuffix("<?xpacket end=\"w\"?>"))
        if hasXMP {
            let tree = try XMLDocument(data: packet, options: [.nodeLoadExternalEntitiesNever])
            let privateValue = try tree.nodes(forXPath: "//@*[local-name() = 'Opaque']").first?.stringValue
            #expect(privateValue == "Preserve")
        }

        let cleared = try await store.embedDNG(
            XMPPatch(label: .clear), in: saved.image, expected: saved.snapshot.version
        )
        #expect(cleared.snapshot.metadata.label == nil)
        #expect(cleared.snapshot.hasExplicitLabel)
        let clearedOutput = try Data(contentsOf: url)
        let repeated = try await store.embedDNG(
            XMPPatch(label: .clear), in: cleared.image, expected: cleared.snapshot.version
        )
        #expect(repeated.image == cleared.image)
        #expect(try Data(contentsOf: url) == clearedOutput)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Original.DNG"])
    }

    @Test(arguments: DNGFixture.Invalid.allCases)
    func refusesAmbiguousUnsupportedOrSignedFiles(_ invalid: DNGFixture.Invalid) async throws {
        let fixture = DNGFixture(order: .big)
        let bytes = fixture.file(invalid: invalid)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Unsupported.dng")
        try bytes.write(to: url)
        let image = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore()
        let expected = try await store.read(folder.appendingPathComponent("Absent.xmp"))
        await #expect(throws: XMPStoreError.unsupportedDNG) {
            try await store.readDNG(image)
        }
        await #expect(throws: XMPStoreError.unsupportedDNG) {
            try await store.embedDNG(XMPPatch(label: .set("Green")), in: image, expected: expected.version)
        }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Unsupported.dng"])
    }

    @Test func embedsSavedSidecarWithoutReopeningTheOriginalForAnExplicitRead() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Original.DNG")
        let sidecar = folder.appendingPathComponent("Original.xmp")
        let original = DNGFixture(order: .little).file()
        try original.write(to: url)
        try DNGFixture.packet.write(to: sidecar)
        let image = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore()

        let updated = try await store.embedSavedMetadata(from: sidecar, in: image)
        #expect(updated.isCurrent())
        #expect(!image.isCurrent())
        #expect(try await store.readDNG(updated).metadata.label == "Green")
        let rewritten = try Data(contentsOf: url)
        #expect(rewritten[8..<original.count] == original[8..<original.count])
        #expect(try Data(contentsOf: sidecar) == DNGFixture.packet)
    }

    @Test
    func rejectsAChangedSidecarBeforePublishing() async throws {
        let fixture = DNGFixture(order: .little)
        let original = fixture.file()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Original.DNG")
        let sidecar = folder.appendingPathComponent("Original.xmp")
        try original.write(to: url)
        let file = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore(beforePublish: { try DNGFixture.packet.write(to: sidecar) })
        let before = try await store.readDNG(file)
        let expectedSidecar = try await store.read(sidecar)
        await #expect(throws: XMPStoreError.conflict) {
            try await store.embedDNG(
                XMPPatch(label: .set("Green")), in: file, expected: before.version,
                expectedSidecar: (sidecar, expectedSidecar.version)
            )
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try Data(contentsOf: sidecar) == DNGFixture.packet)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["Original.DNG", "Original.xmp"])
    }

    @Test
    func rejectsAnExternalManifestThatAppearsBeforePublishing() async throws {
        let original = DNGFixture(order: .big).file()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Original.dng")
        let manifest = folder.appendingPathComponent("Original.dng.c2pa")
        try original.write(to: url)
        let file = try #require(PhotoFile(url: url, kind: .raw))
        let store = XMPStore(beforePublish: { try Data([7, 9]).write(to: manifest) })
        let before = try await store.readDNG(file)
        await #expect(throws: XMPStoreError.unsupportedDNG) {
            try await store.embedDNG(XMPPatch(label: .set("Green")), in: file, expected: before.version)
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try Data(contentsOf: manifest) == Data([7, 9]))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["Original.dng", "Original.dng.c2pa"])
    }

    private func temporaryFolder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "FrameReviewDNG-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

struct DNGFixture {
    enum Order { case little, big }
    enum Invalid: CaseIterable {
        case bigTIFF, missingDNGVersion, incompatibleDNGVersion, innerXMP, duplicateXMP, signedFirst, signedLast
        case signedLink, cyclicDirectory, malformedImageRange, truncated
    }

    let order: Order

    static let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
               xmlns:desk="urn:frame-review:test:desk" xmp:Label="Green" desk:Opaque="Preserve"/>
          </rdf:RDF>
        </x:xmpmeta>
        """.utf8)

    private static let signedPacket = Data(String(decoding: packet, as: UTF8.self)
        .replacingOccurrences(of: "xmp:Label=\"Green\"", with: """
            xmlns:dcterms="http://purl.org/dc/terms/" dcterms:provenance="https://example.com/asset.c2pa" xmp:Label="Green"
            """).utf8)

    func file(packet: Data? = nil, invalid: Invalid? = nil) -> Data {
        var contents = Data(order == .little ? [0x49, 0x49] : [0x4d, 0x4d])
        contents.append(digits(UInt16(invalid == .bigTIFF ? 43 : 42)))
        contents.append(digits(UInt32(0)))
        let image = Data([18, 27, 51, 200, 7, 0, 88, 17])
        let privateData = Data("Keep vendor bytes".utf8)
        let imageOffset = append(image, to: &contents)
        let privateOffset = append(privateData, to: &contents)

        var entries = [
            entry(256, kind: 3, count: 1, inline: digits(UInt16(2))),
            entry(257, kind: 3, count: 1, inline: digits(UInt16(4))),
            entry(262, kind: 3, count: 1, inline: digits(UInt16(32803))),
            entry(273, kind: 4, count: 1, inline: digits(invalid == .malformedImageRange ? UInt32(4) : imageOffset)),
            entry(279, kind: 4, count: 1, inline: digits(UInt32(image.count))),
            entry(50740, kind: 1, count: UInt32(privateData.count), inline: digits(privateOffset)),
        ]
        if invalid != .missingDNGVersion {
            entries.append(entry(50706, kind: 1, count: 4, inline: Data([invalid == .incompatibleDNGVersion ? 2 : 1, 2, 0, 0])))
        }
        let existingXMP = switch invalid {
        case .duplicateXMP: Self.packet
        case .signedLink: Self.signedPacket
        default: packet
        }
        if let existingXMP {
            let offset = append(existingXMP, to: &contents)
            let entry = entry(700, kind: 1, count: UInt32(existingXMP.count), inline: digits(offset))
            entries.append(entry)
            if invalid == .duplicateXMP { entries.append(entry) }
        }
        if invalid == .innerXMP {
            let offset = append(Self.packet, to: &contents)
            let row = entry(700, kind: 1, count: UInt32(Self.packet.count), inline: digits(offset))
            let child = append(directory([row]), to: &contents)
            entries.append(entry(330, kind: 4, count: 1, inline: digits(child)))
        }
        let credentials = entry(52545, kind: 7, count: 4, inline: Data("test".utf8))
        if invalid == .signedFirst { entries.append(credentials) }
        var next: UInt32 = 0
        let first = append(directory(entries, next: invalid == .cyclicDirectory ? UInt32(contents.count) : 0), to: &contents)
        if invalid == .signedLast {
            next = append(directory([credentials]), to: &contents)
            let pointer = Int(first) + 2 + entries.count * 12
            contents.replaceSubrange(pointer..<(pointer + 4), with: digits(next))
        }
        contents.replaceSubrange(4..<8, with: digits(first))
        if invalid == .truncated { contents.removeLast() }
        return contents
    }

    private func entry(_ tag: UInt16, kind: UInt16, count: UInt32, inline: Data) -> (UInt16, Data) {
        var data = digits(tag) + digits(kind) + digits(count) + inline
        while data.count < 12 { data.append(0) }
        return (tag, data)
    }

    private func directory(_ rows: [(UInt16, Data)], next: UInt32 = 0) -> Data {
        rows.sorted { $0.0 < $1.0 }.reduce(into: digits(UInt16(rows.count))) { $0.append($1.1) } + digits(next)
    }

    private func append(_ bytes: Data, to output: inout Data) -> UInt32 {
        if output.count % 2 != 0 { output.append(0) }
        let offset = UInt32(output.count)
        output.append(bytes)
        return offset
    }

    private func digits<T: FixedWidthInteger>(_ number: T) -> Data {
        withUnsafeBytes(of: order == .little ? number.littleEndian : number.bigEndian) { Data($0) }
    }
}
