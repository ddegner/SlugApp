import AppKit
import Foundation
import FrameReviewCore
import Observation
import os

#if FRAME_REVIEW_PROFILE_PREVIEW
enum ReviewLatencyProfile {
    private static let logger = Logger(subsystem: "com.degner.framereview", category: "ReviewLatencyProfile")

    static func record(_ event: String, index: Int = -1, key: Int = 0, duration: UInt64 = 0, count: Int = 0) {
        let time = DispatchTime.now().uptimeNanoseconds
        logger.notice("""
            {"event":"\(event, privacy: .public)","timeNS":\(time),"index":\(index),"key":\(key),"durationNS":\(duration),"count":\(count)}
            """)
    }
}
#endif

enum ReviewWindow: String, Codable {
    case contactSheet = "review"
    case preview = "preview"
}

@MainActor @Observable
final class Workspace {
    #if SLUG_GITHUB
    let updates = GitHubUpdates { version in
        (try? SlugWire.checkVersion(app: version, server: SlugWire.version)) == nil && !SlugProfile.accounts().isEmpty
    }
    #endif

    typealias FolderScanner = (URL, [PhotoCapture]?, (@Sendable (FolderScanMilestone) -> Void)?)
        -> AsyncThrowingStream<FolderScan, any Error>

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let access: FolderAccess
    @ObservationIgnored let media: MediaPipeline
    let serverFolders: ServerFolders
    var addingServerFolder = false
    var serverCopyDraft: ServerCopyDraft?
    var serverTrash: ServerTrashBrowser?
    let pendingServerSave: URL
    var serverReview: ServerReview?
    // Only serverReview supplies photos and commands to the current Contact Sheet.
    var idleServers: [UUID?: ServerReview] = [:]
    var finishingServers: [ServerReview] = []
    var serverVisits: [ServerReview] { [serverReview].compactMap { $0 } + idleServers.values + finishingServers }
    let printLayout: PrintLayoutModel
    @ObservationIgnored private var memoryPressureObserver: ReviewMemoryPressureObserver?
    let metadataSaves: MetadataSaveCoordinator
    @ObservationIgnored let metadata: XMPStore
    // An unrelated sidecar publication can block the writer on slow storage.
    @ObservationIgnored let focusedMetadataReader = XMPStore()
    @ObservationIgnored let metadataReads = MetadataReadCache()
    @ObservationIgnored let ratingReader: XMPStore
    @ObservationIgnored let reviewMarkBatchOverride: ReviewMarkBatchReader?
    @ObservationIgnored let embeddingMetadataWriter: XMPStore
    let reviewUndoHistory = ReviewUndoHistory()
    let reviewStatusMessage = ReviewStatusMessage()
    @ObservationIgnored var reviewHistoryStatusID: UUID?
    @ObservationIgnored var reviewUndoTask: Task<Void, Never>?
    var printJobStatus: JobStatus?
    var printTask: Task<Void, Never>?
    var reviewUndoProgress: JobStatus?
    @ObservationIgnored var reviewFileReplayID: UUID?
    @ObservationIgnored var nativeMetadataRedo: [ReviewWindow: MetadataEditorIdentity] = [:]

    @ObservationIgnored let store: WorkspaceStore
    @ObservationIgnored let arrangementStore: ReviewArrangementStore
    @ObservationIgnored let jobLog: JobLog
    @ObservationIgnored let locationPackLibrary: LocationPackLibrary
    @ObservationIgnored var geoapifySession: (key: String, lookup: GeoapifyCityLookup)?
    @ObservationIgnored var metadataLocationResolverOverride: MetadataLocationResolver?
    let catalogDelivery: CaptureOneDelivery
    var captureOneReceiptStore: CaptureOneCatalogReceiptStore { catalogDelivery.store }
    var captureOneReceiptReadError: String? { catalogDelivery.readError }
    let shortcutLibrary: ShortcutLibrary
    let templateLibrary: CaptionTemplateLibrary
    @ObservationIgnored let reviewShortcutSurfaces = ReviewShortcutSurfaces()
    @ObservationIgnored let windowRouter = WindowRouter()
    @ObservationIgnored var presentShortcutHelp: (() -> Void)?
    @ObservationIgnored var presentSettings: (() -> Void)?
    @ObservationIgnored private var commandPaletteFocus: CommandPaletteFocus?
    var commandPalette: CommandPaletteRequest? {
        didSet {
            commandPaletteFocus = commandPalette.flatMap { CommandPaletteFocus(workspace: self, role: $0.window) }
        }
    }

    func dismissCommandPalette() {
        guard let request = commandPalette else { return }
        let focus = commandPaletteFocus
        commandPalette = nil
        if let window = windowRouter.window(for: request.window) { focus?.restore(in: window) }
    }

    let exports: ExportWorkflow
    @ObservationIgnored let operations: FileOperations?
    @ObservationIgnored let operationsError: String?
    @ObservationIgnored let signposter = OSSignposter(subsystem: "com.degner.framereview", category: "Review")
    @ObservationIgnored private let folderScanner: FolderScanner
    @ObservationIgnored private let usesTargetedFolderRefresh: Bool

    @ObservationIgnored let folderTabs = FolderTabsStore()
    @ObservationIgnored let reviewSessions: ReviewSessionStore
    var tabs: [ReviewTab] { folderTabs.tabs }
    let sidebarRoots: SidebarRootStore
    let browser: FolderBrowserState
    var activeID: UUID? { serverReview?.tab.id ?? folderTabs.activeID }
    @ObservationIgnored var ingestTabActivationRevision = UUID()

    private func activeFolderDidChange(from previousID: UUID?) {
            ingestTabActivationRevision = UUID()
            lastPresentedPreviewTarget = nil
            previewMarkNotice = nil
            if let previous = tabs.first(where: { $0.id == previousID }) { suspendFolderBrowserContext(previous) }
            if let tab = activeTab {
                browser.touch(tab)
                prepareFinderSelection(in: tab)
                // A parent Contact Sheet and an open subfolder can contain the same captures.
                if tab.completedOnce, tab.canReviewPhotos, tab.scope.filtersByTag || tab.usesFolderReviewMarks || tab.mode == .survey {
                    updateVisible(in: tab)
                }
                synchronizeCustomSort(in: tab)
            }
    }
    var recents: [FolderReference] { access.recent }
    var favorites: [FolderReference] { access.favorites }
    var browseFolders: [FolderReference] { access.browseFolders }
    var browseFolderRevision = 0
    let folderObservationBudget = FolderObservationBudget()
    var folderReconnectProblems: [String: String] = [:]
    let legacyTemplateLayout: MetadataTemplateLayout?
    let legacyIngestLayout: MetadataTemplateLayout?
    var preferences: ReviewPreferences
    var fieldLayoutWindow: ReviewWindow?
    let commandGuide = CommandGuide()
    var settingsPane: WorkspaceSettingsPane = .review
    var saved: SavedWorkspace
    @ObservationIgnored let marksStore = ReviewMarksStore()
    @ObservationIgnored let draftStore: MetadataDraftStore
    // Snapshot forwarding remains for projection and persistence boundaries only.
    var ratings: [String: Int] { marksStore.ratingSnapshot }
    var reviewLabels: [String: KnownLabel] { marksStore.labelSnapshot }
    var drafts: [String: MetadataDraft] { draftStore.draftSnapshot }
    var editorialClipboard: EditorialClipboard?
    var editorialPastes: [String: SingleEditorialPaste] = [:]
    var captionFocusRequest: (window: ReviewWindow, token: UUID)?
    var extendedMetadataWindows: Set<ReviewWindow> { preferences.extendedMetadataWindows ?? [] }
    var editorialCopyRequest: UUID?
    @ObservationIgnored var editorialCopyTask: Task<Void, Never>?
    var metadataErrors: [String: String] { marksStore.errorSnapshot }
    private(set) var tagSaveIssue: String? {
        didSet { reviewActivity.setTagIssue(tagSaveIssue) }
    }
    var sidecarWriteProblems: [String: (revision: String, message: String)] = [:]
    var metadataPending: Set<String> { marksStore.pendingIDs }
    var captureOneCatalogRequest: CaptureOneCatalogRequest? { catalogDelivery.request }
    var captureOneCatalogStatus: JobStatus? { catalogDelivery.status }
    var captureOneCatalogReceipts: [UUID: CaptureOneCatalogReceipt] { catalogDelivery.receipts }
    var captureOneCatalogTask: Task<Void, Never>? { catalogDelivery.task }
    var captureOneCatalogSubmitted: Bool { catalogDelivery.submitted }
    let selectionMetadataState = SelectionMetadataState()
    private(set) var workspaceRecoveryNotices: [WorkspaceStateNotice]
    // Synchronous command callers can inspect the last refusal. Activity retains
    // each occurrence independently of which review window is open.
    @ObservationIgnored var notice: String? {
        didSet {
            guard let notice, !notice.isEmpty else { return }
            jobLog.record(JobLogEvent(jobID: nil, workflow: .application, severity: .error,
                                       step: "Review", message: notice, attention: .untilAcknowledged))
        }
    }
    @ObservationIgnored let transferWorkflow = TransferCoordinator()
    var dialog: TransferDraft? { transferWorkflow.draft }
    var customSortEditorWindow: ReviewWindow?
    var pairedJPEGImport: PairedJPEGImportRequest?
    var filenameFindRequest = UUID()
    var transferReservations: [UUID: TransferReservation]? { transferWorkflow.reservations }
    var currentJob: FileJob? { transferWorkflow.currentJob }
    var currentJobSummary: FileJobSummary? { transferWorkflow.currentJobSummary }
    var liveTransferProgress: TransferProgressUpdate? { transferWorkflow.liveProgress }
    var runningTransferItems: [UUID: FileJobItem] { transferWorkflow.runningItems }
    var operationMessage: String?
    var transferStopRequested: Bool { transferWorkflow.stopRequested }
    let reviewActivity: ReviewActivityState
    var jobOutcomes: [JobStatus] { reviewActivity.outcomes }
    private(set) var activityPresentation: ReviewActivityPresentation?
    @ObservationIgnored private weak var activityReturnResponder: NSView?
    @ObservationIgnored private var activityKeyboardDismissal: ReviewActivityPresentation?
    let jobActivityClock = ReviewJobActivityClock()
    var readingFolderListings: [UUID: String] = [:]
    var runningTransfer: Bool { transferTask != nil || exports.applicationMoveTask != nil }

    enum QuitPrompt: Equatable {
        case finishTemplate, discardTemplate, finishMove, finishExport
        case interruptExport(includesTransfer: Bool, isRename: Bool)
        case stopTransfer(isRename: Bool)
        case stopPrint(settingsOpen: Bool)
        case leaveCaptureOne
        case unsavedReviewState(String), unsavedMetadata(String)
    }

    private enum QuitPhase { case idle, confirming, stopping }
    @ObservationIgnored private var quitPhase = QuitPhase.idle
    @ObservationIgnored private var quitPreparation: Task<Bool, Never>?
    var isQuitting: Bool { quitPhase != .idle }
    var isStoppingTransferForQuit: Bool { quitPhase == .stopping }

