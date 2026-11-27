import AppKit
import SwiftUI

@main
struct FrameReviewApp: App {
    @State private var workspace = Workspace()
    @NSApplicationDelegateAdaptor(ReviewApplicationDelegate.self) private var applicationDelegate
    @AppStorage(ReviewWindow.contactSheet.toolbarLayoutKey) private var contactSheetToolbarLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.preview.toolbarLayoutKey) private var previewToolbarLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.contactSheet.toolbarSizeKey) private var contactSheetToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.preview.toolbarSizeKey) private var previewToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.contactSheet.toolbarLabelStyleKey) private var contactSheetToolbarLabels = ToolbarLabelStyle.iconOnly
    @AppStorage(ReviewWindow.preview.toolbarLabelStyleKey) private var previewToolbarLabels = ToolbarLabelStyle.iconOnly

    var body: some Scene {
        Group {
            Window("Contact Sheet", id: ReviewWindow.contactSheet.rawValue) {
                ContactSheetScene(workspace: workspace)
                    .frame(minWidth: 680, minHeight: 460)
                    .navigationTitle(workspace.activeTab?.title ?? "Contact Sheet")
                    .environment(\.reviewToolbarSize, contactSheetToolbarSize)
                    .modifier(ReviewScene(workspace: workspace, role: .contactSheet,
                                          toolbarLayout: contactSheetToolbarLayout, applicationDelegate: applicationDelegate))
            }
            .defaultSize(width: 1380, height: 880)
            .windowResizability(.contentMinSize)
            .windowToolbarLabelStyle($contactSheetToolbarLabels)

            Window("Preview", id: ReviewWindow.preview.rawValue) {
                PreviewWindowView(workspace: workspace)
                    .disabled(workspace.hasReviewModal)
                    .frame(minWidth: 620, minHeight: 440)
                    .environment(\.reviewToolbarSize, previewToolbarSize)
                    .modifier(ReviewScene(workspace: workspace, role: .preview,
                                          toolbarLayout: previewToolbarLayout, applicationDelegate: applicationDelegate))
                    .background {
                        PreviewWindowFrameRegistration(workspace: workspace)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            }
            .defaultSize(width: 1160, height: 800)
            .windowResizability(.contentMinSize)
            .windowToolbarLabelStyle($previewToolbarLabels)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        }
        .commands {
            ToolbarCommands()
            ReviewToolbarCommands()
            CommandGroup(after: .windowArrangement) {
                Button("Log") { workspace.openJobLog() }
                    .keyboardShortcut("j")
                    .disabled(workspace.isQuitting)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Folder…", action: workspace.openFolder)
                    .keyboardShortcut("o")
                    .disabled(workspace.hasReviewModal || workspace.transferReconnectIsKey)
                Menu("Open Recent") {
                    let nameCounts = Dictionary(grouping: workspace.recents, by: \.name)
                    ForEach(workspace.recents) { folder in
                        let title = (nameCounts[folder.name]?.count ?? 0) > 1 ? folder.path : folder.name
                        Button(title) { workspace.openRecentFolder(folder) }
                            .help(folder.path)
                    }
                }
                .disabled(workspace.recents.isEmpty || workspace.hasReviewModal
                          || workspace.transferReconnectIsKey || workspace.isQuitting)
                Button("Ingest…", action: workspace.beginIngest)
                    .keyboardShortcut("g")
                    .disabled(workspace.hasReviewModal || workspace.transferReconnectIsKey || workspace.exports.isWorking)
            }
            ReviewCommands(workspace: workspace)
        }

        Window(TransferPurpose.ingest.rawValue, id: TransferWindow.ingest.rawValue) {
            TransferWindowScene(workspace: workspace, role: .ingest)
                .frame(minWidth: 540, minHeight: 400)
        }
        .defaultSize(width: 680, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window(TransferPurpose.copyPhotos.rawValue, id: TransferWindow.copyPhotos.rawValue) {
            TransferWindowScene(workspace: workspace, role: .copyPhotos)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Export", id: "export") {
            ExportWindowView(workspace: workspace)
        }
        .defaultSize(width: 590, height: 355)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Log", id: JobLogView.windowID) {
            JobLogView(workspace: workspace)
                .frame(minWidth: 660, minHeight: 350)
        }
        .defaultSize(width: 900, height: 540)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Settings {
            SettingsView(workspace: workspace)
                .padding(20)
        }
    }
}

