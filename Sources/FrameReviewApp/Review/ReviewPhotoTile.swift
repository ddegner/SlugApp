import AppKit
import FrameReviewCore

final class AccessiblePhotoTile: NSView {
    var onSelect: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    func setSelectionShadowVisible(_ visible: Bool) {
        guard let layer, (layer.shadowOpacity > 0) != visible else { return }
        // The image layer keeps its corner clip while this layer casts into the gutter.
        layer.masksToBounds = !visible
        if visible {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.76
            layer.shadowOffset = CGSize(width: 0, height: -4)
            layer.shadowRadius = 4.5
            updateSelectionShadowPath()
        } else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { updateSelectionShadowPath() }
    }

    private func updateSelectionShadowPath() {
        guard let layer, layer.shadowOpacity > 0 else { return }
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: layer.cornerRadius,
                                  cornerHeight: layer.cornerRadius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onSelect else { return false }
        onSelect()
        return true
    }
}

@objc(FrameReviewPhotoTile)
final class PhotoTile: NSCollectionViewItem {
    enum ImageState {
        case needsLoad
        case displayed
        case failed
    }

    private struct Presentation: Equatable {
        let primaryURL: URL
        let pairedRasterURL: URL?
        let picked: Bool
        let label: String
        let rating: Int?
        let selected: Bool
        let focused: Bool
        let appearance: NSAppearance.Name
        let accent: CGColor?
    }

    private let surface = AccessiblePhotoTile(frame: NSRect(x: 0, y: 0, width: 174, height: 181))
    private let pixelsView = NSView()
    private let overlay = PhotoTileOverlay()
    private static let imageBackground = NSColor.black.withAlphaComponent(0.22).cgColor
    private var lastPresentation: Presentation?
    private var zoomHighlightDismissal: Task<Void, Never>?
    private(set) var request: ReviewImageRequest?
    private var load: Task<Void, Never>?
    private weak var imageLease: FolderLease?
    private(set) var imageState: ImageState = .needsLoad
    #if FRAME_REVIEW_PROFILE_PREVIEW
    private(set) var profileLoads = 0
    #endif
    private(set) var captureID: String?
    private(set) var pendingIngestFilename: String?
    private weak var activeNameField: InlineNameField?

    func beginFilenameEditing(with event: NSEvent, filename: String, onCommit: @escaping (String) -> Void) -> Bool {
        guard pendingIngestFilename == nil else { return false }
        let point = overlay.convert(event.locationInWindow, from: nil)
        guard let hit = overlay.filenameHitFrame, hit.contains(point), let window = surface.window else { return false }
        activeNameField?.cancelEditing()
        let field = InlineNameField(
            frame: NSRect(x: hit.minX, y: hit.minY,
                          width: max(90, overlay.bounds.width - hit.minX - 3),
                          height: max(19, hit.height)),
            title: filename, label: "Filename", selectionMode: .stem, style: .contactSheet
        )
        let scrollDocument = surface.enclosingScrollView?.documentView
        field.restoreFocus = { [weak window, weak scrollDocument] in
            window?.makeFirstResponder(scrollDocument)
        }
        field.onCommit = { [weak self, weak field] name in
            if self?.activeNameField === field { self?.activeNameField = nil }
            field?.removeFromSuperview()
            onCommit(name)
        }
        field.onCancel = { [weak self, weak field] in
            if self?.activeNameField === field { self?.activeNameField = nil }
            field?.removeFromSuperview()
        }
        activeNameField = field
        surface.addSubview(field, positioned: .above, relativeTo: nil)
        field.focusImmediately()
        return true
    }

    var thumbnailImage: CGImage? {
        guard let image = pixelsView.layer?.contents, CFGetTypeID(image as CFTypeRef) == CGImage.typeID else { return nil }
        return (image as! CGImage)
    }

    var dragImage: NSImage? { thumbnailImage.map { NSImage(cgImage: $0, size: .zero) } }
    var showsThumbnailPlaceholder = false
    var imageReady: (() -> Void)?

