import FrameReviewMetadata
import CoreGraphics
import CoreImage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers
import os

public enum ReviewImageRepresentation: String, Hashable, Sendable {
    case thumbnail
    case browsingFit
    case fit
    case detail

    public var isFit: Bool { self == .fit || self == .browsingFit }
}

public enum ReviewImagePriority: Int, Comparable, Sendable {
    case prefetch
    case visible
    case previewFitLookahead
    case previewLookahead
    case preview

    fileprivate var isSpeculative: Bool {
        self == .prefetch || self == .previewLookahead || self == .previewFitLookahead
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ReviewMemoryPressure: Sendable {
    case normal, warning, critical
}

public enum ReviewImageSource: String, Sendable {
    case raster
    case embeddedRAW
    case renderedRAW
}

fileprivate struct ReviewPixelDimensions: Hashable, Sendable {
    static let maximumInspectedSide = 32_768

    let longSide: Int
    let shortSide: Int

    init?(width: Int, height: Int) {
        guard width > 0, height > 0, max(width, height) <= Self.maximumInspectedSide else { return nil }
        longSide = max(width, height)
        shortSide = min(width, height)
    }

    init?(size: CGSize) {
        guard let width = Int(exactly: size.width), let height = Int(exactly: size.height) else { return nil }
        self.init(width: width, height: height)
    }

    init?(source: CGImageSource, index: Int) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(
            source, index, [kCGImageSourceShouldCache: false] as CFDictionary
        ) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        self.init(width: width, height: height)
    }

    var reservation: Int {
        // Assume the longer side is the row width so rotation still fits the reservation.
        // Both dimensions are bounded before multiplying.
        ((longSide * 8 + 255) & ~255) * shortSide
    }

    func matches(_ image: CGImage) -> Bool {
        self == ReviewPixelDimensions(width: image.width, height: image.height)
    }
}

public struct ReviewImageRequest: Hashable, Sendable {
    public static let browsingFallbackPixels = ServerPreviewSize.smallFit.rawValue
    public static let maximumCameraPreviewPixels = ServerPreviewSize.largeFit.rawValue

    public var serverPreviewSize: Int {
        if representation == .thumbnail {
            let small = ServerPreviewSize.smallThumbnail.rawValue
            return maximumPixelSize <= small ? small : ServerPreviewSize.largeThumbnail.rawValue
        }
        if representation.isFit && decodePixelSize <= Self.browsingFallbackPixels { return Self.browsingFallbackPixels }
        return Self.maximumCameraPreviewPixels
    }

    public let url: URL
    public let revision: String
    public let isRAW: Bool
    public let representation: ReviewImageRepresentation
    /// The worker can fall back to the other image in a pair. Native
    /// inspection still identifies only the original file.
    public struct RemoteCompanion: Hashable, Sendable {
        private let url: URL
        private let revision: String

        public init?(of source: URL, in image: PhotoCapture.ImageIdentity) {
            guard let raster = image.raster, raster.url != image.primary.url else { return nil }
            let partner = image.primary.url == source ? raster : image.primary
            url = partner.url
            revision = partner.revision
        }
    }

    public let remoteCompanion: RemoteCompanion?
    public let maximumPixelSize: Int
    fileprivate let inspectedDimensions: ReviewPixelDimensions?

    /// A bounded zoom request may share the primary Fit rendition. Only an
    /// explicit inspection can ask the server for the original image file.
    public private(set) var requestsRemoteOriginal = false

    public init(
        url: URL,
        revision: String,
        isRAW: Bool,
        representation: ReviewImageRepresentation,
        maximumPixelSize: Int,
        remoteCompanion: RemoteCompanion? = nil
    ) {
        self.remoteCompanion = remoteCompanion
        self.url = url
        self.revision = revision
        self.isRAW = isRAW
        self.representation = representation
        self.maximumPixelSize = min(8_192, max(1, maximumPixelSize))
        inspectedDimensions = nil
    }

    private init(_ request: Self, dimensions: ReviewPixelDimensions) {
        url = request.url
        revision = request.revision
        isRAW = request.isRAW
        representation = request.representation
        remoteCompanion = request.remoteCompanion
        maximumPixelSize = dimensions.longSide
        inspectedDimensions = dimensions
    }

    public func matches(_ image: PhotoCapture.ImageIdentity) -> Bool {
        let file = image.primary.url == url ? image.primary : image.raster
        guard let file, file.url == url, file.revision == revision, (file.kind == .raw) == isRAW else { return false }
        return url.isFileURL || requestsRemoteOriginal || remoteCompanion == RemoteCompanion(of: url, in: image)
    }

    public func hasSameSource(as other: Self) -> Bool {
        let primaryOnly = requestsRemoteOriginal || other.requestsRemoteOriginal
        return MediaPipeline.RenditionIdentity(self, primaryOnly: primaryOnly)
            == MediaPipeline.RenditionIdentity(other, primaryOnly: primaryOnly)
    }

    /// Requests source pixels for inspection using asynchronously read image dimensions.
    /// Unavailable or out-of-range dimensions leave the original bounded request in place.
    public func inspectionRequest() async -> Self {
        guard representation == .detail, inspectedDimensions == nil else { return self }
        if url.scheme == "slug" {
            // All display sizes share one native decode for this revision.
            var request = Self(url: url, revision: revision, isRAW: isRAW,
                               representation: .detail, maximumPixelSize: 8_192)
            request.requestsRemoteOriginal = true
            return request
        }
        guard url.isFileURL else { return self }
        if let cached = cachedInspectionRequest() { return cached }
        return await InspectionHeaderReader.shared.read(for: self, remember: true)
    }

    fileprivate func temporaryInspectionRequest() async -> Self {
        await InspectionHeaderReader.shared.read(for: self, remember: false)
    }

    /// Revision-bound dimensions, independent of whether the original pixels are decoded.
    public func cachedInspectionRequest() -> Self? {
        InspectionHeaderReader.shared.cached(for: self)
    }

    private actor InspectionHeaderReader {
        static let shared = InspectionHeaderReader()
        private struct Cache {
            var values: [ReviewImageRequest: ReviewImageRequest] = [:]
            var insertionOrder: [ReviewImageRequest] = []

            mutating func insert(_ value: ReviewImageRequest, for key: ReviewImageRequest) {
                guard values[key] == nil else { return }
                if insertionOrder.count == 512 { values.removeValue(forKey: insertionOrder.removeFirst()) }
                insertionOrder.append(key)
                values[key] = value
            }
        }
        private nonisolated let memory = OSAllocatedUnfairLock(initialState: Cache())

        nonisolated func cached(for request: ReviewImageRequest) -> ReviewImageRequest? {
            memory.withLock { $0.values[request] }
        }

        func read(for request: ReviewImageRequest, remember: Bool) -> ReviewImageRequest {
            if remember, let cached = cached(for: request) { return cached }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(
                request.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary
            ), CGImageSourceGetCount(source) > 0, let dimensions = ReviewPixelDimensions(
                source: source, index: CGImageSourceGetPrimaryImageIndex(source)
            ), !Task.isCancelled else { return request }
            let result = ReviewImageRequest(request, dimensions: dimensions)
            if remember { memory.withLock { $0.insert(result, for: request) } }
            return result
        }
    }

    public var inspectedLongSide: Int? { inspectedDimensions?.longSide }

    // Reserve and key the native upper bound separately from settled Fit.
    // A miss still costs only the original browsing decode.
    fileprivate var decodePixelSize: Int {
        representation == .browsingFit ? min(Self.browsingFallbackPixels, maximumPixelSize) : maximumPixelSize
    }

    fileprivate var supportsPreparedFit: Bool {
        representation.isFit && maximumPixelSize <= MediaPipeline.maximumPreparedFitPixelSize
    }

    fileprivate var reservation: Int {
        // Reserve for 16-bit RGBA and alignment before the decoder tells us the row stride.
        if let inspectedDimensions { return inspectedDimensions.reservation }
        let rowBytes = (maximumPixelSize * 8 + 255) & ~255
        return rowBytes * maximumPixelSize
    }
}

public struct ReviewImage: Sendable {
    public let image: CGImage
    public let source: ReviewImageSource
    /// True when a detail decode matches the verified source dimensions.
    public let isNativeResolution: Bool
    /// Normalized camera frame within an uncropped RAW inspection image.
    public let cameraFrame: CGRect?
    fileprivate let decoderBuild: String?
    fileprivate let skipsDiskCache: Bool
    fileprivate enum ServerOrigin: Sendable { case worker, reduction }
    fileprivate let server: (request: ReviewImageRequest, origin: ServerOrigin)?

    package init(
        image: CGImage, source: ReviewImageSource, isNativeResolution: Bool = false, cameraFrame: CGRect? = nil
    ) {
        self.init(image: image, source: source, isNativeResolution: isNativeResolution,
                  decoderBuild: nil, skipsDiskCache: false, cameraFrame: cameraFrame)
    }

