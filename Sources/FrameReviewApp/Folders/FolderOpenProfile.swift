import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

@MainActor
final class FolderOpenProfile {
    enum Phase: String, Sendable {
        case pickerAccepted = "picker_accepted"
        case authorizationStarted = "authorization_started"
        case authorizationFinished = "authorization_finished"
        case scanRequested = "scan_requested"
        case scanConsumerStarted = "scan_consumer_started"
        case scanWorkerStarted = "scan_worker_started"
        case firstBatchProduced = "first_batch_produced"
        case firstBatch = "first_batch"
        case firstLayer = "first_layer"
        case layer24 = "layer_24"
    }

    static let enabled: Bool = {
        #if FRAME_REVIEW_PROFILE_FOLDER_OPEN
        true
        #else
        ProcessInfo.processInfo.arguments.contains("--profile-folder-open")
        #endif
    }()
    private nonisolated static let logger = Logger(subsystem: "com.degner.framereview", category: "FolderOpenProfile")
    private nonisolated static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private let trace = UUID().uuidString
    private var recorded: Set<Phase> = []
    private var assignedPositions: Set<Int> = []

    func record(_ phase: Phase, count: Int = 0) {
        guard recorded.insert(phase).inserted else { return }
        Self.emit(phase, trace: trace, count: count)
    }

    func observeScan() -> (@Sendable (FolderScanMilestone) -> Void)? {
        guard !recorded.contains(.scanRequested) else { return nil }
        record(.scanRequested)
        let trace = self.trace
        return { milestone in
            switch milestone {
            case .workerStarted:
                Self.emit(.scanWorkerStarted, trace: trace)
            case let .firstBatchProduced(count):
                Self.emit(.firstBatchProduced, trace: trace, count: count)
            }
        }
    }

    private nonisolated static func emit(_ phase: Phase, trace: String, count: Int = 0) {
        let scaled = mach_absolute_time().multipliedFullWidth(by: UInt64(Self.timebase.numer))
        let now = UInt64(Self.timebase.denom).dividingFullWidth(scaled).quotient
        let pid = ProcessInfo.processInfo.processIdentifier
        Self.logger.notice("""
            {"phase":"\(phase.rawValue, privacy: .public)","trace":"\(trace, privacy: .public)","uptimeNS":\(now),"count":\(count),"pid":\(pid)}
            """)
    }

    func recordThumbnail(at index: Int) {
        guard (0..<24).contains(index), assignedPositions.insert(index).inserted else { return }
        if assignedPositions.count == 1 { record(.firstLayer, count: 1) }
        if assignedPositions.count == 24 { record(.layer24, count: 24) }
    }
}
