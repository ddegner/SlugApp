import Foundation
import FrameReviewCore
import os

@MainActor
final class ReviewFileHistory {
    var receipt: ReviewFileHistoryReceipt
    var jobID: UUID?
    let retired = OSAllocatedUnfairLock(initialState: Set<UUID>())

    init(_ receipt: ReviewFileHistoryReceipt) { self.receipt = receipt }

    var byteCount: Int {
        receipt.members.reduce(0) { $0 + 768 + $1.original.url.path.utf8.count + $1.moved.url.path.utf8.count }
    }

    func rebind(_ expected: PhotoFile, to actual: PhotoFile) { receipt.rebind(expected, to: actual) }
}

struct ReviewFolderHistory {
    let original: URL
    let moved: URL
    let identity: FolderScanRootIdentity
    let originalParent: FolderScanRootIdentity
    let movedParent: FolderScanRootIdentity
    let originalLease: FolderLease
    let movedLease: FolderLease
}