    fileprivate init(
        image: CGImage, source: ReviewImageSource, isNativeResolution: Bool = false, decoderBuild: String? = nil,
        skipsDiskCache: Bool = false, cameraFrame: CGRect? = nil,
        server: (request: ReviewImageRequest, origin: ServerOrigin)? = nil
    ) {
        self.server = server
        self.cameraFrame = cameraFrame
        self.image = image
        self.source = source
        self.isNativeResolution = isNativeResolution
        self.decoderBuild = decoderBuild
        self.skipsDiskCache = skipsDiskCache
    }

    /// Apply camera framing once at decode. Cached pixels already have it.
    /// Inspection keeps the entire RAW and uses the crop only to locate the zoom target.
    fileprivate init(decoded image: CGImage, for request: ReviewImageRequest, source: ReviewImageSource,
                     isNativeResolution: Bool = false, skipsDiskCache: Bool = false) {
        let crop = CameraPreview.crop(in: image, for: request)
        let inspecting = request.representation == .detail
        let pixels = inspecting ? image : crop.flatMap { image.cropping(to: $0) } ?? image
        let frame = inspecting ? crop?.applying(
            CGAffineTransform(scaleX: 1 / CGFloat(image.width), y: 1 / CGFloat(image.height))
        ) : nil
        self.init(image: pixels, source: source, isNativeResolution: isNativeResolution,
                  skipsDiskCache: skipsDiskCache, cameraFrame: frame)
    }

    public var pixelWidth: Int { image.width }
    public var pixelHeight: Int { image.height }

    fileprivate var cost: Int { image.bytesPerRow * image.height }
}

public enum ReviewMediaError: LocalizedError, Equatable, Sendable {
    case imageUnavailable
    case embeddedPreviewUnavailable
    case rawRenderUnavailable
    case imageExceedsBudget

    public var errorDescription: String? {
        switch self {
        case .imageUnavailable:
            "The image could not be read."
        case .embeddedPreviewUnavailable:
            "No embedded preview is available. Open the image to render a preview."
        case .rawRenderUnavailable:
            "macOS could not render this \(MetadataReadOrder.Source.raw.title) file."
        case .imageExceedsBudget:
            "The requested image size exceeds the preview memory budget."
        }
    }
}

#if FRAME_REVIEW_PROFILE_PREVIEW
private enum FitDecodeProfile {
    enum Phase: Int {
        case submitted = 20
        case memoryHit
        case joined
        case admitted
        case workerStarted
        case diskRead
        case sourceDecode
        case workerReturned
        case actorFinished
        case cancelled
    }

    private static let logger = Logger(subsystem: "com.degner.framereview", category: "ReviewLatencyProfile")

    static func start(_ request: ReviewImageRequest) -> UInt64? {
        request.representation.isFit ? DispatchTime.now().uptimeNanoseconds : nil
    }

    static func record(_ phase: Phase, _ request: ReviewImageRequest, startedAt: UInt64? = nil, count: Int = 0) {
        guard request.representation.isFit else { return }
        let time = DispatchTime.now().uptimeNanoseconds
        let duration = startedAt.map { time - $0 } ?? 0
        logger.notice("{\"phase\":\(phase.rawValue, privacy: .public),\"timeNS\":\(time, privacy: .public),\"key\":\(request.hashValue, privacy: .public),\"durationNS\":\(duration, privacy: .public),\"count\":\(count, privacy: .public)}")
    }
}
#endif

public actor MediaPipeline {
    public static let maximumGridThumbnailPixelSize = 768
    public static let previewFitLookaheadWorkerLimit = 3
    // Older browsing previews at 3,072 pixels are still readable from the disk cache.
    fileprivate static let maximumPreparedFitPixelSize = 3072

    private enum Lane: Sendable {
        case imageIO
        case rawPreviewFallback
        case raw
    }

    private enum DecodeResult: Sendable {
        case image(ReviewImage, fromDisk: Bool)
        case continueIn(Lane)
        case failed(ReviewMediaError)
    }

    private struct Subscriber {
        let traceID: UInt64
        var priority: ReviewImagePriority
        let useLocalGridParallelism: Bool
        let cacheResult: Bool
        let continuation: CheckedContinuation<ReviewImage, any Error>
    }

    private struct Job {
        let sequence: UInt64
        var lane: Lane
        var subscribers: [UUID: Subscriber]
        var worker: UUID?
        var decodeInterest: OSAllocatedUnfairLock<Bool>?

        var priority: ReviewImagePriority? {
            subscribers.values.lazy.map(\.priority).max()
        }
    }

    private struct CacheEntry: Sendable {
        let value: ReviewImage
        var lastAccess: UInt64
    }

    fileprivate struct RenditionIdentity: Hashable, Sendable {
        let url: URL
        let revision: String
        let isRAW: Bool
        let remoteCompanion: ReviewImageRequest.RemoteCompanion?

        init(_ request: ReviewImageRequest, primaryOnly: Bool = false) {
            remoteCompanion = primaryOnly ? nil : request.remoteCompanion
            url = request.url
            revision = request.revision
            isRAW = request.isRAW
        }

        init(_ file: PhotoFile) {
            remoteCompanion = nil
            url = file.url
            revision = file.revision
            isRAW = file.kind == .raw
        }
    }

    private struct WaitingDisplay: Sendable {
        let size: Int
        let canBorrowFit: @MainActor @Sendable () -> Bool
        let show: @MainActor @Sendable (ReviewImage) -> Void
    }

    private struct DecodedCache: Sendable {
        var entries: [ReviewImageRequest: CacheEntry] = [:]
        var renditions: [RenditionIdentity: Set<ReviewImageRequest>] = [:]
        var inspections: [RenditionIdentity: ReviewImageRequest] = [:]
        var cost = 0
        private var accessClock: UInt64 = 0

        // A live slug://server URL and a persistent, revision-bound cache
        // key share one decoded entry. References never keep pixels alive.
        private var serverKeys: [RenditionIdentity: [Int: ReviewImageRequest]] = [:]
        private var serverFiles: [ReviewImageRequest: RenditionIdentity] = [:]
        private(set) var serverGeneration = UUID()
        var waitingDisplays: [RenditionIdentity: [UUID: WaitingDisplay]] = [:]

        mutating func stopWaiting(_ token: UUID, for file: RenditionIdentity) {
            waitingDisplays[file]?[token] = nil
            if waitingDisplays[file]?.isEmpty == true { waitingDisplays[file] = nil }
        }

        /// A borrowed bitmap never becomes an alias for the requested size.
        mutating func interimImage(for request: ReviewImageRequest, includeFit: Bool) -> ReviewImage? {
            guard let keys = serverKeys[RenditionIdentity(request)] else { return nil }
            if let thumbnail = thumbnail(for: request) { return thumbnail }
            guard includeFit,
                  let fit = keys[ReviewImageRequest.browsingFallbackPixels] ?? keys[ReviewImageRequest.maximumCameraPreviewPixels]
            else { return nil }
            return image(for: fit)
        }

        mutating func remember(_ image: ReviewImage, for request: ReviewImageRequest) {
            guard let key = image.server?.request, entries[key]?.value.image === image.image,
                  request.serverPreviewSize == key.maximumPixelSize else { return }
            let file = RenditionIdentity(request)
            serverKeys[file, default: [:]][key.maximumPixelSize] = key
            serverFiles[key] = file
        }

        mutating func forgetServer(_ prefix: String) {
            for key in entries.keys.filter({ $0.url.scheme == "slug" && $0.url.host == "preview" &&
                $0.url.lastPathComponent.hasPrefix(prefix) }) {
                _ = remove(key)
            }
        }

        mutating func clearServerReferences() {
            serverGeneration = UUID()
            for request in inspections.values.filter(\.requestsRemoteOriginal) { _ = remove(request) }
            serverKeys.removeAll()
            serverFiles.removeAll()
            waitingDisplays.removeAll()
        }

        mutating func image(for request: ReviewImageRequest) -> ReviewImage? {
            let key = request.url.isFileURL || request.requestsRemoteOriginal
                ? request : serverKeys[RenditionIdentity(request)]?[request.serverPreviewSize] ?? request
            guard var entry = entries[key] else { return nil }
            entry.lastAccess = nextAccess()
            entries[key] = entry
            return entry.value
        }

        mutating func thumbnail(for request: ReviewImageRequest) -> ReviewImage? {
            if !request.url.isFileURL, let keys = serverKeys[RenditionIdentity(request)],
               let cached = keys[ServerPreviewSize.largeThumbnail.rawValue] ?? keys[ServerPreviewSize.smallThumbnail.rawValue] { return image(for: cached) }
            let candidates = renditions[RenditionIdentity(request)] ?? []
            guard let match = candidates.lazy.filter({ $0.representation == .thumbnail }).max(
                by: { $0.maximumPixelSize < $1.maximumPixelSize }
            ) else { return nil }
            return image(for: match)
        }

        mutating func gridThumbnail(for request: ReviewImageRequest) -> ReviewImage? {
            if let exact = image(for: request) { return exact }
            guard request.representation == .thumbnail, !request.isRAW,
                  let candidates = renditions[RenditionIdentity(request)],
                  case .heif? = BMFFCaptureMetadata(image: request.url) else { return nil }

            let limit = min(MediaPipeline.maximumGridThumbnailPixelSize, request.maximumPixelSize * 2)
            var match: (request: ReviewImageRequest, pixels: Int)?
            for candidate in candidates {
                guard let value = entries[candidate]?.value, value.source == .raster else { continue }
                let pixels = max(value.pixelWidth, value.pixelHeight)
                guard pixels >= request.maximumPixelSize, pixels <= limit,
                      match.map({ pixels < $0.pixels }) ?? true else { continue }
                match = (candidate, pixels)
            }
            return match.flatMap { image(for: $0.request) }
        }

        mutating func insert(_ image: ReviewImage, for request: ReviewImageRequest) {
            let entry = CacheEntry(value: image, lastAccess: nextAccess())
            insert(entry, for: request)
        }

        private mutating func insert(_ entry: CacheEntry, for request: ReviewImageRequest) {
            let previous = entries.updateValue(entry, forKey: request)
            cost += entry.value.cost - (previous?.value.cost ?? 0)
            if request.representation != .detail {
                renditions[RenditionIdentity(request), default: []].insert(request)
            } else if request.inspectedDimensions != nil || request.requestsRemoteOriginal {
                inspections[RenditionIdentity(request)] = request
            }
        }

        mutating func promoteRenditions(from before: PhotoFile, to after: PhotoFile) {
            guard let previous = renditions[RenditionIdentity(before)] else { return }
            for request in previous {
                let current = ReviewImageRequest(
                    url: after.url, revision: after.revision, isRAW: request.isRAW,
                    representation: request.representation, maximumPixelSize: request.maximumPixelSize
                )
                guard entries[current] == nil, let entry = entries[request] else { continue }
                _ = remove(request)
                insert(entry, for: current)
            }
        }

        mutating func evict(to budget: Int) -> [ReviewImage] {
            guard cost > budget,
                  let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })
            else { return [] }

            if cost - oldest.value.value.cost <= budget {
                return [remove(oldest.key)].compactMap { $0 }
            }

            // Sort once when reserving enough space requires several evictions.
            let keys = entries.sorted { $0.value.lastAccess < $1.value.lastAccess }.map(\.key)
            var evicted: [ReviewImage] = []
            for key in keys {
                if let value = remove(key) { evicted.append(value) }
                if cost <= budget { break }
            }
            return evicted
        }

