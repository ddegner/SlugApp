import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportResultStatusTests {
    @Test func incompleteDeliveryAndResendRiskFollowTheReceipt() {
        let jobID = UUID()
        let captureID = UUID()
        let capture = ExportPreparedCapture(id: captureID, files: [
            .init(path: "files/\(captureID.uuidString)/Frame.JPG", kind: .raster, byteCount: 1)
        ])
        let manifest = ExportJobManifest(jobID: jobID, extensionIdentifier: "org.example.exporter",
                                         destination: "/chosen/exports", captures: [capture])
        var record = ExportJobRecord(manifest: manifest, exporterName: "Exporter", createdAt: Date(), stagingIdentity: "staging")

        #expect(record.deliveryUnknown)
        #expect(record.resendWarning?.pending == 1)

        record.runnerReturned = true
        #expect(record.deliveryUnknown)

        record.outcomes = [.init(id: captureID, status: .failed)]
        #expect(!record.deliveryUnknown)
        #expect(record.resendWarning?.accepted == 0)
        #expect(record.resendWarning?.failed == 1)

        record.outcomes = [.init(id: captureID, status: .accepted)]
        #expect(!record.deliveryUnknown)
        #expect(record.resendWarning == nil)

        record.outcomes = []
        record.runnerReturned = false
        record.stoppedBeforeLaunch = true
        #expect(!record.deliveryUnknown)
        #expect(record.resendWarning == nil)
    }
}
