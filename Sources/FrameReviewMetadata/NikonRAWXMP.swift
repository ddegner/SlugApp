import Foundation

/// Updates the camera's reserved XMP slot without moving any Nikon data.
package struct NikonRAWXMPLayout {
    static let fileLimit = TIFFXMPDirectory.fileLimit
    private let packetRange: Range<Int>

    init(_ data: Data) throws {
        guard data.count <= Self.fileLimit else { throw XMPStoreError.nefTooLarge }
        let directory = try ClassicRAWXMPDirectory.read(data, as: .nikon)
        guard let range = directory.packetRange, FixedSizeXMPPacket.writableEnding(in: data[range]) != nil else {
            throw XMPStoreError.unsupportedNEF
        }
        packetRange = range
    }

    func packet(in data: Data) -> Data {
        data.subdata(in: packetRange)
    }

    func replacingPacket(_ packet: Data, in data: Data) throws -> Data {
        try FixedSizeXMPPacket.replace(packetRange, with: packet, in: data, capacityError: .nefTooLarge)
    }
}
