import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct IngestVolumeDiscoveryTests {
    @Test func simultaneousMountsUseTheFirstCardOnceAndWaitForManualStart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        _ = workspace.access.authorize(fixture.root)
        probe.attached = [fixture.second, fixture.first, fixture.drive]
        for volume in [fixture.drive, fixture.first, fixture.second, fixture.first] {
            workspace.reviewVolumeDidMount(at: volume.url)
        }
        await fixture.settle()

        let draft = try #require(workspace.ingestDraft)
        #expect(fixture.presentations == 1)
        #expect(draft.cardSelection == .trigger(fixture.first.url.standardizedFileURL))
        #expect(draft.ingestMountedVolumes == [fixture.second, fixture.first, fixture.drive])
        #expect(draft.ingestSources.map(\.lease.url.path) == [fixture.first.id])
        #expect(probe.reads == [fixture.drive.id, fixture.first.id, fixture.second.id])
        #expect(probe.listings == 1)
        #expect(!workspace.runningTransfer && workspace.transferTask == nil)
        workspace.cancelTransferDraft(draft)
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        workspace.reviewVolumeDidMount(at: fixture.second.url)
        await fixture.settle()
        #expect(workspace.dialog == nil && fixture.presentations == 1)
        #expect(probe.reads.count == 3 && probe.listings == 1)
    }

    @Test func lateCardResultCannotReopenAPathRemountedAsAnOrdinaryDrive() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        let card = fixture.first
        probe.attached = [card]
        probe.delay = .read
        workspace.reviewVolumeDidMount(at: card.url)
        let late = try #require(fixture.discovery.reading)
        try await probe.waitUntilSuspended()
        workspace.reviewVolumeDidUnmount(at: card.url)
        probe.attached = [IngestMountedVolume(url: card.url, name: "Replacement", kind: .drive)]
        workspace.reviewVolumeDidMount(at: card.url)
        await fixture.settle()
        probe.resume()
        await late.value
        #expect(fixture.presentations == 0 && probe.listings == 0)
        #expect(workspace.dialog == nil)
        workspace.reviewVolumeDidUnmount(at: card.url)
        probe.attached = [card]
        workspace.reviewVolumeDidMount(at: card.url)
        await fixture.settle()
        #expect(fixture.presentations == 1)
        #expect(workspace.ingestDraft?.ingestMountedVolumes == [card])
    }

    @Test(arguments: [true, false])
    func replacingACardDuringAccessDoesNotSelectTheNewMount(_ explicitChoice: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe, card) = (fixture.workspace, fixture.probe, fixture.first)
        probe.attached = [card]
        workspace.reviewVolumeDidMount(at: card.url)
        await fixture.settle()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.ingestSources.isEmpty && draft.ingestCardsNeedAccess)
        workspace.beginIngestCardAccess(draft, adding: explicitChoice ? card.url : nil)
        #expect(draft.cardSelection == .pendingAccess(card.url))

        // The replacement has the same name, kind and mount point as the original.
        probe.editing = true
        workspace.reviewVolumeDidUnmount(at: card.url)
        workspace.reviewVolumeDidMount(at: card.url)
        await fixture.settle()
        probe.editing = false
        _ = workspace.access.authorize(fixture.root)
        workspace.finishIngestCardAccess(draft, granted: true)
        #expect(draft.ingestMountedVolumes == [card])
        #expect(!draft.ingestCardsNeedAccess && draft.ingestSources.isEmpty)
        #expect(draft.ingestFolderChoices.isEmpty && fixture.presentations == 1)
        workspace.chooseIngestFolders(draft, startingAt: card.url)
        #expect(draft.ingestSources.map(\.lease.url.path) == [card.id])
    }

    @Test(arguments: [true, false])
    func cardAccessHonorsTheOriginalTriggerAndCancellation(_ granted: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        probe.attached = [fixture.second, fixture.first]
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        await fixture.settle()
        let draft = try #require(workspace.ingestDraft)
        workspace.beginIngestCardAccess(draft, adding: nil)
        if granted { _ = workspace.access.authorize(fixture.root) }
        workspace.finishIngestCardAccess(draft, granted: granted)
        #expect(draft.ingestSources.map(\.lease.url.path) == (granted ? [fixture.first.id] : []))
        if !granted {
            _ = workspace.access.authorize(fixture.root)
            workspace.reviewVolumeDidUnmount(at: fixture.second.url)
            workspace.reviewVolumeDidMount(at: fixture.drive.url)
            await fixture.settle()
            #expect(draft.ingestSources.isEmpty)
        }
    }

    @Test func renamingAMountKeepsDisplayChangesSeparateFromMovingTheSource() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe, card, renamed) = (fixture.workspace, fixture.probe, fixture.first, fixture.second)
        _ = workspace.access.authorize(fixture.root)
        probe.attached = [card]
        workspace.beginIngest()
        await fixture.settle()
        let draft = try #require(workspace.ingestDraft)
        let source = try #require(draft.ingestSources.first)
        fixture.discovery.renamed(.init(localizedVolumeName: "Label", volumeURL: card.url,
                                        oldLocalizedVolumeName: card.name, oldVolumeURL: card.url), in: workspace)
        #expect(draft.ingestMountedVolumes.first?.name == "Label")
        #expect(draft.ingestSources.first?.id == source.id && draft.ingestSources.first?.problem == source.problem)

        probe.attached = [renamed]
        fixture.discovery.renamed(.init(localizedVolumeName: renamed.name, volumeURL: renamed.url,
                                        oldLocalizedVolumeName: "Label", oldVolumeURL: card.url), in: workspace)
        workspace.reviewVolumeDidMount(at: renamed.url)
        await fixture.settle()
        #expect(draft.ingestMountedVolumes == [renamed])
        #expect(draft.ingestSources.map(\.lease.url.path) == [card.id])
        #expect(draft.ingestSources.first?.problem == "Source disconnected. Read it again.")
        #expect(probe.reads == [card.id] && probe.listings == 1)
        workspace.cancelTransferDraft(draft)

        // A subsequent rename with no draft must not prompt, and the old path is free for a new card.
        probe.attached = [card]
        fixture.discovery.renamed(.init(localizedVolumeName: card.name, volumeURL: card.url,
                                        oldLocalizedVolumeName: renamed.name, oldVolumeURL: renamed.url), in: workspace)
        workspace.reviewVolumeDidMount(at: card.url)
        await fixture.settle()
        #expect(workspace.dialog == nil && fixture.presentations == 1)
        probe.attached.append(renamed)
        workspace.reviewVolumeDidMount(at: renamed.url)
        await fixture.settle()
        #expect(fixture.presentations == 2)
        #expect(workspace.ingestDraft?.ingestSources.map(\.lease.url.path) == [renamed.id])
    }

    @Test func manualOpeningAndClosingSuppressesAnOutstandingCardPrompt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        probe.attached = [fixture.first]
        probe.delay = .read
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        let late = try #require(fixture.discovery.reading)
        try await probe.waitUntilSuspended()
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        await fixture.discovery.listing?.value
        workspace.cancelTransferDraft(draft)
        probe.resume()
        await late.value
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        await fixture.settle()
        #expect(workspace.dialog == nil && fixture.presentations == 1)
        #expect(probe.reads == [fixture.first.id])
        #expect(draft.ingestMountedVolumes.isEmpty)
    }

    @Test func notificationsOverrideALateInitialListWithoutDisruptingTheEditor() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        _ = workspace.access.authorize(fixture.root)
        probe.attached = [fixture.first, fixture.second]
        probe.delay = .list
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        try await probe.waitUntilSuspended()
        draft.ingestOptions.slug = "In progress"
        probe.editing = true
        workspace.reviewVolumeDidUnmount(at: fixture.second.url)
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        probe.resume()
        await fixture.settle()
        #expect(workspace.ingestDraft === draft)
        #expect(draft.ingestOptions.slug == "In progress" && draft.ingestSources.isEmpty)
        #expect(draft.ingestMountedVolumes == [fixture.first])
        #expect(fixture.presentations == 1)
        #expect(probe.reads == [fixture.first.id] && probe.listings == 1)
    }

    @Test func closingAndReopeningDiscardsThePreviousListEvenWhenItFinishesLast() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        probe.attached = [fixture.first]
        probe.delay = .list
        workspace.beginIngest()
        let late = try #require(fixture.discovery.listing)
        try await probe.waitUntilSuspended()
        workspace.cancelTransferDraft(try #require(workspace.ingestDraft))
        probe.attached = [fixture.second]
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        await fixture.settle()
        probe.resume()
        await late.value
        #expect(draft.ingestMountedVolumes == [fixture.second])
        #expect(probe.reads == [fixture.second.id] && probe.listings == 2)
        #expect(fixture.presentations == 2)
    }

    @Test func manualSelectionStaysUncheckedAcrossDriveChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        _ = workspace.access.authorize(fixture.root)
        probe.attached = [fixture.first, fixture.second]
        workspace.beginIngest()
        await fixture.settle()
        let draft = try #require(workspace.ingestDraft)
        #expect(draft.ingestSources.isEmpty)
        workspace.chooseIngestFolders(draft, startingAt: fixture.first.url)
        let source = try #require(draft.ingestSources.first)
        workspace.removeIngestSource(source.id, in: draft)
        workspace.reviewVolumeDidUnmount(at: fixture.second.url)
        probe.attached = [fixture.first, fixture.drive]
        workspace.reviewVolumeDidMount(at: fixture.drive.url)
        await fixture.settle()
        #expect(draft.ingestSources.isEmpty)
        #expect(draft.ingestMountedVolumes == [fixture.first, fixture.drive])
        #expect(probe.listings == 1 && probe.reads.count == 3)
    }

    @Test(arguments: [true, false])
    func editorAndPreferenceAreCheckedBeforeAndAfterAProbe(_ editing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, probe) = (fixture.workspace, fixture.probe)
        probe.attached = [fixture.first, fixture.second]
        probe.delay = .read
        workspace.reviewVolumeDidMount(at: fixture.first.url)
        try await probe.waitUntilSuspended()
        probe.editing = editing
        workspace.preferences.opensIngestForMemoryCards = editing
        workspace.reviewVolumeDidMount(at: fixture.second.url)
        probe.resume()
        await fixture.settle()
        #expect(fixture.presentations == 0)
        #expect(workspace.dialog == nil)
        #expect(probe.reads == [fixture.first.id] && probe.listings == 0)
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let first: IngestMountedVolume
        let second: IngestMountedVolume
        let drive: IngestMountedVolume
        let workspace: Workspace
        let probe = Probe()
        let discovery: IngestVolumeDiscovery
        var presentations = 0

        init() throws {
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "IngestVolumes-\(UUID())", directoryHint: .isDirectory)
            func volume(_ name: String, _ kind: IngestMountedVolumeKind) throws -> IngestMountedVolume {
                let url = directory.appending(path: name, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return IngestMountedVolume(url: url, name: name, kind: kind)
            }
            root = directory
            first = try volume("Z card", .card)
            second = try volume("A card", .card)
            drive = try volume("Drive", .drive)
            workspace = testWorkspace(supportDirectory: directory.appending(path: "Support"))
            discovery = IngestVolumeDiscovery(probe: probe, editing: { [probe] in probe.editing })
            workspace.transferWorkflow.ingestVolumes = discovery
            workspace.preferences.opensIngestForMemoryCards = true
            workspace.presentTransferWindow = { [weak self] _ in self?.presentations += 1 }
        }

        func settle() async {
            while let task = discovery.listing ?? discovery.reading { await task.value }
        }

        func remove() {
            probe.resume()
            if let draft = workspace.ingestDraft { workspace.cancelTransferDraft(draft) }
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Deliberately returns its original answer even after cancellation.
    @MainActor
    private final class Probe: IngestVolumeProbing {
        enum Delay { case list, read }
        var attached: [IngestMountedVolume] = []
        var editing = false
        var listings = 0
        var reads: [String] = []
        var delay: Delay?
        private var suspended: CheckedContinuation<Void, Never>?

        func mountedURLs() async -> [URL] {
            listings += 1
            let urls = attached.map(\.url)
            await pause(.list)
            return urls
        }

        func volume(at url: URL) async -> IngestMountedVolume? {
            reads.append(url.path)
            let volume = attached.first { $0.id == url.path }
            await pause(.read)
            return volume
        }

        private func pause(_ operation: Delay) async {
            guard delay == operation else { return }
            delay = nil
            await withCheckedContinuation { suspended = $0 }
        }

        func waitUntilSuspended() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while suspended == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(suspended != nil)
        }

        func resume() {
            suspended?.resume()
            suspended = nil
        }
    }
}
