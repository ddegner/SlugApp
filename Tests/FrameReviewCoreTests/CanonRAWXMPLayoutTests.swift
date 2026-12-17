import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct CanonRAWXMPLayoutTests {
    enum Camera: CaseIterable {
        case eosR, eosR6MarkIII

        var model: String { self == .eosR ? "Canon EOS R" : "Canon EOS R6 Mark III" }
        var compressor: String {
            self == .eosR ? "CanonCR3_001/00.09.00/00.00.00" : "CanonCR3_001/00.10.00/00.00.00"
        }
        var rows: Int { self == .eosR ? 4 : 5 }
    }

    @Test(arguments: Camera.allCases, [UInt16(4), UInt16(7)])
    func preservesEveryByteOutsideTheReservedPacket(camera: Camera, quality: UInt16) throws {
        let image = makeCR3(camera, quality: quality)
        let layout = try CanonRAWXMPLayout(image)
        let originalPacket = try XMPPacket(layout.packet(in: image))
        #expect(try originalPacket.metadata().caption == "Before")

        let packet = xmp("After – 東京")
        let updated = try layout.replacingPacket(packet, in: image)
        #expect(updated.count == image.count)
        #expect(updated.prefix(layout.packetRange.lowerBound) == image.prefix(layout.packetRange.lowerBound))
        #expect(updated[layout.packetRange.upperBound...] == image[layout.packetRange.upperBound...])
        #expect(try CanonRAWXMPLayout(updated).packetRange == layout.packetRange)
        let saved = layout.packet(in: updated)
        #expect(saved.count == 65_536)
        #expect(saved.suffix(19) == packet.suffix(19))
        #expect(try XMPPacket(saved).metadata().caption == "After – 東京")

        // A subsequent fixed-size write can use every byte of the reserve.
        let full = padded(xmp("Fills reserve"), to: 65_536)
        let fullOutput = try layout.replacingPacket(full, in: updated)
        #expect(layout.packet(in: fullOutput) == full)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_RAW_EOS_R"] != nil))
    func eosRCameraPacket() throws { try checkCameraPacket("FRAME_REVIEW_TEST_CANON_RAW_EOS_R") }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_CANON_RAW_R6III"] != nil))
    func r6IIICameraPacket() throws { try checkCameraPacket("FRAME_REVIEW_TEST_CANON_RAW_R6III") }

    private func checkCameraPacket(_ variable: String) throws {
        let path = try #require(ProcessInfo.processInfo.environment[variable])
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let layout = try CanonRAWXMPLayout(original)
        let changed = try layout.replacingPacket(xmp("Camera fixture"), in: original)
        #expect(changed.count == original.count)
        #expect(changed[..<layout.packetRange.lowerBound] == original[..<layout.packetRange.lowerBound])
        #expect(changed[layout.packetRange.upperBound...] == original[layout.packetRange.upperBound...])
        #expect(try XMPPacket(layout.packet(in: changed)).metadata().caption == "Camera fixture")
    }

    @Test func refusesOversizedAndMalformedReplacementPackets() throws {
        let image = makeCR3(.eosR)
        let layout = try CanonRAWXMPLayout(image)
        let oversized = xmp(String(repeating: "a", count: 65_536))
        #expect(throws: XMPStoreError.cr3TooLarge) {
            try layout.replacingPacket(oversized, in: image)
        }
        #expect(throws: XMPStoreError.invalidPacket) {
            try layout.replacingPacket(xmp("Locked", ending: "r"), in: image)
        }
    }

    @Test func refusesMismatchedOffsetsAndUnknownCameraLayouts() {
        let unsupported = [
            makeCR3(.eosR, sizeAdjustment: 1),
            makeCR3(.eosR, offsetAdjustment: 1),
            makeCR3(.eosR6MarkIII, previewOffsetAdjustment: 1),
            makeCR3(.eosR6MarkIII, burstOffset: 1),
            makeCR3(.eosR6MarkIII, model: "Canon EOS R5"),
            makeCR3(.eosR, make: "Spoof"),
            makeCR3(.eosR, quality: 65_535),
            makeCR3(.eosR, compressor: "CanonCR3_001/00.10.00/00.00.00"),
            makeCR3(.eosR, reserve: 65_535),
            makeCR3(.eosR, packetEnding: "r"),
            makeCR3(.eosR, duplicateTable: true),
            makeCR3(.eosR, trailingBox: true)
        ]
        for image in unsupported {
            #expect(throws: XMPStoreError.unsupportedCR3) { try CanonRAWXMPLayout(image) }
        }
    }

    private func makeCR3(
        _ camera: Camera, model: String? = nil, make: String = "Canon", quality: UInt16 = 7,
        compressor: String? = nil, reserve: Int = 65_536, packetEnding: String = "w",
        sizeAdjustment: UInt64 = 0, offsetAdjustment: UInt64 = 0, previewOffsetAdjustment: UInt64 = 0,
        burstOffset: UInt64 = 0, duplicateTable: Bool = false, trailingBox: Bool = false
    ) -> Data {
        let fileType = box("ftyp", Data("crx \0\0\0\u{01}crx isom".utf8))
        let packet = box("uuid", Self.adobeID + padded(xmp("Before", ending: packetEnding), to: reserve))
        let preview = box("uuid", Self.previewID + Data([1, 2, 3, 4]))
        let media = box("mdat", Data(0..<80))
        let free = camera == .eosR6MarkIII ? box("free", Data([0, 0, 0, 0])) : Data()
        let converter = box("CNCV", Data((compressor ?? camera.compressor).utf8))
        let identity = box("CMT1", tiff([
            (271, 2, UInt32(make.utf8.count + 1), Data(make.utf8) + Data([0])),
            (272, 2, UInt32((model ?? camera.model).utf8.count + 1), Data((model ?? camera.model).utf8) + Data([0]))
        ]))
        let settings = Data([8, 0, 0, 0, 0, 0]) + integer(quality, byteOrder: .little)
        let maker = box("CMT3", tiff([(1, 3, 4, settings)]))
        func movie(_ offsets: Data) -> Data {
            let table = box("CTBO", offsets)
            return box("moov", box("uuid", Self.cameraID + converter + table + (duplicateTable ? table : Data())
                                       + identity + maker))
        }
        let packetStart = UInt64(fileType.count + movie(Data(count: 4 + 20 * camera.rows)).count)
        let previewStart = packetStart + UInt64(packet.count)
        let mediaStart = previewStart + UInt64(preview.count + free.count)
        var offsets = integer(UInt32(camera.rows))
        for (index, start, size) in [(1, packetStart + offsetAdjustment, UInt64(packet.count) + sizeAdjustment),
                                     (2, previewStart + previewOffsetAdjustment, UInt64(preview.count)),
                                     (3, mediaStart, UInt64(media.count)), (4, 0, 0), (5, burstOffset, 0)].prefix(camera.rows) {
            offsets += integer(UInt32(index)) + integer(start) + integer(size)
        }
        let trailer = trailingBox ? box("uuid", Self.adobeID + Data([1])) : Data()
        return fileType + movie(offsets) + packet + preview + free + media + trailer
    }

    private func box(_ type: String, _ body: Data) -> Data {
        integer(UInt32(8 + body.count)) + Data(type.utf8) + body
    }

    private func tiff(_ fields: [(tag: UInt16, type: UInt16, count: UInt32, value: Data)]) -> Data {
        func little<T: FixedWidthInteger>(_ value: T) -> Data { integer(value, byteOrder: .little) }
        var header = Data([0x49, 0x49]) + little(UInt16(42)) + little(UInt32(8)) + little(UInt16(fields.count))
        let directoryEnd = 14 + 12 * fields.count
        var outOfLine = Data()
        for field in fields {
            header += little(field.tag) + little(field.type) + little(field.count)
            if field.value.count <= 4 {
                header += field.value + Data(count: 4 - field.value.count)
            } else {
                header += little(UInt32(directoryEnd + outOfLine.count))
                outOfLine += field.value
            }
        }
        return header + little(UInt32(0)) + outOfLine
    }

    private func integer<T: FixedWidthInteger>(_ value: T, byteOrder: TIFFByteOrder = .big) -> Data {
        Data(byteOrder.bytes(value))
    }

    private func xmp(_ caption: String, ending: String = "w") -> Data {
        Data("""
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <rdf:Description rdf:about="">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">\(caption)</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        <?xpacket end="\(ending)"?>
        """.utf8)
    }

    private func padded(_ packet: Data, to capacity: Int) -> Data {
        let ending = packet.suffix(19)
        return packet.dropLast(19) + Data(repeating: 0x20, count: capacity - packet.count) + ending
    }

    private static let cameraID = Data([0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                        0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48])
    private static let adobeID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                                       0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])
    private static let previewID = Data([0xea, 0xf4, 0x2b, 0x5e, 0x1c, 0x98, 0x4b, 0x88,
                                         0xb9, 0xfb, 0xb7, 0xdc, 0x40, 0x6e, 0x4d, 0x16])
}
