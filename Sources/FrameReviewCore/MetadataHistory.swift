import CryptoKit
import Foundation
import FrameReviewMetadata
import os

public enum ReviewHistoryDirection: String, Codable, Sendable {
    case undo, redo
}

/// One session's budget. A reservation lives as long as the history bytes it accounts for.
public final class MetadataHistoryBudget: Sendable {
    public final class Reservation: Sendable {
        private let budget: MetadataHistoryBudget
        public let count: Int

        fileprivate init(budget: MetadataHistoryBudget, count: Int) {
            self.budget = budget
            self.count = count
        }

        deinit { budget.release(count) }
    }

    public let limit: Int
    private let used = OSAllocatedUnfairLock(initialState: 0)

    fileprivate let spill: MetadataHistoryBudget?
    public init(limit: Int, spillLimit: Int = 2 * 1024 * 1024 * 1024) {
        self.limit = max(0, limit)
        spill = spillLimit > 0 ? MetadataHistoryBudget(limit: spillLimit, spillLimit: 0) : nil
    }

    public var retainedBytes: Int { used.withLock { $0 } }

    public func reserve(_ count: Int) -> Reservation? {
        claim(count) ? Reservation(budget: self, count: count) : nil
    }

    fileprivate func claim(_ count: Int) -> Bool {
        used.withLock {
            guard count >= 0, count <= limit - $0 else { return false }
            $0 += count
            return true
        }
    }

    fileprivate func release(_ count: Int) {
        used.withLock { $0 -= count }
    }
}

/// Owned by one user action. It can receive sidecar and image receipts from different writers.
public final class MetadataChangeRecorder: Sendable {
    public static let byteLimit = 256 * 1024 * 1024

    private struct Storage {
        var changes: [MetadataFileChange] = []
        var capacityExceeded = false
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    private let budget: MetadataHistoryBudget
    public let batch: MetadataBatchJournal?

    public convenience init(limit: Int = MetadataChangeRecorder.byteLimit) {
        self.init(budget: MetadataHistoryBudget(limit: limit))
    }

    public init(budget: MetadataHistoryBudget, batch: MetadataBatchJournal? = nil) {
        self.budget = budget
        self.batch = batch
    }

    public var changes: [MetadataFileChange] { storage.withLock { $0.changes } }
    public var capacityExceeded: Bool { storage.withLock { $0.capacityExceeded } }

    /// Reserve the capture references and labels before allocating any file deltas.
    /// If even the scope will not fit, prepareRequired must stop before publication.
    public func reserveScope(bytes: Int, evictOldest: () -> Bool) -> MetadataHistoryBudget.Reservation? {
        guard !capacityExceeded else { return nil }
        if (0...budget.limit).contains(bytes) {
            repeat {
                if let held = budget.reserve(bytes) { return held }
            } while evictOldest()
        }
        storage.withLock { $0.capacityExceeded = true }
        return nil
    }

    public func takeChanges() -> [MetadataFileChange] {
        storage.withLock {
            let changes = $0.changes
            $0.changes = []
            return changes
        }
    }

    func prepare(from original: Data?, to replacement: Data) -> MetadataByteChanges? {
        try? prepareRequired(from: original, to: replacement)
    }

    func prepareRequired(from original: Data?, to replacement: Data) throws -> MetadataByteChanges {
        guard !capacityExceeded else { throw XMPStoreError.tooLarge }
        let before = original ?? Data()
        if let bytes = MetadataByteChanges(from: before, to: replacement, budget: budget) { return bytes }
        do {
            guard let spill = budget.spill else { throw XMPStoreError.tooLarge }
            return try MetadataByteChanges(spilling: before, to: replacement, budget: spill)
        } catch {
            // Never discard receipts for earlier publications in this command.
            storage.withLock { $0.capacityExceeded = true }
            throw error
        }
    }

    func record(_ change: MetadataFileChange) {
        storage.withLock { $0.changes.append(change) }
    }
}

/// Only the inverse delta is written to the private temporary directory.
/// Keep it for the lifetime of the Undo or Redo entry and check it before replay.
private final class StoredMetadataDelta: Sendable {
    private let url: URL
    private let digest: Data
    private let reservation: MetadataHistoryBudget.Reservation

    init(_ data: Data, budget: MetadataHistoryBudget) throws {
        guard let reservation = budget.reserve(data.count) else { throw XMPStoreError.tooLarge }
        self.reservation = reservation
        digest = Data(SHA256.hash(data: data))
        url = FileManager.default.temporaryDirectory.appending(path: "Slug-Undo-\(UUID().uuidString)")
        try data.write(to: url, options: .withoutOverwriting)
        do { _ = try read() }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func read() throws -> Data {
        let data = try Data(contentsOf: url)
        guard Data(SHA256.hash(data: data)) == digest else { throw XMPStoreError.conflict }
        return data
    }

    deinit {
        let file = url
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: file) }
    }
}

