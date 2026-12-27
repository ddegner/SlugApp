import Observation
import Foundation

/// Only visible folders observe their immediate children. Descendants load when disclosed.
@MainActor @Observable
final class FolderSidebarNode: Identifiable {
    let reference: FolderReference
    nonisolated var id: String { reference.path }
    var isExpanded = false
    private(set) var children: [FolderSidebarNode] = []
    var problem: String?
    @ObservationIgnored private var authorization: (source: AnyHashable, id: UUID, task: Task<FolderLease, any Error>)?

    init(_ reference: FolderReference) { self.reference = reference }

    /// Descendants share both an in-flight resolution and the retained root grant.
    func rootLease(for source: AnyHashable, resolve: @escaping @MainActor () async throws -> FolderLease) async throws -> FolderLease {
        let request: (source: AnyHashable, id: UUID, task: Task<FolderLease, any Error>)
        if let authorization, authorization.source == source {
            request = authorization
        } else {
            authorization?.task.cancel()
            request = (source, UUID(), Task { try await resolve() })
            authorization = request
        }
        let lease: FolderLease
        do {
            lease = try await request.task.value
        } catch {
            if authorization?.id == request.id { authorization = nil }
            throw error
        }
        try Task.checkCancellation()
        guard authorization?.id == request.id else { throw CancellationError() }
        return lease
    }

    func clearAuthorization() {
        authorization?.task.cancel()
        authorization = nil
    }

    isolated deinit { authorization?.task.cancel() }

    func updateChildren(_ references: [FolderReference]) {
        let existing = Dictionary(uniqueKeysWithValues: children.map { ($0.id, $0) })
        children = references.map { existing[$0.path] ?? FolderSidebarNode($0) }
        problem = nil
    }

    var visibleDescendants: [FolderSidebarNode] {
        guard isExpanded else { return [] }
        var result: [FolderSidebarNode] = []
        var pending = Array(children.reversed())
        while let node = pending.popLast() {
            result.append(node)
            if node.isExpanded { pending.append(contentsOf: node.children.reversed()) }
        }
        return result
    }
}
