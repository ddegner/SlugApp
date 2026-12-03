import AppKit
import Combine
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

enum ReviewWindow: String {
    case contactSheet = "review"
    case preview = "preview"
}

enum ReviewMarkValue: Equatable {
    case rating(Int)
    case label(LocalLabel)

    var rating: Int? {
        if case let .rating(number) = self { return number }
        return nil
    }

    func changesSameField(as other: Self) -> Bool {
        switch (self, other) {
        case (.rating, .rating), (.label, .label): true
        default: false
        }
    }

    var patch: XMPPatch {
        switch self {
        case .rating(let number): XMPPatch(rating: .set(number))
        case .label(let label): XMPPatch(label: label == .none ? .clear : .set(label.title))
        }
    }
}

struct ReviewMarkRequest {
    let value: ReviewMarkValue
    let surfaceMode: ReviewMode
    let policy: MetadataWritePolicy
    var isSelection = false
    var presentedRating = false
}

struct MetadataDraft: Codable, Equatable, Sendable {
    let source: PhotoFile
    var snapshot: XMPSnapshot
    var baseline: XMPMetadata
    var value: XMPMetadata
    var invalidKeywordInput: String? = nil

    var changedKeywords: [String]? {
        func nonblank(_ values: [String]) -> [String] {
            values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let edited = nonblank(value.keywords)
        return edited == nonblank(baseline.keywords) ? nil : edited
    }

    var isDirty: Bool {
        var comparison = value
        comparison.keywords = baseline.keywords
        return invalidKeywordInput != nil || comparison != baseline || changedKeywords != nil
    }
}

struct HandoffAdmissionError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

@MainActor @Observable
final class Workspace {
    typealias FolderScanner = (URL, [PhotoCapture]?, (@Sendable (FolderScanMilestone) -> Void)?)
        -> AsyncThrowingStream<FolderScan, any Error>

    @ObservationIgnored let access: FolderAccess
    @ObservationIgnored let media: MediaPipeline
    @ObservationIgnored let metadata: XMPStore
    @ObservationIgnored let ratingReader: XMPStore
    @ObservationIgnored let readReviewMarkBatch: ReviewMarkBatchReader
    @ObservationIgnored let embeddingMetadataWriter: XMPStore
    @ObservationIgnored let metadataEmbeddingJournal: MetadataEmbeddingJournal
    @ObservationIgnored let metadataImageWriteQueue = MetadataImageWriteQueue()
    @ObservationIgnored var queuedMarkEmbeddings: [String: UUID] = [:]
    @ObservationIgnored var manualMetadataImageWriteID: UUID?
    @ObservationIgnored var metadataBatchSidecarsReady: Set<String> = []
    @ObservationIgnored var metadataRecoveryTabs: Set<UUID> = []
    var metadataRecoveryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let store: WorkspaceStore
    @ObservationIgnored let arrangementStore: ReviewArrangementStore
    @ObservationIgnored let jobLog: JobLog
    @ObservationIgnored let locationPackLibrary: LocationPackLibrary
    @ObservationIgnored var geoapifySession: (key: String, lookup: GeoapifyCityLookup)?
    @ObservationIgnored let captureOneReceiptStore: CaptureOneCatalogReceiptStore
    @ObservationIgnored let captureOneReceiptReadError: String?
    let shortcutLibrary: ShortcutLibrary
    @ObservationIgnored let reviewShortcutSurfaces = ReviewShortcutSurfaces()
    @ObservationIgnored var presentShortcutHelp: (() -> Void)?
    let exports: ExportWorkflow
    @ObservationIgnored let operations: FileOperations?
    @ObservationIgnored let operationsError: String?
    @ObservationIgnored let signposter = OSSignposter(subsystem: "com.degner.framereview", category: "Review")
    @ObservationIgnored private let folderScanner: FolderScanner
    @ObservationIgnored private let usesTargetedFolderRefresh: Bool

    var tabs: [ReviewTab] = []
    @ObservationIgnored var ingestTabActivationRevision = UUID()
    var activeID: UUID? {
        didSet {
            guard activeID != oldValue else { return }
            ingestTabActivationRevision = UUID()
            lastPresentedPreviewTarget = nil
            previewMarkNotice = nil
            if let previous = tabs.first(where: { $0.id == oldValue }) { cancelCustomSort(in: previous) }
            if let tab = activeTab {
                // A parent Contact Sheet and an open subfolder can contain the same captures.
                if tab.completedOnce, tab.canReviewPhotos, tab.scope.filtersByTag || tab.usesFolderReviewMarks {
                    tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
                }
                synchronizeCustomSort(in: tab)
            }
        }
    }
    var recents: [FolderReference] = []
    var favorites: [FolderReference] = []
    var browseFolders: [FolderReference] = []
    var browseFolderRevision = 0
    var folderReconnectProblems: [String: String] = [:]
    var preferences: ReviewPreferences
    var settingsPane: WorkspaceSettingsPane = .review
    var saved: SavedWorkspace
    var ratings: [String: Int] = [:]
    // An empty value is an explicit XMP clear. Missing values may use legacy local labels.
    var portableLabels: [String: String] = [:]
    var drafts: [String: MetadataDraft] = [:]
    var metadataAutosaves: [String: MetadataAutosave] = [:]
    var editorialClipboard: EditorialClipboard?
    var editorialPastes: [String: SingleEditorialPaste] = [:]
    private(set) var editorialDiscardRequest: EditorialDiscardRequest?
    var externalEditorPicker: ExternalEditorPickerRequest?
    var captionFocusRequest: (window: ReviewWindow, token: UUID)?
    var editorialCopyRequest: UUID?
    @ObservationIgnored var editorialCopyTask: Task<Void, Never>?
    var metadataErrors: [String: String] = [:]
    var metadataEmbeddingIssues: [String: [URL: MetadataEmbeddingIssue]] = [:]
    var interruptedMetadataEmbeddings: [UUID: InterruptedMetadataEmbedding] = [:]
    var interruptedSidecarWrites: [String: InterruptedSidecarWrite] = [:]
    private(set) var tagSaveIssue: String?
    private(set) var handoffAdmissionCaptureIDs: Set<String> = []
    var sidecarWriteProblems: [String: (revision: String, message: String)] = [:]
    private(set) var draftCheckpointError: String?
    var metadataPending: Set<String> = [] {
        didSet {
            if !oldValue.isEmpty {
                let released = oldValue.subtracting(metadataPending)
                loadReleasedReviewMarks(released)
                if let tab = activeTab, tab.sort == .custom, released.contains(where: { tab.byID[$0] != nil }) {
                    synchronizeCustomSort(in: tab, forceRefresh: true)
                }
            }
        }
    }
    var metadataEmbeddingRequest: MetadataEmbeddingRequest?
    var metadataEmbeddingProgress: MetadataEmbeddingProgress?
    var reviewMetadataActivity: UUID?
    var visibleMetadataJobs: Set<UUID> = []
    @ObservationIgnored var reviewMetadataWriteCount = 0
    @ObservationIgnored var metadataJobRevealTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let metadataProgressDelay: Duration
    var captureOneCatalogRequest: CaptureOneCatalogRequest?
    var captureOneCatalogStatus: JobStatus?
    var captureOneCatalogReceipts: [UUID: CaptureOneCatalogReceipt]
    @ObservationIgnored var captureOneCatalogTask: Task<Void, Never>?
    @ObservationIgnored var captureOneCatalogSubmitted = false
    var batchTemplateExecutions: [BatchTemplateExecution] = []
    let selectionMetadataState = SelectionMetadataState()
    private(set) var workspaceRecoveryNotices: [WorkspaceStateNotice]
    private(set) var noticeWindow: ReviewWindow?
    var notice: String? {
        didSet {
            if notice == nil {
                noticeWindow = nil
            } else if noticeWindow == nil {
                noticeWindow = visibleNoticeWindow
            }
        }
    }
    var dialog: TransferDraft? {
        didSet {
            if oldValue !== dialog {
                oldValue?.cancelIngestScans()
                oldValue?.cancelPreview()
                transferWindow = nil
                if let window = dialog?.purpose.window { presentTransferWindow?(window) }
            }
            if dialog?.purpose == .rename, dialog?.inlineRenameStem == nil,
               contactSheetWindow?.isVisible != true || keyReviewWindow == .preview { showGrid() }
        }
    }
    var showTemplateEditor = false
    var pairedJPEGImport: PairedJPEGImportRequest?
    var filenameFindRequest = UUID()
    var transferReservations: [UUID: TransferReservation]? {
        didSet {
            guard oldValue == nil, transferReservations != nil else { return }
            for tab in tabs where tab.completedOnce { recoverMetadataEmbeddings(in: tab) }
        }
    }
    var currentJob: FileJob? {
        didSet { currentJobSummary = currentJob?.summary }
    }
    private(set) var currentJobSummary: FileJobSummary?
    var liveTransferProgress: LiveTransferProgress?
    var runningTransferItems: [UUID: FileJobItem] = [:]
    var operationMessage: String?
    var transferStopRequested = false
    var jobOutcomes: [JobStatus] = []
    private let reviewOpenedAt = Date()
    var activityDetailsWindow: ReviewWindow?
    @ObservationIgnored private weak var activityReturnResponder: NSView?
    @ObservationIgnored private var activityKeyboardDismissal: ReviewWindow?
    private(set) var footerErrors: [JobLogEvent] = []
    private(set) var footerLogStorageError: String?
    @ObservationIgnored private var footerIssuesTask: Task<Void, Never>?
    let jobActivityClock = ReviewJobActivityClock()
    var readingFolderListings: [UUID: String] = [:]
    @ObservationIgnored var jobOutcomeExpirations: [UUID: Task<Void, Never>] = [:]
    var runningTransfer = false

