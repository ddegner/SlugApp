import FrameReviewCore
import SwiftUI

struct PreviewWindowView: View {
    let workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reviewPreviewShowsFolders") private var showsFolders = false
    @AppStorage("reviewPreviewShowsDetails") private var showsDetails = true
    @AppStorage("reviewLayout.preview.filmstripPosition") private var filmstripPosition = FilmstripPosition.bottom
    private var paneSizes = ReviewPaneSizes(window: .preview)
    @State private var commandContext = ReviewWindowCommandContext()
    @State private var previewSession = PreviewSession()
    @State private var showsFilmstrip = true
    @State private var normalPanelsHidden = false
    @State private var surveyPanelsHidden = true
    @State private var surveyShowsFolders = false
    @State private var surveyShowsDetails = true
    @State private var surveyShowsFilmstrip = true
    private var isSurvey: Bool { workspace.activeTab?.mode == .survey }
    private var panelsAreHidden: Bool {
        get { isSurvey ? surveyPanelsHidden : normalPanelsHidden }
        nonmutating set {
            if isSurvey { surveyPanelsHidden = newValue } else { normalPanelsHidden = newValue }
        }
    }
    @State private var foldersHaveFocus = false

    init(workspace: Workspace) {
        self.workspace = workspace
        _showsFolders = AppStorage(wrappedValue: false, "reviewPreviewShowsFolders", store: workspace.defaults)
        _showsDetails = AppStorage(wrappedValue: true, "reviewPreviewShowsDetails", store: workspace.defaults)
        _filmstripPosition = AppStorage(wrappedValue: FilmstripPosition.bottom,
                                       "reviewLayout.preview.filmstripPosition", store: workspace.defaults)
        paneSizes = ReviewPaneSizes(window: .preview, defaults: workspace.defaults)
    }