        private mutating func nextAccess() -> UInt64 {
            accessClock &+= 1
            return accessClock
        }

        private mutating func remove(_ request: ReviewImageRequest) -> ReviewImage? {
            guard let entry = entries.removeValue(forKey: request) else { return nil }
            cost -= entry.value.cost
            if let file = serverFiles.removeValue(forKey: request), serverKeys[file]?[request.maximumPixelSize] == request {
                serverKeys[file]?[request.maximumPixelSize] = nil
                if serverKeys[file]?.isEmpty == true { serverKeys[file] = nil }
            }
            if request.representation != .detail {
                let identity = RenditionIdentity(request)
                renditions[identity]?.remove(request)
                if renditions[identity]?.isEmpty == true {
                    renditions.removeValue(forKey: identity)
                }
            } else if request.inspectedDimensions != nil || request.requestsRemoteOriginal {
                let identity = RenditionIdentity(request)
                if inspections[identity] == request { inspections.removeValue(forKey: identity) }
            }
            return entry.value
        }
    }

    private static let signposter = OSSignposter(
        subsystem: "com.frame-review.media",
        category: "Preview"
    )
    private static let machineGridWorkerLimit = gridWorkerLimit(
        activeCores: ProcessInfo.processInfo.activeProcessorCount,
        physicalCores: cpuCount(named: "hw.physicalcpu"),
        performanceCores: cpuCount(named: "hw.perflevel0.physicalcpu")
    )

    static func gridWorkerLimit(activeCores: Int, physicalCores: Int?, performanceCores: Int?) -> Int {
        let usableCores = min(activeCores, physicalCores ?? activeCores)
        let availableForGrid = max(1, usableCores - 1)
        let performanceBudget = performanceCores.map { $0 + 1 } ?? availableForGrid
        // ImageIO throughput fell above nine concurrent grid decodes on the benchmark Mac.
        return min(9, availableForGrid, performanceBudget)
    }

    private static func cpuCount(named name: String) -> Int? {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &count, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size, count > 0
        else { return nil }
        return Int(count)
    }

    private let memoryLimit: Int
    private let disk: ReviewPreviewDiskCache?
    nonisolated var pendingServerWrites: Int { disk?.pendingCount ?? 0 }
    private let previewQueue = DispatchQueue(
        label: "com.frame-review.preview.foreground",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let gridQueue = DispatchQueue(
        label: "com.frame-review.preview.grid",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let prefetchQueue = DispatchQueue(
        label: "com.frame-review.preview.prefetch",
        qos: .utility,
        attributes: .concurrent
    )
    private let rawQueue = DispatchQueue(label: "com.frame-review.preview.raw", qos: .userInitiated)
    private let embeddedGridQueue = DispatchQueue(label: "com.frame-review.grid.embedded", qos: .userInitiated)
    private let rawRenderer = ReviewRAWRenderer()

    private var jobs: [ReviewImageRequest: Job] = [:]
    private nonisolated let memory = OSAllocatedUnfairLock(initialState: DecodedCache())
    private var clock: UInt64 = 0
    private var reservedCost = 0
    private var diskWriteCost = 0
    private var imageIOWorkers = 0
    private var gridWorkers = 0
    private var fitLookaheadWorkers = 0
    private var localGridWorkers = 0
    private var rawWorkers = 0
    private var memoryPressure = ReviewMemoryPressure.normal
    private var pressureWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var memoryPressureWaiterCount: Int { pressureWaiters.count }
    nonisolated var waitingDisplayCount: Int {
        memory.withLock { $0.waitingDisplays.values.reduce(0) { $0 + $1.count } }
    }

    public init(
        cacheDirectory: URL? = nil,
        memoryLimit: Int = 512 * 1024 * 1024,
        diskLimit: Int = 2 * 1024 * 1024 * 1024
    ) {
        self.memoryLimit = max(1, memoryLimit)
        disk = cacheDirectory.flatMap { directory in
            diskLimit > 0 ? ReviewPreviewDiskCache(directory: directory, limit: diskLimit) : nil
        }
    }

    /// A remote URL is a display identity. It must never reach a filesystem decoder.
    public typealias RemoteImageSource = @Sendable (ReviewImageRequest, ReviewImagePriority) async throws -> ReviewImage
    private nonisolated let remoteSource = OSAllocatedUnfairLock<RemoteImageSource?>(initialState: nil)

    public nonisolated func setRemoteImageSource(_ source: RemoteImageSource?) {
        clearServerImageReferences()
        remoteSource.withLock { $0 = source }
    }

    /// Only validated results from the active review reach this point. Deliver
    /// once, outside the cache lock, to blank views of the same file and revision.
    @MainActor public func rememberServerImage(_ image: ReviewImage, for request: ReviewImageRequest) {
        guard request.url.scheme == "slug" else { return }
        let file = RenditionIdentity(request)
        let displays = memory.withLock { cache in
            cache.remember(image, for: request)
            return cache.waitingDisplays[file]
        }
        guard let displays, request.representation == .thumbnail || request.representation.isFit else { return }
        // Focus can move without restarting a download. Read view state on
        // the main actor, outside the cache lock. Other tiles keep waiting.
        for (token, display) in displays {
            if request.representation.isFit && !display.canBorrowFit() { continue }
            let waiting = memory.withLock { cache in
                guard cache.waitingDisplays[file]?[token] != nil else { return false }
                cache.stopWaiting(token, for: file)
                return true
            }
            if waiting, display.size != request.serverPreviewSize { display.show(image) }
        }
    }

    /// A blank thumbnail just gained focus while its own load is pending.
    public nonisolated func peekFocusedThumbnail(for request: ReviewImageRequest) -> ReviewImage? {
        guard request.url.scheme == "slug", request.representation == .thumbnail else { return nil }
        return memory.withLock { $0.interimImage(for: request, includeFit: true) }
    }

    /// The quick image in Preview and the thumbnail views use the same path.
    /// Keep the original request and its priority, even when lending pixels.
    @MainActor public func displayImage(
        for request: ReviewImageRequest, priority: ReviewImagePriority,
        useLocalGridParallelism: Bool = false,
        canBorrowFit: @escaping @MainActor @Sendable () -> Bool = { false },
        showInterim: @escaping @MainActor @Sendable (ReviewImage) -> Void
    ) async throws -> ReviewImage {
        guard request.url.scheme == "slug", request.representation == .thumbnail, !priority.isSpeculative else {
            return try await image(for: request, priority: priority, useLocalGridParallelism: useLocalGridParallelism)
        }
        try Task.checkCancellation()
        let file = RenditionIdentity(request), token = UUID()
        let includeFit = canBorrowFit()
        let interim = memory.withLock { cache -> ReviewImage? in
            if cache.image(for: request) != nil { return nil }
            if let image = cache.interimImage(for: request, includeFit: includeFit) { return image }
            cache.waitingDisplays[file, default: [:]][token] = WaitingDisplay(
                size: request.serverPreviewSize, canBorrowFit: canBorrowFit, show: showInterim)
            return nil
        }
        if let interim { showInterim(interim) }
        defer { memory.withLock { $0.stopWaiting(token, for: file) } }
        return try await withTaskCancellationHandler {
            try await image(for: request, priority: priority)
        } onCancel: {
            self.memory.withLock { $0.stopWaiting(token, for: file) }
        }
    }

    public nonisolated func clearServerImageReferences() {
        memory.withLock { $0.clearServerReferences() }
    }

    public func image(
        for request: ReviewImageRequest,
        priority: ReviewImagePriority,
        useLocalGridParallelism: Bool = false,
        cacheResult: Bool = true
    ) async throws -> ReviewImage {
        try Task.checkCancellation()
        ReviewTrace.record("decode_requested", id: ReviewTrace.interaction, capture: request.url.lastPathComponent)
        if memoryPressure != .normal, priority.isSpeculative {
            throw CancellationError()
        }
        if request.url.scheme == "slug" {
            guard let source = remoteSource.withLock({ $0 }) else { throw RemoteError("Connection required.") }
            if !request.requestsRemoteOriginal {
                let image = try await source(request, priority)
                try Task.checkCancellation()
                return image
            }
            guard !priority.isSpeculative else { throw CancellationError() }
            let generation = memory.withLock { $0.serverGeneration }
            let image = try await source(request, priority)
            try Task.checkCancellation()
            guard memory.withLock({ $0.serverGeneration == generation }) else { throw CancellationError() }
            if cacheResult, image.isNativeResolution, memoryPressure == .normal, peekCachedImage(for: request) == nil {
                cacheDecoded(image, for: request, serverGeneration: generation)
            }
            return image
        }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        FitDecodeProfile.record(.submitted, request, count: priority.rawValue)
        #endif
        if let cached = peekCachedImage(for: request) {
            #if FRAME_REVIEW_PROFILE_PREVIEW
            FitDecodeProfile.record(.memoryHit, request, count: priority.rawValue)
            #endif
            return cached
        }
        guard request.reservation <= memoryLimit else {
            throw ReviewMediaError.imageExceedsBudget
        }

        let subscriberID = UUID()
        let localVisibleThumbnail = useLocalGridParallelism && priority == .visible && request.representation == .thumbnail
        let image: ReviewImage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let subscriber = Subscriber(
                    traceID: ReviewTrace.interaction,
                    priority: priority,
                    useLocalGridParallelism: localVisibleThumbnail,
                    cacheResult: cacheResult,
                    continuation: continuation
                )
                if var job = jobs[request] {
                    #if FRAME_REVIEW_PROFILE_PREVIEW
                    // 0 is an ordinary join, 1 an in-queue promotion, 2 joins a running worker.
                    let transition = job.worker != nil ? 2 : (job.priority.map { priority > $0 } == true ? 1 : 0)
                    FitDecodeProfile.record(.joined, request, count: transition)
                    #endif
                    job.subscribers[subscriberID] = subscriber
                    job.decodeInterest?.withLock { $0 = true }
                    jobs[request] = job
                } else {
                    jobs[request] = Job(
                        sequence: tick(),
                        lane: request.isRAW && request.representation == .detail ? .raw : .imageIO,
                        subscribers: [subscriberID: subscriber]
                    )
                }
                schedule()
            }
        } onCancel: {
            Task { await self.cancel(for: request, subscriberID: subscriberID) }
        }
        try Task.checkCancellation()
        return image
    }

    /// A command claiming a one-use sample should get a foreground slot even when
    /// neighboring photos are still queued. Keep the existing decode and continuation.
    public func prioritizeSample(for request: ReviewImageRequest) {
        guard var job = jobs[request] else { return }
        for (id, subscriber) in job.subscribers where !subscriber.cacheResult && subscriber.priority == .prefetch {
            job.subscribers[id]?.priority = .preview
        }
        jobs[request] = job
        if job.worker == nil { schedule() }
    }

    /// Returns the exact decoded image from memory without scheduling any work.
    public nonisolated func peekCachedImage(for request: ReviewImageRequest) -> ReviewImage? {
        memory.withLock { $0.image(for: request) }
    }

    /// Returns the source-sized detail request while its decoded pixels are still in memory.
    public nonisolated func peekCachedInspectionRequest(for request: ReviewImageRequest) -> ReviewImageRequest? {
        guard request.representation == .detail else { return nil }
        return memory.withLock { $0.inspections[RenditionIdentity(request, primaryOnly: true)] }
    }

    /// Returns an exact grid image or a sufficiently sized primary HEIF rendition from memory.
    public nonisolated func peekCachedGridThumbnail(for request: ReviewImageRequest) -> ReviewImage? {
        memory.withLock { $0.gridThumbnail(for: request) }
    }

    /// Returns the largest decoded thumbnail for the same file revision without scheduling any work.
    public nonisolated func peekCachedThumbnail(for request: ReviewImageRequest) -> ReviewImage? {
        memory.withLock { $0.thumbnail(for: request) }
    }

    /// Loads a provisional photo from the JPEG's existing thumbnail, without decoding its primary image.
    public nonisolated func embeddedGridThumbnail(for request: ReviewImageRequest) async -> ReviewImage? {
        guard request.representation == .thumbnail, !request.isRAW, request.url.isFileURL,
              JPEGXMPLayout.hasJPEGExtension(request.url), !Task.isCancelled
        else { return nil }

        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let result: ReviewImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                embeddedGridQueue.async {
                    let image = autoreleasepool {
                        cancelled.withLock { $0 } ? nil : Self.decodeEmbeddedGridThumbnail(request)
                    }
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        return Task.isCancelled ? nil : result
    }

    /// Moves decoded thumbnail and Fit pixels to the current revision of the published metadata edit.
    public nonisolated func promoteCachedRenditions(from staged: StagedMetadataEmbedding, to published: PhotoFile) {
        guard staged.original.revision != published.revision, staged.matches(published), published.isCurrent() else { return }
        memory.withLock { $0.promoteRenditions(from: staged.original, to: published) }
    }

    public func discardDecodedImages() {
        let discarded = memory.withLock { cache in
            let entries = cache.entries
            cache = DecodedCache()
            return entries
        }
        withExtendedLifetime(discarded) {}
    }

    /// A visible inspector can wait for capacity without keeping a decode or polling timer alive.
    /// If its view disappears, task cancellation ends the stream iteration and drops the waiter.
    public func waitForMemoryPressureRelief() async {
        guard memoryPressure != .normal, !Task.isCancelled else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        pressureWaiters[id] = continuation
        defer { pressureWaiters[id] = nil }
        for await _ in stream {}
    }

    /// Displayed images have their own strong references. Pressure removes cache ownership and
    /// speculative subscribers while preserving visible and foreground requests and decode capacity.
    public func handleMemoryPressure(_ pressure: ReviewMemoryPressure) {
        memoryPressure = pressure
        guard pressure != .normal else {
            for continuation in pressureWaiters.values { continuation.finish() }
            schedule()
            return
        }
        let speculative = jobs.flatMap { request, job in
            job.subscribers.compactMap { id, subscriber in
                subscriber.priority.isSpeculative ? (request, id) : nil
            }
        }
        for (request, id) in speculative { cancel(for: request, subscriberID: id) }
        let budget = decodedBudget
        let discarded = memory.withLock { $0.evict(to: budget) }
        withExtendedLifetime(discarded) {}
    }

    private func cancel(for request: ReviewImageRequest, subscriberID: UUID) {
        guard var job = jobs[request],
              let subscriber = job.subscribers.removeValue(forKey: subscriberID)
        else { return }

        #if FRAME_REVIEW_PROFILE_PREVIEW
        FitDecodeProfile.record(.cancelled, request, count: subscriber.priority.rawValue)
        #endif
        if job.subscribers.isEmpty { job.decodeInterest?.withLock { $0 = false } }
        if job.subscribers.isEmpty && job.worker == nil {
            jobs.removeValue(forKey: request)
        } else {
            jobs[request] = job
        }
        subscriber.continuation.resume(throwing: CancellationError())
        schedule()
    }

    private func tick() -> UInt64 {
        clock &+= 1
        return clock
    }

    private func schedule() {
        typealias Candidate = (request: ReviewImageRequest, sequence: UInt64, priority: ReviewImagePriority)
        var queued: [Candidate] = jobs.compactMap { request, job in
            guard job.worker == nil, let priority = job.priority else { return nil }
            return (request, job.sequence, priority)
        }
        queued.sort { lhs, rhs in
            if lhs.priority == rhs.priority { return lhs.sequence < rhs.sequence }
            return lhs.priority > rhs.priority
        }

        for (request, _, priority) in queued {
            if memoryPressure != .normal, priority.isSpeculative { continue }
            guard var job = jobs[request] else { continue }
            let useLocalGridParallelism = priority == .visible && job.subscribers.values.contains(where: \.useLocalGridParallelism)
            guard canStart(lane: job.lane, priority: priority, useLocalGridParallelism: useLocalGridParallelism),
                  request.reservation <= memoryLimit - reservedCost - diskWriteCost
            else { continue }

            evictDecodedImages(toFit: request.reservation)
            reservedCost += request.reservation
            let worker = UUID()
            let decodeInterest = job.lane == .rawPreviewFallback || priority.isSpeculative
                || (priority == .visible && request.representation == .thumbnail)
                ? OSAllocatedUnfairLock(initialState: true) : nil
            job.worker = worker
            job.decodeInterest = decodeInterest
            jobs[request] = job

            let queue: DispatchQueue
            switch job.lane {
            case .raw, .rawPreviewFallback:
                rawWorkers += 1
                queue = rawQueue
            case .imageIO:
                imageIOWorkers += 1
                if priority < .preview {
                    gridWorkers += 1
                }
                if priority == .previewFitLookahead { fitLookaheadWorkers += 1 }
                if useLocalGridParallelism { localGridWorkers += 1 }
                switch priority {
                case .preview: queue = previewQueue
                case .visible: queue = gridQueue
                case .prefetch, .previewLookahead, .previewFitLookahead: queue = prefetchQueue
                }
            }

            let lane = job.lane
            let traceIDs = ReviewTrace.isEnabled ? Set(job.subscribers.values.map(\.traceID)) : []
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let scheduledAt = FitDecodeProfile.start(request)
            FitDecodeProfile.record(.admitted, request, count: priority.rawValue)
            #endif
            queue.async { [disk, rawRenderer] in
                for id in traceIDs { ReviewTrace.record("decode_started", id: id, capture: request.url.lastPathComponent) }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                let startedAt = FitDecodeProfile.start(request)
                FitDecodeProfile.record(.workerStarted, request, startedAt: scheduledAt, count: priority.rawValue)
                #endif
                let result: DecodeResult? = if decodeInterest?.withLock({ $0 }) == false {
                    nil
                } else {
                    autoreleasepool {
                        Self.decode(request, lane: lane, disk: disk, rawRenderer: rawRenderer) {
                            decodeInterest?.withLock { $0 } != false
                        }
                    }
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                FitDecodeProfile.record(.workerReturned, request, startedAt: startedAt, count: priority.rawValue)
                #endif
                for id in traceIDs { ReviewTrace.record("decode_returned", id: id, capture: request.url.lastPathComponent) }
                Task {
                    await self.finish(
                        result, for: request, worker: worker, lane: lane, priority: priority,
                        usedLocalGridParallelism: useLocalGridParallelism
                    )
                }
            }
        }
    }

    private func canStart(lane: Lane, priority: ReviewImagePriority, useLocalGridParallelism: Bool) -> Bool {
        switch lane {
        case .raw, .rawPreviewFallback:
            rawWorkers < 1
        case .imageIO:
            Self.canStartImageIO(
                priority, activeWorkers: imageIOWorkers, gridWorkers: gridWorkers,
                gridWorkerLimit: Self.machineGridWorkerLimit, useLocalGridParallelism: useLocalGridParallelism,
                hasActiveLocalGridWork: localGridWorkers > 0, fitLookaheadWorkers: fitLookaheadWorkers
            )
        }
    }

    static func canStartImageIO(
        _ priority: ReviewImagePriority, activeWorkers: Int, gridWorkers: Int, gridWorkerLimit: Int,
        useLocalGridParallelism: Bool = false, hasActiveLocalGridWork: Bool = false, fitLookaheadWorkers: Int = 0
    ) -> Bool {
        let useMachineLimit = (priority == .visible && useLocalGridParallelism) ||
            (priority == .preview && hasActiveLocalGridWork)
        let limit = useMachineLimit ? gridWorkerLimit : min(3, gridWorkerLimit)
        // Keep one more ImageIO slot than the grid can occupy so Preview can start.
        guard activeWorkers < limit + 1 else { return false }
        switch priority {
        case .preview: return activeWorkers - gridWorkers < 3
        case .visible: return gridWorkers < limit
        case .previewFitLookahead: return gridWorkers < limit && fitLookaheadWorkers < previewFitLookaheadWorkerLimit
        case .prefetch, .previewLookahead: return gridWorkers < 1
        }
    }

    private func finish(
        _ result: DecodeResult?,
        for request: ReviewImageRequest,
        worker: UUID,
        lane: Lane,
        priority: ReviewImagePriority,
        usedLocalGridParallelism: Bool
    ) {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        FitDecodeProfile.record(.actorFinished, request, count: jobs[request]?.subscribers.count ?? 0)
        #endif
        reservedCost -= request.reservation
        switch lane {
        case .raw, .rawPreviewFallback:
            rawWorkers -= 1
        case .imageIO:
            imageIOWorkers -= 1
            if priority < .preview {
                gridWorkers -= 1
            }
            if priority == .previewFitLookahead { fitLookaheadWorkers -= 1 }
            if usedLocalGridParallelism { localGridWorkers -= 1 }
        }
        defer { schedule() }

        guard var job = jobs.removeValue(forKey: request), job.worker == worker,
              !job.subscribers.isEmpty
        else { return }
        guard let result else {
            // A subscriber rejoined after the worker skipped the abandoned decode.
            job.worker = nil
            job.decodeInterest = nil
            jobs[request] = job
            return
        }

        switch result {
        case let .continueIn(nextLane):
            job.lane = nextLane
            job.worker = nil
            job.decodeInterest = nil
            jobs[request] = job
        case let .failed(error):
            for subscriber in job.subscribers.values {
                subscriber.continuation.resume(throwing: error)
            }
        case let .image(value, fromDisk):
            guard value.cost <= memoryLimit - reservedCost - diskWriteCost else {
                for subscriber in job.subscribers.values {
                    subscriber.continuation.resume(throwing: ReviewMediaError.imageExceedsBudget)
                }
                return
            }
            // A one-use analysis sample can share a decode with a viewer. Only keep
            // the pixels if at least one remaining subscriber needs the rendition cached.
            let cacheResult = job.subscribers.values.contains(where: \.cacheResult)
            if cacheResult { cacheDecoded(value, for: request) }
            for subscriber in job.subscribers.values {
                subscriber.continuation.resume(returning: value)
            }
            if cacheResult && !fromDisk {
                let preparesFit = priority == .previewFitLookahead || job.subscribers.values.contains {
                    $0.priority == .previewFitLookahead
                }
                persist(value, for: request, preparesFit: preparesFit)
            }
        }
    }

    private var decodedBudget: Int {
        let available = memoryLimit - reservedCost - diskWriteCost
        switch memoryPressure {
        case .normal: return available
        case .warning: return min(available, memoryLimit / 4)
        case .critical: return 0
        }
    }

    /// A visible view can still use pixels that the cache cannot afford to keep.
    private func cacheDecoded(_ image: ReviewImage, for request: ReviewImageRequest, serverGeneration: UUID? = nil) {
        let budget = decodedBudget
        guard image.cost <= budget else { return }
        let evicted = memory.withLock { cache -> [ReviewImage] in
            if let serverGeneration, cache.serverGeneration != serverGeneration { return [] }
            let removed = cache.evict(to: budget - image.cost)
            cache.insert(image, for: request)
            return removed
        }
        withExtendedLifetime(evicted) {}
    }

    private func evictDecodedImages(toFit cost: Int) {
        let target = memoryLimit - reservedCost - diskWriteCost - cost
        let evicted = memory.withLock { $0.evict(to: target) }
        // Releasing bitmap storage can take longer than removing its cache entry.
        withExtendedLifetime(evicted) {}
    }

    private func persist(_ value: ReviewImage, for request: ReviewImageRequest, preparesFit: Bool) {
        // A disposable cache must never back-pressure review or retain a write backlog.
        guard let disk, !value.skipsDiskCache, memoryPressure == .normal, diskWriteCost == 0,
              request.representation != .detail,
              value.cost <= memoryLimit - reservedCost - memory.withLock({ $0.cost })
        else { return }

        let usePreparedFit = preparesFit && request.supportsPreparedFit
            && ReviewPreviewDiskCache.supportsUncompressedTIFF(value.image)
            && value.cost <= request.reservation / 2
        let format: ReviewPreviewDiskCache.Format = usePreparedFit ? .tiff : .png
        guard usePreparedFit || value.cost <= 16 * 1024 * 1024 else { return }
        diskWriteCost = value.cost
        disk.write(value, for: request, format: format) {
            Task { await self.didPersist() }
        }
    }

    private func didPersist() {
        diskWriteCost = 0
        schedule()
    }

    private static func decodeEmbeddedGridThumbnail(_ request: ReviewImageRequest) -> ReviewImage? {
        let readOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, readOptions),
              let type = CGImageSourceGetType(source), CFEqual(type, UTType.jpeg.identifier as CFString),
              CGImageSourceGetCount(source) > 0
        else { return nil }

        let index = CGImageSourceGetPrimaryImageIndex(source)
        let pixelLimit = min(192, request.maximumPixelSize)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              image.width > 0, image.height > 0, max(image.width, image.height) <= pixelLimit,
              image.bitsPerComponent <= 8,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, index, readOptions) as? [CFString: Any],
              (properties[kCGImagePropertyDepth] as? Int ?? 8) <= 8,
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { return nil }

        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotates = (5...8).contains(orientation)
        let expectedAspect = rotates ? Double(height) / Double(width) : Double(width) / Double(height)
        let embeddedAspect = Double(image.width) / Double(image.height)
        // Some embedded thumbnails describe a different crop than the primary image.
        guard abs(embeddedAspect / expectedAspect - 1) <= 0.05 else { return nil }
        return ReviewImage(image: image, source: .raster)
    }

    fileprivate static func hasJPEGStart(at url: URL) -> Bool? {
        CaptureMetadataFile.readFile(url) { file in
            try file.read(0..<3).elementsEqual([0xff, 0xd8, 0xff])
        }
    }

    private static func supportsRawPreviewFallback(_ url: URL) -> Bool {
        LeafMOSPreview.supports(url) || RawPreviewService.supports(url)
    }

    private static func decode(
        _ request: ReviewImageRequest,
        lane: Lane,
        disk: ReviewPreviewDiskCache?,
        rawRenderer: ReviewRAWRenderer,
        interested: () -> Bool
    ) -> DecodeResult {
        let interval = signposter.beginInterval("Decode preview", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Decode preview", interval) }

        switch lane {
        case .imageIO:
            let provenance: ReviewImageSource = request.isRAW ? .embeddedRAW : .raster
            if request.representation != .detail, let cached = disk?.image(for: request, source: provenance) {
                return .image(cached, fromDisk: true)
            }
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let startedAt = FitDecodeProfile.start(request)
            defer { FitDecodeProfile.record(.sourceDecode, request, startedAt: startedAt, count: 0) }
            #endif
            if let image = CameraPreview.image(for: request, interested: interested) {
                return .image(ReviewImage(decoded: image, for: request, source: provenance), fromDisk: false)
            }
            guard interested() else { return .failed(.imageUnavailable) }
            var camera: SonyHIF?
            var hif: PhotoFile?
            if !request.isRAW, request.url.pathExtension.lowercased() == "hif" {
                guard let file = PhotoFile(url: request.url, kind: .raster), file.revision == request.revision,
                      let handle = try? FileHandle(forReadingFrom: file.url) else { return .failed(.imageUnavailable) }
                hif = file
                camera = SonyHIF(HeaderInput(file: handle, length: UInt64(file.bytes)))
                guard interested() else { return .failed(.imageUnavailable) }
            }
            if let camera, request.representation != .detail {
                // Below 320 pixels ImageIO can switch to a differently framed
                // Sony thumbnail. Scale the same picture used by larger tiles.
                let size = request.decodePixelSize
                let limit = max(ServerPreviewSize.smallThumbnail.rawValue, size)
                if let image = camera.embedded(maximum: limit) {
                    guard let tile = size < limit ? reduce(image, to: size) : image, hif?.isCurrent() == true
                    else { return .failed(.imageUnavailable) }
                    return .image(ReviewImage(decoded: tile, for: request, source: .raster), fromDisk: false)
                }
            }
            guard let source = camera?.source ?? CGImageSourceCreateWithURL(
                request.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary
            ), CGImageSourceGetCount(source) > 0 else {
                if request.isRAW, request.representation != .detail, supportsRawPreviewFallback(request.url) {
                    return .continueIn(request.representation.isFit ? .raw : .rawPreviewFallback)
                }
                return .failed(.imageUnavailable)
            }

            let index = CGImageSourceGetPrimaryImageIndex(source)
            let nativeDimensions = request.representation == .detail
                ? ReviewPixelDimensions(source: source, index: index) : nil
            if let inspected = request.inspectedDimensions, nativeDimensions != inspected {
                return .failed(.imageUnavailable)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: !request.isRAW,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: request.decodePixelSize
            ]
            if let decoded = CGImageSourceCreateThumbnailAtIndex(
                source, index, options as CFDictionary
            ) {
                guard hif?.isCurrent() != false else { return .failed(.imageUnavailable) }
                var image = decoded
                var highDepthJPEG = false
                if request.representation != .detail, !request.isRAW, decoded.bitsPerComponent > 8,
                   JPEGXMPLayout.hasJPEGExtension(request.url) {
                    guard let file = PhotoFile(url: request.url, kind: .raster), file.revision == request.revision else {
                        return .failed(.imageUnavailable)
                    }
                    // ImageIO can identify its high-depth JPEG decode as HEIC and ignore orientation
                    // until it reads the source properties. Detail already reads those properties.
                    highDepthJPEG = hasJPEGStart(at: request.url) == true
                    if highDepthJPEG, interested(), decoded.bytesPerRow * decoded.height <= request.reservation,
                       let properties = CGImageSourceCopyPropertiesAtIndex(
                           source, index, [kCGImageSourceShouldCache: false] as CFDictionary
                       ) as? [CFString: Any],
                       let orientation = properties[kCGImagePropertyOrientation] as? Int, (2...8).contains(orientation),
                       let retry = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
                       retry.bytesPerRow * retry.height <= request.reservation,
                       retry.bitsPerComponent == decoded.bitsPerComponent, retry.bitsPerPixel == decoded.bitsPerPixel,
                       let colorSpace = decoded.colorSpace, let retryColorSpace = retry.colorSpace,
                       CFEqual(colorSpace, retryColorSpace) {
                        image = retry
                    }
                    guard file.isCurrent() else { return .failed(.imageUnavailable) }
                }
                let isNative = !request.isRAW && nativeDimensions?.matches(image) == true
                return .image(ReviewImage(decoded: image, for: request, source: provenance,
                                          isNativeResolution: isNative, skipsDiskCache: highDepthJPEG), fromDisk: false)
            }
            if request.isRAW {
                if request.representation.isFit { return .continueIn(.raw) }
                if request.representation != .detail, supportsRawPreviewFallback(request.url) {
                    return .continueIn(.rawPreviewFallback)
                }
                return .failed(.embeddedPreviewUnavailable)
            }
            return .failed(.imageUnavailable)
        case .rawPreviewFallback:
            guard let source = PhotoFile(url: request.url, kind: .raw), source.revision == request.revision else {
                return .failed(.imageUnavailable)
            }
            let isLeafMOS = LeafMOSPreview.supports(request.url)
            let decoderBuild = isLeafMOS ? LeafMOSPreview.decoderBuild : RawPreviewService.decoderBuild
            if let cached = disk?.image(for: request, source: .embeddedRAW, decoderBuild: decoderBuild) {
                return source.isCurrent() ? .image(cached, fromDisk: true) : .failed(.imageUnavailable)
            }
            guard interested(), !Task.isCancelled else { return .failed(.embeddedPreviewUnavailable) }
            let image: CGImage?
            if isLeafMOS, let preview = LeafMOSPreview.read(source.url) {
                image = rawRenderer.embeddedPreview(preview.jpeg, orientation: preview.orientation, for: request,
                                                    expectedDimensions: LeafMOSPreview.previewDimensions)
            } else if !isLeafMOS, let preview = RawPreviewService.read(source, preview: true, interested: interested),
                      let jpeg = preview.jpeg {
                image = rawRenderer.embeddedPreview(jpeg, orientation: preview.orientation, for: request)
            } else {
                image = nil
            }
            if let image, source.isCurrent() {
                return .image(ReviewImage(image: image, source: .embeddedRAW, decoderBuild: decoderBuild), fromDisk: false)
            }
            return .failed(.embeddedPreviewUnavailable)
        case .raw:
            if request.representation != .detail, let cached = disk?.image(for: request, source: .renderedRAW) {
                return .image(cached, fromDisk: true)
            }
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let startedAt = FitDecodeProfile.start(request)
            defer { FitDecodeProfile.record(.sourceDecode, request, startedAt: startedAt, count: 1) }
            #endif
            do {
                return .image(try rawRenderer.image(for: request), fromDisk: false)
            } catch {
                if request.representation.isFit && supportsRawPreviewFallback(request.url) {
                    return .continueIn(.rawPreviewFallback)
                }
                return .failed(error)
            }
        }
    }
}

