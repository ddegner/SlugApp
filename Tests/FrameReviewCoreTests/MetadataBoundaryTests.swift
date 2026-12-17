import Foundation
import Testing
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct MetadataBoundaryTests {
    @Test func borrowedAndBufferedReadsAgree() throws {
        var arw = SonyARWFixture().file(packet: SonyARWFixture.reservedPacket)
        arw.append(0x77)
        let bytes = MetadataBuffer(bytes: arw)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".arw")
        defer { try? FileManager.default.removeItem(at: url) }
        try arw.write(to: url)
        let edit = try SonyARWXMPLayout(bytes).edit(replacingPacket: SonyARWFixture.packet, originalByteCount: arw.count)
        let borrowed = try CaptureMetadataFile.withFile(url) { file in
            #expect(throws: CocoaError.self) { try file.read(file.length..<file.length + 1) }
            return try SonyARWXMPLayout(file).edit(replacingPacket: SonyARWFixture.packet, originalByteCount: arw.count)
        }
        let fromFile = try #require(borrowed)
        #expect(edit.reference == fromFile.reference)
        #expect(edit.referenceOffset == fromFile.referenceOffset)
        #expect(edit.appendedBytes == fromFile.appendedBytes)
        let updated = try SonyARWXMPLayout(arw).replacingPacket(SonyARWFixture.packet, in: arw)
        try edit.verify(in: MetadataBuffer(bytes: updated))
        #expect(throws: XMPStoreError.self) { try edit.verify(in: MetadataBuffer(bytes: updated.dropLast())) }
        #expect(throws: CocoaError.self) { try bytes.read(bytes.length..<bytes.length + 1) }
        let sliced = MetadataBuffer(bytes: arw.dropFirst(2))
        #expect(try sliced.read(0..<4) == arw[2..<6])
    }
}
