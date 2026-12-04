import Foundation
import os

public enum ReviewHistoryDirection: String, Codable, Sendable {
    case undo, redo
}

public enum MetadataHistoryError: LocalizedError {
    case capacity

    public var errorDescription: String? {
        "This action exceeds the Undo history limit."
    }
}

/// Owned by one user action. It can receive sidecar and image receipts from different writers.
public final class MetadataChangeRecorder: Sendable {
    public static let byteLimit = 256 * 1024 * 1024

    private struct Storage {
        var changes: [MetadataFileChange] = []
        var reservedBytes = 0
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    private let limit: Int

    public init(limit: Int = MetadataChangeRecorder.byteLimit) {
        self.limit = limit
    }

    public var changes: [MetadataFileChange] { storage.withLock { $0.changes } }

    func prepare(from original: Data?, to replacement: Data) throws -> MetadataByteChanges {
        let available = storage.withLock { limit - $0.reservedBytes }
        let bytes = try MetadataByteChanges(from: original ?? Data(), to: replacement, limit: available - 512)
        try storage.withLock {
            let cost = bytes.byteCount + 512
            guard cost <= limit - $0.reservedBytes else { throw MetadataHistoryError.capacity }
            $0.reservedBytes += cost
        }
        return bytes
    }

    func record(_ change: MetadataFileChange) {
        storage.withLock { $0.changes.append(change) }
    }
}

/// An exact, bounded delta. Equal blocks of the image (including compressed pixels) are not retained.
struct MetadataByteChanges: Sendable {
    private struct Block: Sendable {
        let offset: Int
        let before: Data
        let after: Data

        var byteCount: Int { before.count + after.count + 64 }
    }

    private let blocks: [Block]
    let byteCount: Int

    init(from before: Data, to after: Data, limit: Int) throws {
        let blockSize = 4_096
        let shared = min(before.count, after.count)
        var changes: [Block] = []
        var cost = 0
        func append(_ offset: Int, before lhs: Range<Int>, after rhs: Range<Int>) throws {
            let next = lhs.count + rhs.count + 64
            guard next <= limit - cost else { throw MetadataHistoryError.capacity }
            cost += next
            changes.append(Block(offset: offset, before: before.subdata(in: lhs), after: after.subdata(in: rhs)))
        }
        try before.withUnsafeBytes { left in
            try after.withUnsafeBytes { right in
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
                            try append(offset, before: range, after: range)
                        }
                    }
                }
                if before.count != after.count {
                    try append(common, before: common..<(before.count - suffix), after: common..<(after.count - suffix))
                }
            }
        }
        blocks = changes
        byteCount = cost
    }

    func applying(_ direction: ReviewHistoryDirection, to original: Data) throws -> Data {
        var result = original
        for block in blocks.reversed() {
            let expected = direction == .undo ? block.after : block.before
            let replacement = direction == .undo ? block.before : block.after
            let range = block.offset..<(block.offset + expected.count)
            guard range.upperBound <= result.count, result[range].elementsEqual(expected) else {
                throw XMPStoreError.conflict
            }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }
}
