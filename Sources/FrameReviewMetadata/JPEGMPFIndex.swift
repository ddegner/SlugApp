import Foundation

/// The MP Index describes the primary JPEG and its appended JPEG previews.
struct JPEGMPFIndex {
    struct Preview {
        let type: UInt32
        let range: Range<Int>
        let offsetField: Range<Int>
    }

    let base: Int
    let primaryEnd: Int
    let declaredPrimarySize: Int
    let primarySizeField: Range<Int>
    let previews: [Preview]
    let order: TIFFByteOrder
    let hasUnindexedTrailerBytes: Bool
    let hasOpaquePayload: Bool

    init(_ bytes: UnsafeRawBufferPointer, payload: Range<Int>, primaryEnd: Int?, hasHDRGainMap: Bool,
         fileLength: Int? = nil) throws {
        // A read-only preview lookup has just the index. Metadata writes still
        // verify against the independently scanned end of the primary image.
        let fileLength = fileLength ?? bytes.count
        let base = payload.lowerBound + 4 // Offsets are relative to the TIFF byte order marker after MPF\0.
        let limit = payload.upperBound
        let unsupported = XMPStoreError.multiPictureJPEG
        guard limit <= bytes.count, limit - base >= 8 else { throw unsupported }
        let order: TIFFByteOrder
        switch (bytes[base], bytes[base + 1]) {
        case (0x49, 0x49): order = .little
        case (0x4d, 0x4d): order = .big
        default: throw unsupported
        }
        guard order.uint16(bytes, at: base + 2) == 42 else { throw unsupported }
        let directory = base + Int(order.uint32(bytes, at: base + 4))
        guard directory >= base + 8, directory <= limit - 6 else { throw unsupported }
        let tagCount = Int(order.uint16(bytes, at: directory))
        let directoryEnd = directory + 2 + tagCount * 12 + 4
        // Baseline MP thumbnails omit the MP Attribute IFD (CIPA DC-007 §6.1.1.1).
        guard directoryEnd <= limit, order.uint32(bytes, at: directoryEnd - 4) == 0 else { throw unsupported }

        var previousTag: UInt16 = 0
        var hasVersion = false
        var imageCount = 0
        var entryTable: Range<Int>?
        var uniqueIDs: Range<Int>?
        for row in stride(from: directory + 2, to: directoryEnd - 4, by: 12) {
            let tag = order.uint16(bytes, at: row)
            let type = order.uint16(bytes, at: row + 2)
            let count = Int(order.uint32(bytes, at: row + 4))
            let value = Int(order.uint32(bytes, at: row + 8))
            guard tag > previousTag else { throw unsupported }
            previousTag = tag
            switch tag {
            case 0xb000:
                guard type == 7, count == 4, bytes[(row + 8)..<(row + 12)].elementsEqual("0100".utf8)
                else { throw unsupported }
                hasVersion = true
            case 0xb001:
                guard type == 4, count == 1, value >= 1 else { throw unsupported }
                imageCount = value
            case 0xb002:
                let start = base + value
                guard type == 7, start >= directoryEnd, start <= limit, count <= limit - start
                else { throw unsupported }
                entryTable = start..<(start + count)
            case 0xb003:
                let start = base + value
                guard type == 7, start >= directoryEnd, start <= limit, count <= limit - start
                else { throw unsupported }
                uniqueIDs = start..<(start + count)
            case 0xb004:
                guard type == 4, count == 1 else { throw unsupported }
            default: throw unsupported
            }
        }
        guard hasVersion, let table = entryTable, imageCount > 0, table.count == imageCount * 16 else { throw unsupported }
        if let uniqueIDs, uniqueIDs.count != imageCount * 33 || uniqueIDs.overlaps(table) { throw unsupported }
        var knownRanges = [base..<(base + 8), directory..<directoryEnd, table]
        if let uniqueIDs { knownRanges.append(uniqueIDs) }
        let hasOpaquePayload = Self.hasNonzeroUnclaimedBytes(bytes, in: base..<limit, excluding: knownRanges)

        let primaryEntry = table.lowerBound
        let primaryAttributes = order.uint32(bytes, at: primaryEntry)
        let primarySize = Int(order.uint32(bytes, at: primaryEntry + 4))
        let primaryEnd = primaryEnd ?? primarySize
        guard primaryEnd <= fileLength, primaryAttributes & 0x07ff_ffff == 0x0003_0000,
              order.uint32(bytes, at: primaryEntry + 8) == 0,
              primarySize >= limit, primarySize <= primaryEnd else { throw unsupported }
        if imageCount == 1 {
            guard primarySize == primaryEnd, primaryEnd == fileLength else { throw unsupported }
        }
        if hasHDRGainMap {
            guard imageCount == 2, !hasOpaquePayload, primaryAttributes & 0xd800_0000 == 0,
                  order.uint32(bytes, at: primaryEntry + 12) == 0 else { throw unsupported }
        }

        var previews: [Preview] = []
        for entry in stride(from: primaryEntry + 16, to: table.upperBound, by: 16) {
            try Task.checkCancellation()
            let attributes = order.uint32(bytes, at: entry)
            let length = Int(order.uint32(bytes, at: entry + 4))
            let offset = Int(order.uint32(bytes, at: entry + 8))
            let start = base + offset
            let type = attributes & 0x07ff_ffff
            let permittedType = hasHDRGainMap ? type == 0 || type == 0x0005_0000 : (0x0001_0001...0x0001_0004).contains(type)
            guard permittedType,
                  !hasHDRGainMap || (attributes == type && order.uint32(bytes, at: entry + 12) == 0),
                  start >= primaryEnd, start <= fileLength, length >= 4, length <= fileLength - start
            else { throw unsupported }
            let end = start + length
            previews.append(Preview(type: type, range: start..<end, offsetField: (entry + 8)..<(entry + 12)))
        }
        var cursor = primaryEnd
        var unindexed = false
        for preview in previews.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard preview.range.lowerBound >= cursor else { throw unsupported }
            unindexed = unindexed || preview.range.lowerBound != cursor
            cursor = preview.range.upperBound
        }
        if hasHDRGainMap {
            guard !unindexed, cursor == fileLength else { throw unsupported }
        }

        self.base = base
        self.primaryEnd = primaryEnd
        declaredPrimarySize = primarySize
        primarySizeField = (primaryEntry + 4)..<(primaryEntry + 8)
        self.previews = previews
        self.order = order
        hasUnindexedTrailerBytes = unindexed || cursor != fileLength
        self.hasOpaquePayload = hasOpaquePayload
    }

    private static func hasNonzeroUnclaimedBytes(_ bytes: UnsafeRawBufferPointer, in payload: Range<Int>,
                                                excluding knownRanges: [Range<Int>]) -> Bool {
        var start = payload.lowerBound
        for range in knownRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if bytes[start..<range.lowerBound].contains(where: { $0 != 0 }) { return true }
            start = range.upperBound
        }
        return bytes[start..<payload.upperBound].contains(where: { $0 != 0 })
    }
}
