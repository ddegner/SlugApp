import AppKit
import FrameReviewCore
import SwiftUI

struct PreviewEyeZoomCommand {
    static let shortcut = KeyboardShortcut("e", modifiers: [.command, .shift])
    let isEnabled: Bool
    let perform: () -> Void
}

extension FocusedValues {
    @Entry var previewFilmstrip: Binding<Bool>?
    @Entry var previewEyeZoom: PreviewEyeZoomCommand?
}

struct PreviewWindowView: View {
    let workspace: Workspace
    @AppStorage("reviewPreviewShowsFolders") private var showsFolders = false
    @AppStorage("reviewPreviewShowsDetails") private var showsDetails = true
    @State private var showsFilmstrip = true
    @State private var foldersHaveFocus = false

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.mode == .compare ? .compare : .preview
        let hasReview = tab?.canReviewPhotos == true
        let footerSpace = hasReview ? PreviewView.footerHeight : 0
        let footerOutsets = EdgeInsets(
            top: 0,
            leading: showsFolders ? -(ReviewSidePane.folders.width + 1) : 0,
            bottom: 0,
            trailing: showsDetails ? -(ReviewSidePane.details.width + 1) : 0
        )
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let focusCommandsBlocked = commandsBlocked || tab?.focused == nil

        HStack(spacing: 0) {
            if showsFolders {
                FolderSidebarView(workspace: workspace, window: .preview, onFocusChange: { foldersHaveFocus = $0 })
                    .reviewSidePane(.folders)
                    .padding(.bottom, footerSpace)
                Divider().frame(width: 1).padding(.bottom, footerSpace)
            }

            if let tab, tab.canReviewPhotos {
                PreviewView(workspace: workspace, tab: tab, mode: mode, showsFilmstrip: showsFilmstrip,
                            footerOutsets: footerOutsets)
                    .id(tab.id)
                    .zIndex(1)
            } else {
                VStack(spacing: 0) {
                    if let tab {
                        ReviewFolderUnavailableView(workspace: workspace, tab: tab)
                    } else {
                        ContentUnavailableView("No Folder Open", systemImage: "photo.on.rectangle.angled")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    WorkspaceOperationStatus(workspace: workspace, standalone: true)
                }
            }

            if showsDetails {
                Divider().frame(width: 1).padding(.bottom, footerSpace)
                Group {
                    if let tab, tab.canReviewPhotos {
                        MetadataInspector(workspace: workspace, tab: tab, surfaceMode: mode, showsTemplate: false)
                            .id(tab.id)
                    } else {
                        ReviewDetailsPlaceholder()
                    }
                }
                .reviewSidePane(.details)
                .padding(.bottom, footerSpace)
            }
        }
        .background {
            PreviewKeyRouter(workspace: workspace, tabID: tab?.id,
                             foldersHaveFocus: showsFolders && foldersHaveFocus)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .focusedSceneValue(\.reviewSidePanes, ReviewSidePaneBindings(folders: $showsFolders, details: $showsDetails))
        .focusedSceneValue(\.previewFilmstrip, $showsFilmstrip)
        .toolbar(id: "frame-review.preview.v1") {
            ToolbarItem(id: "preview.folders", placement: .secondaryAction) {
                ReviewSidePaneToggle(pane: .folders, isOn: $showsFolders)
                    .disabled(commandsBlocked)
            }
            .visibilityPriority(.high)
            ToolbarItem(id: "preview.contact-sheet", placement: .secondaryAction) {
                ReviewToolbarButton("Contact Sheet", systemImage: "square.grid.2x2", help: "Show the Contact Sheet (⌥⌘1)", action: workspace.showGrid)
                    .disabled(commandsBlocked)
            }
            ToolbarItem(id: "preview.filmstrip", placement: .secondaryAction) {
                Toggle(isOn: $showsFilmstrip) {
                    ReviewToolbarLabel("Filmstrip", systemImage: "film")
                }
                .toggleStyle(.button)
                .help(showsFilmstrip ? "Hide Filmstrip" : "Show Filmstrip")
                .disabled(commandsBlocked || tab?.canReviewPhotos != true)
            }
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            ToolbarItem(id: "preview.filter", placement: .secondaryAction) {
                ReviewToolbarFilters(workspace: workspace, tab: tab)
                    .disabled(commandsBlocked || tab?.canReviewPhotos != true)
            }
            .visibilityPriority(.high)
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            ToolbarItem(id: "preview.one-up", placement: .secondaryAction) {
                ReviewToolbarButton("1-Up", systemImage: "photo", help: "Show one frame (⌥⌘2)", action: workspace.openPreview)
                    .disabled(focusCommandsBlocked || mode == .preview)
            }
            ToolbarItem(id: "preview.compare", placement: .secondaryAction) {
                ReviewToolbarButton("Compare", systemImage: "rectangle.split.2x1",
                                    help: mode == .compare ? "Return to 1-Up (V or H)" : "Compare Frames (V or H)",
                                    action: workspace.toggleComparison)
                    .accessibilityValue(mode == .compare ? "On" : "Off")
                    .disabled(commandsBlocked || (mode != .compare && !workspace.canOpenComparison))
            }
            ToolbarItem(id: "preview.pin-reference", placement: .secondaryAction) {
                ReviewToolbarButton("Pin Reference", systemImage: "pin", help: "Use the candidate as the reference", action: workspace.pinReference)
                    .disabled(commandsBlocked || mode != .compare || !workspace.canPinComparisonReference)
            }
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            ToolbarItem(id: "preview.tag", placement: .secondaryAction) {
                let tagged = tab?.focused.flatMap { workspace.saved.marks[$0.id]?.picked } == true
                ReviewToolbarButton(tagged ? "Untag" : "Tag", systemImage: tagged ? "tag.fill" : "tag",
                                    help: tagged ? "Untag Frame (T)" : "Tag Frame (T)") {
                    workspace.togglePick(surfaceMode: mode)
                }
                .disabled(focusCommandsBlocked)
            }
            .defaultCustomization(.hidden)
            ToolbarItem(id: "preview.external-editor", placement: .secondaryAction) {
                ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square",
                                    help: "Open in Editor (⌘E)", action: workspace.openInEditor)
                    .disabled(commandsBlocked || !workspace.canOpenInEditor)
            }
            .defaultCustomization(.hidden)
            ToolbarItem(id: "preview.details", placement: .secondaryAction) {
                ReviewSidePaneToggle(pane: .details, isOn: $showsDetails)
                    .disabled(commandsBlocked)
            }
            .visibilityPriority(.high)
        }
    }

}

