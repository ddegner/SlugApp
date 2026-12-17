import Foundation

enum FixedSizeXMPPacket {
    private static let writableEndings = [Data("<?xpacket end='w'?>".utf8), Data("<?xpacket end=\"w\"?>".utf8)]

    static func writableEnding(in packet: Data) -> Data.Index? {
        guard packet.starts(with: "<?xpacket begin=".utf8), !packet.contains(0),
              String(data: packet, encoding: .utf8) != nil,
              let ending = writableEndings.first(where: { packet.suffix($0.count).elementsEqual($0) })
        else { return nil }
        return packet.endIndex - ending.count
    }

    static func replace(
        _ range: Range<Int>, with packet: Data, in data: Data, capacityError: XMPStoreError
    ) throws -> Data {
        guard packet.count <= range.count else { throw capacityError }
        guard range.lowerBound >= data.startIndex, range.upperBound <= data.endIndex,
              let ending = writableEnding(in: packet) else { throw XMPStoreError.invalidPacket }
        try Task.checkCancellation()

        var padded = packet
        // Put padding inside the packet, before its trailing processing instruction.
        padded.insert(contentsOf: repeatElement(UInt8(0x20), count: range.count - packet.count), at: ending)
        var output = data
        output.replaceSubrange(range, with: padded)
        return output
    }
}