    var transferTask: Task<Void, Never>? { transferWorkflow.task }
    var transferCommitTask: Task<Void, Never>? { transferWorkflow.commitTask ?? transferWorkflow.inlinePreparations.last?.task }
    @ObservationIgnored var historyTask: Task<Void, Never>?
    @ObservationIgnored var needsBatchRecovery = false
    @ObservationIgnored var sidebarFolderTask: Task<Void, Never>?
    @ObservationIgnored var jobLeases: [UUID: [FolderLease]] = [:]
    @ObservationIgnored var ratingVersions: [String: String] = [:]
    @ObservationIgnored var presentReviewWindow: ((ReviewWindow) -> Void)?
    @ObservationIgnored var presentTransferWindow: ((TransferWindow) -> Void)?
    let batchEditor = BatchTemplateSession()
    @ObservationIgnored var presentExportWindow: (() -> Void)?
    @ObservationIgnored var presentPrintLayout: (() -> Void)?
    @ObservationIgnored var presentJobLogWindow: (() -> Void)?
    var jobLogRequest = JobLogRequest(jobID: nil)
    @ObservationIgnored var dismissPreviewWindow: (() -> Void)?
    var contactSheetWindow: NSWindow? { windowRouter.window(for: .contactSheet) }
    var previewWindow: NSWindow? { windowRouter.window(for: .preview) }
    let previewPresentation = PreviewPresentation()
    @ObservationIgnored weak var previewSession: PreviewSession?
    @ObservationIgnored weak var contactSheetPanes: ReviewSplitPresentation?
    @ObservationIgnored private weak var contactSheetCommands: ReviewWindowCommandContext?
    @ObservationIgnored private weak var previewCommands: ReviewWindowCommandContext?

    func windowCommands(for window: ReviewWindow) -> ReviewWindowCommandContext? {
        switch window {
        case .contactSheet: contactSheetCommands
        case .preview: previewCommands
        }
    }

    func setWindowCommands(_ context: ReviewWindowCommandContext?, for window: ReviewWindow) {
        switch window {
        case .contactSheet: contactSheetCommands = context
        case .preview: previewCommands = context
        }
    }

    func clearWindowCommands(_ context: ReviewWindowCommandContext, for window: ReviewWindow) {
        switch window {
        case .contactSheet: if contactSheetCommands === context { contactSheetCommands = nil }
        case .preview: if previewCommands === context { previewCommands = nil }
        }
    }
    @ObservationIgnored var lastPresentedPreviewTarget: PreviewMarkTarget?
    var previewMarkNotice: UUID? {
        didSet { reviewActivity.setMarkNotice(previewMarkNotice) }
    }
    @ObservationIgnored weak var jobLogWindow: NSWindow?
    private(set) var transferReconnectKeyRevision = 0
    var transferReconnectRequest: TransferReconnectRequest?
    @ObservationIgnored let folderMonitor = ReviewFolderMonitor()

    var toolbarVisibility: [ReviewWindow: Bool] = [:]
    @ObservationIgnored var sidecarOnlyJPEGRevisions: [URL: String] = [:]
    var applicationMoveStatus: JobStatus?
    var dropJobStatus: JobStatus? {
        get { transferWorkflow.fileJobs.first?.status ?? applicationMoveStatus }
        set {
            if let newValue, transferWorkflow.fileJobs.first?.status.id == newValue.id {
                transferWorkflow.fileJobs[0].status = newValue
            } else { applicationMoveStatus = newValue }
        }
    }
    var photoTransferConflictAlert: NSAlert?
    var folderActionPrompt: FolderActionPrompt?
    var serverFolderPrompt: ServerFolderPrompt?
    var pendingTrashCaptureIDs: Set<PhotoCapture.ID> {
        Set(transferWorkflow.pendingTrash.flatMap { $0.captures.map(\.id) })
    }
    var trashingPhotoIDs: Set<PhotoCapture.ID> {
        guard let head = transferWorkflow.fileJobs.first, let trash = head.trash, head.status.phase != .preparing else { return [] }
        return Set(trash.captures.map(\.id))
    }
    var dropTransferTask: Task<Void, Never>? { transferWorkflow.fileJobs.last?.task }
    var folderRenameInProgress = false

    var keyReviewWindow: ReviewWindow {
        if let key = NSApp?.keyWindow {
            let owner = key.sheetParent ?? key
            if owner === previewWindow { return .preview }
            if owner === contactSheetWindow { return .contactSheet }
        }
        return contactSheetWindow?.isVisible != true && previewWindow?.isVisible == true ? .preview : .contactSheet
    }
    @ObservationIgnored var focusedMetadataTask: Task<Void, Never>?
    var focusedMetadataRequest: FocusedMetadataRequest?
    @ObservationIgnored var finderPhotosByFolder: [String: [URL]] = [:]
    var folderPicker: FolderPicker?

    var reviewInteractionBlocked: Bool { isQuitting || hasReviewModal || transferReconnectIsKey }

    var hasReviewModal: Bool {
        let hasReviewPicker = folderPicker.map { $0.draftID == nil || $0.draftID != dialog?.id } ?? false
        return addingServerFolder || serverTrash != nil || serverCopyDraft != nil || selectionMetadataState.departure != nil
            || folderRenameInProgress || presentedRenameDraft != nil || hasReviewPicker
            || captureOneCatalogRequest != nil || pairedJPEGImport != nil
            || photoTransferConflictAlert != nil || folderActionPrompt != nil || serverFolderPrompt != nil
    }

    func permitsReviewInteraction(in window: NSWindow) -> Bool {
        !hasReviewModal && window !== transferWorkflow.window && window !== jobLogWindow
            && window.attachedSheet == nil
            && window.sheetParent == nil && NSApp?.modalWindow == nil
    }

    func permitsReviewCommands(in window: NSWindow) -> Bool {
        (window === contactSheetWindow || window === previewWindow) && permitsReviewInteraction(in: window)
    }

    @ObservationIgnored var writeTask: Task<Void, Never>?
    @ObservationIgnored private var tagWriteRevision = 0
    @ObservationIgnored private var savedTagWriteRevision = 0
    @ObservationIgnored private var pendingWorkspaceSave: SavedWorkspace?
    @ObservationIgnored private(set) var workspaceSaveError: String?
    @ObservationIgnored var arrangementWrites: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var pendingArrangements: [String: ReviewArrangement] = [:]
    @ObservationIgnored var arrangementUndoWrites: [String: [ArrangementWrite]] = [:]

    var activeTab: ReviewTab? { serverReview?.tab ?? tabs.first { $0.id == activeID } }
    var activeFolderIsFavorite: Bool {
        guard let tab = activeTab else { return false }
        return favorites.contains { $0.path == tab.lease.url.path }
    }
    var surveyHasFocus = false
    @ObservationIgnored let surveyPresentation = SurveyWindowPresentation()
    func editingPhoto(in window: ReviewWindow?) -> PhotoCapture? {
        let mode = window.map { reviewMode(for: $0) } ?? activeReviewMode
        return activeTab?.editingTarget(in: mode).photo
    }

    var editingPhoto: PhotoCapture? { editingPhoto(in: nil) }
    var focusedCapture: PhotoCapture? { activeTab?.focused(in: activeReviewMode) }
    var currentSelection: [PhotoCapture] { selection(in: activeReviewMode) }
    var currentSelectionIDs: Set<String> { activeTab?.selectedIDs(in: activeReviewMode) ?? [] }

    func selection(in mode: ReviewMode) -> [PhotoCapture] {
        activeTab?.selectedCaptures(in: mode) ?? []
    }

