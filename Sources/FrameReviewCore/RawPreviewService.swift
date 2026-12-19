import CoreImage
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XPC

enum RawPreviewService {
    static let decoderBuild = "libraw-0.22.3-preview-4"
    private static let identifier = "com.degner.framereview.raw-preview"
    private static let protocolVersion: UInt64 = 3
    private static let maximumSourceBytes = 128 * 1024 * 1024
    private static let maximumPreviewBytes = 16 * 1024 * 1024
    private static let serviceInstalled = FileManager.default.fileExists(atPath: Bundle.main.bundleURL
        .appendingPathComponent("Contents/XPCServices/FrameReviewRawPreviewService.xpc", isDirectory: true).path)

    // The main app sends one request at a time, including camera facts from the sort worker.
    private static let access = DispatchSemaphore(value: 1)
    private static let factsQueue = DispatchQueue(label: "com.degner.framereview.raw-preview.facts", qos: .utility)
    private static let replyDeadline: DispatchTimeInterval = .seconds(2)

    struct Result: Sendable {
        var cameraSRGB = false
        var jpeg: Data?
        var orientation: Int?
        var width: Int?
        var height: Int?
        var iso: Double?
        var shutter: Double?
        var aperture: Double?
        var focalLength: Double?
        var make: String?
        var model: String?
        var lens: String?
    }

    static func supports(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "x3f" && serviceInstalled
    }

    static func read(
        _ file: PhotoFile, preview: Bool, interested: () -> Bool = { true }
    ) -> Result? {
        read(file, preview: preview, deadline: DispatchTime.now() + replyDeadline, interested: interested)
    }

    static func cameraPreview(_ file: PhotoFile, interested: () -> Bool) -> Result? {
        guard serviceInstalled, file.url.isFileURL,
              ["nef", "arw", "cr3", "rw2", "raf"].contains(file.url.pathExtension.lowercased()) else { return nil }
        return read(file, preview: true, camera: true, deadline: .now() + replyDeadline, interested: interested)
    }

    static func readFacts(_ file: PhotoFile) async -> Result? {
        await runFactsRequest { deadline, interested in
            read(file, preview: false, deadline: deadline, interested: interested)
        }
    }