    private enum QuitPhase { case idle, confirming, stopping }
    @ObservationIgnored private var quitPhase = QuitPhase.idle
    var isQuitting: Bool { quitPhase != .idle }
    var isStoppingTransferForQuit: Bool { quitPhase == .stopping }

    @ObservationIgnored var transferTask: Task<Void, Never>?
    @ObservationIgnored var transferCommitTask: Task<Void, Never>?
    @ObservationIgnored var historyTask: Task<Void, Never>?
    @ObservationIgnored var sidebarFolderTask: Task<Void, Never>?
    @ObservationIgnored var jobLeases: [UUID: [FolderLease]] = [:]
    @ObservationIgnored var ratingVersions: [String: String] = [:]
    @ObservationIgnored var knownLabelIDs: Set<String> = []
    @ObservationIgnored var draftVersions: [String: MetadataDraftRevision] = [:]
    @ObservationIgnored var metadataWriteGeneration: [String: Int] = [:]
    @ObservationIgnored var focusedMetadataWrites: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var metadataEmbeddingRefresh: MetadataEmbeddingRefresh?
    @ObservationIgnored var recoveredDraftIDs: Set<String> = []
    var requestedMarks: [String: ReviewMarkRequest] = [:]
    var followingMarks: [String: ReviewMarkRequest] = [:]
    @ObservationIgnored var presentReviewWindow: ((ReviewWindow) -> Void)?
    @ObservationIgnored var presentTransferWindow: ((TransferWindow) -> Void)?
    @ObservationIgnored var presentExportWindow: (() -> Void)?
    @ObservationIgnored var presentJobLogWindow: (() -> Void)?
    var jobLogRequest = JobLogRequest(jobID: nil)
    @ObservationIgnored var dismissPreviewWindow: (() -> Void)?
    @ObservationIgnored weak var contactSheetWindow: NSWindow?
    @ObservationIgnored weak var previewWindow: NSWindow?
    let previewPresentation = PreviewPresentation()
    @ObservationIgnored weak var previewSession: PreviewSession?
    @ObservationIgnored weak var previewCommands: PreviewCommandContext?
    @ObservationIgnored var lastPresentedPreviewTarget: PreviewMarkTarget?
    var previewMarkNotice: UUID?
    @ObservationIgnored weak var jobLogWindow: NSWindow?
    @ObservationIgnored weak var transferReconnectOwner: NSWindow?
    private(set) var transferReconnectKeyRevision = 0
    var transferReconnectPanel: NSOpenPanel?
    @ObservationIgnored private weak var transferWindow: NSWindow?
    @ObservationIgnored private var reviewNotifications: Set<AnyCancellable> = []
    @ObservationIgnored private var reviewFolderCheckTask: Task<Void, Never>?
    @ObservationIgnored private var reviewFolderCheckInFlight = false
    @ObservationIgnored private var nextViewportCheck = 0

    var toolbarVisibility: [ReviewWindow: Bool] = [:]
    @ObservationIgnored var sidecarOnlyJPEGRevisions: [URL: String] = [:]
    var dropJobStatus: JobStatus?
    @ObservationIgnored var dropTransferTask: Task<Void, Never>?
    @ObservationIgnored private var folderRenameTask: Task<Void, Never>?
    private var folderRenameInProgress = false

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
    var lastPicker: NSOpenPanel? {
        didSet {
            if oldValue !== lastPicker { transferPickerDraftID = nil }
        }
    }
    private var transferPickerDraftID: UUID?

    var hasReviewModal: Bool {
        let hasWorkflowPicker = transferPickerDraftID != nil && transferPickerDraftID == dialog?.id
        let hasReviewPicker = lastPicker != nil && !hasWorkflowPicker
        return selectionMetadataState.departure != nil || editorialDiscardRequest != nil || externalEditorPicker != nil
            || folderRenameInProgress || dialog?.purpose == .rename || noticeWindow != nil || hasReviewPicker || showTemplateEditor
            || metadataEmbeddingRequest != nil || captureOneCatalogRequest != nil || pairedJPEGImport != nil
    }

    func permitsReviewInteraction(in window: NSWindow) -> Bool {
        !hasReviewModal && window !== transferWindow && window !== jobLogWindow
            && window.attachedSheet == nil
            && window.sheetParent == nil && NSApp?.modalWindow == nil
    }

    func permitsReviewCommands(in window: NSWindow) -> Bool {
        (window === contactSheetWindow || window === previewWindow) && permitsReviewInteraction(in: window)
    }

    func registerTransferWindow(_ window: NSWindow, for draft: TransferDraft) {
        guard dialog === draft, draft.purpose.window != nil else { return }
        transferWindow = window
    }

    func transferWindow(for draft: TransferDraft) -> NSWindow? {
        dialog === draft ? transferWindow : nil
    }

    func fitIngestWindow(for draft: TransferDraft, overflow: CGFloat) {
        guard draft.purpose == .ingest, !draft.committing, overflow > 2,
              let window = transferWindow(for: draft), !window.inLiveResize,
              let usable = window.screen?.visibleFrame else { return }
        var frame = window.frame
        let newHeight = min(frame.height + overflow.rounded(.up), usable.height)
        guard newHeight > frame.height else { return }
        frame.origin.y = max(usable.minY, min(frame.maxY, usable.maxY) - newHeight)
        frame.size.height = newHeight
        window.setFrame(frame, display: true)
    }

    func hasTransferPicker(for draft: TransferDraft) -> Bool {
        transferPickerDraftID == draft.id
    }

    func canEditTransferDraft(_ draft: TransferDraft) -> Bool {
        dialog === draft && !isQuitting && !draft.preparing && !draft.committing && !hasTransferPicker(for: draft)
            && draft.plan == nil && draft.copyPreview == nil && draft.ingestPreview == nil
    }

    func registerTransferPicker(_ picker: NSOpenPanel, for draft: TransferDraft) -> NSWindow? {
        guard lastPicker == nil, externalEditorPicker == nil, canEditTransferDraft(draft), let window = transferWindow(for: draft),
              window.isVisible, window.attachedSheet == nil else { return nil }
        lastPicker = picker
        transferPickerDraftID = draft.id
        return window
    }

    func finishFolderPicker(_ picker: NSOpenPanel, for draft: TransferDraft?) -> Bool {
        guard lastPicker === picker, transferPickerDraftID == draft?.id else { return false }
        lastPicker = nil
        return draft.map(canEditTransferDraft) ?? true
    }

    func cancelTransferDraft(_ draft: TransferDraft, closeNativeWindow: Bool = true) {
        guard !draft.committing else { return }
        finishTransferDraft(draft, closeNativeWindow: closeNativeWindow)
    }

    func finishTransferDraft(_ draft: TransferDraft, closeNativeWindow: Bool = true) {
        guard dialog === draft, !hasTransferPicker(for: draft) else { return }
        let window = closeNativeWindow ? transferWindow(for: draft) : nil
        dialog = nil
        window?.close()
    }
    @ObservationIgnored var writeTask: Task<Void, Never>?
    @ObservationIgnored private var tagWriteRevision = 0
    @ObservationIgnored private var savedTagWriteRevision = 0
    @ObservationIgnored private var pendingWorkspaceSave: SavedWorkspace?
    @ObservationIgnored private(set) var workspaceSaveError: String?
    @ObservationIgnored var arrangementWrites: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var pendingArrangements: [String: ReviewArrangement] = [:]
    @ObservationIgnored private var reviewSessions: [SavedReviewSession]
    @ObservationIgnored private var reviewSessionsDirty = false
    @ObservationIgnored private var reviewSessionSaveTimer: Task<Void, Never>?
    @ObservationIgnored private var reviewSessionWrite: Task<Void, Never>?
    @ObservationIgnored private var reviewSessionWriteRevision = 0
    @ObservationIgnored private var reviewSessionSaveError: String?
    @ObservationIgnored private var dirtyDrafts: [String: MetadataDraft] = [:]
    @ObservationIgnored private var draftRevision = 0
    @ObservationIgnored private var checkpointRevision = 0
    @ObservationIgnored private var draftCheckpointTimer: Task<Void, Never>?
    @ObservationIgnored private var draftCheckpoint: Task<Bool, Never>?
    @ObservationIgnored private var draftReadError: String?

