import Darwin
import Foundation

struct CaptureMetadataFile {
    let length: UInt64
    private let descriptor: Int32

    // The caller keeps the open file descriptor alive while reading.
    init(length: UInt64, borrowing descriptor: Int32) {
        self.length = length
        self.descriptor = descriptor
    }

    static func readFile<Value>(_ image: URL, extracting: (Self) throws -> Value?) -> Value? {
        try? withFile(image, extracting: extracting)
    }

    static func withFile<Value>(_ image: URL, extracting: (Self) throws -> Value?) throws -> Value? {
        guard image.isFileURL else { return nil }
        let descriptor = image.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { return nil }
        guard let value = try extracting(Self(length: UInt64(before.st_size), borrowing: descriptor)) else { return nil }
        var after = stat()
        guard fstat(descriptor, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return nil }
        return value
    }

    func read(_ bounds: Range<UInt64>) throws -> Data {
        try Task.checkCancellation()
        guard bounds.upperBound <= length, bounds.count <= TIFFXMPDirectory.packetLimit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if bounds.isEmpty { return Data() }
        var data = Data(count: bounds.count)
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { throw CocoaError(.fileReadCorruptFile) }
            var total = 0
            while total < bytes.count {
                try Task.checkCancellation()
                let count = Darwin.pread(descriptor, base.advanced(by: total), bytes.count - total,
                                         off_t(bounds.lowerBound) + off_t(total))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                total += count
            }
        }
        return data
    }
}

struct BMFFCaptureReader {
    enum ParseError: Error { case invalid }

    struct Box {
        let type: UInt32
        let range: Range<UInt64>
        let payload: Range<UInt64>
        let userType: Data?
    }

    private let file: CaptureMetadataFile
    private static let uuid = code("uuid")
    var length: UInt64 { file.length }

    static func readFile<Value>(_ image: URL, extracting: (Self) throws -> Value?) -> Value? {
        try? withFile(image, extracting: extracting)
    }

    static func withFile<Value>(_ image: URL, extracting: (Self) throws -> Value?) throws -> Value? {
        try CaptureMetadataFile.withFile(image) { try extracting(Self(file: $0)) }
    }

    func read(_ bounds: Range<UInt64>) throws -> Data {
        try file.read(bounds)
    }