    /// The caller suspends while one Dispatch worker handles fallback facts.
    /// Queue time counts against the deadline, which can also expire a queued caller.
    static func runFactsRequest(
        deadline: DispatchTime = DispatchTime.now() + replyDeadline,
        _ read: @escaping @Sendable (DispatchTime, () -> Bool) -> Result?
    ) async -> Result? {
        let waiter = FactsWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard waiter.install(continuation) else { return }
                factsQueue.async {
                    guard waiter.isPending, DispatchTime.now() < deadline else {
                        waiter.finish(nil)
                        return
                    }
                    let result = read(deadline) { waiter.isPending }
                    waiter.finish(DispatchTime.now() < deadline ? result : nil)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) { waiter.finish(nil) }
            }
        } onCancel: {
            waiter.finish(nil)
        }
    }

    private final class FactsWaiter: Sendable {
        private enum State: Sendable {
            case pending
            case waiting(CheckedContinuation<Result?, Never>)
            case finished
        }

        private let state = OSAllocatedUnfairLock(initialState: State.pending)

        var isPending: Bool {
            state.withLock { if case .waiting = $0 { true } else { false } }
        }

        func install(_ continuation: CheckedContinuation<Result?, Never>) -> Bool {
            let installed = state.withLock { state in
                guard case .pending = state else { return false }
                state = .waiting(continuation)
                return true
            }
            if !installed { continuation.resume(returning: nil) }
            return installed
        }

        func finish(_ result: Result?) {
            let continuation = state.withLock { state -> CheckedContinuation<Result?, Never>? in
                defer { state = .finished }
                if case let .waiting(continuation) = state { return continuation }
                return nil
            }
            continuation?.resume(returning: result)
        }
    }

    private static func read(
        _ file: PhotoFile, preview: Bool, camera: Bool = false, deadline: DispatchTime, interested: () -> Bool
    ) -> Result? {
        guard camera || supports(file.url), (5...Int64(maximumSourceBytes)).contains(file.bytes), interested(),
              DispatchTime.now() < deadline else { return nil }
        guard access.wait(timeout: deadline) == .success else { return nil }
        defer { access.signal() }
        guard interested(), !Task.isCancelled, DispatchTime.now() < deadline, file.isCurrent() else { return nil }
        let source = file.url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard source >= 0 else { return nil }
        defer { close(source) }
        guard revision(of: source, at: file.url) == file.revision else { return nil }

        let connection = xpc_connection_create(identifier, nil)
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        defer { xpc_connection_cancel(connection) }

        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(message, "protocol", protocolVersion)
        xpc_dictionary_set_uint64(message, "deadline", deadline.uptimeNanoseconds)
        xpc_dictionary_set_fd(message, "source", source)
        xpc_dictionary_set_bool(message, "preview", preview)
        if camera {
            xpc_dictionary_set_uint64(message, "minPixels", UInt64(CameraPreview.nativeSizes.lowerBound))
            xpc_dictionary_set_uint64(message, "maxPixels", UInt64(CameraPreview.nativeSizes.upperBound))
            xpc_dictionary_set_uint64(message, "maxBytes", UInt64(CameraPreview.maximumBytes))
        }

        let completion = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Result?>(initialState: nil)
        guard interested(), DispatchTime.now() < deadline else { return nil }
        xpc_connection_send_message_with_reply(connection, message, nil) { reply in
            defer { completion.signal() }
            guard DispatchTime.now() < deadline else { return }
            let response = parse(reply, preview: preview)
            result.withLock { $0 = response }
        }
        guard completion.wait(timeout: deadline) == .success,
              interested(), !Task.isCancelled, DispatchTime.now() < deadline, file.isCurrent(),
              revision(of: source, at: file.url) == file.revision,
              interested(), DispatchTime.now() < deadline else { return nil }
        return result.withLock { $0 }
    }

    private static func revision(of descriptor: Int32, at url: URL) -> String? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return PhotoFile(url: url, kind: .raw, fileState: info).revision
    }

    private static func parse(_ reply: xpc_object_t, preview: Bool) -> Result? {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY,
              xpc_dictionary_get_uint64(reply, "protocol") == protocolVersion,
              string(reply, "decoder") == decoderBuild,
              xpc_dictionary_get_bool(reply, "ok") else { return nil }

        let verifiesPreviewEXIF = xpc_dictionary_get_bool(reply, "verifiesPreviewEXIF")
        var jpeg: Data?
        if preview || verifiesPreviewEXIF {
            var length = 0
            guard let bytes = xpc_dictionary_get_data(reply, "jpeg", &length),
                  (4...maximumPreviewBytes).contains(length) else { return nil }
            jpeg = Data(bytes: bytes, count: length)
        }

        let make = string(reply, "make")
        let model = string(reply, "model")
        let rawOrientation = integer(reply, "orientation", 1...8)
        if verifiesPreviewEXIF {
            guard let jpeg, let model, let properties = verifiedCameraJPEG(jpeg, model: model) else { return nil }
            let facts = CaptureImageFacts(properties: properties)
            return Result(
                jpeg: preview ? jpeg : nil,
                orientation: jpegOrientation(properties) ?? rawOrientation,
                width: properties[kCGImagePropertyPixelWidth] as? Int,
                height: properties[kCGImagePropertyPixelHeight] as? Int,
                iso: facts.positiveISO, shutter: facts.exposureTime?.positive, aperture: facts.aperture?.positive,
                focalLength: facts.focalLength?.positive, make: make, model: model, lens: facts.lens
            )
        }

        return Result(
            cameraSRGB: xpc_dictionary_get_bool(reply, "sRGB"), jpeg: jpeg,
            orientation: rawOrientation,
            width: integer(reply, "width", 1...32_768), height: integer(reply, "height", 1...32_768),
            iso: positive(reply, "iso"), shutter: positive(reply, "shutter"), aperture: positive(reply, "aperture"),
            focalLength: positive(reply, "focalLength"), make: make, model: model,
            lens: string(reply, "lens")
        )
    }

    private static func integer(_ reply: xpc_object_t, _ key: String, _ range: ClosedRange<Int>) -> Int? {
        guard let value = Int(exactly: xpc_dictionary_get_uint64(reply, key)), range.contains(value) else { return nil }
        return value
    }

    private static func positive(_ reply: xpc_object_t, _ key: String) -> Double? {
        let value = xpc_dictionary_get_double(reply, key)
        return value.isFinite && value > 0 ? value : nil
    }

    private static func string(_ reply: xpc_object_t, _ key: String) -> String? {
        guard let cString = xpc_dictionary_get_string(reply, key),
              let value = String(validatingCString: cString), (1...128).contains(value.utf8.count) else { return nil }
        return value
    }

    static func jpegSource(_ data: Data) -> (CGImageSource, [CFString: Any])? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let type = CGImageSourceGetType(source), CFEqual(type, UTType.jpeg.identifier as CFString),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height),
              width * height <= 32_000_000 else { return nil }
        return (source, properties)
    }

    private static func jpegOrientation(_ properties: [CFString: Any]) -> Int? {
        (properties[kCGImagePropertyOrientation] as? Int).flatMap {
            (1...8).contains($0) ? $0 : nil
        }
    }

    static func verifiedCameraJPEG(_ data: Data, model: String) -> [CFString: Any]? {
        guard let (_, properties) = jpegSource(data),
              let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
              let make = tiff[kCGImagePropertyTIFFMake] as? String,
              make.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "sigma",
              let recordedModel = tiff[kCGImagePropertyTIFFModel] as? String else { return nil }
        let name = recordedModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = name.hasPrefix("sigma ") ? String(name.dropFirst("sigma ".count)) : name
        return normalized == model.lowercased() ? properties : nil
    }

    /// Use the JPEG's orientation when present. Only use the camera's orientation
    /// when the JPEG has none, since its pixels and tags may already be oriented.
    static func decodeJPEG(
        _ data: Data, fallbackOrientation: Int?, maximumPixelSize: Int,
        expectedDimensions: (width: Int, height: Int)? = nil, context: @autoclosure () -> CIContext
    ) -> CGImage? {
        guard let (source, properties) = jpegSource(data) else { return nil }
        if let expectedDimensions,
           (properties[kCGImagePropertyPixelWidth] as? Int != expectedDimensions.width
            || properties[kCGImagePropertyPixelHeight] as? Int != expectedDimensions.height) { return nil }
        return decodeJPEG(source, properties: properties, fallbackOrientation: fallbackOrientation,
                          maximumPixelSize: maximumPixelSize, context: context())
    }

    static func decodeJPEG(
        _ source: CGImageSource, properties: [CFString: Any], fallbackOrientation: Int?,
        maximumPixelSize: Int?, context: @autoclosure () -> CIContext
    ) -> CGImage? {
        let embeddedOrientation = jpegOrientation(properties)
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: embeddedOrientation != nil,
            kCGImageSourceShouldCacheImmediately: true
        ]
        // Omitting the size limit decodes the indexed JPEG at its native dimensions.
        if let maximumPixelSize { options[kCGImageSourceThumbnailMaxPixelSize] = maximumPixelSize }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        guard embeddedOrientation == nil, let rotation = fallbackOrientation, (2...8).contains(rotation) else {
            return image
        }
        let oriented = CIImage(cgImage: image).oriented(forExifOrientation: Int32(rotation))
        return context().createCGImage(oriented, from: oriented.extent, format: .RGBA8, colorSpace: image.colorSpace)
    }
}