    var activeTab: ReviewTab? { tabs.first { $0.id == activeID } }
    var activeFolderIsFavorite: Bool {
        guard let tab = activeTab else { return false }
        return favorites.contains { $0.path == tab.lease.url.path }
    }
    var focusedCapture: PhotoCapture? { activeTab?.focused }
    var currentSelection: [PhotoCapture] {
        guard let tab = activeTab, tab.canReviewPhotos else { return [] }
        let visible = tab.visible
        return tab.selection.compactMap { tab.position[$0] }.sorted().map { visible[$0] }
    }
    var canHandoff: Bool {
        guard canOpenHandoff else { return false }
        let selection = currentSelection
        return !selection.isEmpty && selection.allSatisfy { deliveryHandoffBlock(for: $0) == nil }
    }

    var canBeginDelivery: Bool {
        guard canOpenHandoff else { return false }
        let selection = currentSelection
        return !selection.isEmpty && selection.allSatisfy { !$0.hasAmbiguousCompanions && transferBlock(for: $0) == nil }
    }

    private var canOpenHandoff: Bool {
        dialog == nil && activeTab?.isLoading == false && !runningTransfer && !exports.isWorking
            && captureOneCatalogStatus == nil
    }

    func handoffBlock(for capture: PhotoCapture) -> String? {
        if capture.hasAmbiguousCompanions { return "Resolve the file companions for \(capture.filename)." }
        if !metadataRecoveryTasks.isEmpty,
           tabs.contains(where: { metadataRecoveryTasks[$0.id] != nil && $0.byID[capture.id] != nil }) {
            return Self.metadataInspectionMessage
        }
        if metadataPending.contains(capture.id) { return "Wait for the metadata save for \(capture.filename)." }
        if interruptedSidecarWrites[capture.id] != nil { return "\(capture.filename). \(InterruptedSidecarWrite.message)" }
        if let block = imageOnlyRecoveryBlock(for: capture) { return block }
        if drafts[capture.id]?.isDirty == true { return "Save the metadata draft for \(capture.filename) first." }
        if let error = metadataErrors[capture.id] { return "\(capture.filename). \(error)" }
        return transferBlock(for: capture)
    }

    func deliveryHandoffBlock(for capture: PhotoCapture) -> String? {
        if selectionMetadataWriteInProgress(for: capture) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if let block = selectionHandoffBlock(for: capture) { return block }
        if editorialPastes[capture.id] != nil { return "Save the metadata paste for \(capture.filename) first." }
        return handoffBlock(for: capture)
    }

    func awaitMetadataForDelivery(_ captures: [PhotoCapture]) async throws {
        try Task.checkCancellation()
        if !metadataRecoveryTasks.isEmpty {
            let ids = Set(captures.map(\.id))
            for tab in tabs where ids.contains(where: { tab.byID[$0] != nil }) {
                await metadataRecoveryTasks[tab.id]?.value
            }
        }
        await awaitSelectionMetadataWrites(for: captures)
        try Task.checkCancellation()
        try await flushMetadataAutosaves(for: captures)
        try Task.checkCancellation()
    }

    func needsDeliveryMetadataWait(for captures: [PhotoCapture]) -> Bool {
        captures.contains {
            metadataPending.contains($0.id) || drafts[$0.id]?.isDirty == true
                || selectionMetadataWriteInProgress(for: $0)
        }
    }

    func advanceHandoffMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        dialog?.advanceCopyMetadataCapture(id, updating: update)
        exports.draft?.advanceMetadataCapture(id, updating: update)
    }