    private var splitPresentation: ReviewSplitPresentation { previewSession.panes }

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.previewMode ?? .preview
        let content = tab.flatMap {
            $0.canReviewPhotos
                ? PreviewContent(
                    workspace: workspace, tab: $0,
                    mode: mode, session: previewSession,
                    colorScheme: colorScheme) : nil
        }
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let folders = panelBinding(isSurvey ? $surveyShowsFolders : $showsFolders, pane: .folders)
        let details = panelBinding(isSurvey ? $surveyShowsDetails : $showsDetails, pane: .details)
        let filmstrip = panelBinding(isSurvey ? $surveyShowsFilmstrip : $showsFilmstrip, pane: filmstripPosition == .bottom ? .filmstripBottom : .filmstripLeft)
        previewSurface(content, tab: tab, folders: folders, details: details, filmstrip: filmstrip)
            .toolbar(id: ReviewWindow.preview.toolbarIdentifier) {
                reviewToolbarItem("preview.filename", in: colorScheme) {
                    PreviewFilename(workspace: workspace, tab: tab)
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
                    reviewToolbarFilterItems(in: .preview, workspace: workspace, colorScheme: colorScheme)
                    reviewToolbarItem("preview.sort", in: colorScheme) {
                        ReviewToolbarSortMenu(workspace: workspace, window: .preview)
                    }
                    ToolbarSpacer(.fixed, placement: .automatic)
                    reviewToolbarItem("preview.one-up", in: colorScheme) {
                        PreviewOneUpToolbarButton(workspace: workspace)
                    }
                    reviewToolbarItem("preview.compare", in: colorScheme) {
                        ReviewComparisonMenu(workspace: workspace, window: .preview)
                    }
                    reviewToolbarItem("preview.pin-reference", in: colorScheme) {
                        PreviewPinReferenceToolbarButton(workspace: workspace)
                    }
                    ToolbarSpacer(.fixed, placement: .automatic)
                    reviewToolbarItem("preview.tag", in: colorScheme) {
                        PreviewTagToolbarButton(workspace: workspace)
                    }
                    fileActions
                    reviewToolbarItem("preview.details", in: colorScheme) {
                        ReviewSidePaneToggle(workspace: workspace, pane: .details, isOn: details)
                            .disabled(commandsBlocked)
                    }
                    .visibilityPriority(.high)
                }
                .defaultCustomization(.hidden)
                reviewToolbarActionItem(.findCommands, in: .preview, workspace: workspace, colorScheme: colorScheme)
                    .visibilityPriority(.high)
            }
            .modifier(ReviewToolbarTheme(hideBackground: isSurvey))
            .toolbarVisibility(isSurvey ? .hidden : .automatic, for: .windowToolbar)
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        reviewToolbarActionItem(.openFolder, in: .preview, workspace: workspace, colorScheme: colorScheme)
        reviewToolbarActionItem(.ingest, in: .preview, workspace: workspace, colorScheme: colorScheme)
        reviewToolbarActionItem(.rename, in: .preview, workspace: workspace, colorScheme: colorScheme)
        reviewToolbarActionItem(.copyPhotos, in: .preview, workspace: workspace, colorScheme: colorScheme)
        reviewToolbarActionItem(.exportPhotos, in: .preview, workspace: workspace, colorScheme: colorScheme)
        reviewToolbarActionItem(.findFilename, in: .preview, workspace: workspace, colorScheme: colorScheme)
    }

    private func previewSurface(
        _ content: PreviewContent?, tab: ReviewTab?, folders: Binding<Bool>,
        details: Binding<Bool>, filmstrip: Binding<Bool>
    ) -> some View {
        previewLayout(content)
            .environment(\.reviewDefaults, workspace.defaults)
            .environment(\.reviewFocusCoordinator, workspace.focusCoordinator(for: .preview))
            .modifier(PreviewWindowCommands(workspace: workspace, tab: tab, session: previewSession,
                                            context: commandContext, details: details) {
                shortcutActions(content, folders: folders, details: details, filmstrip: filmstrip)
            })
            .onAppear {
                workspace.previewSession = previewSession
                surveyPanelsHidden = true
            }
            .onChange(of: isSurvey) { _, enabled in
                if enabled {
                    surveyPanelsHidden = true
                    surveyShowsFolders = false
                    surveyShowsDetails = true
                    surveyShowsFilmstrip = true
                } else {
                    workspace.surveyPresentation.leaveSurvey()
                }
            }
            .onDisappear {
                workspace.clearWindowCommands(commandContext, for: .preview)
                previewSession.cancelInteractions()
                previewSession.updateFitNavigation(nil)
                foldersHaveFocus = false
            }
            .onChange(of: splitPresentation.visible) { _, visible in
                if !visible.contains(.folders) { foldersHaveFocus = false }
            }
            .onChange(of: tab?.id) { _, _ in
                tab?.survey.isInspecting = false
                previewSession.cancelInteractions()
                previewSession.updateFitNavigation(nil)
                previewSession = PreviewSession(panes: previewSession.panes)
                workspace.previewSession = previewSession
            }
            .task(id: workspace.previewMarkNotice) {
                guard let notice = workspace.previewMarkNotice else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if workspace.previewMarkNotice == notice { workspace.previewMarkNotice = nil }
            }
    }

    private func shortcutActions(
        _ content: PreviewContent?, folders: Binding<Bool>, details: Binding<Bool>, filmstrip: Binding<Bool>
    ) -> [ShortcutCommand: ReviewCommandAction] {
        var actions = content?.shortcutActions ?? [:]
        actions[.toggleFolders] = .toggle(folders)
        actions[.toggleDetails] = .toggle(details)
        actions[.toggleFilmstrip] = .toggle(filmstrip, isEnabled: content != nil)
        actions[.filmstripBottom] = .init(isEnabled: true, isChecked: filmstripPosition == .bottom) { filmstripPosition = .bottom }
        actions[.filmstripLeft] = .init(isEnabled: true, isChecked: filmstripPosition == .left) { filmstripPosition = .left }
        actions[.togglePanels] = .init(isEnabled: true, isChecked: panelsAreHidden, perform: togglePanels)
        actions[.resetLayout] = .init(isEnabled: true, perform: resetLayout)
        actions[.editCustomSorts] = .init(isEnabled: content != nil) {
            workspace.customSortEditorWindow = .preview
        }
        return actions
    }

    private func previewLayout(_ content: PreviewContent?) -> some View {
        let strip = filmstripPosition == .bottom ? ReviewResizablePane.filmstripBottom : .filmstripLeft
        return VStack(spacing: 0) {
            PreviewPaneHost(
                workspace: workspace, session: previewSession, commands: commandContext,
                configuration: .init(
                    folders: !panelsAreHidden && (isSurvey ? surveyShowsFolders : showsFolders) ? paneSizes[.folders] : nil,
                    details: !panelsAreHidden && (isSurvey ? surveyShowsDetails : showsDetails) ? paneSizes[.details] : nil,
                    filmstrip: !panelsAreHidden && (isSurvey ? surveyShowsFilmstrip : showsFilmstrip) && content?.tab.previewFrames.isEmpty == false
                        ? paneSizes[strip] : nil,
                    position: filmstripPosition, isPreview: true),
                foldersHaveFocus: foldersHaveFocus, enabled: !workspace.hasReviewModal,
                setFoldersFocus: { foldersHaveFocus = $0 }, sizeChanged: { pane, extent in paneSizes[pane] = extent }
            ).equatable()
                .overlay(alignment: .top) { if !isSurvey { ReviewToolbarShadow() } }
            if !isSurvey {
                ReviewFooter(workspace: workspace, window: .preview, height: 34) { item in
                    if let content { content.statusBarItem(item) }
                }
            }
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .background(ReviewTheme.background(ReviewTheme.canvas, in: colorScheme, light: Color.clear))
    }

    private func panelBinding(_ preference: Binding<Bool>, pane: ReviewResizablePane) -> Binding<Bool> {
        Binding(
            get: { !panelsAreHidden && preference.wrappedValue },
            set: { visible in
                let apply: @MainActor () -> Void = {
                    if !visible { workspace.prepareFocusForHiding([pane], in: .preview) }
                    if visible, isSurvey, surveyPanelsHidden {
                        surveyShowsDetails = false
                        surveyShowsFolders = false
                        surveyShowsFilmstrip = false
                    }
                    if visible { panelsAreHidden = false }
                    preference.wrappedValue = visible
                }
                if pane == .details, !visible, !panelsAreHidden, preference.wrappedValue,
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
        let apply: @MainActor () -> Void = {
            if hidden { workspace.prepareFocusForHiding([.folders, .details, .filmstripBottom, .filmstripLeft], in: .preview) }
            panelsAreHidden = hidden
        }
        if hidden, (isSurvey ? surveyShowsDetails : showsDetails), let tab = workspace.activeTab,
            workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply)
        {
            return
        }
        apply()
    }

    private func resetLayout() {
        if isSurvey {
            let apply: @MainActor () -> Void = {
                workspace.prepareFocusForHiding([.folders, .details, .filmstripBottom, .filmstripLeft], in: .preview)
                surveyPanelsHidden = true
            }
            if !surveyPanelsHidden, surveyShowsDetails, let tab = workspace.activeTab,
                workspace.deferSelectionMetadataDeparture(in: tab.id, window: .preview, resume: apply)
            {
                return
            }
            apply()
            return
        }
        workspace.prepareFocusForHiding([.folders, .filmstripLeft], in: .preview)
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

/// Keep per-frame title and command reads out of the window's toolbar and split configuration.
private struct PreviewWindowCommands: ViewModifier {
    let workspace: Workspace
    let tab: ReviewTab?
    let session: PreviewSession
    let context: ReviewWindowCommandContext
    let details: Binding<Bool>
    let actions: () -> [ShortcutCommand: ReviewCommandAction]

    func body(content: Content) -> some View {
        let current = actions()
        let registration = ReviewWindowCommandRegistration(
            tabID: tab?.id, sessionID: ObjectIdentifier(session), presentation: current.mapValues(\.presentation))
        content
            .navigationTitle(tab?.mode == .survey ? ReviewMode.survey.rawValue : tab?.previewFocused?.storageStem ?? "Preview")
            .focusedSceneValue(\.reviewWindowCommands, context)
            .onChange(of: registration, initial: true) { _, _ in
                context.update(actions: current, revealDetails: { details.wrappedValue = true })
                workspace.setWindowCommands(context, for: .preview)
            }
    }
}

private struct PreviewOneUpToolbarButton: View {
    let workspace: Workspace

    var body: some View {
        let mode = workspace.activeTab?.previewMode ?? .preview
        let command = workspace.reviewCommandAction(.singlePhoto, surfaceMode: mode)
        ReviewToolbarButton("1-Up", systemImage: "photo",
                            help: command.disabledReason ?? workspace.shortcutHelp("Show one frame", for: .singlePhoto),
                            action: command.perform)
            .disabled(!command.isEnabled || command.isChecked)
            .accessibilityHint(command.disabledReason ?? "")
    }
}

private struct PreviewPinReferenceToolbarButton: View {
    let workspace: Workspace

    var body: some View {
        let mode = workspace.activeTab?.previewMode ?? .preview
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        ReviewToolbarButton(
            "Pin Reference", systemImage: "pin",
            help: workspace.shortcutHelp("Use the candidate as the reference", for: .pinReference),
            action: workspace.pinReference
        )
        .disabled(commandsBlocked || mode != .compare || !workspace.canPinComparisonReference)
    }
}

private struct PreviewFilename: View {
    let workspace: Workspace
    let tab: ReviewTab?

    var body: some View {
        let capture = tab?.mode == .survey ? nil : tab?.previewFocused
        ReviewToolbarTitle(
            title: tab?.mode == .survey ? ReviewMode.survey.rawValue : capture?.storageStem ?? "Preview",
            label: "Filename", dragTarget: tab.flatMap { tab in
                capture.map { .photo(FrozenMenuTarget(workspace: workspace, tab: tab, capture: $0)) }
            },
            rename: tab.flatMap { tab in
                guard tab.canWrite, workspace.canStartInlinePhotoRename, let capture else { return nil }
                return { name in workspace.renamePhotoInline(capture, stem: name, in: tab) }
            }
        )
        .fixedSize()
    }
}

/// Updating a filename in the window chrome does not resubmit the hosted pane tree.
private struct PreviewPaneHost: View, Equatable {
    let workspace: Workspace
    let session: PreviewSession
    let commands: ReviewWindowCommandContext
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

    var body: some View {
        let tab = workspace.activeTab
        let content = tab.flatMap { tab in
            tab.canReviewPhotos
                ? PreviewContent(
                    workspace: workspace, tab: tab,
                    mode: tab.previewMode, session: session, colorScheme: colorScheme) : nil
        }
        PreviewFocusScope(
            workspace: workspace, session: session, commands: input.commands,
            foldersHaveFocus: input.foldersHaveFocus, position: input.configuration.position
        ) { focus in
            ReviewPanes(
                configuration: input.configuration, presentation: splitPresentation,
                folders: {
                    FolderSidebarView(workspace: workspace, window: .preview, onFocusChange: input.setFoldersFocus)
                        .background(ReviewTheme.sidebarBackground(in: colorScheme))
                },
                canvas: { previewCanvas(content, tab: tab, focus: focus) },
                details: { previewDetails(content) },
                filmstrip: {
                    if let content {
                        PreviewFilmstrip(
                            workspace: workspace, tab: content.tab, mode: content.mode,
                            position: input.configuration.position, focus: focus, session: session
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
            ContentUnavailableView {
                Label {
                    EmptyView()
                } icon: {
                    Image(systemName: "photo.on.rectangle.angled")
                }
                .accessibilityHidden(true)
            }
        }
    }

    private func previewDetails(_ content: PreviewContent?) -> some View {
        ReviewDetailsPane {
            if splitPresentation.visible.contains(.details), workspace.windowRouter.isPresented(.preview) {
                if workspace.batchEditor.window == .preview {
                    TemplateEditor(workspace: workspace, mode: workspace.reviewMode(for: .preview))
                } else if let content {
                    MetadataInspector(workspace: workspace, tab: content.tab, surfaceMode: content.mode)
                        .id(content.tab.id)
                }
            }
        }
    }

}

private struct PreviewCanvasView: View {
    let content: PreviewContent
    let focus: FocusState<PreviewFocus?>.Binding
    let showsMarks: Bool

    var body: some View {
        if content.mode == .survey, !content.tab.survey.isInspecting {
            SurveyCanvas(workspace: content.workspace, tab: content.tab, focus: focus)
        } else {
            content.canvas(showsMarks: showsMarks && content.mode != .survey, focus: focus)
                .overlay(alignment: .bottomLeading) {
                    if content.mode == .survey, let capture = content.tab.previewFocused {
                        SurveyMarkFeedback(workspace: content.workspace, captureID: capture.id)
                            .id(capture.id)
                    }
                }
                .onChange(of: content.session.magnification) { _, value in
                    if value == .fit, content.mode == .survey { content.tab.survey.isInspecting = false }
                }
        }
    }
}

@MainActor
private struct PreviewContent {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    @Bindable var session: PreviewSession
    let colorScheme: ColorScheme

    func canvas(showsMarks: Bool, focus: FocusState<PreviewFocus?>.Binding) -> some View {
        let focused = tab.previewFocused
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
                onFitPercentageChange: { session.fitPercentage = $0 },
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
        .onChange(of: tab.previewFocused?.primary) { _, _ in resetInspectionGestures() }
        .onChange(of: tab.pinned) { _, _ in session.cancelInteractions() }
        .onChange(of: ObjectIdentifier(tab.lease)) { _, _ in resetInspectionGestures() }
        .onChange(of: session.magnification) { _, _ in resetEyeZoom() }
        .onChange(of: mode) { _, _ in resetEyeZoom() }
    }

    var shortcutActions: [ShortcutCommand: ReviewCommandAction] {
        let hasPhoto = tab.previewFocused != nil
        if mode == .survey {
            let zoom = ReviewCommandAction(isEnabled: hasPhoto) { workspace.inspectSurvey() }
            let restore = ReviewCommandAction(isEnabled: tab.survey.isInspecting) { workspace.restoreSurvey() }
            return [.zoomIn: zoom, .actualSize: zoom, .zoomOut: restore, .fit: restore,
                    .toggleFit: tab.survey.isInspecting ? restore : zoom, .zoomToEye: .unavailable]
        }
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

    func statusBarItem(_ item: ReviewStatusBarItem) -> some View {
        Group {
            switch item {
            case .linkZoom:
                if mode == .compare {
                    Toggle("Link Zoom", isOn: Binding(get: { session.linked }, set: setLinked))
                        .toggleStyle(.checkbox)
                        .help(workspace.shortcutHelp("Link zoom and pan across both photos", for: .linkZoom))
                }
            case .previewZoom: zoomControl
            case .framePosition: framePosition
            default: EmptyView()
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var zoomControl: some View {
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
        .disabled(tab.previewFocused == nil)
    }

    private var framePosition: some View {
        let index = tab.previewFocus.flatMap { tab.previewPosition[$0] }
        let frameNumber = index.map { $0 + 1 } ?? 0
        return ReviewFooterCount(
            number: frameNumber, total: tab.previewFrames.count, label: "Frame Position",
            explanation: frameNumber > 0
                ? "Frame \(frameNumber) of \(tab.previewFrames.count) in view"
                : "No current frame, \(tab.previewFrames.count) in view"
        )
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
        tab.previewFocused != nil && session.eyeZoomRequest == nil && !workspace.hasReviewModal && !workspace.isQuitting
    }

    private func zoomToEye() {
        guard canZoomToEye, workspace.keyReviewWindow == .preview, workspace.activeTab === tab,
            let capture = tab.previewFocused
        else { return }
        session.cancelInteractions()
        session.eyeZoomStatus = nil
        session.eyeZoomRequest = EyeZoomRequest(
            capture: capture, leaseID: ObjectIdentifier(tab.lease), navigation: tab.navigationGeneration,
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
            tab.previewFocused?.id == request.capture.id, tab.previewFocused?.primary == request.capture.primary,
            ObjectIdentifier(tab.lease) == request.leaseID, tab.navigationGeneration == request.navigation,
            !workspace.hasReviewModal, !workspace.isQuitting,
            session.magnification == request.magnification, session.candidate.anchor == request.anchor
        else { return }

        switch result {
        case .eye(let point):
            session.focusEye(at: point)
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
        let pending = workspace.marksStore.entry(for: capture.id).isPending
        let canEditMarks = writable && (!pending || workspace.metadataSaves.pendingMarks[capture.id] != nil
                                        || workspace.submittedInspectorMetadata[capture.id] != nil)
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
            && !tab.marksSelection(in: mode) && tab.markingTargets(in: mode).first?.id == capture.id
    }

    private func tagAndColor(canLabel: Bool) -> some View {
        let mark = workspace.marksStore.entry(for: capture.id).displayMark ?? LocalMark()
        let label = workspace.marksStore.entry(for: capture.id).displayedLabel ?? (mark.label == .none ? "" : mark.label.title)
        return HStack(spacing: 8) {
            ReviewMarkTagButton(picked: mark.picked) {
                guard canMark, workspace.permitsPreviewMark(in: mode, for: capture) else { return }
                workspace.toggleReviewTag(surfaceMode: mode)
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
        let rating = workspace.requestedRating(for: capture.id) ?? workspace.marksStore.entry(for: capture.id).rating ?? 0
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
    let tabID: UUID
    let leaseID: ObjectIdentifier
    let captureID: PhotoCapture.ID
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
        guard let capture = tab.byID[captureID],
              tab.position[captureID] != nil || (tab.mode == .survey && tab.survey.position[captureID] != nil)
        else { return nil }
        return self == PreviewMarkTarget(tab: tab, capture: capture) ? capture : nil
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

    private struct LookaheadKey: Equatable {
        let tabID: UUID
        let leaseID: ObjectIdentifier
        let layout: Int
        let captureID: PhotoCapture.ID
        let revision: String
        let mode: ReviewMode
        let reference: String?
        let prefersPairedJPEG: Bool
        let pixels: Int
    }

    private struct LoadDemand: Equatable {
        let capture: PhotoCapture?
        let request: ReviewImageRequest?
        let quick: ReviewImageRequest?
        let active: Bool
        let fitPixels: Int
        let prefersPairedJPEG: Bool
        let wantsOriginal: Bool
        let allowsBrowsingFit: Bool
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
    private var loader: PreviewLoader { session.loader(isReference: !acceptsKeys) }
    private var rendered: PreviewLoadedFrame? { loader.rendered }
    private var quickPreview: PreviewLoadedFrame? { loader.quickPreview }
    private var failure: (request: ReviewImageRequest, message: String)? { loader.failure }
    @State private var inspection: (work: ScopedWork<ReviewImageRequest>, request: ReviewImageRequest)?
    @State private var thumbnailLookahead = PreviewLookahead(.thumbnail)
    @State private var fitLookahead = PreviewLookahead(.fit)

    private var eyePreparation: EyeFocusInput? {
        guard acceptsKeys, navigation?.mode != .survey, magnification == .fit, !isInteracting,
              !session.isSteppingFit, !isSplitResizing, workspace.previewPresentation.isActive,
              !workspace.runningTransfer, !workspace.hasReviewModal, !workspace.isQuitting,
              let capture, let rendered, rendered.request.representation == .fit,
              rendered.leaseID == ObjectIdentifier(lease), rendered.belongs(to: capture) else { return nil }
        return EyeFocusInput(capture: capture, lease: lease, rendered: rendered)
    }

    var body: some View {
        let preparation = eyePreparation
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
        .task(id: preparation?.key, priority: .utility) {
            guard acceptsKeys, !Task.isCancelled else { return }
            session.eyeFocus.cancel()
            guard let preparation else { return }
            // Single-photo Fit already waits for navigation to settle. Compare does not.
            if navigation?.mode == .compare {
                do { try await Task.sleep(for: PreviewSession.fitSettleDelay) } catch { return }
            }
            guard !Task.isCancelled, currentNavigation != nil, session.eyeZoomRequest == nil else { return }
            session.eyeFocus.prepare(preparation, using: workspace.media)
        }
        .onDisappear {
            if acceptsKeys { session.eyeFocus.cancel() }
        }
        .task(id: eyeZoom) {
            guard let work = eyeZoom, capture?.id == work.capture.id, capture?.primary == work.capture.primary,
                ObjectIdentifier(lease) == work.leaseID
            else { return }
            do {
                let input = EyeFocusInput(capture: work.capture, lease: lease, rendered: rendered)
                let eye = try await session.eyeFocus.locate(input, using: workspace.media)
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
            let allowsBrowsingFit = navigation?.mode == .preview && magnification == .fit && !isInteracting
            let isSteppingFit = allowsBrowsingFit && session.isSteppingFit
            let browsingFit = allowsBrowsingFit ? fitRequest.map(PreviewRequestPlan.browsingFit(for:)) : nil
            let inspectionWork = ScopedWork(
                request: (magnification == .fit && !isInteracting) || !workspace.previewPresentation.isActive
                    ? nil : detailWork.request, lease: detailWork.lease)
            let knownDetail =
                (inspection?.work == detailWork ? inspection?.request : nil)
                ?? detailWork.request.flatMap { workspace.media.peekCachedInspectionRequest(for: $0) }
                ?? detailWork.request?.cachedInspectionRequest()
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
            let currentFit = isSteppingFit ? browsingFit : fitRequest
            let planned = prepared ?? bounded ?? currentFit
            let retained = capture.flatMap { capture in
                rendered.flatMap { $0.belongs(to: capture) && $0.leaseID == ObjectIdentifier(lease) ? $0 : nil }
            }
            // A sharper current rendition can satisfy a smaller request without another decode.
            let request = planned.flatMap { planned -> ReviewImageRequest in
                if !wantsOriginal, let retained, PreviewRequestPlan.canReuse(retained.request, for: planned),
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
                ? (alternate ?? browsingFit).flatMap { workspace.media.peekCachedImage(for: $0) }
                : nil
            let quickRequest = capture.map {
                navigationThumbnail($0, pairedJPEG: pairedJPEG)
            }
            let nearbyKey =
                workspace.previewPresentation.isActive
                ? quickRequest.flatMap { lookaheadKey(for: $0, pairedJPEG: pairedJPEG) } : nil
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
            let fitKey = workspace.previewPresentation.isActive && !workspace.runningTransfer && !isSplitResizing
                ? browsingFit.flatMap { lookaheadKey(for: $0, pairedJPEG: pairedJPEG) } : nil
            let prefetchWork = ScopedWork(
                request: navigation != nil && !allowsBrowsingFit && fullRendition && !inspecting && !workspace.runningTransfer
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
                        // A missing thumbnail must not start a second RAW render.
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
                    workspace: workspace, capture: capture, rendition: display,
                    originalLongSide: measuredLongSide, provisionalLongSide: estimatedLongSide,
                    magnification: magnification, session: session, isReference: !acceptsKeys,
                    title: title, viewerValue: viewerValue, viewerHelp: viewerHelp,
                    markTarget: markTarget, focus: focus,
                    demandChanged: { pixels, settled in
                        demandedPixels = min(8192, max(256, ((pixels + 255) / 256) * 256))
                        isInteracting = !settled
                    }
                )
                if let viewerHelp, display != nil {
                    Text(viewerHelp)
                        .font(.caption).lineLimit(2)
                        .foregroundStyle(.white).padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(12).allowsHitTesting(false)
                        .accessibilityIdentifier("Preview Quality")
                }
                if display == nil {
                    if request == nil, let navigation, navigation.mode != .survey, navigation.tab.visible.isEmpty {
                        ReviewEmptyState(workspace: workspace, tab: navigation.tab, window: .preview)
                            .foregroundStyle(.white.opacity(0.55))
                    } else if request != nil, let error {
                        Text(error).font(.callout).foregroundStyle(.white.opacity(0.7))
                            .padding(24)
                    }
                }
            }
            .onChange(of: fitPercentage, initial: true) { _, percentage in onFitPercentageChange?(percentage) }
            .onChange(of: nearbyKey, initial: true) { _, key in
                let work = key == nil ? nil : quickRequest.flatMap {
                    neighborWork(current: $0, pairedJPEG: pairedJPEG, distance: PreviewLookahead.thumbnailDistance)
                }
                thumbnailLookahead.update(work, using: workspace.media, lease: lease)
            }
            .onDisappear {
                thumbnailLookahead.cancel()
                fitLookahead.cancel()
                loader.suspend()
            }
            .onChange(of: capture) { _, _ in
                inspection = nil
            }
            .onChange(of: ObjectIdentifier(lease)) { _, _ in
                inspection = nil
                session.cancelInteractions()
            }
            .onChange(of: LoadDemand(
                capture: capture, request: request, quick: quickWork.request,
                active: workspace.previewPresentation.isActive, fitPixels: fitBucket,
                prefersPairedJPEG: pairedJPEG, wantsOriginal: wantsOriginal,
                allowsBrowsingFit: allowsBrowsingFit), initial: true) { _, work in
                guard work.active, let capture = work.capture, let request = work.request,
                      let tab = workspace.activeTab, tab.lease === lease else {
                    if acceptsKeys { session.updateFitNavigation(nil) }
                    loader.suspend()
                    return
                }
                if acceptsKeys, tab.previewFocused == capture {
                    session.updateFitNavigation(work.allowsBrowsingFit ? PreviewMarkTarget(tab: tab, capture: capture) : nil)
                }
                loader.configure(capture: capture, in: tab,
                                 demand: PreviewRenditionDemand(fitPixels: work.fitPixels,
                                     prefersPairedJPEG: work.prefersPairedJPEG, wantsOriginal: work.wantsOriginal),
                                 request: request, quick: work.quick, using: workspace.media,
                                 priority: acceptsKeys ? .preview : .visible, isReference: !acceptsKeys)
            }
            .onChange(of: fitKey, initial: true) { _, key in
                let work = key == nil ? nil : browsingFit.flatMap {
                    neighborWork(current: $0, pairedJPEG: pairedJPEG, distance: PreviewLookahead.fitDistance)
                }
                fitLookahead.update(work, using: workspace.media, lease: lease)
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
            .task(id: prefetchWork, priority: .utility) {
                guard let work = prefetchWork.request, currentNavigation != nil, !Task.isCancelled,
                    !magnification.inspectsPixels, !workspace.runningTransfer
                else { return }
                defer { withExtendedLifetime(lease) {} }
                await prefetch(work.neighbors)
            }
            .onChange(of: ScopedWork(request: fallback, lease: ObjectIdentifier(lease)), initial: true) { _, work in
                guard let fallback = work.request, isCurrentCapture else { return }
                loader.loadFallback(detail: fallback.detail, preview: fallback.preview, using: workspace.media,
                                    priority: acceptsKeys ? .preview : .visible)
            }
        }
    }

    private var isCurrentCapture: Bool {
        guard let tab = workspace.activeTab, tab.lease === lease else { return false }
        return (acceptsKeys ? tab.previewFocused : tab.pinned) == capture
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
            navigation.tab.lease === lease, navigation.tab.previewFocused == capture,
            navigation.mode == navigation.tab.previewMode
        else { return nil }
        return navigation
    }

    private func navigationThumbnail(_ capture: PhotoCapture, pairedJPEG: Bool) -> ReviewImageRequest {
        reviewRequest(
            capture, representation: .thumbnail, pixels: PreviewRequestPlan.quickPixels, pairedJPEG: pairedJPEG)
    }

    private func lookaheadKey(for current: ReviewImageRequest, pairedJPEG: Bool) -> LookaheadKey? {
        guard let (tab, mode) = currentNavigation, let capture, tab.previewPosition[capture.id] != nil else {
            return nil
        }
        return LookaheadKey(
            tabID: tab.id, leaseID: ObjectIdentifier(lease),
            layout: mode == .survey ? tab.survey.layoutGeneration : tab.layoutGeneration,
            captureID: capture.id, revision: current.revision, mode: mode,
            reference: mode == .compare ? tab.reference : nil,
            prefersPairedJPEG: pairedJPEG, pixels: current.maximumPixelSize)
    }

    private func neighborWork(current: ReviewImageRequest, pairedJPEG: Bool, distance: Int) -> PreviewLookaheadWork? {
        guard let (tab, mode) = currentNavigation, let capture, let position = tab.previewPosition[capture.id] else {
            return nil
        }
        func nearby(by direction: Int) -> [ReviewImageRequest] {
            var requests: [ReviewImageRequest] = []
            var origin = capture.id
            for _ in 0..<distance {
                guard let target = tab.navigationTarget(by: direction, surfaceMode: mode, from: origin) else { break }
                requests.append(reviewRequest(target, representation: current.representation,
                                              pixels: current.maximumPixelSize, pairedJPEG: pairedJPEG))
                origin = target.id
            }
            return requests
        }
        return PreviewLookaheadWork(
            scope: .init(tabID: tab.id, leaseID: ObjectIdentifier(lease),
                         layout: mode == .survey ? tab.survey.layoutGeneration : tab.layoutGeneration,
                         mode: mode, prefersPairedJPEG: pairedJPEG, pixels: current.maximumPixelSize),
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
