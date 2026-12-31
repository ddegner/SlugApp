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

/// The first contact sheet needs only metadata ranges, even for a 60 MB camera original.
package struct HeaderInput: RandomAccessByteSource {
    package let file: FileHandle
    package let length: UInt64

    package init(file: FileHandle, length: UInt64) {
        self.file = file
        self.length = length
    }

    package func read(_ bounds: Range<UInt64>) throws -> Data {
        guard bounds.upperBound <= length, bounds.count <= 16 << 20 else { throw XMPStoreError.tooLarge }
        try file.seek(toOffset: bounds.lowerBound)
        let data = try file.read(upToCount: bounds.count) ?? Data()
        guard data.count == bounds.count else { throw XMPStoreError.sourceChanged }
        return data
    }
}