private final class ReviewRAWRenderer: @unchecked Sendable {
    // The renderer is only called by MediaPipeline's serial RAW queue.
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    func embeddedPreview(
        _ data: Data, orientation: Int?, for request: ReviewImageRequest,
        expectedDimensions: (width: Int, height: Int)? = nil
    ) -> CGImage? {
        RawPreviewService.decodeJPEG(
            data, fallbackOrientation: orientation, maximumPixelSize: request.decodePixelSize,
            expectedDimensions: expectedDimensions, context: context
        )
    }

    func image(for request: ReviewImageRequest) throws(ReviewMediaError) -> ReviewImage {
        guard let filter = CIRAWFilter(imageURL: request.url) else { throw .rawRenderUnavailable }
        let nativeSize = filter.nativeSize
        let nativeSide = max(nativeSize.width, nativeSize.height)
        guard nativeSide.isFinite && nativeSide > 0 else { throw .rawRenderUnavailable }
        let nativeDimensions = ReviewPixelDimensions(size: nativeSize)
        if let inspected = request.inspectedDimensions,
           nativeDimensions.map({ $0.reservation <= inspected.reservation }) != true {
            throw .imageExceedsBudget
        }
        let pixelSize = CGFloat(request.decodePixelSize)

        filter.scaleFactor = Float(min(1, pixelSize / nativeSide))
        filter.isDraftModeEnabled = request.representation != .detail
        guard var output = filter.outputImage, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              !output.extent.isEmpty, !output.extent.isInfinite
        else { throw .rawRenderUnavailable }

        // The RAW decoder may round the dimensions; the final render stays inside the budget.
        let side = max(output.extent.width, output.extent.height)
        if side > pixelSize {
            let scale = pixelSize / side
            output = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let bounds = CGRect(
            x: output.extent.minX,
            y: output.extent.minY,
            width: min(pixelSize, floor(output.extent.width)),
            height: min(pixelSize, floor(output.extent.height))
        )
        if let inspected = request.inspectedDimensions,
           ReviewPixelDimensions(size: bounds.size).map({ $0.reservation <= inspected.reservation }) != true {
            throw .imageExceedsBudget
        }
        guard !bounds.isEmpty else { throw .rawRenderUnavailable }
        // A detail render must own its pixels before it leaves the RAW queue.
        // Core Image can otherwise reopen a temporary original after cleanup.
        let rendered = if request.representation == .detail {
            context.createCGImage(output, from: bounds, format: .RGBA8, colorSpace: colorSpace, deferred: false)
        } else {
            context.createCGImage(output, from: bounds, format: .RGBA8, colorSpace: colorSpace)
        }
        guard let image = rendered else { throw .rawRenderUnavailable }
        let isNative = request.representation == .detail && nativeDimensions?.matches(image) == true
        return ReviewImage(decoded: image, for: request, source: .renderedRAW, isNativeResolution: isNative)
    }
}

private final class ReviewPreviewDiskCache: @unchecked Sendable {
    enum Format: String { case png, tiff, slug }

