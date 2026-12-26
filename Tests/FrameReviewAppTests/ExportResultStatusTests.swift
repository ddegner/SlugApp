import Foundation
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportResultStatusTests {
    @Test(arguments: ["https:relative", "https://me:secret@example.org/s/abc", "http://example.org/abc"])
    func draftsOnlyAcceptValidDeliveryLinks(_ link: String) {
        #expect(ExportEmailRequest(jobID: UUID(), recipient: "person@example.org",
                                   subject: "Photos", body: link, link: link) == nil)
    }

    @Test func draftHelperUsesPipesAndRequiresTheExactReceipt() async throws {
        let link = "https://example.org/s/abc"
        let request = try #require(ExportEmailRequest(jobID: UUID(), recipient: "person@example.org",
                                                      subject: "Photos", body: link, link: link))
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appending(path: "draft")
        let standIn = """
        #!/bin/sh
        test "$#" -eq 0 || exit 1
        id=$(/usr/bin/plutil -extract requestID raw -) || exit 1
        echo "DRAFT_SAVED $id"
        """
        try Data(standIn.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        try await request.save(using: script)
        try Data("#!/bin/sh\necho DRAFT_SAVED\n".utf8).write(to: script)
        await #expect(throws: (any Error).self) { try await request.save(using: script) }
    }

    @Test func incompleteDeliveryFollowsTheReceipt() {
        let jobID = UUID()
        let captureID = UUID()
        let capture = ExportPreparedCapture(id: captureID, files: [
            .init(path: "files/\(captureID.uuidString)/Frame.JPG", kind: .raster, byteCount: 1)
        ])
        let manifest = ExportJobManifest(jobID: jobID, extensionIdentifier: "org.example.exporter",
                                         destination: "/chosen/exports", captures: [capture])
        var record = ExportJobRecord(manifest: manifest, exporterName: "Exporter", createdAt: Date(), stagingIdentity: "staging")

        #expect(record.deliveryUnknown)
        #expect(record.pending == 1)

        record.runnerReturned = true
        #expect(record.deliveryUnknown)

        record.outcomes = [.init(id: captureID, status: .failed)]
        #expect(!record.deliveryUnknown)
        #expect(record.accepted == 0)
        #expect(record.failed == 1)

        record.outcomes = [.init(id: captureID, status: .accepted)]
        #expect(!record.deliveryUnknown)
        #expect(JobStatus.exportOutcome(record).phase == .done)

        record.outcomes = []
        record.runnerReturned = false
        record.stoppedBeforeLaunch = true
        #expect(!record.deliveryUnknown)
        #expect(JobStatus.exportOutcome(record).phase == .stopped)
    }
}
