import Foundation

extension PhotoLibrary {
    /// The recorded capture clock in ISO form. The camera's offset and fractional
    /// second are retained when recorded.
    public static func originalCaptureText(for image: URL) -> String? {
        guard image.pathExtension.lowercased() == "raf" else {
            return captureDateCreatedText(for: image)
        }
        guard let capture = RAFCaptureTime.read(image) else { return nil }
        return CaptureClock(capture.original, subseconds: capture.subseconds, offset: capture.offset)?.editorialText
    }
}

private enum RAFCaptureTime {
    // The RAF header specifies where its camera JPEG is stored. Read only the
    // JPEG marker headers and its EXIF APP1 instead of loading the preview.
    private static let signature = Array("FUJIFILMCCD-RAW ".utf8)
    private static let exifSignature = Array("Exif\0\0".utf8)

    static func read(_ image: URL) -> TIFFCaptureMetadata? {
        CaptureMetadataFile.readFile(image) { file in
            let header = try file.read(0..<0x5c)
            guard header.starts(with: signature) else { return nil }
            let start = UInt64(BMFFCaptureReader.uint32(header, at: 0x54))
            let length = UInt64(BMFFCaptureReader.uint32(header, at: 0x58))
            let end = start + length
            guard start >= 0x5c, length >= 4, end <= file.length,
                  try file.read(start..<(start + 2)).elementsEqual([0xff, 0xd8]) else { return nil }
            return try readJPEGHeader(in: (start + 2)..<end, file: file)
        }
    }

    private static func readJPEGHeader(in bounds: Range<UInt64>, file: CaptureMetadataFile) throws -> TIFFCaptureMetadata? {
        var cursor = bounds.lowerBound
        var exif: Data?
        var foundFrame = false
        // Typical files have only a handful of markers. Limit marker walks in
        // damaged files and never read scan data.
        for _ in 0..<4096 {
            guard cursor + 4 <= bounds.upperBound else { return nil }
            let header = try file.read(cursor..<(cursor + 4))
            guard header[0] == 0xff else { return nil }
            let marker = header[1]
            if marker == 0xff {
                cursor += 1
                continue
            }
            guard (0xc0...0xfe).contains(marker), !(0xd0...0xd9).contains(marker) else { return nil }
            let length = UInt64(header[2]) << 8 | UInt64(header[3])
            let end = cursor + 2 + length
            guard length >= 2, end <= bounds.upperBound else { return nil }
            if marker == 0xda {
                guard foundFrame, end < bounds.upperBound else { return nil }
                return exif.flatMap { TIFFCaptureMetadata.readTIFF($0) }
            }
            if (0xc0...0xc2).contains(marker) {
                guard !foundFrame, length >= 11 else { return nil }
                foundFrame = true
            }
            let payload = cursor + 4
            let tiff = payload + UInt64(exifSignature.count)
            if marker == 0xe1, tiff < end, try file.read(payload..<tiff).elementsEqual(exifSignature) {
                guard exif == nil else { return nil }
                exif = try file.read(tiff..<end)
            }
            cursor = end
        }
        return nil
    }
}
