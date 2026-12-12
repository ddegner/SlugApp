import CoreServices
import Dispatch
import Foundation
import FrameReviewCore

/// Native stream creation and teardown can block on a parent directory. Give each watch
/// its own executor so a slow volume cannot stall the UI or another folder's watch.
actor ReviewFolderWatch {
    typealias Open = @Sendable (
        URL, Bool, FSEventStreamEventId, @escaping @Sendable (FolderEvents.Change) -> Void
    ) -> FolderEvents?

    static let open: Open = { url, recursive, since, notify in
        FolderEvents(folder: url, includingSubfolders: recursive, since: since, notify: notify)
    }

    private nonisolated let queue = DispatchSerialQueue(label: "FrameReview.FolderWatch", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    // Captured synchronously when the tab requests a watch, before its initial scan.
    private let since = FSEventsGetCurrentEventId()
    private var stream: FolderEvents?

    func run(lease: FolderLease, includingSubfolders: Bool, open: Open,
             receive: @MainActor @Sendable (FolderEvents.Change) -> Void) async {
        guard !Task.isCancelled else { return }
        let (changes, continuation) = AsyncStream<FolderEvents.Change>.makeStream()
        stream = open(lease.url, includingSubfolders, since) { continuation.yield($0) }
        guard stream != nil else { return }
        defer {
            stream = nil
            withExtendedLifetime(lease) {}
        }
        guard !Task.isCancelled else { return }
        for await change in changes {
            guard !Task.isCancelled else { return }
            await receive(change)
        }
    }
}
