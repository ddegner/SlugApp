import Foundation

@MainActor
public final class MetadataImageWrite<Value: Sendable> {
    public let id = UUID()
    private var result: Result<Value, any Error>?
    private var waiter: CheckedContinuation<Value, any Error>?

    public func value() async throws -> Value {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation in
            precondition(waiter == nil)
            waiter = continuation
        }
    }

    fileprivate func finish(_ completion: Result<Value, any Error>) {
        result = completion
        waiter?.resume(with: completion)
        waiter = nil
    }
}

/// Limit expensive image writes. A blocked capture cannot occupy both slots.
@MainActor
public final class MetadataImageWriteQueue {
    public init() {}

    public enum Priority {
        case interactive
        case batch
    }

    private struct Entry {
        let id: UUID
        let captureID: String
        let priority: Priority
        let run: @MainActor () async -> Void
        let fail: @MainActor (any Error) -> Void
    }

    private var waiting: [Entry] = []
    private var active: [UUID: (captureID: String, task: Task<Void, Never>)] = [:]

    public func submit<Value: Sendable>(
        priority: Priority, captureID: String = "serial", operation: @escaping @MainActor () async throws -> Value
    ) -> MetadataImageWrite<Value> {
        let write = MetadataImageWrite<Value>()
        let entry = Entry(id: write.id, captureID: captureID, priority: priority) {
            do {
                try Task.checkCancellation()
                write.finish(.success(try await operation()))
            } catch {
                write.finish(.failure(error))
            }
        } fail: { error in
            write.finish(.failure(error))
        }
        waiting.append(entry)
        startNext()
        return write
    }

    public func cancel(_ id: UUID) {
        if let entry = active[id] {
            entry.task.cancel()
        } else if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).fail(CancellationError())
        }
    }

    private func startNext() {
        while active.count < 2 {
            // Priority breaks ties between unrelated photos only. Never let
            // a later interactive edit overtake a batch edit to the same file.
            var seen = Set(active.values.map(\.captureID))
            var next: Int?
            for index in waiting.indices where seen.insert(waiting[index].captureID).inserted {
                if next == nil { next = index }
                if waiting[index].priority == .interactive { next = index; break }
            }
            guard let next else { return }
            let entry = waiting.remove(at: next)
            active[entry.id] = (entry.captureID, Task(priority: .utility) {
                await entry.run()
                active[entry.id] = nil
                startNext()
            })
        }
    }
}