    private struct Entry {
        let bytes: Int
        let modified: Date
    }

    private static let prefix = "frame-preview-v1-"
    private let directory: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "com.frame-review.preview.disk", qos: .utility)
    // Retain at most one wire frame's worth of compressed data, even when
    // inventory or eviction is slow. Reads can use it until atomic publication.
    private let pending = OSAllocatedUnfairLock(initialState: [(path: URL, data: Data)]())
    var pendingCount: Int { pending.withLock { $0.count } }

    // Accessed only on the disk queue.
    private var inventory: [URL: Entry]?
    private var totalBytes = 0

    init(directory: URL, limit: Int) {
        self.directory = directory
        self.limit = limit
    }

    func image(for request: ReviewImageRequest, source: ReviewImageSource, decoderBuild: String? = nil) -> ReviewImage? {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let startedAt = FitDecodeProfile.start(request)
        var found = false
        defer { FitDecodeProfile.record(.diskRead, request, startedAt: startedAt, count: found ? 1 : 0) }
        #endif
        let formats: [Format] = request.supportsPreparedFit ? [.tiff, .png] : [.png]
        for format in formats {
            let path = fileURL(for: request, source: source, decoderBuild: decoderBuild, format: format)
            if let bitmap = read(path, format: format, for: request, source: source, decoderBuild: decoderBuild) {
                #if FRAME_REVIEW_PROFILE_PREVIEW
                found = true
                #endif
                return bitmap
            }
        }
        return nil
    }

