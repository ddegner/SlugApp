import Foundation

package enum HEIFCaptureMetadata {
    private typealias Box = BMFFCaptureReader.Box
    private typealias BoundedPayload = BMFFCaptureReader.BoundedPayload
    private typealias ParseError = BMFFCaptureReader.ParseError
    private static let maximumTableBytes = 1024 * 1024
    private static let maximumEntries = 4096
    private static let maximumExtents = 64

    package static func exifTIFF(
        in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box], primaryDescriptionsOnly: Bool = true
    ) throws -> Data? {
        guard let data = try metadata(.exif, in: reader, boxes: boxes, primaryDescriptionsOnly: primaryDescriptionsOnly)
        else { return nil }
        var header = Cursor(data)
        // The offset is relative to the payload after the four-byte offset itself.
        let start = Int(try header.read(4)) + 4
        guard start <= data.count, data.count - start >= 8 else { throw ParseError.invalid }
        return data.subdata(in: start..<data.count)
    }

    /// The camera's property table precedes the image data. Keep the two
    /// platform decoders on the same bounded, unambiguous table.
    static func sonyProperties(in reader: BMFFCaptureReader) throws -> MetadataBoxes.Box? {
        let boxes = try reader.boxes(in: 0..<reader.length)
        guard let meta = try unique("meta", in: boxes), meta.payload.count >= 4,
              try prefix(4, of: meta, in: reader) == Data(repeating: 0, count: 4) else { return nil }
        let children = try reader.boxes(in: (meta.payload.lowerBound + 4)..<meta.payload.upperBound)
        guard let iprp = try unique("iprp", in: children),
              let ipco = try unique("ipco", in: reader.boxes(in: iprp.payload)),
              ipco.payload.upperBound <= 64 * 1024 else { return nil }
        return ipco
    }

    /// Skip only the contiguous, in-file tiles of the primary grid. Leave
    /// the original offsets intact so ImageIO still resolves the thumbnail.
    static func sonyGrid(in reader: BMFFCaptureReader) throws -> Range<Int>? {
        let boxes = try reader.boxes(in: 0..<reader.length)
        guard let meta = try unique("meta", in: boxes), meta.payload.count >= 4,
              let data = try unique("mdat", in: boxes) else { return nil }
        let children = try reader.boxes(in: (meta.payload.lowerBound + 4)..<meta.payload.upperBound)
        guard let primary = try unique("pitm", in: children),
              let references = try unique("iref", in: children),
              let locations = try unique("iloc", in: children), locations.payload.count <= 4096,
              try prefix(4, of: references, in: reader) == Data(repeating: 0, count: 4),
              let grid = try unique("dimg", in: reader.boxes(
                  in: (references.payload.lowerBound + 4)..<references.payload.upperBound
              )) else { return nil }
        var item = Cursor(try smallPayload(of: primary, in: reader, maximum: 6))
        var tiles = Cursor(try smallPayload(of: grid, in: reader, maximum: 22))
        guard try item.version() == 0, try item.read(2) == tiles.read(2) else { return nil }
        let count = try tiles.read(2)
        guard count == 4 || count == 9, tiles.remaining == 2 * Int(count) else { return nil }
        var start: UInt64?
        var end: UInt64?
        for _ in 0..<count {
            guard let tile = try location(of: tiles.read(2), locations, in: reader),
                  tile.constructionMethod == 0, tile.dataReference == 0, tile.baseOffset == 0,
                  tile.extents.count == 1, let extent = tile.extents.first,
                  data.payload.contains(extent.offset), extent.length > 0,
                  extent.length <= data.payload.upperBound - extent.offset, end == nil || extent.offset == end
            else { return nil }
            start = start ?? extent.offset
            end = extent.offset + extent.length
        }
        guard let start, let end else { return nil }
        return Int(start)..<Int(end)
    }

    /// These Sony previews describe their active picture in ispe, omitting
    /// the coded right and bottom padding. Present the true encoded dimensions
    /// to libheif in a private prefix. Its strict bitstream check still applies.
    package static func sonyPreviewHeader(in source: any RandomAccessByteSource) throws -> Data? {
        let reader = BMFFCaptureReader(file: source)
        guard let ipco = try sonyProperties(in: reader) else { return nil }
        // Require one unambiguous property. The decoder independently follows
        // only thumbnails attached to the selected primary.
        func ispe(_ width: UInt32, _ height: UInt32) -> Data {
            [0, width.bigEndian, height.bigEndian].withUnsafeBytes { Data($0) }
        }
        let active = ispe(1440, 1080)
        let coded = ispe(1472, 1088)
        var target: Range<UInt64>?
        for box in try reader.boxes(in: ipco.payload) where box.type == BMFFCaptureReader.code("ispe") {
            guard box.payload.count == active.count else { return nil }
            let dimensions = try reader.read(box.payload)
            if dimensions == coded { return nil }
            if dimensions == active {
                guard target == nil else { return nil }
                target = box.payload
            }
        }
        guard let target else { return nil }
        var header = try reader.read(0..<ipco.payload.upperBound)
        header.replaceSubrange(Int(target.lowerBound)..<Int(target.upperBound), with: coded)
        return header
    }

    package static func editorialPacket(
        in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box], stripsPacketTerminator: Bool = true,
        primaryDescriptionsOnly: Bool = true
    ) throws -> Data? {
        guard let packet = try metadata(.xmp, in: reader, boxes: boxes, primaryDescriptionsOnly: primaryDescriptionsOnly)
        else { return nil }
        // Some Apple HEIF files include a C terminator after their UTF-8 XML.
        // An interior NUL can be part of a UTF-16 or UTF-32 document.
        if stripsPacketTerminator, packet.count > 1, packet.last == 0, !packet.dropLast().contains(0) {
            return packet.dropLast()
        }
        return packet
    }

    private enum Kind {
        case exif
        case xmp

        var code: UInt32 {
            BMFFCaptureReader.code(self == .exif ? "Exif" : "mime")
        }

        var maximumBytes: Int {
            self == .exif ? 4 * 1024 * 1024 : TIFFXMPDirectory.packetLimit
        }
    }

    private static func metadata(
        _ kind: Kind, in reader: BMFFCaptureReader, boxes: [Box], primaryDescriptionsOnly: Bool
    ) throws -> Data? {
        guard try hasStillImageBrand(boxes, in: reader) else { throw ParseError.invalid }
        guard let meta = try unique("meta", in: boxes) else { return nil }
        var header = Cursor(try prefix(4, of: meta, in: reader))
        guard try header.version() == 0 else { throw ParseError.invalid }
        let children = try reader.boxes(in: (meta.payload.lowerBound + 4)..<meta.payload.upperBound)
        guard let handler = try unique("hdlr", in: children),
              let primary = try unique("pitm", in: children),
              let information = try unique("iinf", in: children) else { throw ParseError.invalid }
        guard let references = try unique("iref", in: children) else { return nil }

        var handlerHeader = Cursor(try prefix(12, of: handler, in: reader))
        guard try handlerHeader.version() == 0, try handlerHeader.read(4) == 0,
              try handlerHeader.read(4) == BMFFCaptureReader.code("pict") else { throw ParseError.invalid }

        var primaryHeader = Cursor(try smallPayload(of: primary, in: reader, maximum: 8))
        let primaryVersion = try primaryHeader.version()
        guard primaryVersion <= 1 else { throw ParseError.invalid }
        let primaryID = try primaryHeader.read(primaryVersion == 0 ? 2 : 4)
        guard primaryID != 0, primaryHeader.remaining == 0 else { throw ParseError.invalid }

        // The enclosing meta box can also contain image data. Read only the bounded item tables.
        let itemInformation = try reader.boundedPayload(of: information, maximum: maximumTableBytes)
        let descriptions = try matchingHeaders(kind, primaryID: primaryID, in: itemInformation,
                                               primaryDescriptionsOnly: primaryDescriptionsOnly)
        guard !descriptions.isEmpty else { return nil }
        let earlierMatches = primaryDescriptionsOnly ? nil : try descriptions.compactMapValues {
            try readableDescription($0, kind: kind, in: itemInformation)
        }
        let sources = earlierMatches.map { Set($0.keys) } ?? Set(descriptions.keys)
        guard !sources.isEmpty else { return nil }
        let itemReferences = try reader.boundedPayload(of: references, maximum: maximumTableBytes)
        let links = try linksToPrimary(primaryID, candidateSources: sources, in: itemReferences)
        var selected: (id: UInt64, readable: Bool)?
        for (id, count) in links {
            let readable: Bool?
            if let earlierMatches {
                readable = earlierMatches[id]
            } else if let description = descriptions[id] {
                readable = try readableDescription(description, kind: kind, in: itemInformation)
            } else {
                continue
            }
            guard let readable else { continue }
            guard selected == nil, count == 1 else { throw ParseError.invalid }
            selected = (id, readable)
        }
        guard let selected else { return nil }
        guard selected.readable, let locations = try unique("iloc", in: children),
              let item = try location(of: selected.id, locations, in: reader) else { throw ParseError.invalid }

        let allowedRanges: [Range<UInt64>]
        let origin: UInt64
        switch item.constructionMethod {
        case 0:
            guard try item.dataReference == 0 || isLocalReference(item.dataReference, children, in: reader)
            else { throw ParseError.invalid }
            origin = 0
            let mediaData = BMFFCaptureReader.code("mdat")
            allowedRanges = boxes.filter { $0.type == mediaData }.map(\.payload)
        case 1:
            guard item.dataReference == 0, let idat = try unique("idat", in: children) else { throw ParseError.invalid }
            origin = idat.payload.lowerBound
            allowedRanges = [idat.payload]
        default:
            throw ParseError.invalid
        }

        let (base, baseOverflow) = origin.addingReportingOverflow(item.baseOffset)
        guard !baseOverflow else { throw ParseError.invalid }
        var remaining = UInt64(kind.maximumBytes)
        let ranges = try item.extents.map { extent -> Range<UInt64> in
            let (start, startOverflow) = base.addingReportingOverflow(extent.offset)
            let (end, endOverflow) = start.addingReportingOverflow(extent.length)
            guard !startOverflow, !endOverflow, extent.length > 0, extent.length <= remaining,
                  allowedRanges.contains(where: { start >= $0.lowerBound && end <= $0.upperBound }) else {
                throw ParseError.invalid
            }
            remaining -= extent.length
            return start..<end
        }
        var packet = Data()
        packet.reserveCapacity(kind.maximumBytes - Int(remaining))
        for range in ranges {
            packet.append(try reader.read(range))
        }
        return packet
    }

    private static func hasStillImageBrand(_ boxes: [Box], in reader: BMFFCaptureReader) throws -> Bool {
        guard let fileType = try unique("ftyp", in: boxes),
              fileType.payload == boxes.first?.payload,
              fileType.payload.count >= 8, fileType.payload.count.isMultiple(of: 4) else { return false }
        var brands = Cursor(try smallPayload(of: fileType, in: reader, maximum: 1024))
        let stillImageBrands = ["mif1", "heic", "heix", "heim", "heis", "avif"].map(BMFFCaptureReader.code)
        let major = try brands.read(4)
        if stillImageBrands.contains(UInt32(major)) { return true }
        try brands.skip(4) // Minor version, followed by compatible brands.
        while brands.remaining != 0 {
            if stillImageBrands.contains(UInt32(try brands.read(4))) { return true }
        }
        return false
    }

    private struct ItemDescription {
        let box: Box
        let stringsOffset: Int
        let isUnprotected: Bool
    }

    private static func matchingHeaders(
        _ kind: Kind, primaryID: UInt64, in information: BoundedPayload, primaryDescriptionsOnly: Bool
    ) throws -> [UInt64: ItemDescription] {
        let start = information.range.lowerBound
        var header = Cursor(try information.read(start..<min(start + 8, information.range.upperBound)))
        let version = try header.version()
        guard version <= 1 else { throw ParseError.invalid }
        let countWidth = version == 0 ? 2 : 4
        let count = try header.read(countWidth)
        guard count <= maximumEntries else { throw ParseError.invalid }
        let entries = try information.boxes(startingAt: start + UInt64(4 + countWidth))
        guard entries.count == count else { throw ParseError.invalid }

        let itemInfo = BMFFCaptureReader.code("infe")
        var seen = Set<UInt64>()
        var matches: [UInt64: ItemDescription] = [:]
        for entry in entries {
            guard entry.type == itemInfo else { throw ParseError.invalid }
            let start = entry.payload.lowerBound
            var item = Cursor(try information.read(start..<min(start + 14, entry.payload.upperBound)))
            let itemVersion = try item.version(allowedFlags: 1)
            guard itemVersion == 2 || itemVersion == 3 else { throw ParseError.invalid }
            let idWidth = itemVersion == 2 ? 2 : 4
            let fixedLength = 4 + idWidth + 2 + 4
            let id = try item.read(idWidth)
            let protection = try item.read(2)
            let type = try item.read(4)
            guard id != 0, seen.insert(id).inserted, primaryDescriptionsOnly || entry.payload.count > fixedLength
            else { throw ParseError.invalid }
            guard id != primaryID, type == kind.code else { continue }
            matches[id] = ItemDescription(box: entry, stringsOffset: fixedLength, isUnprotected: protection == 0)
        }
        guard seen.contains(primaryID) else { throw ParseError.invalid }
        return matches
    }

    private static func readableDescription(
        _ description: ItemDescription, kind: Kind, in information: BoundedPayload
    ) throws -> Bool? {
        let range = description.box.payload
        guard range.count <= 4096 else { throw ParseError.invalid }
        var strings = Cursor(try information.read(range))
        try strings.skip(description.stringsOffset)
        _ = try strings.string() // Item name.
        var plain = true
        if kind == .xmp {
            guard try strings.string().elementsEqual("application/rdf+xml".utf8) else { return nil }
            if strings.remaining > 0 { plain = try strings.string().isEmpty }
        }
        guard strings.remaining == 0 else { throw ParseError.invalid }
        return description.isUnprotected && plain
    }

    private static func linksToPrimary(
        _ primaryID: UInt64, candidateSources: Set<UInt64>, in itemReferences: BoundedPayload
    ) throws -> [UInt64: Int] {
        let start = itemReferences.range.lowerBound
        var header = Cursor(try itemReferences.read(start..<(start + 4)))
        let version = try header.version()
        guard version <= 1 else { throw ParseError.invalid }
        let idWidth = version == 0 ? 2 : 4
        let references = try itemReferences.boxes(startingAt: start + 4)
        let describes = BMFFCaptureReader.code("cdsc")
        var links: [UInt64: Int] = [:]
        for reference in references where reference.type == describes {
            var targets = Cursor(try itemReferences.read(reference.payload))
            let sourceID = try targets.read(idWidth)
            let targetCount = Int(try targets.read(2))
            guard candidateSources.contains(sourceID) else { continue }
            let length = idWidth + 2 + targetCount * idWidth
            guard (1...maximumEntries).contains(targetCount), reference.payload.count == length else {
                throw ParseError.invalid
            }
            for _ in 0..<targetCount where try targets.read(idWidth) == primaryID {
                links[sourceID, default: 0] += 1
            }
        }
        return links
    }

    private struct ItemLocation {
        let constructionMethod: UInt64
        let dataReference: UInt64
        let baseOffset: UInt64
        let extents: [(offset: UInt64, length: UInt64)]
    }

    private static func location(of itemID: UInt64, _ locations: Box, in reader: BMFFCaptureReader) throws -> ItemLocation? {
        var items = Cursor(try smallPayload(of: locations, in: reader, maximum: maximumTableBytes))
        let version = try items.version()
        let sizes = try items.read(2)
        let offsetWidth = Int(sizes >> 12)
        let lengthWidth = Int((sizes >> 8) & 15)
        let baseWidth = Int((sizes >> 4) & 15)
        let indexWidth = Int(sizes & 15)
        guard version <= 2, version != 0 || indexWidth == 0,
              [offsetWidth, lengthWidth, baseWidth, indexWidth].allSatisfy({ [0, 4, 8].contains($0) }) else {
            throw ParseError.invalid
        }
        let idWidth = version < 2 ? 2 : 4
        let count = try items.read(idWidth)
        guard count <= maximumEntries else { throw ParseError.invalid }
        var match: ItemLocation?
        for _ in 0..<count {
            let id = try items.read(idWidth)
            let method = version == 0 ? 0 : try items.read(2)
            let dataReference = try items.read(2)
            let base = try items.read(baseWidth)
            let extentCount = Int(try items.read(2))
            guard id == itemID else {
                try items.skip(extentCount * (offsetWidth + lengthWidth + indexWidth))
                continue
            }
            guard match == nil, (1...maximumExtents).contains(extentCount) else { throw ParseError.invalid }
            var extents: [(offset: UInt64, length: UInt64)] = []
            for _ in 0..<extentCount {
                try items.skip(indexWidth)
                let offset = try items.read(offsetWidth)
                let length = try items.read(lengthWidth)
                extents.append((offset, length))
            }
            match = ItemLocation(constructionMethod: method, dataReference: dataReference, baseOffset: base, extents: extents)
        }
        guard items.remaining == 0 else { throw ParseError.invalid }
        return match
    }

    private static func isLocalReference(_ index: UInt64, _ children: [Box], in reader: BMFFCaptureReader) throws -> Bool {
        guard let dinf = try unique("dinf", in: children),
              let dref = try unique("dref", in: reader.boxes(in: dinf.payload)) else { return false }
        var header = Cursor(try prefix(8, of: dref, in: reader))
        guard try header.version() == 0 else { throw ParseError.invalid }
        let count = try header.read(4)
        guard index > 0, index <= count, count <= maximumEntries else { return false }
        let entries = try reader.boxes(in: (dref.payload.lowerBound + 8)..<dref.payload.upperBound)
        guard entries.count == count else { throw ParseError.invalid }
        let target = entries[Int(index) - 1]
        // DataEntryUrlBox with its self-contained flag and no external location string.
        guard target.type == BMFFCaptureReader.code("url "), target.payload.count == 4 else { return false }
        var url = Cursor(try reader.read(target.payload))
        return try url.read(4) == 1
    }

    private static func unique(_ code: String, in boxes: [Box]) throws -> Box? {
        let type = BMFFCaptureReader.code(code)
        var match: Box?
        for box in boxes where box.type == type {
            guard match == nil else { throw ParseError.invalid }
            match = box
        }
        return match
    }

    private static func prefix(_ count: Int, of box: Box, in reader: BMFFCaptureReader) throws -> Data {
        guard box.payload.count >= count else { throw ParseError.invalid }
        return try reader.read(box.payload.lowerBound..<(box.payload.lowerBound + UInt64(count)))
    }

    private static func smallPayload(of box: Box, in reader: BMFFCaptureReader, maximum: Int) throws -> Data {
        guard box.payload.count <= maximum else { throw ParseError.invalid }
        return try reader.read(box.payload)
    }

    private struct Cursor {
        private let bytes: Data
        private var offset = 0
        var remaining: Int { bytes.count - offset }

        init(_ bytes: Data) {
            self.bytes = bytes
        }

        mutating func skip(_ count: Int) throws {
            guard count <= remaining else { throw ParseError.invalid }
            offset += count
        }

        mutating func read(_ count: Int) throws -> UInt64 {
            let start = bytes.startIndex + offset
            try skip(count)
            return bytes[start..<(bytes.startIndex + offset)].reduce(0) { ($0 << 8) | UInt64($1) }
        }

        mutating func version(allowedFlags: UInt64 = 0) throws -> UInt64 {
            let word = try read(4)
            guard word & 0xff_ffff & ~allowedFlags == 0 else { throw ParseError.invalid }
            return word >> 24
        }

        mutating func string() throws -> Data {
            let start = bytes.startIndex + offset
            guard let end = bytes[start...].firstIndex(of: 0) else { throw ParseError.invalid }
            let value = bytes[start..<end]
            offset = end - bytes.startIndex + 1
            return value
        }
    }
}
