import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

actor WorkspaceStore {
    private let workspaceFile: WorkspaceStateFile
    private let reviewSessionsFile: WorkspaceStateFile
    private let draftsURL: URL
    let workspaceWriteBlock: WorkspaceStateNotice?
    let reviewSessionsWriteBlock: WorkspaceStateNotice?

    init(
        workspaceFile: WorkspaceStateFile, reviewSessionsFile: WorkspaceStateFile, draftsURL: URL,
        workspaceWriteBlock: WorkspaceStateNotice?, reviewSessionsWriteBlock: WorkspaceStateNotice?
    ) {
        self.workspaceFile = workspaceFile
        self.reviewSessionsFile = reviewSessionsFile
        self.draftsURL = draftsURL
        self.workspaceWriteBlock = workspaceWriteBlock
        self.reviewSessionsWriteBlock = reviewSessionsWriteBlock
    }

    func save(_ state: SavedWorkspace) throws {
        if let workspaceWriteBlock { throw workspaceWriteBlock }
        try workspaceFile.save(state)
    }

    func saveReviewSessions(_ sessions: [SavedReviewSession]) throws {
        if let reviewSessionsWriteBlock { throw reviewSessionsWriteBlock }
        try reviewSessionsFile.save(sessions)
    }

    /// Read once during workspace construction, before any checkpoint can be scheduled.
    nonisolated func loadMetadataDrafts() throws -> [String: MetadataDraft] {
        try Self.readDrafts(at: draftsURL)
    }

    static func readDrafts(at draftsURL: URL) throws -> [String: MetadataDraft] {
        do {
            return try JSONDecoder().decode([String: MetadataDraft].self, from: Data(contentsOf: draftsURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    func saveMetadataDrafts(_ drafts: [String: MetadataDraft]) throws {
        ReviewTrace.record("draft_checkpoint_begin")
        defer { ReviewTrace.record("draft_checkpoint_end") }
        try JSONEncoder().encode(drafts).write(to: draftsURL, options: .atomic)
    }
}
