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
    typealias FolderScanner = (URL, [PhotoCapture]?, (@Sendable (FolderScanMilestone) -> Void)?)
        -> AsyncThrowingStream<FolderScan, any Error>

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let access: FolderAccess
    @ObservationIgnored let media: MediaPipeline
    let printLayout: PrintLayoutModel
    @ObservationIgnored private var memoryPressureObserver: ReviewMemoryPressureObserver?
    let metadataSaves: MetadataSaveCoordinator
    @ObservationIgnored let metadata: XMPStore
    // An unrelated sidecar publication can block the writer on slow storage.
    @ObservationIgnored let focusedMetadataReader = XMPStore()
    @ObservationIgnored var captionNeighbors: [String: CaptionDestinationRead] = [:]
    @ObservationIgnored let ratingReader: XMPStore
    @ObservationIgnored let reviewMarkBatchOverride: ReviewMarkBatchReader?
    @ObservationIgnored var availableEmbeddingWriters: [XMPStore]
    @ObservationIgnored let batchUndoRoot: URL
    let reviewUndoHistory = ReviewUndoHistory()
    let reviewStatusMessage = ReviewStatusMessage()
    @ObservationIgnored var reviewHistoryStatusID: UUID?
    @ObservationIgnored var reviewUndoTask: Task<Void, Never>?
    var printJobStatus: JobStatus?
    var printTask: Task<Void, Never>?
    var reviewUndoProgress: JobStatus?
    @ObservationIgnored var reviewFileReplayID: UUID?
    var submittedInspectorMetadata: [String: XMPMetadata] = [:]
    @ObservationIgnored var nativeMetadataRedo: [ReviewWindow: MetadataEditorIdentity] = [:]

    @ObservationIgnored let store: WorkspaceStore
    @ObservationIgnored let arrangementStore: ReviewArrangementStore
    @ObservationIgnored let jobLog: JobLog
    @ObservationIgnored let locationPackLibrary: LocationPackLibrary
    @ObservationIgnored var geoapifySession: (key: String, lookup: GeoapifyCityLookup)?
    let catalogDelivery: CaptureOneDelivery
    var captureOneReceiptStore: CaptureOneCatalogReceiptStore { catalogDelivery.store }
    var captureOneReceiptReadError: String? { catalogDelivery.readError }
    let shortcutLibrary: ShortcutLibrary
    let templateLibrary: CaptionTemplateLibrary
    @ObservationIgnored let reviewShortcutSurfaces = ReviewShortcutSurfaces()
    @ObservationIgnored let windowRouter = WindowRouter()
    @ObservationIgnored var presentShortcutHelp: (() -> Void)?
    @ObservationIgnored var presentSettings: (() -> Void)?
    var commandPalette: CommandPaletteRequest?
    let exports: ExportWorkflow
    @ObservationIgnored let operations: FileOperations?
    @ObservationIgnored let operationsError: String?
    @ObservationIgnored let signposter = OSSignposter(subsystem: "com.degner.framereview", category: "Review")
    @ObservationIgnored private let folderScanner: FolderScanner
    @ObservationIgnored private let usesTargetedFolderRefresh: Bool

    @ObservationIgnored let folderTabs = FolderTabsStore()
    @ObservationIgnored private let reviewSessions: ReviewSessionStore
    var tabs: [ReviewTab] { folderTabs.tabs }
    let sidebarRoots: SidebarRootStore
    let browser: FolderBrowserState
    var activeID: UUID? { folderTabs.activeID }
    @ObservationIgnored var ingestTabActivationRevision = UUID()

    private func activeFolderDidChange(from previousID: UUID?) {
            ingestTabActivationRevision = UUID()
            lastPresentedPreviewTarget = nil
            previewMarkNotice = nil
            if let previous = tabs.first(where: { $0.id == previousID }) { suspendFolderBrowserContext(previous) }
            if let tab = activeTab {
                browser.touch(tab)
                // A parent Contact Sheet and an open subfolder can contain the same captures.
                if tab.completedOnce, tab.canReviewPhotos, tab.scope.filtersByTag || tab.usesFolderReviewMarks || tab.mode == .survey {
                    tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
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
    var settingsPane: WorkspaceSettingsPane = .review
    var saved: SavedWorkspace
    @ObservationIgnored let marksStore = ReviewMarksStore()
    @ObservationIgnored let draftStore: MetadataDraftStore
    // Snapshot forwarding remains for projection and persistence boundaries only.
    var ratings: [String: Int] { marksStore.ratingSnapshot }
    // An empty value is an explicit XMP clear. Missing values may use legacy local labels.
    var portableLabels: [String: String] { marksStore.labelSnapshot }
    var drafts: [String: MetadataDraft] { draftStore.draftSnapshot }
    var editorialClipboard: EditorialClipboard?
    var editorialPastes: [String: SingleEditorialPaste] = [:]
    private(set) var editorialDiscardRequest: EditorialDiscardRequest?
    var captionFocusRequest: (window: ReviewWindow, token: UUID)?
    var extendedMetadataWindows: Set<ReviewWindow> { preferences.extendedMetadataWindows ?? [] }
    var editorialCopyRequest: UUID?
    @ObservationIgnored var editorialCopySource: PhotoCapture?
    @ObservationIgnored var editorialCopyTask: Task<Void, Never>?
    var metadataErrors: [String: String] { marksStore.errorSnapshot }
    private(set) var tagSaveIssue: String? {
        didSet { reviewActivity.setTagIssue(tagSaveIssue) }
    }
    var sidecarWriteProblems: [String: (revision: String, message: String)] = [:]
    var draftCheckpointError: String? { draftStore.checkpointError }
    var metadataPending: Set<String> { marksStore.pendingIDs }
    var metadataEmbeddingRequest: MetadataEmbeddingRequest?
    var metadataEmbeddingProgress: MetadataEmbeddingProgress?
    var reviewMetadataActivity: UUID?
    var visibleMetadataJobs: Set<UUID> = []
    @ObservationIgnored var reviewMetadataWriteCount = 0
    @ObservationIgnored var metadataJobRevealTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let metadataProgressDelay: Duration
    var captureOneCatalogRequest: CaptureOneCatalogRequest? { catalogDelivery.request }
    var captureOneCatalogStatus: JobStatus? { catalogDelivery.status }
    var captureOneCatalogReceipts: [UUID: CaptureOneCatalogReceipt] { catalogDelivery.receipts }
    var captureOneCatalogTask: Task<Void, Never>? { catalogDelivery.task }
    var captureOneCatalogSubmitted: Bool { catalogDelivery.submitted }
    var batchTemplateExecutions: [BatchTemplateExecution] = []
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
    var liveTransferProgress: LiveTransferProgress? { transferWorkflow.liveProgress }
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
    var runningTransfer: Bool { transferWorkflow.isRunning || exports.applicationMoveTask != nil }

    private enum QuitPhase { case idle, confirming, stopping }
    @ObservationIgnored private var quitPhase = QuitPhase.idle
    var isQuitting: Bool { quitPhase != .idle }
    var isStoppingTransferForQuit: Bool { quitPhase == .stopping }

    var transferTask: Task<Void, Never>? { transferWorkflow.task }
    var transferCommitTask: Task<Void, Never>? { transferWorkflow.commitTask }
    @ObservationIgnored var historyTask: Task<Void, Never>?
    @ObservationIgnored var needsBatchRecovery = false
    @ObservationIgnored var sidebarFolderTask: Task<Void, Never>?
    @ObservationIgnored var jobLeases: [UUID: [FolderLease]] = [:]
    @ObservationIgnored var ratingVersions: [String: String] = [:]
    @ObservationIgnored var knownLabelIDs: Set<String> = []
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
    var dropJobStatus: JobStatus?
    var photoTransferConflictAlert: NSAlert?
    var photoTrashRequest: PhotoTrashRequest?
    var folderActionPrompt: FolderActionPrompt?
    var trashingPhotoIDs: Set<PhotoCapture.ID> = []
    var pendingTrashCaptureIDs: Set<PhotoCapture.ID> = []
    @ObservationIgnored var dropTransferTask: Task<Void, Never>?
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
    var folderPicker: FolderPicker?

    var hasReviewModal: Bool {
        let hasReviewPicker = folderPicker.map { $0.draftID == nil || $0.draftID != dialog?.id } ?? false
        return selectionMetadataState.departure != nil || editorialDiscardRequest != nil
            || folderRenameInProgress || dialog?.purpose == .rename || hasReviewPicker
            || metadataEmbeddingRequest != nil || captureOneCatalogRequest != nil || pairedJPEGImport != nil
            || photoTransferConflictAlert != nil || photoTrashRequest != nil || folderActionPrompt != nil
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
    @ObservationIgnored var arrangementUndoWrites: [String: [(ReviewHistoryAction, ReviewArrangementChange)]] = [:]

    var activeTab: ReviewTab? { tabs.first { $0.id == activeID } }
    var activeFolderIsFavorite: Bool {
        guard let tab = activeTab else { return false }
        return favorites.contains { $0.path == tab.lease.url.path }
    }
    var surveyHasFocus = false
    @ObservationIgnored let surveyPresentation = SurveyWindowPresentation()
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
        readReviewMarkBatch: ReviewMarkBatchReader? = nil,
        metadataProgressDelay: Duration = .milliseconds(500)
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
        self.availableEmbeddingWriters = [embeddingMetadataWriter.independentWriter(), embeddingMetadataWriter]
        self.metadataProgressDelay = metadataProgressDelay
        let ratingReader = XMPStore(qos: .utility)
        self.ratingReader = ratingReader
        reviewMarkBatchOverride = readReviewMarkBatch
        access = folderAccess ?? FolderAccess(defaults: defaults, initialFavorites: FolderAccess.starterFavorites)
        let manager = FileManager.default
        let startup = startup ?? WorkspaceStartup(directory: supportDirectory, fault: transferFault)
        let support = startup.support
        let cache = supportDirectory?.appendingPathComponent("Cache", isDirectory: true) ?? manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Frame Review", isDirectory: true)
        let stateFile = startup.stateFile
        let sessionsFile = startup.sessionsFile
        let draftsURL = startup.draftsURL
        batchUndoRoot = support.appending(path: "BatchUndo", directoryHint: .isDirectory)
        metadataSaves = MetadataSaveCoordinator(support: support)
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
            workspaceFile: stateFile, reviewSessionsFile: sessionsFile, draftsURL: draftsURL,
            workspaceWriteBlock: restoredState.writeBlock, reviewSessionsWriteBlock: restoredSessions.writeBlock
        )
        draftStore = MetadataDraftStore(clock: metadataClock, persistence: store, initial: startup.drafts)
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
        if let message = draftStore.recoveryReadError { notice = message }
        memoryPressureObserver = ReviewMemoryPressureObserver(media: media)
        templateLibrary.changed = { [weak self] in self?.saveWorkspace() }
        transferWorkflow.presentDraft = { [weak self] current in
            guard let self else { return }
            if let role = current.purpose.window { presentTransferWindow?(role) }
            if let current = current as? RenameDraft, current.inlineRenameStem == nil,
               contactSheetWindow?.isVisible != true || keyReviewWindow == .preview { showGrid() }
        }
        transferWorkflow.reservationsLoaded = { [weak self] in
            guard let self else { return }
            for tab in tabs where tab.completedOnce { recoverMetadataEmbeddings(in: tab) }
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

    func prepareToQuit(
        confirmExport: @escaping @MainActor (_ includesTransfer: Bool) -> Bool = { _ in true },
        confirmCaptureOne: @escaping @MainActor () -> Bool = { true },
        confirmDiscardTemplate: @escaping @MainActor () -> Bool = { false },
        confirmDiscardEditorialEdits: (@MainActor () -> Bool)? = nil,
        confirmUnsavedReviewState: (@MainActor (String) -> Bool)? = nil,
        confirmStop: @escaping @MainActor () -> Bool
    ) -> Task<Bool, Never> {
        quitPhase = .confirming
        return Task {
            guard !batchEditor.busy, (!batchEditor.editing.hasChanges || confirmDiscardTemplate()),
                  editorialDiscardRequest == nil, !hasUncommittedSelectionMetadata(),
                  !hasPendingEditorialPastes() || confirmDiscardEditorialEdits?() == true else {
                resumeAfterCancelledQuit()
                return false
            }
            let hasTransfer = transferTask != nil || transferCommitTask != nil || dialog?.isStartingIngest == true
                || dropTransferTask != nil || reviewUndoTask != nil || printTask != nil
            let confirmed = if exports.isWorking {
                confirmExport(hasTransfer)
            } else {
                !hasTransfer || confirmStop()
            }
            guard confirmed, captureOneCatalogTask == nil || confirmCaptureOne() else {
                resumeAfterCancelledQuit()
                return false
            }
            quitPhase = .stopping
            cancelPhotoTransferConflict()
            dropTransferTask?.cancel()
            reviewUndoTask?.cancel()
            printTask?.cancel()
            await endCaptureOneWaitForQuit()
            if let draft = dialog, draft.isStartingIngest { cancelTransferDraft(draft) }
            stopTransfer()
            await exports.stopForQuit()
            // An accepted job may still be committing. Its worker starts cancelled while quitting.
            await transferCommitTask?.value
            await transferTask?.value
            await dropTransferTask?.value
            await reviewUndoTask?.value
            await printTask?.value
            await drainMetadataAutosaves()
            let saved = await flushPendingSaves(confirmUnsavedReviewState: confirmUnsavedReviewState)?.value ?? true
            await jobLog.flush()
            if !saved { resumeAfterCancelledQuit() }
            return saved
        }
    }

    private func resumeAfterCancelledQuit() {
        quitPhase = .idle
    }

    func flushPendingSaves(confirmUnsavedReviewState: (@MainActor (String) -> Bool)? = nil) -> Task<Bool, Never>? {
        let sessions = flushReviewSessions()
        if writeTask == nil, workspaceSaveError != nil, tagSaveIssue == nil { saveWorkspace() }
        let workspace = writeTask
        let transferCommit = transferCommitTask
        guard sessions != nil || workspace != nil || transferCommit != nil || metadataSaves.hasWork || draftStore.hasUncheckpointedChanges
                || !pendingArrangements.isEmpty || tagSaveIssue != nil else { return nil }
        return Task {
            await sessions?.value
            await workspace?.value
            await transferCommit?.value
            repeat {
                await metadataSaves.drainWrites()
                await writeTask?.value
                if let checkpoint = flushMetadataDrafts(), !(await checkpoint.value) {
                    notice = draftCheckpointError ?? "Couldn’t save local caption drafts."
                    return false
                }
            } while writeTask != nil || metadataSaves.hasWork || draftStore.hasUncheckpointedChanges
            guard await flushArrangementSaves() else { return false }
            if let workspaceSaveError, store.workspaceWriteBlock == nil {
                if tagSaveIssue == nil { notice = workspaceSaveError }
                return false
            }
            let sessionsError = reviewSessions.unsavedError
            if let sessionsError, store.reviewSessionsWriteBlock == nil {
                notice = sessionsError
                return false
            }
            let blockedSaves = [workspaceSaveError, sessionsError].compactMap { $0 }
            guard !blockedSaves.isEmpty else { return true }
            let message = blockedSaves.joined(separator: "\n\n")
            if let confirmUnsavedReviewState { return confirmUnsavedReviewState(message) }
            notice = message
            return false
        }
    }

    func setMetadataDraft(_ draft: MetadataDraft?, for id: String) {
        draftStore.setDraft(draft, for: id)
    }

    func flushMetadataDrafts() -> Task<Bool, Never>? { draftStore.flushCheckpoint() }

    func flushReviewSessions() -> Task<Void, Never>? { reviewSessions.flush() }

    func openFolder() {
        openFolder(fromSidebar: false)
    }

    func openFolder(fromSidebar: Bool) {
        guard !hasReviewModal, !isQuitting, !transferReconnectIsKey else { return }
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
        canAcceptPhotoDrop && operations != nil && dropJobStatus == nil
            && !exports.isWorking && captureOneCatalogTask == nil && dialog == nil
    }

    @discardableResult
    func transferDroppedFolders(_ drop: ReviewFolderDrop) -> Bool {
        let moving = drop.action == .move
        guard canAcceptFolderTransfer, let operations, !moving || folderMoveBlock(drop.transfers) == nil else { return false }
        // Recheck the exact proposal shown by the cursor, including all directory identities.
        guard drop.transfers.allSatisfy({
            (try? FileOperations.previewReviewFolderTransfer($0.source, into: drop.destination.url, action: drop.action)) == $0
        }) else { return false }
        let id = UUID()
        let captures = folderCaptures(within: drop.transfers.map(\.source))
        for capture in captures { finishMetadataAutosave(for: capture.id) }
        let verb = moving ? "move" : "copy"
        let history = beginReviewAction(drop.transfers.count == 1 ? "folder \(verb)" : "\(verb) of \(drop.transfers.count) folders",
                                        leases: drop.sources + drop.sourceParents + [drop.destination], targets: [])
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing,
                                  destination: drop.destination.url.path, titleOverride: moving ? "Moving Folders" : "Copying Folders")
        dropTransferTask = Task {
            var completedMoves: [ReviewFolderHistory] = []
            var copies: [FolderLocationReceipt] = []
            defer {
                folderRenameInProgress = false
                dropJobStatus = nil
                dropTransferTask = nil
                withExtendedLifetime(drop) {}
                let count = completedMoves.count + copies.count
                if count > 0, count < drop.transfers.count { history.name = "Verified Changes" }
                reviewUndoHistory.finish(history, with: count == 0 ? nil :
                    (moving ? .folders(completedMoves) : .folderLocations(copies)))
            }
            do {
                try await awaitMetadataForDelivery(captures)
                if !moving { try reserveFolderSnapshot(drop.transfers.map(\.source)) }
                defer { transferWorkflow.snapshotRoots = [] }
                guard !isQuitting, !hasReviewModal, !runningTransfer, !exports.isWorking,
                      captureOneCatalogTask == nil, dialog == nil else { return }
                if moving, let block = folderMoveBlock(drop.transfers) { throw HandoffAdmissionError(reason: block) }
                let records = try moving ? zip(drop.transfers, drop.sources).map { move, source in
                    try folderHistory(from: move.source, to: move.destination,
                                      originalLease: source, movedLease: drop.destination)
                } : []
                folderRenameInProgress = moving
                for (index, transfer) in drop.transfers.enumerated() {
                    if !moving {
                        copies.append(try await operations.copyReviewFolder(transfer))
                        refreshFoldersContaining(transfer.destination)
                        recordJobLog(jobID: id, workflow: .application, step: "Folder copied",
                                     message: transfer.source.path, affectedPath: transfer.destination.path)
                        continue
                    }
                    let move = transfer
                    let canonicalSource = reviewDirectory(for: move.source)
                    let caseSensitive = PhotoLibrary.caseSensitiveNames(at: canonicalSource)
                    try await operations.moveReviewFolder(move)
                    completedMoves.append(records[index])
                    let lease = FolderLease(move.destination, parent: drop.destination)
                    relocateReviewFolder(from: drop.sources[index].url, into: lease,
                                         canonicalSource: canonicalSource, caseSensitive: caseSensitive)
                    recordJobLog(jobID: id, workflow: .application, step: "Verified folder move",
                                 message: move.source.path, affectedPath: move.destination.path)
                }
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done,
                                         destination: drop.destination.url.path, titleOverride: moving ? "Folders Moved" : "Folders Copied"))
            } catch {
                let progress = completedMoves.isEmpty ? "" : "\(completedMoves.count) of \(drop.transfers.count) folders moved. "
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: Task.isCancelled ? .stopped : .failed,
                                         destination: drop.destination.url.path,
                                         message: progress + error.localizedDescription, titleOverride: moving ? "Move Folders" : "Copy Folders"))
            }
        }
        return true
    }

    func relocateReviewFolder(from source: URL, into newLease: FolderLease,
                              canonicalSource: URL, caseSensitive oldCase: Bool) {
        let destination = newLease.url
        let oldRoot = canonicalSource.path
        let canonicalDestination = reviewDirectory(for: destination)
        access.relocateReferences(from: source, into: newLease)
        if canonicalSource.path != source.path { access.relocateReferences(from: canonicalSource, into: newLease) }
        access.remember(newLease, asRecent: true)
        func relocatedPath(_ path: String, from old: String, to new: String) -> String? {
            if path == old { return new }
            return path.hasPrefix(old + "/") ? new + path.dropFirst(old.count) : nil
        }
        func relocatedFolderPath(_ path: String) -> String? {
            relocatedPath(path, from: source.path, to: destination.path)
                ?? relocatedPath(path, from: canonicalSource.path, to: destination.path)
        }
        let oldIDRoot = PhotoLibrary.captureID(for: canonicalSource.appendingPathComponent("identifier-placeholder.jpg"),
                                               caseSensitive: oldCase)
            .dropLast("/identifier-placeholder".count)
        let newIDRoot = PhotoLibrary.captureID(for: canonicalDestination.appendingPathComponent("identifier-placeholder.jpg"),
                                               caseSensitive: oldCase)
            .dropLast("/identifier-placeholder".count)
        let ambiguousPrefix = "ambiguous-file:"
        func relocatedAmbiguousFile(_ filePath: String) -> String? {
            let fileComponents = URL(fileURLWithPath: filePath).standardizedFileURL.pathComponents
            for (oldRootURL, newRootURL) in [(canonicalSource, canonicalDestination), (source, destination)] {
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
                return ambiguousPrefix + moved.path
            }
            return nil
        }
        func relocatedID(_ id: String) -> String {
            if id.hasPrefix(ambiguousPrefix) {
                let filePath = String(id.dropFirst(ambiguousPrefix.count))
                return relocatedAmbiguousFile(filePath) ?? id
            }
            return relocatedPath(id, from: String(oldIDRoot), to: String(newIDRoot)) ?? id
        }
        let markKeys = marksStore.localSnapshot.keys.filter { relocatedID($0) != $0 }
        for id in markKeys { marksStore.setLocalMark(marksStore.removeLocalMark(for: id), for: relocatedID(id)) }
        for id in marksStore.tagSnapshot.keys where relocatedID(id) != id {
            marksStore.setPortableTag(marksStore.removePortableTag(for: id), for: relocatedID(id))
        }
        if let folders = saved.foldersIncludingSubfolders {
            saved.foldersIncludingSubfolders = Set(folders.map { relocatedFolderPath($0) ?? $0 })
        }
        reviewSessions.relocate(folderPath: relocatedFolderPath, captureID: relocatedID)
        for opened in tabs {
            opened.selection = Set(opened.selection.map(relocatedID))
            if let focus = opened.focus { opened.focus = relocatedID(focus) }
            if let anchor = opened.anchor { opened.anchor = relocatedID(anchor) }
            if let reference = opened.reference { opened.reference = relocatedID(reference) }
            guard let path = relocatedFolderPath(opened.lease.url.path) else {
                let prefix = reviewDirectory(for: opened.lease.url).path + "/"
                if opened.includesSubfolders,
                   oldRoot.hasPrefix(prefix) || canonicalDestination.path.hasPrefix(prefix) { scan(opened) }
                continue
            }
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
                opened.pendingFolderRefresh = .fullScan
                stale.cancel()
            } else { scan(opened) }
        }
        sidebarRoots.relocate(from: source, to: destination)
        browser.relocate(from: source, to: destination, remapID: relocatedID)
        if !markKeys.isEmpty { saveTagChanges() } else { saveWorkspace() }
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

    private func openReviewFolders(_ leases: [FolderLease], profile: FolderOpenProfile?, presentGrid: Bool) {
        guard !isQuitting, !hasReviewModal, let first = leases.first else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in
            self?.openReviewFolders(leases, profile: profile, presentGrid: presentGrid)
        }) { return }
        // Opening from the picker, Finder or a drop completes the welcome
        // prompt. Cancelling a picker or opening a background tab does not.
        if commandPalette == .startup { commandPalette = nil }
        var visited = Set<URL>()
        for lease in leases where visited.insert(lease.url).inserted {
            _ = sidebarRoots.add(folderReference(for: lease))
            if lease !== first { access.remember(lease, asRecent: true) }
        }
        access.remember(first, asRecent: true)
        profile?.record(.authorizationFinished)
        addTab(first, profile: profile, reauthorizing: true)
        if presentGrid { showGrid() }
        refreshHistory()
    }

    func addTab(_ lease: FolderLease, profile: FolderOpenProfile? = nil, reauthorizing: Bool = false,
                activateTab: Bool = true, restoringPosition: Bool = true, recordsBrowserVisit: Bool = true,
                provisionalIngest: Bool = false) {
        let current = activeTab
        let replacesActiveLease = reauthorizing && current?.lease.url.path == lease.url.path
        let switchesFolder = activateTab && current?.lease.url.path != lease.url.path
        if switchesFolder || replacesActiveLease {
            if deferSelectionMetadataDeparture(resume: { [weak self] in
                self?.addTab(lease, profile: profile, reauthorizing: reauthorizing, activateTab: activateTab,
                             restoringPosition: restoringPosition, recordsBrowserVisit: recordsBrowserVisit,
                             provisionalIngest: provisionalIngest)
            }) { return }
        }
        if activateTab, recordsBrowserVisit { cancelSidebarFolderOpen() }
        if recordsBrowserVisit { _ = sidebarRoots.add(folderReference(for: lease)) }
        if let existing = tabs.first(where: { $0.lease.url.path == lease.url.path }) {
            attachPlannedIngestSlots(to: existing)
            if reauthorizing {
                cancelMetadataEmbedding(for: existing)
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
                    existing.pendingFolderRefresh = .fullScan
                    stale.cancel()
                } else {
                    scan(existing)
                }
            } else if activateTab {
                activate(existing, recordsBrowserVisit: false)
            }
            if activateTab, recordsBrowserVisit { recordExternalFolderVisit(lease) }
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
        if activateTab, recordsBrowserVisit { recordExternalFolderVisit(lease) }
        if !activateTab { suspendFolderBrowserContext(tab) }
        trimFolderBrowserContexts()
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
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.requestedArrangementGeneration = nil
        tab.arrangementLoading = false
        tab.debounce?.cancel()
        tab.debounce = nil
        guard !tab.isDriveDisconnected else { return }
        watchFolder(in: tab)
        tab.pendingFolderRefresh = .fullScan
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
        guard tabs.contains(where: { $0 === tab }) else { return }
        if activeID != tab.id, deferSelectionMetadataDeparture(resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.activate(tab, recordsBrowserVisit: recordsBrowserVisit)
        }) { return }
        if recordsBrowserVisit { cancelSidebarFolderOpen() }
        folderTabs.activate(tab.id)
        resumeFolderBrowserContext(tab)
        if recordsBrowserVisit, !tab.isProvisionalIngestTab { recordExternalFolderVisit(tab.lease, addsRoot: false) }
        loadFocusedMetadata()
    }

    func close(_ tab: ReviewTab) {
        close(tab, discardingEditorialEdits: false)
    }

    private func close(_ tab: ReviewTab, discardingEditorialEdits: Bool) {
        guard editorialDiscardRequest == nil else { return }
        guard tabs.contains(where: { $0 === tab }) else { return }
        if deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.close(tab)
        }) { return }
        if !discardingEditorialEdits, hasPendingEditorialPastes(in: tab.id) {
            editorialDiscardRequest = EditorialDiscardRequest(tabID: tab.id, window: keyReviewWindow)
            return
        }
        ingestGridTabWillClose(tab)
        releaseFolderBrowserContext(tab)
    }

    func releaseFolderBrowserContext(_ tab: ReviewTab, clearsBrowserLocation: Bool = true) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        browser.release(tab)
        discardSelectionMetadata(in: tab.id)
        editorialPastes = editorialPastes.filter { $0.value.tabID != tab.id || marksStore.entry(for: $0.key).isPending }
        cancelMetadataEmbedding(for: tab)
        finishMetadataAutosaves(in: tab)
        reviewSessions.saveBeforeClosing(tab)
        tab.pendingFolderRefresh = nil
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
        tab.dateTask?.cancel()
        resetArrangement(in: tab)
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab, clearResult: true)
        tab.watcher = nil
        metadataSaves.inspected.remove(tab.id)
        folderTabs.remove(at: index)
        if activeID == tab.id {
            captionNeighbors.removeAll()
            cancelSidebarFolderOpen()
            folderTabs.activate(nil)
            if clearsBrowserLocation { browser.clear() }
            loadFocusedMetadata()
        }
    }

    func resolveEditorialDiscard(_ request: EditorialDiscardRequest, discard: Bool) {
        guard editorialDiscardRequest?.id == request.id else { return }
        editorialDiscardRequest = nil
        if discard, let tab = tabs.first(where: { $0.id == request.tabID }) {
            close(tab, discardingEditorialEdits: true)
        }
    }

    private func hasPendingEditorialPastes(in tabID: UUID? = nil) -> Bool {
        editorialPastes.contains {
            (tabID == nil || $0.value.tabID == tabID) && !marksStore.entry(for: $0.key).isPending
        }
    }

    func toggleFavorite() {
        if let tab = activeTab {
            setFolderFavorite(!activeFolderIsFavorite, at: tab.lease.url)
        }
    }

    func refresh() {
        if let tab = activeTab { scan(tab) }
    }

    func recheckAfterActivation() {
        for tab in tabs where !tab.isLoading && !tab.isDriveDisconnected { scheduleRefresh(tab) }
    }

    func reviewVolumeDidUnmount(at volume: URL) {
        transferWorkflow.ingestVolumes.unmounted(volume, in: self)
        invalidateBrowseFolders(on: volume)
        for tab in reviewTabs(on: volume) {
            metadataSaves.inspected.remove(tab.id)
            tab.markDriveDisconnected()
            resetArrangement(in: tab)
            cancelCustomSort(in: tab, clearResult: true)
            tab.isLoading = false
            tab.scanRootIdentity = nil
            tab.scanDirectoryRevision = nil
            tab.pendingFolderRefresh = nil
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
        folderMonitor.start(for: self)
        windowRouter.startMonitoring()
        refreshHistory(recoveringBatches: true)
    }

    func scheduleRefresh(_ tab: ReviewTab, change: FolderEvents.Change = .fullScan, immediately: Bool = false) {
        guard !browser.isSuspended(tab), !tab.isRenaming, !tab.isDriveDisconnected, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.pendingFolderRefresh = tab.pendingFolderRefresh?.including(change) ?? change
        if immediately {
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
        tab.pendingFolderRefresh = .fullScan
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
        tab.pendingFolderRefresh = nil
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
        let previousCaptures = tab.completedOnce && !recovering ? tab.captures : nil
        tab.scanTask = Task { [weak self, weak tab, folderScanner] in
            defer {
                withExtendedLifetime(lease) {}
                if let tab {
                    tab.scanTask = nil
                    if tab.pendingFolderRefresh != nil { self?.startFolderRefresh(tab) }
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
                    let changed = if reviewable != nil || held != nil {
                        !tab.completedOnce || captures != tab.captures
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
                    if changed, let marks = tab.replaceCaptures(
                        captures, complete: result.isComplete, marks: marksStore.localSnapshot, ratings: ratings,
                        labels: portableLabels, knownLabelIDs: knownLabelIDs, reviewMarks: marksStore.displaySnapshot
                    ) {
                        marksStore.replaceLocalMarks(marks)
                        tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels,
                                          knownLabelIDs: knownLabelIDs)
                        saveWorkspace()
                    }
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
                        recoverMetadataEmbeddings(in: tab)
                    }
                    let restored = resolveReviewPosition(in: tab)
                    if tab.id == activeID, result.isComplete || restored { loadFocusedMetadata() }
                    if result.isComplete { await metadataSaves.recoveryTasks[tab.id]?.value }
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
                tab.completeIngestGridRefresh(ingestGridFinalRefresh)
            }
        }
    }

    func changeFilters() {
        guard let tab = activeTab else { return }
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
        tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                          focusFirstVisibleIfNeeded: interruptedRestore)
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
        tab.scope = .all
        tab.enabledRatings = ReviewTab.allRatings
        tab.enabledColors = ReviewTab.allColors
        tab.filenameQuery = ""
        tab.showsFilenameFind = false
        changeFilters()
        if closedFind { revealRetainedFindSelection(in: tab) }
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
        tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                          focusFirstVisibleIfNeeded: interruptedRestore || isFinding)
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
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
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
        guard let tab = activeTab, tab.canReviewPhotos, tab.position[id] != nil else { return }
        let canFocus = (surfaceMode ?? tab.mode) != .compare || id != tab.reference
        let extending = modifiers.contains(.shift)
        let toggling = modifiers.contains(.command)
        guard canFocus || extending || toggling else { return }
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(
            in: tab, selectedIDs: tab.selectionAfterChoosing(id, extending: extending, toggling: toggling)
        ), resume: { [weak self] in
            self?.select(id, modifiers: modifiers, surfaceMode: surfaceMode, afterSelection: afterSelection)
        }) { return }
        tab.choose(id, extending: extending, toggling: toggling, focusTarget: canFocus)
        if tab.scope == .selected {
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs, surfaceMode: surfaceMode)
        }
        loadFocusedMetadata()
        afterSelection?()
    }

    func clearSelection(surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.clearSelection(surfaceMode: surfaceMode) }) { return }
        tab.cancelPendingReviewPosition()
        tab.selection.removeAll()
        if (surfaceMode ?? tab.mode) == .grid { tab.focus = nil }
        if tab.scope == .selected {
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs, surfaceMode: surfaceMode)
        }
    }

    func selectAll(surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        let survey = (surfaceMode ?? activeReviewMode) == .survey
        let selection = Set((survey ? tab.survey.frames : tab.visible).map(\.id))
        if deferSelectionMetadataDeparture(when: survey || selectionMetadataScopeChanges(in: tab, selectedIDs: selection),
                                           resume: { [weak self] in self?.selectAll(surfaceMode: surfaceMode) }) { return }
        tab.cancelPendingReviewPosition()
        tab.selection = selection
        if survey, tab.scope == .selected { changeFilters() }
    }

    func moveFocus(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if (surfaceMode ?? tab.mode) == .survey {
            if let id = tab.survey.destination(delta) {
                chooseSurvey(id, modifiers: extend ? .shift : [])
            }
            return
        }
        if (surfaceMode ?? tab.mode) == .grid,
           let target = tab.navigationTarget(by: delta, surfaceMode: .grid, allowsCurrent: true),
           deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(
               in: tab, selectedIDs: tab.selectionAfterChoosing(target.id, extending: extend, toggling: false)
           ), resume: { [weak self] in self?.moveFocus(by: delta, extend: extend, surfaceMode: surfaceMode) }) { return }
        tab.advance(by: delta, extend: extend, surfaceMode: surfaceMode)
        loadFocusedMetadata()
    }

    func showGrid() {
        if let presentReviewWindow { presentReviewWindow(.contactSheet) }
        else { activeTab?.mode = .grid }
    }

    func closePreview() {
        if deferSelectionMetadataDeparture(window: .preview, resume: { [weak self] in self?.closePreview() }) { return }
        if let previewWindow {
            if let dismissPreviewWindow { dismissPreviewWindow() }
            else { previewWindow.performClose(nil) }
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
            if !wasSurvey, revealInContactSheet, tab.canReviewPhotos,
               let capture = presentedCapture ?? tab.focused ?? tab.visibleSelectionOrFirst {
                if tab.focus != capture.id {
                    tab.cancelPendingReviewPosition()
                    tab.focusKeepingMultipleSelection(on: capture.id)
                    loadFocusedMetadata()
                }
                tab.contactSheetReveal = ContactSheetRevealRequest(captureID: capture.id)
            }
        }
        if revealInContactSheet { showGrid() }
    }

    func reviewWindowDidBecomeKey(_ window: NSWindow) {
        if window === previewWindow || window === contactSheetWindow {
            surveyHasFocus = window === previewWindow
            if activeTab?.mode == .survey {
                surveyPresentation.updateSystemBars(for: window)
                loadFocusedMetadata()
            }
        }
        if transferReconnectRequest != nil { transferReconnectKeyRevision += 1 }
    }

    func reviewWindowDidClose(_ role: ReviewWindow) {
        if photoTrashRequest?.window == role { photoTrashRequest = nil }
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
        if keyReviewWindow == .preview { showGrid() }
        tab.showsFilenameFind = true
        filenameFindRequest = UUID()
    }

    func openPreview() {
        showOneUp()
    }

    func openPreviewFromContactSheet() {
        showOneUp(preferSingleSelection: true)
    }

    func showPreview() {
        if previewWindow != nil {
            presentReviewWindow?(.preview)
        } else {
            openPreviewFromContactSheet()
        }
    }

    private func showOneUp(preferSingleSelection: Bool = false) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        let selectedID = preferSingleSelection && tab.selection.count == 1 ? tab.selection.first : nil
        let selected = selectedID.flatMap { id in tab.position[id].map { tab.visible[$0] } }
        guard let capture = selected ?? tab.focused ?? tab.visibleSelectionOrFirst else { return }
        restoreSurvey()
        let focusChanged = tab.focus != capture.id
        tab.cancelPendingReviewPosition()
        tab.focusKeepingMultipleSelection(on: capture.id)
        tab.mode = .preview
        if focusChanged { loadFocusedMetadata() }
        presentReviewWindow?(.preview)
    }

    var canOpenComparison: Bool { activeTab?.comparisonFrames() != nil }
    var canPinComparisonReference: Bool { activeTab?.comparisonFrames(usingCurrentAsReference: true) != nil }

    func setPreviewLayout(_ layout: ReviewPreviewLayout, from window: ReviewWindow = .preview) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if layout == .survey { showSurvey(); return }
        if layout == .single {
            restoreSurvey()
            tab.mode = .preview
            if tab.focused == nil, let frame = tab.visibleSelectionOrFirst {
                tab.cancelPendingReviewPosition()
                tab.focusKeepingMultipleSelection(on: frame.id)
                loadFocusedMetadata()
            }
        } else if window == .preview && tab.mode == .compare {
            tab.comparisonIsVertical = layout == .vertical
        } else {
            showComparison(layout: layout, presentWindow: window == .contactSheet)
        }
    }

    func pinReference() {
        showComparison(usingCurrentAsReference: true, presentWindow: false)
    }

    func compareFromCurrentFrame() {
        showComparison(usingCurrentAsReference: true)
    }

    private func showComparison(layout: ReviewPreviewLayout? = nil, usingCurrentAsReference: Bool = false,
                                presentWindow: Bool = true) {
        guard let tab = activeTab, let frames = tab.comparisonFrames(usingCurrentAsReference: usingCurrentAsReference) else { return }
        restoreSurvey()
        let focusChanged = tab.focus != frames.candidate.id
        tab.cancelPendingReviewPosition()
        tab.reference = frames.reference.id
        tab.focusKeepingMultipleSelection(on: frames.candidate.id)
        if let layout { tab.comparisonIsVertical = layout == .vertical }
        tab.mode = .compare
        if focusChanged { loadFocusedMetadata() }
        if presentWindow { presentReviewWindow?(.preview) }
    }

    func togglePick(surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, let capture = tab.focused else { return }
        registerReviewMark(nil, for: [capture], in: tab, mode: surfaceMode ?? tab.mode)
    }

    func canToggleReviewTag(surfaceMode: ReviewMode) -> Bool {
        guard let tab = activeTab, tab.canReviewPhotos, tab.canWrite else { return false }
        return !tab.markingTargets(in: surfaceMode).isEmpty
    }

    func canSetReviewTag(_ picked: Bool, surfaceMode: ReviewMode) -> Bool {
        guard canToggleReviewTag(surfaceMode: surfaceMode), let tab = activeTab else { return false }
        if surfaceMode == .survey && picked { return false }
        if surfaceMode == .grid { return canSetPickedForSelection(picked, surfaceMode: surfaceMode) }
        return tab.markingTargets(in: surfaceMode).contains { marksStore.entry(for: $0.id).isTagged != picked }
    }

    func setReviewTag(_ picked: Bool, surfaceMode: ReviewMode) {
        applyReviewTag(picked, surfaceMode: surfaceMode)
    }

    func toggleReviewTag(surfaceMode: ReviewMode) {
        applyReviewTag(nil, surfaceMode: surfaceMode)
    }

    private func applyReviewTag(_ requested: Bool?, surfaceMode: ReviewMode) {
        guard let tab = activeTab else { return }
        let targets = tab.markingTargets(in: surfaceMode)
        guard !targets.isEmpty else { return }
        registerReviewMark(requested.map(ReviewMarkValue.tag), for: targets, in: tab, mode: surfaceMode)
    }

    private var activeContactSheetGrid: GridController? {
        activeTab.flatMap { GridSurface.find(in: contactSheetWindow?.contentView, for: $0)?.owner }
    }

    var contactSheetZoomSize: Double {
        activeContactSheetGrid?.liveZoomSize ?? preferences.thumbnailSize
    }

    func adjustContactSheetZoom(by steps: Int) {
        if activeContactSheetGrid?.zoomThumbnailsFromKeyboard(by: steps) == true { return }
        commitContactSheetThumbnailSize(ContactSheetZoomSizing.keyboardSize(from: preferences.thumbnailSize, by: steps))
    }

    func setContactSheetThumbnailSize(_ size: Double) {
        activeContactSheetGrid?.prepareSelectionForZoom(to: size)
        commitContactSheetThumbnailSize(size)
    }

    func commitContactSheetThumbnailSize(_ size: Double) {
        guard preferences.thumbnailSize != size else { return }
        preferences.thumbnailSize = size
        savePreferences()
    }

    func updateAfterMark(in tab: ReviewTab, refresh: Bool, advance: MarkAdvance?, surfaceMode: ReviewMode? = nil,
                         willHide: Bool = false) {
        let mode = surfaceMode ?? tab.mode
        let inspecting = tab.id == activeID && (mode == .preview || mode == .compare)
        if inspecting, !preferences.autoAdvance, advance == .focusedFrame { tab.holdFocusedFrame() }
        let shouldAdvance = preferences.autoAdvance && inspecting
        let movement: MarkAdvance?
        if shouldAdvance {
            movement = advance
        } else {
            movement = refresh && advance != nil ? .removedSelection : nil
        }
        if refresh {
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                              afterMark: movement, surfaceMode: mode)
        } else if movement == .focusedFrame {
            let step = willHide && tab.navigationTarget(by: 1, surfaceMode: mode) == nil ? -1 : 1
            tab.advance(by: step, surfaceMode: mode)
        }
        if tab.id == activeID { loadFocusedMetadata() }
    }

    func setPickedForSelection(_ picked: Bool, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab else { return }
        let mode = surfaceMode ?? activeReviewMode
        setPicked(picked, for: tab.selectedCaptures(in: mode), in: tab, surfaceMode: mode)
    }

    func canSetPickedForSelection(_ picked: Bool, surfaceMode: ReviewMode? = nil) -> Bool {
        guard let tab = activeTab, tab.canReviewPhotos, tab.canWrite else { return false }
        return tab.selectedIDs(in: surfaceMode ?? activeReviewMode).contains {
            marksStore.entry(for: $0).isTagged != picked
        }
    }

    func setPicked(_ picked: Bool, for captures: [PhotoCapture], in tab: ReviewTab,
                   surfaceMode: ReviewMode?, clearingFolder: Bool = false) {
        registerReviewMark(.tag(picked), for: captures, in: tab, mode: surfaceMode ?? tab.mode, clearingFolder: clearingFolder)
    }

    func applyResolvedTag(_ picked: Bool, for captures: [PhotoCapture], in tab: ReviewTab,
                          surfaceMode: ReviewMode, clearingFolder: Bool, policy: MetadataWritePolicy,
                          order: MetadataReadOrder, reserved: ReviewHistoryAction? = nil) -> Task<Void, Never>? {
        let targets = order == preferences.metadataReadOrder
            ? captures.filter { marksStore.entry(for: $0.id).isTagged != picked } : captures
        guard let first = targets.first else { return nil }
        if let blocked = targets.first(where: { capture in
            !canWriteMetadata(for: capture, in: tab) || pendingTrashCaptureIDs.contains(capture.id)
                || trashingPhotoIDs.contains(capture.id) || (selectionMetadataWriteInProgress(for: capture) && !metadataSaves.hasAdmission(for: capture.id))
                || (marksStore.entry(for: capture.id).isPending && metadataSaves.pendingMarks[capture.id] == nil)
        }) {
            let reason = transferBlock(for: blocked) ?? sidecarWriteProblem(for: blocked)
                ?? "Tags need a writable folder and a photo without another file operation in progress."
            reportMetadataSaveIssue(reason, at: blocked.primary.url)
            return nil
        }
        if selectionMetadataScope != nil {
            var projected = marksStore.displaySnapshot
            for capture in targets { projected[capture.id, default: LocalMark()].picked = picked }
            if deferSelectionMetadataDeparture(when: tab.mode == .survey ||
                (tab.scope.filtersByTag && selectionMetadataScopeChanges(in: tab, marks: projected)),
                resume: { [weak self, weak tab] in
                    guard let tab, self?.activeTab === tab, captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return }
                    self?.setPicked(picked, for: captures, in: tab, surfaceMode: surfaceMode, clearingFolder: clearingFolder)
                }) { return nil }
        }
        let mode = surfaceMode
        let stillTargeted = activeTab === tab && tab.markingTargets(in: mode).map(\.id) == captures.map(\.id)
        if stillTargeted { tab.cancelPendingReviewPosition() }
        let task: Task<Void, Never>?
        if targets.count == 1 {
            task = submitReviewMark(.tag(picked), for: first, in: tab, surfaceMode: mode,
                                    owner: reserved.map(ReviewMarkRequest.History.individual), policy: policy, order: order)
        } else {
            // Update the filtered selection once, before the first writer can suspend.
            for target in targets { marksStore.setPendingTag(picked, for: target.id) }
            task = submitSelectedReviewMarks(.tag(picked), selection: targets, in: tab, surfaceMode: mode,
                                             policy: policy, order: order, reserved: reserved)
        }
        guard let task else { return nil }
        if mode == .survey, !clearingFolder, !picked {
            tab.selection.subtract(targets.map(\.id))
        }
        let advance: MarkAdvance? = if !stillTargeted || clearingFolder || mode == .survey || (reserved != nil && captures.count == 1 && mode != .grid) { nil }
            else if mode == .grid { tab.scope.filtersByTag ? .removedSelection : nil }
            else { .focusedFrame }
        refreshTagProjection(in: tab, surfaceMode: mode, advance: advance)
        return task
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
        let owningWindow = surfaceMode == .grid ? contactSheetWindow : previewWindow
        return window === owningWindow && permitsReviewInteraction(in: window)
            && !(window.firstResponder is NSTextView) && !(window.firstResponder is NSControl)
    }

    func handleReviewShortcut(_ event: NSEvent, verticalGridStep: Int? = nil, surfaceMode: ReviewMode) -> Bool {
        guard let chord = ShortcutChord(event: event) else { return false }
        let role: ReviewWindow = surfaceMode == .grid ? .contactSheet : .preview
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
        return routeReviewKey(ReviewKeyEvent(chord: chord, repeating: event.isARepeat), surface: surface,
                              mode: surfaceMode, verticalGridStep: verticalGridStep,
                              composing: (window?.firstResponder as? NSTextView)?.hasMarkedText() == true)
    }
}
