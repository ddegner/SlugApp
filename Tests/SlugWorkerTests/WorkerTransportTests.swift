import Foundation
import SlugWire
import XCTest
@testable import SlugWorker

final class WorkerTransportTests: XCTestCase {
    func testSilentAndAbandonedFramesTimeOutWithPipeStillOpen() throws {
        for prefix in [[], [0, 0], [0, 0, 0, 10, 123]] as [[UInt8]] {
            let input = Pipe(), output = Pipe()
            let transport = try WorkerTransport(input: input.fileHandleForReading, output: output.fileHandleForWriting,
                                                timeoutMilliseconds: 40)
            try input.fileHandleForWriting.write(contentsOf: Data(prefix))
            try withExtendedLifetime(input) {
                XCTAssertThrowsError(try transport.receive()) { error in
                    XCTAssertTrue(error.localizedDescription.contains("timed out"))
                }
            }
        }
    }

    func testStalledReplyTimesOutWhenClientStopsReading() throws {
        let input = Pipe(), output = Pipe()
        let transport = try WorkerTransport(input: input.fileHandleForReading, output: output.fileHandleForWriting,
                                            timeoutMilliseconds: 40)
        try withExtendedLifetime(output) {
            XCTAssertThrowsError(try transport.send(.chunk(Data(count: 2 << 20), end: true))) { error in
                XCTAssertTrue(error.localizedDescription.contains("timed out"))
            }
        }
    }

    func testProcessingTimeDoesNotExpireAConnection() throws {
        let input = Pipe(), output = Pipe()
        let transport = try WorkerTransport(input: input.fileHandleForReading, output: output.fileHandleForWriting,
                                            timeoutMilliseconds: 40)
        for _ in 0..<2 {
            try SlugWire.send(RemoteCommand.ping, to: input.fileHandleForWriting)
            guard case .ping = try transport.receive() else { return XCTFail() }
            Thread.sleep(forTimeInterval: 0.08)
            try transport.send(.ok)
            guard case .ok = try SlugWire.read(RemoteReply.self, from: output.fileHandleForReading) else { return XCTFail() }
        }
    }
}
