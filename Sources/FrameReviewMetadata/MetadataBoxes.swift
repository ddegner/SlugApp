import Foundation

package enum MetadataBoxes {
    package enum ParseError: Error { case invalid }

    package struct Box {
        package let type: UInt32
        package let range: Range<UInt64>
        package let payload: Range<UInt64>
        package let userType: Data?
    }

    private static let uuid = code("uuid")
    package static let canonMetadataID = Data([0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                      0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48])
    package static let adobeXMPID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                                 0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])

    package static func code(_ literal: String) -> UInt32 {
        precondition(literal.utf8.count == 4)
        return literal.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    package static func readBoxes(in bounds: Range<UInt64>, reading read: (Range<UInt64>) throws -> Data) throws -> [Box] {
        var boxes: [Box] = []
        var start = bounds.lowerBound
        while start < bounds.upperBound {
            let available = bounds.upperBound - start
            guard available >= 8, boxes.count < 4096 else { throw ParseError.invalid }
            let header = try read(start..<(start + 8))
            let size32 = Self.uint32(header, at: 0)
            let type = Self.uint32(header, at: 4)
            var headerSize: UInt64 = 8
            let size: UInt64
            switch size32 {
            case 0:
                size = available
            case 1:
                guard available >= 16 else { throw ParseError.invalid }
                let extra = try read((start + 8)..<(start + 16))
                size = extra.reduce(0) { ($0 << 8) | UInt64($1) }
                headerSize = 16
            default:
                size = UInt64(size32)
            }
            let hasUserType = type == Self.uuid
            if hasUserType { headerSize += 16 }
            guard headerSize <= size, size <= available else { throw ParseError.invalid }
            let payloadStart = start + headerSize
            let end = start + size
            let userType = hasUserType ? try read((payloadStart - 16)..<payloadStart) : nil
            boxes.append(Box(type: type, range: start..<end, payload: payloadStart..<end, userType: userType))
            start = end
        }
        return boxes
    }

    package static func uint32(_ data: Data, at index: Int) -> UInt32 {
        let start = data.startIndex + index
        return data[start..<(start + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
