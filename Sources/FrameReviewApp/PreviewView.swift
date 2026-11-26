import AppKit
import FrameReviewCore
import SwiftUI

struct PreviewPanelBindings {
    let filmstrip: Binding<Bool>
    let details: Binding<Bool>
}

struct PreviewEyeZoomCommand {
    static let shortcut = KeyboardShortcut("e", modifiers: [.command, .shift])
    let isEnabled: Bool
    let perform: () -> Void
}

extension FocusedValues {
    @Entry var previewPanels: PreviewPanelBindings?
    @Entry var previewEyeZoom: PreviewEyeZoomCommand?
}

struct PreviewWindowView: View {
    let workspace: Workspace
    @State private var showsDetails = true
    @State private var showsFilmstrip = true

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.mode == .compare ? .compare : .preview
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let focusCommandsBlocked = commandsBlocked || tab?.focused == nil

        VStack(spacing: 0) {
            if let tab, tab.canReviewPhotos {
                PreviewView(
                    workspace: workspace, tab: tab, mode: mode,
                    showsFilmstrip: showsFilmstrip, showsDetails: showsDetails
                )
                .id(tab.id)
            } else if let tab {
                ReviewFolderUnavailableView(workspace: workspace, tab: tab)
            } else {
                ContentUnavailableView("No Folder Open", systemImage: "photo.on.rectangle.angled")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if workspace.metadataEmbeddingProgress != nil || workspace.runningTransfer || workspace.operationMessage != nil {
                    Divider()
                    WorkspaceOperationStatus(workspace: workspace)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .trailing)
                        .background(.bar)
                }
            }
        }
        .focusedSceneValue(\.previewPanels, PreviewPanelBindings(filmstrip: $showsFilmstrip, details: $showsDetails))
        .toolbar(id: "frame-review.preview.v1") {
            ToolbarItem(id: "preview.contact-sheet", placement: .secondaryAction) {
                ReviewToolbarButton("Contact Sheet", systemImage: "square.grid.2x2", help: "Show the Contact Sheet (⌘1)", action: workspace.showGrid)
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
            ToolbarItem(id: "preview.details", placement: .secondaryAction) {
                Toggle(isOn: $showsDetails) {
                    ReviewToolbarLabel("Details", systemImage: "sidebar.right")
                }
                .toggleStyle(.button)
                .help(showsDetails ? "Hide Details" : "Show Details")
                .disabled(commandsBlocked || tab?.canReviewPhotos != true)
            }
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            ToolbarItem(id: "preview.one-up", placement: .secondaryAction) {
                ReviewToolbarButton("1-Up", systemImage: "photo", help: "Show one frame (⌘2)", action: workspace.openPreview)
                    .disabled(focusCommandsBlocked || mode == .preview)
            }
            ToolbarItem(id: "preview.compare", placement: .secondaryAction) {
                ReviewToolbarButton("Compare", systemImage: "rectangle.split.2x1", help: "Compare frames (⌘3)", action: workspace.openComparison)
                    .disabled(focusCommandsBlocked || mode == .compare)
            }
            ToolbarItem(id: "preview.pin-reference", placement: .secondaryAction) {
                ReviewToolbarButton("Pin Reference", systemImage: "pin", help: "Use the candidate as the reference", action: workspace.pinReference)
                    .disabled(focusCommandsBlocked || mode != .compare)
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
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    let showsFilmstrip: Bool
    let showsDetails: Bool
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
            Divider()
            informationBar
        }
        .background {
            PreviewKeyRouter(workspace: workspace, tabID: tab.id)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .focusedSceneValue(\.previewEyeZoom, PreviewEyeZoomCommand(isEnabled: canZoomToEye, perform: zoomToEye))
        .onChange(of: tab.focused) { _, _ in resetEyeZoom() }
        .onChange(of: ObjectIdentifier(tab.lease)) { _, _ in resetEyeZoom() }
        .onChange(of: magnification) { _, _ in resetEyeZoom() }
        .onChange(of: mode) { _, _ in resetEyeZoom() }
    }

    private var reviewArea: some View {
        HStack(spacing: 0) {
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
                        eyeZoom: eyeZoomRequest, onEyeZoomComplete: completeEyeZoom
                    )
                }
                if showsFilmstrip && !tab.visible.isEmpty {
                    Divider()
                    ReviewGrid(
                        workspace: workspace, tab: tab, lease: tab.lease, filmstrip: true, surfaceMode: mode, layout: tab.layoutGeneration,
                        selected: tab.selection, focus: tab.focus, marks: workspace.saved.marks,
                        ratings: workspace.ratings, labels: workspace.portableLabels,
                        thumbnailSize: 106, preferPairedJPEG: workspace.preferences.preferPairedJPEG
                    )
                    .frame(height: 112)
                    .accessibilityLabel("Filmstrip")
                }
            }

            if showsDetails {
                Divider()
                MetadataInspector(workspace: workspace, tab: tab, surfaceMode: mode, showsTemplate: false)
                    .frame(width: 294)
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
            ReviewFilterStatus(workspace: workspace, tab: tab)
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
                Button("100%") { magnification = .pixels }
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
            let amount = PreviewMagnification(progress: progress)
            if amount == .fit { fit() }
            else { magnification = amount }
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

    private func fit() {
        resetEyeZoom()
        panLink.centerForFit()
        magnification = .fit
    }

    private var canZoomToEye: Bool {
        tab.focused != nil && eyeZoomRequest == nil && !workspace.hasReviewModal && !workspace.isQuitting
    }

    private func zoomToEye() {
        guard canZoomToEye, workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
              let capture = tab.focused else { return }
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
    let tabID: UUID

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView(frame: .zero)
        view.workspace = workspace
        view.tabID = tabID
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.workspace = workspace
        view.tabID = tabID
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    @MainActor
    final class MonitorView: NSView {
        weak var workspace: Workspace?
        var tabID: UUID?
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
            guard let window, (event.window ?? NSApp.keyWindow) === window,
                  let workspace, let tab = workspace.activeTab,
                  tab.id == tabID
            else { return false }
            return workspace.handleKey(event, surfaceMode: tab.mode == .compare ? .compare : .preview)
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
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            let physical = Int(max(width, height) * backingScale)
            let fitBucket = min(4800, max(768, ((physical + 255) / 256) * 256))
            let pairedJPEG = workspace.preferences.preferPairedJPEG
            let fitRequest = capture.map {
                reviewRequest($0, representation: .fit, pixels: fitBucket, pairedJPEG: pairedJPEG)
            }
            let inspectionWork = ScopedWork(
                request: magnification.inspectsPixels ? capture.map {
                    reviewRequest($0, representation: .detail, pixels: 8192, pairedJPEG: false)
                } : nil, lease: ObjectIdentifier(lease)
            )
            let inspecting = inspectionWork.request != nil
            let prepared = inspection?.work == inspectionWork ? inspection?.request : nil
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
                if let sourceSize = prepared?.inspectedLongSide { return sourceSize }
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
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let profileIndex = capture.flatMap { workspace.activeTab?.position[$0.id] } ?? -1
            #endif
            ZStack {
                Color(red: 0.055, green: 0.065, blue: 0.08)
                #if FRAME_REVIEW_PROFILE_PREVIEW
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    estimatedLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink,
                    profileIndex: profileIndex, profileKey: request?.hashValue ?? 0
                )
                #else
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    estimatedLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink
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
                    if acceptsKeys, !inspecting, !workspace.runningTransfer {
                        await prefetchNeighbors(of: capture, pixels: request.maximumPixelSize)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { failure = (request, error.localizedDescription) }
                }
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

    private func viewerDescription(for display: ReviewImage?, isOriginal: Bool) -> String? {
        guard let capture else { return nil }
        guard let display else { return capture.filename }
        let size = "\(display.pixelWidth) by \(display.pixelHeight) pixels"
        let description = "\(capture.filename), \(Self.label(display.source)), \(size)"
        return magnification == .pixels && isOriginal ? description + ", 100 percent" : description
    }

    private func prefetchNeighbors(of capture: PhotoCapture, pixels: Int) async {
        guard let tab = workspace.activeTab, let center = tab.position[capture.id] else { return }
        let indexes = [center + 1, center - 1].filter(tab.visible.indices.contains)
        let requests = indexes.map { index in
            reviewRequest(tab.visible[index], representation: .fit, pixels: pixels,
                          pairedJPEG: workspace.preferences.preferPairedJPEG)
        }
        let pipeline = workspace.media
        await withTaskGroup(of: Void.self) { group in
            for request in requests {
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
    let estimatedLongSide: Int?
    let isProvisional: Bool
    let prefersInitialFocus: Bool
    let title: String?
    let viewerValue: String?
    let viewerHelp: String?
    let link: PreviewPanLink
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
        view.setAccessibilityLabel(title.map { "\($0) photo viewer" } ?? "Photo viewer")
        view.setAccessibilityValue(viewerValue)
        view.setAccessibilityHelp(viewerHelp)
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let didChange = view.profileCurrentImage !== image
        #endif
        view.display(
            image, magnification: magnification, isProvisional: isProvisional,
            captureID: captureID, estimatedLongSide: estimatedLongSide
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

    func moved(_ source: PreviewScroll, pinching: Bool = false) {
        guard linked else { return }
        let other: PreviewScroll?
        if source === reference { other = candidate }
        else if source === candidate { other = reference }
        else { return }
        if pinching { other?.showZoomWhileLoading() }
        other?.place(source.anchor)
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
    private(set) var anchor = PreviewAnchor.center
    private var didFocus = false
    private var currentImage: CGImage?
    #if FRAME_REVIEW_PROFILE_PREVIEW
    var profileCurrentImage: CGImage? { currentImage }
    #endif
    private var zoomMode: PreviewMagnification = .fit
    private var isProvisional = false
    private var captureID: PhotoCapture.ID?
    private var estimatedLongSide: Int?
    private var showsProvisionalZoom = false
    private var pinchTarget: PreviewMagnification?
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
        if event.phase.contains(.began) { pinchTarget = nil }
        if !event.phase.contains(.cancelled) {
            pinch(by: event.magnification, at: canvas.convert(event.locationInWindow, from: nil))
        }
        if !event.phase.intersection([.ended, .cancelled]).isEmpty { pinchTarget = nil }
    }

    func pinch(by amount: CGFloat, at point: CGPoint) {
        guard let geometry, let currentImage, let onZoom else { return }
        let fitted = PreviewGeometry(
            viewport: geometry.viewport, pixels: imageSize(currentImage),
            backingScale: backingScale, magnification: .fit
        )
        let fitLongSide = max(fitted.imageRect.width, fitted.imageRect.height)
        // Until the header is available, run the gesture on the same normalized
        // zoom range that the footer uses. The current rendition stays visible.
        let actualLongSide: CGFloat = if zoomMode.inspectsPixels && !isProvisional {
            CGFloat(max(currentImage.width, currentImage.height)) / backingScale
        } else if let estimatedLongSide {
            CGFloat(estimatedLongSide) / backingScale
        } else {
            fitLongSide * 3
        }
        let current = pinchTarget ?? zoomMode
        let next = current.pinched(by: amount, fitLongSide: fitLongSide, actualLongSide: actualLongSide)
        guard next != current else { return }
        pinchTarget = next
        anchor = next == .fit ? .center : pointerAnchor(at: point, geometry: geometry)
        showZoomWhileLoading()
        link?.moved(self, pinching: true)
        onZoom(next)
    }

    fileprivate func showZoomWhileLoading() {
        showsProvisionalZoom = true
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
        captureID: PhotoCapture.ID? = nil, estimatedLongSide: Int? = nil
    ) {
        let changed = currentImage !== image
        let changedCapture = self.captureID != captureID
        guard changed || changedCapture || zoomMode != magnification || self.isProvisional != isProvisional
                || self.estimatedLongSide != estimatedLongSide else { return }
        if changedCapture {
            showsProvisionalZoom = false
            pinchTarget = nil
        }
        if zoomMode != magnification, let pinchTarget, pinchTarget != magnification {
            self.pinchTarget = nil
        }
        if magnification == .fit { showsProvisionalZoom = false }
        self.captureID = captureID
        self.estimatedLongSide = estimatedLongSide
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

    private var fitsWhileLoading: Bool {
        isProvisional && zoomMode.inspectsPixels && !(showsProvisionalZoom && estimatedLongSide != nil)
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 1 }

    private func imageSize(_ image: CGImage) -> CGSize {
        CGSize(width: image.width, height: image.height)
    }

    private func updateGeometry() {
        let viewport = contentView.bounds.size
        guard viewport.width > 0, viewport.height > 0 else { return }
        var pixels = currentImage.map(imageSize) ?? .zero
        if isProvisional, showsProvisionalZoom, zoomMode.inspectsPixels, let estimatedLongSide,
           pixels.width > 0, pixels.height > 0 {
            let scale = CGFloat(estimatedLongSide) / max(pixels.width, pixels.height)
            pixels = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        }
        let updated = PreviewGeometry(
            viewport: viewport, pixels: pixels, backingScale: backingScale,
            magnification: fitsWhileLoading ? .fit : zoomMode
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