@MainActor
private final class ReviewApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: Workspace?
    private var isWaitingToQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isWaitingToQuit { return .terminateLater }
        guard let workspace else { return .terminateNow }
        isWaitingToQuit = true
        let preparation = workspace.prepareToQuit(
            confirmExport: { includesTransfer in
                Self.confirmInterruptingExport(includesTransfer: includesTransfer,
                                                isPhotoCopy: workspace.currentJob?.isPhotoCopy == true)
            },
            confirmStop: { Self.confirmStoppingTransfer(isPhotoCopy: workspace.currentJob?.isPhotoCopy == true) }
        )
        Task { @MainActor in
            let finished = await preparation.value
            isWaitingToQuit = false
            sender.reply(toApplicationShouldTerminate: finished)
        }
        return .terminateLater
    }

    private static func confirmInterruptingExport(includesTransfer: Bool, isPhotoCopy: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = includesTransfer ? "An export and a transfer are in progress." : "An export is in progress."
        alert.informativeText = "The export may be incomplete. Start a new export after reopening Frame Review."
        if includesTransfer {
            let transferMessage = if isPhotoCopy {
                " Verified copies stay where they are. Repeat Copy Photos to finish."
            } else {
                " Verified files stay where they are. Resume the transfer from the Log."
            }
            alert.informativeText += transferMessage
        }
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmStoppingTransfer(isPhotoCopy: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "A transfer is in progress."
        alert.informativeText = isPhotoCopy
            ? "Verified copies stay where they are. Repeat Copy Photos with the same selection and destination to finish."
            : "Stop safely and keep the verified files. Resume unfinished work from the Log."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private struct ContactSheetScene: View {
    @Bindable var workspace: Workspace

    var body: some View {
        WorkspaceView(workspace: workspace)
            .sheet(item: renameDraft) { draft in
                TransferSheet(workspace: workspace, draft: draft)
            }
            .sheet(isPresented: $workspace.showTemplateEditor) {
                TemplateEditor(workspace: workspace)
            }
    }

    private var renameDraft: Binding<TransferDraft?> {
        Binding(get: {
            guard let draft = workspace.dialog, draft.purpose == .rename else { return nil }
            return draft
        }, set: { draft in
            if draft == nil, let current = workspace.dialog, current.purpose == .rename {
                workspace.cancelTransferDraft(current)
            }
        })
    }
}

private struct TransferWindowScene: View {
    let workspace: Workspace
    let role: TransferWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        if let draft = workspace.dialog, draft.purpose.window == role {
            TransferSheet(workspace: workspace, draft: draft)
                .windowDismissBehavior(draft.committing || workspace.hasTransferPicker(for: draft) ? .disabled : .automatic)
                .background {
                    TransferWindowRegistration(workspace: workspace, draft: draft)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .onDisappear { workspace.cancelTransferDraft(draft, closeNativeWindow: false) }
                .id(draft.id)
        } else {
            Color.clear
                .task {
                    guard workspace.dialog?.purpose.window != role else { return }
                    dismissWindow(id: role.rawValue)
                }
        }
    }
}

private struct TransferWindowRegistration: NSViewRepresentable {
    let workspace: Workspace
    let draft: TransferDraft

    func makeNSView(context: Context) -> RegistrationView {
        let view = RegistrationView()
        view.workspace = workspace
        view.draft = draft
        return view
    }

    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        weak var workspace: Workspace?
        weak var draft: TransferDraft?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, let draft { workspace?.registerTransferWindow(window, for: draft) }
        }
    }
}

