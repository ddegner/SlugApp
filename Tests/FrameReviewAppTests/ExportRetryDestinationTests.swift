import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportRetryDestinationTests {
    private let volumeUUID = "741E519E-8693-4E3A-B01C-C1E602699831"

    @Test func restoredFolderCanUseARenumberedDeviceOnTheOriginalVolume() throws {
        let original = try FolderState().snapshot()
        let destination = ExportRetryDestination(snapshot: original, bookmark: Data(), volumeUUID: volumeUUID)
        let remounted = try FolderState(device: original.device + 1).snapshot()

        #expect(destination.matchesRestored(original, volumeUUID: volumeUUID))
        #expect(destination.matchesRestored(remounted, volumeUUID: volumeUUID))
        #expect(!destination.matchesRestored(remounted, volumeUUID: nil))
        #expect(!destination.matchesRestored(remounted, volumeUUID: UUID().uuidString))
    }

    @Test(arguments: [nil, ""] as [String?])
    func aFolderWithoutAVolumeUUIDRequiresTheExactSavedSnapshot(_ unidentifiedVolume: String?) throws {
        let original = try FolderState().snapshot()
        let destination = ExportRetryDestination(snapshot: original, bookmark: Data(), volumeUUID: unidentifiedVolume)

        #expect(destination.matchesRestored(original, volumeUUID: unidentifiedVolume))
        #expect(try !destination.matchesRestored(FolderState(device: original.device + 1).snapshot(), volumeUUID: unidentifiedVolume))
    }

    @Test func restoringOnTheSameVolumeStillRequiresTheSameCanonicalPathInodeAndBirthTime() throws {
        let original = try FolderState().snapshot()
        let destination = ExportRetryDestination(snapshot: original, bookmark: Data(), volumeUUID: volumeUUID)
        let changes = [
            FolderState(url: URL(filePath: "/Volumes/Delivery/Renamed", directoryHint: .isDirectory)),
            FolderState(inode: original.inode + 1),
            FolderState(createdSeconds: original.createdSeconds + 1),
            FolderState(createdNanoseconds: original.createdNanoseconds + 1),
        ]
        for change in changes {
            #expect(try !destination.matchesRestored(change.snapshot(), volumeUUID: volumeUUID))
        }
    }

    @Test func launchRequiresTheExactSnapshotCapturedWhenTheFolderWasOpened() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "frame-review-retry-destination-\(UUID().uuidString)",
                                                        directoryHint: .isDirectory)
        let folder = root.appending(path: "Delivery", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let lease = FolderLease(folder)
        let current = try #require(IngestDirectorySnapshot(folder))
        let opened = ExportRetryDestination.Opened(lease: lease, snapshot: current, volumeUUID: lease.currentVolumeUUID)
        try opened.validate()

        let differentDevice = try FolderState(url: current.url, device: current.device &+ 1, inode: current.inode,
                                              createdSeconds: current.createdSeconds, createdNanoseconds: current.createdNanoseconds).snapshot()
        let stale = ExportRetryDestination.Opened(lease: lease, snapshot: differentDevice, volumeUUID: lease.currentVolumeUUID)
        #expect(throws: ExportProtocolError.self) { try stale.validate() }

        try manager.moveItem(at: folder, to: root.appending(path: "Moved Delivery", directoryHint: .isDirectory))
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(throws: ExportProtocolError.self) { try opened.validate() }
    }

    private struct FolderState: Encodable {
        var url = URL(filePath: "/Volumes/Delivery/Approved", directoryHint: .isDirectory)
        var device: Int32 = 16777290
        var inode: UInt64 = 16
        var createdSeconds = 1795715382
        var createdNanoseconds = 17

        func snapshot() throws -> IngestDirectorySnapshot {
            try JSONDecoder().decode(IngestDirectorySnapshot.self, from: JSONEncoder().encode(self))
        }
    }
}
