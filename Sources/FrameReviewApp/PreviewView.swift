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
    @State private var commandContext = PreviewCommandContext()
    @State private var previewSession = PreviewSession()
    @State private var showsFilmstrip = true
    @State private var panelsAreHidden = false
    @State private var foldersHaveFocus = false
    @State private var editsCustomSorts = false

    private var splitPresentation: ReviewSplitPresentation { previewSession.panes }

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.mode == .compare ? .compare : .preview
        let content = tab.flatMap {
            $0.canReviewPhotos
                ? PreviewContent(
                    workspace: workspace, tab: $0,
                    mode: mode, session: previewSession,
                    colorScheme: colorScheme) : nil
        }
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let focusCommandsBlocked = commandsBlocked || tab?.focused == nil
        let folders = panelBinding($showsFolders)
        let details = panelBinding($showsDetails, isMetadataEditor: true)
        let filmstrip = panelBinding($showsFilmstrip)
        previewSurface(content, tab: tab, folders: folders, details: details, filmstrip: filmstrip)
            .navigationTitle(tab?.focused?.storageStem ?? "Preview")
            .toolbar(id: "frame-review.preview") {
                reviewToolbarItem("preview.filename", in: colorScheme) {
                    ReviewToolbarTitle(
                        title: tab?.focused?.storageStem ?? "Preview", label: "Filename",
                        representedURL: tab?.focused?.primary.url,
                        rename: tab.flatMap { tab in
                            guard tab.canWrite, let capture = tab.focused else { return nil }
                            return { name in workspace.renamePhotoInline(capture, stem: name, in: tab) }
                        }
                    )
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
                        ReviewToolbarButton(
                            "Contact Sheet", systemImage: "square.grid.2x2",
                            help: workspace.shortcutHelp("Show the Contact Sheet", for: .showContactSheet),
                            action: workspace.showGrid
                        )
                        .disabled(commandsBlocked)
                    }
                    reviewToolbarItem("preview.filmstrip", in: colorScheme) {
                        Toggle(isOn: filmstrip) {
                            ReviewToolbarLabel("Filmstrip", systemImage: "film")
                                .modifier(ReviewToolbarCapsule(inset: 7, selected: filmstrip.wrappedValue))
                        }
                        .toggleStyle(.button)
                        .modifier(ReviewToolbarButtonAppearance())
                        .help(
                            workspace.shortcutHelp(
                                filmstrip.wrappedValue ? "Hide Filmstrip" : "Show Filmstrip", for: .toggleFilmstrip)
                        )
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
                        ReviewToolbarButton(
                            "1-Up", systemImage: "photo",
                            help: workspace.shortcutHelp("Show one frame", for: .singlePhoto)
                        ) {
                            workspace.setPreviewLayout(.single)
                        }
                        .disabled(commandsBlocked || mode != .compare || tab?.canReviewPhotos != true)
                    }
                    reviewToolbarItem("preview.compare", in: colorScheme) {
                        ReviewComparisonMenu(workspace: workspace, window: .preview)
                    }
                    reviewToolbarItem("preview.pin-reference", in: colorScheme) {
                        ReviewToolbarButton(
                            "Pin Reference", systemImage: "pin",
                            help: workspace.shortcutHelp("Use the candidate as the reference", for: .pinReference),
                            action: workspace.pinReference
                        )
                        .disabled(commandsBlocked || mode != .compare || !workspace.canPinComparisonReference)
                    }
                    ToolbarSpacer(.fixed, placement: .automatic)
                    reviewToolbarItem("preview.tag", in: colorScheme) {
                        let capture = tab?.focused
                        let tagged = capture.flatMap { workspace.saved.marks[$0.id]?.picked } == true
                        ReviewToolbarButton(
                            tagged ? "Untag" : "Tag", systemImage: tagged ? "tag.fill" : "tag",
                            help: workspace.shortcutHelp(tagged ? "Untag Frame" : "Tag Frame", for: .toggleTag)
                        ) {
                            guard workspace.permitsPreviewMark(in: mode, for: capture) else { return }
                            workspace.toggleReviewTag(surfaceMode: mode)
                        }
                        .disabled(focusCommandsBlocked)
                    }
                    reviewToolbarItem("preview.external-editor", in: colorScheme) {
                        ReviewToolbarButton(
                            "Open in Editor", systemImage: "arrow.up.right.square",
                            help: workspace.shortcutHelp("Open in Editor", for: .openInEditor),
                            action: workspace.openInEditor
                        )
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
            ReviewToolbarButton(
                "Open Folder", systemImage: "folder",
                help: workspace.shortcutHelp("Open Folder", for: .openFolder),
                action: workspace.openFolder
            )
            .disabled(commandsBlocked)
        }
        reviewToolbarItem("preview.ingest", in: colorScheme) {
            ReviewToolbarButton(
                "Ingest", systemImage: "sdcard",
                help: workspace.shortcutHelp("Ingest", for: .ingest),
                action: workspace.beginIngest
            )
            .disabled(
                commandsBlocked || workspace.runningTransfer || workspace.exports.isWorking
                    || workspace.captureOneCatalogStatus != nil)
        }
        reviewToolbarItem("preview.rename", in: colorScheme) {
            ReviewToolbarButton(
                "Rename", systemImage: "pencil.and.outline",
                help: workspace.renameSelectionProblem ?? workspace.shortcutHelp("Rename Selection", for: .rename),
                action: workspace.beginRename
            )
            .disabled(commandsBlocked || !workspace.canRename)
        }
        reviewToolbarItem("preview.copy-photos", in: colorScheme) {
            ReviewToolbarButton(
                "Copy Photos", systemImage: "document.on.document",
                help: workspace.shortcutHelp("Copy the selected photos in view", for: .copyPhotos),
                action: workspace.beginCopyPhotos
            )
            .disabled(commandsBlocked || !workspace.canBeginCopyPhotos)
        }
        reviewToolbarItem("preview.export-photos", in: colorScheme) {
            ReviewToolbarButton(
                "Export Photos", systemImage: "square.and.arrow.up",
                help: workspace.shortcutHelp("Export the selected photos in view", for: .exportPhotos),
                action: workspace.beginExport
            )
            .disabled(!workspace.canBeginExport)
        }
        reviewToolbarItem("preview.find-filename", in: colorScheme) {
            ReviewToolbarButton(
                "Find", systemImage: "magnifyingglass",
                help: workspace.shortcutHelp("Find by Filename", for: .findByFilename),
                action: workspace.findFilename
            )
            .disabled(commandsBlocked || workspace.activeTab?.canReviewPhotos != true)
        }
    }

    private func previewSurface(
        _ content: PreviewContent?, tab: ReviewTab?, folders: Binding<Bool>,
        details: Binding<Bool>, filmstrip: Binding<Bool>
    ) -> some View {
        let actions = shortcutActions(content, folders: folders, details: details, filmstrip: filmstrip)
        let registration = PreviewCommandRegistration(
            tabID: tab?.id, sessionID: ObjectIdentifier(previewSession),
            presentation: actions.mapValues(\.presentation))
        return previewLayout(content, tab: tab)
            .focusedSceneValue(\.previewCommands, commandContext)
            .onChange(of: registration, initial: true) { _, _ in
                commandContext.update(actions: actions, revealDetails: { details.wrappedValue = true })
                workspace.previewCommands = commandContext
            }
            .onAppear { workspace.previewSession = previewSession }
            .onDisappear {
                previewSession.cancelInteractions()
                foldersHaveFocus = false
            }
            .onChange(of: splitPresentation.visible) { _, visible in
                if !visible.contains(.folders) { foldersHaveFocus = false }
            }
            .onChange(of: tab?.id) { _, _ in
                previewSession = PreviewSession()
                workspace.previewSession = previewSession
            }
            .task(id: workspace.previewMarkNotice) {
                guard let notice = workspace.previewMarkNotice else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if workspace.previewMarkNotice == notice { workspace.previewMarkNotice = nil }
            }
            .focusedSceneValue(\.reviewSidePanes, ReviewSidePaneBindings(folders: folders, details: details))
            .focusedSceneValue(\.previewFilmstrip, filmstrip)
            .focusedSceneValue(\.previewFilmstripPosition, $filmstripPosition)
            .focusedSceneValue(
                \.reviewLayoutCommands,
                ReviewLayoutCommands(
                    panelsAreHidden: panelsAreHidden, togglePanels: togglePanels, resetLayout: resetLayout
                ))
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
            PreviewPaneHost(
                workspace: workspace, session: previewSession, commands: commandContext,
                configuration: .init(
                    folders: !panelsAreHidden && showsFolders ? paneSizes[.folders] : nil,
                    details: !panelsAreHidden && showsDetails ? paneSizes[.details] : nil,
                    filmstrip: !panelsAreHidden && showsFilmstrip && content?.tab.visible.isEmpty == false
                        ? paneSizes[strip] : nil,
                    position: filmstripPosition, isPreview: true),
                foldersHaveFocus: foldersHaveFocus, enabled: !workspace.hasReviewModal,
                setFoldersFocus: { foldersHaveFocus = $0 }, sizeChanged: { pane, extent in paneSizes[pane] = extent }
            ).equatable()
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

    private func panelBinding(_ preference: Binding<Bool>, isMetadataEditor: Bool = false) -> Binding<Bool> {
        Binding(
            get: { !panelsAreHidden && preference.wrappedValue },
            set: { visible in
                let apply: @MainActor () -> Void = {
                    if visible { panelsAreHidden = false }
                    preference.wrappedValue = visible
                }
                if isMetadataEditor, !visible, !panelsAreHidden, preference.wrappedValue,
                    let tab = workspace.activeTab,
                    workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply)
                {
                    return
                }
                apply()
            })
    }

    private func togglePanels() {
        let hidden = !panelsAreHidden
        let apply: @MainActor () -> Void = { panelsAreHidden = hidden }
        if hidden, showsDetails, let tab = workspace.activeTab,
            workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply)
        {
            return
        }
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

