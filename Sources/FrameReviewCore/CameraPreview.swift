import CoreImage
import Foundation
import FrameReviewMetadata
import ImageIO

/// Review uses the photographer's rendering. A camera JPEG can be cropped
/// independently of the sensor. Its own pixels define the preview's framing.
enum CameraPreview {
    static let nativeSizes = (ReviewImageRequest.browsingFallbackPixels + 1)...ReviewImageRequest.maximumCameraPreviewPixels
    static let maximumBytes = 4 * 1024 * 1024
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// One decoder for both file and server thumbnails. They are disposable,
    /// but a change of framing or rotation as the tile sharpens is distracting.
    static func tiny(_ thumbnail: CameraThumbnail) -> ReviewImage? {
        let turn = thumbnail.orientation
        guard (1...8).contains(turn), thumbnail.jpeg.count <= 64 << 10,
              thumbnail.width > 0, thumbnail.height > 0,
              let (source, properties) = RawPreviewService.jpegSource(thumbnail.jpeg),
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, max(width, height) <= 192,
              (properties[kCGImagePropertyOrientation] as? Int ?? turn) == turn,
              let image = RawPreviewService.decodeJPEG(source, properties: properties, fallbackOrientation: turn,
                                                       maximumPixelSize: nil, context: context) else { return nil }
        let pictureHeight = Double(width) * Double(thumbnail.height) / Double(thumbnail.width)
        if abs(Double(height) - pictureHeight) <= 1 { return ReviewImage(image: image, source: .raster) }

        // Sony puts 3:2 JPEGs in a 160 x 120 frame. Trim only verified black
        // padding on both sides. Skip other shapes rather than guessing a crop.
        guard width == 160, height == 120, abs(pictureHeight - 106.67) < 1 else { return nil }
        let rotated = CaptureImageFacts.swapsAxes(turn)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let strip = rotated ? CGRect(x: 0, y: 0, width: 4, height: 160) : CGRect(x: 0, y: 0, width: 160, height: 4)
        func black(_ rect: CGRect) -> Bool {
            guard let edge = image.cropping(to: rect),
                  let gray = CGContext(data: nil, width: edge.width, height: edge.height, bitsPerComponent: 8,
                                       bytesPerRow: edge.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                  let pixels = gray.data else { return false }
            gray.draw(edge, in: CGRect(origin: .zero, size: rect.size))
            return UnsafeRawBufferPointer(start: pixels, count: edge.width * edge.height).allSatisfy { $0 < 32 }
        }
        guard black(strip), black(strip.offsetBy(dx: bounds.width - strip.width, dy: bounds.height - strip.height)),
              let crop = image.cropping(to: bounds.insetBy(dx: rotated ? 7 : 0, dy: rotated ? 0 : 7)) else { return nil }
        return ReviewImage(image: crop, source: .raster)
    }

    static func image(for request: ReviewImageRequest, interested: () -> Bool) -> CGImage? {
        guard request.representation == .browsingFit || request.representation == .thumbnail,
              request.isRAW || JPEGXMPLayout.hasJPEGExtension(request.url), interested(),
              let file = PhotoFile(url: request.url, kind: request.isRAW ? .raw : .raster),
              file.revision == request.revision else { return nil }

        let preview: RawPreviewService.Result
        if request.isRAW {
            guard let embedded = RawPreviewService.cameraPreview(file, interested: interested) else { return nil }
            preview = embedded
        } else {
            guard let data = CaptureMetadataFile.readFile(file.url, extracting: {
                try JPEGXMPLayout.cameraPreview(in: $0, maximumBytes: maximumBytes)
            }), interested(),
            let parent = CGImageSourceCreateWithURL(file.url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(parent, 0, nil) as? [CFString: Any],
            isStandardRGB(properties), exifColor(properties) == 1 else { return nil }
            preview = .init(cameraSRGB: true, jpeg: data,
                            orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                            width: properties[kCGImagePropertyPixelWidth] as? Int,
                            height: properties[kCGImagePropertyPixelHeight] as? Int)
        }
        guard interested(), let image = decode(preview, for: request), file.isCurrent(), interested() else { return nil }
        return image
    }

    static func decode(_ preview: RawPreviewService.Result, for request: ReviewImageRequest) -> CGImage? {
        guard let data = preview.jpeg, data.count <= maximumBytes,
              data.starts(with: [0xff, 0xd8, 0xff]),
              // Some cameras pad their indexed JPEG to a word boundary.
              data.suffix(16).reversed().drop(while: { $0 == 0 }).starts(with: [0xd9, 0xff]),
              let orientation = preview.orientation, (1...8).contains(orientation),
              let (source, properties) = RawPreviewService.jpegSource(data),
              isStandardRGB(properties), (exifColor(properties) ?? (preview.cameraSRGB ? 1 : nil)) == 1,
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              nativeSizes.contains(max(width, height)),
              let declaredWidth = preview.width, let declaredHeight = preview.height,
              declaredWidth > 0, declaredHeight > 0,
              (properties[kCGImagePropertyOrientation] as? Int ?? orientation) == orientation
        else { return nil }

        if request.isRAW {
            // LibRaw describes the indexed JPEG, not the uncropped sensor.
            guard declaredWidth == width, declaredHeight == height else { return nil }
        } else {
            // A separate JPEG is authoritative, including any crop the photographer
            // applied after capture. An older MP thumbnail may predate that edit.
            let ratio = Double(width) / Double(height)
            guard abs(ratio * Double(declaredHeight) / Double(declaredWidth) - 1) <= 0.005 else { return nil }
        }

        // Keep the camera pixels intact for browsing. Grid tiles can downsample
        // directly from the same JPEG, without ever decoding the full photograph.
        let limit = request.representation == .thumbnail ? request.maximumPixelSize : nil
        guard let image = RawPreviewService.decodeJPEG(source, properties: properties, fallbackOrientation: orientation,
                                                       maximumPixelSize: limit, context: context),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(image.width, image.height) <= request.maximumPixelSize,
              limit != nil || max(image.width, image.height) == max(width, height),
              image.bitsPerComponent == 8, image.contentHeadroom == 1 else { return nil }
        return image
    }

    static func crop(in image: CGImage, for request: ReviewImageRequest) -> CGRect? {
        guard request.isRAW, let framing = TIFFCaptureMetadata.rw2Framing(request.url) else { return nil }
        return cropRect(in: CGSize(width: image.width, height: image.height),
                        sensor: framing.sensor, crop: framing.crop, orientation: framing.orientation)
    }

    /// The camera records top-left coordinates before the EXIF transform.
    /// Apply them only to an uncropped preview. Never infer a center crop.
    static func cropRect(in size: CGSize, sensor: CGRect, crop: CGRect, orientation: Int) -> CGRect? {
        let rotated = CaptureImageFacts.swapsAxes(orientation)
        let width = rotated ? size.height : size.width
        let height = rotated ? size.width : size.height
        guard sensor.contains(crop), !crop.isEmpty, !sensor.isEmpty,
              abs(width - height * sensor.width / sensor.height) <= 1,
              abs(width - height * crop.width / crop.height) > 1 else { return nil }
        let left = [2, 3, 7, 8].contains(orientation) ? sensor.maxX - crop.maxX : crop.minX - sensor.minX
        let top = [3, 4, 6, 7].contains(orientation) ? sensor.maxY - crop.maxY : crop.minY - sensor.minY
        let x = (left * width / sensor.width).rounded()
        let y = (top * height / sensor.height).rounded()
        let w = ((left + crop.width) * width / sensor.width).rounded() - x
        let h = ((top + crop.height) * height / sensor.height).rounded() - y
        guard w > 0, h > 0 else { return nil }
        return rotated ? CGRect(x: y, y: x, width: h, height: w) : CGRect(x: x, y: y, width: w, height: h)
    }

    private static func exifColor(_ properties: [CFString: Any]) -> Int? {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return exif?[kCGImagePropertyExifColorSpace] as? Int
    }

    private static func isStandardRGB(_ properties: [CFString: Any]) -> Bool {
        properties[kCGImagePropertyDepth] as? Int == 8
            && properties[kCGImagePropertyColorModel] as? String == "RGB"
            && properties[kCGImagePropertyProfileName] as? String == "sRGB IEC61966-2.1"
    }
}
