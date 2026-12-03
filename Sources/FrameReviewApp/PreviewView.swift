import AppKit
import FrameReviewCore
import SwiftUI

extension FocusedValues {
    @Entry var previewFilmstrip: Binding<Bool>?
}

struct PreviewWindowView: View {
    let workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reviewPreviewShowsFolders") private var showsFolders = false
    @AppStorage("reviewPreviewShowsDetails") private var showsDetails = true
    @AppStorage("reviewLayout.preview.filmstripPosition") private var filmstripPosition = FilmstripPosition.bottom
    private var paneSizes = ReviewPaneSizes(window: .preview)
    @State private var splitPresentation = ReviewSplitPresentation()
    @State private var previewSession = PreviewSession()
    @State private var showsFilmstrip = true
    @State private var panelsAreHidden = false
    @State private var foldersHaveFocus = false
    @State private var editsCustomSorts = false

    private var sidebarBackground: AnyShapeStyle {
        ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .regularMaterial)
    }

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.mode == .compare ? .compare : .preview
        let content = tab.flatMap { $0.canReviewPhotos ? PreviewContent(workspace: workspace, tab: $0,
                                                                        mode: mode, session: previewSession,
                                                                        colorScheme: colorScheme) : nil }
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let focusCommandsBlocked = commandsBlocked || tab?.focused == nil
        let folders = panelBinding($showsFolders)
        let details = panelBinding($showsDetails, isMetadataEditor: true)
        let filmstrip = panelBinding($showsFilmstrip)
        previewLayout(content, tab: tab)
        .background {
            PreviewKeyRouter(workspace: workspace, tabID: tab?.id,
                             foldersHaveFocus: splitPresentation.visible.contains(.folders) && foldersHaveFocus)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background {
            ReviewShortcutRegistration(workspace: workspace, window: .preview, kind: .canvas,
                                       actions: shortcutActions(content, folders: folders, details: details, filmstrip: filmstrip),
                                       revealDetails: { details.wrappedValue = true })
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: tab?.id) { _, _ in previewSession = PreviewSession() }
        .task(id: workspace.previewMarkNotice) {
            guard let notice = workspace.previewMarkNotice else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if workspace.previewMarkNotice == notice { workspace.previewMarkNotice = nil }
        }
        .focusedSceneValue(\.reviewSidePanes, ReviewSidePaneBindings(folders: folders, details: details))
        .focusedSceneValue(\.previewFilmstrip, filmstrip)
        .focusedSceneValue(\.previewFilmstripPosition, $filmstripPosition)
        .focusedSceneValue(\.reviewLayoutCommands, ReviewLayoutCommands(
            panelsAreHidden: panelsAreHidden, togglePanels: togglePanels, resetLayout: resetLayout
        ))
        .navigationTitle(tab?.focused?.storageStem ?? "Preview")
        .toolbar(id: "frame-review.preview") {
            reviewToolbarItem("preview.filename", in: colorScheme) {
                ReviewToolbarTitle(title: tab?.focused?.storageStem ?? "Preview", label: "Filename",
                                   representedURL: tab?.focused?.primary.url, rename: tab.flatMap { tab in
                    guard tab.canWrite, let capture = tab.focused else { return nil }
                    return { name in workspace.renamePhotoInline(capture, stem: name, in: tab) }
                })
                .fixedSize()
            }
            ToolbarSpacer(.fixed, placement: .automatic)
            ToolbarSpacer(.flexible, placement: .automatic)
            Group {
                reviewToolbarItem("preview.folders", in: colorScheme) {
                    ReviewSidePaneToggle(workspace: workspace, pane: .folders, isOn: folders)
                        .disabled(commandsBlocked)
                }
                .visibilityPriority(.high)
                reviewToolbarItem("preview.contact-sheet", in: colorScheme) {
                    ReviewToolbarButton("Contact Sheet", systemImage: "square.grid.2x2",
                                        help: workspace.shortcutHelp("Show the Contact Sheet", for: .showContactSheet), action: workspace.showGrid)
                        .disabled(commandsBlocked)
                }
                reviewToolbarItem("preview.filmstrip", in: colorScheme) {
                    Toggle(isOn: filmstrip) {
                        ReviewToolbarLabel("Filmstrip", systemImage: "film")
                            .modifier(ReviewToolbarCapsule(inset: 7, selected: filmstrip.wrappedValue))
                    }
                    .toggleStyle(.button)
                    .modifier(ReviewToolbarButtonAppearance())
                    .help(workspace.shortcutHelp(filmstrip.wrappedValue ? "Hide Filmstrip" : "Show Filmstrip", for: .toggleFilmstrip))
                    .disabled(commandsBlocked || tab?.canReviewPhotos != true)
                }
                ToolbarSpacer(.fixed, placement: .automatic)
                reviewToolbarItem("preview.filter", in: colorScheme) {
                    ReviewToolbarFilters(workspace: workspace, tab: tab)
                        .disabled(commandsBlocked || tab?.canReviewPhotos != true)
                }
                .visibilityPriority(.high)
                reviewToolbarItem("preview.sort", in: colorScheme) {
                    ReviewToolbarSortMenu(workspace: workspace, tab: tab, surfaceMode: mode)
                        .disabled(commandsBlocked || tab?.canReviewPhotos != true)
                }
                ToolbarSpacer(.fixed, placement: .automatic)
                reviewToolbarItem("preview.one-up", in: colorScheme) {
                    ReviewToolbarButton("1-Up", systemImage: "photo", help: workspace.shortcutHelp("Show one frame", for: .singlePhoto)) {
                        workspace.setPreviewLayout(.single)
                    }
                    .disabled(commandsBlocked || mode != .compare || tab?.canReviewPhotos != true)
                }
                reviewToolbarItem("preview.compare", in: colorScheme) {
                    ReviewComparisonMenu(workspace: workspace, window: .preview)
                }
                reviewToolbarItem("preview.pin-reference", in: colorScheme) {
                    ReviewToolbarButton("Pin Reference", systemImage: "pin",
                                        help: workspace.shortcutHelp("Use the candidate as the reference", for: .pinReference), action: workspace.pinReference)
                        .disabled(commandsBlocked || mode != .compare || !workspace.canPinComparisonReference)
                }
                ToolbarSpacer(.fixed, placement: .automatic)
                reviewToolbarItem("preview.tag", in: colorScheme) {
                    let capture = tab?.focused
                    let tagged = capture.flatMap { workspace.saved.marks[$0.id]?.picked } == true
                    ReviewToolbarButton(tagged ? "Untag" : "Tag", systemImage: tagged ? "tag.fill" : "tag",
                                        help: workspace.shortcutHelp(tagged ? "Untag Frame" : "Tag Frame", for: .toggleTag)) {
                        guard workspace.permitsPreviewMark(in: mode, for: capture) else { return }
                        workspace.toggleReviewTag(surfaceMode: mode)
                    }
                    .disabled(focusCommandsBlocked)
                }
                reviewToolbarItem("preview.external-editor", in: colorScheme) {
                    ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square",
                                        help: workspace.shortcutHelp("Open in Editor", for: .openInEditor), action: workspace.openInEditor)
                        .disabled(commandsBlocked || !workspace.canOpenInEditor)
                }
                fileActions
                reviewToolbarItem("preview.details", in: colorScheme) {
                    ReviewSidePaneToggle(workspace: workspace, pane: .details, isOn: details)
                        .disabled(commandsBlocked)
                }
                .visibilityPriority(.high)
            }
            .defaultCustomization(.hidden)
        }
        .modifier(ReviewToolbarTheme())
        .sheet(isPresented: $editsCustomSorts) {
            CustomReviewSortEditor(workspace: workspace)
                .modifier(ReviewWindowSurface())
        }
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("preview.open-folder", in: colorScheme) {
            ReviewToolbarButton("Open Folder", systemImage: "folder",
                                help: workspace.shortcutHelp("Open Folder", for: .openFolder),
                                action: workspace.openFolder)
                .disabled(commandsBlocked)
        }
        reviewToolbarItem("preview.ingest", in: colorScheme) {
            ReviewToolbarButton("Ingest", systemImage: "sdcard",
                                help: workspace.shortcutHelp("Ingest", for: .ingest),
                                action: workspace.beginIngest)
                .disabled(commandsBlocked || workspace.runningTransfer || workspace.exports.isWorking
                          || workspace.captureOneCatalogStatus != nil)
        }
        reviewToolbarItem("preview.rename", in: colorScheme) {
            ReviewToolbarButton("Rename", systemImage: "pencil.and.outline",
                                help: workspace.renameSelectionProblem ?? workspace.shortcutHelp("Rename Selection", for: .rename),
                                action: workspace.beginRename)
                .disabled(commandsBlocked || !workspace.canRename)
        }
        reviewToolbarItem("preview.copy-photos", in: colorScheme) {
            ReviewToolbarButton("Copy Photos", systemImage: "document.on.document",
                                help: workspace.shortcutHelp("Copy the selected photos in view", for: .copyPhotos),
                                action: workspace.beginCopyPhotos)
                .disabled(commandsBlocked || !workspace.canBeginCopyPhotos)
        }
        reviewToolbarItem("preview.export-photos", in: colorScheme) {
            ReviewToolbarButton("Export Photos", systemImage: "square.and.arrow.up",
                                help: workspace.shortcutHelp("Export the selected photos in view", for: .exportPhotos),
                                action: workspace.beginExport)
                .disabled(!workspace.canBeginExport)
        }
        reviewToolbarItem("preview.find-filename", in: colorScheme) {
            ReviewToolbarButton("Find", systemImage: "magnifyingglass",
                                help: workspace.shortcutHelp("Find by Filename", for: .findByFilename),
                                action: workspace.findFilename)
                .disabled(commandsBlocked || workspace.activeTab?.canReviewPhotos != true)
        }
    }

    private func shortcutActions(
        _ content: PreviewContent?, folders: Binding<Bool>, details: Binding<Bool>, filmstrip: Binding<Bool>
    ) -> [ShortcutCommand: ReviewCommandAction] {
        var actions = content?.shortcutActions ?? [:]
        actions[.toggleFolders] = .init(isEnabled: true) { folders.wrappedValue.toggle() }
        actions[.toggleDetails] = .init(isEnabled: true) { details.wrappedValue.toggle() }
        actions[.toggleFilmstrip] = .init(isEnabled: content != nil) { filmstrip.wrappedValue.toggle() }
        actions[.filmstripBottom] = .init(isEnabled: true) { filmstripPosition = .bottom }
        actions[.filmstripLeft] = .init(isEnabled: true) { filmstripPosition = .left }
        actions[.togglePanels] = .init(isEnabled: true, perform: togglePanels)
        actions[.resetLayout] = .init(isEnabled: true, perform: resetLayout)
        actions[.editCustomSorts] = .init(isEnabled: content != nil) { editsCustomSorts = true }
        return actions
    }

    private func previewLayout(_ content: PreviewContent?, tab: ReviewTab?) -> some View {
        let strip = filmstripPosition == .bottom ? ReviewResizablePane.filmstripBottom : .filmstripLeft
        return VStack(spacing: 0) {
            ReviewSplitHost(
                configuration: .init(
                    folders: !panelsAreHidden && showsFolders ? paneSizes[.folders] : nil,
                    details: !panelsAreHidden && showsDetails ? paneSizes[.details] : nil,
                    filmstrip: !panelsAreHidden && showsFilmstrip && content?.tab.visible.isEmpty == false
                        ? paneSizes[strip] : nil,
                    position: filmstripPosition, isPreview: true
                ),
                presentation: splitPresentation,
                folders: AnyView(FolderSidebarView(workspace: workspace, window: .preview,
                                                   onFocusChange: { foldersHaveFocus = $0 }).background(sidebarBackground)),
                canvas: AnyView(previewCanvas(content, tab: tab).foregroundStyle(ReviewTheme.text(in: colorScheme))),
                details: AnyView(previewDetails(content).foregroundStyle(ReviewTheme.text(in: colorScheme))),
                filmstrip: AnyView(Group {
                    if let content {
                        PreviewFilmstrip(workspace: workspace, tab: content.tab, mode: content.mode,
                                         position: filmstripPosition).id(content.tab.id)
                    }
                }),
                sizeChanged: { pane, extent in paneSizes[pane] = extent }
            )
            .overlay(alignment: .top) { ReviewToolbarShadow() }
            ReviewFooter(workspace: workspace, window: .preview, height: 34) {
                if let content {
                    content.informationBar
                } else if let tab {
                    ReviewFolderPath(url: tab.lease.url)
                }
            }
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .background(ReviewTheme.background(ReviewTheme.canvas, in: colorScheme, light: Color.clear))
    }

    @ViewBuilder
    private func previewCanvas(_ content: PreviewContent?, tab: ReviewTab?) -> some View {
        if let content {
            PreviewCanvasView(content: content, showsMarks: !splitPresentation.visible.contains(.details))
                .id(content.tab.id)
        } else if let tab {
            ReviewFolderUnavailableView(workspace: workspace, tab: tab)
        } else {
            ContentUnavailableView("No Folder Open", systemImage: "photo.on.rectangle.angled")
        }
    }

    private func previewDetails(_ content: PreviewContent?) -> some View {
        Group {
            if splitPresentation.visible.contains(.details) {
                if let content {
                    MetadataInspector(workspace: workspace, tab: content.tab, surfaceMode: content.mode).id(content.tab.id)
                } else {
                    ReviewDetailsPlaceholder()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarBackground)
    }

    private func panelBinding(_ preference: Binding<Bool>, isMetadataEditor: Bool = false) -> Binding<Bool> {
        Binding(get: { !panelsAreHidden && preference.wrappedValue }, set: { visible in
            let apply: @MainActor () -> Void = {
                if visible { panelsAreHidden = false }
                preference.wrappedValue = visible
            }
            if isMetadataEditor, !visible, !panelsAreHidden, preference.wrappedValue,
               let tab = workspace.activeTab,
               workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply) { return }
            apply()
        })
    }

    private func togglePanels() {
        let hidden = !panelsAreHidden
        let apply: @MainActor () -> Void = { panelsAreHidden = hidden }
        if hidden, showsDetails, let tab = workspace.activeTab,
           workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply) { return }
        apply()
    }

    private func resetLayout() {
        panelsAreHidden = false
        showsFolders = false
        showsDetails = true
        showsFilmstrip = true
        filmstripPosition = .bottom
        for pane in [ReviewResizablePane.folders, .details, .filmstripBottom, .filmstripLeft] {
            paneSizes[pane] = pane.defaultSize
        }
    }
}