    static func code(_ literal: String) -> UInt32 {
        precondition(literal.utf8.count == 4)
        return literal.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    struct BoundedPayload {
        let range: Range<UInt64>
        private let data: Data

        fileprivate init(range: Range<UInt64>, data: Data) {
            self.range = range
            self.data = data
        }

        func read(_ bounds: Range<UInt64>) throws -> Data {
            try Task.checkCancellation()
            guard bounds.lowerBound >= range.lowerBound, bounds.upperBound <= range.upperBound else {
                throw ParseError.invalid
            }
            let start = data.startIndex + Int(bounds.lowerBound - range.lowerBound)
            return data[start..<(start + bounds.count)]
        }

        func boxes(startingAt offset: UInt64) throws -> [Box] {
            guard offset >= range.lowerBound, offset <= range.upperBound else { throw ParseError.invalid }
            return try BMFFCaptureReader.readBoxes(in: offset..<range.upperBound, reading: read)
        }
    }

    func boundedPayload(of box: Box, maximum: Int) throws -> BoundedPayload {
        guard box.payload.count <= maximum else { throw ParseError.invalid }
        return BoundedPayload(range: box.payload, data: try read(box.payload))
    }

    func boxes(in bounds: Range<UInt64>) throws -> [Box] {
        guard bounds.upperBound <= length else { throw ParseError.invalid }
        return try Self.readBoxes(in: bounds, reading: read)
    }

    static func readBoxes(in bounds: Range<UInt64>, reading read: (Range<UInt64>) throws -> Data) throws -> [Box] {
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

    static func uint32(_ data: Data, at index: Int) -> UInt32 {
        let start = data.startIndex + index
        return data[start..<(start + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }
}

enum BMFFCaptureMetadata {
    case heif, avif, canonRAW

    init?(image: URL, version: ImageMetadataReaderVersion = .current) {
        switch image.pathExtension.lowercased() {
        case "heic", "heif", "hif": self = .heif
        case "avif" where version.usesPhysicalAVIF: self = .avif
        case "cr3": self = .canonRAW
        default: return nil
        }
    }

    func readClock(from image: URL, version: ImageMetadataReaderVersion) -> TIFFCaptureMetadata? {
        BMFFCaptureReader.readFile(image) { reader in
            let boxes = try reader.boxes(in: 0..<reader.length)
            switch self {
            case .heif, .avif:
                return try HEIFCaptureMetadata.exifTIFF(
                    in: reader, boxes: boxes, primaryDescriptionsOnly: version.validatesPrimaryHEIFDescriptionsOnly
                )
                    .flatMap { TIFFCaptureMetadata.readTIFF($0) }
            case .canonRAW:
                guard try Self.isCanonRAW(reader, boxes: boxes),
                      let exif = try Self.canonTIFF("CMT2", in: reader, boxes: boxes) else { return nil }
                return TIFFCaptureMetadata.readTIFF(exif, standaloneExifDirectory: true)
            }
        }
    }

    func editorialPacket(from image: URL, version: ImageMetadataReaderVersion = .current) -> Data? {
        BMFFCaptureReader.readFile(image) { reader in
            try editorialPacket(in: reader, boxes: reader.boxes(in: 0..<reader.length), version: version)
        }
    }

    struct StoredEditorial {
        var packet: Data?
        var attribution = TIFFCaptureMetadata.Attribution()
    }

    func storedEditorial(
        from image: URL, version: ImageMetadataReaderVersion = .current, includesAttribution: Bool, requiresReadablePacket: Bool = false
    ) throws -> StoredEditorial? {
        try BMFFCaptureReader.withFile(image) { reader in
            // A positional edit must distinguish an unreadable metadata graph from an absent packet.
            let boxes = try requiresReadablePacket
                ? reader.boxes(in: 0..<reader.length) : (try? reader.boxes(in: 0..<reader.length))
            guard let boxes else { return StoredEditorial() }
            let packet = try requiresReadablePacket
                ? editorialPacket(in: reader, boxes: boxes, version: version)
                : (try? editorialPacket(in: reader, boxes: boxes, version: version))
            var result = StoredEditorial(packet: packet)
            if includesAttribution, let tiff = try? attributionTIFF(in: reader, boxes: boxes) {
                result.attribution = TIFFCaptureMetadata.attribution(inTIFF: tiff)
            }
            return result
        }
    }

    private func editorialPacket(
        in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box], version: ImageMetadataReaderVersion
    ) throws -> Data? {
        switch self {
        case .heif, .avif:
            return try HEIFCaptureMetadata.editorialPacket(
                in: reader, boxes: boxes, stripsPacketTerminator: version.stripsHEIFPacketTerminator,
                primaryDescriptionsOnly: version.validatesPrimaryHEIFDescriptionsOnly
            )
        case .canonRAW:
            guard try Self.isCanonRAW(reader, boxes: boxes) else { throw BMFFCaptureReader.ParseError.invalid }
            let packets = boxes.filter { $0.userType == Self.adobeXMPID }
            guard let packet = packets.first else { return nil }
            guard packets.count == 1, !packet.payload.isEmpty else { throw BMFFCaptureReader.ParseError.invalid }
            return try reader.read(packet.payload)
        }
    }

    private func attributionTIFF(in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]) throws -> Data? {
        switch self {
        case .heif, .avif:
            return try HEIFCaptureMetadata.exifTIFF(in: reader, boxes: boxes, primaryDescriptionsOnly: true)
        case .canonRAW:
            guard try Self.isCanonRAW(reader, boxes: boxes) else { return nil }
            return try Self.canonTIFF("CMT1", in: reader, boxes: boxes)
        }
    }

    private static func canonTIFF(
        _ type: String, in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]
    ) throws -> Data? {
        guard let movie = onlyBox("moov", in: boxes) else { return nil }
        let metadata = try reader.boxes(in: movie.payload).filter { $0.userType == canonMetadataID }
        guard metadata.count == 1, let tiff = try onlyBox(type, in: reader.boxes(in: metadata[0].payload)),
              tiff.payload.count <= 512 * 1024 else { return nil }
        return try reader.read(tiff.payload)
    }

    static let canonMetadataID = Data([0x85, 0xc0, 0xb6, 0x87, 0x82, 0x0f, 0x11, 0xe0,
                                      0x81, 0x11, 0xf4, 0xce, 0x46, 0x2b, 0x6a, 0x48])
    static let adobeXMPID = Data([0xbe, 0x7a, 0xcf, 0xcb, 0x97, 0xa9, 0x42, 0xe8,
                                 0x9c, 0x71, 0x99, 0x94, 0x91, 0xe3, 0xaf, 0xac])

    private static func onlyBox(_ type: String, in boxes: [BMFFCaptureReader.Box]) -> BMFFCaptureReader.Box? {
        let type = BMFFCaptureReader.code(type)
        let matches = boxes.filter { $0.type == type }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func isCanonRAW(_ reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]) throws -> Bool {
        guard let fileType = onlyBox("ftyp", in: boxes), fileType.payload == boxes.first?.payload,
              fileType.payload.count >= 8, fileType.payload.count.isMultiple(of: 4) else { return false }
        let start = fileType.payload.lowerBound
        let brand = try reader.read(start..<(start + 4))
        return BMFFCaptureReader.uint32(brand, at: 0) == BMFFCaptureReader.code("crx ")
    }
}
