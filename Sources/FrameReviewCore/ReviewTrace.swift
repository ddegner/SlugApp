import Foundation
import os

/// Opt-in correlated milestones. Qualification runs leave this disabled to avoid profiling overhead.
public enum ReviewTrace {
    public static let isEnabled = ProcessInfo.processInfo.environment["FRAME_REVIEW_TRACE"] == "YES"
    @TaskLocal public static var interaction: UInt64 = 0
    private static let sequence = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static let logger = Logger(subsystem: "com.degner.framereview", category: "ReviewTrace")
    private static let signposter = OSSignposter(subsystem: "com.degner.framereview", category: "ReviewTrace")

    public static func nextID() -> UInt64 {
        guard isEnabled else { return 0 }
        return sequence.withLock { $0 &+= 1; return $0 }
    }

    public static func record(_ event: String) {
        guard isEnabled else { return }
        record(event, id: interaction)
    }

    public static func record(_ event: String, id: UInt64, capture: String = "", generation: UInt64 = 0) {
        guard isEnabled else { return }
        let time = DispatchTime.now().uptimeNanoseconds
        logger.notice("id=\(id) event=\(event, privacy: .public) timeNS=\(time) capture=\(capture, privacy: .public) generation=\(generation)")
        signposter.emitEvent("Review milestone", "id=\(id) event=\(event, privacy: .public) generation=\(generation)")
    }
}
