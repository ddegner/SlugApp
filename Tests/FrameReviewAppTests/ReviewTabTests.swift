import AppKit
import Foundation
import FrameReviewCore
import Observation
import Testing
import os
@testable import FrameReviewApp

@MainActor
struct ReviewTabTests {
    @Test func previewNavigationDoesNotBringBackFilteredPicks() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0], hidden = captures[1], last = captures[2]
            let marks = [first.id: LocalMark(picked: true), last.id: LocalMark(picked: true)]
            let tab = ReviewTab(lease: FolderLease(root))
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: marks, ratings: [:])
            tab.choose(first.id, extending: false, toggling: false)
            tab.choose(hidden.id, extending: false, toggling: true, focusTarget: false)
            tab.scope = .picks
            tab.updateVisible(marks: marks, ratings: [:])

            tab.advance(by: 1, surfaceMode: .preview)
            #expect(tab.focus == last.id)
            #expect(tab.visibleSelectionIDs == [first.id])
            #expect(tab.selection == [first.id])

            tab.scope = .all
            tab.updateVisible(marks: marks, ratings: [:])
            tab.advance(by: -2, surfaceMode: .preview)
            #expect(tab.focus == first.id)
            #expect(tab.selection == [first.id])
        }
    }

    @Test(arguments: FilmstripPosition.allCases)
    func filmstripFollowsNavigationBeforeLayoutWithoutReplayingClicks(_ position: FilmstripPosition) async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            defer { workspace.close(tab) }
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            let session = PreviewSession()
            workspace.previewSession = session
            workspace.previewPresentation.isActive = true
            let strip = session.filmstrip
            let size = position == .bottom ? CGSize(width: 919, height: 112) : CGSize(width: 112, height: 612)
            let geometry = OriginalAspectGeometry(itemCount: captures.count, viewportExtent: 112, preferredWidth: 106,
                                                  filmstrip: true, filmstripPosition: position) { [1.5, 0.75, 2][$0] }
            let padding = PreviewFilmstrip.endPadding(geometry: geometry, count: captures.count, viewport: size, position: position)
            let layout = FilmstripViewport.Layout(frames: FilmstripFrames(tab), size: size, position: position,
                                                  revision: 0, leading: padding.leading, geometry: geometry)
            let first = tab.visible[0], second = tab.visible[1], last = tab.visible[2]
            tab.choose(first.id, extending: false, toggling: false)
            strip.update(layout, in: tab)
            let start = strip.origin
            strip.clickedID = second.id
            tab.choose(second.id, extending: false, toggling: false)
            workspace.publishPreviewTargets()
            #expect(strip.origin == start)
            workspace.moveFocus(by: 1, surfaceMode: .preview)
            #expect(tab.previewFocus == last.id)
            #expect(strip.clickedID == nil)
            let finalRect = layout.contentRect(at: strip.origin)
            let finalTile = try #require(geometry.frame(at: 2))
            #expect(abs(finalTile.midX - finalRect.midX) < 0.001)
            #expect(abs(finalTile.midY - finalRect.midY) < 0.001)
            strip.finishClick(second.id, in: tab)
            #expect(layout.contentRect(at: strip.origin) == finalRect)

            // Neither a repeated publication nor a layout pass undoes a manual scroll.
            let manual = position == .bottom ? CGPoint(x: 40, y: 0) : CGPoint(x: 0, y: 40)
            strip.userScrolled(to: manual, in: tab)
            workspace.publishPreviewTargets()
            strip.update(layout, in: tab)
            #expect(strip.origin == manual)
            workspace.moveFocus(by: -1, surfaceMode: .preview)
            #expect(tab.previewFocus == second.id)
            #expect(strip.origin != manual)
            strip.update(nil, in: tab)
            let hidden = strip.origin
            workspace.moveFocus(by: -1, surfaceMode: .preview)
            #expect(strip.origin == hidden)
            strip.update(layout, in: tab)
            #expect(strip.origin == start)
        }
    }

    @Test func filmstripDiscardsFolderGeometryWhenSurveyUsesTheSameNumberOfFrames() async throws {
        try await withFolder { root in
            let photos = try await scan(root)
            let tab = ReviewTab(lease: FolderLease(root))
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let cache = FilmstripGeometryCache()
            let folder = FilmstripFrames(tab)
            let original = cache.geometry(frames: folder, cross: 112, position: .bottom, revision: 0) { _ in 2 }
            tab.survey.replace(Array(photos.reversed()), marks: Dictionary(
                uniqueKeysWithValues: photos.map { ($0.id, LocalMark(picked: true)) }))
            tab.mode = .survey
            let survey = FilmstripFrames(tab)
            #expect(folder.count == survey.count)
            #expect(folder.generation == survey.generation)
            #expect(folder != survey)
            let updated = cache.geometry(frames: survey, cross: 112, position: .bottom, revision: 0) { _ in 0.75 }
            #expect(original.frame(at: 0)?.width == 164)
            #expect(updated.frame(at: 0)?.width == 61.5)
        }
    }

    @Test func previewArrowsOnlyInvalidateCommandsThatFollowTheCurrentPhoto() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[0].id, extending: false, toggling: false)

            let modeChanged = OSAllocatedUnfairLock(initialState: false)
            let commandChanged = OSAllocatedUnfairLock(initialState: false)
            let focusChanged = OSAllocatedUnfairLock(initialState: false)
            let clipboardChanged = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = workspace.selectionMetadataScope(in: .grid) } onChange: {
                modeChanged.withLock { $0 = true }
            }
            withObservationTracking {
                _ = workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid)
                _ = workspace.reviewCommandAction(.findByFilename, surfaceMode: .grid)
            } onChange: {
                commandChanged.withLock { $0 = true }
            }
            withObservationTracking { _ = workspace.reviewCommandAction(.revealInFinder, surfaceMode: .preview) } onChange: {
                focusChanged.withLock { $0 = true }
            }
            withObservationTracking { _ = workspace.canCopyEditorialMetadata } onChange: {
                clipboardChanged.withLock { $0 = true }
            }

            tab.advance(by: 1, surfaceMode: .preview)
            #expect(tab.selection == [captures[0].id])
            #expect(focusChanged.withLock { $0 })
            #expect(clipboardChanged.withLock { $0 })
            #expect(!modeChanged.withLock { $0 })
            #expect(!commandChanged.withLock { $0 })
            #expect(workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid).isEnabled)

            tab.selection.insert(captures[2].id)
            #expect(modeChanged.withLock { $0 })
            #expect(workspace.selectionMetadataScope(in: .grid)?.captureIDs == tab.selection)
            #expect(workspace.selectionMetadataScope(in: .preview) == nil)
            #expect(!workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .preview).isEnabled)
            workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid).perform()
            #expect(tab.selection.isEmpty && tab.anchor == nil)
            #expect(tab.focus == captures[1].id)
            #expect(commandChanged.withLock { $0 })
            #expect(!workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func selectionInspectorFollowsRestoredIDsReplacementsAndFilterChanges() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
            let previous = ReviewTab(lease: FolderLease(root))
            previous.scope = .selected
            previous.selection = [captures[0].id, captures[1].id]
            let tab = ReviewTab(lease: previous.lease, session: previous.reviewSession)
            #expect(tab.selectionSize == .multiple)
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.scope = .all
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            #expect(workspace.selectionMetadataScope?.captureIDs == previous.selection)

            let changes = OSAllocatedUnfairLock(initialState: 0)
            @MainActor func observeScope() {
                withObservationTracking { _ = workspace.selectionMetadataScope } onChange: {
                    changes.withLock { $0 += 1 }
                }
            }
            observeScope()
            tab.selection = [captures[1].id, captures[2].id]
            #expect(changes.withLock { $0 } == 1)
            #expect(workspace.selectionMetadataScope?.captureIDs == tab.selection)

            observeScope()
            tab.scope = .picks
            tab.updateVisible(marks: [captures[1].id: LocalMark(picked: true)], ratings: [:])
            #expect(changes.withLock { $0 } == 2)
            #expect(workspace.selectionMetadataScope == nil)
            #expect(tab.selection == [captures[1].id])

            observeScope()
            tab.scope = .all
            tab.updateVisible(marks: [:], ratings: [:])
            #expect(changes.withLock { $0 } == 2)
            #expect(workspace.selectionMetadataScope == nil)
            #expect(tab.selection == [captures[1].id])
        }
    }

    @Test func backgroundInspectorCoalescesChangesAndResumesWithTheActualFocus() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let second = captures[1]
            let third = captures[2]
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(first.id, extending: false, toggling: false)

            let clock = InspectorPresentationTestClock()
            let presentation = ContactSheetInspectorPresentation { try await clock.wait() }
            defer { presentation.resumeLiveUpdates(); clock.cancelAll() }
            var authoritativeOverride: InspectorPresentationSnapshot?
            presentation.deferUpdates(for: tab.id) {
                authoritativeOverride ?? InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            }
            #expect(presentation.snapshot?.capture == first)
            #expect(presentation.snapshot(for: tab.id)?.capture == first)
            #expect(presentation.snapshot(for: UUID()) == nil)

            tab.choose(second.id, extending: false, toggling: false)
            let releaseSecond = try await clock.next()
            let pendingSecond = try #require(presentation.pending)
            #expect(workspace.focusedCapture == second)
            #expect(presentation.snapshot?.capture == first)
            #expect(!presentation.permitsEditing(first, current: workspace.focusedCapture, in: tab.id))
            #expect(!presentation.permitsEditing(second, current: workspace.focusedCapture, in: tab.id))

            tab.choose(third.id, extending: false, toggling: false)
            let releaseThird = try await clock.next()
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
            let releaseDiscarded = try await clock.next()
            let discarded = try #require(presentation.pending)
            // Force the timer's authority check to see the newer capture before the observer rearms.
            authoritativeOverride = thirdSnapshot
            releaseDiscarded.resume()
            await discarded.value
            #expect(presentation.snapshot == thirdSnapshot)
            authoritativeOverride = nil
            // The active capture owns this observation; unrelated photos must not notify it.
            workspace.marksStore.setRating(4, for: second.id)
            let releaseRescheduled = try await clock.next()
            let rescheduled = try #require(presentation.pending)
            releaseRescheduled.resume()
            await rescheduled.value
            #expect(presentation.snapshot?.capture == second)

            tab.choose(third.id, extending: false, toggling: false)
            let releaseSuperseded = try await clock.next()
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

    @Test func restartingInspectorDeferralOnTheSameTabRetiresThePreviousReader() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
            let tab = ReviewTab(lease: FolderLease(root))
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(captures[0].id, extending: false, toggling: false)
            let clock = InspectorPresentationTestClock()
            let presentation = ContactSheetInspectorPresentation { try await clock.wait() }
            defer { presentation.resumeLiveUpdates(); clock.cancelAll() }

            var oldReads = 0
            presentation.deferUpdates(for: tab.id) {
                oldReads += 1
                return InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            }
            #expect(oldReads == 1)
            tab.choose(captures[1].id, extending: false, toggling: false)
            let oldTick = try await clock.next()
            let oldTimer = try #require(presentation.pending)

            // Leave a change queued as the preview loses and regains focus in one turn.
            tab.choose(captures[2].id, extending: false, toggling: false)
            presentation.resumeLiveUpdates()
            let finalOldReads = oldReads
            presentation.deferUpdates(for: tab.id) {
                InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            }
            #expect(presentation.snapshot?.capture == captures[2])
            oldTick.resume()
            await oldTimer.value
            #expect(oldTimer.isCancelled)

            tab.choose(captures[0].id, extending: false, toggling: false)
            let newTick = try await clock.next()
            let newTimer = try #require(presentation.pending)
            #expect(presentation.snapshot?.capture == captures[2])
            newTick.resume()
            await newTimer.value
            #expect(presentation.snapshot?.capture == captures[0])
            #expect(oldReads == finalOldReads)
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
            let labels = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, KnownLabel(portable: nil)) })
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
            tab.updateVisible(marks: marks, ratings: ratings, labels: labels)
            expectVisible(tab, [last])

            tab.enabledRatings = ReviewTab.allRatings
            tab.enabledColors = [.none]
            tab.updateVisible(marks: marks, ratings: ratings, labels: labels)
            expectVisible(tab, [first, middle])
            #expect(tab.focus == first.id)
            #expect(tab.selection.isEmpty)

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
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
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
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            workspace.setFilenameQuery("Frame_10", in: tab)
            let visible = try #require(tab.visible.first)
            let controller = GridController(workspace: workspace, tab: tab)
            let grid = try #require((controller.view as? NSScrollView)?.documentView as? GridSurface)

            grid.selectAll(nil)

            #expect(workspace.currentSelection == [visible])
        }
    }

    @Test func liveFindDropsHiddenSelectionsEvenAfterClearing() async throws {
        try await withFolder { root in
            for name in [
                "Café Waterfront 0056.ARW", "Café Waterfront 0056.JPG", "DSC_0007.JPG",
                "Z8_0056.NEF", "DSC_1002.JPG", "DSC_1056.JPG",
            ] {
                try Data([0]).write(to: root.appendingPathComponent(name))
            }
            let captures = try await scan(root)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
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
            #expect(tab.selection.isEmpty)
            #expect(workspace.currentSelection.isEmpty)
            #expect(tab.focused == expected.first)
            #expect(tab.filenameFindStatus == "4 photos · 1 not found · 1 ambiguous")

            workspace.setFilenameQuery("074", in: tab)
            expectVisible(tab, [])
            #expect(tab.selection.isEmpty)
            #expect(workspace.currentSelection.isEmpty)
            #expect(tab.filenameFindStatus == "0 photos found")

            workspace.setFilenameQuery("Café Waterfront 0056.JPG\nDSC_0007.JPG, Frame_2.JPG", in: tab)
            let named = expected.filter { $0.filename != "Z8_0056.NEF" }
            expectVisible(tab, named)
            #expect(workspace.currentSelection.isEmpty)

            tab.showsFilenameFind = false
            workspace.setFilenameQuery("", in: tab)
            expectVisible(tab, captures)
            #expect(workspace.currentSelection.isEmpty)

            workspace.setPickedForSelection(true)
            await workspace.writeTask?.value
            await workspace.focusedMetadataTask?.value
            #expect(!workspace.marksStore.localSnapshot.values.contains { $0.picked })
        }
    }

    @Test func selectedScopeShrinksWithLiveFindAndCanBeCleared() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let firstResult = captures.first { $0.filename == "Frame_2.JPG" }
            let secondResult = captures.first { $0.filename == "Frame_10.ARW" }
            let first = try #require(firstResult)
            let second = try #require(secondResult)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            workspace.select(first.id)
            workspace.select(second.id, modifiers: .command)
            workspace.applyReviewFilter(.scope(.selected))
            expectVisible(tab, [first, second])

            workspace.setFilenameQuery("002,", in: tab)
            expectVisible(tab, [first])
            #expect(tab.selection == [first.id])
            workspace.setFilenameQuery("", in: tab)
            expectVisible(tab, [first])
            #expect(tab.selection == [first.id])

            workspace.setFilenameQuery("074", in: tab)
            expectVisible(tab, [])
            #expect(tab.selection.isEmpty)
            workspace.closeFilenameFind(in: tab)
            expectVisible(tab, [])
            #expect(tab.scope == .selected)
            #expect(tab.selection.isEmpty)

            workspace.clearReviewFilters(in: tab)
            expectVisible(tab, captures)
            #expect(tab.selection.isEmpty)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindIncludesNewMatchesWithoutSelectingThem() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let first = try #require(captures.first)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            workspace.select(first.id)
            workspace.setFilenameQuery("002, 020", in: tab)
            #expect(tab.visible.map(\.filename) == ["Frame_2.JPG", "Frame_20.JPG"])

            try Data([0]).write(to: root.appendingPathComponent("Second_0002.JPG"))
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(tab.visible.map(\.filename) == ["Frame_2.JPG", "Frame_20.JPG", "Second_0002.JPG"])
            #expect(workspace.currentSelection == [first])
            let additions = tab.visibleArrivals
            try #require(additions == [tab.visible.last?.id].compactMap { $0 })
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(tab.visibleArrivals == additions)
            let newest = try #require(additions.last)
            let jump = workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid)
            #expect(jump.isEnabled)
            jump.perform()
            #expect(!workspace.reviewCommandAction(.jumpToNewest, surfaceMode: .grid).isEnabled)
            #expect(tab.focus == newest)
            #expect(tab.visibleArrivals.isEmpty)
            #expect(tab.contactSheetReveal?.captureID == newest)

            workspace.clearSelection()
            workspace.setFilenameQuery("002, 020, 010", in: tab)
            #expect(workspace.currentSelection.isEmpty)
            #expect(tab.visible.count == 4)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func closingFindKeepsThePinnedMatchWithoutFocusingItInCompare() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            let pinned = try #require(captures.first)
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            tab.mode = .compare
            tab.reference = pinned.id
            tab.showsFilenameFind = true
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])

            workspace.select(pinned.id, surfaceMode: .grid)
            workspace.setFilenameQuery(pinned.filename, in: tab)
            #expect(workspace.currentSelection == [pinned])
            workspace.closeFilenameFind(in: tab)
            #expect(workspace.currentSelection == [pinned])
            #expect(tab.focus != pinned.id)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func liveFindKeepsSubstringMatchesWhenAnExactFilenameArrives() async throws {
        try await withFolder { root in
            try Data([0]).write(to: root.appendingPathComponent("Beach Sunset.JPG"))
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent(".support"))
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            tab.isLoading = false
            tab.showsFilenameFind = true
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])

            workspace.setFilenameQuery("Sunset.JPG", in: tab)
            #expect(tab.visible.map(\.filename) == ["Beach Sunset.JPG"])

            try Data([0]).write(to: root.appendingPathComponent("Sunset.JPG"))
            tab.replaceCaptures(try await scan(root), complete: true, marks: [:], ratings: [:])
            #expect(tab.visible.map(\.filename) == ["Beach Sunset.JPG", "Sunset.JPG"])
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func filenameFilterDropsHiddenSelectionAndRetainsThePinnedPhoto() async throws {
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
            #expect(tab.selection.isEmpty)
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
            #expect(tab.focus == captures.first?.id)
            #expect(tab.selection.isEmpty)

            tab.scope = .picks
            tab.enabledColors = [.red]
            tab.enabledRatings = Set(4...5)
            tab.filenameQuery = "jpg"
            tab.updateVisible(marks: marks, ratings: ratings,
                              labels: [pair.id: KnownLabel(portable: nil), selected.id: KnownLabel(portable: nil)])
            expectVisible(tab, [pair])
            #expect(tab.selection.isEmpty)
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
            #expect(tab.selection.isEmpty)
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
            let originals = try await scan(root)
            try #require(originals.count == 3)
            let store = XMPStore()
            for (index, original) in originals.prefix(2).enumerated() {
                _ = try await store.apply(XMPPatch(rating: .set(index + 3)), to: original.sidecar, expected: .missing)
            }
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let middle = captures[1]
            let hidden = captures[2]
            let support = root.appendingPathComponent("Support", isDirectory: true)
            let workspace = testWorkspace(supportDirectory: support)
            workspace.transferWorkflow.reservations = [:]
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.preferences.autoAdvance = true
            workspace.marksStore.setLocalMark(LocalMark(label: .red), for: first.id)
            let hiddenMark = LocalMark(picked: true, label: .blue, usesStemID: true)
            workspace.marksStore.setLocalMark(hiddenMark, for: hidden.id)
            workspace.marksStore.mergeRatings([first.id: 3, middle.id: 4])
            tab.mode = .preview
            tab.enabledRatings = Set(2...5)
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            tab.selection = Set(captures.map(\.id))
            tab.focus = first.id

            #expect(workspace.reviewCommandAction(.tag, surfaceMode: .grid).isEnabled)
            #expect(workspace.reviewCommandAction(.untag, surfaceMode: .grid).isEnabled)
            workspace.setPickedForSelection(true)
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.marksStore.entry(for: first.id).isTagged)
            #expect(workspace.marksStore.entry(for: first.id).localMark?.label == .red)
            #expect(workspace.marksStore.entry(for: middle.id).isTagged)
            #expect(workspace.marksStore.localSnapshot[hidden.id] == hiddenMark)
            #expect(tab.focus == first.id)
            #expect(workspace.reviewCommandAction(.tag, surfaceMode: .grid).isChecked)
            #expect(workspace.reviewCommandAction(.untag, surfaceMode: .grid).isEnabled)

            await workspace.metadataSaves.drainWrites()
            for capture in [first, middle] {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
            }

            workspace.setPickedForSelection(false)
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.marksStore.entry(for: first.id).isTagged)
            #expect(workspace.marksStore.entry(for: first.id).localMark?.label == .red)
            #expect(!workspace.marksStore.entry(for: middle.id).isTagged)
            #expect(workspace.marksStore.localSnapshot[hidden.id] == hiddenMark)
            #expect(tab.selection == Set(captures.map(\.id)))
            #expect(tab.focus == first.id)
            for capture in [first, middle] {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.iptc[.photoMechanicTag] == .text("False"))
            }
            #expect(!FileManager.default.fileExists(atPath: hidden.sidecar.path))
        }
    }

    @Test(arguments: [ShortcutCommand.tag, .untag, .untagAll])
    func explicitTagCommandsUseSavedTagsWhenDisplayedTagsAreStale(_ command: ShortcutCommand) async throws {
        try await withFolder { root in
            let original = try #require(try await scan(root).first)
            let tag = command == .tag
            let outside = XMPStore()
            _ = try await outside.apply(
                XMPPatch(iptc: [.photoMechanicTag: .set(.text(tag ? "False" : "True"))]),
                to: original.sidecar, expected: .missing
            )

            let captures = try await scan(root)
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
            workspace.transferWorkflow.reservations = [:]
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
            workspace.preferences.autoAdvance = false
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            defer { workspace.close(tab) }
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: [:], ratings: [:])
            tab.choose(original.id, extending: false, toggling: false)
            workspace.marksStore.setPortableTag(tag, for: original.id)

            let action = workspace.reviewCommandAction(command, surfaceMode: .grid)
            #expect(action.isEnabled)
            action.perform()
            await workspace.metadataSaves.drainWrites()

            let saved = try await outside.read(original.sidecar)
            #expect(saved.metadata.iptc[.photoMechanicTag] == .text(tag ? "True" : "False"))
            #expect(tab.selection == [original.id])
            #expect(tab.focus == original.id)
            for other in captures where other.id != original.id {
                #expect(!FileManager.default.fileExists(atPath: other.sidecar.path))
            }
        }
    }

    @Test func unpickingSelectedFramesRefreshesPicksAndFocus() async throws {
        try await withFolder { root in
            let captures = try await scan(root)
            try #require(captures.count == 3)
            let first = captures[0]
            let second = captures[1]
            let remaining = captures[2]
            let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support", isDirectory: true))
            workspace.transferWorkflow.reservations = [:]
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
            let tab = ReviewTab(lease: FolderLease(root))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) }))
            tab.scope = .picks
            tab.mode = .preview
            tab.isLoading = false
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: [:])
            tab.selection = [first.id, second.id]
            tab.focus = second.id
            let generation = tab.layoutGeneration

            workspace.setPickedForSelection(false)
            await workspace.metadataSaves.drainWrites()
            await workspace.focusedMetadataTask?.value

            expectVisible(tab, [remaining])
            #expect(tab.layoutGeneration == generation + 1)
            #expect(tab.focused == remaining)
            #expect(tab.selection.isEmpty)
            #expect(workspace.currentSelection.isEmpty)
            let untag = workspace.reviewCommandAction(.untag, surfaceMode: .grid)
            try #require(untag.isEnabled)
            untag.perform()
            await workspace.metadataSaves.drainWrites()
            #expect(tab.visible.isEmpty && tab.focused == nil)
            #expect(!workspace.reviewCommandAction(.untag, surfaceMode: .grid).isEnabled)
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
            let owner = try #require(withNestedStem.first { $0.primary.url == nestedStem })
            #expect(retained == [owner.id: LocalMark(picked: true, label: .amber, usesStemID: true)])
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
        let root = testPrivateDirectory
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

@MainActor
private final class InspectorPresentationTestClock {
    struct Tick {
        let resume: @MainActor () -> Void
    }
    private var order: [UUID] = []
    private var continuations: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func wait() async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            continuations[id] = continuation
            order.append(id)
        }
    }

    func next() async throws -> Tick {
        let deadline = ContinuousClock.now + .seconds(2)
        while order.isEmpty {
            guard ContinuousClock.now < deadline else {
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        let id = order.removeFirst()
        return Tick { [weak self] in self?.continuations.removeValue(forKey: id)?.resume() }
    }

    func cancelAll() {
        let pending = continuations.values
        continuations.removeAll(); order.removeAll()
        for continuation in pending { continuation.resume(throwing: CancellationError()) }
    }
}
