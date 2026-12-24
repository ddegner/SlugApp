import Foundation

package enum TIFFByteOrder {
    case little, big

    package func uint16(_ data: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        let value = data.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        return self == .little ? UInt16(littleEndian: value) : UInt16(bigEndian: value)
    }

    package func uint32(_ data: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        let value = data.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        return self == .little ? UInt32(littleEndian: value) : UInt32(bigEndian: value)
    }

    package func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: self == .little ? value.littleEndian : value.bigEndian) { Array($0) }
    }
}

package struct TIFFXMPDirectory {
    package static let fileLimit = 128 * 1024 * 1024
    static let rasterLimit = 512 * 1024 * 1024
    package static let packetLimit = 16 * 1024 * 1024
    package static let xmpTag: UInt16 = 700
    package static let contentCredentialsTag: UInt16 = 52545
    package static let directoryPointers: Set<UInt16> = [330, 34665, 34853, 40965]

    package let order: TIFFByteOrder
    package let entries: Range<Int>
    package let packetEntry: Int?
    package let packetRange: Range<Int>?

    package func packet(in data: Data) -> Data? {
        guard let packetRange else { return nil }
        return Self.packetData(in: data, range: packetRange)
    }

    static func packetData(in data: Data, range packetRange: Range<Int>) -> Data {
        var end = packetRange.upperBound
        // A terminal zero can be part of a wide XML code unit.
        let prefix = data[packetRange].prefix(4)
        if !prefix.contains(0), !prefix.starts(with: [0xfe, 0xff]), !prefix.starts(with: [0xff, 0xfe]) {
            while end > packetRange.lowerBound, data[end - 1] == 0 { end -= 1 }
        }
        return data.subdata(in: packetRange.lowerBound..<end)
    }

    package func appendingPacket(
        _ packet: Data, to data: Data, unsupported: XMPStoreError, tooLarge: XMPStoreError, limit: Int = Self.fileLimit
    ) throws -> Data {
        guard packet.count > 4, packet.count <= Self.packetLimit else { throw XMPStoreError.tooLarge }
        let replacesExisting = packetRange != nil
        let count = entries.count / 12 + (replacesExisting ? 0 : 1)
        guard count <= Int(UInt16.max) else { throw unsupported }
        let packetOffset = data.count + data.count % 2
        let directoryOffset = packetOffset + packet.count + packet.count % 2
        let outputSize = directoryOffset + 2 + count * 12 + 4
        guard outputSize <= limit else { throw tooLarge }

        var output = Data()
        output.reserveCapacity(outputSize)
        output.append(data)
        if output.count % 2 != 0 { output.append(0) }
        output.append(packet)
        if output.count % 2 != 0 { output.append(0) }
        output.append(contentsOf: order.bytes(UInt16(count)))

        let location = packetEntry ?? entries.upperBound
        output.append(data[entries.lowerBound..<location])
        output.append(contentsOf: order.bytes(Self.xmpTag))
        output.append(contentsOf: order.bytes(UInt16(1)))
        output.append(contentsOf: order.bytes(UInt32(packet.count)))
        output.append(contentsOf: order.bytes(UInt32(packetOffset)))
        output.append(data[(location + (replacesExisting ? 12 : 0))..<(entries.upperBound + 4)])
        output.replaceSubrange(4..<8, with: order.bytes(UInt32(directoryOffset)))

        try Task.checkCancellation()
        guard output.prefix(4) == data.prefix(4), output[8..<data.count] == data[8..<data.count] else {
            throw XMPStoreError.invalidPacket
        }
        return output
    }

}