    var accessibilitySelect: (() -> Void)? {
        didSet { surface.onSelect = accessibilitySelect }
    }

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        loadView()
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        surface.identifier = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")
        for element in [surface, pixelsView] { element.wantsLayer = true }
        surface.layer?.cornerRadius = 4
        surface.layer?.masksToBounds = true
        pixelsView.layer?.cornerRadius = 4
        pixelsView.layer?.contentsGravity = .resizeAspect
        pixelsView.layer?.backgroundColor = Self.imageBackground
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.button)
        for element in [pixelsView, overlay] {
            element.frame = surface.bounds
            element.autoresizingMask = [.width, .height]
            element.setAccessibilityElement(false)
            surface.addSubview(element)
        }
        overlay.layerContentsRedrawPolicy = .duringViewResize
        surface.onAppearanceChange = { [weak self] in
            self?.updateTileAppearance()
            self?.overlay.needsDisplay = true
        }
        view = surface
    }

    func showPendingIngest(filename: String) {
        _ = view
        guard pendingIngestFilename != filename else { return }
        clearPresentation()
        pendingIngestFilename = filename
        overlay.metadata = .init(filename: filename, rating: 0, tagged: false, label: nil,
                                 focused: false, selected: false)
        surface.toolTip = filename
        surface.setAccessibilityRole(.staticText)
        surface.setAccessibilityLabel(filename)
        updateTileAppearance()
    }

    func show(
        capture: PhotoCapture, request: ReviewImageRequest?, mark: LocalMark, rating: Int?, selected: Bool, focused: Bool,
        workspace: Workspace, lease: FolderLease, retainedThumbnail: CGImage? = nil,
        deferThumbnailUpgrade: @escaping () -> Bool = { false }
    ) {
        _ = view
        if pendingIngestFilename != nil {
            pendingIngestFilename = nil
            surface.setAccessibilityRole(.button)
        }
        captureID = capture.id
        let label = workspace.marksStore.entry(for: capture.id).portableLabel ?? (mark.label == .none ? "" : mark.label.title)
        updatePresentation(for: capture, mark: mark, label: label, rating: rating, selected: selected, focused: focused)
        guard let request else { return }
        let renewedAccess = imageLease !== lease
        imageLease = lease
        var sourceChanged = false
        if self.request != request {
            sourceChanged = self.request?.url != request.url || self.request?.revision != request.revision ||
                self.request?.isRAW != request.isRAW
            cancelVisible()
            self.request = request
            imageState = .needsLoad
        } else if renewedAccess, imageState != .displayed {
            cancelVisible()
            imageState = .needsLoad
        }
        guard imageState == .needsLoad else { return }
        if let cached = workspace.media.peekCachedGridThumbnail(for: request), display(cached) {
            cancelVisible()
            return
        }
        if sourceChanged {
            pixelsView.layer?.contents = retainedThumbnail ?? workspace.media.peekCachedThumbnail(for: request)?.image
        } else if pixelsView.layer?.contents == nil, let retainedThumbnail {
            pixelsView.layer?.contents = retainedThumbnail
        }
        guard load == nil else { return }
        updateThumbnailPresentation()
        #if FRAME_REVIEW_PROFILE_PREVIEW
        profileLoads += 1
        #endif
        let priority: ReviewImagePriority = .visible
        load = Task(priority: .userInitiated) { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            do {
                let useLocalGridParallelism = priority == .visible && lease.isOnInternalVolume
                if useLocalGridParallelism, self?.pixelsView.layer?.contents == nil,
                   let embedded = await workspace.media.embeddedGridThumbnail(for: request),
                   !Task.isCancelled, let self, self.request == request {
                    pixelsView.layer?.contents = embedded.image
                    updateThumbnailPresentation()
                    imageReady?()
                }
                if useLocalGridParallelism, self?.pixelsView.layer?.contents != nil {
                    // While sweeping, sharpen only tiles that are still visible after the motion slows.
                    while deferThumbnailUpgrade() {
                        try await Task.sleep(for: .milliseconds(60))
                    }
                }
                let result = try await workspace.media.image(
                    for: request, priority: priority, useLocalGridParallelism: useLocalGridParallelism
                )
                guard !Task.isCancelled, let self, self.request == request else { return }
                display(result)
                load = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.request == request else { return }
                imageState = .failed
                updateThumbnailPresentation()
                load = nil
            }
        }
    }

    func flashZoomHighlight() {
        overlay.showsZoomHighlight = true
        zoomHighlightDismissal?.cancel()
        zoomHighlightDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(420)) }
            catch { return }
            self?.overlay.showsZoomHighlight = false
            self?.zoomHighlightDismissal = nil
        }
    }

    private func updatePresentation(
        for capture: PhotoCapture, mark: LocalMark, label: String, rating: Int?, selected: Bool, focused: Bool
    ) {
        let primary = capture.primary
        let accent = selected || focused ? NSColor.controlAccentColor.cgColor : nil
        let presentation = Presentation(
            primaryURL: primary.url, pairedRasterURL: primary.kind == .raw ? capture.raster?.url : nil,
            picked: mark.picked, label: label, rating: rating, selected: selected, focused: focused,
            appearance: surface.effectiveAppearance.name, accent: accent
        )
        guard presentation != lastPresentation else { return }
        lastPresentation = presentation

        overlay.metadata = PhotoTileOverlay.Metadata(
            filename: capture.filename, rating: rating ?? 0, tagged: mark.picked,
            label: LocalLabel.swatchColor(for: label), focused: focused, selected: selected
        )
        let description = PhotoAccessibilityDescription(
            filename: capture.filename, format: capture.formatLabel, selected: selected,
            tagged: mark.picked, rating: rating, label: label)
        surface.toolTip = description.summary
        surface.setAccessibilityLabel([capture.filename, capture.formatLabel].joined(separator: ", "))
        surface.setAccessibilityValue(description.value)
        updateTileAppearance()
    }

    private func updateTileAppearance() {
        let selected = lastPresentation?.selected == true
        let focused = lastPresentation?.focused == true
        let usesDarkTheme = ReviewTheme.isDark(surface.effectiveAppearance)
        overlay.usesDarkTheme = usesDarkTheme
        surface.effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = usesDarkTheme ? ReviewTheme.selectedTile : NSColor.controlBackgroundColor
            let tint = selected ? base.blended(withFraction: 0.12, of: .controlAccentColor) : nil
            surface.layer?.backgroundColor = usesDarkTheme && !selected ? nil : (tint ?? base).cgColor
            if usesDarkTheme {
                surface.layer?.borderColor = nil
                surface.layer?.borderWidth = 0
            } else {
                surface.layer?.borderColor = selected ? NSColor.controlAccentColor.cgColor : nil
                surface.layer?.borderWidth = selected ? (focused ? 2 : 1.5) : 0
            }
        }
        let showsShadow = usesDarkTheme && selected
        pixelsView.layer?.masksToBounds = showsShadow
        surface.setSelectionShadowVisible(showsShadow)
        updateThumbnailPresentation()
    }

    private func updateThumbnailPresentation() {
        guard let layer = pixelsView.layer else { return }
        let waitingForIngest = pendingIngestFilename != nil
        let placeholder = waitingForIngest || (showsThumbnailPlaceholder && lastPresentation != nil && layer.contents == nil)
        let unavailable = placeholder && imageState == .failed
        overlay.thumbnailUnavailable = unavailable
        var background = overlay.usesDarkTheme ? nil : Self.imageBackground
        if placeholder {
            surface.effectiveAppearance.performAsCurrentDrawingAppearance {
                background = NSColor.labelColor.withAlphaComponent(0.075).cgColor
            }
        }
        if layer.backgroundColor != background { layer.backgroundColor = background }

        let status: String? = if waitingForIngest { "Waiting for ingest" }
            else if placeholder { unavailable ? "Thumbnail unavailable" : "Thumbnail loading" }
            else { nil }
        if lastPresentation?.focused == true {
            surface.setAccessibilityHelp(status.map { "Current frame, \($0)" } ?? "Current frame")
        } else {
            surface.setAccessibilityHelp(status)
        }
    }

    @discardableResult
    private func display(_ image: ReviewImage) -> Bool {
        guard let layer = pixelsView.layer, request != nil else { return false }
        layer.contents = image.image
        imageState = .displayed
        updateThumbnailPresentation()
        imageReady?()
        return true
    }

    func cancelVisible() {
        load?.cancel()
        load = nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearPresentation()
        updateTileAppearance()
    }

    private func clearPresentation() {
        activeNameField?.cancelEditing()
        activeNameField = nil
        cancelVisible()
        zoomHighlightDismissal?.cancel()
        zoomHighlightDismissal = nil
        overlay.showsZoomHighlight = false
        captureID = nil
        pendingIngestFilename = nil
        lastPresentation = nil
        request = nil
        imageLease = nil
        imageState = .needsLoad
        pixelsView.layer?.contents = nil
        overlay.metadata = nil
        surface.toolTip = nil
        surface.setAccessibilityRole(.button)
        surface.setAccessibilityLabel(nil)
        surface.setAccessibilityValue(nil)
        accessibilitySelect = nil
        imageReady = nil
    }
}