    func admitHandoff(_ captures: [PhotoCapture], copyPlan: PhotoCopyPreview? = nil) throws {
        if let copyPlan, let block = copyPlanBlock(for: copyPlan) {
            throw HandoffAdmissionError(reason: block)
        }
        if let block = captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
            throw HandoffAdmissionError(reason: block)
        }
        handoffAdmissionCaptureIDs = Set(captures.map(\.id))
    }

    func releaseHandoffAdmission() {
        handoffAdmissionCaptureIDs.removeAll()
    }

    var canRename: Bool { renameSelectionProblem == nil }

    var renameSelectionProblem: String? {
        guard let tab = activeTab, !currentSelection.isEmpty else { return "Select photos to rename." }
        guard tab.canWrite else { return "Rename requires a writable local APFS folder." }
        guard canOpenHandoff else { return "Wait for the current operation to finish before renaming." }
        return currentSelection.lazy.compactMap { self.renameDraftBlock(for: $0) }.first
    }

    func renameDraftBlock(for capture: PhotoCapture) -> String? {
        tagSaveIssue ?? deliveryHandoffBlock(for: capture)
    }

    init(
        supportDirectory: URL? = nil,
        folderScanner: FolderScanner? = nil,
        transferFault: @escaping FileOperations.FaultInjection = { _, _ in },
        folderAccess: FolderAccess? = nil,
        metadataWriter: XMPStore = XMPStore(),
        embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility),
        readReviewMarkBatch: ReviewMarkBatchReader? = nil,
        metadataProgressDelay: Duration = .milliseconds(500)
    ) {
        self.folderScanner = folderScanner ?? { PhotoLibrary.scan($0, previousCaptures: $1, observe: $2) }
        usesTargetedFolderRefresh = folderScanner == nil
        metadata = metadataWriter
        self.embeddingMetadataWriter = embeddingMetadataWriter
        self.metadataProgressDelay = metadataProgressDelay
        let ratingReader = XMPStore(qos: .utility)
        self.ratingReader = ratingReader
        self.readReviewMarkBatch = readReviewMarkBatch ?? { try await ratingReader.readReviewMarks(for: $0) }
        access = folderAccess ?? FolderAccess()
        let manager = FileManager.default
        let support = supportDirectory ?? manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Frame Review", isDirectory: true)
        let cache = supportDirectory?.appendingPathComponent("Cache", isDirectory: true) ?? manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Frame Review", isDirectory: true)
        let stateFile = WorkspaceStateFile(url: support.appendingPathComponent("Workspace.json"), name: "workspace state")
        let sessionsFile = WorkspaceStateFile(
            url: support.appendingPathComponent("ReviewSessions.json"), name: "folder review sessions"
        )
        let draftsURL = support.appendingPathComponent("MetadataDrafts.json")
        metadataEmbeddingJournal = MetadataEmbeddingJournal(folder: support.appending(
            path: "MetadataWrites", directoryHint: .isDirectory
        ))
        let restoredState = stateFile.load(default: SavedWorkspace())
        let restoredSessions = sessionsFile.load(default: [SavedReviewSession]())
        saved = restoredState.value
        reviewSessions = Array(restoredSessions.value.prefix(48))
        workspaceRecoveryNotices = [restoredState.notice, restoredSessions.notice].compactMap { $0 }
        store = WorkspaceStore(
            workspaceFile: stateFile, reviewSessionsFile: sessionsFile, draftsURL: draftsURL,
            workspaceWriteBlock: restoredState.writeBlock, reviewSessionsWriteBlock: restoredSessions.writeBlock
        )
        shortcutLibrary = ShortcutLibrary(fileURL: support.appendingPathComponent("KeyboardShortcuts.json"))
        arrangementStore = ReviewArrangementStore(support: support)
        jobLog = JobLog(fileURL: support.appending(path: "Jobs.log"))
        locationPackLibrary = LocationPackLibrary(directory: support.appending(path: "Location Data", directoryHint: .isDirectory))
        let receiptStore = CaptureOneCatalogReceiptStore(url: support.appending(path: "CaptureOneCatalogs.json"))
        captureOneReceiptStore = receiptStore
        let captureOneSources: Set<URL>?
        do {
            let receipts = try receiptStore.load()
            captureOneCatalogReceipts = receipts
            captureOneReceiptReadError = nil
            captureOneSources = Set(receipts.values.flatMap(\.originals))
            jobOutcomes = receipts.values.sorted { $0.startedAt > $1.startedAt }.compactMap(\.unverifiedStatus)
        } catch {
            captureOneCatalogReceipts = [:]
            captureOneReceiptReadError = error.localizedDescription
            captureOneSources = nil
        }
        exports = ExportWorkflow(root: support.appending(path: "Export", directoryHint: .isDirectory), jobLog: jobLog)
        media = MediaPipeline(cacheDirectory: cache)
        if let data = UserDefaults.standard.data(forKey: "reviewPreferences"),
           let decoded = try? JSONDecoder().decode(ReviewPreferences.self, from: data) {
            preferences = decoded
        } else {
            preferences = ReviewPreferences()
        }
        do {
            try manager.createDirectory(at: support, withIntermediateDirectories: true)
            operations = try FileOperations(journalURL: support.appendingPathComponent("Transfers.sqlite"),
                                            captureOneProtectedSources: captureOneSources, fault: transferFault)
            operationsError = nil
        } catch {
            operations = nil
            operationsError = error.localizedDescription
        }
        do {
            let restored = try JSONDecoder().decode([String: MetadataDraft].self, from: Data(contentsOf: draftsURL))
            dirtyDrafts = restored.filter { $0.value.isDirty }
            drafts = dirtyDrafts
            recoveredDraftIDs = Set(dirtyDrafts.keys)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A new workspace has no local drafts yet.
        } catch {
            draftReadError = "Local caption drafts could not be opened. \(error.localizedDescription)"
            notice = draftReadError
        }
        syncReferences()
    }

    isolated deinit {
        footerIssuesTask?.cancel()
    }

    func syncReferences() {
        recents = access.recent
        favorites = access.favorites
        browseFolders = access.browseFolders
    }

    func savePreferences() {
        UserDefaults.standard.set(try? JSONEncoder().encode(preferences), forKey: "reviewPreferences")
    }

    func dismissWorkspaceRecoveryNotice(_ id: URL) {
        workspaceRecoveryNotices.removeAll { $0.id == id && !$0.blocksSaving }
    }

    func saveWorkspace() { queueWorkspaceSave(retryingTags: false) }

    func saveTagChanges() {
        tagWriteRevision += 1
        saveWorkspace()
    }

    func retryTagSave() {
        guard tagSaveIssue != nil else { return }
        queueWorkspaceSave(retryingTags: true)
    }

    private func queueWorkspaceSave(retryingTags: Bool) {
        pendingWorkspaceSave = saved
        guard writeTask == nil, tagSaveIssue == nil || retryingTags else { return }
        writeTask = Task {
            defer { writeTask = nil }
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
    }

    func prepareToQuit(
        confirmExport: @escaping @MainActor (_ includesTransfer: Bool) -> Bool = { _ in true },
        confirmCaptureOne: @escaping @MainActor () -> Bool = { true },
        confirmDiscardEditorialEdits: (@MainActor () -> Bool)? = nil,
        confirmUnsavedReviewState: (@MainActor (String) -> Bool)? = nil,
        confirmStop: @escaping @MainActor () -> Bool
    ) -> Task<Bool, Never> {
        quitPhase = .confirming
        return Task {
            guard editorialDiscardRequest == nil, !hasUncommittedSelectionMetadata(),
                  !hasPendingEditorialPastes() || confirmDiscardEditorialEdits?() == true else {
                resumeAfterCancelledQuit()
                return false
            }
            let hasTransfer = transferTask != nil || transferCommitTask != nil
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
            await endCaptureOneWaitForQuit()
            stopTransfer()
            await exports.stopForQuit()
            // An accepted job may still be committing. Its worker starts cancelled while quitting.
            await transferCommitTask?.value
            await transferTask?.value
            await dropTransferTask?.value
            await folderRenameTask?.value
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
        guard sessions != nil || workspace != nil || transferCommit != nil || !focusedMetadataWrites.isEmpty
                || !metadataRecoveryTasks.isEmpty || draftRevision != checkpointRevision
                || draftCheckpoint != nil || !pendingArrangements.isEmpty || tagSaveIssue != nil else { return nil }
        return Task {
            await sessions?.value
            await workspace?.value
            await transferCommit?.value
            repeat {
                while let recovery = metadataRecoveryTasks.values.first { await recovery.value }
                while let write = focusedMetadataWrites.values.first { await write.value }
                await writeTask?.value
                if let checkpoint = flushMetadataDrafts(), !(await checkpoint.value) {
                    notice = draftCheckpointError ?? "Couldn’t save local caption drafts."
                    return false
                }
            } while writeTask != nil || !metadataRecoveryTasks.isEmpty
                || !focusedMetadataWrites.isEmpty || draftRevision != checkpointRevision
            guard await flushArrangementSaves() else { return false }
            if let workspaceSaveError, store.workspaceWriteBlock == nil {
                if tagSaveIssue == nil { notice = workspaceSaveError }
                return false
            }
            let sessionsError = reviewSessionsDirty ? reviewSessionSaveError ?? "Couldn’t save folder review sessions." : nil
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
        if let draft {
            drafts[id] = draft
        } else if drafts[id] != nil {
            drafts.removeValue(forKey: id)
        }
        let dirty = draft.flatMap { $0.isDirty ? $0 : nil }
        if dirty == nil { recoveredDraftIDs.remove(id) }
        guard dirtyDrafts[id] != dirty else { return }
        dirtyDrafts[id] = dirty
        draftRevision += 1
        guard draftCheckpointTimer == nil, draftCheckpoint == nil else { return }
        draftCheckpointTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) }
            catch { return }
            _ = self?.flushMetadataDrafts()
        }
    }

    func flushMetadataDrafts() -> Task<Bool, Never>? {
        draftCheckpointTimer?.cancel()
        draftCheckpointTimer = nil
        if let draftCheckpoint { return draftCheckpoint }
        guard draftRevision != checkpointRevision else { return nil }
        draftCheckpoint = Task { [weak self, store] in
            guard let self else { return false }
            defer { draftCheckpoint = nil }
            if let draftReadError {
                if dirtyDrafts.isEmpty {
                    checkpointRevision = draftRevision
                    return true
                }
                draftCheckpointError = draftReadError
                return false
            }
            while checkpointRevision != draftRevision {
                let revision = draftRevision
                do {
                    try await store.saveMetadataDrafts(dirtyDrafts)
                    checkpointRevision = revision
                } catch {
                    draftCheckpointError = "Couldn’t save local caption drafts. \(error.localizedDescription)"
                    return false
                }
            }
            draftCheckpointError = nil
            return true
        }
        return draftCheckpoint
    }

    private func observeReviewSession(_ tab: ReviewTab) {
        withObservationTracking {
            _ = tab.reviewSession
            _ = tab.layoutGeneration
        } onChange: { [weak self, weak tab] in
            Task { @MainActor in
                guard let self, let tab, self.tabs.contains(where: { $0 === tab }) else { return }
                self.observeReviewSession(tab)
                self.scheduleReviewSessionSave()
            }
        }
    }

    private func scheduleReviewSessionSave() {
        guard reviewSessionSaveTimer == nil else { return }
        reviewSessionSaveTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) }
            catch { return }
            self?.reviewSessionSaveTimer = nil
            _ = self?.flushReviewSessions()
        }
    }

    func flushReviewSessions() -> Task<Void, Never>? {
        reviewSessionSaveTimer?.cancel()
        reviewSessionSaveTimer = nil
        for tab in tabs { rememberReviewSession(tab) }
        return writeReviewSessions()
    }

    private func rememberReviewSession(_ tab: ReviewTab) {
        let snapshot = tab.reviewSession
        if let index = reviewSessions.firstIndex(where: { $0.folderPath == snapshot.folderPath }) {
            guard reviewSessions[index] != snapshot else { return }
            reviewSessions.remove(at: index)
        }
        reviewSessions.insert(snapshot, at: 0)
        if reviewSessions.count > 48 { reviewSessions.removeLast() }
        reviewSessionsDirty = true
    }

    private func writeReviewSessions() -> Task<Void, Never>? {
        guard reviewSessionsDirty else { return reviewSessionWrite }
        let snapshot = reviewSessions
        let previous = reviewSessionWrite
        reviewSessionsDirty = false
        reviewSessionWriteRevision += 1
        let revision = reviewSessionWriteRevision
        let writer = Task { [weak self, store] in
            await previous?.value
            defer {
                if self?.reviewSessionWriteRevision == revision { self?.reviewSessionWrite = nil }
            }
            do {
                try await store.saveReviewSessions(snapshot)
                if self?.reviewSessionWriteRevision == revision { self?.reviewSessionSaveError = nil }
            } catch {
                if self?.reviewSessionWriteRevision == revision {
                    self?.reviewSessionsDirty = true
                    self?.reviewSessionSaveError = "Couldn’t save folder review sessions. \(error.localizedDescription)"
                }
                Logger(subsystem: "com.degner.framereview", category: "Review")
                    .error("Could not save folder review sessions. \(error.localizedDescription)")
            }
        }
        reviewSessionWrite = writer
        return writer
    }

    func pickFolder(
        _ title: String, prompt: String = "Choose Folder", profile: FolderOpenProfile? = nil,
        transferDraft: TransferDraft? = nil,
        onChoice: @escaping @MainActor (URL) -> Void
    ) {
        pickFolders(title, prompt: prompt, profile: profile, transferDraft: transferDraft) { urls in
            if let first = urls.first { onChoice(first) }
        }
    }

    func pickFolders(
        _ title: String, prompt: String, startingAt: URL? = nil, multiple: Bool = false,
        allowingNewFolders: Bool = true,
        profile: FolderOpenProfile? = nil, transferDraft: TransferDraft? = nil, onCancel: (@MainActor () -> Void)? = nil,
        onChoice: @escaping @MainActor ([URL]) -> Void
    ) {
        guard lastPicker == nil, externalEditorPicker == nil else { onCancel?(); return }
        let picker = NSOpenPanel()
        picker.title = title
        picker.prompt = prompt
        picker.directoryURL = startingAt
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = multiple
        picker.canCreateDirectories = allowingNewFolders
        let presentingWindow: NSWindow?
        if let transferDraft {
            guard let owner = registerTransferPicker(picker, for: transferDraft) else { onCancel?(); return }
            presentingWindow = owner
        } else {
            presentingWindow = nil
            lastPicker = picker
        }
        let finish: @Sendable (NSApplication.ModalResponse) -> Void = { [weak self, weak picker] response in
            MainActor.assumeIsolated {
                guard let self, let picker, self.finishFolderPicker(picker, for: transferDraft) else { return }
                if response == .OK { profile?.record(.pickerAccepted) }
                let urls = picker.urls
                if response == .OK, !urls.isEmpty { onChoice(urls) }
                else { onCancel?() }
            }
        }
        if let presentingWindow { picker.beginSheetModal(for: presentingWindow, completionHandler: finish) }
        else { picker.begin(completionHandler: finish) }
    }

    func openFolder() {
        openFolder(fromSidebar: false)
    }

    func openFolder(fromSidebar: Bool) {
        guard !hasReviewModal, !isQuitting, !transferReconnectIsKey else { return }
        if !fromSidebar, keyReviewWindow == .preview { showGrid() }
        let profile = FolderOpenProfile.enabled ? FolderOpenProfile() : nil
        pickFolder("Open a photo folder", prompt: "Open Folder", profile: profile) { [weak self] url in
            guard let self else { return }
            profile?.record(.authorizationStarted)
            openReviewFolder(FolderLease(url), profile: profile)
            showGrid()
            refreshHistory()
        }
    }

    var canAcceptFolderMove: Bool {
        canAcceptPhotoDrop && operations != nil && folderRenameTask == nil
            && !exports.isWorking && captureOneCatalogTask == nil && dialog == nil
    }

    @discardableResult
    func moveDroppedFolders(_ drop: ReviewFolderDrop) -> Bool {
        guard canAcceptFolderMove, let operations, folderMoveBlock(drop.moves) == nil else { return false }
        // Recheck the exact proposal shown by the cursor, including all directory identities.
        guard drop.moves.allSatisfy({
            (try? FileOperations.previewReviewFolderMove($0.source, into: drop.destination.url)) == $0
        }) else { return false }
        let id = UUID()
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing,
                                  destination: drop.destination.url.path, titleOverride: "Moving Folders")
        dropTransferTask = Task {
            defer {
                folderRenameInProgress = false
                dropJobStatus = nil
                dropTransferTask = nil
                withExtendedLifetime(drop) {}
            }
            do {
                try await awaitMetadataForDelivery(folderMoveCaptures(drop.moves))
                guard !isQuitting, !hasReviewModal, !runningTransfer, !exports.isWorking,
                      captureOneCatalogTask == nil, dialog == nil else { return }
                if let block = folderMoveBlock(drop.moves) { throw HandoffAdmissionError(reason: block) }
                folderRenameInProgress = true
                for (index, move) in drop.moves.enumerated() {
                    let canonicalSource = reviewDirectory(for: move.source)
                    let caseSensitive = PhotoLibrary.caseSensitiveNames(at: canonicalSource)
                    try await operations.moveReviewFolder(move)
                    let lease = FolderLease(move.destination, parent: drop.destination)
                    relocateReviewFolder(from: drop.sources[index].url, into: lease,
                                         canonicalSource: canonicalSource, caseSensitive: caseSensitive)
                }
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done,
                                         destination: drop.destination.url.path, titleOverride: "Folders Moved"))
            } catch {
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: .failed,
                                         destination: drop.destination.url.path,
                                         message: error.localizedDescription, titleOverride: "Move Folders"))
            }
        }
        return true
    }

    func renameFolderInline(_ tab: ReviewTab, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = tab.lease.url
        guard !isQuitting, !hasReviewModal, activeTab === tab, tab.canWrite, name != source.lastPathComponent else { return }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.utf8.contains(0) else {
            notice = "Enter a valid folder name."
            return
        }
        if deferSelectionMetadataDeparture(resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.renameFolderInline(tab, name: name)
        }) { return }
        guard let identity = FolderScanRootIdentity.identity(at: source) else { return }
        let parentURL = source.deletingLastPathComponent()
        let destination = parentURL.appendingPathComponent(name, isDirectory: true)
        if let parent = try? access.authorization(for: parentURL) {
            performFolderRename(tab, source: source, destination: destination, identity: identity, parent: parent)
        } else {
            pickFolders("Authorize the parent folder to rename “\(source.lastPathComponent)”",
                        prompt: "Allow Rename", startingAt: parentURL, allowingNewFolders: false) { [weak self, weak tab] urls in
                guard let self, let tab, let url = urls.first, url.standardizedFileURL.path == parentURL.path else {
                    self?.notice = "Choose the parent folder to authorize the rename."
                    return
                }
                performFolderRename(tab, source: source, destination: destination, identity: identity,
                                    parent: access.authorize(url))
            }
        }
    }

    private func performFolderRename(_ tab: ReviewTab, source: URL, destination: URL,
                                     identity: FolderScanRootIdentity, parent: FolderLease) {
        guard let operations, !hasReviewModal, !isQuitting, !runningTransfer, !exports.isWorking,
              dropJobStatus == nil, folderRenameTask == nil, tab.lease.url == source, activeTab === tab else { return }
        let sourcePrefix = source.path + "/"
        let affected = tabs.filter { $0.lease.url.path == source.path || $0.lease.url.path.hasPrefix(sourcePrefix) }
        let captures = affected.flatMap(\.captures)
        let originalLease = tab.lease
        folderRenameTask = Task {
            defer { folderRenameTask = nil }
            do {
                try await awaitMetadataForDelivery(captures)
                guard !hasReviewModal, !isQuitting, !runningTransfer, !exports.isWorking, dropJobStatus == nil,
                      tab.lease === originalLease, activeTab === tab,
                      affected.allSatisfy({ candidate in tabs.contains(where: { $0 === candidate }) }) else { return }
                if let block = affected.lazy.flatMap(\.captures).compactMap({ self.renameDraftBlock(for: $0) }).first {
                    throw HandoffAdmissionError(reason: block)
                }
                let canonicalSource = reviewDirectory(for: source)
                let oldCase = PhotoLibrary.caseSensitiveNames(at: canonicalSource)
                folderRenameInProgress = true
                defer { folderRenameInProgress = false }
                try await operations.renameReviewFolder(source, to: destination, identity: identity)
                let newLease = FolderLease(destination, parent: parent)
                relocateReviewFolder(from: source, into: newLease,
                                     canonicalSource: canonicalSource, caseSensitive: oldCase)
            } catch {
                showJobOutcome(JobStatus(id: UUID(), workflow: .rename, phase: .failed, destination: source.path,
                                         message: error.localizedDescription, titleOverride: "Rename Folder"))
            }
        }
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
        func relocatedID(_ id: String) -> String {
            relocatedPath(id, from: String(oldIDRoot), to: String(newIDRoot)) ?? id
        }
        let markKeys = saved.marks.keys.filter { relocatedID($0) != $0 }
        for id in markKeys { saved.marks[relocatedID(id)] = saved.marks.removeValue(forKey: id) }
        if let folders = saved.foldersIncludingSubfolders {
            saved.foldersIncludingSubfolders = Set(folders.map { relocatedFolderPath($0) ?? $0 })
        }
        reviewSessions = reviewSessions.map { session in
            guard let path = relocatedFolderPath(session.folderPath) else { return session }
            var position = session.position
            if let id = position?.captureID { position?.captureID = relocatedID(id) }
            return SavedReviewSession(folderPath: path, scope: session.scope, sort: session.sort, reverse: session.reverse,
                                      enabledRatings: session.enabledRatings, enabledColors: session.enabledColors,
                                      query: session.query, position: position,
                                      selectedIDs: session.selectedIDs.map { Set($0.map(relocatedID)) },
                                      customSortSlot: session.customSortSlot)
        }
        reviewSessionsDirty = true
        _ = writeReviewSessions()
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
        if !markKeys.isEmpty { saveTagChanges() } else { saveWorkspace() }
        browseFolderRevision += 1
        syncReferences()
    }

    func openDroppedFolders(_ leases: [FolderLease]) {
        guard !hasReviewModal else { return }
        guard !leases.isEmpty else {
            notice = "Drop a folder to open it in the Contact Sheet."
            return
        }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.openDroppedFolders(leases) }) { return }
        var visited = Set<URL>()
        for lease in leases where visited.insert(lease.url).inserted {
            openReviewFolder(lease)
        }
        showGrid()
        refreshHistory()
    }

    private func openReviewFolder(_ lease: FolderLease, profile: FolderOpenProfile? = nil) {
        access.remember(lease, asRecent: true)
        profile?.record(.authorizationFinished)
        addTab(lease, profile: profile, reauthorizing: true)
    }

    func addTab(_ lease: FolderLease, profile: FolderOpenProfile? = nil, reauthorizing: Bool = false,
                activateTab: Bool = true, restoringPosition: Bool = true) {
        let current = activeTab
        let replacesActiveLease = reauthorizing && current?.lease.url.path == lease.url.path
        let switchesFolder = activateTab && current?.lease.url.path != lease.url.path
        if switchesFolder || replacesActiveLease {
            if deferSelectionMetadataDeparture(resume: { [weak self] in
                self?.addTab(lease, profile: profile, reauthorizing: reauthorizing, activateTab: activateTab,
                             restoringPosition: restoringPosition)
            }) { return }
        }
        if activateTab { cancelSidebarFolderOpen() }
        if let existing = tabs.first(where: { $0.lease.url.path == lease.url.path }) {
            if reauthorizing {
                cancelMetadataEmbedding(for: existing)
                resetArrangement(in: existing)
                existing.replaceLease(lease)
                if activateTab { activeID = existing.id }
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
                syncReferences()
            } else if activateTab {
                activate(existing)
            }
            return
        }
        let session = reviewSessions.first { $0.folderPath == lease.url.path }
        let tab = ReviewTab(lease: lease, session: session, includesSubfolders: folderIncludesSubfolders(at: lease.url))
        if !restoringPosition { tab.cancelPendingReviewPosition() }
        tab.folderOpenProfile = profile
        tabs.append(tab)
        if activateTab { activeID = tab.id }
        observeReviewSession(tab)
        watchFolder(in: tab)
        scan(tab)
        syncReferences()
    }

    private func watchFolder(in tab: ReviewTab) {
        let lease = tab.lease
        let scopeGeneration = tab.folderScopeGeneration
        tab.watcher = FolderEvents(
            folder: lease.url, includingSubfolders: tab.includesSubfolders
        ) { [weak self, weak tab, weak lease] change in
            Task { @MainActor in
                guard let self, let tab, let lease, tab.lease === lease,
                      tab.folderScopeGeneration == scopeGeneration else { return }
                self.scheduleRefresh(tab, change: change)
            }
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

    func activate(_ tab: ReviewTab) {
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
            self?.activate(tab)
        }) { return }
        cancelSidebarFolderOpen()
        activeID = tab.id
        loadFocusedMetadata()
    }

    func close(_ tab: ReviewTab) {
        close(tab, discardingEditorialEdits: false)
    }

    private func close(_ tab: ReviewTab, discardingEditorialEdits: Bool) {
        guard editorialDiscardRequest == nil else { return }
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self, weak tab] in
            guard let tab else { return }
            self?.close(tab)
        }) { return }
        if !discardingEditorialEdits, hasPendingEditorialPastes(in: tab.id) {
            editorialDiscardRequest = EditorialDiscardRequest(tabID: tab.id, window: keyReviewWindow)
            return
        }
        discardSelectionMetadata(in: tab.id)
        editorialPastes = editorialPastes.filter { $0.value.tabID != tab.id || metadataPending.contains($0.key) }
        cancelMetadataEmbedding(for: tab)
        finishMetadataAutosaves(in: tab)
        rememberReviewSession(tab)
        _ = writeReviewSessions()
        tab.pendingFolderRefresh = nil
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
        tab.dateTask?.cancel()
        resetArrangement(in: tab)
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab, clearResult: true)
        tab.watcher = nil
        metadataRecoveryTabs.remove(tab.id)
        tabs.remove(at: index)
        if activeID == tab.id {
            activeID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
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
            (tabID == nil || $0.value.tabID == tabID) && !metadataPending.contains($0.key)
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
        invalidateBrowseFolders(on: volume)
        for tab in reviewTabs(on: volume) {
            metadataRecoveryTabs.remove(tab.id)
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
        invalidateBrowseFolders(on: volume)
        for tab in reviewTabs(on: volume) where tab.isDriveDisconnected && tab.canScanCurrentLease() {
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
        if browseFolders.contains(where: { root in
            root.url.pathComponents.starts(with: path) || root.url.resolvingSymlinksInPath().pathComponents.starts(with: resolved)
        }) {
            browseFolderRevision += 1
        }
    }

    func presentActivityDetails(in role: ReviewWindow) {
        if activityDetailsWindow != role {
            let window = role == .preview ? previewWindow : contactSheetWindow
            activityReturnResponder = window?.firstResponder as? NSView
            if activityReturnResponder == nil, let tab = activeTab {
                activityReturnResponder = role == .preview ? nil : GridSurface.find(in: window?.contentView, for: tab)
            }
            activityKeyboardDismissal = nil
        }
        activityDetailsWindow = role
    }

    func restoreActivityFocusAfterClose(in role: ReviewWindow) {
        guard activityKeyboardDismissal == role else { return }
        activityKeyboardDismissal = nil
        if role == .preview, !(activityReturnResponder is NSTextView), !(activityReturnResponder is NSControl) {
            previewSession?.restoreFocus()
            return
        }
        let owner = role == .preview ? previewWindow : contactSheetWindow
        // Let AppKit finish its default key-view selection before restoring the caller.
        DispatchQueue.main.async { [weak self, weak owner, weak responder = activityReturnResponder] in
            guard let self, activityDetailsWindow == nil, let owner, owner.isKeyWindow,
                  let responder, responder.window === owner else { return }
            owner.makeFirstResponder(responder)
        }
    }

    func dismissActivityDetailsFromKeyboard(in role: ReviewWindow) {
        activityKeyboardDismissal = role
        activityDetailsWindow = nil
    }

    private func monitorFooterIssues() {
        footerIssuesTask = Task { [weak self, jobLog, reviewOpenedAt] in
            for await summary in jobLog.footerSummaries(since: reviewOpenedAt) {
                guard !Task.isCancelled, let self else { return }
                if summary.errors != footerErrors { footerErrors = summary.errors }
                if summary.storageError != footerLogStorageError { footerLogStorageError = summary.storageError }
            }
        }
    }

    func startReviewMonitoring() {
        guard reviewNotifications.isEmpty else { return }
        monitorJobActivity()
        monitorFooterIssues()
        let center = NSWorkspace.shared.notificationCenter
        Publishers.Merge3(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
            center.publisher(for: NSWorkspace.didMountNotification),
            center.publisher(for: NSWorkspace.didUnmountNotification)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] event in
            guard let self else { return }
            let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            if event.name == NSWorkspace.didUnmountNotification, let volume { reviewVolumeDidUnmount(at: volume) }
            if let draft = dialog, draft.purpose == .ingest { refreshIngestMountedVolumes(draft) }
            if let url = volume {
                if event.name == NSWorkspace.didMountNotification {
                    reviewVolumeDidMount(at: url)
                    openIngestForMountedCard(at: url)
                }
                if event.name == NSWorkspace.didUnmountNotification {
                    if let draft = dialog, draft.purpose == .ingest { ingestVolumeDidUnmount(at: url, in: draft) }
                }
            }
            recheckAfterActivation()
            if event.name == NSApplication.didBecomeActiveNotification { startReviewFolderChecks() }
        }
        .store(in: &reviewNotifications)
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reviewFolderCheckTask?.cancel()
                self?.reviewFolderCheckTask = nil
            }
            .store(in: &reviewNotifications)
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let window = event.object as? NSWindow, window.isKeyWindow else { return }
                self?.reviewWindowDidBecomeKey(window)
            }
            .store(in: &reviewNotifications)
        if NSApp?.isActive == true { startReviewFolderChecks() }
        refreshHistory()
    }

    private func startReviewFolderChecks() {
        guard reviewFolderCheckTask == nil else { return }
        reviewFolderCheckTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(250)) }
                catch { return }
                guard let self else { return }
                await checkVisibleReviewFolder()
            }
        }
    }

    private func checkVisibleReviewFolder() async {
        guard NSApp?.isActive == true, let tab = activeTab, canCheckReviewFolder(tab) else { return }
        let windows = [(contactSheetWindow, false), (previewWindow, true)].filter { window, _ in
            window?.isVisible == true && window?.isMiniaturized == false && window?.occlusionState.contains(.visible) == true
        }
        guard !windows.isEmpty else { return }
        let captures = windows.flatMap { window, isPreview -> [PhotoCapture] in
            if isPreview {
                return ((previewSession?.filmstripVisibleIDs ?? []).compactMap { tab.byID[$0] }
                    + [tab.focused, tab.pinned].compactMap { $0 })
            }
            return GridSurface.find(in: window?.contentView, for: tab)?.owner?.capturesInViewport() ?? []
        }
        await checkReviewFolder(in: tab, visible: captures)
    }

    private func canCheckReviewFolder(_ tab: ReviewTab) -> Bool {
        activeID == tab.id && !isQuitting && !tab.includesSubfolders && tab.canReviewPhotos && tab.scanDirectoryRevision != nil
            && !tab.isRenaming && !tab.isLoading && tab.scanTask == nil && tab.pendingFolderRefresh == nil
    }

    func checkReviewFolder(in tab: ReviewTab, visible: [PhotoCapture]) async {
        guard !reviewFolderCheckInFlight, canCheckReviewFolder(tab), let revision = tab.scanDirectoryRevision else { return }
        reviewFolderCheckInFlight = true
        defer { reviewFolderCheckInFlight = false }
        let lease = tab.lease
        var seen: Set<String> = []
        let priority = [tab.focused, tab.pinned].compactMap { $0 }.filter { seen.insert($0.id).inserted }
        let viewport = visible.filter { seen.insert($0.id).inserted }
        // A large display may expose more tiles. Rotate through them over successive checks.
        let count = min(viewport.count, 64 - priority.count)
        let start = nextViewportCheck
        let captures = priority + (0..<count).map { viewport[(start + $0) % viewport.count] }
        nextViewportCheck = viewport.isEmpty ? 0 : (start + count) % viewport.count
        let check = Task.detached(priority: .utility) {
            defer { withExtendedLifetime(lease) {} }
            return try? PhotoLibrary.reviewChanges(in: lease.url, since: revision, checking: captures)
        }
        let change = await withTaskCancellationHandler {
            await check.value
        } onCancel: {
            check.cancel()
        }
        guard !Task.isCancelled, let change, canCheckReviewFolder(tab),
              tab.lease === lease, tab.scanDirectoryRevision == revision else { return }
        scheduleRefresh(tab, change: change)
    }

    func scheduleRefresh(_ tab: ReviewTab, change: FolderEvents.Change = .fullScan) {
        guard !tab.isRenaming, !tab.isDriveDisconnected, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.pendingFolderRefresh = tab.pendingFolderRefresh?.including(change) ?? change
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
        guard !tab.isRenaming, tabs.contains(where: { $0.id == tab.id }), let change = tab.pendingFolderRefresh else { return }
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
                        captures, complete: result.isComplete, marks: saved.marks, ratings: ratings,
                        labels: portableLabels, knownLabelIDs: knownLabelIDs
                    ) {
                        saved.marks = marks
                        saveWorkspace()
                    }
                    if tab.focus == nil, !tab.isRestoringReviewPosition, !captures.isEmpty {
                        tab.focus = tab.visible.first?.id
                    }
                    if result.isComplete {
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
                    if result.isComplete { await metadataRecoveryTasks[tab.id]?.value }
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
        tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                          focusFirstVisibleIfNeeded: interruptedRestore)
        loadFocusedMetadata()
    }

    func applyReviewFilter(_ command: ReviewFilterCommand, isolate: Bool = false) {
        guard let tab = activeTab, tab.canReviewPhotos, !isQuitting, !hasReviewModal else { return }
        var scope = tab.scope
        var ratings = tab.enabledRatings
        var colors = tab.enabledColors
        switch command {
        case .scope(let next):
            scope = next
        case .rating(let rating):
            guard ReviewTab.allRatings.contains(rating) else { return }
            if isolate { ratings = ratings == [rating] ? ReviewTab.allRatings : [rating] }
            else { ratings.formSymmetricDifference([rating]) }
        case .label(let label):
            if isolate { colors = colors == [label] ? ReviewTab.allColors : [label] }
            else { colors.formSymmetricDifference([label]) }
        case .allRatings:
            ratings = ReviewTab.allRatings
        case .allColors:
            colors = ReviewTab.allColors
        }
        guard scope != tab.scope || ratings != tab.enabledRatings || colors != tab.enabledColors else { return }
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, scope: scope,
                                                                                ratings: ratings, colors: colors),
                                           resume: { [weak self] in self?.applyReviewFilter(command, isolate: isolate) }) { return }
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
        tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                          focusFirstVisibleIfNeeded: interruptedRestore || isFinding)
        loadFocusedMetadata()
    }

    private func loadCaptureDates(_ tab: ReviewTab) {
        let new = tab.captures.filter { tab.datedRevisions[$0.id] != $0.primary.revision }
        guard !new.isEmpty else { return }
        tab.dateTask?.cancel()
        let lease = tab.lease
        tab.dateTask = Task { [weak self, weak tab] in
            let worker = Task.detached(priority: .utility) {
                defer { withExtendedLifetime(lease) {} }
                return await PhotoLibrary.captureDatesConcurrently(for: new, usesFileCreationFallback: true)
            }
            let dates = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, let tab else { return }
            tab.dateTask = nil
            let previousFocus = tab.focus
            tab.dates.merge(dates) { _, latest in latest }
            for photo in new { tab.datedRevisions[photo.id] = photo.primary.revision }
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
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
        if tab.reverse || tab.sort != .filename || tab.hasRatingFilter || tab.hasColorFilter {
            guard tab.completedOnce, !tab.metadataLoading, tab.dateTask == nil, !tab.customSortPending else { return false }
        }
        return tab.resolveReviewPosition(canFallback: tab.completedOnce)
    }

    func select(_ id: String, modifiers: NSEvent.ModifierFlags = [], surfaceMode: ReviewMode? = nil,
                afterSelection: (@MainActor () -> Void)? = nil) {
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
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs, surfaceMode: surfaceMode)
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
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs, surfaceMode: surfaceMode)
        }
    }

    func selectAll() {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        let selection = Set(tab.visible.map(\.id))
        if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, selectedIDs: selection),
                                           resume: { [weak self] in self?.selectAll() }) { return }
        tab.cancelPendingReviewPosition()
        tab.selection = selection
    }

    func moveFocus(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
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
        let lastPresented = lastPresentedPreviewTarget
        lastPresentedPreviewTarget = nil
        previewSession?.cancelInteractions()
        previewPresentation.reset()
        previewMarkNotice = nil
        if let tab = activeTab {
            tab.mode = .grid
            let presentedCapture = lastPresented.flatMap { $0.captureIfVisible(in: tab) }
            if revealInContactSheet, tab.canReviewPhotos,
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

    private var visibleNoticeWindow: ReviewWindow? {
        let contactSheetIsVisible = contactSheetWindow?.isVisible == true && contactSheetWindow?.isMiniaturized == false
        let previewIsVisible = previewWindow?.isVisible == true && previewWindow?.isMiniaturized == false
        if contactSheetIsVisible { return previewIsVisible ? keyReviewWindow : .contactSheet }
        return previewIsVisible ? .preview : nil
    }

    func claimPendingNotice(in role: ReviewWindow) {
        if notice != nil, noticeWindow == nil { noticeWindow = role }
    }

    func reviewWindowDidBecomeKey(_ window: NSWindow) {
        if transferReconnectPanel != nil { transferReconnectKeyRevision += 1 }
        if window === contactSheetWindow { claimPendingNotice(in: .contactSheet) }
        else if window === previewWindow { claimPendingNotice(in: .preview) }
    }

    func reviewWindowDidClose(_ role: ReviewWindow) {
        switch role {
        case .contactSheet: contactSheetWindow = nil
        case .preview:
            previewWindow = nil
            finishPreviewClose(revealInContactSheet: !isQuitting && contactSheetWindow != nil)
        }
        guard noticeWindow == role else { return }
        noticeWindow = visibleNoticeWindow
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
        if layout == .single {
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
        guard let capture = activeTab?.focused else { return }
        setFocusedPicked(saved.marks[capture.id]?.picked != true, surfaceMode: surfaceMode)
    }

    func canToggleReviewTag(surfaceMode: ReviewMode) -> Bool {
        guard tagSaveIssue == nil, let tab = activeTab, tab.canReviewPhotos else { return false }
        if let focus = tab.focus, tab.position[focus] != nil { return true }
        return surfaceMode == .grid && tab.selection.contains { tab.position[$0] != nil }
    }

    func canSetReviewTag(_ picked: Bool, surfaceMode: ReviewMode) -> Bool {
        guard tagSaveIssue == nil, let tab = activeTab, tab.canReviewPhotos else { return false }
        if surfaceMode == .grid, tab.selection.contains(where: { tab.position[$0] != nil }) {
            return canSetPickedForSelection(picked)
        }
        guard let focus = tab.focus, tab.position[focus] != nil else { return false }
        return (saved.marks[focus]?.picked == true) != picked
    }

    func setReviewTag(_ picked: Bool, surfaceMode: ReviewMode) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if surfaceMode == .grid {
            let selection = currentSelection
            if !selection.isEmpty {
                setPicked(picked, for: selection, in: tab, surfaceMode: .grid)
                return
            }
        }
        guard let focus = tab.focus, tab.position[focus] != nil else { return }
        setFocusedPicked(picked, surfaceMode: surfaceMode)
    }

    func toggleReviewTag(surfaceMode: ReviewMode) {
        guard let tab = activeTab, tab.canReviewPhotos else { return }
        if surfaceMode == .grid {
            let selection = currentSelection
            if !selection.isEmpty {
                let allTagged = selection.allSatisfy { saved.marks[$0.id]?.picked == true }
                setPicked(!allTagged, for: selection, in: tab, surfaceMode: .grid)
                return
            }
        }
        guard let focus = tab.focus, tab.position[focus] != nil else { return }
        togglePick(surfaceMode: surfaceMode)
    }

    func adjustContactSheetZoom(by steps: Int) {
        let range = ReviewPreferences.thumbnailSizeRange
        let width = preferences.thumbnailSize + Double(steps) * ReviewPreferences.thumbnailSizeStep
        let bounded = min(max(width, range.lowerBound), range.upperBound)
        guard preferences.thumbnailSize != bounded else { return }
        preferences.thumbnailSize = bounded
        savePreferences()
    }

    private func setFocusedPicked(_ picked: Bool, surfaceMode: ReviewMode?) {
        guard tagSaveIssue == nil, let tab = activeTab, let capture = tab.focused,
              (saved.marks[capture.id]?.picked == true) != picked else { return }
        if tab.scope.filtersByTag, hasUncommittedSelectionMetadata(in: tab.id) {
            var marks = saved.marks
            marks[capture.id, default: LocalMark()].picked = picked
            if deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, marks: marks),
                                               resume: { [weak self] in self?.setFocusedPicked(picked, surfaceMode: surfaceMode) }) { return }
        }
        updateMark(for: capture) { $0.picked = picked }
        updateAfterMark(in: tab, refresh: tab.scope.filtersByTag, advance: .focusedFrame, surfaceMode: surfaceMode)
    }

    func updateAfterMark(in tab: ReviewTab, refresh: Bool, advance: MarkAdvance?, surfaceMode: ReviewMode? = nil) {
        let mode = surfaceMode ?? tab.mode
        let shouldAdvance = preferences.autoAdvance && tab.id == activeID && mode != .grid
        let movement: MarkAdvance?
        if shouldAdvance || advance == .removedFocusedFrame {
            movement = advance
        } else {
            movement = refresh && advance != nil ? .removedSelection : nil
        }
        if refresh {
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                              afterMark: movement, surfaceMode: mode)
        } else if movement == .focusedFrame {
            tab.advance(by: 1, surfaceMode: mode)
        }
        if tab.id == activeID { loadFocusedMetadata() }
    }

    func canSetPickedForSelection(_ picked: Bool) -> Bool {
        guard tagSaveIssue == nil, let tab = activeTab, tab.canReviewPhotos else { return false }
        return tab.selection.contains { id in
            tab.position[id] != nil && (saved.marks[id]?.picked == true) != picked
        }
    }

    func setPickedForSelection(_ picked: Bool, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab else { return }
        setPicked(picked, for: currentSelection, in: tab, surfaceMode: surfaceMode)
    }

    private func setPicked(_ picked: Bool, for captures: [PhotoCapture], in tab: ReviewTab, surfaceMode: ReviewMode?) {
        guard tagSaveIssue == nil else { return }
        var marks = saved.marks
        var changed = false
        for capture in captures {
            var mark = marks[capture.id] ?? LocalMark()
            guard mark.picked != picked else { continue }
            mark.picked = picked
            mark.usesStemID = !capture.hasAmbiguousCompanions
            marks[capture.id] = mark
            changed = true
        }
        guard changed else { return }
        if tab.scope.filtersByTag, deferSelectionMetadataDeparture(when: selectionMetadataScopeChanges(in: tab, marks: marks),
            resume: { [weak self] in self?.setPickedForSelection(picked, surfaceMode: surfaceMode) }) { return }
        tab.cancelPendingReviewPosition()
        saved.marks = marks
        saveTagChanges()
        synchronizeCustomSort(in: tab, forceRefresh: true)
        if tab.scope.filtersByTag {
            updateAfterMark(in: tab, refresh: true, advance: .removedSelection, surfaceMode: surfaceMode)
        }
    }

    private func updateMark(for capture: PhotoCapture, _ edit: (inout LocalMark) -> Void) {
        var mark = saved.marks[capture.id] ?? LocalMark()
        mark.usesStemID = !capture.hasAmbiguousCompanions
        edit(&mark)
        saved.marks[capture.id] = mark
        saveTagChanges()
        if let tab = activeTab { synchronizeCustomSort(in: tab, forceRefresh: true) }
    }

    func handleKey(_ event: NSEvent, verticalGridStep: Int? = nil, surfaceMode: ReviewMode) -> Bool {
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
        guard !isQuitting, !hasReviewModal else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, modifiers.isEmpty,
           activityDetailsWindow == (surfaceMode == .grid ? ReviewWindow.contactSheet : .preview) {
            if !event.isARepeat {
                activityKeyboardDismissal = activityDetailsWindow
                activityDetailsWindow = nil
            }
            return true
        }
        if event.keyCode == 53, modifiers.isEmpty, surfaceMode == .grid,
           let tab = activeTab, tab.canReviewPhotos, tab.showsFilenameFind {
            if !event.isARepeat { closeFilenameFind(in: tab) }
            return true
        }
        if event.keyCode == 53, modifiers.isEmpty, surfaceMode != .grid {
            if !event.isARepeat {
                let needsContactSheet = previewWindow != nil && contactSheetWindow?.isVisible != true
                closePreview()
                if needsContactSheet { showGrid() }
            }
            return true
        }
        let canReviewPhotos = activeTab?.canReviewPhotos == true
        if canReviewPhotos, surfaceMode == .grid, modifiers.isEmpty,
           event.keyCode == 36 || event.keyCode == 76,
           currentSelection.count == 1 {
            if !event.isARepeat { openPreviewFromContactSheet() }
            return true
        }
        if canReviewPhotos, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll()
            return true
        }
        if canReviewPhotos, (modifiers.isEmpty || modifiers == .shift), event.keyCode == 125 || event.keyCode == 126 {
            let direction = event.keyCode == 125 ? 1 : -1
            let step = surfaceMode == .grid ? verticalGridStep ?? direction : direction
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let started = DispatchTime.now().uptimeNanoseconds
            defer {
                if surfaceMode != .grid, let tab = activeTab, let id = tab.focus, let index = tab.position[id] {
                    ReviewLatencyProfile.record("preview_key_handled", index: index,
                                                duration: DispatchTime.now().uptimeNanoseconds - started)
                }
            }
            #endif
            if step != 0 { moveFocus(by: step, extend: modifiers == .shift, surfaceMode: surfaceMode) }
            return true
        }
        if canReviewPhotos, modifiers == .shift, event.keyCode == 123 || event.keyCode == 124 {
            moveFocus(by: event.keyCode == 123 ? -1 : 1, extend: true, surfaceMode: surfaceMode)
            return true
        }
        let scope: ShortcutScope = surfaceMode == .grid ? .contactSheet : .preview
        guard let chord = ShortcutChord(event: event) else { return false }
        var matchedCommand = shortcutLibrary.command(for: chord, scope: scope)
        if matchedCommand == nil, chord == ShortcutChord(key: "=", modifiers: .command),
           shortcutLibrary.binding(for: .zoomIn) == ShortcutChord(key: "+", modifiers: .command) {
            matchedCommand = .zoomIn
        }
        guard let command = matchedCommand, !command.usesNativeShortcut(chord) else { return false }
        if event.isARepeat && !command.allowsRepeat { return true }
        let action = reviewCommandAction(command, surfaceMode: surfaceMode)
        guard action.isEnabled else { return false }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let isPreviewStep = surfaceMode != .grid && (command == .previousFrame || command == .nextFrame)
        let isFilteredUnpick = surfaceMode != .grid && activeTab?.scope == .picks && command == .toggleTag
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            if isPreviewStep || isFilteredUnpick,
               let tab = activeTab, let id = tab.focus, let index = tab.position[id] {
                ReviewLatencyProfile.record(
                    isFilteredUnpick ? "preview_unpick_handled" : "preview_key_handled",
                    index: index, duration: DispatchTime.now().uptimeNanoseconds - started,
                    count: isFilteredUnpick ? tab.visible.count : 0
                )
            }
        }
        #endif
        action.perform()
        return true
    }
}
