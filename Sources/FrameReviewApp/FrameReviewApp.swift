import AppKit
import SwiftUI

@main
struct FrameReviewApp: App {
    @State private var workspace = Workspace()
    @NSApplicationDelegateAdaptor(ReviewApplicationDelegate.self) private var applicationDelegate
    @AppStorage(ReviewWindow.contactSheet.toolbarLayoutKey) private var contactSheetToolbarLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.preview.toolbarLayoutKey) private var previewToolbarLayout = ReviewToolbarLayout.compact
    @AppStorage(ReviewWindow.contactSheet.toolbarSizeKey) private var contactSheetToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.preview.toolbarSizeKey) private var previewToolbarSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.contactSheet.toolbarLabelStyleKey) private var contactSheetToolbarLabels = ToolbarLabelStyle.iconOnly
    @AppStorage(ReviewWindow.preview.toolbarLabelStyleKey) private var previewToolbarLabels = ToolbarLabelStyle.iconOnly

    var body: some Scene {
        Group {
            Window("Contact Sheet", id: ReviewWindow.contactSheet.rawValue) {
                ContactSheetScene(workspace: workspace)
                    .frame(minWidth: 680, minHeight: 460)
                    .environment(\.reviewToolbarSize, contactSheetToolbarSize)
                    .modifier(ReviewScene(workspace: workspace, role: .contactSheet,
                                          toolbarLayout: contactSheetToolbarLayout, applicationDelegate: applicationDelegate))
            }
            .defaultSize(width: 1380, height: 880)
            .windowResizability(.contentMinSize)
            .windowToolbarLabelStyle($contactSheetToolbarLabels)
            .defaultLaunchBehavior(.presented)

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
            ReviewCommands(workspace: workspace)
        }

        Window(TransferPurpose.ingest.rawValue, id: TransferWindow.ingest.rawValue) {
            TransferWindowScene(workspace: workspace, role: .ingest)
                .frame(minWidth: 540, minHeight: 400)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultSize(width: 680, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window(TransferPurpose.copyPhotos.rawValue, id: TransferWindow.copyPhotos.rawValue) {
            TransferWindowScene(workspace: workspace, role: .copyPhotos)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Export", id: "export") {
            ExportWindowView(workspace: workspace)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultSize(width: 590, height: 355)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Log", id: JobLogView.windowID) {
            JobLogView(workspace: workspace)
                .frame(minWidth: 660, minHeight: 350)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultSize(width: 900, height: 540)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Keyboard Shortcuts", id: "shortcut-help") {
            ShortcutHelpView(library: workspace.shortcutLibrary)
                .frame(minWidth: 560, minHeight: 420)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Window("Frame Review Help", id: "frame-review-help") {
            FrameReviewHelpView()
                .frame(minWidth: 480, minHeight: 340)
                .modifier(ReviewUtilityWindowTheme())
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView(workspace: workspace)
                .padding(20)
                .modifier(ReviewUtilityWindowTheme())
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

private struct ReviewUtilityWindowTheme: ViewModifier {
    func body(content: Content) -> some View {
        content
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
                                                isRename: workspace.currentJob?.kind == .rename)
            },
            confirmCaptureOne: Self.confirmLeavingCaptureOne,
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

    private static func confirmInterruptingExport(includesTransfer: Bool, isRename: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = includesTransfer ? "An export and a transfer are in progress." : "An export is in progress."
        alert.informativeText = "The exporter may still deliver photos. After reopening Frame Review, check the result in Log or inspect the destination before resending."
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

    private static func confirmStoppingTransfer(isRename: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "A transfer is in progress."
        alert.informativeText = isRename
            ? "Finish the interrupted rename from Log after reopening Frame Review."
            : "Verified copies stay where they are. Start a new transfer from the original files after reopening Frame Review."
        alert.addButton(withTitle: "Keep Working").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func confirmLeavingCaptureOne() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Frame Review is waiting for Capture One."
        alert.informativeText = "Capture One may continue importing after you quit. Check the catalog from the Log when you reopen Frame Review."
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

private struct ContactSheetScene: View {
    @Bindable var workspace: Workspace

    var body: some View {
        WorkspaceView(workspace: workspace)
            .sheet(item: renameDraft) { draft in
                TransferSheet(workspace: workspace, draft: draft)
                    .modifier(ReviewWindowSurface())
            }
            .sheet(isPresented: $workspace.showTemplateEditor) {
                TemplateEditor(workspace: workspace)
                    .modifier(ReviewWindowSurface())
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
                                Button("Retry Saving Tags") { workspace.retryTagSave() }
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
            .onAppear {
                applicationDelegate.workspace = workspace
                workspace.presentReviewWindow = { [openWindow] in openWindow(id: $0.rawValue) }
                workspace.presentTransferWindow = { [openWindow] in openWindow(id: $0.rawValue) }
                workspace.presentExportWindow = { [openWindow] in openWindow(id: "export") }
                workspace.dismissExportWindow = { [dismissWindow] in dismissWindow(id: "export") }
                workspace.presentJobLogWindow = { [openWindow] in openWindow(id: JobLogView.windowID) }
                workspace.presentShortcutHelp = { [openWindow] in openWindow(id: "shortcut-help") }
                workspace.dismissPreviewWindow = { [dismissWindow] in dismissWindow(id: ReviewWindow.preview.rawValue) }
                workspace.claimPendingNotice(in: role)
                workspace.startReviewMonitoring()
            }
            .onDisappear {
                if workspace.metadataEmbeddingRequest?.window == role { workspace.metadataEmbeddingRequest = nil }
                if workspace.captureOneCatalogRequest?.window == role { workspace.captureOneCatalogRequest = nil }
                if workspace.pairedJPEGImport?.window == role { workspace.pairedJPEGImport = nil }
                workspace.reviewWindowDidClose(role)
            }
            .sheet(item: Binding(
                get: { workspace.pairedJPEGImport?.window == role ? workspace.pairedJPEGImport : nil },
                set: { if $0 == nil, workspace.pairedJPEGImport?.window == role { workspace.pairedJPEGImport = nil } }
            )) { request in
                PairedJPEGImportView(workspace: workspace, request: request)
                    .modifier(ReviewWindowSurface())
            }
            .alert("Frame Review", isPresented: Binding(
                get: { workspace.noticeWindow == role && workspace.notice != nil },
                set: { if !$0, workspace.noticeWindow == role { workspace.notice = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(workspace.notice ?? "")
            }
            .alert("New Capture One Catalog", isPresented: Binding(
                get: { workspace.captureOneCatalogRequest?.window == role },
                set: { if !$0, workspace.captureOneCatalogRequest?.window == role { workspace.captureOneCatalogRequest = nil } }
            ), presenting: workspace.captureOneCatalogRequest) { request in
                TextField("Catalog Name", text: Binding(get: { request.name }, set: { request.name = $0 }))
                Button("Create Catalog") { workspace.createCaptureOneCatalog(request) }
                    .disabled(request.catalogName == nil)
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text("Add \(request.selectionLabel) and keep the originals in place. The catalog will be saved in “\(request.source.url.lastPathComponent)”.\(request.unmatchedMessage)")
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

    final class RegistrationView: NSView {
        weak var workspace: Workspace?
        var role: ReviewWindow = .contactSheet
        var toolbarLayout = ReviewToolbarLayout.standard

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            notifications.addObserver(self, selector: #selector(refreshKeyWindow(_:)),
                                      name: NSWindow.didBecomeKeyNotification, object: window)
            applyWindowLayout()
            register(window)
        }

        @objc private func refreshKeyWindow(_ notification: Notification) {
            // SwiftUI can reopen a closed Window with its existing hosting views.
            guard let window, notification.object as? NSWindow === window else { return }
            register(window)
            workspace?.claimPendingNotice(in: role)
        }

        fileprivate func register(_ window: NSWindow) {
            switch role {
            case .contactSheet: workspace?.contactSheetWindow = window
            case .preview: workspace?.previewWindow = window
            }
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
}
