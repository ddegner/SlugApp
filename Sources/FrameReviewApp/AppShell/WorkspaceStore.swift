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

    func saveMetadataDrafts(_ drafts: [String: MetadataDraft]) throws {
        try JSONEncoder().encode(drafts).write(to: draftsURL, options: .atomic)
    }
}
