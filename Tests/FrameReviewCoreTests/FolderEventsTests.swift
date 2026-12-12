import CoreServices
import Testing
@testable import FrameReviewCore

struct FolderEventsTests {
    @Test func atomicArrivalIncludesBothCaptureMembersAndIgnoresNestedFiles() {
        let rename = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile
        let modified = kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile
        let batch = [
            event(".frame-review-1.partial", rename, 11), event("Frame.ARW", rename, 11),
            event(".frame-review-2.partial", rename, 12), event("Frame.JPG", rename, 12),
            event("Frame.XMP", modified), event("Edit/Frame.JPG", modified), event("notes.txt", modified),
        ]
        #expect(FolderEvents.classify(batch, roots: ["/private/tmp/Photos"]) == .files(["Frame.ARW", "Frame.JPG", "Frame.XMP"]))
    }

    @Test func aRenameWithOnlyOneEndpointOrIncompleteStreamRequestsAFullScan() {
        let rename = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile
        let roots: Set<String> = ["/tmp/Photos", "/private/tmp/Photos"]
        #expect(FolderEvents.classify([event("Old.JPG", rename, 10)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([event(".staged.partial", rename, 10)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([event("Edit/Old.JPG", rename)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([event("Old.JPG", rename, 10), event("New.JPG", rename, 11)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([event("Old.JPG", rename, 10), event("New.JPG", rename, 10)], roots: roots) == .files(["Old.JPG", "New.JPG"]))
        #expect(FolderEvents.classify([event("", kFSEventStreamEventFlagMustScanSubDirs)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([event(".alias", kFSEventStreamEventFlagItemIsHardlink)], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([.init(path: "/tmp/Photos", flags: 0, fileID: nil)], roots: roots) == .fullScan)
    }

    @Test func recursiveWatchReportsNestedCompanionsDirectoriesAndUncertainRenames() {
        let modifiedFile = kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile
        let createdDirectory = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir
        let rename = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile
        let roots: Set<String> = ["/private/tmp/Photos"]
        #expect(FolderEvents.classify([event("Child/Grandchild/Frame.XMP", modifiedFile)], roots: roots,
                                      includingSubfolders: true) == .fullScan)
        #expect(FolderEvents.classify([event("Child/Imported directory", createdDirectory)], roots: roots,
                                      includingSubfolders: true) == .fullScan)
        #expect(FolderEvents.classify([event(".Hidden/Frame.JPG", rename, 12)], roots: roots,
                                      includingSubfolders: true) == .fullScan)
        let excluded = [event(".Hidden/Frame.JPG", modifiedFile), event("Example.app/Frame.JPG", modifiedFile),
                        event("Child/CaptureOne/Frame.JPG", modifiedFile), event("Child/notes.txt", modifiedFile)]
        #expect(FolderEvents.classify(excluded, roots: roots, includingSubfolders: true) == nil)
    }

    @Test(arguments: [0, kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified])
    func rootPathWithTrailingSlashRequestsFullScan(_ flags: Int) {
        let roots: Set<String> = ["/tmp/Photos", "/private/tmp/Photos"]
        let rootChange = event("", flags)
        let imageChange = event("Frame.JPG", kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)

        #expect(FolderEvents.classify([rootChange], roots: roots) == .fullScan)
        #expect(FolderEvents.classify([imageChange, rootChange], roots: roots) == .fullScan)
    }

    @Test func completingHistoryReplayDoesNotTurnAFileChangeIntoARootRescan() {
        let roots: Set<String> = ["/private/tmp/Photos"]
        let history = FolderEvents.Event(
            path: "/private/tmp/Photos",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone), fileID: nil
        )
        let photo = event("Arrival.JPG", kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        #expect(FolderEvents.classify([history], roots: roots) == nil)
        #expect(FolderEvents.classify([photo, history], roots: roots) == .files(["Arrival.JPG"]))
    }

    @Test func pendingFileChangesMergeAndAFullScanTakesPrecedence() {
        let first = FolderEvents.Change.files(["First.JPG", "Paired.ARW"])
        let second = FolderEvents.Change.files(["Paired.JPG", "Paired.ARW"])
        #expect(first.including(second) == .files(["First.JPG", "Paired.ARW", "Paired.JPG"]))
        #expect(first.including(.fullScan) == .fullScan)
        #expect(FolderEvents.Change.fullScan.including(second) == .fullScan)
        let tooManyNames = Set((0..<256).map { "Frame-\($0).JPG" })
        #expect(first.including(.files(tooManyNames)) == .fullScan)
    }

    private func event(_ leaf: String, _ flags: Int, _ id: UInt64? = nil) -> FolderEvents.Event {
        .init(path: "/private/tmp/Photos/" + leaf, flags: FSEventStreamEventFlags(flags), fileID: id)
    }
}
