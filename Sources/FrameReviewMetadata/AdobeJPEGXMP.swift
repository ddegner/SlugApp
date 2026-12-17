import CAdobeXMP
import Foundation

package enum AdobeJPEGXMP {
    package static func merge(standard: Data, extended: Data) throws -> Data {
        var output = FRAdobeXMPBuffer()
        defer { fr_adobe_xmp_release(&output) }
        let status = standard.withUnsafeBytes { (main: UnsafeRawBufferPointer) in
            extended.withUnsafeBytes { (extensionBytes: UnsafeRawBufferPointer) in
                fr_adobe_xmp_merge(
                    main.baseAddress?.assumingMemoryBound(to: UInt8.self), main.count,
                    extensionBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), extensionBytes.count,
                    &output
                )
            }
        }
        guard status == 0, let merged = data(output) else { throw XMPStoreError.invalidExtendedJPEGXMP }
        return merged
    }

    package static func package(_ packet: Data) throws -> (standard: Data, extended: Data?, digest: String?) {
        var standard = FRAdobeXMPBuffer()
        var extended = FRAdobeXMPBuffer()
        var digest = FRAdobeXMPBuffer()
        defer {
            fr_adobe_xmp_release(&standard)
            fr_adobe_xmp_release(&extended)
            fr_adobe_xmp_release(&digest)
        }
        let status = packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            fr_adobe_xmp_package(
                bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count,
                &standard, &extended, &digest
            )
        }
        guard status == 0, let standardPacket = data(standard) else { throw XMPStoreError.invalidExtendedJPEGXMP }
        return (standardPacket, data(extended), data(digest).flatMap { String(data: $0, encoding: .ascii) })
    }

    package static func compact(_ packet: Data) throws -> Data {
        var output = FRAdobeXMPBuffer()
        defer { fr_adobe_xmp_release(&output) }
        let status = packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            fr_adobe_xmp_compact(bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, &output)
        }
        guard status == 0, let compact = data(output) else { throw XMPStoreError.invalidExtendedJPEGXMP }
        return compact
    }

    private static func data(_ buffer: FRAdobeXMPBuffer) -> Data? {
        buffer.bytes.map { Data(bytes: $0, count: buffer.length) }
    }
}
