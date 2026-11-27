import AppKit
import Foundation
import FrameReviewCore
import Observation
import Testing
import os
@testable import FrameReviewApp

@MainActor
struct ReviewTabTests {
    @Test func backgroundInspectorCoalescesChangesAndResumesWithTheActualFocus() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let second = captures[1]
            let third = captures[2]
            let workspace = Workspace(supportDirectory: root.appendingPathComponent("Support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(first.id, extending: false, toggling: false)

            let gates = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
            var waits = gates.stream.makeAsyncIterator()
            let presentation = ContactSheetInspectorPresentation {
                await withCheckedContinuation { gates.continuation.yield($0) }
            }
            var authoritativeOverride: InspectorPresentationSnapshot?
            presentation.deferUpdates(for: tab.id) {
                authoritativeOverride ?? InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            }
            #expect(presentation.snapshot?.capture == first)
            #expect(presentation.snapshot(for: tab.id)?.capture == first)
            #expect(presentation.snapshot(for: UUID()) == nil)

            tab.choose(second.id, extending: false, toggling: false)
            let releaseSecond = try #require(await waits.next())
            let pendingSecond = try #require(presentation.pending)
            #expect(workspace.focusedCapture == second)
            #expect(presentation.snapshot?.capture == first)
            #expect(!presentation.permitsEditing(first, current: workspace.focusedCapture, in: tab.id))
            #expect(!presentation.permitsEditing(second, current: workspace.focusedCapture, in: tab.id))

            tab.choose(third.id, extending: false, toggling: false)
            let releaseThird = try #require(await waits.next())
            let pendingThird = try #require(presentation.pending)
            releaseSecond.resume()
            await pendingSecond.value
            #expect(pendingSecond.isCancelled)
            #expect(presentation.snapshot?.capture == first)

            releaseThird.resume()
            await pendingThird.value
            #expect(presentation.snapshot?.capture == third)

            let thirdSnapshot = try #require(presentation.snapshot)
            tab.choose(second.id, extending: false, toggling: false)
            let releaseDiscarded = try #require(await waits.next())
            let discarded = try #require(presentation.pending)
            // Force the timer's authority check to see the newer capture before the observer rearms.
            authoritativeOverride = thirdSnapshot
            releaseDiscarded.resume()
            await discarded.value
            #expect(presentation.snapshot == thirdSnapshot)
            authoritativeOverride = nil
            workspace.ratings[first.id] = 4
            let releaseRescheduled = try #require(await waits.next())
            let rescheduled = try #require(presentation.pending)
            releaseRescheduled.resume()
            await rescheduled.value
            #expect(presentation.snapshot?.capture == second)

            tab.choose(third.id, extending: false, toggling: false)
            let releaseSuperseded = try #require(await waits.next())
            let superseded = try #require(presentation.pending)
            presentation.resumeLiveUpdates()
            #expect(presentation.snapshot == nil)
            #expect(presentation.permitsEditing(third, current: workspace.focusedCapture, in: tab.id))
            #expect(!presentation.permitsEditing(second, current: workspace.focusedCapture, in: tab.id))
            releaseSuperseded.resume()
            await superseded.value
            #expect(superseded.isCancelled)
            #expect(presentation.snapshot == nil)
        }
    }