    private func read(_ path: URL, format: Format, for request: ReviewImageRequest, source: ReviewImageSource,
                      decoderBuild: String?) -> ReviewImage? {
        // A cold or evicted cache entry is an ordinary miss. Read it before asking
        // ImageIO to decode so missing files don't produce decoder errors. Keeping
        // the data also lets an in-flight decode survive eviction of its path.
        guard let data = try? Data(contentsOf: path, options: .mappedIfSafe),
              let decoder = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ), let properties = CGImageSourceCopyPropertiesAtIndex(decoder, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, max(width, height) <= request.maximumPixelSize,
              let image = CGImageSourceCreateImageAtIndex(
                decoder, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              )
        else { return nil }
        if format == .tiff {
            guard Self.supportsUncompressedTIFF(image), image.bytesPerRow * image.height <= request.reservation / 2 else {
                return nil
            }
            return ReviewImage(image: image, source: source, decoderBuild: decoderBuild)
        }
        // Old PNG renditions can contain the untransformed extended-precision JPEG.
        if source == .raster, image.bitsPerComponent > 8, JPEGXMPLayout.hasJPEGExtension(request.url),
           MediaPipeline.hasJPEGStart(at: request.url) != false {
            return nil
        }

        // ImageIO may leave a disk PNG lazy. Let the worker decode its pixels before
        // the Fit image can reach Core Animation. Budget for both pixel buffers.
        if request.representation.isFit,
           let type = CGImageSourceGetType(decoder), CFEqual(type, UTType.png.identifier as CFString),
           let bitmap = Self.materializedBitmap(image, maximumBytes: min(16 * 1024 * 1024, request.reservation / 2)) {
            return ReviewImage(image: bitmap, source: source, decoderBuild: decoderBuild)
        }
        return ReviewImage(image: image, source: source, decoderBuild: decoderBuild)
    }

