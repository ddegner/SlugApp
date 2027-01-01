import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore

struct MediaPipelineTests {
    @Test func inspectionDimensionsAreCachedByFrozenRevisionBeforeOriginalPixelsDecode() async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Inspection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Photo.jpg")
        try writeJPEG(at: url, orientation: .up)
        let file = try #require(PhotoFile(url: url, kind: .raster))
        let request = ReviewImageRequest(url: url, revision: file.revision, isRAW: false,
                                        representation: .detail, maximumPixelSize: 8192)
        #expect(request.cachedInspectionRequest() == nil)
        let inspected = await request.inspectionRequest()
        #expect(inspected.inspectedLongSide != nil)
        #expect(request.cachedInspectionRequest() == inspected)
        let pipeline = MediaPipeline()
        #expect(pipeline.peekCachedImage(for: inspected) == nil)
        let replaced = ReviewImageRequest(url: url, revision: "replacement", isRAW: false,
                                         representation: .detail, maximumPixelSize: 8192)
        #expect(replaced.cachedInspectionRequest() == nil)
    }

    @Test func oneUseSamplesDoNotPopulateOrEvictAMatchingCachedPreview() async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Sample-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Photo.jpg")
        try writeJPEG(at: url, orientation: .up)
        let file = try #require(PhotoFile(url: url, kind: .raster))
        let request = ReviewImageRequest(url: url, revision: file.revision, isRAW: false,
                                         representation: .fit, maximumPixelSize: 1536)
        let pipeline = MediaPipeline()
        let sample = try await pipeline.image(for: request, priority: .prefetch, cacheResult: false)
        #expect(sample.pixelWidth > 0)
        #expect(pipeline.peekCachedImage(for: request) == nil)
        let normal = try await pipeline.image(for: request, priority: .preview)
        let reuse = try await pipeline.image(for: request, priority: .prefetch, cacheResult: false)
        #expect(reuse.image === normal.image)
        #expect(pipeline.peekCachedImage(for: request)?.image === normal.image)
    }

    @Test func claimingAPendingSampleKeepsItWhenBackgroundWorkIsCancelled() async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Claim-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Photo.jpg")
        try writeJPEG(at: url, orientation: .up)
        let file = try #require(PhotoFile(url: url, kind: .raster))
        let request = ReviewImageRequest(url: url, revision: file.revision, isRAW: false,
                                         representation: .fit, maximumPixelSize: 1536)

        // Register both subscribers and apply pressure in one actor turn, before
        // the decoder can deliver its result. Only the claimed sample should survive.
        func claim(on pipeline: isolated MediaPipeline) async throws {
            let background = Task.immediate { try await pipeline.image(for: request, priority: .prefetch) }
            let sample = Task.immediate {
                try await pipeline.image(for: request, priority: .prefetch, cacheResult: false)
            }
            pipeline.prioritizeSample(for: request)
            pipeline.handleMemoryPressure(.critical)
            await #expect(throws: CancellationError.self) { try await background.value }
            #expect(try await sample.value.pixelWidth > 0)
            #expect(pipeline.peekCachedImage(for: request) == nil)
        }
        try await claim(on: MediaPipeline())
    }

    @Test func memoryPressureRetainsDisplayedImagesAndForegroundRequests() async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Pressure-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Photo.jpg")
        try writeJPEG(at: url, orientation: .up)
        let file = try #require(PhotoFile(url: url, kind: .raster))
        let request = ReviewImageRequest(url: url, revision: file.revision, isRAW: false,
                                        representation: .fit, maximumPixelSize: 128)
        let pipeline = MediaPipeline()
        let displayed = try await pipeline.image(for: request, priority: .preview)
        await pipeline.handleMemoryPressure(.critical)
        #expect(pipeline.peekCachedImage(for: request) == nil)
        #expect(displayed.pixelWidth > 0 && displayed.image.width > 0)
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.image(for: request, priority: .prefetch)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.image(for: request, priority: .previewFitLookahead)
        }
        let foreground = try await pipeline.image(for: request, priority: .preview)
        #expect(foreground.pixelWidth == displayed.pixelWidth)
        await pipeline.handleMemoryPressure(.normal)
        _ = try await pipeline.image(for: request, priority: .prefetch)
        #expect(pipeline.peekCachedImage(for: request) != nil)
    }

    @Test
    func imageIOGridWorkerLimitScalesToUsableCPUCores() {
        let cases: [(active: Int, physical: Int?, performance: Int?, expected: Int)] = [
            (1, 1, nil, 1),
            (4, 4, 2, 3),
            (8, 8, 4, 5),
            (8, 8, 6, 7),
            (10, 10, 8, 9),
            (16, 16, 12, 9),
            (8, 4, nil, 3),
            (8, nil, nil, 7),
            (4, 10, 8, 3),
        ]
        for machine in cases {
            #expect(MediaPipeline.gridWorkerLimit(
                activeCores: machine.active, physicalCores: machine.physical, performanceCores: machine.performance
            ) == machine.expected)
        }
    }

    @Test
    func imageIOAdmissionPreservesGridAndPreviewCaps() {
        let priorities: [ReviewImagePriority] = [.preview, .visible, .previewLookahead, .prefetch]
        let cases: [(grid: Int, preview: Int, allowed: [ReviewImagePriority])] = [
            (0, 0, priorities),
            (0, 2, priorities),
            (0, 3, [.visible, .previewLookahead, .prefetch]),
            (1, 0, [.preview, .visible]),
            (2, 1, [.preview, .visible]),
            (3, 0, [.preview]),
            (3, 1, []),
            (2, 2, []),
            (1, 3, []),
        ]

        for state in cases {
            let admitted = priorities.filter {
                MediaPipeline.canStartImageIO(
                    $0, activeWorkers: state.grid + state.preview, gridWorkers: state.grid, gridWorkerLimit: 3
                )
            }
            #expect(admitted == state.allowed, "Grid: \(state.grid), preview: \(state.preview)")
        }
        #expect(priorities == priorities.sorted(by: >))
        #expect(ReviewImagePriority.tinyThumbnail > .visible)
        #expect(ReviewImagePriority.tinyThumbnail < .preview)
        #expect(ReviewImagePriority.visible > .previewFitLookahead)
    }

    @Test
    func imageIOGridWorkerLimitsReserveOneSlotForPreview() {
        for limit in [1, 5, 7, 9] {
            #expect(MediaPipeline.canStartImageIO(
                .visible, activeWorkers: limit - 1, gridWorkers: limit - 1, gridWorkerLimit: limit,
                useLocalGridParallelism: true
            ))
            #expect(MediaPipeline.canStartImageIO(
                .preview, activeWorkers: limit, gridWorkers: limit, gridWorkerLimit: limit,
                hasActiveLocalGridWork: true
            ))
            #expect(!MediaPipeline.canStartImageIO(
                .visible, activeWorkers: limit, gridWorkers: limit, gridWorkerLimit: limit,
                useLocalGridParallelism: true
            ))
            #expect(!MediaPipeline.canStartImageIO(
                .preview, activeWorkers: limit + 1, gridWorkers: limit, gridWorkerLimit: limit,
                hasActiveLocalGridWork: true
            ))
            #expect(!MediaPipeline.canStartImageIO(
                .prefetch, activeWorkers: 1, gridWorkers: 1, gridWorkerLimit: limit
            ))
        }
    }

    @Test func browsingFitAdmitsThreeBackgroundWorkersAndKeepsAForegroundSlot() {
        #expect(MediaPipeline.canStartImageIO(.previewFitLookahead, activeWorkers: 2, gridWorkers: 2,
                                               gridWorkerLimit: 8, fitLookaheadWorkers: 1))
        #expect(MediaPipeline.canStartImageIO(.previewFitLookahead, activeWorkers: 2, gridWorkers: 2,
                                               gridWorkerLimit: 8, fitLookaheadWorkers: 2))
        #expect(!MediaPipeline.canStartImageIO(.previewFitLookahead, activeWorkers: 3, gridWorkers: 3,
                                                gridWorkerLimit: 8, fitLookaheadWorkers: 3))
        #expect(!MediaPipeline.canStartImageIO(.previewFitLookahead, activeWorkers: 3, gridWorkers: 3,
                                                gridWorkerLimit: 8, fitLookaheadWorkers: 0))
        #expect(MediaPipeline.canStartImageIO(.preview, activeWorkers: 3, gridWorkers: 3, gridWorkerLimit: 8))
    }

    @Test
    func imageIOBackgroundAndNonlocalRequestsKeepBaselineAdmission() {
        #expect(MediaPipeline.canStartImageIO(
            .visible, activeWorkers: 2, gridWorkers: 2, gridWorkerLimit: 9,
            hasActiveLocalGridWork: true
        ))
        #expect(!MediaPipeline.canStartImageIO(
            .visible, activeWorkers: 3, gridWorkers: 3, gridWorkerLimit: 9,
            hasActiveLocalGridWork: true
        ))
        #expect(MediaPipeline.canStartImageIO(
            .preview, activeWorkers: 3, gridWorkers: 3, gridWorkerLimit: 9
        ))
        #expect(!MediaPipeline.canStartImageIO(
            .preview, activeWorkers: 4, gridWorkers: 3, gridWorkerLimit: 9
        ))
        #expect(!MediaPipeline.canStartImageIO(
            .previewLookahead, activeWorkers: 4, gridWorkers: 1, gridWorkerLimit: 9,
            hasActiveLocalGridWork: true
        ))
    }

    @Test
    func rasterDownsamplingAppliesOrientation() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("portrait.jpg")
        try writeJPEG(at: url, orientation: .right)

        let image = try await MediaPipeline().image(
            for: request(url, maximumPixelSize: 60), priority: .visible
        )

        #expect(image.source == .raster)
        #expect(image.pixelWidth == 30)
        #expect(image.pixelHeight == 60)
    }

    @Test
    func inspectionReservesAnOrientedRasterAtNativeDimensions() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("portrait.jpg")
        try writeJPEG(at: url, orientation: .right)
        let bounded = ReviewImageRequest(url: url, revision: "fixture", isRAW: false,
                                         representation: .detail, maximumPixelSize: 60)
        let pipeline = MediaPipeline(memoryLimit: 40_000)
        let smaller = try await pipeline.image(for: bounded, priority: .preview)
        #expect(!smaller.isNativeResolution)
        #expect(pipeline.peekCachedInspectionRequest(for: bounded) == nil)

        let inspection = await bounded.inspectionRequest()
        #expect(inspection.maximumPixelSize == 96)
        let sameLimitWithSquareReservation = ReviewImageRequest(url: url, revision: "fixture", isRAW: false,
                                                                 representation: .detail, maximumPixelSize: 96)
        #expect(inspection != sameLimitWithSquareReservation)
        await #expect(throws: ReviewMediaError.imageExceedsBudget) {
            try await pipeline.image(for: sameLimitWithSquareReservation, priority: .preview)
        }
        let full = try await pipeline.image(for: inspection, priority: .preview)
        #expect(full.pixelWidth == 48)
        #expect(full.pixelHeight == 96)
        #expect(full.isNativeResolution)
        #expect(pipeline.peekCachedImage(for: inspection)?.isNativeResolution == true)
        #expect(pipeline.peekCachedInspectionRequest(for: bounded) == inspection)
        let changed = ReviewImageRequest(url: url, revision: "replaced", isRAW: false,
                                         representation: .detail, maximumPixelSize: 60)
        #expect(pipeline.peekCachedInspectionRequest(for: changed) == nil)

        _ = try await pipeline.image(for: request(url, maximumPixelSize: 60), priority: .visible)
        #expect(pipeline.peekCachedInspectionRequest(for: bounded) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW_EXPANSION_DIR"] != nil))
    func inspectionRendersFullSizeSonyARWWithinTheDefaultBudget() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW_EXPANSION_DIR"])
        let url = URL(filePath: path, directoryHint: .isDirectory).appending(path: "6235.ARW")
        let bounded = ReviewImageRequest(url: url, revision: "fixture", isRAW: true,
                                         representation: .detail, maximumPixelSize: 4_800)
        let inspection = await bounded.inspectionRequest()
        #expect(inspection.maximumPixelSize == 9_504)

        let rendered = try await MediaPipeline().image(for: inspection, priority: .preview)
        #expect(rendered.source == .renderedRAW)
        #expect(rendered.pixelWidth == 9_504)
        #expect(rendered.pixelHeight == 6_336)
        #expect(rendered.isNativeResolution)
    }

    @Test
    func newRevisionUsesNewSourcePixels() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("photo.jpg")
        let pipeline = MediaPipeline()
        try writeJPEG(at: url, orientation: .up)
        let first = try await pipeline.image(for: request(url, revision: "a"), priority: .preview)

        try writeJPEG(at: url, orientation: .right)
        let second = try await pipeline.image(for: request(url, revision: "b"), priority: .preview)

        #expect(first.pixelWidth == second.pixelHeight)
        #expect(first.pixelHeight == second.pixelWidth)
        #expect(first.pixelWidth != second.pixelWidth)
    }

    @Test
    func jpegMetadataPublicationPromotesDecodedTilesAndFitToOnlyThePublishedRevision() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("metadata.jpg")
        try writeJPEG(at: url, orientation: .up)
        let before = try #require(PhotoFile(url: url, kind: .raster))
        func rendition(_ file: PhotoFile, _ kind: ReviewImageRepresentation, pixels: Int = 60) -> ReviewImageRequest {
            ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false, representation: kind,
                               maximumPixelSize: pixels)
        }

        let pipeline = MediaPipeline()
        let awaitingPromotion = MediaPipeline()
        let originalTile = rendition(before, .thumbnail)
        let originalFit = rendition(before, .fit, pixels: 96)
        let tile = try await pipeline.image(for: originalTile, priority: .visible)
        let fit = try await pipeline.image(for: originalFit, priority: .preview)
        _ = try await pipeline.image(for: rendition(before, .detail, pixels: 96), priority: .preview)
        _ = try await awaitingPromotion.image(for: originalTile, priority: .visible)

        let store = XMPStore()
        let sidecar = url.deletingPathExtension().appendingPathExtension("xmp")
        let read = try await store.read(sidecar)
        _ = try await store.apply(XMPPatch(caption: .set("New caption")), to: sidecar, expected: read.version)
        let stagedFile = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
        let after = try await store.embedSavedMetadata(from: sidecar, in: before) { staged in
            stagedFile.withLock { $0 = staged }
        }
        let staged = try #require(stagedFile.withLock { $0 })
        try #require(after.revision != before.revision)
        let saved = try await store.readJPEG(after)
        #expect(saved.metadata.caption == "New caption")

        let publishedTile = rendition(after, .thumbnail)
        let publishedFit = rendition(after, .fit, pixels: 96)
        #expect(pipeline.peekCachedImage(for: publishedTile) == nil)
        #expect(pipeline.peekCachedImage(for: publishedFit) == nil)
        pipeline.promoteCachedRenditions(from: staged, to: after)

        // Contact Sheet and Preview both use the immediate exact lookup before scheduling a decode.
        #expect(pipeline.peekCachedImage(for: publishedTile)?.image === tile.image)
        #expect(pipeline.peekCachedImage(for: publishedFit)?.image === fit.image)
        #expect(pipeline.peekCachedThumbnail(for: publishedFit)?.image === tile.image)
        #expect(pipeline.peekCachedImage(for: originalTile) == nil)
        #expect(pipeline.peekCachedImage(for: originalFit) == nil)
        #expect(pipeline.peekCachedImage(for: rendition(after, .detail, pixels: 96)) == nil)
        #expect(pipeline.peekCachedImage(for: rendition(after, .fit, pixels: 120)) == nil)
        let fromCache = try await pipeline.image(for: publishedFit, priority: .preview)
        #expect(fromCache.image === fit.image)

        try writeJPEG(at: url, orientation: .right)
        let outside = try #require(PhotoFile(url: url, kind: .raster))
        try #require(outside.revision != after.revision)
        let newFit = rendition(outside, .fit, pixels: 96)
        #expect(pipeline.peekCachedImage(for: newFit) == nil)
        #expect(pipeline.peekCachedThumbnail(for: newFit) == nil)
        awaitingPromotion.promoteCachedRenditions(from: staged, to: after)
        #expect(awaitingPromotion.peekCachedImage(for: publishedTile) == nil)
        awaitingPromotion.promoteCachedRenditions(from: staged, to: outside)
        #expect(awaitingPromotion.peekCachedImage(for: rendition(outside, .thumbnail)) == nil)
        let replaced = try await pipeline.image(for: newFit, priority: .preview)
        #expect(replaced.pixelWidth == fit.pixelHeight)
        #expect(replaced.pixelHeight == fit.pixelWidth)
    }

    @Test(arguments: [ReviewImageRepresentation.thumbnail, .fit])
    func warmDiskCacheWorksAcrossPipelineInstances(representation: ReviewImageRepresentation) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let url = folder.appendingPathComponent("portrait.jpg")
        try writeJPEG(at: url, orientation: .right)
        let imageRequest = ReviewImageRequest(url: url, revision: "fixture", isRAW: false,
                                              representation: representation, maximumPixelSize: 60)
        let first = try await MediaPipeline(cacheDirectory: cache).image(
            for: imageRequest, priority: .visible
        )

        let deadline = ContinuousClock.now + .seconds(3)
        var files: [URL] = []
        while files.isEmpty && ContinuousClock.now < deadline {
            files = ((try? FileManager.default.contentsOfDirectory(
                at: cache, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )) ?? []).filter { file in
                guard file.lastPathComponent.hasPrefix("frame-preview-v1-"),
                      file.pathExtension == "png",
                      let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
                return CGImageSourceGetStatus(source) == .statusComplete
            }
            if files.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        try #require(files.count == 1)
        try FileManager.default.removeItem(at: url)

        let cached = try await MediaPipeline(cacheDirectory: cache).image(
            for: imageRequest, priority: .visible
        )
        #expect(cached.source == first.source)
        #expect(cached.pixelWidth == first.pixelWidth)
        #expect(cached.pixelHeight == first.pixelHeight)
        if representation == .fit {
            let file = try #require(files.first)
            let png = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let encoded = try #require(CGImageSourceCreateImageAtIndex(png, 0, nil))
            let format = try #require(encoded.utType)
            #expect(CFEqual(format, UTType.png.identifier as CFString))
            #expect(cached.image.utType == nil)
            let decodedColor = try #require(cached.image.colorSpace)
            let encodedColor = try #require(encoded.colorSpace)
            #expect(CFEqual(decodedColor, encodedColor))
            #expect(cached.image.bitmapInfo == encoded.bitmapInfo)
            let decodedPixels = try #require(cached.image.dataProvider?.data)
            let encodedPixels = try #require(encoded.dataProvider?.data)
            #expect(CFEqual(decodedPixels, encodedPixels))
        }
    }

    @Test func preparedBrowsingFitSurvivesCacheEvictionAndUsesTheFileRevision() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let url = folder.appendingPathComponent("portrait.jpg")
        try writeRaster(at: url, type: .jpeg, width: 4000, height: 2400, orientation: .right)
        let request = ReviewImageRequest(url: url, revision: "original", isRAW: false, representation: .fit,
                                         maximumPixelSize: 3072)
        let pipeline = MediaPipeline(cacheDirectory: cache)
        let original = try await pipeline.image(for: request, priority: .previewFitLookahead)
        #expect(original.pixelHeight == 3072)
        #expect(original.image.bytesPerRow * original.image.height > 16 * 1024 * 1024)

        let deadline = ContinuousClock.now + .seconds(5)
        var prepared: CGImageSource?
        repeat {
            let files = try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            if let file = files?.first(where: { $0.pathExtension == "tiff" }),
               let data = try? Data(contentsOf: file, options: .mappedIfSafe),
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               CGImageSourceGetStatus(source) == .statusComplete {
                prepared = source
            }
            if prepared != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        try #require(prepared != nil)
        try FileManager.default.removeItem(at: url)
        await pipeline.discardDecodedImages()

        let cached = try await MediaPipeline(cacheDirectory: cache).image(for: request, priority: .preview)
        #expect(cached.source == original.source)
        #expect(cached.pixelWidth == original.pixelWidth)
        #expect(cached.pixelHeight == original.pixelHeight)
        let replacement = ReviewImageRequest(url: url, revision: "replacement", isRAW: false, representation: .fit,
                                             maximumPixelSize: request.maximumPixelSize)
        await #expect(throws: ReviewMediaError.imageUnavailable) {
            _ = try await pipeline.image(for: replacement, priority: .preview)
        }
    }

    @Test
    func draftThumbnailMatchesTheRequestedFileRevision() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("frame.jpg")
        try writeJPEG(at: url, orientation: .up)
        let pipeline = MediaPipeline()
        _ = try await pipeline.image(for: request(url, revision: "first"), priority: .visible)
        let larger = try await pipeline.image(
            for: request(url, revision: "first", maximumPixelSize: 80), priority: .visible
        )
        let firstFit = ReviewImageRequest(url: url, revision: "first", isRAW: false, representation: .fit, maximumPixelSize: 400)
        let replacementFit = ReviewImageRequest(url: url, revision: "changed", isRAW: false, representation: .fit, maximumPixelSize: 400)
        let matching = try #require(pipeline.peekCachedThumbnail(for: firstFit))
        let stale = pipeline.peekCachedThumbnail(for: replacementFit)
        #expect(matching.image === larger.image)
        #expect(stale == nil)
    }

    @Test(arguments: ["HEIC", "HIF"])
    func gridReusesTheSmallestSufficientPrimaryHEIFWithoutCreatingAnExactCacheEntry(suffix: String) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("portrait." + suffix)
        try writeRaster(at: url, type: .heic, width: 960, height: 480, orientation: .right)
        let pipeline = MediaPipeline()
        func rendition(_ size: Int, _ representation: ReviewImageRepresentation = .thumbnail,
                       revision: String = "first", isRAW: Bool = false) -> ReviewImageRequest {
            ReviewImageRequest(url: url, revision: revision, isRAW: isRAW, representation: representation,
                               maximumPixelSize: size)
        }

        let grid = rendition(384)
        _ = try await pipeline.image(for: rendition(512, .detail), priority: .preview)
        #expect(pipeline.peekCachedGridThumbnail(for: grid) == nil)

        let fit = try await pipeline.image(for: rendition(768, .fit), priority: .preview)
        #expect(fit.pixelHeight == 768)
        #expect(fit.pixelWidth == 384)
        #expect(pipeline.peekCachedGridThumbnail(for: grid)?.image === fit.image)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(383)) == nil)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(769)) == nil)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(384, .fit)) == nil)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(384, revision: "new")) == nil)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(384, isRAW: true)) == nil)

        let larger = try await pipeline.image(for: rendition(512), priority: .visible)
        #expect(larger.pixelHeight == 512 && larger.pixelWidth == 256)
        let smaller = try await pipeline.image(for: rendition(320), priority: .visible)
        #expect(smaller.pixelHeight == 320)
        #expect(pipeline.peekCachedGridThumbnail(for: grid)?.image === larger.image)
        #expect(pipeline.peekCachedImage(for: grid) == nil)
        let exact = try await pipeline.image(for: grid, priority: .visible)
        #expect(exact.pixelHeight == 384)
        #expect(pipeline.peekCachedGridThumbnail(for: grid)?.image === exact.image)

        await pipeline.discardDecodedImages()
        _ = try await pipeline.image(for: rendition(800, .fit), priority: .preview)
        #expect(pipeline.peekCachedGridThumbnail(for: rendition(448)) == nil)
        let jpeg = folder.appendingPathComponent("paired.jpg")
        try writeJPEG(at: jpeg, orientation: .up)
        _ = try await pipeline.image(for: request(jpeg, maximumPixelSize: 80), priority: .visible)
        #expect(pipeline.peekCachedGridThumbnail(for: request(jpeg, maximumPixelSize: 60)) == nil)
    }

    @Test
    func synchronousPreviewLookupSharesTheBoundedDecodedCache() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("frame.jpg")
        try writeJPEG(at: url, orientation: .up)
        let pipeline = MediaPipeline(memoryLimit: 74_000)
        let thumbnail = request(url)
        let fit = ReviewImageRequest(
            url: url, revision: thumbnail.revision, isRAW: false,
            representation: .fit, maximumPixelSize: 96
        )
        #expect(pipeline.peekCachedImage(for: fit) == nil)
        _ = try await pipeline.image(for: thumbnail, priority: .visible)
        #expect(pipeline.peekCachedThumbnail(for: fit) != nil)

        let decoded = try await pipeline.image(for: fit, priority: .preview)
        let cached = try #require(pipeline.peekCachedImage(for: fit))
        let changed = ReviewImageRequest(
            url: url, revision: "changed", isRAW: false, representation: .fit, maximumPixelSize: 96
        )
        #expect(cached.image === decoded.image)
        #expect(pipeline.peekCachedImage(for: changed) == nil)
        #expect(pipeline.peekCachedImage(for: thumbnail) == nil)
        #expect(pipeline.peekCachedThumbnail(for: fit) == nil)
        await pipeline.discardDecodedImages()
        #expect(pipeline.peekCachedImage(for: fit) == nil)
    }

    @Test
    func rawThumbnailDoesNotFallBackToFullRasterDecode() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("no-embedded-preview.jpg")
        try writeJPEG(at: url, orientation: .up)
        let embeddedOnly = ReviewImageRequest(
            url: url, revision: "fixture", isRAW: true,
            representation: .thumbnail, maximumPixelSize: 60
        )

        await #expect(throws: ReviewMediaError.embeddedPreviewUnavailable) {
            try await MediaPipeline().image(for: embeddedOnly, priority: .visible)
        }
    }

    @Test
    func reservationRejectsExcessiveSize() async throws {
        let url = URL(fileURLWithPath: "/unused.jpg")
        let pipeline = MediaPipeline(memoryLimit: 64 * 1024)
        await #expect(throws: ReviewMediaError.imageExceedsBudget) {
            try await pipeline.image(
                for: request(url, maximumPixelSize: 2_048), priority: .preview
            )
        }
    }

    @Test
    func cancelledSubscriberDoesNotRequestAnImage() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("photo.jpg")
        try writeJPEG(at: url, orientation: .up)
        let pipeline = MediaPipeline()
        let imageRequest = request(url)
        let task = Task {
            try? await Task.sleep(for: .seconds(5))
            return try await pipeline.image(for: imageRequest, priority: .prefetch)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }

        let image = try await pipeline.image(for: imageRequest, priority: .preview)
        #expect(image.pixelWidth == 60)
    }

    private func request(
        _ url: URL, revision: String = "fixture", maximumPixelSize: Int = 60
    ) -> ReviewImageRequest {
        ReviewImageRequest(
            url: url, revision: revision, isRAW: false,
            representation: .thumbnail, maximumPixelSize: maximumPixelSize
        )
    }

    private func temporaryFolder() throws -> URL {
        let folder = testTemporaryDirectory
            .appendingPathComponent("FrameReviewMedia-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func serverImagesShareTheCacheButRespectSourceAndRevision() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("A.jpg")
        try writeJPEG(at: url, orientation: .up)
        let data = try Data(contentsOf: url)
        let cache = dir.appendingPathComponent("cache")
        let first = MediaPipeline(cacheDirectory: cache)
        func photo(_ revision: String) -> RemotePhoto {
            let file = RemoteFile(name: "A.jpg", kind: .raster, revision: revision, bytes: Int64(data.count), modified: .distantPast)
            return RemotePhoto(id: "A", files: [file], ambiguous: false)
        }
        let original = photo("one")
        let image = await first.serverImage(original, namespace: "host1/root", size: 384, received: data)
        #expect(image?.pixelWidth == 96)
        let folder = RemoteFolder(path: [], children: [], photos: [original], revision: "v1")
        await first.storeServerListing(folder, key: "host1/root")
        try await waitForWrites(first)
        let second = MediaPipeline(cacheDirectory: cache)
        #expect(await second.serverListing(for: "host1/root")?.revision == "v1")
        #expect(await second.serverListing(for: "host2/root") == nil)
        #expect(await second.serverImage(original, namespace: "host1/root", size: 384) != nil)
        #expect(await second.serverImage(original, namespace: "host2/root", size: 384) == nil)
        #expect(await second.serverImage(photo("two"), namespace: "host1/root", size: 384) == nil)
        #expect(await second.serverImage(original, namespace: "host1/root", size: 2048) == nil)
        #expect(await second.serverImage(original, namespace: "host1/root", size: 384, preferPrimary: true) == nil)
        let capture = PhotoCapture.remote(original, id: "display-id", directory: URL(string: "slug://server/Photos")!)
        let request = ReviewImageRequest(url: capture.primary.url, revision: "one", isRAW: false,
                                         representation: .thumbnail, maximumPixelSize: 384)
        let decoded = try #require(image)
        second.setRemoteImageSource { request, priority in
            #expect(priority == .visible)
            guard request.url.deletingLastPathComponent().lastPathComponent == capture.id else {
                throw RemoteError("Unknown capture")
            }
            return decoded
        }
        #expect(try await second.image(for: request, priority: .visible).pixelWidth == 96)
        second.setRemoteImageSource(nil)
        await #expect(throws: RemoteError.self) { try await second.image(for: request, priority: .visible) }
        _ = await second.serverImage(original, namespace: "host2/root", size: 384, received: data)
        await second.storeServerListing(folder, key: "host2/root")
        let legacy = cache.appending(path: "frame-preview-v1-" + String(repeating: "a", count: 64) + ".slug")
        try data.write(to: legacy)
        try await second.forgetServerCache(peer: "host1/root")
        #expect(await second.serverImage(original, namespace: "host1/root", size: 384) == nil)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        let fresh = MediaPipeline(cacheDirectory: cache)
        #expect(await fresh.serverListing(for: "host1/root") == nil)
        #expect(await fresh.serverImage(original, namespace: "host1/root", size: 384) == nil)
        #expect(await fresh.serverListing(for: "host2/root")?.revision == "v1")
        #expect(await fresh.serverImage(original, namespace: "host2/root", size: 384) != nil)
        let offline = SlugClient(media: second)
        await #expect(throws: RemoteError.self) { try await offline.images([original], size: 384) }
    }

    @Test func remoteRequestsChooseOnlySupportedWireSizes() {
        func size(_ representation: ReviewImageRepresentation, _ pixels: Int) -> Int {
            ReviewImageRequest(url: URL(string: "slug://server/photo")!, revision: "v1", isRAW: false,
                               representation: representation, maximumPixelSize: pixels).serverPreviewSize
        }
        #expect([383, 384, 385, 512, 513].map { size(.thumbnail, $0) } == [384, 384, 512, 512, 512])
        #expect([384, 1279, 1280, 1281, 4096].map { size(.fit, $0) } == [1280, 1280, 1280, 2048, 2048])
        #expect(size(.browsingFit, 2048) == 1280)
        #expect(size(.fit, 2048) == 2048)
        #expect(size(.detail, 384) == 2048)
    }

    @Test func localReductionsNeverSupplyAnotherReductionAndYieldToWorkerJPEGs() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "photo.jpg")
        // Rounding 1024 x 257 to 512 first would give a different height at 384.
        try writeRaster(at: url, type: .jpeg, width: 1024, height: 257, orientation: .up)
        let fit = try Data(contentsOf: url)
        let photo = RemotePhoto(id: "one", files: [RemoteFile(name: "photo.jpg", kind: .raster,
            revision: "v1", bytes: Int64(fit.count), modified: .distantPast)], ambiguous: false)
        let media = MediaPipeline(cacheDirectory: dir.appending(path: "cache"))
        let scope = "peer|root|renderer|photos"
        _ = try #require(await media.serverImage(photo, namespace: scope, size: 1280, received: fit))
        let large = try #require(await media.serverImage(photo, namespace: scope, size: 512))
        let small = try #require(await media.serverImage(photo, namespace: scope, size: 384))
        #expect(large.pixelHeight == 129 && small.pixelHeight == 96)
        try writeRaster(at: url, type: .jpeg, width: 512, height: 127, orientation: .up)
        let jpeg = try Data(contentsOf: url)
        let real = try #require(await media.serverImage(photo, namespace: scope, size: 512, received: jpeg))
        #expect(real.pixelHeight == 127 && real.image !== large.image)
        #expect(await media.serverImage(photo, namespace: scope, size: 512)?.image === real.image)
        await media.discardDecodedImages()
        // A decoded Fit takes precedence over the worker thumbnail still on disk.
        #expect(await media.serverImage(photo, namespace: scope, size: 1280)?.pixelHeight == 257)
        #expect(await media.serverImage(photo, namespace: scope, size: 384)?.pixelHeight == 96)
        #expect(await media.serverImage(photo, namespace: scope, size: 512)?.pixelHeight == 127)
    }

    @Test func remoteRepliesAndDiskHitsRespectPressureWhileViewsKeepTheirPixels() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "photo.jpg")
        try writeRaster(at: url, type: .jpeg, width: 384, height: 384, orientation: .up)
        let data = try Data(contentsOf: url)
        let photos = (0..<5).map { index in
            RemotePhoto(id: "\(index)", files: [RemoteFile(name: "\(index).jpg", kind: .raster,
                revision: "v1", bytes: Int64(data.count), modified: .distantPast)], ambiguous: false)
        }
        let media = MediaPipeline(cacheDirectory: dir.appending(path: "cache"), memoryLimit: 4 * 384 * 384 * 4)
        let scope = "peer|root|renderer|photos"
        await media.handleMemoryPressure(.warning)
        var visible = [ReviewImage]()
        for row in photos {
            let image = try #require(await media.serverImage(row, namespace: scope, size: 384, received: data))
            visible.append(image)
        }
        #expect(await media.serverImage(photos[4], namespace: scope, size: 384)?.image === visible[4].image)
        #expect(await media.serverImage(photos[3], namespace: scope, size: 384)?.image !== visible[3].image)
        #expect(await media.serverImage(photos[4], namespace: scope, size: 384)?.image !== visible[4].image)
        await media.handleMemoryPressure(.critical)
        for row in photos {
            let reply = try #require(await media.serverImage(row, namespace: scope, size: 384, received: data))
            let disk = try #require(await media.serverImage(row, namespace: scope, size: 384))
            #expect(reply.image !== disk.image)
            #expect(await media.serverImage(row, namespace: scope, size: 384)?.image !== disk.image)
        }
        #expect(visible.allSatisfy { $0.pixelHeight == 384 })
        await media.handleMemoryPressure(.normal)
        let restored = try #require(await media.serverImage(photos[0], namespace: scope, size: 384))
        #expect(await media.serverImage(photos[0], namespace: scope, size: 384)?.image === restored.image)
    }

    @Test func cachedServerPreviewsReduceOnlyMissingThumbnailsAndReuseTheLargerFileOnDisk() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appending(path: "cache")
        let media = MediaPipeline(cacheDirectory: cache)
        let scope = "peer|root|renderer|photos"
        let photos = (0..<4).map { index in
            RemotePhoto(id: "\(index)", files: [RemoteFile(name: "\(index).jpg", kind: .raster,
                revision: "v1", bytes: 123, modified: .distantPast)], ambiguous: false)
        }
        for (row, size) in zip(photos, [2048, 512, 384]) {
            let url = dir.appending(path: row.name)
            try writeRaster(at: url, type: .jpeg, width: size / 2, height: size, orientation: .up)
            let bytes = try Data(contentsOf: url)
            _ = try #require(await media.serverImage(row, namespace: scope, size: size, received: bytes))
        }
        try await waitForWrites(media)
        let before = try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted()
        #expect(before.count == 3)
        let batch = try await media.cachedServerPreviews(photos + [photos[1]], namespace: scope,
                                                         size: 384, preferPrimary: false)
        #expect(batch.missing == [photos[3]])
        #expect(batch.images.count == 3)
        for image in batch.images.values {
            #expect(image.pixelWidth == 192 && image.pixelHeight == 384 && !image.isNativeResolution)
        }
        let repeatImage = await media.serverImage(photos[0], namespace: scope, size: 384)
        #expect(repeatImage?.image === batch.images["0"]?.image)
        let reduced = try #require(await media.serverImage(photos[0], namespace: scope, size: 512))
        #expect(reduced.pixelHeight == 512)
        // A new pipeline has only the original three JPEGs to work from.
        let reopened = MediaPipeline(cacheDirectory: cache)
        let replay = try await reopened.cachedServerPreviews(Array(photos.prefix(3)), namespace: scope,
                                                             size: 384, preferPrimary: false)
        #expect(replay.missing.isEmpty && replay.images.count == 3)
        #expect(replay.images.values.allSatisfy { $0.pixelWidth == 192 && $0.pixelHeight == 384 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == before)
        try await reopened.forgetServerCache(peer: "peer")
        #expect(await reopened.serverImage(photos[0], namespace: scope, size: 384) == nil)
    }

    @Test func serverReductionRequiresCurrentUnambiguousPixelsAndRoomForTheThumbnail() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "photo.jpg")
        try writeRaster(at: url, type: .jpeg, width: 1024, height: 512, orientation: .up)
        let data = try Data(contentsOf: url)
        let scope = "peer|root|renderer|photos"
        let media = MediaPipeline(cacheDirectory: dir.appending(path: "cache"))
        func file(_ version: String) -> RemoteFile {
            RemoteFile(name: "photo.jpg", kind: .raster, revision: version, bytes: Int64(data.count), modified: .distantPast)
        }
        let row = RemotePhoto(id: "1", files: [file("v1")], ambiguous: false)
        let changed = RemotePhoto(id: "1", files: [file("v2")], ambiguous: false)
        let raw = RemoteFile(name: "photo.arw", kind: .raw, revision: "raw", bytes: 10, modified: .distantPast)
        let pair = RemotePhoto(id: "2", files: [raw, file("v1")], ambiguous: false)
        let ambiguous = RemotePhoto(id: "3", files: [file("v1")], ambiguous: true)
        for photo in [row, pair, ambiguous] {
            _ = try #require(await media.serverImage(photo, namespace: scope, size: 2048, received: data))
        }
        #expect(await media.serverImage(row, namespace: scope + "/other", size: 384) == nil)
        #expect(await media.serverImage(row, namespace: scope, size: 384, preferPrimary: true) == nil)
        #expect(await media.serverImage(row, namespace: scope, size: 1280) == nil)
        #expect(await media.serverImage(changed, namespace: scope, size: 384) == nil)
        let developed = try #require(await media.serverImage(pair, namespace: scope, size: 384))
        #expect(developed.pixelWidth == 384 && developed.pixelHeight == 192)
        #expect(await media.serverImage(pair, namespace: scope, size: 384, preferPrimary: true) == nil)
        let edited = RemotePhoto(id: pair.id, files: [raw, file("v2")], ambiguous: false)
        #expect(await media.serverImage(edited, namespace: scope, size: 384) == nil)
        let replaced = RemoteFile(name: raw.name, kind: .raw, revision: "new", bytes: 20, modified: .distantPast)
        let newPair = RemotePhoto(id: pair.id, files: [replaced, file("v1")], ambiguous: false)
        #expect(await media.serverImage(newPair, namespace: scope, size: 384) == nil)
        // A different crop and orientation for the primary must stay separate.
        try writeRaster(at: url, type: .jpeg, width: 512, height: 1024, orientation: .up)
        let portrait = try Data(contentsOf: url)
        _ = try #require(await media.serverImage(pair, namespace: scope, size: 2048, preferPrimary: true, received: portrait))
        let primary = try #require(await media.serverImage(pair, namespace: scope, size: 384, preferPrimary: true))
        #expect(primary.pixelHeight == 384 && primary.pixelWidth == 192)
        #expect(await media.serverImage(pair, namespace: scope, size: 384)?.image === developed.image)
        #expect(await media.serverImage(edited, namespace: scope, size: 384, preferPrimary: true) == nil)
        let uncertain = RemotePhoto(id: pair.id, files: pair.files, ambiguous: true)
        #expect(await media.serverImage(uncertain, namespace: scope, size: 384) == nil)
        #expect(await media.serverImage(ambiguous, namespace: scope, size: 384) == nil)
        await #expect(throws: RemoteError.self) {
            try await media.cachedServerPreviews([row, changed], namespace: scope, size: 512, preferPrimary: false)
        }
        try writeJPEG(at: url, orientation: .up)
        let tiny = try Data(contentsOf: url)
        _ = try #require(await media.serverImage(changed, namespace: scope, size: 2048, received: tiny))
        #expect(await media.serverImage(changed, namespace: scope, size: 384) == nil)
        await media.handleMemoryPressure(.critical)
        #expect(await media.serverImage(row, namespace: scope, size: 384) == nil)
        await media.handleMemoryPressure(.normal)
        #expect(await media.serverImage(row, namespace: scope, size: 384)?.pixelWidth == 384)
        let limited = MediaPipeline(cacheDirectory: dir.appending(path: "cache"), memoryLimit: 4096)
        #expect(await limited.serverImage(row, namespace: scope, size: 384) == nil)
    }

    private func waitForWrites(_ media: MediaPipeline) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while media.pendingServerWrites > 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        try #require(media.pendingServerWrites == 0)
    }

    @Test func queuedListingsRespectLatestValueEvictionAndAccountRemoval() async throws {
        let dir = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func listing(_ revision: String) -> RemoteFolder {
            RemoteFolder(path: [], children: [], photos: [], revision: revision)
        }
        let bytes = try JSONEncoder().encode(listing("1")).count
        let media = MediaPipeline(cacheDirectory: dir, diskLimit: 2 * bytes)
        await media.storeServerListing(listing("1"), key: "A|1")
        await media.storeServerListing(listing("2"), key: "A|1")
        #expect(await media.serverListing(for: "A|1")?.revision == "2")
        try await waitForWrites(media)
        await media.storeServerListing(listing("3"), key: "B|1")
        try await waitForWrites(media)
        await media.storeServerListing(listing("4"), key: "A|2")
        try await media.forgetServerCache(peer: "A")
        #expect(media.pendingServerWrites == 0)
        let reopened = MediaPipeline(cacheDirectory: dir)
        #expect(await reopened.serverListing(for: "A|1") == nil)
        #expect(await reopened.serverListing(for: "A|2") == nil)
        #expect(await reopened.serverListing(for: "B|1")?.revision == "3")
    }

    private func writeJPEG(at url: URL, orientation: CGImagePropertyOrientation) throws {
        try writeRaster(at: url, type: .jpeg, width: 96, height: 48, orientation: orientation)
    }

    private func writeRaster(at url: URL, type: UTType, width: Int, height: Int,
                             orientation: CGImagePropertyOrientation) throws {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, type.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(
            encoder, image, [kCGImagePropertyOrientation: orientation.rawValue,
                             kCGImageDestinationEmbedThumbnail: url.pathExtension == "HIF"] as CFDictionary
        )
        try #require(CGImageDestinationFinalize(encoder))
    }
}