private enum PixelInspectionStatus: Equatable {
    case ready, loading, previewOnly
}

private struct EyeZoomRequest: Equatable {
    let token = UUID()
    let capture: PhotoCapture
    let leaseID: ObjectIdentifier
    let magnification: PreviewMagnification
    let anchor: PreviewAnchor?
}

private enum EyeZoomResult {
    case eye(CGPoint), noEye, unavailable
}

private struct PreviewView: View {
    static let footerHeight: CGFloat = 35

    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    let showsFilmstrip: Bool
    let footerOutsets: EdgeInsets
    @State private var linked = true
    @State private var magnification: PreviewMagnification = .fit
    @State private var referenceMagnification: PreviewMagnification = .fit
    @State private var panLink = PreviewPanLink()
    @State private var candidateInspection = PixelInspectionStatus.ready
    @State private var referenceInspection = PixelInspectionStatus.ready
    @State private var eyeZoomRequest: EyeZoomRequest?
    @State private var eyeZoomStatus: String?

    var body: some View {
        VStack(spacing: 0) {
            reviewArea
            // Keep the controls with their Preview state and span the space reserved under both panes.
            VStack(spacing: 0) {
                Divider().frame(height: 1)
                informationBar
            }
            .frame(height: Self.footerHeight)
            .padding(footerOutsets)
        }
        .focusedSceneValue(\.previewEyeZoom, PreviewEyeZoomCommand(isEnabled: canZoomToEye, perform: zoomToEye))
        .onChange(of: tab.focused) { _, _ in resetInspectionGestures() }
        .onChange(of: tab.pinned) { _, _ in panLink.cancelPinches() }
        .onChange(of: ObjectIdentifier(tab.lease)) { _, _ in resetInspectionGestures() }
        .onChange(of: magnification) { _, _ in resetEyeZoom() }
        .onChange(of: mode) { _, _ in resetEyeZoom() }
    }

