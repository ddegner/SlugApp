import CoreServices
import Foundation

/// Watches a directory only while the caller holds its security scope.
public final class FolderEvents {
    private final class Handler: @unchecked Sendable {
        let notify: @Sendable () -> Void
        init(_ notify: @escaping @Sendable () -> Void) { self.notify = notify }
    }

    private var stream: FSEventStreamRef?

    public init?(folder: URL, notify: @escaping @Sendable () -> Void) {
        let handler = Handler(notify)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Handler>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<Handler>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        let stream = withExtendedLifetime(handler) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, info, _, _, _, _ in
                    guard let info else { return }
                    Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().notify()
                },
                &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.3, flags
            )
        }
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "com.degner.framereview.folder-events"))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
