import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct SonyARWXMPLayoutTests {
    @Test func reservedSlotAndDamagedPacketRemainDistinctForAllReaders() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".ARW")
        defer { try? FileManager.default.removeItem(at: url) }
        var payload = SonyARWFixture.reservedPacket
        try SonyARWFixture().file(packet: payload).write(to: url)
        #expect(try XMPStore.storedImagePacket(url) == nil)
        #expect(try TIFFCaptureMetadata.readEditorialPacketForInheritance(from: url) == nil)
        payload[0] = 60
        try SonyARWFixture().file(packet: payload).write(to: url)
        #expect(throws: XMPStoreError.invalidPacket) { try XMPStore.storedImagePacket(url) }
    }

    @Test(arguments: SonyARWFixture.Encoding.allCases)
    func appendsAndReplacesXMPWithoutMovingExistingBytes(_ encoding: SonyARWFixture.Encoding) throws {
        var original = SonyARWFixture(encoding: encoding).file(packet: SonyARWFixture.reservedPacket)
        original.append(0x77)
        let layout = try SonyARWXMPLayout(original)
        #expect(layout.packet(in: original) == nil)

        let new = try layout.replacingPacket(SonyARWFixture.packet, in: original)
        let readback = try SonyARWXMPLayout(new)
        #expect(readback.packet(in: new) == SonyARWFixture.packet)
        try assertOnlyPacketReferenceChanged(original, in: new)

        let cleared = Data(String(decoding: SonyARWFixture.packet, as: UTF8.self)
            .replacingOccurrences(of: "xmp:Label=\"Blue\"", with: "xmp:Label=\"\"").utf8)
        let edited = try readback.replacingPacket(cleared, in: new)
        #expect(try SonyARWXMPLayout(edited).packet(in: edited) == cleared)
        try assertOnlyPacketReferenceChanged(new, in: edited)
    }

    @Test(arguments: [SonyARWFixture.packet, SonyARWFixture.reservedPacket], [UInt16(1), 7])
    func replacesExistingCameraPacketOrZeroPadding(_ packet: Data, type: UInt16) throws {
        let original = SonyARWFixture().file(packet: packet, packetType: type)
        let layout = try SonyARWXMPLayout(original)
        #expect(layout.packet(in: original) == (packet.first == 0 ? nil : packet))
        let updated = try layout.replacingPacket(SonyARWFixture.packet, in: original)
        #expect(try SonyARWXMPLayout(updated).packet(in: updated) == SonyARWFixture.packet)
        try assertOnlyPacketReferenceChanged(original, in: updated)
    }

    @Test(arguments: SonyARWFixture.Invalid.allCases)
    func rejectsUnverifiedOrUnsafeLayouts(_ invalid: SonyARWFixture.Invalid) throws {
        let packet = invalid == .missingXMP ? nil : SonyARWFixture.packet
        let data = SonyARWFixture().file(packet: packet, invalid: invalid)
        #expect(throws: XMPStoreError.unsupportedARW) { try SonyARWXMPLayout(data) }
    }

    private func assertOnlyPacketReferenceChanged(_ original: Data, in edited: Data) throws {
        let order: TIFFByteOrder = .little
        let row = try #require(original.withUnsafeBytes { bytes in
            let end = 10 + Int(order.uint16(bytes, at: 8)) * 12
            return stride(from: 10, to: end, by: 12).first { order.uint16(bytes, at: $0) == 700 }
        })
        let offset = edited.withUnsafeBytes { Int(order.uint32($0, at: row + 8)) }
        #expect(edited.count > original.count)
        #expect(edited.prefix(row + 4) == original.prefix(row + 4))
        #expect(edited[(row + 4)..<(row + 12)] != original[(row + 4)..<(row + 12)])
        #expect(edited[(row + 12)..<original.count] == original[(row + 12)..<original.count])
        #expect(offset == original.count + original.count % 2)
    }
}

struct SonyARWFixture {
    enum Encoding: CaseIterable {
        case compressed12, compressed14, uncompressed14

        var bits: UInt16 { self == .compressed12 ? 12 : 14 }
        var tiffCompression: UInt16 { self == .uncompressed14 ? 1 : 32767 }
        var sonyCompression: UInt16 { self == .uncompressed14 ? 0 : 2 }
        var stripBytes: Int { (self == .uncompressed14 ? 2 : 1) * 6048 * 4024 }
    }

    enum Invalid: CaseIterable {
        case bigTIFF, wrongModel, unknownFirmware, duplicateXMP, competingXMP, credentials, rootCycle, unknownPrivateTag
        case invalidJPEG, overlappingXMP, unsupportedCompression, truncatedStrip, displacedPrivatePayload, wrongMakerNote, makerNotePointer
        case missingXMP, relocatedRoot, unalignedXMP
    }

