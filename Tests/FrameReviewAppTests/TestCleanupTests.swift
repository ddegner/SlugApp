import Darwin
import Foundation
import Testing

struct TestCleanupTests {
    @Test func preferencesSurviveReopeningOnlyInsideTheRun() throws {
        let support = testTemporaryDirectory.appending(path: UUID().uuidString)
        let defaults = testDefaults(for: support)
        defaults.set("caption", forKey: "example")
        #expect(defaults.synchronize())
        #expect(testDefaults(for: support).string(forKey: "example") == "caption")
        #expect(testDefaults(for: support.appending(path: "Other")).object(forKey: "example") == nil)

        let suite = testDefaultsDomain("Probe-\(UUID())")
        let probe = try #require(UserDefaults(suiteName: suite))
        probe.set(true, forKey: "saved")
        #expect(probe.synchronize())
        #expect(FileManager.default.fileExists(atPath: suite + ".plist"))
    }

    @Test func failedRunRemovesLateWritesAndLeavesOtherRunsAlone() async throws {
        let receipt = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: receipt) }
        _ = try await #require(processExitsWith: .exitCode(17)) { [receipt = receipt as URL] in
            let support = testTemporaryDirectory.appending(path: "Fixture/Support")
            let files = FileManager.default
            try files.createDirectory(at: support, withIntermediateDirectories: true)
            try files.removeItem(at: support.deletingLastPathComponent())
            // A final job save after the fixture's own teardown.
            try files.createDirectory(at: support, withIntermediateDirectories: true)
            try Data("finished".utf8).write(to: support.appending(path: "Jobs.log"))
            try testTemporaryDirectory.path.write(to: receipt, atomically: true, encoding: .utf8)
            exit(17)
        }
        let child = try String(contentsOf: receipt, encoding: .utf8)
        #expect(child != testTemporaryDirectory.path)
        #expect(!FileManager.default.fileExists(atPath: child))
    }
}
