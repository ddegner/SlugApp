import Foundation

@MainActor
final class MetadataImageWrite<Value: Sendable> {
    let id = UUID()
    private var result: Result<Value, any Error>?
    private var waiter: CheckedContinuation<Value, any Error>?

    func value() async throws -> Value {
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
final class MetadataImageWriteQueue {
    enum Priority {
        case interactive
        case batch
    }

    private struct Entry {
        let id: UUID
        let captureID: String
        let run: @MainActor () async -> Void
        let fail: @MainActor (any Error) -> Void
    }

    private var interactive: [Entry] = []
    private var batch: [Entry] = []
    private var active: [UUID: (captureID: String, task: Task<Void, Never>)] = [:]

    func submit<Value: Sendable>(
        priority: Priority, captureID: String = "serial", operation: @escaping @MainActor () async throws -> Value
    ) -> MetadataImageWrite<Value> {
        let write = MetadataImageWrite<Value>()
        let entry = Entry(id: write.id, captureID: captureID) {
            do {
                try Task.checkCancellation()
                write.finish(.success(try await operation()))
            } catch {
                write.finish(.failure(error))
            }
        } fail: { error in
            write.finish(.failure(error))
        }
        switch priority {
        case .interactive: interactive.append(entry)
        case .batch: batch.append(entry)
        }
        startNext()
        return write
    }

    func cancel(_ id: UUID) {
        if let entry = active[id] {
            entry.task.cancel()
        } else {
            removeWaiting(id)?.fail(CancellationError())
        }
    }

    private func removeWaiting(_ id: UUID) -> Entry? {
        if let index = interactive.firstIndex(where: { $0.id == id }) {
            return interactive.remove(at: index)
        }
        if let index = batch.firstIndex(where: { $0.id == id }) {
            return batch.remove(at: index)
        }
        return nil
    }

    private func startNext() {
        while active.count < 2 {
            let occupied = Set(active.values.map(\.captureID))
            let entry: Entry
            if let index = interactive.firstIndex(where: { !occupied.contains($0.captureID) }) {
                entry = interactive.remove(at: index)
            } else if let index = batch.firstIndex(where: { !occupied.contains($0.captureID) }) {
                entry = batch.remove(at: index)
            } else { return }
            active[entry.id] = (entry.captureID, Task(priority: .utility) {
                await entry.run()
                active[entry.id] = nil
                startNext()
            })
        }
    }
}
