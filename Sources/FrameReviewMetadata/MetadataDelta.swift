import Foundation

/// Offsets refer to the common prefix. A length change is one final edit
/// immediately before the unchanged tail (often almost the entire photograph).
package enum MetadataDelta {
    @discardableResult
    package static func differences(from before: Data, to after: Data,
        retain: (Int, Range<Int>, Range<Int>) throws -> Void
    ) rethrows -> Int {
        let block = 4096
        let shared = min(before.count, after.count)
        return try before.withUnsafeBytes { left in
            try after.withUnsafeBytes { right in
                var suffix = 0
                if before.count != after.count, let a = left.baseAddress, let b = right.baseAddress {
                    while suffix + block <= shared,
                          memcmp(a + before.count - suffix - block, b + after.count - suffix - block, block) == 0 {
                        suffix += block
                    }
                    while suffix < shared, left[before.count - suffix - 1] == right[after.count - suffix - 1] {
                        suffix += 1
                    }
                }
                let common = shared - suffix
                if let a = left.baseAddress, let b = right.baseAddress {
                    for offset in stride(from: 0, to: common, by: block) {
                        let end = min(offset + block, common)
                        if memcmp(a + offset, b + offset, end - offset) != 0 {
                            try retain(offset, offset..<end, offset..<end)
                        }
                    }
                }
                if before.count != after.count {
                    try retain(common, common..<(before.count - suffix), common..<(after.count - suffix))
                }
                return suffix
            }
        }
    }

    /// Local history supplies both sides. Receipts verify the complete input
    /// digest and only need to keep the original bytes and the replaced length.
    package static func replace(in bytes: inout Data, at offset: Int, count: Int,
                                with replacement: Data, expecting expected: Data? = nil) throws {
        guard offset >= 0, count >= 0, count <= bytes.count, offset <= bytes.count - count else {
            throw XMPStoreError.conflict
        }
        let range = offset..<(offset + count)
        if let expected, !bytes[range].elementsEqual(expected) { throw XMPStoreError.conflict }
        bytes.replaceSubrange(range, with: replacement)
    }
}
