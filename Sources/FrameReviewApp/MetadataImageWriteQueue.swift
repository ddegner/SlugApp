import Foundation

struct MetadataImageWriteSuperseded: Error {}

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

/// Holds image exchanges back from competing with each other while sidecars can
/// continue to save on their own executor.
@MainActor
final class MetadataImageWriteQueue {
    enum Priority {
        case interactive
        case batch
    }

    static let batchWindow = 16

    private struct Entry {
        let id: UUID
        let run: @MainActor () async -> Void
        let fail: @MainActor (any Error) -> Void
    }

    private var interactive: [Entry] = []
    private var batch: [Entry] = []
    private var active: (id: UUID, task: Task<Void, Never>)?

    func submit<Value: Sendable>(
        priority: Priority, operation: @escaping @MainActor () async throws -> Value
    ) -> MetadataImageWrite<Value> {
        let write = MetadataImageWrite<Value>()
        let entry = Entry(id: write.id) {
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

    func supersedeIfWaiting(_ id: UUID) {
        removeWaiting(id)?.fail(MetadataImageWriteSuperseded())
    }

    func cancel(_ id: UUID) {
        if active?.id == id {
            active?.task.cancel()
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
        guard active == nil else { return }
        let entry: Entry
        if !interactive.isEmpty {
            entry = interactive.removeFirst()
        } else if !batch.isEmpty {
            entry = batch.removeFirst()
        } else {
            return
        }
        active = (entry.id, Task(priority: .utility) {
            await entry.run()
            active = nil
            startNext()
        })
    }
}