private struct PreviewCanvasView: View {
    let content: PreviewContent
    let showsMarks: Bool

    var body: some View { content.canvas(showsMarks: showsMarks) }
}

private struct PreviewFilmstrip: View {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    let position: FilmstripPosition
    @Environment(\.reviewPaneIsVisible) private var isVisible
    @Environment(\.reviewSplitIsResizing) private var isResizing

    var body: some View {
        ReviewGrid(
            workspace: workspace, tab: tab, lease: tab.lease, filmstrip: true, surfaceMode: mode, layout: tab.layoutGeneration,
            selected: tab.selection, focus: tab.focus, revealRequest: nil, marks: workspace.saved.marks,
            ratings: workspace.ratings, labels: workspace.portableLabels,
            thumbnailSize: 106, preferPairedJPEG: workspace.preferences.preferPairedJPEG,
            filmstripPosition: position, filmstripIsVisible: isVisible, filmstripIsResizing: isResizing
        )
        .accessibilityLabel("Filmstrip")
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

@MainActor @Observable
private final class PreviewSession {
    var linked = true
    var magnification: PreviewMagnification = .fit
    var referenceMagnification: PreviewMagnification = .fit
    let panLink = PreviewPanLink()
    var eyeZoomRequest: EyeZoomRequest?
    var eyeZoomStatus: String?
    var fitPercentage: CGFloat?
}

@MainActor
private struct PreviewContent {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    @Bindable var session: PreviewSession
    let colorScheme: ColorScheme

    func canvas(showsMarks: Bool) -> some View {
        let focused = tab.focused
        let focusIsReference = mode == .compare && focused != nil && focused?.id == tab.reference
        let spacing: CGFloat = focusIsReference ? 0 : 1
        let layout = tab.previewLayout == .vertical
            ? AnyLayout(VStackLayout(spacing: spacing))
            : AnyLayout(HStackLayout(spacing: spacing))
        let marks = showsMarks ? focused.map {
            PreviewMarkOverlay(workspace: workspace, tab: tab, capture: $0, mode: mode)
        } : nil
        return layout {
            if mode == .compare {
                PreviewPane(
                    workspace: workspace, capture: focusIsReference ? nil : tab.pinned, lease: tab.lease,
                    title: "Reference", magnification: session.linked ? $session.magnification : $session.referenceMagnification,
                    acceptsKeys: false, panLink: session.panLink
                )
                // Keep the reference's independent pan position when the Contact Sheet focuses the pin.
                .frame(width: focusIsReference ? 0 : nil, height: focusIsReference ? 0 : nil)
                .clipped()
                .accessibilityHidden(focusIsReference)
            }
            PreviewPane(
                workspace: workspace, capture: focused, lease: tab.lease,
                title: mode == .compare ? (focusIsReference ? "Reference" : "Candidate") : nil,
                magnification: $session.magnification,
                acceptsKeys: true, panLink: session.panLink,
                onFitPercentageChange: { session.fitPercentage = $0 }, emptyMessage: emptyMessage,
                eyeZoom: session.eyeZoomRequest, onEyeZoomComplete: completeEyeZoom,
                navigation: (tab, mode), marks: marks
            )
        }
        .background {
            if mode == .compare && colorScheme == .dark { Color(nsColor: ReviewTheme.divider) }
        }
        .overlay(alignment: .topTrailing) {
            if let message = session.eyeZoomStatus {
                Text(message)
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .task(id: session.eyeZoomStatus) {
            guard let message = session.eyeZoomStatus else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if session.eyeZoomStatus == message { session.eyeZoomStatus = nil }
        }
        .onChange(of: tab.focused?.primary) { _, _ in resetInspectionGestures() }
        .onChange(of: tab.pinned) { _, _ in session.panLink.cancelPinches() }
        .onChange(of: ObjectIdentifier(tab.lease)) { _, _ in resetInspectionGestures() }
        .onChange(of: session.magnification) { _, _ in resetEyeZoom() }
        .onChange(of: mode) { _, _ in resetEyeZoom() }
    }

    var shortcutActions: [ShortcutCommand: ReviewCommandAction] {
        let hasPhoto = tab.focused != nil
        return [
            .zoomIn: .init(isEnabled: hasPhoto) { stepZoom(by: 1) },
            .zoomOut: .init(isEnabled: hasPhoto) { stepZoom(by: -1) },
            .toggleFit: .init(isEnabled: hasPhoto) { setZoom(session.magnification == .fit ? .pixels : .fit) },
            .fit: .init(isEnabled: hasPhoto, perform: fit),
            .actualSize: .init(isEnabled: hasPhoto) { setZoom(.pixels) },
            .zoomToEye: .init(isEnabled: canZoomToEye, perform: zoomToEye),
            .linkZoom: .init(isEnabled: mode == .compare, isChecked: session.linked) { setLinked(!session.linked) }
        ]
    }

    var informationBar: some View {
        HStack(spacing: 8) {
            ReviewFolderPath(url: tab.lease.url)
            informationControls
                .layoutPriority(1)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var informationControls: some View {
        HStack(spacing: 6) {
            if mode == .compare {
                Toggle("Link Zoom", isOn: Binding(get: { session.linked }, set: setLinked))
                    .toggleStyle(.checkbox)
                    .help(workspace.shortcutHelp("Link zoom and pan across both photos", for: .linkZoom))
            }
            HStack(spacing: 6) {
                Button(fitEndpointTitle, action: fit)
                    .fontWeight(session.magnification == .fit ? .semibold : .regular)
                    .help(workspace.shortcutHelp("Fit the whole photo in the viewer", for: .fit))
                ReviewZoomSlider(value: zoomProgress, range: 0...1, label: "Zoom from Fit to 100%")
                    .frame(width: 56)
                    .accessibilityLabel("Zoom from Fit to 100%")
                    .accessibilityValue(zoomDescription)
                Button(actualEndpointTitle) { setZoom(.pixels) }
                    .fontWeight(session.magnification == .pixels ? .semibold : .regular)
                    .help(workspace.shortcutHelp("Show one photo pixel per display pixel", for: .actualSize))
            }
            .disabled(tab.focused == nil)
            framePosition
        }
    }

    private var framePosition: some View {
        let index = tab.focus.flatMap { tab.position[$0] }
        let frameNumber = index.map { $0 + 1 } ?? 0
        return ReviewFooterCount(
            number: frameNumber, total: tab.visible.count, label: "Frame Position",
            explanation: frameNumber > 0
                ? "Frame \(frameNumber) of \(tab.visible.count) in view"
                : "No current frame, \(tab.visible.count) in view"
        )
    }

    private var emptyMessage: String? {
        guard tab.visible.isEmpty else { return nil }
        if tab.isLoading { return "Reading folder…" }
        if tab.metadataLoading { return "Reading ratings and labels…" }
        return tab.captures.isEmpty ? "No supported photos" : "No frames match the current filters"
    }

    private var zoomProgress: Binding<Double> {
        Binding(get: { session.magnification.progress }, set: { progress in
            setZoom(PreviewMagnification(progress: progress))
        })
    }

    private var fitEndpointTitle: String {
        if case .belowFit(let scale) = session.magnification {
            return percentage((session.fitPercentage ?? 100) * scale)
        }
        return "Fit"
    }

    private var actualEndpointTitle: String {
        if case .beyondPixels(let scale) = session.magnification { return percentage(100 * scale) }
        return "100%"
    }

    private func percentage(_ value: CGFloat) -> String {
        Double(value).formatted(.number.precision(.fractionLength(0...(value < 1 ? 4 : 0)))) + "%"
    }

    private var zoomDescription: String {
        switch session.magnification {
        case .belowFit: fitEndpointTitle
        case .fit: "Fit"
        case .pixels: "100%"
        case .beyondPixels: actualEndpointTitle
        case .towardPixels: "\(Int((session.magnification.progress * 100).rounded()))% of the way from Fit to 100%"
        }
    }

    private func setZoom(_ amount: PreviewMagnification) {
        if amount == .fit { fit() }
        else {
            session.panLink.cancelPinches()
            session.magnification = amount
        }
    }

    private func stepZoom(by steps: Int) {
        setZoom(session.magnification.stepped(by: steps))
    }

    private func fit() {
        resetInspectionGestures()
        session.panLink.centerForFit()
        session.magnification = .fit
    }

    private func resetInspectionGestures() {
        session.panLink.cancelPinches()
        resetEyeZoom()
    }

    private var canZoomToEye: Bool {
        tab.focused != nil && session.eyeZoomRequest == nil && !workspace.hasReviewModal && !workspace.isQuitting
    }

    private func zoomToEye() {
        guard canZoomToEye, workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
              let capture = tab.focused else { return }
        session.panLink.cancelPinches()
        session.eyeZoomStatus = nil
        session.eyeZoomRequest = EyeZoomRequest(capture: capture, leaseID: ObjectIdentifier(tab.lease),
                                       magnification: session.magnification, anchor: session.panLink.candidateAnchor)
    }

    private func resetEyeZoom() {
        session.eyeZoomRequest = nil
        session.eyeZoomStatus = nil
    }

    private func completeEyeZoom(_ request: EyeZoomRequest, _ result: EyeZoomResult) {
        guard session.eyeZoomRequest?.token == request.token else { return }
        session.eyeZoomRequest = nil
        guard workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
              tab.focused?.id == request.capture.id, tab.focused?.primary == request.capture.primary,
              ObjectIdentifier(tab.lease) == request.leaseID, !workspace.hasReviewModal, !workspace.isQuitting,
              session.magnification == request.magnification, session.panLink.candidateAnchor == request.anchor
        else { return }

        switch result {
        case .eye(let point):
            session.panLink.focusCandidate(at: point)
            session.magnification = .pixels
        case .noEye:
            session.eyeZoomStatus = "No eye found"
        case .unavailable:
            session.eyeZoomStatus = "Eye detection unavailable"
        }
    }

    private func setLinked(_ value: Bool) {
        if !value { session.referenceMagnification = session.magnification }
        session.linked = value
        session.panLink.setLinked(value)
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
        view.startMonitoringIfAttached()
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
            startMonitoringIfAttached()
        }

        func startMonitoringIfAttached() {
            guard window != nil, monitor == nil else { return }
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
            if (window.firstResponder as? GridSurface)?.handleFilmstripSelectionKey(event) == true { return true }
            return workspace.handleKey(event, surfaceMode: workspace.activeTab?.mode == .compare ? .compare : .preview)
        }
    }
}

private struct PreviewMarkOverlay: View {
    let workspace: Workspace
    let tab: ReviewTab
    let capture: PhotoCapture
    let mode: ReviewMode

    var body: some View {
        let writable = workspace.canWriteMetadata(for: capture, in: tab)
        let pending = workspace.metadataPending.contains(capture.id)
        let canEditMarks = writable && (!pending || workspace.requestedMarks[capture.id] != nil)
        let labelControls = tagAndColor(canLabel: canEditMarks)
        let ratingControls = stars(canRate: canEditMarks)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                labelControls.fixedSize()
                Spacer(minLength: 0)
                ratingControls.fixedSize()
            }
            VStack(spacing: 5) {
                labelControls.frame(maxWidth: .infinity, alignment: .leading)
                ratingControls.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(10)
        .controlSize(.small)
        .environment(\.colorScheme, .dark)
        .disabled(!canMark)
    }

    private var canMark: Bool {
        !workspace.hasReviewModal && !workspace.isQuitting && workspace.activeTab === tab && tab.focused?.id == capture.id
    }

    private func tagAndColor(canLabel: Bool) -> some View {
        let mark = workspace.saved.marks[capture.id] ?? LocalMark()
        let label = workspace.portableLabels[capture.id] ?? (mark.label == .none ? "" : mark.label.title)
        return HStack(spacing: 8) {
            ReviewMarkTagButton(picked: mark.picked) {
                guard canMark, workspace.permitsPreviewMark(in: mode, for: capture) else { return }
                workspace.togglePick(surfaceMode: mode)
            }
            InspectorLabelPicker(current: label) {
                guard canMark, workspace.permitsPreviewMark(in: mode, for: capture) else { return }
                workspace.setLabel($0, surfaceMode: mode)
            }
            .disabled(!canLabel)
            .id(capture.id)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(.black.opacity(0.72), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview-marks-tag-color")
    }

    private func stars(canRate: Bool) -> some View {
        let rating = workspace.requestedRating(for: capture.id) ?? workspace.ratings[capture.id] ?? 0
        return ReviewMarkRatingButtons(workspace: workspace, rating: rating) { number in
            guard canMark, workspace.permitsPreviewMark(in: mode, for: capture) else { return }
            workspace.toggleRating(number, surfaceMode: mode)
        }
        .disabled(!canRate)
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(.black.opacity(0.72), in: Capsule())
        .accessibilityIdentifier("preview-marks-rating")
    }
}

struct PreviewMarkTarget: Equatable {
    private let tabID: UUID
    private let leaseID: ObjectIdentifier
    private let captureID: PhotoCapture.ID
    private let primary: PhotoFile
    private let raster: PhotoFile?

    @MainActor init(tab: ReviewTab, capture: PhotoCapture) {
        self.init(tabID: tab.id, lease: tab.lease, capture: capture)
    }

    init(tabID: UUID, lease: FolderLease, capture: PhotoCapture) {
        self.tabID = tabID
        leaseID = ObjectIdentifier(lease)
        captureID = capture.id
        primary = capture.primary
        raster = capture.raster
    }

    @MainActor func captureIfVisible(in tab: ReviewTab) -> PhotoCapture? {
        guard let index = tab.position[captureID] else { return nil }
        let capture = tab.visible[index]
        return self == PreviewMarkTarget(tab: tab, capture: capture) ? capture : nil
    }
}

private struct PreviewLookaheadWork: Equatable {
    let tabID: UUID
    let leaseID: ObjectIdentifier
    let layout: Int
    let position: Int
    let current: ReviewImageRequest
    let forward: [ReviewImageRequest]
    let backward: [ReviewImageRequest]
}

@MainActor
private final class PreviewLookahead {
    static let distance = 3
    static let thumbnailPixels = 384

    private var previous: PreviewLookaheadWork?
    private var forwardFirst = true
    private var queued: [ReviewImageRequest] = []
    private var active: (request: ReviewImageRequest, id: UUID, task: Task<Void, Never>)?

    func update(_ work: PreviewLookaheadWork?, using media: MediaPipeline, lease: FolderLease) {
        guard let work else {
            cancel()
            return
        }
        if let previous, previous.tabID == work.tabID, previous.leaseID == work.leaseID,
           previous.layout == work.layout {
            if previous.position != work.position { forwardFirst = work.position > previous.position }
        } else {
            cancel()
        }
        previous = work
        let ahead = forwardFirst ? work.forward : work.backward
        let behind = forwardFirst ? work.backward : work.forward
        queued = [ahead.first, behind.first].compactMap { $0 } + ahead.dropFirst() + behind.dropFirst()
        if let active, active.request != work.current, !queued.contains(active.request) {
            active.task.cancel()
            self.active = nil
        }
        drain(using: media, lease: lease)
    }

    func cancel() {
        active?.task.cancel()
        active = nil
        previous = nil
        queued.removeAll()
        forwardFirst = true
    }

    private func drain(using media: MediaPipeline, lease: FolderLease) {
        guard active == nil else { return }
        while !queued.isEmpty {
            let request = queued.removeFirst()
            guard media.peekCachedImage(for: request) == nil else { continue }
            let id = UUID()
            let task = Task(priority: .utility) { [weak self] in
                _ = try? await media.image(for: request, priority: .previewLookahead)
                withExtendedLifetime(lease) {}
                guard let self, active?.id == id else { return }
                active = nil
                drain(using: media, lease: lease)
            }
            active = (request, id, task)
            return
        }
    }
}

private struct PreviewPane: View {
    private struct FitExtent: Equatable {
        let pixels: Int
        let isDragging: Bool
    }

    private struct ScopedWork<Request: Equatable>: Equatable {
        let request: Request?
        let lease: ObjectIdentifier
    }

    private struct DetailFallback: Equatable {
        let detail: ReviewImageRequest
        let preview: ReviewImageRequest
    }

    private struct FitPrefetch: Equatable {
        let current: ReviewImageRequest
        let neighbors: [ReviewImageRequest]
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
    var onFitPercentageChange: ((CGFloat?) -> Void)? = nil
    var emptyMessage: String? = nil
    var eyeZoom: EyeZoomRequest? = nil
    var onEyeZoomComplete: ((EyeZoomRequest, EyeZoomResult) -> Void)? = nil
    var navigation: (tab: ReviewTab, mode: ReviewMode)? = nil
    var marks: PreviewMarkOverlay? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var backingScale
    @Environment(\.reviewSplitIsResizing) private var isSplitResizing
    @State private var fitPixels: Int?
    @State private var rendered: RenderedFrame?
    @State private var quickPreview: RenderedFrame?
    @State private var failure: (request: ReviewImageRequest, message: String)?
    @State private var inspection: (work: ScopedWork<ReviewImageRequest>, request: ReviewImageRequest)?
    @State private var lookahead = PreviewLookahead()

    var body: some View {
        VStack(spacing: 0) {
            viewport.overlay(alignment: .bottom) { marks }
            if let title {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.semibold)
                    if let capture {
                        Text(capture.filename)
                            .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: acceptsKeys))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .bar))
                .accessibilityHidden(true)
            }
        }
        .task(id: eyeZoom) {
            guard let work = eyeZoom, capture?.id == work.capture.id, capture?.primary == work.capture.primary,
                  ObjectIdentifier(lease) == work.leaseID else { return }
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
            let measuredPixels = min(4800, max(768, ((physical + 255) / 256) * 256))
            let fitBucket = fitPixels ?? measuredPixels
            let pairedJPEG = workspace.preferences.preferPairedJPEG
            let fitRequest = capture.map {
                reviewRequest($0, representation: .fit, pixels: fitBucket, pairedJPEG: pairedJPEG)
            }
            let detailWork = ScopedWork(request: capture.map {
                reviewRequest($0, representation: .detail, pixels: 8192, pairedJPEG: false)
            }, lease: ObjectIdentifier(lease))
            let inspecting = magnification.inspectsPixels && detailWork.request != nil
            let inspectionWork = ScopedWork(request: magnification == .fit ? nil : detailWork.request, lease: detailWork.lease)
            let knownDetail = (inspection?.work == detailWork ? inspection?.request : nil)
                ?? detailWork.request.flatMap { workspace.media.peekCachedInspectionRequest(for: $0) }
            let prepared = inspecting ? knownDetail : nil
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
            let quickRequest = capture.map {
                navigationThumbnail($0, pairedJPEG: pairedJPEG)
            }
            let nearby = quickRequest.flatMap { thumbnailLookahead(current: $0, pairedJPEG: pairedJPEG) }
            let draft = (exact ?? fullFallback ?? retained?.image ?? fitFallback) == nil
                ? quickRequest.flatMap { workspace.media.peekCachedThumbnail(for: $0) }
                    ?? capture.flatMap { quickPreview?.belongs(to: $0) == true ? quickPreview?.image : nil }
                : nil
            let display = exact ?? fullFallback ?? retained?.image ?? fitFallback ?? draft
            let quickWork = ScopedWork(request: display == nil ? quickRequest : nil, lease: detailWork.lease)
            let markTarget = display == nil ? nil : capture.flatMap { capture in
                navigation.map { PreviewMarkTarget(tabID: $0.tab.id, lease: lease, capture: capture) }
            }
            let fullRendition = (!inspecting || prepared != nil) && (exact != nil || fullFallback != nil)
            let prefetchWork = ScopedWork(
                request: navigation != nil && fullRendition && !inspecting && !workspace.runningTransfer
                    ? fitRequest.flatMap { fitPrefetch(current: $0, pairedJPEG: pairedJPEG) } : nil,
                lease: detailWork.lease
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
            let measuredLongSide: Int? = {
                if let sourceSize = (prepared ?? knownDetail)?.inspectedLongSide { return sourceSize }
                guard let fitRequest, !fitRequest.isRAW, fitRequest.url == capture?.primary.url else { return nil }
                let fitImage = if request == fitRequest { exact }
                    else if retained?.request == fitRequest { retained?.image }
                    else { workspace.media.peekCachedImage(for: fitRequest) }
                guard let fitImage else { return nil }
                let longSide = max(fitImage.pixelWidth, fitImage.pixelHeight)
                return longSide < fitRequest.maximumPixelSize ? longSide : nil
            }()
            let estimatedLongSide = measuredLongSide ?? display.map { max(fitBucket, $0.pixelWidth, $0.pixelHeight) * 2 }
            let fitPercentage = measuredLongSide.flatMap { longSide -> CGFloat? in
                guard let display, display.pixelWidth > 0, display.pixelHeight > 0 else { return nil }
                let fitted = min(width / CGFloat(display.pixelWidth), height / CGFloat(display.pixelHeight))
                return fitted * CGFloat(max(display.pixelWidth, display.pixelHeight)) * backingScale / CGFloat(longSide) * 100
            }
            let viewerValue = viewerDescription(for: display, isOriginal: inspecting && pixelStatus == .ready)
            let viewerHelp: String? = if display != nil {
                error ?? (pixelStatus == .loading ? "Loading original pixels…" :
                          pixelStatus == .previewOnly ? "Preview pixels only" :
                          exact == nil ? "Loading full preview…" : nil)
            } else {
                nil
            }
            let dragTarget = capture.flatMap { capture in
                workspace.activeTab.map { PreviewMarkTarget(tab: $0, capture: capture) }
            }
            let dragSelection: () -> (captures: [PhotoCapture], lease: FolderLease)? = { [weak workspace] in
                guard let workspace, !workspace.hasReviewModal, let tab = workspace.activeTab,
                      let capture = dragTarget?.captureIfVisible(in: tab) else { return nil }
                return (workspace.capturesForDragging(capture), tab.lease)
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
                if colorScheme == .dark {
                    Color(nsColor: ReviewTheme.canvas)
                } else {
                    Color(red: 0.055, green: 0.065, blue: 0.08)
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    sourceRevision: detailWork.request?.revision, estimatedLongSide: measuredLongSide,
                    provisionalLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink,
                    allowsPinch: allowsPinch, readPinchSize: readPinchSize, markWorkspace: acceptsKeys ? workspace : nil,
                    markTarget: markTarget, dragSelection: dragSelection,
                    profileIndex: profileIndex, profileKey: request?.hashValue ?? 0
                )
                #else
                NativePreview(
                    image: display?.image, magnification: $magnification, captureID: capture?.id,
                    sourceRevision: detailWork.request?.revision, estimatedLongSide: measuredLongSide,
                    provisionalLongSide: estimatedLongSide, isProvisional: !fullRendition,
                    prefersInitialFocus: acceptsKeys, title: title, viewerValue: viewerValue, viewerHelp: viewerHelp, link: panLink,
                    allowsPinch: allowsPinch, readPinchSize: readPinchSize, markWorkspace: acceptsKeys ? workspace : nil,
                    markTarget: markTarget, dragSelection: dragSelection
                )
                #endif
                if display == nil {
                    if request == nil {
                        Text(emptyMessage ?? (acceptsKeys ? "Choose a candidate frame" : "Choose a reference frame"))
                            .foregroundStyle(.white.opacity(0.55))
                    } else if let error {
                        Text(error).font(.callout).foregroundStyle(.white.opacity(0.7))
                            .padding(24)
                    }
                }
            }
            .onChange(of: fitPercentage, initial: true) { _, percentage in onFitPercentageChange?(percentage) }
            .onChange(of: nearby, initial: true) { _, work in
                lookahead.update(work, using: workspace.media, lease: lease)
            }
            .onDisappear { lookahead.cancel() }
            .task(id: quickWork, priority: .userInitiated) {
                guard let capture, let request = quickWork.request else { return }
                defer { withExtendedLifetime(lease) {} }
                guard let image = try? await workspace.media.image(for: request, priority: .preview),
                      !Task.isCancelled else { return }
                quickPreview = RenderedFrame(captureID: capture.id, request: request, image: image)
            }
            .task(id: FitExtent(pixels: measuredPixels, isDragging: isSplitResizing)) {
                guard !isSplitResizing, fitPixels != measuredPixels else { return }
                if fitPixels != nil {
                    do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                fitPixels = measuredPixels
            }
            .task(id: inspectionWork, priority: .utility) {
                guard let base = inspectionWork.request, inspection?.work != inspectionWork else { return }
                defer { withExtendedLifetime(lease) {} }
                let detail = if let prepared { prepared } else { await base.inspectionRequest() }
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
                defer { workspace.signposter.endInterval("PreviewDecodeTask", signpost) }
                do {
                    let image: ReviewImage
                    if let exact {
                        image = exact
                    } else {
                        image = try await workspace.media.image(for: request, priority: acceptsKeys ? .preview : .visible)
                    }
                    guard !Task.isCancelled else { return }
                    #if FRAME_REVIEW_PROFILE_PREVIEW
                    if acceptsKeys { ReviewLatencyProfile.record("preview_task_ready", index: profileIndex, key: request.hashValue) }
                    #endif
                    rendered = RenderedFrame(captureID: capture.id, request: request, image: image)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { failure = (request, error.localizedDescription) }
                }
            }
            .task(id: prefetchWork, priority: .utility) {
                guard let work = prefetchWork.request, currentNavigation != nil, !Task.isCancelled,
                      !magnification.inspectsPixels, !workspace.runningTransfer else { return }
                defer { withExtendedLifetime(lease) {} }
                await prefetch(work.neighbors)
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
        } else if let cached = workspace.media.peekCachedInspectionRequest(for: request) {
            detail = cached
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

    private var currentNavigation: (tab: ReviewTab, mode: ReviewMode)? {
        guard let capture, let navigation, workspace.activeTab === navigation.tab,
              navigation.tab.lease === lease, navigation.tab.focused == capture,
              navigation.mode == (navigation.tab.mode == .compare ? .compare : .preview) else { return nil }
        return navigation
    }

    private func navigationThumbnail(_ capture: PhotoCapture, pairedJPEG: Bool) -> ReviewImageRequest {
        reviewRequest(capture, representation: .thumbnail, pixels: PreviewLookahead.thumbnailPixels, pairedJPEG: pairedJPEG)
    }

    private func thumbnailLookahead(current: ReviewImageRequest, pairedJPEG: Bool) -> PreviewLookaheadWork? {
        guard let (tab, mode) = currentNavigation, let capture, let position = tab.position[capture.id] else { return nil }
        func nearby(by direction: Int) -> [ReviewImageRequest] {
            var requests: [ReviewImageRequest] = []
            var origin = capture.id
            for _ in 0..<PreviewLookahead.distance {
                guard let target = tab.navigationTarget(by: direction, surfaceMode: mode, from: origin) else { break }
                requests.append(navigationThumbnail(target, pairedJPEG: pairedJPEG))
                origin = target.id
            }
            return requests
        }
        return PreviewLookaheadWork(tabID: tab.id, leaseID: ObjectIdentifier(lease), layout: tab.layoutGeneration,
                                    position: position, current: current, forward: nearby(by: 1), backward: nearby(by: -1))
    }

    private func fitPrefetch(current: ReviewImageRequest, pairedJPEG: Bool) -> FitPrefetch? {
        guard let (tab, mode) = currentNavigation else { return nil }
        let neighbors = [1, -1].compactMap { delta -> ReviewImageRequest? in
            guard let neighbor = tab.navigationTarget(by: delta, surfaceMode: mode) else { return nil }
            return reviewRequest(neighbor, representation: .fit, pixels: current.maximumPixelSize, pairedJPEG: pairedJPEG)
        }
        return neighbors.isEmpty ? nil : FitPrefetch(current: current, neighbors: neighbors)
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
    let provisionalLongSide: Int?
    let isProvisional: Bool
    let prefersInitialFocus: Bool
    let title: String?
    let viewerValue: String?
    let viewerHelp: String?
    let link: PreviewPanLink
    let allowsPinch: (NSWindow?) -> Bool
    let readPinchSize: () async -> Int?
    let markWorkspace: Workspace?
    let markTarget: PreviewMarkTarget?
    let dragSelection: () -> (captures: [PhotoCapture], lease: FolderLease)?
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
        view.dragSelection = dragSelection
        view.setAccessibilityLabel(title.map { "\($0) photo viewer" } ?? "Photo viewer")
        view.setAccessibilityValue(viewerValue)
        view.setAccessibilityHelp(viewerHelp)
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let didChange = view.profileCurrentImage !== image
        #endif
        view.display(
            image, magnification: magnification, isProvisional: isProvisional,
            captureID: captureID, sourceRevision: sourceRevision, estimatedLongSide: estimatedLongSide,
            provisionalLongSide: provisionalLongSide
        )
        view.stageMarkTarget(markTarget, in: markWorkspace)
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
    override func menu(for event: NSEvent) -> NSMenu? { viewer?.photoMenu(for: event) }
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
    private weak var markWorkspace: Workspace?
    private var stagedMarkTarget: PreviewMarkTarget?
    private(set) var readyMarkTarget: PreviewMarkTarget?
    private var markSubmissionTime: CFTimeInterval = 0
    private var markDisplayLink: CADisplayLink?
    #if FRAME_REVIEW_PROFILE_PREVIEW
    var profileCurrentImage: CGImage? { currentImage }
    #endif
    private var zoomMode: PreviewMagnification = .fit
    private var isProvisional = false
    private var captureID: PhotoCapture.ID?
    private var sourceRevision: String?
    private var estimatedLongSide: Int?
    private var provisionalLongSide: Int?
    private var pinchTarget: PreviewMagnification?
    private var pendingPinch: (scale: CGFloat, anchor: PreviewAnchor)?
    private var pinchSizeTask: Task<Void, Never>?
    private var geometry: PreviewGeometry?
    private var drag: PreviewDrag?
    private let fileDrag = ReviewPhotoDrag()
    var dragSelection: (() -> (captures: [PhotoCapture], lease: FolderLease)?)?
    private var photoDragStart: (point: CGPoint, captures: [PhotoCapture], lease: FolderLease, image: CGImage)?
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
        let notifications = NotificationCenter.default
        notifications.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        if let window {
            notifications.addObserver(self, selector: #selector(refreshKeyPresentation(_:)),
                                      name: NSWindow.didBecomeKeyNotification, object: window)
        }
        registerMarkPresentation()
        guard let window else {
            drag = nil
            cancelPendingPinch()
            pinchTarget = nil
            return
        }
        updateGeometry()
        focusWhenKey(window)
    }

    private func focusWhenKey(_ window: NSWindow) {
        guard prefersInitialFocus, !didFocus else { return }
        // SwiftUI removes the previous surface during this update. Focus after that removal.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, window.isKeyWindow, !didFocus else { return }
            if window.firstResponder is NSTextView {
                didFocus = true
            } else {
                didFocus = window.makeFirstResponder(self)
            }
        }
    }

    @objc private func refreshKeyPresentation(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        focusWhenKey(window)
        if let workspace = markWorkspace, workspace.previewCandidateView !== self { registerMarkPresentation() }
    }

    func stageMarkTarget(_ target: PreviewMarkTarget?, in workspace: Workspace?) {
        guard markWorkspace !== workspace || stagedMarkTarget != target else { return }
        if markWorkspace !== workspace, markWorkspace?.previewCandidateView === self {
            markWorkspace?.previewCandidateView = nil
        }
        markWorkspace = workspace
        stagedMarkTarget = target
        registerMarkPresentation()
    }

    private func registerMarkPresentation() {
        readyMarkTarget = nil
        markDisplayLink?.isPaused = true
        guard let workspace = markWorkspace, window != nil else {
            if markWorkspace?.previewCandidateView === self { markWorkspace?.previewCandidateView = nil }
            markDisplayLink?.invalidate()
            markDisplayLink = nil
            return
        }
        workspace.previewCandidateView = self
        guard stagedMarkTarget != nil, hasImage else { return }
        markSubmissionTime = CACurrentMediaTime()
        if markDisplayLink == nil {
            let link = displayLink(target: self, selector: #selector(markDisplayUpdated(_:)))
            link.add(to: .main, forMode: .common)
            markDisplayLink = link
        }
        markDisplayLink?.isPaused = false
    }

    @objc private func markDisplayUpdated(_ link: CADisplayLink) {
        guard link === markDisplayLink else { return }
        recordMarkDisplay(at: link.timestamp)
    }

    func recordMarkDisplay(at timestamp: CFTimeInterval) {
        // A callback for a frame preceding the layer assignment cannot authorize this photo.
        guard timestamp >= markSubmissionTime, hasImage, let workspace = markWorkspace, window != nil,
              workspace.previewCandidateView === self, let target = stagedMarkTarget else { return }
        readyMarkTarget = target
        workspace.lastPresentedPreviewTarget = target
        markDisplayLink?.isPaused = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateGeometry()
    }

    func photoMenu(for event: NSEvent) -> NSMenu? {
        guard let workspace = markWorkspace, !workspace.hasReviewModal, let tab = workspace.activeTab,
              let capture = stagedMarkTarget?.captureIfVisible(in: tab), let geometry,
              geometry.imageRect.contains(canvas.convert(event.locationInWindow, from: nil)) else { return nil }
        let captures = workspace.capturesForDragging(capture)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = (target: PreviewMarkTarget(tab: tab, capture: capture), ids: captures.map(\.id))
            menu.addItem(item)
        }
        add("Open in Preview", #selector(openPhotosInPreview(_:)))
        add("Share…", #selector(sharePreviewPhotos(_:)))
        if tab.canWrite {
            add("Duplicate Photos", #selector(duplicatePreviewPhotos(_:)))
            add("Rename Photo…", #selector(renamePreviewPhoto(_:)))
        }
        menu.addItem(.separator())
        add("Reveal in Finder", #selector(revealPreviewPhotos(_:)))
        return menu
    }

    private func photoMenuSelection(_ sender: NSMenuItem) -> (Workspace, ReviewTab, PhotoCapture, [PhotoCapture])? {
        guard let workspace = markWorkspace, let tab = workspace.activeTab, !workspace.hasReviewModal,
              let item = sender.representedObject as? (target: PreviewMarkTarget, ids: [String]),
              let capture = item.target.captureIfVisible(in: tab) else { return nil }
        let captures = item.ids.compactMap { id in tab.position[id].map { tab.visible[$0] } }
        guard captures.count == item.ids.count else { return nil }
        return (workspace, tab, capture, captures)
    }

    @objc private func openPhotosInPreview(_ sender: NSMenuItem) {
        guard let (_, tab, _, captures) = photoMenuSelection(sender),
              let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else { return }
        let lease = tab.lease
        let urls = captures.map { $0.raster?.url ?? $0.primary.url }
        NSWorkspace.shared.open(urls, withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            withExtendedLifetime(lease) {}
        }
    }

    @objc private func sharePreviewPhotos(_ sender: NSMenuItem) {
        guard let (_, _, _, captures) = photoMenuSelection(sender) else { return }
        let urls = captures.map { $0.raster?.url ?? $0.primary.url }
        let point = canvas.convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        NSSharingServicePicker(items: urls).show(relativeTo: NSRect(origin: point, size: .zero), of: canvas, preferredEdge: .minY)
    }

    @objc private func duplicatePreviewPhotos(_ sender: NSMenuItem) {
        guard let (workspace, _, _, captures) = photoMenuSelection(sender) else { return }
        workspace.duplicateSelectedPhotos(captures)
    }

    @objc private func renamePreviewPhoto(_ sender: NSMenuItem) {
        guard let (workspace, _, capture, _) = photoMenuSelection(sender) else { return }
        workspace.select(capture.id, surfaceMode: .grid) { [weak workspace] in
            workspace?.beginRename()
        }
    }

    @objc private func revealPreviewPhotos(_ sender: NSMenuItem) {
        guard let (_, _, _, captures) = photoMenuSelection(sender) else { return }
        NSWorkspace.shared.activateFileViewerSelecting(captures.map { $0.primary.url })
    }

    func beginGesture(_ event: NSEvent) {
        link?.cancelPinches()
        cancelPinch()
        drag = nil
        photoDragStart = nil
        window?.makeFirstResponder(self)
        guard let geometry, let currentImage else { return }
        if event.clickCount == 2 {
            let point = canvas.convert(event.locationInWindow, from: nil)
            guard geometry.imageRect.contains(point) else { return }
            let next: PreviewMagnification = zoomMode == .pixels ? .fit : .pixels
            anchor = next == .pixels ? pointerAnchor(at: point, geometry: geometry) : .center
            link?.moved(self)
            onZoom?(next)
        } else if zoomMode == .fit,
                  geometry.imageRect.contains(canvas.convert(event.locationInWindow, from: nil)),
                  let selection = dragSelection?() {
            photoDragStart = (event.locationInWindow, selection.captures, selection.lease, currentImage)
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
        if let start = photoDragStart {
            let point = event.locationInWindow
            guard hypot(point.x - start.point.x, point.y - start.point.y) >= 5 else { return }
            photoDragStart = nil
            guard zoomMode == .fit, dragSelection?()?.lease === start.lease else { return }
            fileDrag.begin(from: canvas, event: event, captures: start.captures, lease: start.lease,
                           image: NSImage(cgImage: start.image, size: .zero))
            return
        }
        guard let geometry, let origin = drag?.origin(at: event.locationInWindow) else { return }
        moveClip(to: geometry.constrainedOrigin(origin))
    }

    func endGesture() {
        drag = nil
        photoDragStart = nil
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func display(
        _ image: CGImage?, magnification: PreviewMagnification, isProvisional: Bool = false,
        captureID: PhotoCapture.ID? = nil, sourceRevision: String? = nil, estimatedLongSide: Int? = nil,
        provisionalLongSide: Int? = nil
    ) {
        let changed = currentImage !== image
        let changedCapture = self.captureID != captureID || self.sourceRevision != sourceRevision
        let changedEstimate = estimatedLongSide.map { $0 != self.estimatedLongSide } ?? false
            || self.provisionalLongSide != provisionalLongSide
        let acknowledgedPinch = pinchTarget == magnification
        guard changed || changedCapture || zoomMode != magnification || self.isProvisional != isProvisional
                || changedEstimate || acknowledgedPinch else { return }
        if changedCapture {
            cancelPendingPinch()
            pinchTarget = nil
            self.estimatedLongSide = nil
        } else if acknowledgedPinch {
            pinchTarget = nil
        }
        self.captureID = captureID
        self.sourceRevision = sourceRevision
        if let estimatedLongSide { self.estimatedLongSide = estimatedLongSide }
        self.provisionalLongSide = provisionalLongSide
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
        usesDraftPixels && displayedZoom.inspectsPixels && estimatedLongSide == nil && provisionalLongSide == nil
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
        if let estimatedLongSide { return CGFloat(estimatedLongSide) / backingScale }
        guard zoomMode.inspectsPixels, !isProvisional, let currentImage else { return nil }
        return CGFloat(max(currentImage.width, currentImage.height)) / backingScale
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 1 }

    private func imageSize(_ image: CGImage) -> CGSize {
        CGSize(width: image.width, height: image.height)
    }

    private func updateGeometry() {
        let viewport = contentView.bounds.size
        guard viewport.width > 0, viewport.height > 0 else { return }
        var pixels = currentImage.map(imageSize) ?? .zero
        if usesDraftPixels, displayedZoom.inspectsPixels, let estimatedLongSide = estimatedLongSide ?? provisionalLongSide,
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