    init(
        supportDirectory: URL? = nil,
        startup: WorkspaceStartup? = nil,
        defaults: UserDefaults = .standard,
        metadataClock: ReviewDebounceClock = .continuous,
        folderScanner: FolderScanner? = nil,
        transferFault: @escaping FileOperations.FaultInjection = { _, _ in },
        folderAccess: FolderAccess? = nil,
        metadataWriter: XMPStore = XMPStore(),
        embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility),
        readReviewMarkBatch: ReviewMarkBatchReader? = nil
    ) {
        self.defaults = defaults
        let legacy = defaults.data(forKey: "metadataTemplateFieldLayout").flatMap {
            try? JSONDecoder().decode(MetadataTemplateLayout.self, from: $0)
        }
        legacyTemplateLayout = legacy == .standard ? nil : legacy
        sidebarRoots = SidebarRootStore(defaults: defaults)
        browser = FolderBrowserState(defaults: defaults)
        self.folderScanner = folderScanner ?? { PhotoLibrary.scan($0, previousCaptures: $1, observe: $2) }
        usesTargetedFolderRefresh = folderScanner == nil
        metadata = metadataWriter
        self.embeddingMetadataWriter = embeddingMetadataWriter
        let ratingReader = XMPStore(qos: .utility)
        self.ratingReader = ratingReader
        reviewMarkBatchOverride = readReviewMarkBatch
        access = folderAccess ?? FolderAccess(defaults: defaults, initialFavorites: FolderAccess.starterFavorites)
        let manager = FileManager.default
        let startup = startup ?? WorkspaceStartup(directory: supportDirectory, fault: transferFault)
        let support = startup.support
        pendingServerSave = support.appendingPathComponent("PendingServerSave.json")
        let cache = supportDirectory?.appendingPathComponent("Cache", isDirectory: true) ?? manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Frame Review", isDirectory: true)
        let stateFile = startup.stateFile
        let sessionsFile = startup.sessionsFile
        metadataSaves = MetadataSaveCoordinator(store: metadata, images: embeddingMetadataWriter)
        marksStore.onFailedWritesChanged = { [weak metadataSaves] id, writes in
            metadataSaves?.syncFailedWrites(writes, for: id)
        }
        let restoredState = startup.state
        legacyIngestLayout = restoredState.value.ingestOptions?.metadataLayout
        let restoredSessions = startup.sessions
        templateLibrary = CaptionTemplateLibrary(current: restoredState.value.template, presets: restoredState.value.captionTemplates)
        var configuration = restoredState.value
        configuration.template = CaptionTemplate()
        configuration.captionTemplates = nil
        marksStore.replaceLocalMarks(configuration.marks)
        configuration.marks = [:]
        saved = configuration
        workspaceRecoveryNotices = [restoredState.notice, restoredSessions.notice].compactMap { $0 }
        store = WorkspaceStore(
            workspaceFile: stateFile, reviewSessionsFile: sessionsFile,
            workspaceWriteBlock: restoredState.writeBlock, reviewSessionsWriteBlock: restoredSessions.writeBlock
        )
        draftStore = MetadataDraftStore(clock: metadataClock)
        reviewSessions = ReviewSessionStore(restored: restoredSessions.value, folderTabs: folderTabs, persistence: store)
        shortcutLibrary = ShortcutLibrary(fileURL: support.appendingPathComponent("KeyboardShortcuts.json"), initial: startup.shortcuts)
        arrangementStore = ReviewArrangementStore(support: support)
        jobLog = JobLog(fileURL: support.appending(path: "Jobs.log"))
        locationPackLibrary = LocationPackLibrary(directory: support.appending(path: "Location Data", directoryHint: .isDirectory))
        let delivery = CaptureOneDelivery(url: support.appending(path: "CaptureOneCatalogs.json"), initial: startup.receipts)
        catalogDelivery = delivery
        reviewActivity = ReviewActivityState(restored: delivery.unverifiedOutcomes, defaults: defaults)
        exports = ExportWorkflow(root: support.appending(path: "Export", directoryHint: .isDirectory), jobLog: jobLog)
        media = MediaPipeline(cacheDirectory: cache)
        serverFolders = ServerFolders(url: support.appending(path: "ServerFolders.json"), defaults: defaults,
                                      initial: supportDirectory == nil ? SlugProfile.accounts().first(where: { $0.profileID == nil }) : nil)
        printLayout = PrintLayoutModel(defaults: defaults, media: media)
        if let data = defaults.data(forKey: "reviewPreferences"),
           let decoded = try? JSONDecoder().decode(ReviewPreferences.self, from: data) {
            preferences = decoded
        } else {
            preferences = ReviewPreferences()
        }
        do {
            operations = try startup.operations.get()
            operationsError = nil
        } catch {
            operations = nil
            operationsError = error.localizedDescription
        }
        memoryPressureObserver = ReviewMemoryPressureObserver(media: media)
        templateLibrary.changed = { [weak self] in self?.saveWorkspace() }
        transferWorkflow.presentDraft = { [weak self] current in
            guard let self else { return }
            if let role = current.purpose.window { presentTransferWindow?(role) }
            if current is RenameDraft,
               contactSheetWindow?.isVisible != true || keyReviewWindow == .preview { showGrid() }
        }
        folderTabs.activeChanged = { [weak self] previous in self?.activeFolderDidChange(from: previous) }
        windowRouter.didBecomeKey = { [weak self] window in self?.reviewWindowDidBecomeKey(window) }
        windowRouter.reviewHistoryKey = { [weak self] direction, window in
            self?.handleReviewHistoryShortcut(direction, in: window) == true
        }
        marksStore.writesReleased = { [weak self] ids in self?.reviewWritesReleased(ids) }
        if let problem = sidebarRoots.persistenceProblem ?? browser.persistenceProblem { notice = problem }
    }

    func savePreferences() {
        defaults.set(try? JSONEncoder().encode(preferences), forKey: "reviewPreferences")
    }

    func dismissWorkspaceRecoveryNotice(_ id: URL) {
        workspaceRecoveryNotices.removeAll { $0.id == id && !$0.blocksSaving }
    }

    private func reviewWritesReleased(_ released: Set<String>) {
        loadReleasedReviewMarks(released)
        if let tab = activeTab, tab.sort == .custom, released.contains(where: { tab.byID[$0] != nil }) {
            synchronizeCustomSort(in: tab, forceRefresh: true)
        }
    }

    func saveWorkspace() { queueWorkspaceSave(retryingTags: false) }

    func saveTagChanges() {
        if let tab = activeTab { refreshSurvey(in: tab) }
        tagWriteRevision += 1
        saveWorkspace()
    }

    func retryTagSave() {
        guard tagSaveIssue != nil else { return }
        queueWorkspaceSave(retryingTags: true)
    }

    func saveHistoryMarks(_ updates: [String: LocalMark?]) async throws {
        while let writeTask { await writeTask.value }
        if let issue = tagSaveIssue { throw HandoffAdmissionError(reason: issue) }
        // Keep reversal values out of queued workspace saves until this write succeeds.
        var snapshot = workspaceSaveSnapshot()
        for (id, mark) in updates { snapshot.marks[id] = mark }
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            writeTask = Task {
                defer { writeTask = nil }
                do {
                    try await store.save(snapshot)
                    workspaceSaveError = nil
                    for (id, mark) in updates { marksStore.setLocalMark(mark, for: id) }
                    if let tab = activeTab { refreshSurvey(in: tab) }
                    if pendingWorkspaceSave != nil { pendingWorkspaceSave = workspaceSaveSnapshot() }
                    result.resume()
                } catch {
                    result.resume(throwing: error)
                }
                await writePendingWorkspaceSaves()
            }
        }
    }

    private func workspaceSaveSnapshot() -> SavedWorkspace {
        var snapshot = saved
        snapshot.marks = marksStore.localSnapshot
        snapshot.template = templateLibrary.current
        snapshot.captionTemplates = templateLibrary.storedPresets
        return snapshot
    }

    private func queueWorkspaceSave(retryingTags: Bool) {
        pendingWorkspaceSave = workspaceSaveSnapshot()
        guard writeTask == nil, tagSaveIssue == nil || retryingTags else { return }
        writeTask = Task {
            defer { writeTask = nil }
            await writePendingWorkspaceSaves()
        }
    }

    private func writePendingWorkspaceSaves() async {
        while let state = pendingWorkspaceSave {
            pendingWorkspaceSave = nil
            let tagRevision = tagWriteRevision
            do {
                try await store.save(state)
                workspaceSaveError = nil
                savedTagWriteRevision = tagRevision
                tagSaveIssue = nil
            } catch {
                if savedTagWriteRevision != tagWriteRevision {
                    let message = "Tags were not saved. \(error.localizedDescription)"
                    tagSaveIssue = message
                    workspaceSaveError = message
                    return
                }
                if pendingWorkspaceSave != nil { continue }
                let message = "Couldn’t save local review state. \(error.localizedDescription)"
                workspaceSaveError = message
                if store.workspaceWriteBlock == nil { notice = message }
            }
        }
    }

    func prepareToQuit(finishExport: Bool = false,
                       confirm: @escaping @MainActor (QuitPrompt) -> Bool = { _ in false }) -> Task<Bool, Never> {
        if let quitPreparation { return quitPreparation }
        serverReview?.endMetadataEditing()
        let move = exports.applicationMoveTask
        quitPhase = .confirming
        let preparation = Task {
            var ready = false
            defer {
                quitPreparation = nil
                if !ready { quitPhase = .idle }
            }
            for review in serverVisits { if !(await review.readyToQuit()) { return false } }
            if batchEditor.busy {
                guard confirm(.finishTemplate) else { return false }
                await batchEditor.waitForAllRuns()
            }
            await waitForAppliedMetadata()
            guard !batchEditor.editing.hasChanges || confirm(.discardTemplate),
                  selectionMetadataState.departure == nil, pendingMetadataEdit(.editor) == nil else { return false }
            if let move {
                guard confirm(.finishMove), case .success = await move.result else { return false }
            }
            if finishExport && exports.isWorking {
                guard confirm(.finishExport) else { return false }
                await exports.waitForCompletion()
            }
            let hasTransfer = transferTask != nil || transferCommitTask != nil || dialog?.acceptedInputs != nil
                || !transferWorkflow.inlinePreparations.isEmpty || dialog?.isStartingIngest == true
                || dropTransferTask != nil || reviewUndoTask != nil
            let isRename = currentJob?.kind == .rename
            if exports.isWorking {
                guard confirm(.interruptExport(includesTransfer: hasTransfer, isRename: isRename)) else { return false }
            } else if hasTransfer {
                guard confirm(.stopTransfer(isRename: isRename)) else { return false }
            }
            guard printTask == nil || confirm(.stopPrint(settingsOpen: printLayout.activity == .panel)),
                  captureOneCatalogTask == nil || confirm(.leaveCaptureOne) else { return false }

            quitPhase = .stopping
            cancelPhotoTransferConflict()
            for request in transferWorkflow.fileJobs { request.task.cancel() }
            reviewUndoTask?.cancel()
            printTask?.cancel()
            await endCaptureOneWaitForQuit()
            if let draft = dialog, draft.isStartingIngest { cancelTransferDraft(draft) }
            for request in transferWorkflow.inlinePreparations { request.task.cancel() }
            stopTransfer()
            await exports.stopForQuit()
            // An accepted job may still be committing. Its worker starts cancelled while quitting.
            for request in transferWorkflow.inlinePreparations { await request.task.value }
            await transferCommitTask?.value
            await transferTask?.value
            await dropTransferTask?.value
            await reviewUndoTask?.value
            await printTask?.value
            await drainMetadataAutosaves()
            let saved = await flushPendingSaves { confirm(.unsavedReviewState($0)) }?.value ?? true
            await jobLog.flush()
            guard saved else { return false }
            ready = unsavedMetadataWarning.map { confirm(.unsavedMetadata($0)) } ?? true
            if ready {
                await printLayout.finishForQuit()
                serverReview?.stop()
                for server in idleServers.values { server.stop() }
                idleServers.removeAll()
            }
            return ready
        }
        quitPreparation = preparation
        return preparation
    }

    private var unsavedMetadataWarning: String? {
        let dirty = drafts.filter { $0.value.isDirty }
        let failures = marksStore.unresolvedFiles
        let unfinished = unfinishedMetadataPhotos
        let ids = Set(dirty.keys).union(failures.keys).union(metadataSaves.interruptedSidecars.keys).union(unfinished.map(\.id))
        guard !ids.isEmpty else { return nil }
        let files = Set(unfinished.map(\.primary.url) + dirty.values.map(\.source.url) + failures.values.flatMap(\.keys)
                        + metadataSaves.interruptedSidecars.values.map(\.capture.sidecar))
        let names = files.map(\.lastPathComponent).sorted().prefix(5).joined(separator: ", ")
        let photos = ids.count == 1 ? "1 photo has" : "\(ids.count) photos have"
        return "\(photos) unsaved or unconfirmed metadata. \(names)\(files.count > 5 ? "…" : "")\n\n"
            + "Changes already saved will stay in the files. If you quit, Slug: will discard unfinished edits and won’t retry any saves."
    }

    func flushPendingSaves(confirmUnsavedReviewState: (@MainActor (String) -> Bool)? = nil) -> Task<Bool, Never>? {
        let sessions = flushReviewSessions()
        if writeTask == nil, workspaceSaveError != nil, tagSaveIssue == nil { saveWorkspace() }
        let workspace = writeTask
        let transferCommit = transferCommitTask
        guard sessions != nil || workspace != nil || transferCommit != nil || metadataSaves.hasWork
                || !pendingArrangements.isEmpty || tagSaveIssue != nil else { return nil }
        return Task {
            await sessions?.value
            await workspace?.value
            await transferCommit?.value
            repeat {
                await metadataSaves.drainWrites()
                await writeTask?.value
            } while writeTask != nil || metadataSaves.hasWork
            let arrangementsSaved = await flushArrangementSaves()
            let errors = [workspaceSaveError, reviewSessions.unsavedError,
                          arrangementsSaved ? nil : "Couldn’t save the folder arrangement."].compactMap { $0 }
            guard !errors.isEmpty else { return true }
            let message = errors.joined(separator: "\n\n")
            if let confirmUnsavedReviewState { return confirmUnsavedReviewState(message) }
            notice = message
            return false
        }
    }

    func setMetadataDraft(_ draft: MetadataDraft?, for id: String) {
        draftStore.setDraft(draft, for: id)
    }


    func flushReviewSessions() -> Task<Void, Never>? { reviewSessions.flush() }

    func openFolder() {
        openFolder(fromSidebar: false)
    }

    func openFolder(fromSidebar: Bool) {
        guard !hasReviewModal, !isQuitting, !transferReconnectIsKey else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.openFolder(fromSidebar: fromSidebar) }) { return }
        if !fromSidebar, keyReviewWindow == .preview { showGrid() }
        let profile = FolderOpenProfile.enabled ? FolderOpenProfile() : nil
        pickFolders("Open a photo folder", prompt: "Open Folder", multiple: true, profile: profile) { [weak self] urls in
            guard let self else { return }
            profile?.record(.authorizationStarted)
            let leases = urls.compactMap(FolderLease.droppedFolder)
            openReviewFolders(leases, profile: profile, presentGrid: !fromSidebar || keyReviewWindow != .preview)
        }
    }

    var canAcceptFolderTransfer: Bool {
        canAcceptPhotoDrop && operations != nil
            && !exports.isWorking && captureOneCatalogTask == nil && dialog == nil
    }

    func relocateReviewFolder(_ move: FolderRelocation, into newLease: FolderLease,
                              caseSensitive oldCase: Bool, scanned: [String: PhotoCapture] = [:]) {
        let destination = newLease.url
        let canonicalSource = move.canonicalSource
        let canonicalDestination = move.canonicalDestination
        let oldRoot = canonicalSource.path
        access.relocateReferences(move, into: newLease)
        access.remember(newLease, asRecent: true)
        let oldIDRoot = PhotoLibrary.identifierComponent(canonicalSource.path, caseSensitive: oldCase)
        let newIDRoot = PhotoLibrary.identifierComponent(canonicalDestination.path, caseSensitive: oldCase)
        func relocatedFilenameID(_ filePath: String) -> String? {
            let fileComponents = URL(fileURLWithPath: filePath).standardizedFileURL.pathComponents
            for (oldRootURL, newRootURL) in [(canonicalSource, canonicalDestination), (move.source, canonicalDestination)] {
                let oldComponents = oldRootURL.standardizedFileURL.pathComponents
                guard fileComponents.count > oldComponents.count else { continue }
                let matches = zip(fileComponents, oldComponents).allSatisfy { lhs, rhs in
                    PhotoLibrary.identifierComponent(lhs, caseSensitive: oldCase)
                        == PhotoLibrary.identifierComponent(rhs, caseSensitive: oldCase)
                }
                guard matches else { continue }
                var moved = newRootURL
                for component in fileComponents.dropFirst(oldComponents.count) {
                    moved.appendPathComponent(component, isDirectory: false)
                }
                return PhotoCapture.fileID(moved)
            }
            return nil
        }
        // The draft preflight may already have found a new sibling. Use its
        // scanned owner now, and let the normal scan regroup all other photos.
        let claimed = Set(scanned.values.map(\.id))
        func relocatedID(_ id: String) -> String? {
            if let photo = scanned[id] { return photo.id }
            let moved: String?
            if let filePath = PhotoCapture.filenamePath(for: id) {
                moved = relocatedFilenameID(filePath)
            } else {
                moved = FolderRelocation.replacingRoot(of: id, from: oldIDRoot, to: newIDRoot)
            }
            guard let moved else { return id }
            return claimed.contains(moved) ? nil : moved
        }
        let markKeys = Set(marksStore.localSnapshot.keys).union(marksStore.tagSnapshot.keys)
        let movedMarks = moveReviewValues(markKeys, scanned: scanned, using: relocatedID)
        if let folders = saved.foldersIncludingSubfolders {
            saved.foldersIncludingSubfolders = Set(folders.map { move.folderPath($0) ?? $0 })
        }
        reviewSessions.relocate(move: move) { _, id in relocatedID(id) }
        var directories: [URL: URL] = [:]
        for opened in tabs {
            let path = move.folderPath(opened.lease.url.path)
            if path == nil {
                guard opened.includesSubfolders else { continue }
                let prefix = reviewDirectory(for: opened.lease.url).path + "/"
                guard oldRoot.hasPrefix(prefix) || canonicalDestination.path.hasPrefix(prefix) else { continue }
            }
            opened.followPhotos(relocatedID)
            var moved: [String: PhotoCapture] = [:]
            for (id, photo) in opened.reviewPhotos {
                if directories[photo.directory] == nil {
                    guard let next = move.imagePath(photo.directory.path) else { continue }
                    directories[photo.directory] = URL(fileURLWithPath: next, isDirectory: true)
                }
                guard let directory = directories[photo.directory], let updated = relocatedID(id) else { continue }
                moved[id] = scanned[id] ?? photo.relocated(to: directory, id: updated)
            }
            opened.followVerifiedChanges(moved)
            guard let path else { scan(opened); continue }
            let lease = path == destination.path ? newLease : FolderLease(URL(filePath: path, directoryHint: .isDirectory), parent: newLease)
            opened.relocateLease(lease)
            opened.isLoading = true
            resetArrangement(in: opened)
            resetMetadataReadsAfterReauthorization(in: opened)
            cancelCustomSort(in: opened, clearResult: true)
            opened.scanRootIdentity = nil
            opened.scanDirectoryRevision = nil
            watchFolder(in: opened)
            if let stale = opened.scanTask {
                opened.queueFolderRefresh(.fullScan, immediately: true)
                stale.cancel()
            } else { scan(opened) }
        }
        sidebarRoots.relocate(move)
        browser.relocate(move, remapID: relocatedID)
        if movedMarks { saveTagChanges() } else { saveWorkspace() }
        browseFolderRevision += 1
    }

    func openDroppedFolders(_ leases: [FolderLease]) {
        guard !hasReviewModal else { return }
        guard !leases.isEmpty else {
            notice = "Drop a folder to open it in the Contact Sheet."
            return
        }
        openReviewFolders(leases, profile: nil, presentGrid: true)
    }

    func openReviewFolders(_ leases: [FolderLease], profile: FolderOpenProfile?, presentGrid: Bool,
                           photosByFolder: [String: [URL]] = [:]) {
        guard !isQuitting, !hasReviewModal, let first = leases.first else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in
            self?.openReviewFolders(leases, profile: profile, presentGrid: presentGrid, photosByFolder: photosByFolder)
        }) { return }
        // Opening from the picker, Finder or a drop completes the welcome
        // prompt. Cancelling a picker or opening a background tab does not.
        commandPalette = nil
        // Remember the first folder last so it leads Recents. Keep sidebar roots in drop order.
        var visited = Set([first.url])
        let additional = leases.dropFirst().compactMap { lease -> FolderReference? in
            guard visited.insert(lease.url).inserted else { return nil }
            return access.remember(lease, asRecent: true)
        }
        let reference = access.remember(first, asRecent: true)
        finderPhotosByFolder.merge(photosByFolder) { _, incoming in incoming }
        profile?.record(.authorizationFinished)
        addTab(first, reference: reference, profile: profile, reauthorizing: true)
        for root in additional { sidebarRoots.add(root) }
        if let tab = activeTab { prepareFinderSelection(in: tab) }
        if presentGrid { showGrid() }
        refreshHistory()
    }

    func addTab(_ lease: FolderLease, reference: FolderReference? = nil, profile: FolderOpenProfile? = nil, reauthorizing: Bool = false,
                activateTab: Bool = true, restoringPosition: Bool = true, recordsBrowserVisit: Bool = true,
                provisionalIngest: Bool = false) {
        let current = activeTab
        let replacesActiveLease = reauthorizing && current?.lease.url.path == lease.url.path
        let switchesFolder = activateTab && current?.lease.url.path != lease.url.path
        if switchesFolder || replacesActiveLease {
            if deferSelectionMetadataDeparture(resume: { [weak self] in
                self?.addTab(lease, reference: reference, profile: profile, reauthorizing: reauthorizing, activateTab: activateTab,
                             restoringPosition: restoringPosition, recordsBrowserVisit: recordsBrowserVisit,
                             provisionalIngest: provisionalIngest)
            }) { return }
        }
        if activateTab, !leaveSlugServer(keepingConnection: true) { return }
        if activateTab, recordsBrowserVisit { cancelSidebarFolderOpen() }
        let visit = recordsBrowserVisit ? (reference ?? folderReference(for: lease)) : nil
        if let visit { sidebarRoots.add(visit) }
        if let existing = tabs.first(where: { $0.lease.url.path == lease.url.path }) {
            attachPlannedIngestSlots(to: existing)
            if reauthorizing {
                resetArrangement(in: existing)
                existing.replaceLease(lease)
                if activateTab { folderTabs.activate(existing.id) }
                existing.isLoading = true
                cancelCustomSort(in: existing, clearResult: true)
                existing.scanRootIdentity = nil
                existing.scanDirectoryRevision = nil
                resetMetadataReadsAfterReauthorization(in: existing)
                watchFolder(in: existing)
                if let stale = existing.scanTask {
                    // The old task keeps its lease and hands scanning to the new lease when it exits.
                    existing.queueFolderRefresh(.fullScan, immediately: true)
                    stale.cancel()
                } else {
                    scan(existing)
                }
            } else if activateTab {
                activate(existing, recordsBrowserVisit: false)
            }
            if activateTab, let visit { recordExternalFolderVisit(visit) }
            if activateTab { resumeFolderBrowserContext(existing) }
            else { suspendFolderBrowserContext(existing) }
            return
        }
        let snapshot = browser.snapshot(for: lease.url)
        let session = snapshot?.session ?? reviewSessions.session(for: lease)
        let tab = ReviewTab(lease: lease, session: session, includesSubfolders: folderIncludesSubfolders(at: lease.url))
        tab.isProvisionalIngestTab = provisionalIngest
        attachPlannedIngestSlots(to: tab)
        if let snapshot { snapshot.restore(in: tab) }
        else if !restoringPosition { tab.cancelPendingReviewPosition() }
        tab.previewTargetChanged = { [weak self, weak tab] in
            guard let self, self.activeTab === tab else { return }
            self.publishPreviewTargets()
        }
        tab.folderOpenProfile = profile
        folderTabs.append(tab)
        if activateTab { folderTabs.activate(tab.id) }
        reviewSessions.observe(tab)
        watchFolder(in: tab)
        scan(tab)
        if activateTab, let visit { recordExternalFolderVisit(visit) }
        if !activateTab {
            suspendFolderBrowserContext(tab)
            trimFolderBrowserContexts()
        }
    }

    func watchFolder(in tab: ReviewTab, open: @escaping ReviewFolderWatch.Open = ReviewFolderWatch.open) {
        guard !browser.isSuspended(tab) else {
            tab.watcher = nil
            return
        }
        let lease = tab.lease
        let scopeGeneration = tab.folderScopeGeneration
        let recursive = tab.includesSubfolders
        let watch = ReviewFolderWatch()
        tab.watcher = Task { [weak self, weak tab] in
            await watch.run(lease: lease, includingSubfolders: recursive, open: open) { [weak self, weak tab] change in
                // Replacing the watch cancels this same task, including changes queued for the main actor.
                guard !Task.isCancelled, let self, let tab, tab.lease === lease,
                      tab.folderScopeGeneration == scopeGeneration else { return }
                self.scheduleRefresh(tab, change: change)
            }
            if !Task.isCancelled { tab?.watcher = nil }
        }
    }

    func reloadFolderScanScope(including subfolders: Bool, in tab: ReviewTab) {
        guard tab.includesSubfolders != subfolders else { return }
        tab.prepareSubfolderScan(including: subfolders)
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab, clearResult: true)
        tab.cancelArrangementLoad()
        tab.debounce?.cancel()
        tab.debounce = nil
        guard !tab.isDriveDisconnected else { return }
        watchFolder(in: tab)
        tab.queueFolderRefresh(.fullScan, immediately: true)
        if let stale = tab.scanTask {
            stale.cancel()
        } else {
            startFolderRefresh(tab)
        }
    }

    func activate(_ tab: ReviewTab, recordsBrowserVisit: Bool = true) {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            ReviewLatencyProfile.record(
                "folder_tab_activate", index: tab.focus.flatMap { tab.position[$0] } ?? -1,
                duration: DispatchTime.now().uptimeNanoseconds - started, count: tab.visible.count
            )
        }
        #endif
        guard tabs.contains(where: { $0 === tab }), leaveSlugServer(keepingConnection: true) else { return }
        if activeID != tab.id, deferSelectionMetadataDeparture(resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.activate(tab, recordsBrowserVisit: recordsBrowserVisit)
        }) { return }
        if recordsBrowserVisit { cancelSidebarFolderOpen() }
        folderTabs.activate(tab.id)
        resumeFolderBrowserContext(tab)
        if recordsBrowserVisit, !tab.isProvisionalIngestTab { recordExternalFolderVisit(folderReference(for: tab.lease)) }
        loadFocusedMetadata()
    }

    func close(_ tab: ReviewTab) {
        guard tab === serverReview?.tab || tabs.contains(where: { $0 === tab }) else { return }
        if deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.close(tab)
        }) { return }
        if tab === serverReview?.tab {
            leaveSlugServer(keepingConnection: true)
            return
        }
        ingestGridTabWillClose(tab)
        releaseFolderBrowserContext(tab)
    }

    func releaseFolderBrowserContext(_ tab: ReviewTab, clearsBrowserLocation: Bool = true) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        browser.release(tab)
        discardSelectionMetadata(in: tab.id)
        editorialPastes = editorialPastes.filter { $0.value.tabID != tab.id || marksStore.isWriting($0.key) }
        finishMetadataAutosaves(in: tab)
        reviewSessions.saveBeforeClosing(tab)
        tab.clearPendingFolderRefresh()
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
        tab.dateTask?.cancel()
        resetArrangement(in: tab)
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab, clearResult: true)
        tab.watcher = nil
        folderTabs.remove(at: index)
        if activeID == tab.id {
            metadataReads.clear()
            cancelSidebarFolderOpen()
            folderTabs.activate(nil)
            if clearsBrowserLocation { browser.clear() }
            loadFocusedMetadata()
        }
    }

    func toggleFavorite() {
        if let tab = activeTab {
            setFolderFavorite(!activeFolderIsFavorite, at: tab.lease.url)
        }
    }

    func refresh() {
        if let serverReview { serverReview.open(serverReview.path); return }
        if let tab = activeTab { scan(tab) }
    }

    func recheckAfterActivation() {
        for tab in tabs where !tab.isLoading && !tab.isDriveDisconnected { scheduleRefresh(tab) }
    }

    func reviewVolumeDidUnmount(at volume: URL) {
        transferWorkflow.ingestVolumes.unmounted(volume, in: self)
        invalidateBrowseFolders(on: volume)
        for tab in reviewTabs(on: volume) {
            tab.markDriveDisconnected()
            resetArrangement(in: tab)
            cancelCustomSort(in: tab, clearResult: true)
            tab.isLoading = false
            tab.scanRootIdentity = nil
            tab.scanDirectoryRevision = nil
            tab.clearPendingFolderRefresh()
            tab.scanTask?.cancel()
            tab.debounce?.cancel()
            tab.debounce = nil
            tab.watcher = nil
            tab.dateTask?.cancel()
            tab.dateTask = nil
            resetMetadataReadsAfterReauthorization(in: tab)
            if tab.id == activeID, hasUncommittedSelectionMetadata(in: tab.id) { refreshSelectionMetadata() }
        }
    }

    func reviewVolumeDidMount(at volume: URL) {
        refreshHistory(recoveringBatches: true)
        transferWorkflow.ingestVolumes.mounted(volume, in: self)
        invalidateBrowseFolders(on: volume)
        for tab in reviewTabs(on: volume) where tab.isDriveDisconnected && tab.canScanCurrentLease() && !browser.isSuspended(tab) {
            watchFolder(in: tab)
            scan(tab)
        }
    }

    private func reviewTabs(on volume: URL) -> [ReviewTab] {
        guard volume.isFileURL else { return [] }
        let path = volume.standardizedFileURL.pathComponents
        let resolved = volume.resolvingSymlinksInPath().pathComponents
        return tabs.filter { $0.lease.url.pathComponents.starts(with: path) || $0.resolvedFolderPath.starts(with: resolved) }
    }

    private func invalidateBrowseFolders(on volume: URL) {
        guard volume.isFileURL else { return }
        let path = volume.standardizedFileURL.pathComponents
        let resolved = volume.resolvingSymlinksInPath().pathComponents
        if (browseFolders + favorites + sidebarRoots.roots.map(\.reference)).contains(where: { root in
            root.url.pathComponents.starts(with: path) || root.url.resolvingSymlinksInPath().pathComponents.starts(with: resolved)
        }) {
            browseFolderRevision += 1
        }
    }

    func presentActivityDetails(in role: ReviewWindow, pane: ReviewActivityPane, returnsToAnchor: Bool = false) {
        if activityPresentation?.window != role {
            let window = reviewWindow(for: role)
            activityReturnResponder = window?.firstResponder as? NSView
            if activityReturnResponder == nil, let tab = activeTab, role == .contactSheet {
                activityReturnResponder = GridSurface.find(in: window?.contentView, for: tab)
            }
        }
        activityKeyboardDismissal = nil
        activityPresentation = ReviewActivityPresentation(window: role, pane: pane, returnsToAnchor: returnsToAnchor)
    }

    func dismissActivityDetails(_ presentation: ReviewActivityPresentation, fromKeyboard: Bool = false) {
        guard activityPresentation == presentation else { return }
        activityKeyboardDismissal = fromKeyboard ? presentation : nil
        activityPresentation = nil
    }

    func restoreActivityFocusAfterClose(_ presentation: ReviewActivityPresentation, focusAnchor: @escaping () -> Void) {
        guard activityKeyboardDismissal == presentation else { return }
        activityKeyboardDismissal = nil
        let owner = reviewWindow(for: presentation.window)
        // Wait for AppKit to hand key focus back from the popover.
        DispatchQueue.main.async { [weak self, weak owner, weak responder = activityReturnResponder] in
            guard let self, activityPresentation == nil, let owner, owner.isKeyWindow else { return }
            if presentation.returnsToAnchor {
                focusAnchor()
            } else if presentation.window == .preview, !(responder is NSTextView), !(responder is NSControl) {
                previewSession?.restoreFocus()
            } else if let responder, responder.window === owner {
                owner.makeFirstResponder(responder)
            }
        }
    }

    func dismissActivityDetailsFromKeyboard(in role: ReviewWindow) {
        guard let presentation = activityPresentation, presentation.window == role else { return }
        dismissActivityDetails(presentation, fromKeyboard: true)
    }

    func reviewWindow(for role: ReviewWindow) -> NSWindow? {
        role == .preview ? previewWindow : contactSheetWindow
    }

    func startReviewMonitoring() {
        guard !folderMonitor.isMonitoring else { return }
        monitorJobActivity()
        reviewActivity.monitor(jobLog)
        exports.inspectInterruptedExports()
        inspectInterruptedCatalogs()
        folderMonitor.start(for: self)
        windowRouter.startMonitoring()
        refreshHistory(recoveringBatches: true)
    }

    func scheduleRefresh(_ tab: ReviewTab, change: FolderEvents.Change = .fullScan, immediately: Bool = false) {
        guard !browser.isSuspended(tab), !tab.isRenaming, !tab.isDriveDisconnected, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.queueFolderRefresh(change, immediately: immediately)
        schedulePendingFolderRefresh(tab)
    }

    private func schedulePendingFolderRefresh(_ tab: ReviewTab) {
        // A verified remount can queue a scan while the canceled scan still owns the task.
        if tab.pendingImmediateRefresh {
            startFolderRefresh(tab)
            return
        }
        guard tab.scanTask == nil, tab.debounce == nil else { return }
        if case .files = tab.pendingFolderRefresh, canRefreshChangedNames(in: tab) {
            // The native file-event stream has already batched these paths.
            startFolderRefresh(tab)
            return
        }
        tab.debounce = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let tab else { return }
            tab.debounce = nil
            self.startFolderRefresh(tab)
        }
    }

    func scan(_ tab: ReviewTab) {
        guard !tab.isRenaming, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.queueFolderRefresh(.fullScan, immediately: true)
        startFolderRefresh(tab)
    }

    private func canRefreshChangedNames(in tab: ReviewTab) -> Bool {
        usesTargetedFolderRefresh && !tab.includesSubfolders && tab.scanRootIdentity != nil && tab.completedOnce
            && !tab.isLoading && tab.canReviewPhotos
    }

    private func startFolderRefresh(_ tab: ReviewTab) {
        guard !browser.isSuspended(tab), !tab.isRenaming, tabs.contains(where: { $0.id == tab.id }), let change = tab.pendingFolderRefresh else { return }
        tab.debounce?.cancel()
        tab.debounce = nil
        guard tab.scanTask == nil else { return }
        tab.clearPendingFolderRefresh()
        guard tab.canScanCurrentLease() else { return }
        let changedNames: Set<String>? = if case let .files(names) = change, canRefreshChangedNames(in: tab) { names } else { nil }
        let expectedRoot = tab.scanRootIdentity
        let recovering = !tab.canReviewPhotos
        if !tab.completedOnce {
            if tab.captures.isEmpty && !tab.isDriveDisconnected { tab.scanError = nil }
            tab.isLoading = true
        }
        let lease = tab.lease
        let scopeGeneration = tab.folderScopeGeneration
        let includesSubfolders = tab.includesSubfolders
        let profile = tab.folderOpenProfile
        let ingestGridFinalRefresh = tab.ingestGridFinalRefresh
        let observer = profile?.observeScan()
        let previousCaptures = tab.completedOnce && !recovering ? tab.scannedCaptures : nil
        tab.scanTask = Task { [weak self, weak tab, folderScanner] in
            defer {
                withExtendedLifetime(lease) {}
                if let tab {
                    if let folders = self?.windowRouter.contactSheetFocus.folderNavigation, folders.awaitingPhotos === tab {
                        folders.awaitingPhotos = nil
                    }
                    tab.scanTask = nil
                    if tab.pendingFolderRefresh != nil { self?.schedulePendingFolderRefresh(tab) }
                }
            }
            guard !Task.isCancelled else { return }
            do {
                if observer != nil { profile?.record(.scanConsumerStarted) }
                let results = if let changedNames {
                    PhotoLibrary.scan(lease.url, previousCaptures: previousCaptures, observe: observer,
                                      changedNames: changedNames, expectedRoot: expectedRoot)
                } else if includesSubfolders {
                    PhotoLibrary.scan(lease.url, previousCaptures: previousCaptures, includingSubfolders: true,
                                      observe: observer)
                } else {
                    folderScanner(lease.url, previousCaptures, observer)
                }
                for try await result in results {
                    guard !Task.isCancelled, let self, let tab, tab.lease === lease,
                          tab.folderScopeGeneration == scopeGeneration else { return }
                    guard result.isComplete || (!recovering && !tab.completedOnce) else { continue }
                    guard tab.canScanCurrentLease() else {
                        tab.isLoading = false
                        return
                    }
                    if recovering && result.isUnchanged { continue }
                    let held = recovering || result.isUnchanged ? nil : retainingStagedMetadataFile(in: result.captures, for: tab)
                    let reviewable = reviewableIngestCaptures(held ?? result.captures, in: tab)
                    let captures = reviewable ?? held ?? result.captures
                    let changed = if tab.hasVerifiedChanges || (!tab.pendingTrashIDs.isEmpty && !tab.pendingTrashIDs.isSubset(of: pendingTrashCaptureIDs)) { true }
                    else if reviewable != nil || held != nil {
                        !tab.completedOnce || captures != tab.scannedCaptures
                    } else {
                        !result.isUnchanged
                    }
                    if observer != nil, !captures.isEmpty {
                        profile?.record(.firstBatch, count: captures.count)
                    }
                    let completedReauthorization = result.isComplete && tab.completedOnce && tab.isLoading
                    if result.isComplete, tab.scanRootIdentity != result.rootIdentity, tab.arrangementFolder != nil {
                        resetArrangement(in: tab)
                    }
                    if result.isComplete, tab.isLoading { tab.isLoading = false }
                    let matches = changed ? tab.reviewMatches(
                        in: captures, published: result.isComplete && !tab.completedOnce ? reviewUndoHistory.publishedReviewImages : [:]
                    ) : PhotoLibrary.ReviewMatches()
                    let regrouped = matches.moves
                    // Finish accepted saves under their original IDs before a new sibling can reuse one.
                    if let write = regrouped.lazy.compactMap({ from, photo in
                        self.metadataSaves.write(for: from) ?? self.metadataSaves.write(for: photo.id)
                    }).first {
                        await write.value
                        if !Task.isCancelled, tab.lease === lease {
                            tab.queueFolderRefresh(.fullScan, immediately: true)
                        }
                        return
                    }
                    let movedMarks = try followRegroupedPhotos(regrouped, in: tab)
                    if changed, let marks = tab.replaceCaptures(
                        captures, complete: result.isComplete, marks: marksStore.localSnapshot,
                        ratings: tab.usesRatings ? ratings : [:], labels: tab.usesColors ? reviewLabels : [:],
                        reviewMarks: marksStore.displaySnapshot,
                        matches: matches, pendingTrash: transferWorkflow.pendingTrash
                    ) {
                        marksStore.replaceLocalMarks(marks)
                        updateVisible(in: tab)
                        saveWorkspace()
                    }
                    if movedMarks { saveTagChanges() }
                    else if !regrouped.isEmpty { saveWorkspace() }
                    if tab.focus == nil, !tab.isRestoringReviewPosition, !captures.isEmpty {
                        tab.focus = tab.visible.first?.id
                    }
                    if result.isComplete {
                        tab.completeIngestGridRefresh(ingestGridFinalRefresh)
                        tab.publishedFolderScopeGeneration = scopeGeneration
                        tab.scanError = nil
                        tab.markDriveConnected()
                        folderReconnectProblems[lease.url.path] = nil
                        tab.scanRootIdentity = result.rootIdentity
                        if includesSubfolders { tab.scanDirectoryRevision = nil }
                        else if let revision = result.directoryRevision { tab.scanDirectoryRevision = revision }
                        if completedReauthorization, !changed { tab.layoutGeneration += 1 }
                        if changed, tab.sort == .captured { loadCaptureDates(tab) }
                        if changed || completedReauthorization { synchronizeCustomSort(in: tab) }
                        if changed || completedReauthorization {
                            if tab.usesFolderReviewMarks { loadAllReviewMarks(tab) }
                        }
                        synchronizeArrangement(in: tab)
                        finishFinderSelection(in: tab)
                    }
                    let restored = resolveReviewPosition(in: tab)
                    focusOpenedFolderIfReady(tab)
                    if tab.id == activeID, result.isComplete || restored { loadFocusedMetadata() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let tab, tab.lease === lease, tab.folderScopeGeneration == scopeGeneration else { return }
                let failure = error as NSError
                if includesSubfolders, tab.pendingFolderRefresh != nil, failure.domain == NSPOSIXErrorDomain,
                   failure.code == Int(POSIXErrorCode.ESTALE.rawValue) {
                    // A queued refresh will inspect the changed tree. Keep the last complete listing meanwhile.
                    return
                }
                tab.isLoading = false
                tab.scanError = error.localizedDescription
                tab.pendingFinderPhotos = []
                tab.completeIngestGridRefresh(ingestGridFinalRefresh)
            }
        }
    }

    func followRegroupedPhotos(_ changes: [String: PhotoCapture], in tab: ReviewTab? = nil, rename: PhotoFileSelection? = nil) throws -> Bool {
        guard !changes.isEmpty else { return false }
        // A tab can see an Ingest arrival before its receipt, or a parent
        // folder before a child. Move shared state just once for that revision.
        let pending = changes.filter { _, photo in
            !tabs.contains { $0 !== tab && $0.reviewPhotos[photo.id]?.primary == photo.primary }
        }
        func original(_ id: String) -> PhotoCapture? {
            if let tab { return tab.reviewPhotos[id] }
            return tabs.lazy.compactMap { $0.reviewPhotos[id] }.first
        }
        // A paste or write belongs to its reviewed sidecar. Only unsent text
        // can stay with the same primary when another photo takes that sidecar.
        func protectEdit(_ id: String, keeping primary: PhotoFile? = nil) throws {
            let draft = draftStore.draft(for: id)
            if hasPendingEditorialPaste(for: id) || marksStore.hasFailedWrite(for: id)
                || metadataSaves.interruptedSidecars[id] != nil || (draft?.isDirty == true && draft?.source != primary) {
                throw XMPStoreError.sourceChanged
            }
        }
        let renamed = Set(rename?.captures.map(\.id) ?? [])
        let moves = pending.filter { renamed.contains($0.key) }
        var regrouped: [String: PhotoCapture] = [:]
        var changedSidecars: [String] = []
        for (id, photo) in pending {
            if pending[photo.id] == nil { try protectEdit(photo.id) }
            guard moves[id] == nil else { continue }
            let previous = original(id)
            if previous?.primary == photo.primary { regrouped[id] = photo }
            if previous?.reviewSidecar != photo.reviewSidecar {
                try protectEdit(id, keeping: regrouped[id]?.primary)
                changedSidecars.append(id)
            }
        }
        // Validate the whole set before canceling timers or moving drafts.
        for id in changedSidecars { cancelMetadataAutosave(for: id) }
        for id in pending.keys where moves[id] == nil && regrouped[id] == nil { setMetadataDraft(nil, for: id) }
        draftStore.followPhotos(pending, renamed: renamed)
        let movedMarks = moveReviewValues(pending.keys, scanned: pending) { pending[$0]?.id }
        reviewUndoHistory.followRegroupedPhotos(pending)
        if let rename, !moves.isEmpty {
            metadataSaves.followRename(moves, from: rename, marks: marksStore)
            exports.followRename(moves, from: rename)
            transferWorkflow.pendingDrop?.followRename(moves, from: rename)
            copyDraft?.selection?.followRename(moves, from: rename)
            printLayout.selection?.inputs.followRename(moves, from: rename)
            presentedRenameDraft?.selection?.followRename(moves, from: rename)
            for (id, photo) in moves {
                if let paste = editorialPastes.removeValue(forKey: id) {
                    paste.capture = photo
                    editorialPastes[photo.id] = paste
                }
            }
        }
        for (id, photo) in regrouped {
            advanceHandoffPhoto(id) { $0.primary == photo.primary ? $0.followingGrouping(of: photo) : $0 }
            if let paste = editorialPastes[id], paste.capture.primary == photo.primary {
                editorialPastes[id] = nil
                paste.capture = photo
                editorialPastes[photo.id] = paste
            }
            metadataSaves.followPhoto(from: id, to: photo)
            if marksStore.hasFailedWrite(for: id) {
                let entry = marksStore.entry(for: id)
                marksStore.entry(for: photo.id).failedWrites = entry.failedWrites
                entry.failedWrites.removeAll()
                marksStore.setError(marksStore.removeError(for: id), for: photo.id)
            }
        }
        // A stored selection or pin can outlive its tab. Remap it at the
        // same time, before a new photo can claim a vacated stem.
        func mapping(_ updates: [String: PhotoCapture]) -> (String) -> String? {
            let destinations = Set(updates.values.map(\.id))
            return { id in updates[id]?.id ?? (destinations.contains(id) ? nil : id) }
        }
        let mapped = mapping(pending)
        var roots: [String: [String]] = [:]
        func savedID(_ path: String, _ id: String) -> String? {
            if let photo = pending[id], photo.directory.path != path {
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                let root = roots[path] ?? reviewDirectory(for: folder).pathComponents
                roots[path] = root
                guard Self.includesDirectory(photo.directory.pathComponents, under: root,
                                             includingSubfolders: folderIncludesSubfolders(at: folder)) else { return nil }
            }
            return mapped(id)
        }
        if !pending.isEmpty {
            reviewSessions.relocate(verified: pending, captureID: savedID)
            browser.remapReviews(verified: pending, captureID: savedID)
        }
        for context in tabs {
            let relevant = changes.filter { id, photo in
                guard let old = context.reviewPhotos[id] else { return context.isRestoring(id, as: photo) }
                if pending[id] == nil { return old.primary == photo.primary }
                return tab == nil || old.primary == original(id)?.primary
            }
            guard !relevant.isEmpty else { continue }
            let translate = mapping(relevant)
            selectionMetadataState.followRegroupedPhotos(relevant, in: context, renamed: renamed, mapping: translate)
            context.followPhotos(translate)
            if context !== tab { context.followVerifiedChanges(relevant) }
        }
        return movedMarks
    }

    func changeFilters() {
        guard let tab = activeTab else { return }
        if tab.isRemote {
            updateVisible(in: tab)
            loadFocusedMetadata()
            return
        }
        let interruptedRestore = tab.cancelPendingReviewPosition()
        synchronizeArrangement(in: tab)
        synchronizeCustomSort(in: tab, updatesVisible: false)
        if tab.sort == .captured {
            if tab.dateTask == nil { loadCaptureDates(tab) }
        } else if let dateTask = tab.dateTask {
            dateTask.cancel()
            tab.dateTask = nil
        }
        if tab.usesFolderReviewMarks {
            loadAllReviewMarks(tab)
        } else if tab.metadataLoading {
            cancelAllReviewMarks(in: tab)
        }
        updateVisible(in: tab, focusFirstVisibleIfNeeded: interruptedRestore)
        loadFocusedMetadata()
    }

    func applyReviewFilter(_ command: ReviewFilterCommand, isolate: Bool = false) {
        applyReviewFilters([command], operation: isolate ? .toggleIsolation : .toggle)
    }

    // A single pointer update can cross several cells. Recompute the photo list only once.
    func applyReviewFilters(_ commands: [ReviewFilterCommand], operation: ReviewFilterCommand.Operation) {
        guard let tab = activeTab, tab.canReviewPhotos, !isQuitting, !hasReviewModal else { return }
        var scope = tab.scope
        var ratings = tab.enabledRatings
        var colors = tab.enabledColors
        for command in commands {
            switch command {
            case .scope(let next):
                scope = next
            case .rating(let rating):
                guard ReviewTab.allRatings.contains(rating) else { return }
                ratings = operation.selection(for: rating, current: ratings, all: ReviewTab.allRatings)
            case .label(let label):
                colors = operation.selection(for: label, current: colors, all: ReviewTab.allColors)
            case .allRatings:
                ratings = ReviewTab.allRatings
            case .allColors:
                colors = ReviewTab.allColors
            }
        }
        guard scope != tab.scope || ratings != tab.enabledRatings || colors != tab.enabledColors else { return }
        if deferSelectionMetadataDeparture(
            when: selectionMetadataScopeChanges(in: tab, scope: scope, ratings: ratings, colors: colors),
            resume: { [weak self, weak tab] in
                guard let self, let tab, self.activeTab === tab else { return }
                self.applyReviewFilters(commands, operation: operation)
            }
        ) { return }
        tab.scope = scope
        tab.enabledRatings = ratings
        tab.enabledColors = colors
        changeFilters()
    }

    func clearReviewFilters(in tab: ReviewTab) {
        guard tab.id == activeID, tab.filterSummary != nil else { return }
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(
            in: tab, scope: .all, ratings: ReviewTab.allRatings, colors: ReviewTab.allColors, filenameQuery: ""
        ), resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.clearReviewFilters(in: tab)
        }) { return }
        let closedFind = tab.showsFilenameFind
        resetReviewFilters(in: tab)
        if closedFind { revealRetainedFindSelection(in: tab) }
    }

    // Finder supplies its own selection and reveal target after resetting the filters.
    func resetReviewFilters(in tab: ReviewTab) {
        tab.scope = .all
        tab.enabledRatings = ReviewTab.allRatings
        tab.enabledColors = ReviewTab.allColors
        tab.filenameQuery = ""
        tab.showsFilenameFind = false
        changeFilters()
    }

    func closeFilenameFind(in tab: ReviewTab) {
        guard tab.id == activeID, tab.showsFilenameFind else { return }
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, filenameQuery: ""),
                                           resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.closeFilenameFind(in: tab)
        }) { return }
        tab.showsFilenameFind = false
        setFilenameQuery("", in: tab)
        revealRetainedFindSelection(in: tab)
    }

    private func revealRetainedFindSelection(in tab: ReviewTab) {
        let selectedCandidate: (PhotoCapture) -> Bool = {
            tab.selection.contains($0.id) && tab.isCandidate($0, in: tab.mode)
        }
        let target = tab.focused.flatMap { selectedCandidate($0) ? $0 : nil }
            ?? tab.visible.first(where: selectedCandidate)
        guard let target else { return }
        tab.focus = target.id
        tab.contactSheetReveal = ContactSheetRevealRequest(captureID: target.id)
        loadFocusedMetadata()
    }

    func setFilenameQuery(_ query: String, in tab: ReviewTab) {
        guard tab.id == activeID, tab.filenameQuery != query else { return }
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, filenameQuery: query),
                                           resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.setFilenameQuery(query, in: tab)
        }) { return }
        tab.filenameQuery = query
        let interruptedRestore = tab.cancelPendingReviewPosition()
        let isFinding = tab.hasFilenameQuery
        updateVisible(in: tab, focusFirstVisibleIfNeeded: interruptedRestore || isFinding)
        loadFocusedMetadata()
    }

    @concurrent nonisolated private static func captureDates(
        for captures: [PhotoCapture], lease: FolderLease
    ) async -> [String: Date] {
        defer { withExtendedLifetime(lease) {} }
        return await PhotoLibrary.captureDatesConcurrently(for: captures, usesFileCreationFallback: true)
    }

    private func loadCaptureDates(_ tab: ReviewTab) {
        let new = tab.captures.filter { tab.datedRevisions[$0.id] != $0.primary.revision }
        guard !new.isEmpty else { return }
        tab.dateTask?.cancel()
        let lease = tab.lease
        tab.dateTask = Task(priority: .utility) { [weak self, weak tab] in
            let dates = await Self.captureDates(for: new, lease: lease)
            guard !Task.isCancelled, let self, let tab else { return }
            tab.dateTask = nil
            let previousFocus = tab.focus
            tab.dates.merge(dates) { _, latest in latest }
            for photo in new { tab.datedRevisions[photo.id] = photo.primary.revision }
            updateVisible(in: tab)
            resolveReviewPosition(in: tab)
            if tab.id == activeID, tab.focus != previousFocus { loadFocusedMetadata() }
        }
    }

    @discardableResult
    func resolveReviewPosition(in tab: ReviewTab) -> Bool {
        guard tab.isRestoringReviewPosition,
              tab.publishedFolderScopeGeneration == tab.folderScopeGeneration else { return false }
        if tab.sort == .arrangement, tab.arrangementLoading { return false }
        // The progressive batch is a filename prefix. Other orders may move its items after the full scan.
        if tab.reverse || tab.sort != .filename || tab.hasRatingFilter || tab.hasColorFilter || tab.scope.filtersByTag {
            guard tab.completedOnce, !tab.metadataLoading, tab.dateTask == nil, !tab.customSortPending else { return false }
        }
        return tab.resolveReviewPosition(canFallback: tab.completedOnce)
    }

    func select(_ id: String, modifiers: NSEvent.ModifierFlags = [], surfaceMode: ReviewMode? = nil,
                afterSelection: (@MainActor () -> Void)? = nil) {
        if surfaceMode == .survey {
            chooseSurvey(id, modifiers: modifiers, afterSelection: afterSelection)
            return
        }
        guard let tab = activeTab, tab.canReviewPhotos, tab.position[id] != nil, let capture = tab.byID[id] else { return }
        let canFocus = tab.isCandidateID(id, in: surfaceMode ?? tab.mode)
        let gesture = ReviewTab.SelectionGesture(modifiers: modifiers)
        guard canFocus || gesture != .replace else { return }
        if deferPhotoCommand(retaining: [capture], in: tab,
                             when: afterSelection != nil || selectionLeavesEdit(
            in: tab, mode: surfaceMode ?? tab.mode,
            selecting: tab.selectionAfterChoosing(id, gesture: gesture),
            focus: canFocus ? capture : tab.focused
        ), resume: { [weak self] photos in
            self?.select(photos[0].id, modifiers: modifiers, surfaceMode: surfaceMode, afterSelection: afterSelection)
        }) { return }
        tab.choose(id, gesture: gesture, focusTarget: canFocus)
        if tab.scope == .selected {
            updateVisible(in: tab, surfaceMode: surfaceMode)
        }
        loadFocusedMetadata()
        afterSelection?()
    }

    func toggleFocusedSelection(_ id: String, in tab: ReviewTab, mode: ReviewMode) {
        guard activeTab === tab, tab.thumbnailFocus(in: mode) == id, let capture = tab.byID[id] else { return }
        if deferPhotoCommand(retaining: [capture], in: tab, when: selectionLeavesEdit(
            in: tab, mode: mode, selecting: tab.selectionAfterChoosing(id, in: mode, gesture: .toggle), focus: capture
        ), resume: { [weak self, weak tab] photos in
            if let tab { self?.toggleFocusedSelection(photos[0].id, in: tab, mode: mode) }
        }) { return }
        tab.choose(id, in: mode, gesture: .toggle)
        if tab.scope == .selected {
            updateVisible(in: tab, surfaceMode: mode)
        }
        loadFocusedMetadata()
    }

    /// AppKit accessibility clients can replace a selection without a mouse or key event.
    func applySheetSelection(_ ids: Set<String>, in tab: ReviewTab) {
        guard activeTab === tab, tab.canReviewPhotos, ids.allSatisfy({ tab.position[$0] != nil }) else { return }
        if ids.isEmpty {
            clearSelection(surfaceMode: .grid, keepingFocus: true)
            return
        }
        let selection = tab.selection.subtracting(tab.visibleSelectionIDs).union(ids)
        let added = ids.subtracting(tab.selection)
        let target = tab.visible.first { added.contains($0.id) }?.id
            ?? tab.focus.flatMap { ids.contains($0) ? $0 : nil }
            ?? tab.visible.first { ids.contains($0.id) }?.id
        if deferPhotoCommand(retaining: ids.compactMap { tab.byID[$0] }, in: tab,
                             when: selectionLeavesEdit(in: tab, mode: .grid, selecting: selection, focus: target.flatMap { tab.byID[$0] }),
                             resume: { [weak self, weak tab] photos in
            if let tab { self?.applySheetSelection(Set(photos.map(\.id)), in: tab) }
        }) { return }
        tab.cancelPendingReviewPosition()
        tab.selection = selection
        tab.anchor = target
        tab.focus = target
        if tab.scope == .selected { changeFilters() }
        loadFocusedMetadata()
    }

    func clearSelection(surfaceMode: ReviewMode? = nil, keepingFocus: Bool = false, removing ids: Set<String>? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        let mode = surfaceMode ?? tab.mode
        let targets = ids ?? tab.selectedIDs(in: mode)
        if deferPhotoCommand(retaining: targets.compactMap { tab.byID[$0] }, in: tab,
                             when: selectionLeavesEdit(in: tab, mode: mode, selecting: tab.selection.subtracting(targets),
                                                       focus: keepingFocus || mode != .grid ? tab.focused(in: mode) : nil),
                             resume: { [weak self, weak tab, selection = tab.selection, anchor = tab.anchor] photos in
            guard let tab, tab.selection == selection, tab.anchor == anchor, photos.count == targets.count else { return }
            self?.clearSelection(surfaceMode: mode, keepingFocus: keepingFocus, removing: Set(photos.map(\.id)))
        }) { return }
        tab.cancelPendingReviewPosition()
        tab.removeFromSelection(targets, clearingAnchorIn: mode)
        if mode == .grid {
            if !keepingFocus { tab.focus = nil }
            else if tab.scope == .selected { tab.holdFocusedFrame() }
        }
        if tab.scope == .selected {
            updateVisible(in: tab, surfaceMode: surfaceMode)
        }
        loadFocusedMetadata()
    }

    func selectAll(surfaceMode: ReviewMode? = nil) {
        reviewCommandAction(.selectAllPhotos, surfaceMode: surfaceMode ?? activeReviewMode).perform()
    }

    func selectAll(_ photos: [PhotoCapture], in tab: ReviewTab, surfaceMode: ReviewMode) {
        let survey = surfaceMode == .survey
        guard activeTab === tab, tab.canReviewPhotos, tab.usesThumbnailSelection(in: surfaceMode),
              !survey || tab.mode == .survey else { return }
        let positions = tab.positions(in: surfaceMode)
        guard photos.allSatisfy({ positions[$0.id] != nil && tab.byID[$0.id] == $0 }) else { return }
        let selection = tab.selection.subtracting(tab.selectedIDs(in: surfaceMode)).union(photos.lazy.map(\.id))
        if deferPhotoCommand(retaining: photos, in: tab,
                             when: selectionLeavesEdit(in: tab, mode: surfaceMode, selecting: selection, focus: tab.focused(in: surfaceMode)),
                             resume: { [weak self, weak tab] current in
            if let tab { self?.selectAll(current, in: tab, surfaceMode: surfaceMode) }
        }) { return }
        tab.cancelPendingReviewPosition()
        tab.selection = selection
        if survey, tab.scope == .selected { changeFilters() }
        loadFocusedMetadata()
    }

    func moveFocus(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        let mode = surfaceMode ?? tab.mode
        guard let target = tab.navigationTarget(by: delta, surfaceMode: mode, allowsCurrent: extend) else { return }
        browsePhoto(target.id, in: tab, mode: mode, extend: extend)
    }

    /// A save can affect the sort order. Keep the photo requested at the keystroke.
    func browsePhoto(_ id: String, in tab: ReviewTab, mode: ReviewMode, extend: Bool = false) {
        guard activeTab === tab, tab.canReviewPhotos, let capture = tab.byID[id] else { return }
        let selecting = extend && tab.usesThumbnailSelection(in: mode)
        if deferPhotoCommand(retaining: [capture], in: tab,
                             when: selecting ? selectionLeavesEdit(
                                in: tab, mode: mode, selecting: tab.selectionAfterChoosing(id, in: mode, gesture: .shiftArrow),
                                focus: capture
                             ) : tab.browsingLeavesEdit(in: mode, movingTo: id),
                             resume: { [weak self, weak tab] photos in
            if let tab { self?.browsePhoto(photos[0].id, in: tab, mode: mode, extend: extend) }
        }) { return }
        if selecting {
            tab.choose(id, in: mode, gesture: .shiftArrow)
            if mode == .survey, tab.scope == .selected { changeFilters() }
        } else {
            tab.inspect(id, in: mode)
        }
        loadFocusedMetadata()
    }

    func showGrid() {
        if deferSelectionMetadataDeparture(when: keyReviewWindow == .preview || activeReviewMode != .grid,
                                           resume: { [weak self] in self?.showGrid() }) { return }
        if let presentReviewWindow { presentReviewWindow(.contactSheet) }
        else { activeTab?.mode = .grid }
    }

    func closePreview() {
        if deferReviewWindowClose(.preview, resume: { [weak self] in self?.closePreview() }) { return }
        if let previewWindow {
            let needsContactSheet = contactSheetWindow?.isVisible != true
            if let dismissPreviewWindow { dismissPreviewWindow() }
            else { previewWindow.performClose(nil) }
            if needsContactSheet { showGrid() }
            return
        }
        dismissPreviewWindow?()
        finishPreviewClose(revealInContactSheet: !isQuitting)
    }

    private func finishPreviewClose(revealInContactSheet: Bool) {
        surveyPresentation.leaveSurvey()
        surveyHasFocus = false
        let lastPresented = lastPresentedPreviewTarget
        lastPresentedPreviewTarget = nil
        previewSession?.cancelInteractions()
        previewPresentation.reset()
        previewMarkNotice = nil
        if let tab = activeTab {
            let wasSurvey = tab.mode == .survey
            restoreSurvey()
            tab.mode = .grid
            let presentedCapture = lastPresented.flatMap { $0.captureIfVisible(in: tab) }
            if !wasSurvey, revealInContactSheet, tab.canReviewPhotos, pendingMetadataEdit(.editor, in: tab.id) == nil,
               let capture = presentedCapture ?? tab.focused ?? tab.visibleSelectionOrFirst {
                if tab.focus != capture.id {
                    tab.cancelPendingReviewPosition()
                    tab.inspect(capture.id)
                    loadFocusedMetadata()
                }
                tab.contactSheetReveal = ContactSheetRevealRequest(captureID: capture.id)
            }
        }
        if revealInContactSheet { showGrid() }
    }

    func reviewWindowDidBecomeKey(_ window: NSWindow) {
        if window === previewWindow || window === contactSheetWindow {
            // A click or macOS window switch can bypass the review commands entirely.
            let previous: ReviewWindow = surveyHasFocus ? .preview : .contactSheet
            if !isQuitting, !hasReviewModal, let source = windowRouter.window(for: previous),
               source !== window, source.isVisible,
               deferSelectionMetadataDeparture(window: previous, resume: { [weak window] in
                   window?.makeKeyAndOrderFront(nil)
               }) {
                source.makeKeyAndOrderFront(nil)
                return
            }
            surveyHasFocus = window === previewWindow
            if activeTab?.mode == .survey { surveyPresentation.updateSystemBars(for: window) }
            loadFocusedMetadata()
        }
        if transferReconnectRequest != nil { transferReconnectKeyRevision += 1 }
    }

    func reviewWindowDidClose(_ role: ReviewWindow) {
        if folderActionPrompt?.window == role { folderActionPrompt = nil }
        switch role {
        case .contactSheet: windowRouter.register(nil, as: .contactSheet)
        case .preview:
            windowRouter.register(nil, as: .preview)
            finishPreviewClose(revealInContactSheet: !isQuitting && contactSheetWindow != nil)
        }
    }

    func findFilename() {
        guard let tab = activeTab, tab.canReviewPhotos, let window = NSApp?.keyWindow,
              permitsReviewCommands(in: window) else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.findFilename() }) { return }
        if keyReviewWindow == .preview { showGrid() }
        tab.showsFilenameFind = true
        filenameFindRequest = UUID()
    }

    func openPreview() {
        guard let tab = activeTab, tab.canReviewPhotos, let capture = tab.focused else { return }
        presentOnePhoto(capture, in: tab)
    }

    func showPreview() {
        if previewWindow != nil {
            if deferSelectionMetadataDeparture(when: keyReviewWindow != .preview,
                                               resume: { [weak self] in self?.showPreview() }) { return }
            presentReviewWindow?(.preview)
        } else {
            openPreview()
        }
    }

    func presentOnePhoto(_ capture: PhotoCapture, in tab: ReviewTab) {
        let id = capture.id
        let pinned = tab.mode == .compare && tab.reference == id
        guard activeTab === tab, tab.canReviewPhotos, tab.position[id] != nil || pinned,
              tab.byID[id] == capture else { return }
        if deferPhotoCommand(retaining: [capture], in: tab, resume: { [weak self, weak tab] photos in
            if let tab { self?.presentOnePhoto(photos[0], in: tab) }
        }) { return }
        restoreSurvey()
        tab.cancelPendingReviewPosition()
        if tab.position[id] == nil {
            // Keep a displayed Compare reference accessible until the next
            // navigation, without clearing the photographer's filters.
            tab.focus = id
            tab.holdFocusedFrame()
            updateVisible(in: tab, surfaceMode: .preview)
        } else { tab.inspect(id) }
        tab.mode = .preview
        loadFocusedMetadata()
        presentReviewWindow?(.preview)
    }

    func setPreviewLayout(_ layout: ReviewPreviewLayout, from window: ReviewWindow = .preview) {
        guard layout == .single else {
            comparisonAction(layout, from: window).perform()
            return
        }
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if deferSelectionMetadataDeparture(in: tab.id, when: tab.mode != .preview, resume: { [weak self, weak tab] in
            guard self?.activeTab === tab else { return }
            self?.setPreviewLayout(.single)
        }) { return }
        restoreSurvey()
        tab.mode = .preview
        if tab.focused == nil, let frame = tab.visibleSelectionOrFirst {
            tab.cancelPendingReviewPosition()
            tab.inspect(frame.id)
            loadFocusedMetadata()
        }
    }

    func showComparison(reference: PhotoCapture, candidate: PhotoCapture, in tab: ReviewTab,
                        layout: ReviewPreviewLayout, from window: ReviewWindow) {
        guard activeTab === tab, tab.canReviewPhotos, tab.byID[reference.id] == reference,
              tab.byID[candidate.id] == candidate, tab.position[candidate.id] != nil else { return }
        if deferPhotoCommand(retaining: [reference, candidate], in: tab, window: window, resume: { [weak self, weak tab] photos in
            guard let tab else { return }
            self?.showComparison(reference: photos[0], candidate: photos[1], in: tab, layout: layout, from: window)
        }) { return }
        restoreSurvey()
        tab.cancelPendingReviewPosition()
        tab.reference = reference.id
        tab.inspect(candidate.id)
        tab.comparisonIsVertical = layout == .vertical
        tab.mode = .compare
        loadFocusedMetadata()
        if window == .contactSheet { presentReviewWindow?(.preview) }
    }

    @ObservationIgnored private var pendingContactSheetThumbnailSize: Double?
    @ObservationIgnored private var pendingContactSheetThumbnailCommit: Task<Void, Never>?

    private var activeContactSheetGrid: GridController? {
        activeTab.flatMap { GridSurface.find(in: contactSheetWindow?.contentView, for: $0)?.owner }
    }

    var contactSheetZoomSize: Double {
        activeContactSheetGrid?.liveZoomSize ?? pendingContactSheetThumbnailSize ?? preferences.thumbnailSize
    }

    func adjustContactSheetZoom(by steps: Int) {
        if activeContactSheetGrid?.zoomThumbnailsFromKeyboard(by: steps) == true { return }
        commitContactSheetThumbnailSize(ContactSheetZoomSizing.keyboardSize(from: contactSheetZoomSize, by: steps))
    }

    func setContactSheetThumbnailSize(_ size: Double) {
        let previous = contactSheetZoomSize
        let changedPreference = preferences.thumbnailSize != size
        activeContactSheetGrid?.prepareFocusForZoom(to: size)
        commitContactSheetThumbnailSize(size)
        if !changedPreference, previous != size, let tab = activeTab {
            activeContactSheetGrid?.update(generation: tab.layoutGeneration,
                                           revealRequest: tab.contactSheetReveal,
                                           ingestPresentation: tab.ingestGridPresentation)
        }
    }

    func commitContactSheetThumbnailSize(_ size: Double) {
        pendingContactSheetThumbnailCommit?.cancel()
        pendingContactSheetThumbnailCommit = nil
        pendingContactSheetThumbnailSize = nil
        guard preferences.thumbnailSize != size else { return }
        preferences.thumbnailSize = size
        savePreferences()
    }

    func deferContactSheetThumbnailSizeCommit(_ size: Double) {
        pendingContactSheetThumbnailCommit?.cancel()
        pendingContactSheetThumbnailSize = size
        pendingContactSheetThumbnailCommit = Task { [weak self] in
            guard let self, !Task.isCancelled, let pending = pendingContactSheetThumbnailSize else { return }
            pendingContactSheetThumbnailCommit = nil
            pendingContactSheetThumbnailSize = nil
            guard activeContactSheetGrid?.liveZoomSize == nil else { return }
            commitContactSheetThumbnailSize(pending)
        }
    }

    func updateVisible(in tab: ReviewTab, afterMark: MarkAdvance? = nil, surfaceMode: ReviewMode? = nil,
                       focusFirstVisibleIfNeeded: Bool = false) {
        if tab.isRemote, let server = serverReview, server.tab === tab {
            if server.pending == nil { synchronizeArrangement(in: tab) }
            server.synchronizeCaptureDates()
        }
        if tab.isRemote, tab.sort == .custom || tab.customSortRequest != nil {
            synchronizeCustomSort(in: tab, updatesVisible: false)
        }
        tab.updateVisible(marks: marksStore.displaySnapshot, ratings: tab.usesRatings ? ratings : [:],
                          labels: tab.usesColors ? reviewLabels : [:], afterMark: afterMark,
                          surfaceMode: surfaceMode, focusFirstVisibleIfNeeded: focusFirstVisibleIfNeeded)
        if tab === serverReview?.tab { serverReview?.requestFields() }
    }

    func updateAfterMark(in tab: ReviewTab, refresh: Bool, advance: MarkAdvance?, surfaceMode: ReviewMode? = nil,
                         willHide: Bool = false) {
        let mode = surfaceMode ?? tab.mode
        let inspecting = tab.id == activeID && !tab.usesThumbnailSelection(in: mode)
        let shouldAdvance = preferences.autoAdvance && inspecting
        let movement: MarkAdvance?
        if shouldAdvance {
            movement = advance
        } else {
            movement = refresh && advance != nil ? .removedSelection : nil
        }
        // The Light Table has its own order, independent of sheet filters.
        let next = mode == .survey && movement == .focusedFrame ? tab.navigationTarget(by: 1, surfaceMode: mode) : nil
        if refresh {
            updateVisible(in: tab, afterMark: mode == .survey && movement == .focusedFrame ? nil : movement, surfaceMode: mode)
            if let next { tab.inspect(next.id, in: .survey) }
        } else if movement == .focusedFrame {
            let step = willHide && tab.navigationTarget(by: 1, surfaceMode: mode) == nil ? -1 : 1
            tab.advance(by: step, surfaceMode: mode)
        }
        if tab.id == activeID { loadFocusedMetadata() }
    }

    func setPicked(_ picked: Bool, for captures: [PhotoCapture], in tab: ReviewTab,
                   surfaceMode: ReviewMode?, clearingFolder: Bool = false) {
        registerReviewMark(.tag(picked), for: captures, in: tab, mode: surfaceMode ?? tab.mode, clearingFolder: clearingFolder)
    }

    func refreshTagProjection(in tab: ReviewTab, surfaceMode: ReviewMode? = nil, advance: MarkAdvance? = nil) {
        let refresh = tab.scope.filtersByTag || tab.mode == .survey
        if refresh || advance != nil {
            updateAfterMark(in: tab, refresh: refresh || tab.scope == .selected, advance: advance, surfaceMode: surfaceMode)
        }
        synchronizeCustomSort(in: tab, forceRefresh: true)
    }

    func handleKey(_ event: NSEvent, verticalGridStep: Int? = nil, surfaceMode: ReviewMode) -> Bool {
        #if FRAME_REVIEW_UI_TEST_HOST
        ReviewUITestInputRecorder.record(event)
        #endif
        guard let window = NSApp.keyWindow,
              (event.window ?? window) === window,
              permitsReviewShortcuts(in: window, surfaceMode: surfaceMode)
        else { return false }
        return handleReviewShortcut(event, verticalGridStep: verticalGridStep, surfaceMode: surfaceMode)
    }

    func permitsReviewShortcuts(in window: NSWindow, surfaceMode: ReviewMode) -> Bool {
        let owningWindow = windowRouter.window(for: surfaceMode.window)
        return commandPalette?.window != surfaceMode.window && window === owningWindow && permitsReviewInteraction(in: window)
            && !(window.firstResponder is NSTextView) && !(window.firstResponder is NSControl)
    }

    func handleReviewShortcut(_ event: NSEvent, verticalGridStep: Int? = nil, surfaceMode: ReviewMode) -> Bool {
        guard let chord = ShortcutChord(event: event) else { return false }
        let role = surfaceMode.window
        let window = role == .contactSheet ? contactSheetWindow : previewWindow
        let owner = window.flatMap { focusCoordinator(for: role).actualTarget(in: $0) }
        let surface: ReviewKeySurface = switch owner {
        case .folders: .folders
        case .find: .find
        case .toolbar: .toolbar
        case .metadata: .metadata
        case .filmstrip: .filmstrip
        default: surfaceMode == .grid ? .grid : .canvas
        }
        return routeReviewKey(ReviewKeyEvent(chord: chord, repeating: event.isARepeat, timestamp: event.timestamp),
                              surface: surface, mode: surfaceMode, verticalGridStep: verticalGridStep,
                              composing: (window?.firstResponder as? NSTextView)?.hasMarkedText() == true)
    }
}
