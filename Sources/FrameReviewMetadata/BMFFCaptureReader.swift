import Foundation

package struct BMFFCaptureReader {
    package typealias ParseError = MetadataBoxes.ParseError
    package typealias Box = MetadataBoxes.Box
    package static func code(_ value: String) -> UInt32 { MetadataBoxes.code(value) }
    package static func uint32(_ data: Data, at index: Int) -> UInt32 { MetadataBoxes.uint32(data, at: index) }

    private let file: any RandomAccessByteSource

    package init(file: any RandomAccessByteSource) { self.file = file }
    package var length: UInt64 { file.length }

    package func read(_ bounds: Range<UInt64>) throws -> Data {
        try file.read(bounds)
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
            return try MetadataBoxes.readBoxes(in: offset..<range.upperBound, reading: read)
        }
    }

    func boundedPayload(of box: Box, maximum: Int) throws -> BoundedPayload {
        guard box.payload.count <= maximum else { throw ParseError.invalid }
        return BoundedPayload(range: box.payload, data: try read(box.payload))
    }

    package func boxes(in bounds: Range<UInt64>) throws -> [Box] {
        guard bounds.upperBound <= length else { throw ParseError.invalid }
        return try MetadataBoxes.readBoxes(in: bounds, reading: read)
    }

    package static func canonTIFF(
        _ type: String, in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]
    ) throws -> Data? {
        guard let movie = onlyBox("moov", in: boxes) else { return nil }
        let metadata = try reader.boxes(in: movie.payload).filter { $0.userType == MetadataBoxes.canonMetadataID }
        guard metadata.count == 1, let tiff = try onlyBox(type, in: reader.boxes(in: metadata[0].payload)),
              tiff.payload.count <= 512 * 1024 else { return nil }
        return try reader.read(tiff.payload)
    }

    private static func onlyBox(_ type: String, in boxes: [BMFFCaptureReader.Box]) -> BMFFCaptureReader.Box? {
        let type = BMFFCaptureReader.code(type)
        let matches = boxes.filter { $0.type == type }
        return matches.count == 1 ? matches[0] : nil
    }

    package static func isCanonRAW(_ reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]) throws -> Bool {
        guard let fileType = onlyBox("ftyp", in: boxes), fileType.payload == boxes.first?.payload,
              fileType.payload.count >= 8, fileType.payload.count.isMultiple(of: 4) else { return false }
        let start = fileType.payload.lowerBound
        let brand = try reader.read(start..<(start + 4))
        return BMFFCaptureReader.uint32(brand, at: 0) == BMFFCaptureReader.code("crx ")
    }
}