/// An exact, bounded delta. Equal blocks of the image (including compressed pixels) are not retained.
struct MetadataByteChanges: Sendable {
    private struct Block: Codable, Sendable {
        let offset: Int
        let before: Data
        let after: Data
    }

    private let blocks: [Block]
    private let stored: StoredMetadataDelta?
    private let reservation: MetadataHistoryBudget.Reservation?
    let byteCount: Int

    init?(from before: Data, to after: Data, budget: MetadataHistoryBudget) {
        let receiptOverhead = 512
        guard budget.claim(receiptOverhead) else { return nil }
        let blockSize = 4_096
        let shared = min(before.count, after.count)
        var changes: [Block] = []
        var cost = 0
        func append(_ offset: Int, before lhs: Range<Int>, after rhs: Range<Int>) -> Bool {
            let next = lhs.count + rhs.count + 64
            guard budget.claim(next) else { return false }
            cost += next
            changes.append(Block(offset: offset, before: before.subdata(in: lhs), after: after.subdata(in: rhs)))
            return true
        }
        let fits = before.withUnsafeBytes { left in
            after.withUnsafeBytes { right in
                var suffix = 0
                if before.count != after.count, let l = left.baseAddress, let r = right.baseAddress {
                    // Align a shifted unchanged tail so JPEG header insertions do not store the scan data.
                    while suffix + blockSize <= shared,
                          memcmp(l + before.count - suffix - blockSize,
                                 r + after.count - suffix - blockSize, blockSize) == 0 {
                        suffix += blockSize
                    }
                    while suffix < shared, left[before.count - suffix - 1] == right[after.count - suffix - 1] {
                        suffix += 1
                    }
                }
                let common = shared - suffix
                if let l = left.baseAddress, let r = right.baseAddress {
                    for offset in stride(from: 0, to: common, by: blockSize) {
                        let count = min(blockSize, common - offset)
                        if memcmp(l + offset, r + offset, count) != 0 {
                            let range = offset..<(offset + count)
                            guard append(offset, before: range, after: range) else { return false }
                        }
                    }
                }
                if before.count != after.count {
                    return append(common, before: common..<(before.count - suffix), after: common..<(after.count - suffix))
                }
                return true
            }
        }
        guard fits else {
            changes.removeAll()
            budget.release(cost + receiptOverhead)
            return nil
        }
        stored = nil
        blocks = changes
        byteCount = cost + receiptOverhead
        reservation = MetadataHistoryBudget.Reservation(budget: budget, count: byteCount)
    }

    fileprivate init(spilling before: Data, to after: Data, budget: MetadataHistoryBudget) throws {
        // Bound the working allocation for a single image while encoding its delta.
        let scratch = MetadataHistoryBudget(limit: min(budget.limit, MetadataChangeRecorder.byteLimit), spillLimit: 0)
        guard let delta = MetadataByteChanges(from: before, to: after, budget: scratch) else { throw XMPStoreError.tooLarge }
        stored = try StoredMetadataDelta(delta.archive(), budget: budget)
        blocks = []
        reservation = nil
        byteCount = 0
    }

    func archive() throws -> Data {
        if let stored { return try stored.read() }
        return try PropertyListEncoder().encode(blocks)
    }

    init(archive: Data) throws {
        let values = try PropertyListDecoder().decode([Block].self, from: archive)
        let count = values.reduce(512) { $0 + $1.before.count + $1.after.count + 64 }
        guard let receipt = MetadataHistoryBudget(limit: MetadataChangeRecorder.byteLimit).reserve(count) else {
            throw XMPStoreError.tooLarge
        }
        stored = nil
        blocks = values
        reservation = receipt
        byteCount = count
    }

    func applying(_ direction: ReviewHistoryDirection, to original: Data) throws -> Data {
        var result = original
        let values = try stored.map { try PropertyListDecoder().decode([Block].self, from: $0.read()) } ?? blocks
        for block in values.reversed() {
            let expected = direction == .undo ? block.after : block.before
            let replacement = direction == .undo ? block.before : block.after
            guard block.offset >= 0, block.offset <= result.count - expected.count else { throw XMPStoreError.conflict }
            let range = block.offset..<(block.offset + expected.count)
            guard range.upperBound <= result.count, result[range].elementsEqual(expected) else {
                throw XMPStoreError.conflict
            }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }
}
