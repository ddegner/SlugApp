import CryptoKit
import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

@Suite(.serialized)
struct SonyAlpha1LayoutTests {
    private static var fixtureDirectory: URL? {
        ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_A1_DIR"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    enum Sample: String, CaseIterable, Sendable {
        case compressed = "4465"
        case lossless = "4466"
        case uncompressed = "4467"

        var publisherSHA256: String {
            switch self {
            case .compressed: "ddb72880da333b46a4c13286f78473dacc11377ea874bc3656e64e30a8122a88"
            case .lossless: "4012536ee0f938d8c5c5e932bb7953a03134abbd9f3f4c664cb2526c1903d492"
            case .uncompressed: "ebc775fd757a853d018c18664fda4258be87a9597af3f7a260182ddbcbec985e"
            }
        }
    }

    enum Damage: CaseIterable, Sendable {
        case cyclicPreviewDirectory, invalidPreviewJPEG, overlappingGPSValue
        case outOfBoundsTile, overlappingTiles, invalidLosslessFrame, missingLosslessEnd
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: Sample.allCases)
    func rewritesOnlyThePacketReferenceInFullFrameAlpha1Layouts(_ sample: Sample) throws {
        let original = try original(sample)
        let layout = try SonyARWXMPLayout(original)
        try #require(layout.packet(in: original) != nil)
        let packet = SonyARWFixture.packet
        let edited = try layout.replacingPacket(packet, in: original)
        #expect(try SonyARWXMPLayout(edited).packet(in: edited) == packet)

        let row = try row(700, in: 8, bytes: original)
        let reference = (row + 4)..<(row + 12)
        let offset = word(at: row + 8, in: edited)
        #expect(word(at: row + 4, in: edited) == packet.count)
        #expect(offset == original.count + original.count % 2)
        #expect(edited.count == offset + packet.count)
        #expect(edited.prefix(reference.lowerBound) == original.prefix(reference.lowerBound))
        #expect(edited[reference.upperBound..<original.count] == original[reference.upperBound...])
    }

    @Test(.enabled(if: fixtureDirectory != nil), arguments: Damage.allCases)
    func rejectsDamagedAlpha1DirectoryAndPayloadRanges(_ damage: Damage) throws {
        var bytes = try original(.lossless)
        _ = try SonyARWXMPLayout(bytes)
        let thumbnail = word(at: nextField(for: 8, in: bytes), in: bytes)
        let fullPreview = word(at: nextField(for: thumbnail, in: bytes), in: bytes)
        let raw = try word(at: row(330, in: 8, bytes: bytes) + 8, in: bytes)
        let tileOffsets = try word(at: row(324, in: raw, bytes: bytes) + 8, in: bytes)
        let tileLengths = try word(at: row(325, in: raw, bytes: bytes) + 8, in: bytes)
        let firstTile = word(at: tileOffsets, in: bytes)
        let firstTileLength = word(at: tileLengths, in: bytes)

        switch damage {
        case .cyclicPreviewDirectory:
            let next = nextField(for: fullPreview, in: bytes)
            write(fullPreview, at: next, in: &bytes)
        case .invalidPreviewJPEG:
            let start = try word(at: row(513, in: fullPreview, bytes: bytes) + 8, in: bytes)
            let length = try word(at: row(514, in: fullPreview, bytes: bytes) + 8, in: bytes)
            bytes[start + length - 1] = 0
        case .overlappingGPSValue:
            let gps = try word(at: row(34853, in: 8, bytes: bytes) + 8, in: bytes)
            let datum = try word(at: row(18, in: gps, bytes: bytes) + 8, in: bytes)
            let copyright = try row(33432, in: 8, bytes: bytes)
            write(7, at: copyright + 4, in: &bytes)
            write(datum, at: copyright + 8, in: &bytes)
        case .outOfBoundsTile:
            let end = bytes.count
            write(end, at: tileOffsets, in: &bytes)
        case .overlappingTiles:
            write(firstTile, at: tileOffsets + 4, in: &bytes)
            write(firstTileLength, at: tileLengths + 4, in: &bytes)
        case .invalidLosslessFrame:
            bytes[firstTile + 6] = 12
        case .missingLosslessEnd:
            let end = firstTile + firstTileLength
            let marker = try #require(bytes[(end - 17)..<end].lastIndex(where: { $0 != 0xff }))
            try #require(bytes[marker] == 0xd9)
            bytes[marker] = 0
        }

        #expect(throws: XMPStoreError.unsupportedARW) { try SonyARWXMPLayout(bytes) }
    }

    private func original(_ sample: Sample) throws -> Data {
        let directory = try #require(Self.fixtureDirectory)
        let url = directory.appending(path: "\(sample.rawValue).ARW")
        let data = try Data(contentsOf: url)
        let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try #require(checksum == sample.publisherSHA256)
        return data
    }

    private func row(_ tag: UInt16, in directory: Int, bytes: Data) throws -> Int {
        let end = nextField(for: directory, in: bytes)
        return try #require(bytes.withUnsafeBytes { rawBytes in
            stride(from: directory + 2, to: end, by: 12).first {
                TIFFByteOrder.little.uint16(rawBytes, at: $0) == tag
            }
        })
    }

    private func nextField(for directory: Int, in bytes: Data) -> Int {
        let count = bytes.withUnsafeBytes { Int(TIFFByteOrder.little.uint16($0, at: directory)) }
        return directory + 2 + count * 12
    }

    private func word(at position: Int, in bytes: Data) -> Int {
        bytes.withUnsafeBytes { Int(TIFFByteOrder.little.uint32($0, at: position)) }
    }

    private func write(_ value: Int, at position: Int, in bytes: inout Data) {
        bytes.replaceSubrange(position..<(position + 4), with: TIFFByteOrder.little.bytes(UInt32(value)))
    }
}
