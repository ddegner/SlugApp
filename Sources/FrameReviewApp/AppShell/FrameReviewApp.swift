import AppKit
import FrameReviewCore
import SwiftUI

@main
struct FrameReviewApp: App {
    @State private var workspace: Workspace?
    private let startup: Task<WorkspaceStartup, Never>
    @NSApplicationDelegateAdaptor(ReviewApplicationDelegate.self) private var applicationDelegate
    @AppStorage(ReviewWindow.contactSheet.toolbarLayoutKey) private var contactSheetToolbarLayout = ReviewToolbarLayout.compact
    @AppStorage(ReviewWindow.preview.toolbarLayoutKey) private var previewToolbarLayout = ReviewToolbarLayout.compact
    @AppStorage(ReviewWindow.contactSheet.toolbarSizeKey) private var contactSheetToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.preview.toolbarSizeKey) private var previewToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.contactSheet.toolbarLabelStyleKey) private var contactSheetToolbarLabels = ToolbarLabelStyle.iconOnly
    @AppStorage(ReviewWindow.preview.toolbarLabelStyleKey) private var previewToolbarLabels = ToolbarLabelStyle.iconOnly

    init() {
        let configuration = ReviewLaunchConfiguration.current
        let defaults = configuration.defaults
        ReviewWindow.migrateSavedToolbarLayouts(in: .standard)
        let support = configuration.supportDirectory
        startup = Task.detached(priority: .userInitiated) { WorkspaceStartup(directory: support) }
        _contactSheetToolbarLayout = AppStorage(wrappedValue: .compact, ReviewWindow.contactSheet.toolbarLayoutKey, store: defaults)
        _previewToolbarLayout = AppStorage(wrappedValue: .compact, ReviewWindow.preview.toolbarLayoutKey, store: defaults)
        _contactSheetToolbarSize = AppStorage(wrappedValue: .small, ReviewWindow.contactSheet.toolbarSizeKey, store: defaults)
        _previewToolbarSize = AppStorage(wrappedValue: .small, ReviewWindow.preview.toolbarSizeKey, store: defaults)
        _contactSheetToolbarLabels = AppStorage(wrappedValue: .iconOnly, ReviewWindow.contactSheet.toolbarLabelStyleKey, store: defaults)
        _previewToolbarLabels = AppStorage(wrappedValue: .iconOnly, ReviewWindow.preview.toolbarLabelStyleKey, store: defaults)
    }

    var body: some Scene {
        Group {
            Window("Contact Sheet", id: ReviewWindow.contactSheet.rawValue) {
                if let workspace {
                    WorkspaceView(workspace: workspace)
                        .frame(minWidth: 680, minHeight: 460)
                        .environment(\.reviewToolbarSize, contactSheetToolbarSize)
                        .modifier(ReviewScene(workspace: workspace, role: .contactSheet,
                                              toolbarLayout: contactSheetToolbarLayout, applicationDelegate: applicationDelegate))
                        .modifier(PhotoReviewDialogs(workspace: workspace, role: .contactSheet))
                } else {
                    Color.clear.frame(minWidth: 680, minHeight: 460)
                        .task {
                            let snapshot = await startup.value
                            guard workspace == nil, !Task.isCancelled else { return }
                            let configuration = ReviewLaunchConfiguration.current
                            workspace = Workspace(supportDirectory: configuration.supportDirectory,
                                                  startup: snapshot, defaults: configuration.defaults)
                        }
                }
            }
            .defaultSize(width: 1380, height: 880)
            .windowResizability(.contentMinSize)
            .windowToolbarLabelStyle($contactSheetToolbarLabels)
            .defaultLaunchBehavior(.presented)

            Window("Preview", id: ReviewWindow.preview.rawValue) {
                if let workspace {
                    PreviewWindowView(workspace: workspace)
                        .disabled(workspace.hasReviewModal)
                        .frame(minWidth: 620, minHeight: 440)
                        .environment(\.reviewToolbarSize, previewToolbarSize)
                        .modifier(ReviewScene(workspace: workspace, role: .preview,
                                              toolbarLayout: previewToolbarLayout, applicationDelegate: applicationDelegate))
                        .modifier(PhotoReviewDialogs(workspace: workspace, role: .preview))
                        .background {
                            PreviewWindowFrameRegistration(workspace: workspace)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .ignoresSafeArea(.container, edges: workspace.activeTab?.mode == .survey ? .all : [])
                        .background {
                            if workspace.activeTab?.mode == .survey { Color(nsColor: ReviewTheme.canvas).ignoresSafeArea() }
                        }
                }
            }
            .defaultSize(width: 1160, height: 800)
            .windowResizability(.contentMinSize)
            .windowToolbarLabelStyle($previewToolbarLabels)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        }
        .commands {
            if let workspace {
                ToolbarCommands()
                ReviewToolbarCommands(
                    workspace: workspace,
                    contactSheetLayout: $contactSheetToolbarLayout, previewLayout: $previewToolbarLayout,
                    contactSheetSize: $contactSheetToolbarSize, previewSize: $previewToolbarSize
                )
                ReviewCommands(workspace: workspace, menuFocus: workspace.windowRouter)
            }
        }

        Window(TransferPurpose.ingest.rawValue, id: TransferWindow.ingest.rawValue) {
            if let workspace {
                TransferWindowScene(workspace: workspace, role: .ingest)
                    .frame(minWidth: 700, minHeight: 600)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultSize(width: 920, height: 600)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window(TransferPurpose.copyPhotos.rawValue, id: TransferWindow.copyPhotos.rawValue) {
            if let workspace {
                TransferWindowScene(workspace: workspace, role: .copyPhotos)
                    .windowResizeAnchor(.top)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Export", id: "export") {
            if let workspace {
                ExportWindowView(workspace: workspace)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultSize(width: 420, height: 332)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Print Layout", id: PrintLayoutModel.windowID) {
            if let workspace {
                PrintLayoutView(workspace: workspace)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultSize(width: 1_000, height: 700)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Log", id: JobLogView.windowID) {
            if let workspace {
                JobLogView(workspace: workspace)
                    .frame(minWidth: 660, minHeight: 350)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultSize(width: 900, height: 540)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Keyboard Shortcuts", id: "shortcut-help") {
            if let workspace {
                ShortcutHelpView(library: workspace.shortcutLibrary)
                    .frame(minWidth: 560, minHeight: 420)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window(AppMetadata.helpTitle, id: "frame-review-help") {
            if let workspace {
                FrameReviewHelpView()
                    .frame(minWidth: 480, minHeight: 340)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            if let workspace {
                SettingsView(workspace: workspace)
                    .padding(20)
                    .commandOptionHost(workspace.commandGuide)
                    .modifier(ReviewUtilityWindowTheme(defaults: workspace.defaults))
            }
        }
    }
}

struct ReviewWindowSurface: ViewModifier {
    let color: NSColor
    @Environment(\.colorScheme) private var colorScheme

    init(color: NSColor = ReviewTheme.canvas) { self.color = color }

    func body(content: Content) -> some View {
        content.background(ReviewTheme.background(color, in: colorScheme, light: Color.clear))
    }
}

struct ReviewUtilityWindowTheme: ViewModifier {
    var defaults: UserDefaults = .standard
    func body(content: Content) -> some View {
        content
            .defaultAppStorage(defaults)
            .modifier(ReviewWindowSurface())
            .overlay(alignment: .top) { ReviewToolbarShadow() }
            .modifier(ReviewToolbarTheme(hideTitle: false))
            .background {
                ReviewUtilityWindowRegistration()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct ReviewUtilityWindowRegistration: NSViewRepresentable {
    func makeNSView(context: Context) -> RegistrationView { RegistrationView() }
    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyTheme()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyTheme()
        }

        private func applyTheme() {
            guard let window else { return }
            let dark = ReviewTheme.isDark(effectiveAppearance)
            let background = dark ? ReviewTheme.toolbar : NSColor.windowBackgroundColor
            if window.backgroundColor != background { window.backgroundColor = background }
            updateReviewTitlebarSeparator(for: window, dark: dark)
        }
    }
}

@MainActor
private func updateReviewTitlebarSeparator(for window: NSWindow, dark: Bool) {
    let style: NSTitlebarSeparatorStyle = dark ? .none : .automatic
    if window.titlebarSeparatorStyle != style { window.titlebarSeparatorStyle = style }
}

@MainActor
private final class ReviewApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    // AppKit reaches the delegate only when the current responder has no Copy action.
    private var photoCopy: ReviewCommandAction? {
        guard let workspace, let window = NSApp.keyWindow,
              let role = workspace.windowRouter.role(of: window), workspace.permitsReviewInteraction(in: window),
              let target = workspace.focusCoordinator(for: role).actualTarget(in: window),
              [.grid, .filmstrip, .canvas].contains(target) else { return nil }
        return workspace.reviewCommandAction(.copyToClipboard, surfaceMode: workspace.reviewMode(for: role))
    }

    @objc func copy(_ sender: Any?) {
        guard let action = photoCopy, action.isEnabled else { return }
        action.perform()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(copy(_:)) || photoCopy?.isEnabled == true
    }

    weak var workspace: Workspace?
    private var pendingDocuments: [FinderDocuments] = []
    private var openingDocuments = false
    var hasFinderRequest: Bool { openingDocuments || !pendingDocuments.isEmpty }
    private var shouldShowStartupCommandPalette = true
    private var isWaitingToQuit = false

    func application(_ application: NSApplication, open urls: [URL]) {
        let documents = FinderDocuments(urls)
        guard !documents.groups.isEmpty else { return }
        pendingDocuments.append(documents)
        openPendingFolders()
    }

    func openPendingFolders() {
        guard let workspace, workspace.presentReviewWindow != nil, !openingDocuments,
              !workspace.hasReviewModal, !workspace.isQuitting, !pendingDocuments.isEmpty else { return }
        shouldShowStartupCommandPalette = false
        if workspace.commandPalette == .startup { workspace.commandPalette = nil }
        let documents = pendingDocuments.removeFirst()
        if documents.groups.allSatisfy({ $0.photos.isEmpty }) {
            workspace.openDroppedFolders(documents.groups.compactMap(\.lease))
            openPendingFolders()
            return
        }
        openingDocuments = true
        Task {
            await workspace.openFinderDocuments(documents)
            openingDocuments = false
            openPendingFolders()
        }
    }

    func showStartupCommandPaletteIfNeeded() {
        guard shouldShowStartupCommandPalette, let workspace else { return }
        shouldShowStartupCommandPalette = false
        guard workspace.commandPalette == nil, !workspace.isQuitting, let window = workspace.contactSheetWindow,
              workspace.permitsReviewCommands(in: window) else { return }
        workspace.commandPalette = .startup
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isWaitingToQuit { return .terminateLater }
        guard let workspace else { return .terminateNow }
        if workspace.deferSelectionMetadataDeparture(resume: { [weak sender] in sender?.terminate(nil) }) {
            return .terminateCancel
        }
        isWaitingToQuit = true
        let preparation = workspace.prepareToQuit(
            confirmExport: { includesTransfer in
                Self.confirmInterruptingExport(includesTransfer: includesTransfer,
                                                isRename: workspace.currentJob?.kind == .rename)
            },
            confirmFinishMove: Self.confirmFinishingMove,
            confirmCaptureOne: Self.confirmLeavingCaptureOne,
            confirmDiscardTemplate: {
                let alert = NSAlert()
                alert.messageText = "Discard unsaved template changes and quit?"
                alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
                alert.addButton(withTitle: "Discard and Quit").hasDestructiveAction = true
                return alert.runModal() == .alertSecondButtonReturn
            },
            confirmDiscardEditorialEdits: Self.confirmDiscardingEditorialEdits,
            confirmUnsavedReviewState: Self.confirmQuittingWithUnsavedReviewState,
            confirmStop: { Self.confirmStoppingTransfer(isRename: workspace.currentJob?.kind == .rename) }
        )
        Task { @MainActor in
            let finished = await preparation.value
            isWaitingToQuit = false
            sender.reply(toApplicationShouldTerminate: finished)
        }
        return .terminateLater
    }

    private static func confirmDiscardingEditorialEdits() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Discard unsaved metadata edits?"
        alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmInterruptingExport(includesTransfer: Bool, isRename: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = includesTransfer ? "An export and a transfer are in progress." : "An export is in progress."
        alert.informativeText = "The exporter may still deliver photos. After reopening the app, check the result in Log or inspect the destination before resending."
        if includesTransfer {
            let transferMessage = isRename
                ? " An interrupted rename can be finished from Log."
                : " Verified copies stay where they are. Start a new transfer from the original files."
            alert.informativeText += transferMessage
        }
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmFinishingMove() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Finish Move and Open before quitting?"
        alert.informativeText = "Slug: will finish moving the photos and open them in the selected application before quitting."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Finish and Quit")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmStoppingTransfer(isRename: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "A transfer is in progress."
        alert.informativeText = isRename
            ? "Finish the interrupted rename from Log after reopening the app."
            : "Verified copies stay where they are. Start a new transfer from the original files after reopening the app."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmLeavingCaptureOne() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Waiting for Capture One"
        alert.informativeText = "Capture One may continue importing after you quit. Check the catalog from Log when you reopen the app."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmQuittingWithUnsavedReviewState(_ reason: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit with unsaved local review changes?"
        alert.informativeText = reason + "\n\nAny unsaved changes to this review state will be lost when you quit."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private struct PhotoReviewDialogs: ViewModifier {
    let workspace: Workspace
    let role: ReviewWindow

    func body(content: Content) -> some View {
        content
            .sheet(item: renameDraft) { draft in
                TransferSheet(workspace: workspace, draft: draft)
                    .commandOptionHost(workspace.commandGuide)
                    .fixedSize()
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                        // The attached sheet otherwise keeps the compact size when the form or plan appears.
                        guard workspace.dialog === draft else { return }
                        let owner = role == .preview ? workspace.previewWindow : workspace.contactSheetWindow
                        owner?.attachedSheet?.setContentSize(size)
                    }
                    .modifier(ReviewWindowSurface())
                    .presentationSizing(.fitted)
            }
            .alert(workspace.photoTrashRequest?.title ?? "Move Photos to Trash?", isPresented: Binding(
                get: { workspace.photoTrashRequest?.window == role },
                set: { if !$0, workspace.photoTrashRequest?.window == role { workspace.photoTrashRequest = nil } }
            ), presenting: workspace.photoTrashRequest) { request in
                Button("Move to Trash", role: .destructive) { workspace.confirmPhotoTrash(request) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                if let details = request.details { Text(verbatim: details) }
            }
            .modifier(FolderActionDialogs(workspace: workspace, window: role))
    }

    private var renameDraft: Binding<TransferDraft?> {
        Binding(get: {
            guard let draft = workspace.renameDraft, draft.renameWindow == role,
                  draft.inlineRenameStem == nil else { return nil }
            return draft
        }, set: { draft in
            if draft == nil, let current = workspace.renameDraft, current.renameWindow == role {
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
        if let draft = workspace.dialog, draft.purpose.window == role, let presentationID = draft.windowPresentationID {
            TransferSheet(workspace: workspace, draft: draft)
                .windowDismissBehavior(draft.committing || workspace.hasTransferPicker(for: draft) ? .disabled : .automatic)
                .background {
                    TransferWindowRegistration(workspace: workspace, draft: draft)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .onDisappear {
                    guard draft.windowPresentationID == presentationID else { return }
                    workspace.cancelTransferDraft(draft, closeNativeWindow: false)
                }
                .id(presentationID)
        } else {
            Color.clear
                .task {
                    if let draft = workspace.dialog, draft.purpose.window == role, draft.windowPresentationID != nil { return }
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
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        discardConfirmation(content)
            .defaultAppStorage(workspace.defaults)
            .focusedSceneValue(\.reviewToolbarWindow, role)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !workspace.workspaceRecoveryNotices.isEmpty || workspace.tagSaveIssue != nil {
                    VStack(spacing: 0) {
                        ForEach(workspace.workspaceRecoveryNotices) { notice in
                            recoveryNotice(notice)
                        }
                        if let issue = workspace.tagSaveIssue {
                            HStack {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                Text(issue).lineLimit(2).help(issue)
                                Spacer()
                            }
                            .controlSize(.small)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                    .background(.bar)
                }
            }
            .background {
                ReviewWindowRegistration(workspace: workspace, role: role, toolbarLayout: toolbarLayout)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onAppear(perform: registerScene)
            .onChange(of: workspace.hasReviewModal) { _, blocked in
                if !blocked { applicationDelegate.openPendingFolders() }
            }
            .onDisappear(perform: unregisterScene)
            .modifier(ReviewCommandPalettePresentation(workspace: workspace, role: role))
            .sheet(isPresented: Binding(
                get: { workspace.customSortEditorWindow == role },
                set: { if !$0, workspace.customSortEditorWindow == role { workspace.customSortEditorWindow = nil } }
            )) {
                CustomReviewSortEditor(workspace: workspace)
                    .modifier(ReviewWindowSurface())
            }
            .sheet(item: Binding(
                get: { workspace.pairedJPEGImport?.window == role ? workspace.pairedJPEGImport : nil },
                set: { if $0 == nil, workspace.pairedJPEGImport?.window == role { workspace.pairedJPEGImport = nil } }
            )) { request in
                PairedJPEGImportView(workspace: workspace, request: request)
                    .modifier(ReviewWindowSurface())
            }
            .sheet(isPresented: Binding(
                get: { workspace.captureOneCatalogRequest?.window == role },
                set: { if !$0, workspace.captureOneCatalogRequest?.window == role { workspace.catalogDelivery.dismissRequest() } }
            )) {
                if let request = workspace.captureOneCatalogRequest, request.window == role {
                    CaptureOneCatalogSheet(workspace: workspace, request: request)
                        .modifier(ReviewWindowSurface())
                }
            }
            .alert("Save changes to the selected photos?", isPresented: Binding(
                get: {
                    let departure = workspace.selectionMetadataState.departure
                    return departure?.window == role && departure?.session.isSaving == false
                },
                set: { _ in }
            ), presenting: workspace.selectionMetadataState.departure) { departure in
                Button("Save") { workspace.resolveSelectionMetadataDeparture(departure, decision: .save) }
                    .disabled(!workspace.canSaveSelectionMetadataDeparture(departure))
                Button("Discard", role: .destructive) {
                    workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
                }
                Button("Keep Editing", role: .cancel) {
                    workspace.resolveSelectionMetadataDeparture(departure, decision: .cancel)
                }
            } message: { departure in
                if !workspace.isCurrentSelectionMetadataSession(departure.session) {
                    Text("The original selection is no longer available.")
                } else if departure.session.hasInvalidKeywords {
                    Text("Check the keyword quotes before saving.")
                }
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

    private func discardConfirmation(_ content: Content) -> some View {
        content
            .alert("Discard unsaved metadata edits?", isPresented: Binding(
                get: { workspace.editorialDiscardRequest?.window == role },
                set: { _ in }
            ), presenting: workspace.editorialDiscardRequest) { request in
                Button("Keep Editing", role: .cancel) {
                    workspace.resolveEditorialDiscard(request, discard: false)
                }
                .keyboardShortcut(.defaultAction)
                Button("Discard", role: .destructive) {
                    workspace.resolveEditorialDiscard(request, discard: true)
                }
            }
    }

    private func registerScene() {
        applicationDelegate.workspace = workspace
        workspace.presentReviewWindow = { [openWindow] in openWindow(id: $0.rawValue) }
        workspace.presentTransferWindow = { [openWindow] in openWindow(id: $0.rawValue) }
        workspace.presentExportWindow = { [openWindow] in openWindow(id: "export") }
        workspace.presentPrintLayout = { [openWindow] in openWindow(id: PrintLayoutModel.windowID) }
        workspace.presentJobLogWindow = { [openWindow] in openWindow(id: JobLogView.windowID) }
        workspace.presentShortcutHelp = { [openWindow] in openWindow(id: "shortcut-help") }
        workspace.presentSettings = { [openSettings] in openSettings() }
        workspace.dismissPreviewWindow = { [dismissWindow] in dismissWindow(id: ReviewWindow.preview.rawValue) }
        workspace.startReviewMonitoring()
        applicationDelegate.openPendingFolders()
        if role == .contactSheet {
            Task { @MainActor in
                await Task.yield()
                if !applicationDelegate.hasFinderRequest { workspace.restoreFolderBrowserIfNeeded() }
                applicationDelegate.showStartupCommandPaletteIfNeeded()
                EyeFocusDetector.warmUp()
            }
        }
    }

    private func unregisterScene() {
        if workspace.metadataEmbeddingRequest?.window == role { workspace.metadataEmbeddingRequest = nil }
        if workspace.captureOneCatalogRequest?.window == role { workspace.catalogDelivery.dismissRequest() }
        if workspace.pairedJPEGImport?.window == role { workspace.pairedJPEGImport = nil }
        if workspace.customSortEditorWindow == role { workspace.customSortEditorWindow = nil }
        if let request = workspace.editorialDiscardRequest, request.window == role {
            workspace.resolveEditorialDiscard(request, discard: false)
        }
        workspace.reviewWindowDidClose(role)
    }

    private func recoveryNotice(_ notice: WorkspaceStateNotice) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(notice.title).fontWeight(.semibold)
                    Text(notice.message).font(.caption).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([notice.fileURL])
                }
                if !notice.blocksSaving {
                    Button("Dismiss", systemImage: "xmark") {
                        workspace.dismissWorkspaceRecoveryNotice(notice.id)
                    }
                    .labelStyle(.iconOnly)
                    .help("Dismiss recovery notice")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
        }
    }
}

private struct CaptureOneCatalogSheet: View {
    private enum Destination: Hashable {
        case create, existing(URL)
    }

    let workspace: Workspace
    @Bindable var request: CaptureOneCatalogRequest
    @Environment(\.dismiss) private var dismiss
    @State private var destination: Destination

    init(workspace: Workspace, request: CaptureOneCatalogRequest) {
        self.workspace = workspace
        self.request = request
        _destination = State(initialValue: request.defaultExistingCatalog.map(Destination.existing) ?? .create)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                Text("Open selects in").fixedSize()
                Picker("Capture One catalog", selection: $destination) {
                    ForEach(request.existingCatalogs, id: \.self) { catalog in
                        Text(catalog.deletingPathExtension().lastPathComponent).tag(Destination.existing(catalog))
                    }
                    if !request.existingCatalogs.isEmpty { Divider() }
                    Text("a new").tag(Destination.create)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                Text("Capture One catalog.").fixedSize()
            }
            if destination == .create {
                LabeledContent("Catalog Name") {
                    TextField("Catalog Name", text: $request.name)
                        .labelsHidden()
                }
            }
            if request.unmatchedCount > 0 {
                Text(request.unmatchedMessage.trimmingCharacters(in: .whitespaces))
                    .font(.callout)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button(destination == .create ? "Create Catalog" : "Add to Catalog", action: submit)
                    .disabled(destination == .create && request.catalogName == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func submit() {
        switch destination {
        case .create:
            workspace.createCaptureOneCatalog(request)
        case .existing(let catalog):
            workspace.addToCaptureOneCatalog(request, catalog: catalog)
        }
    }
}

struct ReviewWindowRegistration: NSViewRepresentable {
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
        view.applyWindowLayout()
        if let window = view.window, window.isVisible { view.register(window) }
    }

    static func dismantleNSView(_ view: RegistrationView, coordinator: ()) {
        view.removeWindowDelegates()
    }

    final class RegistrationView: NSView {
        weak var workspace: Workspace?
        var role: ReviewWindow = .contactSheet
        var toolbarLayout = ReviewToolbarLayout.compact
        private var closeGate: CloseGate?
        private let toolbarPalette = ReviewToolbarPalette()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeWindowDelegates()
            guard let window else { return }
            applyWindowLayout()
            register(window)
            // SwiftUI can attach the toolbar after the window's content view.
            if role == .contactSheet, window.toolbar?.delegate == nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    toolbarPalette.attach(to: self.window?.toolbar)
                }
            }
        }

        fileprivate func register(_ window: NSWindow) {
            if closeGate == nil || window.delegate !== closeGate {
                closeGate = CloseGate(window: window, workspace: workspace, role: role)
                window.delegate = closeGate
            }
            if role == .contactSheet { toolbarPalette.attach(to: window.toolbar) }
            if let toolbar = window.toolbar, workspace?.toolbarVisibility[role] != toolbar.isVisible {
                workspace?.toolbarVisibility[role] = toolbar.isVisible
            }
            workspace?.windowRouter.register(window, as: role) { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.register(window)
                if self.role == .preview {
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let window else { return }
                        self?.workspace?.placeSurveyWindow(window)
                    }
                }
            }
        }

        fileprivate func removeWindowDelegates() {
            toolbarPalette.attach(to: nil)
            if let closeGate, let window = closeGate.window, window.delegate === closeGate {
                window.delegate = closeGate.original
            }
            closeGate = nil
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateTitlebarSeparator()
        }

        func applyWindowLayout() {
            guard let window else { return }
            toolbarLayout.apply(to: window)
            updateTitlebarSeparator()
        }

        private func updateTitlebarSeparator() {
            guard let window else { return }
            updateReviewTitlebarSeparator(for: window, dark: ReviewTheme.isDark(effectiveAppearance))
        }
    }

    @MainActor
    private final class CloseGate: NSObject, NSWindowDelegate {
        weak var window: NSWindow?
        weak var workspace: Workspace?
        weak var original: (any NSWindowDelegate)?
        let role: ReviewWindow

        init(window: NSWindow, workspace: Workspace?, role: ReviewWindow) {
            self.window = window
            self.workspace = workspace
            original = window.delegate
            self.role = role
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if let workspace, !workspace.isQuitting,
               workspace.deferSelectionMetadataDeparture(window: role, resume: { [weak sender] in
                   sender?.performClose(nil)
               }) { return false }
            return original?.windowShouldClose?(sender) ?? true
        }

        nonisolated override func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            guard Thread.isMainThread else { return false }
            return MainActor.assumeIsolated { original?.responds(to: selector) == true }
        }

        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            struct TargetBox: @unchecked Sendable { let object: AnyObject }
            if Thread.isMainThread,
               let box = MainActor.assumeIsolated({
                   original?.responds(to: selector) == true ? (original as AnyObject?).map(TargetBox.init) : nil
               }) {
                return box.object
            }
            return super.forwardingTarget(for: selector)
        }
    }
}
