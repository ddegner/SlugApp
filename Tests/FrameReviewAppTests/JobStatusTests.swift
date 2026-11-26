import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct JobStatusTests {
    @Test func overlappingMetadataAndExportKeepTheirOwnStopTargets() async throws {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let exportID = UUID()
        let embeddingID = UUID()
        workspace.exports.activity = .preparing(exportID, completed: 2, total: 8)
        workspace.metadataEmbeddingProgress = MetadataEmbeddingProgress(
            jobID: embeddingID, tabID: UUID(), format: .jpeg, destination: root.path, total: 4
        )

        let statuses = workspace.displayedJobStatuses
        #expect(statuses.map(\.id) == [exportID, embeddingID])
        #expect(statuses.map(\.canStop) == [true, true])
        workspace.stopJob(try #require(statuses.last))
        #expect(workspace.metadataEmbeddingProgress?.stopRequested == true)
        #expect(workspace.exports.activity == .preparing(exportID, completed: 2, total: 8))

        let successorID = UUID()
        workspace.exports.activity = .sending(successorID, stopRequested: false)
        await workspace.exports.stop(jobID: exportID)
        #expect(workspace.exports.activity == .sending(successorID, stopRequested: false))
        await workspace.historyTask?.value
    }

    @Test func unrelatedSuccessExpiresWithoutDismissingAnUnresolvedJob() async {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let ingest = JobStatus(id: UUID(), workflow: .ingest, phase: .needsAttention, message: "Reconnect the backup.")
        let export = JobStatus(id: UUID(), workflow: .export, phase: .awaitingResult)
        let embed = JobStatus(id: UUID(), workflow: .embedMetadata, phase: .done)
        workspace.showJobOutcome(ingest)
        workspace.showJobOutcome(export)
        workspace.showJobOutcome(embed)
        #expect(workspace.displayedJobStatuses == [embed, export, ingest])

        await workspace.jobOutcomeExpirations[embed.id]?.value
        #expect(workspace.displayedJobStatuses == [export, ingest])
        workspace.showJobOutcome(JobStatus(id: export.id, workflow: .export, phase: .done))
        #expect(workspace.displayedJobStatuses.map(\.id) == [export.id, ingest.id])
        let supersededExpiry = workspace.jobOutcomeExpirations[export.id]
        let updatedExport = JobStatus(id: export.id, workflow: .export, phase: .needsAttention, message: "Receipt changed.")
        workspace.showJobOutcome(updatedExport)
        await supersededExpiry?.value
        #expect(workspace.displayedJobStatuses == [updatedExport, ingest])
        workspace.dismissJobOutcome(ingest.id)
        #expect(workspace.displayedJobStatuses.map(\.id) == [export.id])
        workspace.dismissJobOutcome(export.id)
        #expect(workspace.displayedJobStatuses.isEmpty)
        await workspace.historyTask?.value
    }

    private func makeWorkspace() -> (Workspace, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        return (Workspace(supportDirectory: root), root)
    }
}