/// Updating a filename in the window chrome does not resubmit the hosted pane tree.
private struct PreviewPaneHost: View, Equatable {
    let workspace: Workspace
    let session: PreviewSession
    let commands: PreviewCommandContext
    let configuration: ReviewSplitConfiguration
    let foldersHaveFocus: Bool
    let enabled: Bool
    let setFoldersFocus: (Bool) -> Void
    let sizeChanged: (ReviewResizablePane, CGFloat) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.session === rhs.session && lhs.commands === rhs.commands
            && lhs.configuration == rhs.configuration && lhs.foldersHaveFocus == rhs.foldersHaveFocus
            && lhs.enabled == rhs.enabled
    }

    var body: some View {
        ReviewPhotoDropHost { PreviewPaneContents(input: self) }
    }
}

private struct PreviewPaneContents: View {
    let input: PreviewPaneHost
    @Environment(\.colorScheme) private var colorScheme
    private var workspace: Workspace { input.workspace }
    private var session: PreviewSession { input.session }
    private var splitPresentation: ReviewSplitPresentation { session.panes }
    private var sidebarBackground: AnyShapeStyle {
        ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .regularMaterial)
    }

    var body: some View {
        let tab = workspace.activeTab
        let content = tab.flatMap { tab in
            tab.canReviewPhotos
                ? PreviewContent(
                    workspace: workspace, tab: tab,
                    mode: tab.mode == .compare ? .compare : .preview, session: session, colorScheme: colorScheme) : nil
        }
        PreviewFocusScope(
            workspace: workspace, session: session, commands: input.commands,
            foldersHaveFocus: input.foldersHaveFocus, position: input.configuration.position
        ) { focus in
            PreviewPanes(
                configuration: input.configuration, presentation: splitPresentation,
                folders: {
                    FolderSidebarView(workspace: workspace, window: .preview, onFocusChange: input.setFoldersFocus)
                        .background(sidebarBackground)
                },
                canvas: { previewCanvas(content, tab: tab, focus: focus) },
                details: { previewDetails(content) },
                filmstrip: {
                    if let content {
                        PreviewFilmstrip(
                            workspace: workspace, tab: content.tab, mode: content.mode,
                            position: input.configuration.position, focus: focus
                        ).id(content.tab.id)
                    }
                }, sizeChanged: input.sizeChanged)
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
    }

    @ViewBuilder
    private func previewCanvas(_ content: PreviewContent?, tab: ReviewTab?, focus: FocusState<PreviewFocus?>.Binding)
        -> some View
    {
        if let content {
            PreviewCanvasView(content: content, focus: focus, showsMarks: !splitPresentation.visible.contains(.details))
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
                    MetadataInspector(
                        workspace: workspace, tab: content.tab, surfaceMode: content.mode
                    ).id(content.tab.id)
                } else {
                    ReviewDetailsPlaceholder()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarBackground)
    }

}

