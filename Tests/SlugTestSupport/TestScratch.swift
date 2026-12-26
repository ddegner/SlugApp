import Darwin
import Foundation

/// Fixture teardown can race a delayed save. Keep even those writes inside a
/// private directory and remove the whole tree once the test process exits.
public enum TestScratch {
    public static let directory: URL = {
        let directory = makeDirectory()
        atexit_b {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                FileHandle.standardError.write(Data("Could not remove test directory \(directory.path): \(error)\n".utf8))
            }
        }
        return directory
    }()

    private static func makeDirectory() -> URL {
        let files = FileManager.default
        // Match the on-disk spelling used by Finder and security-scoped bookmarks.
        let base = ProcessInfo.processInfo.environment["SLUG_TEST_ROOT"] ?? "/private/tmp"
        let parent = URL(filePath: base, directoryHint: .isDirectory)
        let directory = parent.appending(path: "SlugTests-\(UUID())", directoryHint: .isDirectory)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return directory
        } catch {
            fatalError("Could not create a private test directory: \(error)")
        }
    }
}