    private var reviewArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 1) {
                if mode == .compare {
                    PreviewPane(
                        workspace: workspace, capture: tab.pinned, lease: tab.lease,
                        title: "Reference", magnification: linked ? $magnification : $referenceMagnification,
                        acceptsKeys: false, panLink: panLink,
                        onInspectionChange: { referenceInspection = $0 }
                    )
                }
                PreviewPane(
                    workspace: workspace, capture: tab.focused, lease: tab.lease,
                    title: mode == .compare ? "Candidate" : nil, magnification: $magnification,
                    acceptsKeys: true, panLink: panLink,
                    onInspectionChange: { candidateInspection = $0 }, emptyMessage: emptyMessage,
                    eyeZoom: eyeZoomRequest, onEyeZoomComplete: completeEyeZoom,
                    comparisonTab: mode == .compare ? tab : nil
                )
            }
            if showsFilmstrip && !tab.visible.isEmpty {
                Divider()
                ReviewGrid(
                    workspace: workspace, tab: tab, lease: tab.lease, filmstrip: true, surfaceMode: mode, layout: tab.layoutGeneration,
                    selected: tab.selection, focus: tab.focus, revealRequest: nil, marks: workspace.saved.marks,
                    ratings: workspace.ratings, labels: workspace.portableLabels,
                    thumbnailSize: 106, preferPairedJPEG: workspace.preferences.preferPairedJPEG
                )
                .frame(height: 112)
                .accessibilityLabel("Filmstrip")
            }
        }
    }

    private var informationBar: some View {
        HStack(spacing: 10) {
            ReviewFolderPath(url: tab.lease.url)
            informationControls
                .layoutPriority(1)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background(.bar)
    }

    private var informationControls: some View {
        HStack(spacing: 10) {
            ReviewFilterProgress(tab: tab)
            WorkspaceOperationStatus(workspace: workspace)
                .lineLimit(1)
            if mode == .compare {
                Toggle("Link Zoom", isOn: Binding(get: { linked }, set: setLinked))
                    .toggleStyle(.checkbox)
                    .help("Link zoom and pan across both photos")
            }
            inspectionStatus
            if eyeZoomRequest != nil {
                ProgressView().controlSize(.mini).accessibilityLabel("Finding an eye")
            } else if let eyeZoomStatus {
                Text(eyeZoomStatus).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 6) {
                Button("Fit", action: fit)
                    .fontWeight(magnification == .fit ? .semibold : .regular)
                    .help("Fit the whole photo in the viewer")
                Slider(value: zoomProgress, in: 0...1)
                    .frame(width: 80)
                    .accessibilityLabel("Zoom from Fit to 100%")
                    .accessibilityValue(zoomDescription)
                Button("100%") { setZoom(.pixels) }
                    .fontWeight(magnification == .pixels ? .semibold : .regular)
                    .help("Show one photo pixel per display pixel")
            }
            .disabled(tab.focused == nil)
            Button("Zoom to Eye", systemImage: "eye", action: zoomToEye)
                .labelStyle(.iconOnly)
                .help("Zoom to Eye (⇧⌘E)")
                .disabled(!canZoomToEye)
            frameNavigation
            ReviewFooterSelection(tab: tab)
        }
    }

    private var frameNavigation: some View {
        let index = tab.focus.flatMap { tab.position[$0] }
        let referenceIndex = mode == .compare ? tab.reference.flatMap { tab.position[$0] } : nil
        let firstCandidate = referenceIndex == 0 ? 1 : 0
        let lastIndex = tab.visible.count - 1
        let lastCandidate = referenceIndex == lastIndex ? lastIndex - 1 : lastIndex

        return HStack(spacing: 6) {
            Button("Previous Frame", systemImage: "chevron.left") {
                workspace.moveFocus(by: -1, surfaceMode: mode)
            }
            .disabled(index.map { $0 <= firstCandidate } ?? tab.visible.isEmpty)
            .help("Previous frame (←)")

            let frameNumber = index.map { $0 + 1 } ?? 0
            ReviewFooterCount(
                number: frameNumber, total: tab.visible.count, label: "Frame Position",
                explanation: frameNumber > 0 ? "Frame \(frameNumber) of \(tab.visible.count) in view" : "No current frame, \(tab.visible.count) in view"
            )

            Button("Next Frame", systemImage: "chevron.right") {
                workspace.moveFocus(by: 1, surfaceMode: mode)
            }
            .disabled(index.map { $0 >= lastCandidate } ?? tab.visible.isEmpty)
            .help("Next frame (→)")
        }
        .labelStyle(.iconOnly)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var emptyMessage: String? {
        guard tab.visible.isEmpty else { return nil }
        if tab.isLoading { return "Reading folder…" }
        if tab.metadataLoading { return "Reading ratings and labels…" }
        return tab.captures.isEmpty ? "No supported photos" : "No frames match the current filters"
    }

    private var zoomProgress: Binding<Double> {
        Binding(get: { magnification.progress }, set: { progress in
            setZoom(PreviewMagnification(progress: progress))
        })
    }

    private var zoomDescription: String {
        switch magnification {
        case .fit: "Fit"
        case .pixels: "100%"
        case .towardPixels: "\(Int((magnification.progress * 100).rounded()))% of the way from Fit to 100%"
        }
    }

    @ViewBuilder
    private var inspectionStatus: some View {
        let candidate = tab.focused != nil && magnification.inspectsPixels ? candidateInspection : .ready
        let referenceZoom = linked ? magnification : referenceMagnification
        let reference = mode == .compare && tab.pinned != nil && referenceZoom.inspectsPixels ? referenceInspection : .ready
        if candidate == .previewOnly || reference == .previewOnly {
            Text("Preview pixels")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("The original resolution isn’t available for this view")
        } else if candidate == .loading || reference == .loading {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Loading original pixels")
                .help("Loading original pixels")
        }
    }

    private func setZoom(_ amount: PreviewMagnification) {
        if amount == .fit { fit() }
        else {
            panLink.cancelPinches()
            magnification = amount
        }
    }

    private func fit() {
        resetInspectionGestures()
        panLink.centerForFit()
        magnification = .fit
    }

    private func resetInspectionGestures() {
        panLink.cancelPinches()
        resetEyeZoom()
    }

    private var canZoomToEye: Bool {
        tab.focused != nil && eyeZoomRequest == nil && !workspace.hasReviewModal && !workspace.isQuitting
    }

    private func zoomToEye() {
        guard canZoomToEye, workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
              let capture = tab.focused else { return }
        panLink.cancelPinches()
        eyeZoomStatus = nil
        eyeZoomRequest = EyeZoomRequest(capture: capture, leaseID: ObjectIdentifier(tab.lease),
                                       magnification: magnification, anchor: panLink.candidateAnchor)
    }

    private func resetEyeZoom() {
        eyeZoomRequest = nil
        eyeZoomStatus = nil
    }

    private func completeEyeZoom(_ request: EyeZoomRequest, _ result: EyeZoomResult) {
        guard eyeZoomRequest?.token == request.token else { return }
        eyeZoomRequest = nil
        guard workspace.keyReviewWindow == .preview, workspace.activeTab === tab, tab.focused == request.capture,
              ObjectIdentifier(tab.lease) == request.leaseID, !workspace.hasReviewModal, !workspace.isQuitting,
              magnification == request.magnification, panLink.candidateAnchor == request.anchor
        else { return }

        switch result {
        case .eye(let point):
            panLink.focusCandidate(at: point)
            magnification = .pixels
        case .noEye:
            eyeZoomStatus = "No eye found"
        case .unavailable:
            eyeZoomStatus = "Eye detection unavailable"
        }
    }

    private func setLinked(_ value: Bool) {
        if !value { referenceMagnification = magnification }
        linked = value
        panLink.setLinked(value)
    }
}

private struct PreviewKeyRouter: NSViewRepresentable {
    let workspace: Workspace
    let tabID: UUID?
    let foldersHaveFocus: Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView(frame: .zero)
        view.workspace = workspace
        view.tabID = tabID
        view.foldersHaveFocus = foldersHaveFocus
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.workspace = workspace
        view.tabID = tabID
        view.foldersHaveFocus = foldersHaveFocus
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    @MainActor
    final class MonitorView: NSView {
        weak var workspace: Workspace?
        var tabID: UUID?
        var foldersHaveFocus = false
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else {
                stopMonitoring()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.route(event) == true ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func route(_ event: NSEvent) -> Bool {
            guard !foldersHaveFocus, let window, (event.window ?? NSApp.keyWindow) === window,
                  let workspace, workspace.activeTab?.id == tabID
            else { return false }
            return workspace.handleKey(event, surfaceMode: workspace.activeTab?.mode == .compare ? .compare : .preview)
        }
    }
}

private struct PreviewPane: View {
    private struct ScopedWork<Request: Equatable>: Equatable {
        let request: Request?
        let lease: ObjectIdentifier
    }

    private struct DetailFallback: Equatable {
        let detail: ReviewImageRequest
        let preview: ReviewImageRequest
    }

    private struct RenderedFrame {
        let captureID: String
        let request: ReviewImageRequest
        let image: ReviewImage

        func belongs(to capture: PhotoCapture) -> Bool {
            guard capture.id == captureID else { return false }
            return capture.files.contains { file in
                file.kind.isImage && (file.kind == .raw) == request.isRAW &&
                    file.url == request.url && file.revision == request.revision
            }
        }
    }

    let workspace: Workspace
    let capture: PhotoCapture?
    let lease: FolderLease
    let title: String?
    @Binding var magnification: PreviewMagnification
    let acceptsKeys: Bool
    let panLink: PreviewPanLink
    let onInspectionChange: (PixelInspectionStatus) -> Void
    var emptyMessage: String? = nil
    var eyeZoom: EyeZoomRequest? = nil
    var onEyeZoomComplete: ((EyeZoomRequest, EyeZoomResult) -> Void)? = nil
    var comparisonTab: ReviewTab? = nil
    @Environment(\.displayScale) private var backingScale
    @State private var rendered: RenderedFrame?
    @State private var failure: (request: ReviewImageRequest, message: String)?
    @State private var inspection: (work: ScopedWork<ReviewImageRequest>, request: ReviewImageRequest)?

    var body: some View {
        VStack(spacing: 0) {
            viewport
            if let title {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.semibold)
                    if let capture {
                        Text(capture.filename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(.bar)
                .accessibilityHidden(true)
            }
        }
        .task(id: eyeZoom) {
            guard let work = eyeZoom, capture == work.capture, ObjectIdentifier(lease) == work.leaseID else { return }
            defer { withExtendedLifetime(lease) {} }
            do {
                let image: ReviewImage
                let primary = work.capture.primary
                if let rendered, rendered.belongs(to: work.capture), rendered.request.url == primary.url,
                   rendered.request.representation != .thumbnail {
                    image = rendered.image
                } else {
                    // A companion JPEG may be cropped differently from the original.
                    let request = reviewRequest(work.capture, representation: .fit, pixels: 1536, pairedJPEG: false)
                    image = try await workspace.media.image(for: request, priority: .preview)
                }
                try Task.checkCancellation()
                let eye = try await EyeFocusDetector.locate(in: image.image)
                try Task.checkCancellation()
                onEyeZoomComplete?(work, eye.map(EyeZoomResult.eye) ?? .noEye)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { onEyeZoomComplete?(work, .unavailable) }
            }
        }
    }

    private var viewport: some View {
        GeometryReader { [workspace] geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            let physical = Int(max(width, height) * backingScale)
            let fitBucket = min(4800, max(768, ((physical + 255) / 256) * 256))
            let pairedJPEG = workspace.preferences.preferPairedJPEG
            let fitRequest = capture.map {
                reviewRequest($0, representation: .fit, pixels: fitBucket, pairedJPEG: pairedJPEG)
            }
            let detailWork = ScopedWork(request: capture.map {
                reviewRequest($0, representation: .detail, pixels: 8192, pairedJPEG: false)
            }, lease: ObjectIdentifier(lease))
            let inspecting = magnification.inspectsPixels && detailWork.request != nil
            let inspectionWork = ScopedWork(request: inspecting ? detailWork.request : nil, lease: detailWork.lease)
            let prepared = inspecting && inspection?.work == detailWork ? inspection?.request : nil
            let request = prepared ?? fitRequest
            let retained = capture.flatMap { capture in
                rendered.flatMap { $0.belongs(to: capture) ? $0 : nil }
            }
            let cached = request.flatMap { workspace.media.peekCachedImage(for: $0) }
            let exact = cached ?? (retained?.request == request ? retained?.image : nil)
            let error = exact == nil && failure?.request == request ? failure?.message : nil
            let alternate = prepared == nil ? nil : fitRequest
            // Keep Fit visible until inspection resolves. A failed inspection can use a
            // full Fit rendition as a fallback without calling its pixels the original.
            let fullFallback: ReviewImage? = if error != nil, let fitRequest = alternate {
                retained?.request == fitRequest ? retained?.image : workspace.media.peekCachedImage(for: fitRequest)
            } else {
                nil
            }
            let fitFallback = (exact ?? fullFallback ?? retained?.image) == nil
                ? alternate.flatMap { workspace.media.peekCachedImage(for: $0) }
                : nil
            let draft = (exact ?? fullFallback ?? retained?.image ?? fitFallback) == nil
                ? request.flatMap { workspace.media.peekCachedThumbnail(for: $0) }
                    ?? alternate.flatMap { workspace.media.peekCachedThumbnail(for: $0) }
                : nil
            let display = exact ?? fullFallback ?? retained?.image ?? fitFallback ?? draft
            let fullRendition = (!inspecting || prepared != nil) && (exact != nil || fullFallback != nil)
            let comparisonPrefetch = ScopedWork(
                request: comparisonTab != nil && fullRendition && !inspecting && !workspace.runningTransfer
                    ? adjacentComparisonFitRequests(pixels: fitBucket, pairedJPEG: pairedJPEG) : nil,
                lease: ObjectIdentifier(lease)
            )
            let pixelStatus: PixelInspectionStatus = if !inspecting {
                .ready
            } else if prepared != nil, let exact {
                exact.isNativeResolution ? .ready : .previewOnly
            } else if prepared != nil && error != nil {
                .previewOnly
            } else {
                .loading
            }
            // The detail request reads the source dimensions before decoding its pixels.
            // A raster fitting entirely below the requested limit already gives us that size.
            let estimatedLongSide: Int? = {
                if inspection?.work == detailWork, let sourceSize = inspection?.request.inspectedLongSide { return sourceSize }
                guard let fitRequest, !fitRequest.isRAW, fitRequest.url == capture?.primary.url else { return nil }
                let fitImage = if request == fitRequest { exact }
                    else if retained?.request == fitRequest { retained?.image }
                    else { workspace.media.peekCachedImage(for: fitRequest) }
                guard let fitImage else { return nil }
                let longSide = max(fitImage.pixelWidth, fitImage.pixelHeight)
                return longSide < fitRequest.maximumPixelSize ? longSide : nil
            }()
            let viewerValue = viewerDescription(for: display, isOriginal: inspecting && pixelStatus == .ready)
            let viewerHelp: String? = if display != nil {
                error ?? (pixelStatus == .loading ? "Loading original pixels…" :
                          pixelStatus == .previewOnly ? "Preview pixels only" :
                          exact == nil ? "Loading full preview…" : nil)
            } else {
                nil
            }
            let fallback: DetailFallback? = if let request = prepared, let alternate {
                if error != nil && fullFallback == nil {
                    DetailFallback(detail: request, preview: alternate)
                } else if alternate.isRAW, display == nil {
                    // An embedded thumbnail stays on ImageIO, even when the camera provides none.
                    DetailFallback(detail: request, preview: ReviewImageRequest(
                        url: alternate.url, revision: alternate.revision, isRAW: true,
                        representation: .thumbnail, maximumPixelSize: 384
                    ))
                } else if display == nil {
                    DetailFallback(detail: request, preview: alternate)
                } else {
                    nil
                }
            } else {
                nil
            }
            let allowsPinch: (NSWindow?) -> Bool = { [weak workspace] window in
                guard let workspace, let window, let capture, let tab = workspace.activeTab, tab.lease === lease,
                      (acceptsKeys ? tab.focused : tab.pinned) == capture else { return false }
                return tab.focused != nil && !workspace.isQuitting && workspace.permitsReviewInteraction(in: window)
            }
            let readPinchSize: () async -> Int? = {
                await readDimensionsForPinch(detailWork)
            }
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let profileIndex = capture.flatMap { workspace.activeTab?.position[$0.id] } ?? -1
            #endif
            ZStack {
                Color(red: 0.055, green: 0.065, blue: 0.08)
                #if FRAME_REVIEW_PROFILE_PREVIEW
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    sourceRevision: detailWork.request?.revision, estimatedLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink,
                    allowsPinch: allowsPinch, readPinchSize: readPinchSize,
                    profileIndex: profileIndex, profileKey: request?.hashValue ?? 0
                )
                #else
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    sourceRevision: detailWork.request?.revision, estimatedLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink,
                    allowsPinch: allowsPinch, readPinchSize: readPinchSize
                )
                #endif
                if display == nil {
                    if request == nil {
                        Text(emptyMessage ?? (acceptsKeys ? "Choose a candidate frame" : "Choose a reference frame"))
                            .foregroundStyle(.white.opacity(0.55))
                    } else if let error {
                        Text(error).font(.callout).foregroundStyle(.white.opacity(0.7))
                            .padding(24)
                    } else {
                        ProgressView().controlSize(.small).colorScheme(.dark)
                            .accessibilityLabel("Loading preview")
                    }
                }
            }
            .onChange(of: pixelStatus, initial: true) { _, status in onInspectionChange(status) }
            .task(id: inspectionWork, priority: .utility) {
                guard let base = inspectionWork.request, inspection?.work != inspectionWork else { return }
                defer { withExtendedLifetime(lease) {} }
                let detail = await base.inspectionRequest()
                guard !Task.isCancelled else { return }
                inspection = (inspectionWork, detail)
            }
            .task(id: ScopedWork(request: request, lease: ObjectIdentifier(lease))) {
                guard let capture, let request, !Task.isCancelled else { return }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                if acceptsKeys { ReviewLatencyProfile.record("preview_task", index: profileIndex, key: request.hashValue) }
                #endif
                if failure?.request == request { failure = nil }
                defer { withExtendedLifetime(lease) {} }
                let signpost = workspace.signposter.beginInterval("PreviewDecodeTask", id: workspace.signposter.makeSignpostID())
                var finishedDecode = false
                defer {
                    if !finishedDecode { workspace.signposter.endInterval("PreviewDecodeTask", signpost) }
                }
                do {
                    let image = try await workspace.media.image(for: request, priority: acceptsKeys ? .preview : .visible)
                    guard !Task.isCancelled else { return }
                    #if FRAME_REVIEW_PROFILE_PREVIEW
                    if acceptsKeys { ReviewLatencyProfile.record("preview_task_ready", index: profileIndex, key: request.hashValue) }
                    #endif
                    rendered = RenderedFrame(captureID: capture.id, request: request, image: image)
                    workspace.signposter.endInterval("PreviewDecodeTask", signpost)
                    finishedDecode = true
                    if acceptsKeys, comparisonTab == nil, !inspecting, !workspace.runningTransfer {
                        await prefetchNeighbors(of: capture, pixels: request.maximumPixelSize)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { failure = (request, error.localizedDescription) }
                }
            }
            .task(id: comparisonPrefetch, priority: .utility) {
                guard let requests = comparisonPrefetch.request, !Task.isCancelled else { return }
                defer { withExtendedLifetime(lease) {} }
                await prefetch(requests)
            }
            .task(id: ScopedWork(request: fallback, lease: ObjectIdentifier(lease))) {
                guard let capture, let fallback, !Task.isCancelled else { return }
                defer { withExtendedLifetime(lease) {} }
                guard let image = try? await workspace.media.image(
                    for: fallback.preview, priority: acceptsKeys ? .preview : .visible
                ), !Task.isCancelled, rendered?.request != fallback.detail,
                      workspace.media.peekCachedImage(for: fallback.detail) == nil else { return }
                // A newer render keeps control if it finishes during the fallback decode.
                rendered = RenderedFrame(captureID: capture.id, request: fallback.preview, image: image)
            }
        }
    }

    private func readDimensionsForPinch(_ work: ScopedWork<ReviewImageRequest>) async -> Int? {
        guard let request = work.request else { return nil }
        defer { withExtendedLifetime(lease) {} }
        let detail: ReviewImageRequest
        if inspection?.work == work, let prepared = inspection?.request {
            detail = prepared
        } else {
            detail = await request.inspectionRequest()
        }
        guard !Task.isCancelled, let tab = workspace.activeTab, tab.lease === lease,
              (acceptsKeys ? tab.focused : tab.pinned) == capture else { return nil }
        inspection = (work, detail)
        if let longSide = detail.inspectedLongSide { return longSide }
        // A missing header can still yield usable pixels through the ordinary bounded decoder.
        let image = try? await workspace.media.image(for: detail, priority: acceptsKeys ? .preview : .visible)
        guard !Task.isCancelled, let image, let tab = workspace.activeTab, tab.lease === lease,
              (acceptsKeys ? tab.focused : tab.pinned) == capture else { return nil }
        return max(image.pixelWidth, image.pixelHeight)
    }

    private func viewerDescription(for display: ReviewImage?, isOriginal: Bool) -> String? {
        guard let capture else { return nil }
        guard let display else { return capture.filename }
        let size = "\(display.pixelWidth) by \(display.pixelHeight) pixels"
        let description = "\(capture.filename), \(Self.label(display.source)), \(size)"
        return magnification == .pixels && isOriginal ? description + ", 100 percent" : description
    }

    private func adjacentComparisonFitRequests(pixels: Int, pairedJPEG: Bool) -> [ReviewImageRequest] {
        guard let capture, let tab = comparisonTab, workspace.activeTab === tab,
              tab.lease === lease, tab.focus == capture.id else { return [] }
        return [1, -1].compactMap { delta in
            guard let neighbor = tab.navigationTarget(by: delta, surfaceMode: .compare), neighbor.id != capture.id else {
                return nil
            }
            return reviewRequest(neighbor, representation: .fit, pixels: pixels, pairedJPEG: pairedJPEG)
        }
    }

    private func prefetchNeighbors(of capture: PhotoCapture, pixels: Int) async {
        guard let tab = workspace.activeTab, let center = tab.position[capture.id] else { return }
        let indexes = [center + 1, center - 1].filter(tab.visible.indices.contains)
        let requests = indexes.map { index in
            reviewRequest(tab.visible[index], representation: .fit, pixels: pixels,
                          pairedJPEG: workspace.preferences.preferPairedJPEG)
        }
        await prefetch(requests)
    }

    private func prefetch(_ requests: [ReviewImageRequest]) async {
        let pipeline = workspace.media
        let uncached = requests.filter { pipeline.peekCachedImage(for: $0) == nil }
        guard !uncached.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for request in uncached {
                group.addTask(priority: .utility) {
                    _ = try? await pipeline.image(for: request, priority: .prefetch)
                }
            }
        }
    }

    static func label(_ source: ReviewImageSource) -> String {
        switch source {
        case .raster: "Image"
        case .embeddedRAW: "Camera preview"
        case .renderedRAW: "Rendered RAW"
        }
    }
}

private struct NativePreview: NSViewRepresentable {
    let image: CGImage?
    @Binding var magnification: PreviewMagnification
    let captureID: PhotoCapture.ID?
    let sourceRevision: String?
    let estimatedLongSide: Int?
    let isProvisional: Bool
    let prefersInitialFocus: Bool
    let title: String?
    let viewerValue: String?
    let viewerHelp: String?
    let link: PreviewPanLink
    let allowsPinch: (NSWindow?) -> Bool
    let readPinchSize: () async -> Int?
    #if FRAME_REVIEW_PROFILE_PREVIEW
    let profileIndex: Int
    let profileKey: Int
    #endif

    func makeNSView(context: Context) -> PreviewScroll {
        let view = PreviewScroll()
        view.prefersInitialFocus = prefersInitialFocus
        link.attach(view, isReference: !prefersInitialFocus)
        return view
    }

    func updateNSView(_ view: PreviewScroll, context: Context) {
        let zoom = $magnification
        view.onZoom = { zoom.wrappedValue = $0 }
        view.allowsPinch = allowsPinch
        view.readPinchSize = readPinchSize
        view.setAccessibilityLabel(title.map { "\($0) photo viewer" } ?? "Photo viewer")
        view.setAccessibilityValue(viewerValue)
        view.setAccessibilityHelp(viewerHelp)
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let didChange = view.profileCurrentImage !== image
        #endif
        view.display(
            image, magnification: magnification, isProvisional: isProvisional,
            captureID: captureID, sourceRevision: sourceRevision, estimatedLongSide: estimatedLongSide
        )
        #if FRAME_REVIEW_PROFILE_PREVIEW
        if prefersInitialFocus, didChange {
            let rendition = image == nil ? 0 : (isProvisional ? 1 : 2)
            ReviewLatencyProfile.record("preview_layer", index: profileIndex, key: profileKey, count: rendition)
            #if FRAME_REVIEW_PROFILE_MARKER
            if rendition == 2, profileIndex >= 0 {
                view.markProfileFrame(index: profileIndex, key: profileKey)
            }
            #endif
        }
        #endif
    }
}

struct PreviewAnchor: Equatable {
    // Both values are normalized, so they survive viewport and decoded image size changes.
    let image: CGPoint
    let viewport: CGPoint
    static let midpoint = CGPoint(x: 0.5, y: 0.5)
    static let center = Self(image: midpoint, viewport: midpoint)
}

@MainActor
final class PreviewPanLink {
    private weak var reference: PreviewScroll?
    private weak var candidate: PreviewScroll?
    private var linked = true

    func attach(_ view: PreviewScroll, isReference: Bool) {
        view.link = self
        if isReference {
            reference = view
            if linked, let candidate { view.place(candidate.anchor) }
        } else {
            candidate = view
        }
    }

    func setLinked(_ linked: Bool) {
        cancelPinches()
        self.linked = linked
        if linked, let candidate { reference?.place(candidate.anchor) }
    }

    func centerForFit() {
        if linked { reference?.place(.center) }
        candidate?.place(.center)
    }

    var candidateAnchor: PreviewAnchor? { candidate?.anchor }

    func focusCandidate(at eye: CGPoint) {
        guard let candidate else { return }
        candidate.place(PreviewAnchor(image: eye, viewport: PreviewAnchor.midpoint))
        moved(candidate)
    }

    func cancelPinches() {
        reference?.cancelPinch()
        candidate?.cancelPinch()
    }

    func hasOtherPhoto(for source: PreviewScroll) -> Bool {
        peer(of: source)?.hasImage == true
    }

    func moved(_ source: PreviewScroll, zoom: PreviewMagnification? = nil) {
        guard let peer = peer(of: source) else { return }
        if let zoom { peer.presentPinch(zoom, at: source.anchor) }
        else { peer.place(source.anchor) }
    }

    private func peer(of source: PreviewScroll) -> PreviewScroll? {
        guard linked else { return nil }
        if source === reference { return candidate }
        if source === candidate { return reference }
        return nil
    }

}

@MainActor
private final class PreviewCanvas: NSView {
    weak var viewer: PreviewScroll?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep the image subview passive so one canvas handles focus and hand gestures.
        super.hitTest(point) == nil ? nil : self
    }
    override func mouseDown(with event: NSEvent) { viewer?.beginGesture(event) }
    override func mouseDragged(with event: NSEvent) { viewer?.dragGesture(event) }
    override func mouseUp(with event: NSEvent) { viewer?.endGesture() }
    override func magnify(with event: NSEvent) {
        if let viewer { viewer.magnify(with: event) }
        else { super.magnify(with: event) }
    }
}

