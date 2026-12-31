import Foundation

/// Reads within a single synchronous operation. The caller owns the storage and its lifetime.
package protocol RandomAccessByteSource {
    var length: UInt64 { get }
    func read(_ bounds: Range<UInt64>) throws -> Data
}

struct MetadataBuffer: RandomAccessByteSource {
    let bytes: Data
    var length: UInt64 { UInt64(bytes.count) }

    func read(_ bounds: Range<UInt64>) throws -> Data {
        try Task.checkCancellation()
        guard bounds.upperBound <= length, bounds.count <= TIFFXMPDirectory.packetLimit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let start = bytes.startIndex
        return bytes.subdata(in: start + Int(bounds.lowerBound)..<start + Int(bounds.upperBound))
    }
}
