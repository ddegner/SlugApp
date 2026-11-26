import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportResultStatusTests {
    @Test func onlyAnInactiveJobWithAnUnknownExitShowsTheUnconfirmedStatus() {
        let jobID = UUID()
        let captureID = UUID()
        let capture = ExportPreparedCapture(id: captureID, files: [
            .init(path: "files/\(captureID.uuidString)/Frame.JPG", kind: .raster, byteCount: 1)
        ])
        let manifest = ExportJobManifest(jobID: jobID, extensionIdentifier: "org.example.exporter",
                                         destination: "/chosen/exports", captures: [capture])
        var record = ExportJobRecord(manifest: manifest, exporterName: "Exporter", createdAt: Date(), stagingIdentity: "staging")

        #expect(record.interruptedOnQuit == nil)
        #expect(record.hasUnconfirmedExporterExit(activeJobID: nil))
        #expect(record.hasUnconfirmedExporterExit(activeJobID: UUID()))
        #expect(!record.hasUnconfirmedExporterExit(activeJobID: jobID))

        record.outcomes = [.init(id: captureID, status: .accepted)]
        #expect(record.accepted == 1)
        #expect(record.hasUnconfirmedExporterExit(activeJobID: nil))

        record.interruptedOnQuit = true
        #expect(record.hasUnconfirmedExporterExit(activeJobID: nil))

        record.runnerReturned = true
        #expect(!record.hasUnconfirmedExporterExit(activeJobID: nil))

        record.runnerReturned = false
        record.stoppedBeforeLaunch = true
        #expect(!record.hasUnconfirmedExporterExit(activeJobID: nil))
    }
}
