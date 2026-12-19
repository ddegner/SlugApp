import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@Suite(.serialized)
struct NikonRAWXMPLayoutTests {
    private static let fixturePath = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF"]
    private static let fixtureDirectory = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF_DIR"]

    @Test func rejectsMalformedHeader() {
        let incompleteTIFFs = [Data(), Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0])]
        for file in incompleteTIFFs {
            #expect(throws: XMPStoreError.unsupportedNEF) { try NikonRAWXMPLayout(file) }
        }
    }

    @Test func isolatesTheReservedPacketInABoundedNikonTIFF() throws {
        let original = syntheticNikon()
        let range = try packetRange(in: original)
        let layout = try NikonRAWXMPLayout(original)
        let written = try layout.replacingPacket(packet("Caption"), in: original)
        try verifyReplacement(written, for: original, in: range, caption: "Caption")
        let intended = try XMPPacket(layout.packet(in: written))
        let verify = try #require(MetadataRenderer.stagedVerification(layout: .nef(layout), kind: .nef,
            original: original, packet: intended, verifiesStagedJPEG: false, fileExtension: "NEF", readerVersion: .current))
        try verify(written)
        var damaged = written
        damaged[0] ^= 1
        #expect(throws: XMPStoreError.conflict) { try verify(damaged) }
        try verifyRejections(in: original)
        #expect(throws: XMPStoreError.unsupportedNEF) { try NikonRAWXMPLayout(syntheticNikon(withRawStrip: false)) }
    }

    @Test func rejectsNikonLensOffsetsThatCanReachIntoThePacket() {
        #expect(throws: XMPStoreError.unsupportedNEF) {
            try NikonRAWXMPLayout(syntheticNikon(lensInfoBeforePacket: true))
        }
    }

    @Test(.enabled(if: fixturePath != nil))
    func preservesEveryByteOutsideTheCameraPacketAndAllowsAnotherWrite() throws {
        let path = try #require(Self.fixturePath)
        let original = try Data(contentsOf: URL(filePath: path), options: .mappedIfSafe)
        let range = try packetRange(in: original)
        let layout = try NikonRAWXMPLayout(original)

        let first = try layout.replacingPacket(packet("Caption 東京"), in: original)
        try verifyReplacement(first, for: original, in: range, caption: "Caption 東京")

        let caption = "Full reserve"
        let full = paddedPacket(caption, to: range.count)
        let second = try NikonRAWXMPLayout(first).replacingPacket(full, in: first)
        try verifyReplacement(second, for: original, in: range, caption: caption)
        #expect(try NikonRAWXMPLayout(second).packet(in: second) == full)
    }

    @Test(.enabled(if: fixturePath != nil))
    func rejectsAliasedStorageReadOnlyPacketsAndOversizedReplacements() throws {
        let path = try #require(Self.fixturePath)
        let original = try Data(contentsOf: URL(filePath: path), options: .mappedIfSafe)
        try verifyRejections(in: original)
    }

    private func verifyRejections(in original: Data) throws {
        let range = try packetRange(in: original)
        let layout = try NikonRAWXMPLayout(original)

        var locked = original
        let trailer = Data("<?xpacket end=\"w\"?>".utf8)
        let trailerRange = try #require(original.range(of: trailer, options: .backwards, in: range))
        locked[trailerRange.lowerBound + 15] = UInt8(ascii: "r")
        #expect(throws: XMPStoreError.unsupportedNEF) { try NikonRAWXMPLayout(locked) }

        var aliased = original
        let strip = try rootField(273, in: original)
        aliased.replaceSubrange((strip.offset + 8)..<(strip.offset + 12),
                                with: strip.order.bytes(UInt32(range.lowerBound)))
        #expect(throws: XMPStoreError.unsupportedNEF) { try NikonRAWXMPLayout(aliased) }

        var incompleteStrip = original
        let size = try rootField(279, in: original)
        incompleteStrip.replaceSubrange((size.offset + 8)..<(size.offset + 12), with: Data(count: 4))
        #expect(throws: XMPStoreError.unsupportedNEF) { try NikonRAWXMPLayout(incompleteStrip) }

        let tooLarge = paddedPacket("Overflow", to: range.count + 1)
        #expect(throws: XMPStoreError.nefTooLarge) {
            try layout.replacingPacket(tooLarge, in: original)
        }
    }

    @Test(.enabled(if: fixtureDirectory != nil))
    func verifiesReservedPacketOnPublicCameraSamples() throws {
        let directory = URL(filePath: try #require(Self.fixtureDirectory), directoryHint: .isDirectory)
        let samples = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Nikon-") && $0.pathExtension == "NEF" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(!samples.isEmpty)
        for sample in samples {
            let caption = sample.lastPathComponent
            do {
                let original = try Data(contentsOf: sample, options: .mappedIfSafe)
                let range = try packetRange(in: original)
                let layout = try NikonRAWXMPLayout(original)
                let edited = try layout.replacingPacket(packet(caption), in: original)
                try verifyReplacement(edited, for: original, in: range, caption: caption)
            } catch {
                Issue.record("\(caption): \(error)")
            }
        }
    }

    private func verifyReplacement(
        _ written: Data, for original: Data, in range: Range<Int>, caption: String
    ) throws {
        try #require(written.count == original.count)
        #expect(written[..<range.lowerBound] == original[..<range.lowerBound])
        #expect(written[range.upperBound...] == original[range.upperBound...])
        #expect(try packetRange(in: written) == range)
        let packet = try NikonRAWXMPLayout(written).packet(in: written)
        #expect(packet == Data(written[range]))
        #expect(try XMPPacket(packet).metadata().caption == caption)
    }

    private func syntheticNikon(withRawStrip: Bool = true, lensInfoBeforePacket: Bool = false) -> Data {
        let make = Data("NIKON CORPORATION\0".utf8)
        let model = Data("NIKON Z 6\0".utf8)
        let xmp = paddedPacket("Before", to: 12_288)
        let xmpOffset = 552
        let exifOffset = xmpOffset + xmp.count
        let makerNoteOffset = exifOffset + 18
        let note = Data("Nikon\0\u{02}\u{11}\0\0II*\0\u{08}\0\0\0".utf8) + directory([(1, 7, 4, 0x3030_3330)])
        let stripOffset = makerNoteOffset + note.count
        let emptySubIFD = stripOffset + 8
        let lensInfoOffset = lensInfoBeforePacket ? 256 : emptySubIFD + 2 + 4 * 12 + 4
        let correctionOffset = lensInfoBeforePacket ? xmpOffset + 1_024 : lensInfoOffset + 36
        let correctionLength = 84
        let lensInfoHeader = Data("Nikon\0\u{01}\u{01}\0\0II*\0\u{08}\0\0\0".utf8)
        var lensInfo = lensInfoHeader + directory([
            (5, 7, UInt32(correctionLength), UInt32(correctionOffset - lensInfoOffset - 10)),
        ])
        // In the rejected case this nested unsigned offset points into the XMP padding.
        if !lensInfoBeforePacket { lensInfo += Data(repeating: 0x20, count: correctionLength) }
        let root = directory([
            (262, 3, 1, 32803), (271, 2, UInt32(make.count), 118), (272, 2, UInt32(model.count), 136),
            (273, 4, 1, withRawStrip ? UInt32(stripOffset) : 0), (279, 4, 1, withRawStrip ? 8 : 0),
            (330, 4, 1, UInt32(emptySubIFD)),
            (700, 1, UInt32(xmp.count), UInt32(xmpOffset)), (34665, 4, 1, UInt32(exifOffset)),
        ])
        var file = Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0]) + root
        file += Data(count: 118 - file.count) + make + model
        file += Data(count: xmpOffset - file.count) + xmp
        file += directory([(37500, 7, UInt32(note.count), UInt32(makerNoteOffset))]) + note
        file += Data(0...7)
        file += directory([(262, 3, 1, 32803), (273, 4, 1, 0), (279, 4, 1, 0),
                           (0xC7D5, 7, UInt32(lensInfo.count), UInt32(lensInfoOffset))])
        if lensInfoBeforePacket {
            file.replaceSubrange(lensInfoOffset..<(lensInfoOffset + lensInfo.count), with: lensInfo)
        } else {
            file += lensInfo
        }
        return file
    }

    private func directory(_ fields: [(tag: UInt16, type: UInt16, count: UInt32, value: UInt32)]) -> Data {
        let little = TIFFByteOrder.little
        var bytes = Data(little.bytes(UInt16(fields.count)))
        for field in fields {
            bytes += Data(little.bytes(field.tag) + little.bytes(field.type))
            bytes += Data(little.bytes(field.count) + little.bytes(field.value))
        }
        return bytes + Data(count: 4)
    }

    private func packetRange(in data: Data) throws -> Range<Int> {
        let row = try rootField(700, in: data)
        let range = data.withUnsafeBytes { bytes in
            let offset = Int(row.order.uint32(bytes, at: row.offset + 8))
            let count = Int(row.order.uint32(bytes, at: row.offset + 4))
            return offset..<(offset + count)
        }
        return try #require(range.upperBound <= data.count ? range : nil)
    }

    private func rootField(_ tag: UInt16, in data: Data) throws -> (offset: Int, order: TIFFByteOrder) {
        let order: TIFFByteOrder = data.starts(with: [0x49, 0x49]) ? .little : .big
        let row = data.withUnsafeBytes { bytes -> Int? in
            let root = Int(order.uint32(bytes, at: 4))
            let count = Int(order.uint16(bytes, at: root))
            let start = root + 2
            return stride(from: start, to: start + count * 12, by: 12).first {
                order.uint16(bytes, at: $0) == tag
            }
        }
        return (try #require(row), order)
    }

    private func packet(_ caption: String) -> Data {
        Data("""
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <rdf:Description rdf:about="">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(caption)</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        <?xpacket end="w"?>
        """.utf8)
    }

    private func paddedPacket(_ caption: String, to capacity: Int) -> Data {
        let packet = packet(caption)
        let trailerLength = 19
        return packet.dropLast(trailerLength) + Data(repeating: 0x20, count: capacity - packet.count)
            + packet.suffix(trailerLength)
    }
}
