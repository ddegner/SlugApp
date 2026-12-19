import Foundation

/// Only one unit of a command may be in publication at a time. Other jobs can run
/// concurrently once their file reservations are disjoint. Durable per-file proofs
/// remain in the transfer journal or the metadata recorder.
public struct JobPlan<Target> {
    public let id: UUID
    public let targets: [Target]

    public init(id: UUID = UUID(), targets: [Target]) {
        self.id = id
        self.targets = targets
    }
}

/// A plugin can write anywhere inside its authorized folder. Its immutable
/// source groups and that folder remain reserved even when the picker closes.
public struct ExportReservation: Sendable {
    private let inputs: Set<String>
    private let destination: URL?

    public init(captures: [PhotoCapture], destination: URL?) {
        inputs = Set(captures.lazy.flatMap(\.files).map { Self.group($0.url) })
        self.destination = destination
    }

    private static func group(_ file: URL) -> String {
        CopyDestinations.captureID(for: file.standardizedFileURL)
    }

    public func conflicts(with file: URL, released: Bool = false) -> Bool {
        if !released && inputs.contains(Self.group(file)) { return true }
        guard let destination else { return false }
        return PhotoLibrary.fileURL(file, isWithin: destination, allowsEqual: true, caseSensitive: false)
    }
}

public enum OperationOutcome: String, Codable, Sendable {
    case verified, failed, uncertain, unattempted
}

public enum JobEvent: Equatable, Sendable {
    case verified, failed, uncertain, stopped
}

public struct JobResult: Equatable, Sendable {
    public let id: UUID
    public let total: Int
    public fileprivate(set) var verified = 0
    public fileprivate(set) var interruption: JobEvent?
    public var complete: Bool { verified == total && interruption == nil }
    public var untouched: Int {
        total - verified - (interruption == .failed || interruption == .uncertain ? 1 : 0)
    }
}

/// A compact journal of the verified prefix. The first interruption seals the
/// command. No failure path executes an inverse operation or advances the cursor.
public struct JobCoordinator<Target> {
    public let plan: JobPlan<Target>
    public private(set) var result: JobResult
    private var inFlight = false

    public init(_ plan: JobPlan<Target>) {
        self.plan = plan
        self.result = JobResult(id: plan.id, total: plan.targets.count)
    }

    public mutating func next() -> Target? {
        guard !inFlight, result.interruption == nil, !result.complete else { return nil }
        guard !Task.isCancelled else { result.interruption = .stopped; return nil }
        inFlight = true
        return plan.targets[result.verified]
    }

    public mutating func record(_ event: JobEvent) {
        guard inFlight else { return }
        inFlight = false
        if event == .verified { result.verified += 1 }
        else { result.interruption = event }
    }
}