private struct PreviewCanvasView: View {
    let content: PreviewContent
    let focus: FocusState<PreviewFocus?>.Binding
    let showsMarks: Bool

    var body: some View { content.canvas(showsMarks: showsMarks, focus: focus) }
}

@MainActor
private struct PreviewContent {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    @Bindable var session: PreviewSession
    let colorScheme: ColorScheme

    func canvas(showsMarks: Bool, focus: FocusState<PreviewFocus?>.Binding) -> some View {
        let focused = tab.focused
        let focusIsReference = mode == .compare && focused != nil && focused?.id == tab.reference
        let spacing: CGFloat = focusIsReference ? 0 : 1
        let layout =
            tab.previewLayout == .vertical
            ? AnyLayout(VStackLayout(spacing: spacing))
            : AnyLayout(HStackLayout(spacing: spacing))
        let marks =
            showsMarks
            ? focused.map {
                PreviewMarkOverlay(workspace: workspace, tab: tab, capture: $0, mode: mode)
            } : nil
        return layout {
            if mode == .compare {
                PreviewPane(
                    workspace: workspace, capture: focusIsReference ? nil : tab.pinned, lease: tab.lease,
                    title: "Reference",
                    magnification: session.linked ? $session.magnification : $session.referenceMagnification,
                    acceptsKeys: false, session: session, focus: focus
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
                acceptsKeys: true, session: session, focus: focus,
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
        .onChange(of: tab.pinned) { _, _ in session.cancelInteractions() }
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
            .linkZoom: .init(isEnabled: mode == .compare, isChecked: session.linked) { setLinked(!session.linked) },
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
        Binding(
            get: { session.magnification.progress },
            set: { progress in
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
        if amount == .fit {
            fit()
        } else {
            session.cancelInteractions()
            session.commit(amount)
        }
    }

    private func stepZoom(by steps: Int) {
        setZoom(session.magnification.stepped(by: steps))
    }

    private func fit() {
        resetInspectionGestures()
        session.fit()
    }

    private func resetInspectionGestures() {
        session.cancelInteractions()
        resetEyeZoom()
    }

    private var canZoomToEye: Bool {
        tab.focused != nil && session.eyeZoomRequest == nil && !workspace.hasReviewModal && !workspace.isQuitting
    }

    private func zoomToEye() {
        guard canZoomToEye, workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
            let capture = tab.focused
        else { return }
        session.cancelInteractions()
        session.eyeZoomStatus = nil
        session.eyeZoomRequest = EyeZoomRequest(
            capture: capture, leaseID: ObjectIdentifier(tab.lease),
            magnification: session.magnification, anchor: session.candidate.anchor)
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
            session.magnification == request.magnification, session.candidate.anchor == request.anchor
        else { return }

        switch result {
        case .eye(let point):
            session.focusEye(at: point)
            session.magnification = .pixels
        case .noEye:
            session.eyeZoomStatus = "No eye found"
        case .unavailable:
            session.eyeZoomStatus = "Eye detection unavailable"
        }
    }

    private func setLinked(_ value: Bool) {
        session.setLinked(value)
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
        !workspace.hasReviewModal && !workspace.isQuitting && workspace.activeTab === tab
            && tab.focused?.id == capture.id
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
            previous.layout == work.layout
        {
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
    private struct DetailIntent: Equatable {
        let command: Int
        let capture: PhotoFile?
        let lease: ObjectIdentifier
    }

    private struct DetailExtent: Equatable {
        let pixels: Int
        let zoom: PreviewMagnification
        let command: Int
        let capture: PhotoFile?
        let lease: ObjectIdentifier
        let resizing: Bool
    }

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
        let leaseID: ObjectIdentifier

        func belongs(to capture: PhotoCapture) -> Bool {
            guard capture.id == captureID else { return false }
            return capture.files.contains { file in
                file.kind.isImage && (file.kind == .raw) == request.isRAW && file.url == request.url
                    && file.revision == request.revision
            }
        }
    }

    let workspace: Workspace
    let capture: PhotoCapture?
    let lease: FolderLease
    let title: String?
    @Binding var magnification: PreviewMagnification
    let acceptsKeys: Bool
    let session: PreviewSession
    let focus: FocusState<PreviewFocus?>.Binding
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
    @State private var detailPixels: Int?
    @State private var lastDetailIntent: DetailIntent?
    @State private var settledDetailZoom: PreviewMagnification?
    @State private var demandedPixels = 0
    @State private var isInteracting = false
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
                ObjectIdentifier(lease) == work.leaseID
            else { return }
            defer { withExtendedLifetime(lease) {} }
            do {
                let image: ReviewImage
                let primary = work.capture.primary
                if let rendered, rendered.belongs(to: work.capture), rendered.request.url == primary.url,
                    rendered.request.representation != .thumbnail
                {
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
            let measuredPixels = PreviewRendition.fitPixels(for: geometry.size, displayScale: backingScale)
            let fitBucket = fitPixels ?? measuredPixels
            let pairedJPEG = workspace.preferences.preferPairedJPEG
            let fitRequest = capture.map {
                reviewRequest($0, representation: .fit, pixels: fitBucket, pairedJPEG: pairedJPEG)
            }
            let detailWork = ScopedWork(
                request: capture.map {
                    reviewRequest($0, representation: .detail, pixels: 8192, pairedJPEG: false)
                }, lease: ObjectIdentifier(lease))
            let inspecting = (magnification.inspectsPixels || isInteracting) && detailWork.request != nil
            let inspectionWork = ScopedWork(
                request: (magnification == .fit && !isInteracting) || !workspace.previewPresentation.isActive
                    ? nil : detailWork.request, lease: detailWork.lease)
            let knownDetail =
                (inspection?.work == detailWork ? inspection?.request : nil)
                ?? detailWork.request.flatMap { workspace.media.peekCachedInspectionRequest(for: $0) }
            let wantsOriginal: Bool =
                switch magnification {
                case .pixels, .beyondPixels: true
                default: false
                }
            let intent = DetailIntent(
                command: session.commandGeneration, capture: capture?.primary, lease: ObjectIdentifier(lease))
            let prepared =
                inspecting && wantsOriginal
                    && ((lastDetailIntent == intent && settledDetailZoom == magnification)
                        || knownDetail.flatMap { workspace.media.peekCachedImage(for: $0) } != nil)
                ? knownDetail : nil
            let bounded =
                inspecting && !wantsOriginal && (detailPixels ?? 0) > fitBucket
                ? capture.map {
                    reviewRequest($0, representation: .detail, pixels: detailPixels ?? fitBucket, pairedJPEG: false)
                } : nil
            let planned = prepared ?? bounded ?? fitRequest
            let retained = capture.flatMap { capture in
                rendered.flatMap { $0.belongs(to: capture) && $0.leaseID == ObjectIdentifier(lease) ? $0 : nil }
            }
            // A sharper current rendition can satisfy a smaller request without another decode.
            let request = planned.flatMap { planned -> ReviewImageRequest in
                if !wantsOriginal, let retained, retained.request.url == planned.url,
                    retained.request.revision == planned.revision,
                    max(retained.image.pixelWidth, retained.image.pixelHeight) >= planned.maximumPixelSize
                {
                    return retained.request
                }
                return planned
            }
            let cached = request.flatMap { workspace.media.peekCachedImage(for: $0) }
            let exact = cached ?? (retained?.request == request ? retained?.image : nil)
            let error = exact == nil && failure?.request == request ? failure?.message : nil
            let alternate = (prepared ?? bounded) == nil ? nil : fitRequest
            // Keep Fit visible until inspection resolves. A failed inspection can use a
            // full Fit rendition as a fallback without calling its pixels the original.
            let fullFallback: ReviewImage? =
                if error != nil, let fitRequest = alternate {
                    retained?.request == fitRequest ? retained?.image : workspace.media.peekCachedImage(for: fitRequest)
                } else {
                    nil
                }
            let fitFallback =
                (exact ?? fullFallback ?? retained?.image) == nil
                ? alternate.flatMap { workspace.media.peekCachedImage(for: $0) }
                : nil
            let quickRequest = capture.map {
                navigationThumbnail($0, pairedJPEG: pairedJPEG)
            }
            let nearby =
                workspace.previewPresentation.isActive
                ? quickRequest.flatMap { thumbnailLookahead(current: $0, pairedJPEG: pairedJPEG) } : nil
            let draft =
                (exact ?? fullFallback ?? retained?.image ?? fitFallback) == nil
                ? quickRequest.flatMap { workspace.media.peekCachedThumbnail(for: $0) }
                    ?? capture.flatMap {
                        quickPreview?.belongs(to: $0) == true && quickPreview?.leaseID == ObjectIdentifier(lease)
                            ? quickPreview?.image : nil
                    }
                : nil
            let display = exact ?? fullFallback ?? retained?.image ?? fitFallback ?? draft
            let quickWork = ScopedWork(
                request: display == nil && workspace.previewPresentation.isActive ? quickRequest : nil,
                lease: detailWork.lease)
            let markTarget = capture.flatMap { capture in
                navigation.map { PreviewMarkTarget(tabID: $0.tab.id, lease: lease, capture: capture) }
            }
            let fullRendition = (!wantsOriginal || prepared != nil) && (exact != nil || fullFallback != nil)
            let prefetchWork = ScopedWork(
                request: navigation != nil && fullRendition && !inspecting && !workspace.runningTransfer
                    && workspace.previewPresentation.isActive
                    ? fitRequest.flatMap { fitPrefetch(current: $0, pairedJPEG: pairedJPEG) } : nil,
                lease: detailWork.lease
            )
            let pixelStatus: PixelInspectionStatus =
                if !wantsOriginal {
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
                let fitImage =
                    if request == fitRequest { exact } else if retained?.request == fitRequest { retained?.image } else
                    { workspace.media.peekCachedImage(for: fitRequest) }
                guard let fitImage else { return nil }
                let longSide = max(fitImage.pixelWidth, fitImage.pixelHeight)
                return longSide < fitRequest.maximumPixelSize ? longSide : nil
            }()
            let estimatedLongSide =
                measuredLongSide ?? display.map { max(fitBucket, $0.pixelWidth, $0.pixelHeight) * 2 }
            let fitPercentage = measuredLongSide.flatMap { longSide -> CGFloat? in
                guard let display, display.pixelWidth > 0, display.pixelHeight > 0 else { return nil }
                let fitted = min(width / CGFloat(display.pixelWidth), height / CGFloat(display.pixelHeight))
                return fitted * CGFloat(max(display.pixelWidth, display.pixelHeight)) * backingScale / CGFloat(longSide)
                    * 100
            }
            let viewerValue = viewerDescription(for: display, isOriginal: wantsOriginal && pixelStatus == .ready)
            let viewerHelp: String? =
                if display != nil {
                    error
                        ?? (pixelStatus == .loading
                            ? "Loading original pixels…"
                            : pixelStatus == .previewOnly
                                ? "Preview pixels only" : exact == nil ? "Loading full preview…" : nil)
                } else {
                    nil
                }
            let fallback: DetailFallback? =
                if let request = prepared, let alternate {
                    if error != nil && fullFallback == nil {
                        DetailFallback(detail: request, preview: alternate)
                    } else if alternate.isRAW, display == nil {
                        // An embedded thumbnail stays on ImageIO, even when the camera provides none.
                        DetailFallback(
                            detail: request,
                            preview: ReviewImageRequest(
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
            ZStack {
                if colorScheme == .dark {
                    Color(nsColor: ReviewTheme.canvas)
                } else {
                    Color(red: 0.055, green: 0.065, blue: 0.08)
                }
                PreviewViewport(
                    workspace: workspace, capture: capture, image: display?.image,
                    originalLongSide: measuredLongSide, provisionalLongSide: estimatedLongSide,
                    magnification: magnification, session: session, isReference: !acceptsKeys,
                    title: title, viewerValue: viewerValue, viewerHelp: viewerHelp,
                    markTarget: markTarget, focus: focus,
                    demandChanged: { pixels, settled in
                        demandedPixels = min(8192, max(256, ((pixels + 255) / 256) * 256))
                        isInteracting = !settled
                    }
                )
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
            .onDisappear {
                lookahead.cancel()
                rendered = nil
                quickPreview = nil
            }
            .onChange(of: capture) { _, _ in
                rendered = nil
                quickPreview = nil
                failure = nil
                inspection = nil
            }
            .onChange(of: ObjectIdentifier(lease)) { _, _ in
                rendered = nil
                quickPreview = nil
                failure = nil
                inspection = nil
                session.cancelInteractions()
            }
            .task(id: quickWork, priority: .userInitiated) {
                guard let capture, let request = quickWork.request else { return }
                defer { withExtendedLifetime(lease) {} }
                guard let image = try? await workspace.media.image(for: request, priority: .preview),
                    !Task.isCancelled, isCurrentCapture
                else { return }
                quickPreview = RenderedFrame(
                    captureID: capture.id, request: request, image: image, leaseID: ObjectIdentifier(lease))
            }
            .task(
                id: DetailExtent(
                    pixels: demandedPixels, zoom: magnification, command: session.commandGeneration,
                    capture: capture?.primary, lease: ObjectIdentifier(lease), resizing: isSplitResizing)
            ) {
                guard !isSplitResizing, workspace.previewPresentation.isActive else { return }
                // Explicit commands and navigation bypass coalescing. Gesture/resize upgrades wait for quiet.
                let intent = DetailIntent(
                    command: session.commandGeneration, capture: capture?.primary, lease: ObjectIdentifier(lease))
                let immediate = lastDetailIntent != intent
                lastDetailIntent = intent
                if detailPixels != nil && !immediate {
                    do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                }
                guard !Task.isCancelled, isCurrentCapture else { return }
                detailPixels = demandedPixels
                settledDetailZoom = magnification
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
                guard !Task.isCancelled, isCurrentCapture else { return }
                inspection = (inspectionWork, detail)
            }
            .task(
                id: ScopedWork(
                    request: workspace.previewPresentation.isActive ? request : nil, lease: ObjectIdentifier(lease))
            ) {
                guard workspace.previewPresentation.isActive, let capture, let request, !Task.isCancelled else {
                    return
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                    if acceptsKeys {
                        ReviewLatencyProfile.record(
                            "preview_task", index: capture.flatMap { workspace.activeTab?.position[$0.id] } ?? -1,
                            key: request.hashValue)
                    }
                #endif
                if failure?.request == request { failure = nil }
                defer { withExtendedLifetime(lease) {} }
                let signpost = workspace.signposter.beginInterval(
                    "PreviewDecodeTask", id: workspace.signposter.makeSignpostID())
                defer { workspace.signposter.endInterval("PreviewDecodeTask", signpost) }
                do {
                    let image: ReviewImage
                    if let exact {
                        image = exact
                    } else {
                        image = try await workspace.media.image(
                            for: request, priority: acceptsKeys ? .preview : .visible)
                    }
                    guard !Task.isCancelled, isCurrentCapture else { return }
                    #if FRAME_REVIEW_PROFILE_PREVIEW
                        if acceptsKeys {
                            ReviewLatencyProfile.record(
                                "preview_task_ready",
                                index: capture.flatMap { workspace.activeTab?.position[$0.id] } ?? -1,
                                key: request.hashValue)
                        }
                    #endif
                    rendered = RenderedFrame(
                        captureID: capture.id, request: request, image: image, leaseID: ObjectIdentifier(lease))
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled, isCurrentCapture { failure = (request, error.localizedDescription) }
                }
            }
            .task(id: prefetchWork, priority: .utility) {
                guard let work = prefetchWork.request, currentNavigation != nil, !Task.isCancelled,
                    !magnification.inspectsPixels, !workspace.runningTransfer
                else { return }
                defer { withExtendedLifetime(lease) {} }
                await prefetch(work.neighbors)
            }
            .task(id: ScopedWork(request: fallback, lease: ObjectIdentifier(lease))) {
                guard let capture, let fallback, !Task.isCancelled else { return }
                defer { withExtendedLifetime(lease) {} }
                guard
                    let image = try? await workspace.media.image(
                        for: fallback.preview, priority: acceptsKeys ? .preview : .visible
                    ), !Task.isCancelled, isCurrentCapture, rendered?.request != fallback.detail,
                    workspace.media.peekCachedImage(for: fallback.detail) == nil
                else { return }
                // A newer render keeps control if it finishes during the fallback decode.
                rendered = RenderedFrame(
                    captureID: capture.id, request: fallback.preview, image: image, leaseID: ObjectIdentifier(lease))
            }
        }
    }

    private var isCurrentCapture: Bool {
        guard let tab = workspace.activeTab, tab.lease === lease else { return false }
        return (acceptsKeys ? tab.focused : tab.pinned) == capture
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
            navigation.mode == (navigation.tab.mode == .compare ? .compare : .preview)
        else { return nil }
        return navigation
    }

    private func navigationThumbnail(_ capture: PhotoCapture, pairedJPEG: Bool) -> ReviewImageRequest {
        reviewRequest(
            capture, representation: .thumbnail, pixels: PreviewLookahead.thumbnailPixels, pairedJPEG: pairedJPEG)
    }

    private func thumbnailLookahead(current: ReviewImageRequest, pairedJPEG: Bool) -> PreviewLookaheadWork? {
        guard let (tab, mode) = currentNavigation, let capture, let position = tab.position[capture.id] else {
            return nil
        }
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
        return PreviewLookaheadWork(
            tabID: tab.id, leaseID: ObjectIdentifier(lease), layout: tab.layoutGeneration,
            position: position, current: current, forward: nearby(by: 1), backward: nearby(by: -1))
    }

    private func fitPrefetch(current: ReviewImageRequest, pairedJPEG: Bool) -> FitPrefetch? {
        guard let (tab, mode) = currentNavigation else { return nil }
        let neighbors = [1, -1].compactMap { delta -> ReviewImageRequest? in
            guard let neighbor = tab.navigationTarget(by: delta, surfaceMode: mode) else { return nil }
            return reviewRequest(
                neighbor, representation: .fit, pixels: current.maximumPixelSize, pairedJPEG: pairedJPEG)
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
