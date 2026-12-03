import Foundation

struct ReviewDebounceClock: Sendable {
    let sleep: @Sendable (Duration) async throws -> Void

    static let continuous = Self { duration in try await Task.sleep(for: duration) }
}