    static func supportsUncompressedTIFF(_ image: CGImage) -> Bool {
        !image.isMask && image.bitsPerComponent == 8 && (24...32).contains(image.bitsPerPixel)
            && image.contentHeadroom == 1
    }

    private static func materializedBitmap(_ image: CGImage, maximumBytes: Int) -> CGImage? {
        // Copy the decoded provider, rather than resampling into a different color or alpha format.
        let (size, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        guard !image.isMask, !overflow, size > 0, size <= maximumBytes,
              let colorSpace = image.colorSpace, let bytes = image.dataProvider?.data,
              CFDataGetLength(bytes) == size, let provider = CGDataProvider(data: bytes),
              let bitmap = CGImage(
                width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
                bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: colorSpace,
                bitmapInfo: image.bitmapInfo, provider: provider, decode: image.decode,
                shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent
              ),
              bitmap.contentHeadroom == image.contentHeadroom,
              bitmap.contentAverageLightLevel == image.contentAverageLightLevel
        else { return nil }
        return bitmap
    }

    func write(
        _ image: ReviewImage,
        for request: ReviewImageRequest,
        format: Format,
        finished: @escaping @Sendable () -> Void
    ) {
        queue.async {
            defer { finished() }
            autoreleasepool {
                self.writeImpl(image, for: request, format: format)
            }
        }
    }

    private func writeImpl(_ image: ReviewImage, for request: ReviewImageRequest, format: Format) {
        let path = fileURL(for: request, source: image.source, decoderBuild: image.decoderBuild, format: format)
        let data = NSMutableData()
        let type: UTType = format == .tiff ? .tiff : .png
        guard let encoder = CGImageDestinationCreateWithData(
            data, type.identifier as CFString, 1, nil
        ) else { return }
        // Browsing Fit is already oriented and ready to display. An uncompressed SDR preview avoids
        // paying the camera JPEG or PNG decode cost again on a disk hit.
        let properties = format == .tiff
            ? [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]] as CFDictionary : nil
        CGImageDestinationAddImage(encoder, image.image, properties)
        guard CGImageDestinationFinalize(encoder), data.length <= limit else { return }

        store(data as Data, at: path)
    }

