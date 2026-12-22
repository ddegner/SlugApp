import Foundation
import FrameReviewCore

/// Read before creating any editor or scheduling a checkpoint. A failed read
/// travels with the snapshot so the corresponding save guard stays in effect.
struct WorkspaceStartup: Sendable {
    let support: URL
    let stateFile: WorkspaceStateFile
    let sessionsFile: WorkspaceStateFile
    let draftsURL: URL
    let state: WorkspaceStateFile.Load<SavedWorkspace>
    let sessions: WorkspaceStateFile.Load<[SavedReviewSession]>
    let drafts: Result<[String: MetadataDraft], any Error>
    let shortcuts: Result<Data, any Error>
    let receipts: Result<[UUID: CaptureOneCatalogReceipt], any Error>
    let operations: Result<FileOperations, any Error>

    init(directory: URL?, fault: @escaping FileOperations.FaultInjection = { _, _ in }) {
        let manager = FileManager.default
        let root = directory ?? manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Frame Review", isDirectory: true)
        support = root
        stateFile = WorkspaceStateFile(url: root.appending(path: "Workspace.json"), name: "workspace state")
        sessionsFile = WorkspaceStateFile(url: root.appending(path: "ReviewSessions.json"), name: "folder review sessions")
        state = stateFile.load(default: SavedWorkspace())
        sessions = sessionsFile.load(default: [SavedReviewSession]())
        let url = root.appending(path: "MetadataDrafts.json")
        draftsURL = url
        drafts = Result { try WorkspaceStore.readDrafts(at: url) }
        shortcuts = Result { try Data(contentsOf: root.appending(path: "KeyboardShortcuts.json")) }
        let catalog = Result { try CaptureOneCatalogReceiptStore(url: root.appending(path: "CaptureOneCatalogs.json")).load() }
        receipts = catalog
        let protected = (try? catalog.get()).map { Set($0.values.flatMap(\.originals)) }
        #if FRAME_REVIEW_UI_TEST_HOST
        // Give the native Stop button a predictable window on fast disks.
        let paced = ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_PACED_INGEST"] == "YES"
        let fault: FileOperations.FaultInjection = { _, checkpoint in
            if paced, case .beforePublish = checkpoint { Thread.sleep(forTimeInterval: 0.4) }
        }
        #endif
        operations = Result {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            return try FileOperations(journalURL: root.appending(path: "Transfers.sqlite"),
                                      captureOneProtectedSources: protected, fault: fault)
        }
    }
}
