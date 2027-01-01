import AppKit
import FrameReviewCore

/// Keep a solid matte under the image, leaving the space around it clear for selection.
final class PhotoPixelsView: NSView {
    var imageArea = CGRect.zero { didSet { if imageArea != oldValue { fitImage() } } }
    var image: CGImage? {
        didSet {
            layer?.contents = image
            fitImage()
            updateMatte()
        }
    }
    var placeholder: CGColor? { didSet { updateMatte() } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMatte()
    }

    private var needsMatte: Bool {
        guard let image else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    private func updateMatte() {
        guard needsMatte else { layer?.backgroundColor = image == nil ? placeholder : nil; return }
        let matte = ReviewTheme.isDark(effectiveAppearance) ? ReviewTheme.canvas : NSColor.white
        layer?.backgroundColor = matte.cgColor
    }

    private func fitImage() {
        guard needsMatte, let image, !imageArea.isEmpty else { frame = imageArea; return }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let scale = min(imageArea.width / width, imageArea.height / height)
        frame = imageArea.insetBy(dx: (imageArea.width - width * scale) / 2,
                                 dy: (imageArea.height - height * scale) / 2)
    }
}

final class AccessiblePhotoTile: PhotoHoverSurface {
    var onPress: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    let pixelsView = PhotoPixelsView()

    override func layout() {
        super.layout()
        pixelsView.imageArea = PhotoTileGeometry(bounds).imageArea
    }

    override func accessibilityLabel() -> String? {
        photoHelp?()?.accessibilityLabel ?? toolTip
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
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
        let filename: String
        let keepExtension: Bool
        let picked: Bool
        let label: String
        let rating: Int?
        let selected: Bool
        let focused: Bool
    }

    private let surface = AccessiblePhotoTile(frame: NSRect(x: 0, y: 0, width: 174, height: 181))
    private var pixelsView: PhotoPixelsView { surface.pixelsView }
    private let overlay = PhotoTileOverlay()
    private var lastPresentation: Presentation?
    var thumbnailMetadata: PhotoTileOverlay.Metadata? { overlay.metadata }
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

    func applyWindowContrast(_ contrast: ReviewWindowContrast) {
        overlay.alphaValue = contrast.controls
    }

    func beginFilenameEditing(with event: NSEvent, filename: String, onCommit: @escaping (String) -> Void) -> Bool {
        guard pendingIngestFilename == nil else { return false }
        let point = overlay.convert(event.locationInWindow, from: nil)
        guard let hit = overlay.filenameHitFrame, hit.contains(point), let window = surface.window else { return false }
        surface.endPhotoHover()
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

    var thumbnailImage: CGImage? { pixelsView.image }

    var dragImage: NSImage? { thumbnailImage.map { NSImage(cgImage: $0, size: .zero) } }
    var showsThumbnailPlaceholder = false
    var imageReady: (() -> Void)?

    var accessibilityPress: (() -> Void)? {
        didSet { surface.onPress = accessibilityPress }
    }

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        loadView()
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        surface.identifier = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")
        for element in [surface, pixelsView] { element.wantsLayer = true }
        pixelsView.layer?.contentsGravity = .resizeAspect
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.cell)
        pixelsView.imageArea = PhotoTileGeometry(surface.bounds).imageArea
        overlay.frame = surface.bounds
        overlay.autoresizingMask = [.width, .height]
        for element in [pixelsView, overlay] {
            element.setAccessibilityElement(false)
            surface.addSubview(element)
        }
        overlay.layerContentsRedrawPolicy = .duringViewResize
        overlay.usesDarkTheme = ReviewTheme.isDark(surface.effectiveAppearance)
        surface.onAppearanceChange = { [weak self] in
            guard let self else { return }
            overlay.usesDarkTheme = ReviewTheme.isDark(surface.effectiveAppearance)
            updateThumbnailPresentation()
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
        updateThumbnailPresentation()
    }

    func matchesSelection(selected: Bool, focused: Bool) -> Bool {
        guard let lastPresentation, imageState != .needsLoad || load != nil else { return false }
        return lastPresentation.selected == selected && lastPresentation.focused == focused
    }