    func forgetServer(_ prefix: String) throws {
        try queue.sync {
            let manager = FileManager.default
            let files: [URL]
            do { files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) }
            catch CocoaError.fileReadNoSuchFile { return }
            for url in files where url.pathExtension == "slug" && url.lastPathComponent.hasPrefix(Self.prefix) {
                let stem = url.deletingPathExtension().lastPathComponent.dropFirst(Self.prefix.count)
                // Old, one-way hashes carry no account information. Retire only
                // that legacy remote cache format, never local photos or pixels.
                let legacy = stem.count == 64 && stem.allSatisfy(\.isHexDigit)
                guard legacy || stem.hasPrefix(prefix),
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                try manager.removeItem(at: url)
                totalBytes -= inventory?.removeValue(forKey: url)?.bytes ?? 0
            }
        }
    }

    private func remotePath(key: String, prefix: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(Self.prefix + prefix + hash + ".slug")
    }

    func remoteData(key: String, prefix: String) -> Data? {
        let path = remotePath(key: key, prefix: prefix)
        if let data = pending.withLock({ $0.last { $0.path == path }?.data }) { return data }
        guard let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= SlugWire.maxFrame else { return nil }
        return try? Data(contentsOf: path)
    }

    func writeRemote(_ data: Data, key: String, prefix: String) {
        let path = remotePath(key: key, prefix: prefix)
        pending.withLock { writes in
            guard writes.count < 32,
                  writes.reduce(data.count, { $0 + $1.data.count }) <= min(limit, SlugWire.maxFrame) else { return }
            writes.append((path, data))
            // Use the same FIFO as local writes and forgetting an account.
            queue.async {
                self.store(data, at: path)
                self.pending.withLock { _ = $0.removeFirst() }
            }
        }
    }

    private func store(_ data: Data, at path: URL) {
        let manager = FileManager.default
        guard (try? manager.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return }
        if inventory == nil { loadInventory(manager) }
        let replacedBytes = inventory?[path]?.bytes ?? 0
        if totalBytes - replacedBytes + data.count > limit {
            let oldestFirst = inventory?.sorted { $0.value.modified < $1.value.modified } ?? []
            for (oldPath, entry) in oldestFirst where oldPath != path {
                do {
                    try manager.removeItem(at: oldPath)
                } catch {
                    if manager.fileExists(atPath: oldPath.path) { continue }
                }
                inventory?.removeValue(forKey: oldPath)
                totalBytes -= entry.bytes
                if totalBytes - replacedBytes + data.count <= limit { break }
            }
        }
        guard totalBytes - replacedBytes + data.count <= limit else { return }
        do {
            try data.write(to: path, options: .atomic)
            inventory?[path] = Entry(bytes: data.count, modified: Date())
            totalBytes = totalBytes - replacedBytes + data.count
        } catch {
            // The source remains available on a cache failure.
        }
    }

    private func loadInventory(_ manager: FileManager) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )) ?? []
        inventory = [:]
        for url in urls where url.lastPathComponent.hasPrefix(Self.prefix) && Format(rawValue: url.pathExtension) != nil {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            inventory?[url] = Entry(bytes: size, modified: values.contentModificationDate ?? .distantPast)
            totalBytes += size
        }
    }

    private func fileURL(for request: ReviewImageRequest, source: ReviewImageSource, decoderBuild: String?,
                         format: Format) -> URL {
        var fields = [
            request.url.path, request.revision, request.representation.rawValue,
            String(request.maximumPixelSize), source.rawValue, ProcessInfo.processInfo.operatingSystemVersionString
        ]
        if request.representation == .thumbnail || (request.isRAW && request.url.pathExtension.lowercased() == "rw2") {
            fields.append("camera-1")
        }
        if request.url.pathExtension.lowercased() == "hif" { fields.append("sony-range-1") }
        if let decoderBuild { fields.append(decoderBuild) }
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(Self.prefix + hex + "." + format.rawValue)
    }
}

extension MediaPipeline {
    private func accountPrefix(_ namespace: String) -> String {
        let account = namespace.prefix { $0 != "|" }
        return SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined() + "-"
    }

    public func forgetServerCache(peer: String) throws {
        let prefix = accountPrefix(peer)
        try disk?.forgetServer(prefix)
        memory.withLock { $0.forgetServer(prefix) }
    }

    func serverListing(for key: String) -> RemoteFolder? {
        guard let data = disk?.remoteData(key: "folder-" + key, prefix: accountPrefix(key)) else { return nil }
        return try? JSONDecoder().decode(RemoteFolder.self, from: data)
    }

    func storeServerListing(_ folder: RemoteFolder, key: String) {
        guard let disk, let data = try? JSONEncoder().encode(folder) else { return }
        disk.writeRemote(data, key: "folder-" + key, prefix: accountPrefix(key))
    }

    /// Use the local header, orientation, RAW rendering and memory reservations.
    /// The temporary path must never become a reusable image cache key.
    public func inspectDownloadedImage(at url: URL, kind: PhotoFile.Kind,
                                       priority: ReviewImagePriority) async throws -> ReviewImage {
        try Task.checkCancellation()
        guard url.isFileURL, kind.isImage, let file = PhotoFile(url: url, kind: kind) else {
            throw ReviewMediaError.imageUnavailable
        }
        let base = ReviewImageRequest(url: url, revision: file.revision, isRAW: kind == .raw,
                                      representation: .detail, maximumPixelSize: 8_192)
        let detail = await base.temporaryInspectionRequest()
        return try await image(for: detail, priority: priority, cacheResult: false)
    }

    private func serverRequest(_ photo: RemotePhoto, namespace: String, prefix: String,
                               size: Int, preferPrimary: Bool) -> ReviewImageRequest? {
        guard let rendition = ServerPreviewSize(rawValue: size) else { return nil }
        let parts = [namespace, photo.id, String(size), preferPrimary ? "primary" : "developed"] +
            photo.files.filter(\.kind.isImage).flatMap { [$0.name, $0.revision] }
        guard let encoded = try? JSONEncoder().encode(parts) else { return nil }
        let key = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "slug://preview/" + prefix + key) else { return nil }
        return ReviewImageRequest(url: url, revision: key, isRAW: false,
            representation: rendition.isThumbnail ? .thumbnail : .fit, maximumPixelSize: size)
    }

    /// A larger preview may have arrived while this batch was waiting.
    /// Resolve each photo independently and preserve the order of the misses.
    func cachedServerPreviews(_ photos: [RemotePhoto], namespace: String, size: Int, preferPrimary: Bool) throws
        -> (images: [String: ReviewImage], missing: [RemotePhoto]) {
        var results = [String: ReviewImage](), missing = [RemotePhoto]()
        var revisions = [String: String]()
        for row in photos {
            try Task.checkCancellation()
            if let previous = revisions.updateValue(row.revision, forKey: row.id) {
                guard previous == row.revision else { throw RemoteError("Conflicting preview revisions.") }
                continue
            }
            if let image = serverImage(row, namespace: namespace, size: size, preferPrimary: preferPrimary) { results[row.id] = image }
            else { missing.append(row) }
        }
        return (results, missing)
    }

    /// Use the same decoded LRU and disk eviction queue as local photographs.
    func serverImage(_ photo: RemotePhoto, namespace: String, size: Int, preferPrimary: Bool = false,
                     received: Data? = nil) -> ReviewImage? {
        let prefix = accountPrefix(namespace)
        guard let request = serverRequest(photo, namespace: namespace, prefix: prefix, size: size,
                                          preferPrimary: preferPrimary) else { return nil }
        if let image = peekCachedImage(for: request),
           image.server?.origin == .worker || (received == nil && !photo.ambiguous) { return image }
        let image: ReviewImage
        if let data = received ?? disk?.remoteData(key: request.revision, prefix: prefix) {
            guard let pixels = Self.serverPixels(data, limit: size) else { return nil }
            image = ReviewImage(image: pixels, source: .raster, server: (request, .worker))
            if received != nil { disk?.writeRemote(data, key: request.revision, prefix: prefix) }
        } else {
            guard let pixels = localServerThumbnail(photo, namespace: namespace, prefix: prefix,
                                                    size: size, preferPrimary: preferPrimary) else { return nil }
            image = ReviewImage(image: pixels, source: .raster, server: (request, .reduction))
        }
        cacheDecoded(image, for: request)
        return image
    }

    /// Waiting views and the final check before a download share this reduction.
    /// Only a thumbnail can use a larger rendition. A known pair is one photo. The larger
    /// preview must match both image revisions and the requested source.
    /// Use the worker's actual rendering, including any fallback it made.
    private func localServerThumbnail(_ photo: RemotePhoto, namespace: String, prefix: String,
                                      size: Int, preferPrimary: Bool) -> CGImage? {
        guard ServerPreviewSize(rawValue: size)?.isThumbnail == true, !photo.ambiguous,
              !Task.isCancelled, memoryPressure == .normal, size * size * 4 <= memoryLimit - reservedCost - diskWriteCost
        else { return nil }
        // Prefer any suitable decoded worker rendition to a disk lookup.
        // Never resize a local reduction a second time.
        var sources = [ReviewImageRequest]()
        for larger in ServerPreviewSize.allCases where larger.rawValue > size {
            guard let source = serverRequest(photo, namespace: namespace, prefix: prefix, size: larger.rawValue,
                                             preferPrimary: preferPrimary) else { continue }
            if let decoded = peekCachedImage(for: source), decoded.server?.origin == .worker {
                if let pixels = Self.reduce(decoded.image, to: size) { return pixels }
            } else if disk != nil { sources.append(source) }
        }
        for source in sources {
            if let data = disk?.remoteData(key: source.revision, prefix: prefix),
               let pixels = Self.serverPixels(data, limit: source.maximumPixelSize, thumbnail: size) { return pixels }
        }
        return nil
    }

    private static func serverPixels(_ data: Data, limit: Int, thumbnail: Int? = nil) -> CGImage? {
        guard data.count <= 8 << 20,
              let decoder = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(decoder) == UTType.jpeg.identifier as CFString,
              let info = CGImageSourceCopyPropertiesAtIndex(decoder, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) > 0, max(width, height) <= limit else { return nil }
        guard let thumbnail else {
            return CGImageSourceCreateImageAtIndex(decoder, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        // The worker already applied orientation. Decode directly at thumbnail
        // size without keeping a second full Fit bitmap or re-encoding a JPEG.
        guard max(width, height) >= thumbnail,
              let pixels = CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: thumbnail
              ] as CFDictionary), max(pixels.width, pixels.height) == thumbnail else { return nil }
        return pixels
    }

    private static func reduce(_ source: CGImage, to size: Int) -> CGImage? {
        let edge = max(source.width, source.height)
        guard edge >= size else { return nil }
        let width = max(1, (source.width * size + edge / 2) / edge)
        let height = max(1, (source.height * size + edge / 2) / edge)
        let space = source.colorSpace?.model == .rgb ? source.colorSpace : CGColorSpace(name: CGColorSpace.sRGB)
        guard let space, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