    @Test func switchesBetweenUnfilteredAndFilteredViews() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.map(\.filename) == ["Frame_2.JPG", "Frame_10.ARW", "Frame_20.JPG"])
            let first = captures[0]
            let middle = captures[1]
            let last = captures[2]
            let tab = ReviewTab(lease: FolderLease(root))
            let marks = [first.id: LocalMark(picked: true), last.id: LocalMark(picked: true, label: .red)]
            let ratings = [middle.id: 3, last.id: 5]
            let knownLabelIDs = Set(captures.map(\.id))
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: marks, ratings: ratings)
            expectVisible(tab, captures)
            tab.choose(last.id, extending: false, toggling: false)

            tab.reverse = true
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [last, middle, first])

            tab.scope = .picks
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [last, first])

            tab.scope = .selected
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [last])

            tab.scope = .all
            tab.reverse = false
            tab.enabledRatings = Set(3...5)
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [middle, last])

            tab.enabledColors = [.red]
            tab.updateVisible(marks: marks, ratings: ratings, knownLabelIDs: knownLabelIDs)
            expectVisible(tab, [last])

            tab.enabledRatings = ReviewTab.allRatings
            tab.enabledColors = [.none]
            tab.updateVisible(marks: marks, ratings: ratings, knownLabelIDs: knownLabelIDs)
            expectVisible(tab, [first, middle])
            #expect(tab.focus == first.id)
            #expect(tab.selection == [last.id])

            tab.enabledColors = ReviewTab.allColors
            tab.sort = .rating
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [last, middle, first])

            tab.sort = .filename
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, captures)

            tab.choose(last.id, extending: false, toggling: false)
            tab.reference = last.id
            tab.isLoading = true
            tab.replaceCaptures([first, middle], complete: false, marks: marks, ratings: ratings)
            #expect(tab.focus == last.id)
            #expect(tab.focused == nil)
            #expect(tab.selection == [last.id])
            #expect(tab.reference == last.id)

            tab.isLoading = false
            tab.replaceCaptures([first, middle], complete: true, marks: marks, ratings: ratings)
            expectVisible(tab, [first, middle])
            #expect(tab.selection.isEmpty)
            #expect(tab.reference == nil)
            #expect(tab.focus == first.id)
        }
    }

    @Test func refreshesSamePathCompanionWithoutChangingReviewIdentity() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let middle = captures[1]
            let pairedJPEG = try #require(middle.raster)
            let tab = ReviewTab(lease: FolderLease(root))
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(middle.id, extending: false, toggling: false)
            tab.reference = middle.id
            let generation = tab.layoutGeneration

            try Data([1, 2]).write(to: pairedJPEG.url, options: .atomic)
            let rescanned = try await scan(root)
            try #require(rescanned.map(\.id) == captures.map(\.id))
            #expect(rescanned[1].primary.revision == middle.primary.revision)
            #expect(rescanned[1].raster?.revision != pairedJPEG.revision)
            tab.replaceCaptures(rescanned, complete: true, marks: [:], ratings: [:])

            expectVisible(tab, rescanned)
            #expect(tab.layoutGeneration == generation + 1)
            #expect(tab.selection == [middle.id])
            #expect(tab.focused == rescanned[1])
            #expect(tab.pinned == rescanned[1])
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(tab.layoutGeneration == generation + 1)
        }
    }

    @Test func observesFilteredOutReferenceOnlyAfterItsSnapshotChanges() async throws {
        try await withFolder { root in
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            workspace.refresh()
            await tab.scanTask?.value
            let pin = try #require(tab.captures.first { $0.isPair })
            let jpeg = try #require(pin.raster)
            let candidate = try #require(tab.captures.last)
            tab.mode = .compare
            tab.reference = pin.id
            workspace.setFilenameQuery(candidate.filename, in: tab)
            #expect(tab.visible == [candidate])
            #expect(tab.pinned == pin)
            let generation = tab.layoutGeneration
            let changes = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = tab.pinned
            } onChange: {
                changes.withLock { $0 += 1 }
            }

            workspace.refresh()
            await tab.scanTask?.value
            #expect(changes.withLock { $0 } == 0)

            try Data([1, 2]).write(to: jpeg.url, options: .atomic)
            workspace.refresh()
            await tab.scanTask?.value
            #expect(changes.withLock { $0 } == 1)
            #expect(tab.pinned?.id == pin.id)
            #expect(tab.pinned?.raster?.revision != jpeg.revision)
            #expect(tab.visible == [candidate])
            #expect(tab.layoutGeneration == generation)
        }
    }

    @Test func nativeGridSelectAllUsesVisibleWorkspaceSelection() async throws {
        try await withFolder { root in
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            workspace.setFilenameQuery("Frame_10", in: tab)
            let visible = try #require(tab.visible.first)
            let controller = GridController(workspace: workspace, tab: tab, filmstrip: false)
            let grid = try #require((controller.view as? NSScrollView)?.documentView as? GridSurface)

            grid.selectAll(nil)

            #expect(workspace.currentSelection == [visible])
        }
    }

    @Test func liveFindSelectsEveryMatchingCaptureAndKeepsTheSelectionOnClear() async throws {
        try await withFolder { root in
            for name in [
                "Café Waterfront 0056.ARW", "Café Waterfront 0056.JPG", "DSC_0007.JPG",
                "Z8_0056.NEF", "DSC_1002.JPG", "DSC_1056.JPG",
            ] {
                try Data([0]).write(to: root.appendingPathComponent(name))
            }
            let captures = try await scan(root)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let unrelatedResult = captures.first { $0.filename == "Frame_20.JPG" }
            let unrelated = try #require(unrelatedResult)
            workspace.select(unrelated.id)

            workspace.setFilenameQuery("We’d like 002, 007, 056 and 074.", in: tab)
            let matches: Set<String> = ["Café Waterfront 0056.ARW", "DSC_0007.JPG", "Frame_2.JPG", "Z8_0056.NEF"]
            let expected = captures.filter { matches.contains($0.filename) }
            try #require(expected.count == 4)
            expectVisible(tab, expected)
            #expect(tab.selection == Set(expected.map(\.id)))
            #expect(workspace.currentSelection == expected)
            #expect(tab.focused == expected.first)
            #expect(tab.filenameFindStatus == "4 photos · 1 not found · 1 ambiguous")

            workspace.setFilenameQuery("074", in: tab)
            expectVisible(tab, [])
            #expect(tab.selection.isEmpty)
            #expect(workspace.currentSelection.isEmpty)
            #expect(tab.filenameFindStatus == "0 photos · 1 not found")

            workspace.setFilenameQuery("Café Waterfront 0056.JPG\nDSC_0007.JPG, Frame_2.JPG", in: tab)
            let named = expected.filter { $0.filename != "Z8_0056.NEF" }
            expectVisible(tab, named)
            #expect(workspace.currentSelection == named)

            tab.showsFilenameFind = false
            workspace.setFilenameQuery("", in: tab)
            expectVisible(tab, captures)
            #expect(workspace.currentSelection == named)

            workspace.setPickedForSelection(true)
            await workspace.writeTask?.value
            await workspace.focusedMetadataTask?.value
            #expect(Set(workspace.saved.marks.filter { $0.value.picked }.keys) == Set(named.map(\.id)))
        }
    }

    @Test func liveFindCanBroadenWithinTheStartingSelectedScope() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let firstResult = captures.first { $0.filename == "Frame_2.JPG" }
            let secondResult = captures.first { $0.filename == "Frame_10.ARW" }
            let first = try #require(firstResult)
            let second = try #require(secondResult)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            workspace.select(first.id)
            workspace.select(second.id, modifiers: .command)
            workspace.applyReviewFilter(.scope(.selected))
            expectVisible(tab, [first, second])

            workspace.setFilenameQuery("002", in: tab)
            expectVisible(tab, [first])
            #expect(tab.selection == [first.id])

            workspace.setFilenameQuery("074", in: tab)
            expectVisible(tab, [])
            #expect(tab.selection.isEmpty)
            workspace.closeFilenameFind(in: tab)
            expectVisible(tab, [first, second])
            #expect(tab.selection == [first.id, second.id])
            #expect(tab.contactSheetReveal?.captureID == tab.focused?.id)

            tab.showsFilenameFind = true
            workspace.setFilenameQuery("010, 020", in: tab)
            expectVisible(tab, [second])
            #expect(workspace.currentSelection == [second])
            #expect(tab.filenameFindStatus == "1 photo · 1 filtered out")

            workspace.setFilenameQuery("", in: tab)
            expectVisible(tab, [second])
            #expect(tab.scope == .selected)
            #expect(tab.selection == [second.id])
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindSelectsArrivalsUntilThePhotographerChangesTheSelection() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            workspace.setFilenameQuery("002, 020", in: tab)
            #expect(workspace.currentSelection.map(\.filename) == ["Frame_2.JPG", "Frame_20.JPG"])

            try Data([0]).write(to: root.appendingPathComponent("Second_0002.JPG"))
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(workspace.currentSelection == tab.visible)
            #expect(workspace.currentSelection.map(\.filename) == ["Frame_2.JPG", "Frame_20.JPG", "Second_0002.JPG"])

            let manuallyChosen = try #require(tab.visible.first)
            let excluded = try #require(tab.visible.last)
            workspace.select(excluded.id, modifiers: .command)
            #expect(tab.filenameFindStatus == "3 photos · 1 ambiguous · 2 selected")
            workspace.setFilenameQuery("002, 020, 010", in: tab)
            #expect(!tab.selection.contains(excluded.id))
            #expect(tab.selection.count == 3)
            workspace.select(manuallyChosen.id)
            try Data([0]).write(to: root.appendingPathComponent("Third_0002.JPG"))
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(tab.visible.count == 5)
            #expect(workspace.currentSelection == [manuallyChosen])
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindSelectsMatchesAfterClickingNavigatingOrClearing() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let first = try #require(captures.first)
            let last = try #require(captures.last)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])

            workspace.setFilenameQuery("002, 020", in: tab)
            workspace.select(first.id)
            #expect(workspace.currentSelection == [first])
            workspace.setFilenameQuery("020", in: tab)
            expectVisible(tab, [last])
            #expect(workspace.currentSelection == [last])

            workspace.setFilenameQuery("", in: tab)
            workspace.setFilenameQuery("002, 020", in: tab)
            workspace.moveFocus(by: -1)
            #expect(workspace.currentSelection == [first])
            workspace.setFilenameQuery("020", in: tab)
            #expect(workspace.currentSelection == [last])

            workspace.setFilenameQuery("", in: tab)
            workspace.setFilenameQuery("002, 020", in: tab)
            workspace.clearSelection()
            #expect(workspace.currentSelection.isEmpty)
            workspace.setFilenameQuery("020", in: tab)
            #expect(workspace.currentSelection == [last])
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindResetsExplicitExclusionsForReplacementQueries() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let last = try #require(captures.last)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])

            workspace.setFilenameQuery("002, 020.", in: tab)
            workspace.select(last.id, modifiers: .command)
            workspace.setFilenameQuery("002, 020", in: tab)
            #expect(!tab.selection.contains(last.id))
            workspace.setFilenameQuery("020", in: tab)
            #expect(workspace.currentSelection == [last])

            workspace.setFilenameQuery("002, 020", in: tab)
            workspace.select(last.id, modifiers: .command)
            tab.beginFilenameFindReplacement()
            #expect(!tab.selection.contains(last.id))
            workspace.setFilenameQuery("002, 020, 010", in: tab)
            #expect(workspace.currentSelection == captures)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func closingFindKeepsThePinnedMatchWithoutFocusingItInCompare() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let pinned = try #require(captures.first)
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.mode = .compare
            tab.reference = pinned.id
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])

            workspace.setFilenameQuery(pinned.filename, in: tab)
            #expect(workspace.currentSelection == [pinned])
            workspace.closeFilenameFind(in: tab)
            #expect(workspace.currentSelection == [pinned])
            #expect(tab.focus != pinned.id)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindUpdatesSuffixMatchesWhenAnExactFilenameArrives() async throws {
        try await withFolder { root in
            try Data([0]).write(to: root.appendingPathComponent("Beach Sunset.JPG"))
            let workspace = Workspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])

            workspace.setFilenameQuery("Sunset.JPG", in: tab)
            #expect(workspace.currentSelection.map(\.filename) == ["Beach Sunset.JPG"])

            try Data([0]).write(to: root.appendingPathComponent("Sunset.JPG"))
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(workspace.currentSelection.map(\.filename) == ["Sunset.JPG"])
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func findsImageFilenamesAndPreservesHiddenSelection() async throws {
        try await withFolder { root in
            for name in ["Café Take.ARW", "Café Take.JpG", "Café Take.xmp"] {
                try Data([0]).write(to: root.appendingPathComponent(name))
            }
            let captures = try await scan(root)
            let pair = try #require(captures.first { $0.filename == "Café Take.ARW" })
            let selected = try #require(captures.first { $0.filename == "Frame_20.JPG" })
            let tab = ReviewTab(lease: FolderLease(root))
            let marks = [selected.id: LocalMark(picked: true), pair.id: LocalMark(picked: true, label: .red)]
            let ratings = [pair.id: 4, selected.id: 2]
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: marks, ratings: ratings)
            tab.choose(selected.id, extending: false, toggling: false)
            tab.reference = selected.id
            tab.mode = .compare

            tab.filenameQuery = "  CAFE\u{301} TAKE.JPG  "
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [pair])
            #expect(tab.selection == [selected.id])
            #expect(tab.focus == pair.id)
            #expect(tab.pinned == selected)

            tab.mode = .grid
            tab.filenameQuery = ".XMP"
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, [])
            #expect(tab.focus == nil)

            tab.filenameQuery = "  "
            tab.updateVisible(marks: marks, ratings: ratings)
            expectVisible(tab, captures)
            #expect(tab.focus == selected.id)
            #expect(tab.selection == [selected.id])

            tab.scope = .picks
            tab.enabledColors = [.red]
            tab.enabledRatings = Set(4...5)
            tab.filenameQuery = "jpg"
            tab.updateVisible(marks: marks, ratings: ratings, knownLabelIDs: [pair.id, selected.id])
            expectVisible(tab, [pair])
            #expect(tab.selection == [selected.id])
        }
    }

    @Test func refreshesTheFilenameFilterWhenACompanionIsRenamed() async throws {
        try await withFolder { root in
            let initial = try await scan(root)
            let pair = try #require(initial.first { $0.isPair })
            let jpeg = try #require(pair.raster)
            let tab = ReviewTab(lease: FolderLease(root))
            tab.isLoading = false
            tab.replaceCaptures(initial, complete: true, marks: [:], ratings: [:])
            tab.choose(pair.id, extending: false, toggling: false)
            tab.filenameQuery = "FRAME_10.JPEG"
            tab.updateVisible(marks: [:], ratings: [:])
            expectVisible(tab, [])

            let renamed = root.appendingPathComponent("Frame_10.JPEG")
            try FileManager.default.moveItem(at: jpeg.url, to: renamed)
            let refreshed = try await scan(root)
            tab.replaceCaptures(refreshed, complete: true, marks: [:], ratings: [:])
            let match = try #require(refreshed.first { $0.id == pair.id })
            expectVisible(tab, [match])
            #expect(match.raster?.url == renamed)
            #expect(tab.selection == [pair.id])
            #expect(tab.focused == match)

            let otherTab = ReviewTab(lease: FolderLease(root))
            otherTab.replaceCaptures(refreshed, complete: true, marks: [:], ratings: [:])
            expectVisible(otherTab, refreshed)
            #expect(otherTab.filenameQuery.isEmpty)
        }
    }

    @Test func keepsActiveFindAlignedWithArrivalsRemovalsAndSidecarEdits() async throws {
        try await withFolder { root in
            let initial = try await scan(root)
            let firstPair = initial.first { $0.isPair }
            let pair = try #require(firstPair)
            let jpeg = try #require(pair.raster)
            let stableFrame = initial.first { $0.filename == "Frame_20.JPG" }
            let stable = try #require(stableFrame)
            let tab = ReviewTab(lease: FolderLease(root))
            tab.isLoading = false
            tab.filenameQuery = ".jpg"
            tab.replaceCaptures(initial, complete: true, marks: [:], ratings: [:])
            tab.choose(stable.id, extending: false, toggling: false)
            tab.reference = pair.id

            try Data([1]).write(to: root.appendingPathComponent("Frame_1.JPG"))
            try FileManager.default.moveItem(at: jpeg.url, to: root.appendingPathComponent("Frame_10.JPEG"))
            try Data([2, 3]).write(to: stable.sidecar, options: .atomic)
            let changed = try await scan(root)
            tab.replaceCaptures(changed, complete: true, marks: [:], ratings: [:])
            try #require(changed.map(\.filename) == ["Frame_1.JPG", "Frame_2.JPG", "Frame_10.ARW", "Frame_20.JPG"])
            expectVisible(tab, [changed[0], changed[1], changed[3]])
            #expect(tab.focused?.id == stable.id)
            #expect(tab.selection == [stable.id])
            #expect(tab.pinned?.id == pair.id)

            try FileManager.default.removeItem(at: root.appendingPathComponent("Frame_2.JPG"))
            try Data([4]).write(to: root.appendingPathComponent("Frame_30.JPG"))
            let appended = try await scan(root)
            tab.replaceCaptures(appended, complete: true, marks: [:], ratings: [:])
            try #require(appended.map(\.filename) == ["Frame_1.JPG", "Frame_10.ARW", "Frame_20.JPG", "Frame_30.JPG"])
            expectVisible(tab, [appended[0], appended[2], appended[3]])
            tab.filenameQuery = ".jpeg"
            tab.updateVisible(marks: [:], ratings: [:])
            expectVisible(tab, [appended[1]])
            tab.filenameQuery = ".xmp"
            tab.updateVisible(marks: [:], ratings: [:])
            expectVisible(tab, [])

            tab.filenameQuery = ".arw"
            tab.updateVisible(marks: [:], ratings: [:])
            expectVisible(tab, [appended[1]])
            try FileManager.default.removeItem(at: pair.primary.url)
            let removedRaw = try await scan(root)
            tab.replaceCaptures(removedRaw, complete: true, marks: [:], ratings: [:])
            expectVisible(tab, [])
            tab.filenameQuery = ".jpeg"
            tab.updateVisible(marks: [:], ratings: [:])
            let remainingRaster = removedRaw.first { $0.id == pair.id }
            let rasterOnly = try #require(remainingRaster)
            #expect(rasterOnly.filename == "Frame_10.JPEG")
            expectVisible(tab, [rasterOnly])
        }
    }

    @Test func picksOnlyVisibleSelectedFramesWithoutAdvancing() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let middle = captures[1]
            let hidden = captures[2]
            let support = root.appendingPathComponent("Support", isDirectory: true)
            let workspace = Workspace(supportDirectory: support)
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            workspace.preferences.autoAdvance = true
            workspace.saved.marks[first.id] = LocalMark(label: .red)
            let hiddenMark = LocalMark(picked: true, label: .blue, usesStemID: true)
            workspace.saved.marks[hidden.id] = hiddenMark
            workspace.ratings = [first.id: 3, middle.id: 4]
            tab.mode = .preview
            tab.enabledRatings = Set(2...5)
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: workspace.saved.marks, ratings: workspace.ratings)
            tab.selection = Set(captures.map(\.id))
            tab.focus = first.id

            #expect(workspace.canSetPickedForSelection(true))
            #expect(!workspace.canSetPickedForSelection(false))
            workspace.setPickedForSelection(true)
            #expect(workspace.saved.marks[first.id] == LocalMark(picked: true, label: .red, usesStemID: true))
            #expect(workspace.saved.marks[middle.id]?.picked == true)
            #expect(workspace.saved.marks[hidden.id] == hiddenMark)
            #expect(tab.focus == first.id)
            #expect(!workspace.canSetPickedForSelection(true))
            #expect(workspace.canSetPickedForSelection(false))

            await workspace.writeTask?.value
            #expect(Workspace(supportDirectory: support).saved.marks == workspace.saved.marks)

            workspace.setPickedForSelection(false)
            await workspace.writeTask?.value
            #expect(workspace.saved.marks[first.id] == LocalMark(label: .red, usesStemID: true))
            #expect(workspace.saved.marks[middle.id]?.picked == false)
            #expect(workspace.saved.marks[hidden.id] == hiddenMark)
            #expect(tab.selection == Set(captures.map(\.id)))
            #expect(tab.focus == first.id)
            #expect(captures.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        }
    }

    @Test func unpickingSelectedFramesRefreshesPicksAndFocus() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let second = captures[1]
            let remaining = captures[2]
            let workspace = Workspace(supportDirectory: root.appendingPathComponent("Support", isDirectory: true))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            workspace.saved.marks = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) })
            tab.scope = .picks
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: workspace.saved.marks, ratings: [:])
            tab.selection = [first.id, second.id]
            tab.focus = second.id
            let generation = tab.layoutGeneration

            workspace.setPickedForSelection(false)
            await workspace.writeTask?.value
            await workspace.focusedMetadataTask?.value

            expectVisible(tab, [remaining])
            #expect(tab.layoutGeneration == generation + 1)
            #expect(tab.focused == remaining)
            #expect(tab.selection == [first.id, second.id])
            #expect(workspace.currentSelection.isEmpty)
            #expect(!workspace.canSetPickedForSelection(false))
        }
    }

    @Test func migratesLegacyAmbiguousMarksAfterIdentifyingOrdinaryCaptures() async throws {
        try await withFolder { root in
            let jpeg = root.appendingPathComponent("shot.jpg")
            let nestedStem = root.appendingPathComponent("shot.jpg.arw")
            for url in [jpeg, root.appendingPathComponent("shot.jpeg")] {
                try Data([0]).write(to: url)
            }
            let tab = ReviewTab(lease: FolderLease(root))
            tab.scope = .picks
            let legacyID = jpeg.path
            let legacy = [legacyID: try JSONDecoder().decode(
                LocalMark.self, from: Data(#"{"picked":true,"label":"Amber"}"#.utf8)
            )]
            let withoutNestedStem = try await scan(root)
            let ambiguous = try #require(withoutNestedStem.first { $0.primary.url == jpeg })
            #expect(tab.replaceCaptures(withoutNestedStem, complete: false, marks: legacy, ratings: [:]) == nil)

            let migrated = try #require(tab.replaceCaptures(
                withoutNestedStem, complete: true, marks: legacy, ratings: [:]
            ))
            #expect(migrated == [ambiguous.id: LocalMark(picked: true, label: .amber, usesStemID: false)])
            #expect(tab.visible == [ambiguous])

            let newer = LocalMark(label: .violet, usesStemID: false)
            let concurrentEdit = try #require(tab.replaceCaptures(
                withoutNestedStem, complete: true, marks: legacy.merging([ambiguous.id: newer]) { _, new in new },
                ratings: [:]
            ))
            #expect(concurrentEdit == [ambiguous.id: newer])

            try Data([0]).write(to: nestedStem)
            let withNestedStem = try await scan(root)
            let retained = try #require(tab.replaceCaptures(
                withNestedStem, complete: true, marks: legacy, ratings: [:]
            ))
            #expect(retained == [legacyID: LocalMark(picked: true, label: .amber, usesStemID: true)])
            #expect(tab.visible.map(\.primary.url) == [nestedStem])
            try FileManager.default.removeItem(at: nestedStem)
            #expect(tab.replaceCaptures(try await scan(root), complete: true, marks: retained, ratings: [:]) == nil)
            #expect(tab.visible.isEmpty)
        }
    }

    private func expectVisible(_ tab: ReviewTab, _ expected: [PhotoCapture]) {
        #expect(tab.visible == expected)
        #expect(tab.position.count == expected.count)
        for (index, capture) in expected.enumerated() {
            #expect(tab.position[capture.id] == index)
            #expect(tab.byID[capture.id] == capture)
        }
    }

    private func withFolder(_ run: (URL) async throws -> Void) async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("frame-review-tests-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Frame_20.JPG", "Frame_2.JPG", "Frame_10.ARW", "Frame_10.JPG"] {
            try Data([0]).write(to: root.appendingPathComponent(name))
        }
        try await run(root)
    }

    private func scan(_ root: URL) async throws -> [PhotoCapture] {
        for try await batch in PhotoLibrary.scan(root) where batch.isComplete {
            return batch.captures
        }
        throw CocoaError(.fileReadUnknown)
    }
}