private struct ReviewScene: ViewModifier {
    let workspace: Workspace
    let role: ReviewWindow
    let toolbarLayout: ReviewToolbarLayout
    let applicationDelegate: ReviewApplicationDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.reviewToolbarWindow, role)
            .background {
                ReviewWindowRegistration(workspace: workspace, role: role, toolbarLayout: toolbarLayout)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onAppear {
                applicationDelegate.workspace = workspace
                workspace.presentReviewWindow = { [openWindow] in openWindow(id: $0.rawValue) }
                workspace.presentTransferWindow = { [openWindow] in openWindow(id: $0.rawValue) }
                workspace.presentExportWindow = { [openWindow] in openWindow(id: "export") }
                workspace.dismissExportWindow = { [dismissWindow] in dismissWindow(id: "export") }
                workspace.presentJobLogWindow = { [openWindow] in openWindow(id: JobLogView.windowID) }
                workspace.dismissPreviewWindow = { [dismissWindow] in dismissWindow(id: ReviewWindow.preview.rawValue) }
                workspace.claimPendingNotice(in: role)
                workspace.startReviewMonitoring()
            }
            .onDisappear {
                if workspace.metadataEmbeddingRequest?.window == role { workspace.metadataEmbeddingRequest = nil }
                workspace.reviewWindowDidClose(role)
            }
            .alert("Frame Review", isPresented: Binding(
                get: { workspace.noticeWindow == role && workspace.notice != nil },
                set: { if !$0, workspace.noticeWindow == role { workspace.notice = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(workspace.notice ?? "")
            }
            .alert(workspace.metadataEmbeddingRequest?.format.confirmationTitle ?? "Embed Saved Metadata?", isPresented: Binding(
                get: { workspace.metadataEmbeddingRequest?.window == role },
                set: { if !$0, workspace.metadataEmbeddingRequest?.window == role { workspace.metadataEmbeddingRequest = nil } }
            ), presenting: workspace.metadataEmbeddingRequest) { request in
                Button("Embed Metadata") { workspace.embedMetadata(request) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(request.scopeText)
            }
    }
}

private struct ReviewWindowRegistration: NSViewRepresentable {
    let workspace: Workspace
    let role: ReviewWindow
    let toolbarLayout: ReviewToolbarLayout

    func makeNSView(context: Context) -> RegistrationView {
        let view = RegistrationView()
        view.workspace = workspace
        view.role = role
        view.toolbarLayout = toolbarLayout
        return view
    }

    func updateNSView(_ view: RegistrationView, context: Context) {
        view.toolbarLayout = toolbarLayout
        if let window = view.window { toolbarLayout.apply(to: window, role: role) }
    }

    final class RegistrationView: NSView {
        weak var workspace: Workspace?
        var role: ReviewWindow = .contactSheet
        var toolbarLayout = ReviewToolbarLayout.standard

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            toolbarLayout.apply(to: window, role: role)
            switch role {
            case .contactSheet: workspace?.contactSheetWindow = window
            case .preview: workspace?.previewWindow = window
            }
        }
    }
}

private struct ReviewCommands: Commands {
    let workspace: Workspace
    @FocusedValue(\.reviewToolbarWindow) private var focusedReviewWindow
    @FocusedValue(\.reviewSidePanes) private var reviewSidePanes
    @FocusedValue(\.reviewLayoutCommands) private var reviewLayoutCommands
    @FocusedValue(\.previewFilmstrip) private var previewFilmstrip
    @FocusedValue(\.previewFilmstripPosition) private var previewFilmstripPosition
    @FocusedValue(\.previewEyeZoom) private var previewEyeZoom

    private var reviewWindow: ReviewWindow { focusedReviewWindow ?? workspace.keyReviewWindow }

    private var surfaceMode: ReviewMode {
        if reviewWindow == .contactSheet { return .grid }
        return workspace.activeTab?.mode == .compare ? .compare : .preview
    }

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            ForEach(ReviewSidePane.allCases, id: \.self) { pane in
                let binding = reviewSidePanes?[pane]
                Button(pane.actionTitle(visible: binding?.wrappedValue == true)) {
                    binding?.wrappedValue.toggle()
                }
                .keyboardShortcut(pane.shortcut)
                .disabled(binding == nil || !canUseReviewCommands)
            }
            if let position = previewFilmstripPosition {
                Menu("Filmstrip Position") {
                    Picker("Filmstrip Position", selection: position) {
                        Text("Bottom").tag(FilmstripPosition.bottom)
                        Text("Left").tag(FilmstripPosition.left)
                    }
                    .labelsHidden()
                }
                .disabled(!canUseReviewCommands)
            }
            if let layout = reviewLayoutCommands {
                Divider()
                if let togglePanels = layout.togglePanels {
                    Button(layout.panelsAreHidden ? "Show Panels" : "Hide Panels", action: togglePanels)
                        .keyboardShortcut("p", modifiers: [.control, .command])
                        .disabled(!canUseReviewCommands)
                }
                Button("Reset Layout", action: layout.resetLayout)
                    .disabled(!canUseReviewCommands)
            }
        }
        CommandMenu("Review") {
            Button("Show Contact Sheet") {
                if !workspace.transferReconnectIsKey { workspace.showGrid() }
            }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(workspace.hasReviewModal || workspace.transferReconnectIsKey || workspace.isQuitting)
            reviewActions.disabled(!canUseReviewCommands)
        }
    }

    private var canUseReviewCommands: Bool {
        guard focusedReviewWindow != nil, !workspace.isQuitting, let window = NSApp?.keyWindow else { return false }
        return workspace.permitsReviewCommands(in: window)
    }

    private var canUseFilterMenu: Bool {
        guard canUseReviewCommands, let window = NSApp?.keyWindow else { return false }
        if let event = NSApp.currentEvent, event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if ReviewFilterCommand(key: event.charactersIgnoringModifiers?.lowercased(), modifiers: modifiers) != nil,
               event.isARepeat || window.firstResponder is NSTextView || window.firstResponder is NSTextField {
                return false
            }
        }
        return workspace.activeTab?.canReviewPhotos == true
    }

    private var filterMenu: some View {
        Menu("Filter Photos") {
            Menu("Show") {
                ForEach(ReviewScope.allCases) { scope in
                    filterItem(.scope(scope))
                }
            }
            Menu("Stars") {
                filterItem(.allRatings)
                Divider()
                ForEach(0...5, id: \.self) { rating in
                    filterItem(.rating(rating))
                }
            }
            Menu("Color Label") {
                filterItem(.allColors)
                Divider()
                ForEach(LocalLabel.allCases) { label in
                    filterItem(.label(label))
                }
            }
            Divider()
            Button("Clear Filters") {
                if canUseFilterMenu, let tab = workspace.activeTab { workspace.clearReviewFilters(in: tab) }
            }
            .disabled(workspace.activeTab?.filterSummary == nil)
        }
    }

    @ViewBuilder
    private func filterItem(_ command: ReviewFilterCommand) -> some View {
        let item = Toggle(command.title, isOn: Binding(
            get: { isFilterIncluded(command) },
            set: { _ in
                if canUseFilterMenu { workspace.applyReviewFilter(command) }
            }
        ))
        if let key = command.functionKey {
            let modifiers: EventModifiers = switch command {
            case .scope, .allRatings, .allColors: []
            case .rating: [.command, .shift]
            case .label: [.command, .control]
            }
            item.keyboardShortcut(KeyEquivalent(key), modifiers: modifiers)
        } else {
            item
        }
    }

    private func isFilterIncluded(_ command: ReviewFilterCommand) -> Bool {
        guard let tab = workspace.activeTab else { return false }
        return switch command {
        case .scope(let scope): tab.scope == scope
        case .rating(let rating): tab.enabledRatings.contains(rating)
        case .label(let label): tab.enabledColors.contains(label)
        case .allRatings: !tab.hasRatingFilter
        case .allColors: !tab.hasColorFilter
        }
    }

    private var embedMetadataMenu: some View {
        let formats = MetadataEmbeddingFormat.allCases.filter { workspace.canEmbedMetadata(in: $0) }
        return Menu("Embed Saved Metadata") {
            ForEach(formats, id: \.self) { format in
                Button("\(format.rawValue)s…") { workspace.requestMetadataEmbedding(in: format) }
            }
        }
        .disabled(formats.isEmpty)
    }

    private var reviewActions: some View {
        Group {
            Button("Find Photos…", action: workspace.findFilename)
                .keyboardShortcut("f")
                .disabled(workspace.activeTab?.canReviewPhotos != true)
            Button("Recheck Folder", action: workspace.refresh)
                .keyboardShortcut("r")
                .disabled(workspace.activeTab == nil)
            Button(workspace.activeFolderIsFavorite ? "Remove Folder from Favorites" : "Add Folder to Favorites",
                   action: workspace.toggleFavorite)
                .disabled(workspace.activeTab == nil)
            Button("Open 1-Up Preview") {
                if reviewWindow == .contactSheet { workspace.openPreviewFromContactSheet() }
                else { workspace.openPreview() }
            }
            .keyboardShortcut("2", modifiers: [.command, .option])
            .disabled(workspace.focusedCapture == nil)
            Button("Compare Frames", action: workspace.openComparison)
                .keyboardShortcut("3", modifiers: [.command, .option])
                .help("Toggle Compare in Preview with V or H")
                .disabled(!workspace.canOpenComparison)
            if reviewWindow == .preview {
                Button("Close Preview", action: workspace.closePreview)
                    .help("Close Preview and reveal the last photo in the Contact Sheet (Esc)")
            }
            filterMenu
                .disabled(!canUseFilterMenu)
            Button("Pin Reference", action: workspace.pinReference)
                .disabled(surfaceMode != .compare || !workspace.canPinComparisonReference)
            Button("Zoom to Eye") { previewEyeZoom?.perform() }
                .keyboardShortcut(PreviewEyeZoomCommand.shortcut)
                .disabled(reviewWindow != .preview || previewEyeZoom?.isEnabled != true)
            if reviewWindow == .preview, let filmstrip = previewFilmstrip {
                Button(filmstrip.wrappedValue ? "Hide Filmstrip" : "Show Filmstrip") { filmstrip.wrappedValue.toggle() }
            }
            Divider()
            Button(workspace.focusedCapture.flatMap { workspace.saved.marks[$0.id]?.picked } == true ? "Untag Frame" : "Tag Frame") {
                workspace.togglePick(surfaceMode: surfaceMode)
            }
            .disabled(workspace.focusedCapture == nil)
            Button("Tag Selected in View") { workspace.setPickedForSelection(true, surfaceMode: surfaceMode) }
                .disabled(!workspace.canSetPickedForSelection(true))
            Button("Untag Selected in View") { workspace.setPickedForSelection(false, surfaceMode: surfaceMode) }
                .disabled(!workspace.canSetPickedForSelection(false))
            embedMetadataMenu
            Button("Rename Selection…", action: workspace.beginRename)
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!workspace.canRename)
            Button("Copy Photos…", action: workspace.beginCopyPhotos)
                .disabled(!workspace.canBeginCopyPhotos)
            Button("Export Photos…", action: workspace.beginExport)
                .disabled(!workspace.canBeginExport)
            Button("Open in Editor", action: workspace.openInEditor)
                .keyboardShortcut("e")
                .disabled(!workspace.canOpenInEditor)
            Button("Choose External Editor…", action: workspace.chooseExternalEditor)
                .disabled(workspace.hasReviewModal || workspace.isQuitting)
        }
    }
}