    static let packet = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Blue"/>
          </rdf:RDF>
        </x:xmpmeta>
        """.utf8)
    static let reservedPacket = Data(repeating: 0, count: 20)

    let encoding: Encoding
    private let order: TIFFByteOrder = .little

    init(encoding: Encoding = .compressed14) { self.encoding = encoding }

    func file(packet: Data? = nil, packetType: UInt16 = 1, invalid: Invalid? = nil) -> Data {
        let addsRootField = invalid == .duplicateXMP || invalid == .credentials || invalid == .unknownPrivateTag
        let count = 10 + (packet == nil ? 0 : 1) + (addsRootField ? 1 : 0)
        let rootSize = 6 + count * 12
        var data = Data([0x49, 0x49, invalid == .bigTIFF ? 43 : 42, 0, 8, 0, 0, 0])
        data.append(Data(repeating: 0, count: rootSize))
        let make = append(Data("SONY\0".utf8), to: &data)
        let model = append(Data((invalid == .wrongModel ? "ILCE-7M4\0" : "ILCE-7M3\0").utf8), to: &data)
        let firmware = append(Data((invalid == .unknownFirmware ? "ILCE-7M3 v9.00\0" : "ILCE-7M3 v1.00\0").utf8), to: &data)
        let preview = append(Data([0xff, 0xd8, 3, 4, 0xff, invalid == .invalidJPEG ? 0 : 0xd9]), to: &data)
        let thumbnailStart = append(Data([0xff, 0xd8, 1, 2, 0xff, 0xd9]), to: &data)
        let thumbnail = append(directory([long(254, 1), short(259, 6), long(513, thumbnailStart), long(514, 6)]), to: &data)
        let makerNoteStart = UInt32(data.count + data.count % 2)
        let makerNoteBytes = directory([reference(invalid == .wrongMakerNote ? 0x1004 : 0x1003, type: 4,
                                                  count: 2, offset: invalid == .makerNotePointer ? preview : makerNoteStart + 18)])
            + Data(repeating: 0, count: 8)
        let makerNote = append(makerNoteBytes, to: &data)
        let exif = append(directory([reference(37500, type: 7, count: makerNoteBytes.count, offset: makerNote)]), to: &data)
        let idc = append(directory([]), to: &data)
        let sr2Start = UInt32(data.count + data.count % 2)
        let encryptedAt = sr2Start + 54
        let sr2 = append(directory([
            long(0x7200, encryptedAt + (invalid == .displacedPrivatePayload ? 2 : 0)), long(0x7201, 8),
            entry(0x7221, type: 7, count: 4, value: Data([0x11, 0x22, 0x33, 0x44])), long(0x7240, idc),
        ]), to: &data)
        _ = append(Data([0xf1, 0x61, 0x87, 0x6c, 0xd6, 0x5b, 0x2e, 0x8b]), to: &data)

        let packetOffset = packet.map { append($0, to: &data) }
        let strip = append(Data(repeating: 0x37, count: encoding.stripBytes - (invalid == .truncatedStrip ? 800 : 0)), to: &data)
        var rawEntries = [
            long(254, 0), short(256, 6048), short(257, 4024), short(258, encoding.bits),
            short(259, invalid == .unsupportedCompression ? 6 : encoding.tiffCompression), short(262, 32803),
            short(277, 1), short(284, 1), entry(33421, type: 3, count: 2, value: Data([2, 0, 2, 0])),
            entry(33422, type: 1, count: 4, value: Data([0, 1, 1, 2])), short(28672, encoding.sonyCompression),
            short(28673, 1), long(28704, 0), long(273, strip), short(278, 4024), long(279, UInt32(encoding.stripBytes)),
        ]
        if invalid == .competingXMP, let packet, let packetOffset {
            rawEntries.append(reference(700, type: 1, count: packet.count, offset: packetOffset))
        }
        let raw = append(directory(rawEntries), to: &data)

        var root = [
            long(254, 1), short(259, 6), reference(271, type: 2, count: 5, offset: make),
            reference(272, type: 2, count: 9, offset: model), reference(305, type: 2, count: 15, offset: firmware),
            long(330, raw), long(513, preview), long(514, 6),
        ]
        if let packet, let packetOffset {
            let xmpOffset = invalid == .overlappingXMP ? strip : packetOffset + (invalid == .unalignedXMP ? 1 : 0)
            let xmp = reference(700, type: packetType, count: packet.count, offset: xmpOffset)
            root.append(xmp)
            if invalid == .duplicateXMP { root.append(xmp) }
        }
        root.append(long(34665, exif))
        root.append(entry(50740, type: 1, count: 4, value: Data(order.bytes(sr2))))
        if invalid == .credentials { root.append(long(52545, 0)) }
        if invalid == .unknownPrivateTag { root.append(long(53600, 0)) }
        let rootDirectory = directory(root, next: invalid == .rootCycle ? 8 : thumbnail)
        data.replaceSubrange(8..<(8 + rootSize), with: rootDirectory)
        if invalid == .relocatedRoot {
            let newOffset = append(rootDirectory, to: &data)
            data.replaceSubrange(4..<8, with: order.bytes(newOffset))
        }
        return data
    }

    private func append(_ bytes: Data, to data: inout Data) -> UInt32 {
        if data.count % 2 != 0 { data.append(0) }
        let offset = UInt32(data.count)
        data.append(bytes)
        return offset
    }

    private func directory(_ entries: [Data], next: UInt32 = 0) -> Data {
        var bytes = Data(order.bytes(UInt16(entries.count)))
        for entry in entries { bytes.append(entry) }
        bytes.append(contentsOf: order.bytes(next))
        return bytes
    }

    private func short(_ tag: UInt16, _ number: UInt16) -> Data {
        entry(tag, type: 3, count: 1, value: Data(order.bytes(number) + [0, 0]))
    }

    private func long(_ tag: UInt16, _ number: UInt32) -> Data {
        reference(tag, type: 4, count: 1, offset: number)
    }

    private func reference(_ tag: UInt16, type: UInt16, count: Int, offset: UInt32) -> Data {
        entry(tag, type: type, count: UInt32(count), value: Data(order.bytes(offset)))
    }

    private func entry(_ tag: UInt16, type: UInt16, count: UInt32, value: Data) -> Data {
        var bytes = Data(order.bytes(tag) + order.bytes(type) + order.bytes(count))
        bytes.append(value)
        return bytes
    }
}
