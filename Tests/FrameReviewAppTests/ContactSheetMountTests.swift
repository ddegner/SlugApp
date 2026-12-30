import AppKit
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct ContactSheetMountTests {
    private let grid = ContactSheetZoomSizing(width: 944).grid(forPreference: 174)

    private func bitmapContext() throws -> CGContext {
        try #require(CGContext(data: nil, width: 96, height: 48, bitsPerComponent: 8, bytesPerRow: 384,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func testPhoto() throws -> CGImage {
        let context = try bitmapContext()
        let colors: [NSColor] = [.white, .black, .red, .green, .blue, .cyan.withAlphaComponent(0.4)]
        for (index, color) in colors.enumerated() {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: index * 16, y: 0, width: 16, height: 48))
        }
        return try #require(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let context = try bitmapContext()
        context.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 48))
        let data = Data(bytes: try #require(context.data), count: 384 * 48)
        // A blank or purely monochrome render must never count as a match.
        #expect(Array(data[32..<36]) == [255, 255, 255, 255])
        #expect(Array(data[96..<100]) == [0, 0, 0, 255])
        #expect(Array(data[160..<164]) == [255, 0, 0, 255])
        #expect(data[355] == 255)
        return data
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func photoPixelsStayConstantAcrossWindowAndPaneFocus(_ scheme: ColorScheme) throws {
        let image = try testPhoto()
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let surface = try #require(tile.view as? AccessiblePhotoTile)
        surface.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let photo = surface.pixelsView
        photo.imageArea = CGRect(x: 0, y: 0, width: 96, height: 96)
        photo.image = image
        #expect(photo.frame == CGRect(x: 0, y: 24, width: 96, height: 48))
        let active = ReviewPalette(dark: scheme == .dark, active: true, increased: false)
        let inactive = ReviewPalette(dark: scheme == .dark, active: false, increased: false)
        #expect((active.sheet == inactive.sheet) == (scheme == .dark))
        #expect(active.selection(focused: false) == inactive.selection(focused: true))
        #expect(active.selection(focused: true) != inactive.selection(focused: true))

        @MainActor func render(active: Bool, subdued: Bool) throws -> [Data] {
            let palette = ReviewPalette(dark: scheme == .dark, active: active, increased: false)
            let contrast = ReviewWindowContrast(active: active, increased: false, subdued: subdued)
            tile.applyWindowContrast(contrast)
            #expect(tile.thumbnailImage === image)
            let context = try bitmapContext()
            context.setFillColor(palette.sheet.cgColor)
            context.fill(photo.bounds)
            try #require(photo.layer).render(in: context)
            var results = [try pixels(#require(context.makeImage()))]
            for filmstrip in [false, true] {
                let renderer = ImageRenderer(content: ReviewFittedPhoto(image: image, filmstrip: filmstrip)
                    .frame(width: 96, height: 48)
                    .background { ReviewSheetBackground(preview: filmstrip) }
                    .environment(\.colorScheme, scheme)
                    .environment(\.appearsActive, active)
                    .environment(\.reviewPhotosSubdued, subdued))
                results.append(try pixels(#require(renderer.cgImage)))
            }
            return results
        }

        let initial = try render(active: true, subdued: false)
        for (active, subdued) in [(true, true), (false, false), (false, true), (true, false)] {
            let other = try render(active: active, subdued: subdued)
            #expect(initial == other)
        }
    }

    @Test(arguments: [true, false])
    func blackFilmstripLabelHasAnEdgeOnDarkPhotos(_ active: Bool) throws {
        let store = ReviewMarksStore()
        store.setLocalMark(LocalMark(picked: false, label: .trash), for: "photo")
        let renderer = ImageRenderer(content: FilmstripMarks(entry: store.entry(for: "photo"), width: 96)
            .background(Color.black)
            .environment(\.appearsActive, active))
        renderer.scale = 3
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let mid = bitmap.pixelsHigh / 2
        let row = (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: mid)?.usingColorSpace(.sRGB)?.redComponent }
        #expect(row[row.count / 2] < 0.1)
        #expect(row.filter { $0 > 0.35 }.count >= 2)
    }

    private func elementCount(_ type: CGPathElementType, in path: CGPath) -> Int {
        var count = 0
        path.applyWithBlock { if $0.pointee.type == type { count += 1 } }
        return count
    }

    @Test func adjacentSelectionsShareAnOversizedMount() throws {
        try #require(grid.columns == 5)
        for indices: Set<Int> in [[0], [0, 1, 2], [4, 9, 14], [0, 1, 5, 6]] {
            let fill = ContactSheetMounts.selectionPath(grid: grid, rows: 0..<3, selected: indices)
            #expect(elementCount(.addQuadCurveToPoint, in: fill) == 4)
            let box = fill.boundingBoxOfPath
            #expect(fill.contains(CGPoint(x: box.midX, y: box.midY + 0.25)))
            for index in indices {
                #expect(box.contains(grid.frame(at: index).insetBy(dx: -2, dy: -2)))
            }
        }
    }

    @Test func gapsDiagonalsAndLineBreaksKeepSeparateMounts() {
        for indices: Set<Int> in [[0, 2], [0, 6], [4, 5], [4, 14]] {
            let fill = ContactSheetMounts.selectionPath(grid: grid, rows: 0..<3, selected: indices)
            #expect(elementCount(.addQuadCurveToPoint, in: fill) == 8)
            let box = fill.boundingBoxOfPath
            #expect(!fill.contains(CGPoint(x: box.midX, y: box.midY)))
        }
        let ell = ContactSheetMounts.selectionPath(grid: grid, rows: 0..<2, selected: [0, 1, 5])
        #expect(elementCount(.addQuadCurveToPoint, in: ell) == 5)
        let missing = grid.frame(at: 6)
        #expect(!ell.contains(CGPoint(x: missing.midX, y: missing.midY)))
    }

    @Test func fourRoundedCornersFollowFocusAcrossTheSelectionBoundary() throws {
        let mounts = ContactSheetMounts()
        let layers = try #require(mounts.layer?.sublayers?.compactMap { $0 as? CAShapeLayer })
        try #require(layers.count == 3)
        mounts.applyAppearance(dark: true, increasedContrast: false)
        let corners = layers[2]
        #expect(corners.fillColor == nil)
        #expect(corners.lineCap == .round)
        #expect(corners.lineWidth == 2)
        let viewport = CGRect(x: 0, y: 0, width: grid.viewportWidth, height: 540)
        var ids = (0..<15).map(String.init)
        let selection = Set(ids.dropLast())
        for index in [6, 8, 14] {
            mounts.update(grid: grid, viewport: viewport, ids: ids, selection: selection, focus: ids[index], force: true)
            let path = try #require(corners.path)
            #expect(elementCount(.moveToPoint, in: path) == 4)
            #expect(elementCount(.addQuadCurveToPoint, in: path) == 4)
            let tile = grid.frame(at: index)
            #expect(path.boundingBoxOfPath == tile.insetBy(dx: -1, dy: -1))
            let fill = try #require(layers[0].path)
            #expect(fill.contains(CGPoint(x: tile.midX, y: tile.midY)) == selection.contains(ids[index]))
        }
        // Reordering a fully selected row can move the same photo without changing the fill.
        for index in [6, 7] {
            mounts.update(grid: grid, viewport: viewport, ids: ids, selection: selection, focus: "6", force: true)
            #expect(corners.path == ContactSheetMounts.cornerPath(for: grid.frame(at: index)))
            ids.swapAt(6, 7)
        }
    }

    @Test func cornersFollowAnUnselectedPhotoThroughScrollingAndFiltering() throws {
        let mounts = ContactSheetMounts()
        let ids = (0..<100).map(String.init)
        let backing = try #require(mounts.layer?.sublayers?.first as? CAShapeLayer)
        let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
        let viewport = CGRect(x: 0, y: 0, width: grid.viewportWidth, height: 340)
        let expected = ContactSheetMounts.cornerPath(for: grid.frame(at: 1))
        for row in [0, 10, 0] {
            mounts.update(grid: grid, viewport: viewport.offsetBy(dx: 0, dy: grid.y(of: row)),
                          ids: ids, selection: [], focus: ids[1], force: false)
            #expect(backing.path == nil)
            #expect(corners.path == (row == 0 ? expected : nil))
        }
        mounts.update(grid: grid, viewport: viewport, ids: Array(ids.dropFirst(2)),
                      selection: [], focus: ids[1], force: true)
        #expect(corners.path == nil)
    }

    @Test(arguments: [36, 56, 82, 174, 442])
    func roundedCornersLeaveTheMiddleOfEachEdgeOpen(_ size: Int) {
        let side = CGFloat(size)
        let tile = CGRect(x: 0, y: 0, width: side, height: side)
        let outset = OriginalAspectGeometry.spacing / 2
        let mount = tile.insetBy(dx: -outset, dy: -outset)
        let path = ContactSheetMounts.cornerPath(for: tile)
        let stroke = path.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
        #expect(elementCount(.addQuadCurveToPoint, in: path) == 4)
        #expect(mount.contains(stroke.boundingBoxOfPath))
        let middle = mount.width / 4
        #expect(!stroke.intersects(CGPath(rect: mount.insetBy(dx: middle, dy: 0), transform: nil)))
        #expect(!stroke.intersects(CGPath(rect: mount.insetBy(dx: 0, dy: middle), transform: nil)))
    }

    @Test(arguments: FilmstripPosition.allCases)
    func filmstripUsesRoundedFocusCornersInsideEachPhoto(_ position: FilmstripPosition) throws {
        let layout = OriginalAspectGeometry(itemCount: 3, viewportExtent: 112, preferredWidth: 106,
                                            filmstrip: true, filmstripPosition: position) { [0.5, 1, 3][$0] }
        let frames = layout.frames.map { $0.divided(atDistance: OriginalAspectGeometry.filmstripNameHeight, from: .maxYEdge).remainder }
        try #require(frames.count == 3 && frames[1].width == frames[1].height)
        for frame in frames {
            let path = FilmstripCorners().path(in: frame).cgPath
            #expect(elementCount(.moveToPoint, in: path) == 4)
            #expect(elementCount(.addQuadCurveToPoint, in: path) == 4)
            #expect(path.boundingBoxOfPath == frame.insetBy(dx: 3, dy: 3))
            let outline = path.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 1)
            #expect(frame.contains(outline.boundingBoxOfPath))
        }
        let square = frames[1].insetBy(dx: 3, dy: 3)
        let arm = max(15, square.width * 0.18)
        #expect(FilmstripCorners().path(in: frames[1]).cgPath == ContactSheetMounts.cornerPath(in: square, arm: arm))
    }

    @Test(arguments: [false, true])
    func filmstripFocusRemainsVisibleOnBlackAndWhitePhotos(bright: Bool) throws {
        let renderer = ImageRenderer(content: FilmstripFocusIndicator()
            .frame(width: 120, height: 80)
            .background(bright ? Color.white : Color.black)
            .environment(\.appearsActive, true))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        for x in [20, bitmap.pixelsWide - 21] {
            for y in [6, bitmap.pixelsHigh - 7] {
                let white = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let edge = try #require(bitmap.colorAt(x: x, y: y < 10 ? 1 : bitmap.pixelsHigh - 2)?.usingColorSpace(.sRGB))
                #expect(white.redComponent > 0.95)
                #expect(edge.redComponent < 0.5)
            }
        }
        let middle = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 6)?.usingColorSpace(.sRGB))
        #expect(bright ? middle.redComponent > 0.95 : middle.redComponent < 0.05)
    }

    @Test(arguments: [44, 55, 68, 123])
    func filmstripMarksFitBetweenTheFocusCorners(_ width: Int) throws {
        let store = ReviewMarksStore()
        store.setLocalMark(LocalMark(picked: true, label: .blue), for: "photo")
        store.setRating(5, for: "photo")
        let renderer = ImageRenderer(content: FilmstripMarks(entry: store.entry(for: "photo"), width: CGFloat(width))
            .padding(6))
        renderer.proposedSize = ProposedViewSize(width: CGFloat(width), height: 42)
        let marks = try #require(renderer.cgImage)
        #expect(marks.width <= width)
        #expect(marks.height <= 42)
    }

    @Test func increasedContrastOutlinesTheGroupAndPreservesTheCurrentFrame() throws {
        let mounts = ContactSheetMounts()
        mounts.update(grid: grid, viewport: CGRect(x: 0, y: 0, width: grid.viewportWidth, height: 500),
                      ids: ["a", "b"], selection: ["a", "b"], focus: "b", force: true)
        let layers = try #require(mounts.layer?.sublayers?.compactMap { $0 as? CAShapeLayer })
        try #require(layers.count == 3)
        let original = try #require(layers[0].path)
        for dark in [false, true] {
            mounts.applyAppearance(dark: dark, increasedContrast: false)
            let normal = try #require(layers[0].fillColor)
            #expect(layers[1].path == nil)
            mounts.applyAppearance(dark: dark, increasedContrast: true)
            #expect(layers[0].fillColor != normal)
            #expect(layers[0].path == original)
            #expect(layers[1].strokeColor != nil)
            #expect(layers[1].path?.boundingBoxOfPath == original.boundingBoxOfPath)
            #expect(layers[2].lineWidth == 3)
            #expect(layers[2].path == ContactSheetMounts.cornerPath(for: grid.frame(at: 1)))
        }
    }

    @Test func reflowJoinsNewNeighborsWithoutASelectionChange() throws {
        let mounts = ContactSheetMounts()
        let ids = (0..<10).map(String.init)
        let narrower = ContactSheetZoomSizing(width: 760).grid(forPreference: 174)
        try #require(grid.columns == 5 && narrower.columns == 4)
        let backing = try #require(mounts.layer?.sublayers?.first as? CAShapeLayer)
        let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
        for layout in [grid, narrower, grid] {
            let viewport = CGRect(x: 0, y: 0, width: layout.viewportWidth, height: 540)
            mounts.update(grid: layout, viewport: viewport, ids: ids, selection: ["0", "4"], focus: "4", force: false)
            let fill = try #require(backing.path)
            #expect(elementCount(.addQuadCurveToPoint, in: fill) == (layout.columns == 4 ? 4 : 8))
            #expect(corners.path == ContactSheetMounts.cornerPath(for: layout.frame(at: 4)))
        }
    }

    @Test func scrollingDoesNotCapASelectionThatContinuesOffscreen() throws {
        let ids = (0..<10_000).map(String.init)
        let mounts = ContactSheetMounts()
        let selection = Set(ids)
        let backing = try #require(mounts.layer?.sublayers?.first as? CAShapeLayer)
        let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
        for row in [0, 45, 1998] {
            let viewport = CGRect(x: 0, y: grid.y(of: row), width: grid.viewportWidth, height: 340)
            mounts.update(grid: grid, viewport: viewport, ids: ids, selection: selection, focus: "227", force: false)
            let fill = try #require(backing.path)
            #expect(fill.boundingBoxOfPath.height <= 5 * grid.rowPitch)
            #expect(fill.boundingBoxOfPath.contains(CGPoint(x: viewport.midX, y: viewport.midY)))
            #expect(elementCount(.addQuadCurveToPoint, in: fill) == (row == 45 ? 0 : 2))
            #expect((corners.path != nil) == (row == 45))
        }
    }

    @Test func photosShareACenterAndClearTheCaption() throws {
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let surface = try #require(tile.view as? AccessiblePhotoTile)
        for side: CGFloat in [96, 174, 442] {
            surface.frame = CGRect(x: 0, y: 0, width: side, height: side)
            surface.layoutSubtreeIfNeeded()
            let image = surface.pixelsView
            #expect(image.layer?.contentsGravity == .resizeAspect)
            #expect(image.frame.midX == side / 2)
            #expect(image.frame.midY == (side + 18) / 2)
            #expect(image.frame.minY > 18)
        }
    }

    @Test func filenameKeepsItsHitTargetAndHasNoSeparateFocusMarker() throws {
        let overlay = PhotoTileOverlay(frame: CGRect(x: 0, y: 0, width: 174, height: 174))
        var targets = Set<CGRect>()
        var focusedLabels = Set<Data>()
        for (selected, focused) in [(false, false), (false, true), (true, true), (true, false)] {
            let bitmap = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
            overlay.metadata = .init(filename: "20261115_Editorial_1024.jpg", rating: 4, tagged: true,
                                     label: .red, focused: focused, selected: selected)
            overlay.cacheDisplay(in: overlay.bounds, to: bitmap)
            targets.insert(try #require(overlay.filenameHitFrame))
            if focused { focusedLabels.insert(try #require(bitmap.representation(using: .png, properties: [:]))) }
        }
        #expect(targets.count == 1)
        #expect(focusedLabels.count == 1)
    }

    @Test func filenameMeasurementsFollowTileReuseAndRatingChanges() throws {
        let overlay = PhotoTileOverlay(frame: CGRect(x: 0, y: 0, width: 174, height: 174))
        let bitmap = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        func hit(_ name: String, rating: Int = 0) throws -> CGRect {
            overlay.metadata = .init(filename: name, rating: rating, tagged: false, label: nil,
                                     focused: false, selected: false)
            overlay.cacheDisplay(in: overlay.bounds, to: bitmap)
            return try #require(overlay.filenameHitFrame)
        }

        let short = try hit("É_2.jpg")
        let name = "20261216_Degner_Photo_1024.jpg"
        let long = try hit(name)
        let rated = try hit(name, rating: 5)
        #expect(short.width < long.width)
        #expect(rated.width < long.width)
        #expect(rated.minY == long.minY)
        #expect(try hit(name) == long)
        #expect(try hit("É_2.jpg") == short)
    }
}