    func show(
        capture: PhotoCapture, request: ReviewImageRequest?, selected: Bool, focused: Bool,
        workspace: Workspace, lease: FolderLease, tab: ReviewTab? = nil, retainedThumbnail: CGImage? = nil,
        deferThumbnailUpgrade: @escaping () -> Bool = { false }
    ) {
        _ = view
        if pendingIngestFilename != nil {
            pendingIngestFilename = nil
            surface.toolTip = nil
            surface.setAccessibilityRole(.cell)
        }
        if captureID != capture.id { surface.endPhotoHover() }
        captureID = capture.id
        surface.photoHelp = { [weak self, weak workspace, weak tab] in
            guard let self, activeNameField == nil else { return nil }
            return workspace?.photoToolTip(for: capture, in: tab, thumbnailUnavailable: imageState == .failed)
        }
        let filename = workspace.displayFilename(for: capture)
        updatePresentation(filename: filename, keepExtension: tab?.keepsExtensionInTileLabel(for: filename) ?? false,
                           entry: workspace.marksStore.entry(for: capture.id), selected: selected, focused: focused)
        guard let request else { return }
        let renewedAccess = imageLease !== lease
        imageLease = lease
        var sourceChanged = false
        if self.request != request {
            sourceChanged = self.request?.hasSameSource(as: request) != true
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
            pixelsView.image = retainedThumbnail ?? workspace.media.peekCachedThumbnail(for: request)?.image
        } else if pixelsView.image == nil, let retainedThumbnail {
            pixelsView.image = retainedThumbnail
        }
        if load != nil {
            if focused, pixelsView.image == nil, let interim = workspace.media.peekFocusedThumbnail(for: request) {
                pixelsView.image = interim.image
                updateThumbnailPresentation()
                imageReady?()
            }
            return
        }
        updateThumbnailPresentation()
        #if FRAME_REVIEW_PROFILE_PREVIEW
        profileLoads += 1
        #endif
        let priority: ReviewImagePriority = .visible
        load = Task(priority: .userInitiated) { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            do {
                let useLocalGridParallelism = lease.isOnInternalVolume
                if self?.pixelsView.image == nil,
                   let embedded = await workspace.media.embeddedGridThumbnail(for: request),
                   !Task.isCancelled, let self, self.request == request, imageLease === lease,
                   captureID == capture.id, pixelsView.image == nil {
                    pixelsView.image = embedded.image
                    updateThumbnailPresentation()
                    imageReady?()
                }
                if self?.pixelsView.image != nil {
                    // While sweeping, sharpen only tiles that are still visible after the motion slows.
                    while deferThumbnailUpgrade() {
                        try await Task.sleep(for: .milliseconds(60))
                    }
                }
                let result = try await workspace.media.displayImage(
                    for: request, priority: priority, useLocalGridParallelism: useLocalGridParallelism,
                    canBorrowFit: { [weak self] in self?.lastPresentation?.focused == true }
                ) { [weak self] interim in
                    guard let self, self.request == request, imageLease === lease, captureID == capture.id,
                          load != nil, pixelsView.image == nil else { return }
                    pixelsView.image = interim.image
                    updateThumbnailPresentation()
                    imageReady?()
                }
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

    private func updatePresentation(filename: String, keepExtension: Bool, entry: ReviewMarksEntry, selected: Bool, focused: Bool) {
        let presentation = Presentation(
            filename: filename, keepExtension: keepExtension, picked: entry.displayedTag, label: entry.displayedLabel,
            rating: entry.displayedRating, selected: selected, focused: focused
        )
        guard presentation != lastPresentation else { return }
        lastPresentation = presentation

        overlay.metadata = PhotoTileOverlay.Metadata(
            filename: filename, keepExtension: keepExtension, rating: presentation.rating ?? 0, tagged: presentation.picked,
            label: LocalLabel.swatchColor(for: presentation.label), focused: focused, selected: selected
        )
        surface.setAccessibilitySelected(selected)
        surface.setAccessibilityValue(entry.accessibilityValue(selected: selected))
        updateThumbnailPresentation()
    }

    private func updateThumbnailPresentation() {
        let waitingForIngest = pendingIngestFilename != nil
        let placeholder = waitingForIngest || (showsThumbnailPlaceholder && lastPresentation != nil && pixelsView.image == nil)
        let unavailable = placeholder && imageState == .failed
        overlay.thumbnailUnavailable = unavailable
        var background: CGColor?
        if placeholder {
            surface.effectiveAppearance.performAsCurrentDrawingAppearance {
                background = NSColor.labelColor.withAlphaComponent(0.075).cgColor
            }
        }
        if pixelsView.placeholder != background { pixelsView.placeholder = background }

        let status: String? = if waitingForIngest { "Waiting for ingest" }
            else if placeholder { unavailable ? "Thumbnail unavailable" : "Thumbnail loading" }
            else { nil }
        if lastPresentation?.focused == true {
            surface.setAccessibilityHelp(status.map { "Current photo, \($0)" } ?? "Current photo")
        } else {
            surface.setAccessibilityHelp(status)
        }
    }

    @discardableResult
    private func display(_ image: ReviewImage) -> Bool {
        guard request != nil else { return false }
        pixelsView.image = image.image
        imageState = .displayed
        updateThumbnailPresentation()
        imageReady?()
        return true
    }

    func waitForThumbnail() async {
        await load?.value
    }

    func cancelVisible() {
        load?.cancel()
        load = nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearPresentation()
        updateThumbnailPresentation()
    }

    private func clearPresentation() {
        surface.endPhotoHover()
        activeNameField?.cancelEditing()
        activeNameField = nil
        cancelVisible()
        captureID = nil
        pendingIngestFilename = nil
        lastPresentation = nil
        request = nil
        imageLease = nil
        imageState = .needsLoad
        pixelsView.image = nil
        overlay.metadata = nil
        surface.photoHelp = nil
        surface.toolTip = nil
        surface.setAccessibilityRole(.cell)
        surface.setAccessibilitySelected(false)
        surface.setAccessibilityValue(nil)
        accessibilityPress = nil
        imageReady = nil
    }
}