@MainActor
final class PreviewScroll: NSScrollView {
    private let canvas = PreviewCanvas(frame: .zero)
    private let photo = NSView(frame: .zero)
    #if FRAME_REVIEW_PROFILE_PREVIEW && FRAME_REVIEW_PROFILE_MARKER
    private let profileMarker = NSView(frame: NSRect(x: 86, y: 86, width: 52, height: 36))
    #endif
    var prefersInitialFocus = false
    weak var link: PreviewPanLink?
    var onZoom: ((PreviewMagnification) -> Void)?
    var allowsPinch: (NSWindow?) -> Bool = { _ in true }
    var readPinchSize: (() async -> Int?)?
    fileprivate var hasImage: Bool { currentImage != nil }
    private(set) var anchor = PreviewAnchor.center
    private var didFocus = false
    private var currentImage: CGImage?
    #if FRAME_REVIEW_PROFILE_PREVIEW
    var profileCurrentImage: CGImage? { currentImage }
    #endif
    private var zoomMode: PreviewMagnification = .fit
    private var isProvisional = false
    private var captureID: PhotoCapture.ID?
    private var sourceRevision: String?
    private var estimatedLongSide: Int?
    private var showsProvisionalZoom = false
    private var pinchTarget: PreviewMagnification?
    private var pendingPinch: (scale: CGFloat, anchor: PreviewAnchor)?
    private var pinchSizeTask: Task<Void, Never>?
    private var geometry: PreviewGeometry?
    private var drag: PreviewDrag?
    private var isPlacing = false

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        setAccessibilityElement(true)
        setAccessibilityRole(.scrollArea)
        canvas.wantsLayer = true
        canvas.viewer = self
        photo.wantsLayer = true
        photo.layer?.contentsGravity = .resize
        canvas.addSubview(photo)
        documentView = canvas
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged(_:)), name: NSView.boundsDidChangeNotification, object: contentView
        )
    }

    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            drag = nil
            cancelPendingPinch()
            pinchTarget = nil
            return
        }
        updateGeometry()
        guard prefersInitialFocus, !didFocus else { return }
        didFocus = true
        // SwiftUI removes the previous surface during this update. Focus after that removal.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, window.isKeyWindow,
                  !(window.firstResponder is NSTextView)
            else { return }
            window.makeFirstResponder(self)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateGeometry()
    }

    func beginGesture(_ event: NSEvent) {
        link?.cancelPinches()
        cancelPinch()
        drag = nil
        window?.makeFirstResponder(self)
        guard let geometry, currentImage != nil else { return }
        if event.clickCount == 2 {
            let point = canvas.convert(event.locationInWindow, from: nil)
            guard geometry.imageRect.contains(point) else { return }
            let next: PreviewMagnification = zoomMode == .pixels ? .fit : .pixels
            anchor = next == .pixels ? pointerAnchor(at: point, geometry: geometry) : .center
            link?.moved(self)
            onZoom?(next)
        } else {
            drag = PreviewDrag(pointer: event.locationInWindow, origin: contentView.bounds.origin)
        }
    }

    override func magnify(with event: NSEvent) {
        guard allowsPinch(window) else {
            cancelPinch()
            return
        }
        if event.phase.contains(.cancelled) {
            cancelPendingPinch()
            return
        }
        pinch(by: event.magnification, at: canvas.convert(event.locationInWindow, from: nil))
    }

    func pinch(by amount: CGFloat, at point: CGPoint) {
        guard amount.isFinite, amount != 0, let geometry, let fitLongSide else { return }
        let pointAnchor = pointerAnchor(at: point, geometry: geometry)
        let scale = (pendingPinch?.scale ?? 1) * max(0, 1 + amount)
        if let actualLongSide {
            cancelPendingPinch()
            applyPinch(scale: scale, fitLongSide: fitLongSide, actualLongSide: actualLongSide, at: pointAnchor)
        } else if let readPinchSize {
            pendingPinch = (scale, pointAnchor)
            guard pinchSizeTask == nil else { return }
            pinchSizeTask = Task { [weak self] in
                let measuredLongSide = await readPinchSize()
                guard !Task.isCancelled, let self else { return }
                pinchSizeTask = nil
                let pending = pendingPinch
                pendingPinch = nil
                guard allowsPinch(window), let pending, let measuredLongSide, let fitLongSide = self.fitLongSide else { return }
                estimatedLongSide = measuredLongSide
                applyPinch(scale: pending.scale, fitLongSide: fitLongSide,
                           actualLongSide: CGFloat(measuredLongSide) / backingScale, at: pending.anchor)
            }
        }
    }

    fileprivate func cancelPinch() {
        cancelPendingPinch()
        if pinchTarget != nil {
            pinchTarget = nil
            updateGeometry()
        }
    }

    private func cancelPendingPinch() {
        pinchSizeTask?.cancel()
        pinchSizeTask = nil
        pendingPinch = nil
    }

    private func applyPinch(scale: CGFloat, fitLongSide: CGFloat, actualLongSide: CGFloat, at point: PreviewAnchor) {
        guard let onZoom else { return }
        let current = fitsWhileLoading ? .fit : displayedZoom
        let next: PreviewMagnification
        if abs(actualLongSide - fitLongSide) < 0.5, link?.hasOtherPhoto(for: self) == true {
            // This pane has no zoom range. Its linked partner can still follow the gesture.
            next = PreviewMagnification(progress: current.progress + scale - 1)
        } else {
            next = current.pinched(by: scale - 1, fitLongSide: fitLongSide, actualLongSide: actualLongSide)
        }
        guard next != displayedZoom else { return }
        presentPinch(next, at: next == .fit ? .center : point)
        link?.moved(self, zoom: next)
        onZoom(next)
    }

    fileprivate func presentPinch(_ zoom: PreviewMagnification, at point: PreviewAnchor) {
        cancelPendingPinch()
        pinchTarget = zoom
        showsProvisionalZoom = zoom.inspectsPixels
        anchor = point
        updateGeometry()
    }

    private func pointerAnchor(at point: CGPoint, geometry: PreviewGeometry) -> PreviewAnchor {
        let bounds = contentView.bounds
        let x = (point.x - bounds.minX) / bounds.width
        let y = (point.y - bounds.minY) / bounds.height
        return PreviewAnchor(
            image: geometry.imagePoint(at: point),
            viewport: CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        )
    }

    func dragGesture(_ event: NSEvent) {
        guard let geometry, let origin = drag?.origin(at: event.locationInWindow) else { return }
        moveClip(to: geometry.constrainedOrigin(origin))
    }

    func endGesture() {
        drag = nil
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func display(
        _ image: CGImage?, magnification: PreviewMagnification, isProvisional: Bool = false,
        captureID: PhotoCapture.ID? = nil, sourceRevision: String? = nil, estimatedLongSide: Int? = nil
    ) {
        let changed = currentImage !== image
        let changedCapture = self.captureID != captureID || self.sourceRevision != sourceRevision
        let changedEstimate = estimatedLongSide.map { $0 != self.estimatedLongSide } ?? false
        let acknowledgedPinch = pinchTarget == magnification
        guard changed || changedCapture || zoomMode != magnification || self.isProvisional != isProvisional
                || changedEstimate || acknowledgedPinch else { return }
        if changedCapture {
            cancelPendingPinch()
            showsProvisionalZoom = false
            pinchTarget = nil
            self.estimatedLongSide = nil
        } else if acknowledgedPinch {
            pinchTarget = nil
        }
        if (pinchTarget ?? magnification) == .fit { showsProvisionalZoom = false }
        self.captureID = captureID
        self.sourceRevision = sourceRevision
        if let estimatedLongSide { self.estimatedLongSide = estimatedLongSide }
        currentImage = image
        zoomMode = magnification
        self.isProvisional = isProvisional
        if changed { photo.layer?.contents = image }
        updateGeometry()
    }

    #if FRAME_REVIEW_PROFILE_PREVIEW && FRAME_REVIEW_PROFILE_MARKER
    func markProfileFrame(index: Int, key: Int) {
        let color = index % 12
        if profileMarker.superview == nil {
            profileMarker.wantsLayer = true
            profileMarker.setAccessibilityElement(false)
            canvas.addSubview(profileMarker, positioned: .above, relativeTo: photo)
            profileMarker.layer?.actions = ["backgroundColor": NSNull()]
        }
        profileMarker.layer?.backgroundColor = CGColor(
            srgbRed: Double(color % 4) * 0.24 + 0.12,
            green: Double(color / 4) * 0.36 + 0.12,
            blue: 0.9,
            alpha: 1
        )
        ReviewLatencyProfile.record("preview_marker", index: index, key: key, count: color)
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
        ) { _, _ in
            ReviewLatencyProfile.record("preview_runloop_idle", index: index, key: key)
        }
        if let observer {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }
    #endif

    func place(_ anchor: PreviewAnchor) {
        guard self.anchor != anchor else { return }
        self.anchor = anchor
        applyAnchor()
    }

    @objc private func boundsChanged(_ notification: Notification) {
        guard !isPlacing, let geometry, currentImage != nil,
              !fitsWhileLoading, geometry.viewport == contentView.bounds.size else { return }
        let bounds = contentView.bounds
        let center = geometry.imagePoint(at: CGPoint(x: bounds.midX, y: bounds.midY))
        anchor = PreviewAnchor(image: center, viewport: PreviewAnchor.midpoint)
        link?.moved(self)
    }

    private var displayedZoom: PreviewMagnification { pinchTarget ?? zoomMode }

    private var usesDraftPixels: Bool { isProvisional || !zoomMode.inspectsPixels }

    private var fitsWhileLoading: Bool {
        usesDraftPixels && displayedZoom.inspectsPixels && !(showsProvisionalZoom && estimatedLongSide != nil)
    }

    private var fitLongSide: CGFloat? {
        guard let geometry, let currentImage else { return nil }
        let fitted = PreviewGeometry(
            viewport: geometry.viewport, pixels: imageSize(currentImage),
            backingScale: backingScale, magnification: .fit
        )
        return max(fitted.imageRect.width, fitted.imageRect.height)
    }

    private var actualLongSide: CGFloat? {
        if zoomMode.inspectsPixels, !isProvisional, let currentImage {
            return CGFloat(max(currentImage.width, currentImage.height)) / backingScale
        }
        return estimatedLongSide.map { CGFloat($0) / backingScale }
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 1 }

    private func imageSize(_ image: CGImage) -> CGSize {
        CGSize(width: image.width, height: image.height)
    }

    private func updateGeometry() {
        let viewport = contentView.bounds.size
        guard viewport.width > 0, viewport.height > 0 else { return }
        var pixels = currentImage.map(imageSize) ?? .zero
        if usesDraftPixels, showsProvisionalZoom, displayedZoom.inspectsPixels, let estimatedLongSide,
           pixels.width > 0, pixels.height > 0 {
            let scale = CGFloat(estimatedLongSide) / max(pixels.width, pixels.height)
            pixels = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        }
        let updated = PreviewGeometry(
            viewport: viewport, pixels: pixels, backingScale: backingScale,
            magnification: fitsWhileLoading ? .fit : displayedZoom
        )
        guard updated != geometry else { return }
        isPlacing = true
        defer { isPlacing = false }
        geometry = updated
        canvas.setFrameSize(updated.documentSize)
        photo.frame = updated.imageRect
        applyAnchor()
        drag?.rebase(to: contentView.bounds.origin)
    }

    private func applyAnchor() {
        guard let geometry else { return }
        let wasPlacing = isPlacing
        isPlacing = true
        defer { isPlacing = wasPlacing }
        let offset = CGPoint(x: anchor.viewport.x * geometry.viewport.width, y: anchor.viewport.y * geometry.viewport.height)
        moveClip(to: geometry.scrollOrigin(for: anchor.image, at: offset))
    }

    private func moveClip(to origin: CGPoint) {
        guard contentView.bounds.origin != origin else { return }
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }
}
