import AppKit
import FrameReviewCore
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct ExportV2Tests {
    private struct Shoot {
        let root: URL
        let photos: URL
        let workspace: Workspace
        let tab: ReviewTab

        @MainActor init(parent: URL = FileManager.default.temporaryDirectory, uniqueName: Bool = false, jobs: [String?] = ["Alpha", "Beta"],
                        filePrefix: String = "Photo") async throws {
            root = parent.resolvingSymlinksInPath().appending(path: "FrameReview-QA-\(UUID().uuidString)", directoryHint: .isDirectory)
            let name = uniqueName ? "Shoot-" + root.lastPathComponent.suffix(6) : "Shoot"
            photos = root.appending(path: String(name), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            let writer = XMPStore()
            for (index, job) in jobs.enumerated() {
                let image = photos.appending(path: "\(filePrefix)\(index).jpg")
                let bitmap = try #require(CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                bitmap.setFillColor(red: 0.2, green: index == 0 ? 0.4 : 0.8, blue: 0.7, alpha: 1)
                bitmap.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
                let encoder = try #require(CGImageDestinationCreateWithURL(image as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(encoder, try #require(bitmap.makeImage()), nil)
                try #require(CGImageDestinationFinalize(encoder))
                if let job {
                    let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
                    let patch = XMPPatch(caption: .set("Caption \(index)"), creator: .set("Studio"),
                                         iptc: [.jobIdentifier: .set(.text(job)), .city: .set(.text("Boston"))])
                    let version = try await writer.read(sidecar).version
                    _ = try await writer.apply(patch, to: sidecar, expected: version)
                }
            }
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
            tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.captures.count == jobs.count)
            tab.selection = Set(tab.captures.map(\.id))
            tab.focus = tab.captures.first?.id
            try #require(workspace.canBeginExport, "Selection: \(workspace.currentSelection.count) transfer: \(workspace.transferBlock(for: tab.captures[0]) ?? "OK")")
            workspace.beginExport()
            workspace.exports.windowVisible = true
        }

        @MainActor func remove() {
            workspace.close(tab)
            try? FileManager.default.removeItem(at: root)
        }

        @MainActor func configure(_ pattern: String = "{client}/{jobid}", copyLink: Bool? = nil) throws -> ExportDraft {
            let draft = try #require(workspace.exports.draft)
            let plugins = root.appending(path: "Plugins")
            let package = plugins.appending(path: "JobTest")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            let info = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.job-test", displayName: "Job test",
                                              destinationLabel: "Folder", acceptedFileKinds: [.raster],
                                              options: [.init(key: "album", label: "Album", kind: .text, allowsVariables: true)],
                                              requestedFields: [.folder, .caption, .originalPaths, .gps, .jobid],
                                              providesShareURL: copyLink == nil ? nil : true)
            try JSONEncoder().encode(info).write(to: package.appending(path: "extension.json"))
            let script = package.appending(path: "export")
            try Data("#!/bin/sh\nexit 3\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            draft.plugins = try ExportPluginRunner.discover(in: plugins).plugins
            draft.select(info.identifier)
            draft.destinationText = pattern
            draft.options["album"] = .text("{folder} Album")
            draft.embedSavedXMP = false
            draft.filenamePattern = "{creator}_{original}_{sequence}"
            draft.enabledFields = [.folder, .caption]
            let preset = ExportDestination(name: "Studio", target: .plugin(try draft.pluginSettings()), client: "Editorial",
                                           copyLinkAutomatically: copyLink)
            try draft.destinations.put(preset)
            draft.chooseDestination(preset.id)
            return draft
        }
    }

    /// tools/qualification/test-application-export.sh builds the local receiver in a unique directory.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_QA_RECEIVER"] != nil))
    func localApplicationKeyHandoff() async throws {
        _ = NSApplication.shared
        let receiver = URL(filePath: try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_QA_RECEIVER"]))
        try #require(Bundle(url: receiver)?.bundleIdentifier == "org.framereview.qa.receiver")
        let marker = receiver.deletingLastPathComponent().appending(path: "received.json")
        try #require(!FileManager.default.fileExists(atPath: marker.path))
        let prefix = "FR-App-QA-\(UUID())-"
        let shoot = try await Shoot(jobs: ["Alpha","Beta","Alpha"], filePrefix: prefix)
        defer {
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: shoot.photos, create: false),
               let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(prefix) { try? FileManager.default.removeItem(at: file) }
            }
            shoot.remove()
        }
        let workspace = shoot.workspace
        // Shoot builds its tab directly. Install the same folder observer as
        // Workspace.open so late Launch Services attribute changes are visible.
        workspace.watchFolder(in: shoot.tab)
        let workflow = workspace.exports
        let draft = try #require(workflow.draft)
        let open = try ExportDestination.application(receiver)
        try draft.destinations.put(open)
        var move = draft.destinations.duplicate(open)
        move.applicationMove = .init()
        move.mixedValues = .separate
        move.files = .jpegOnly
        let target = shoot.root.appending(path: "Delivered")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try draft.setDestinationFolder(target)
        draft.subfolderPattern = "{jobid}"
        move.applicationMove = try draft.applicationMoveSettings(for: move)
        try draft.destinations.put(move)
        let inputs = draft.captures.map { $0.primary.url }
        let images = try inputs.map { try Data(contentsOf: $0) }
        let suffix = ["Alpha", "Beta", "Alpha"]
        let outputs = inputs.enumerated().map { target.appending(path: suffix[$0.offset] + "/" + $0.element.lastPathComponent) }
        for moving in [false, true] {
            let current = try #require(workflow.draft)
            current.chooseDestination(moving ? open.id : move.id)
            let host = NSHostingController(rootView: ExportWindowView(workspace: workspace))
            host.sceneBridgingOptions = .all
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            workflow.windowVisible = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            for _ in 0..<200 where !workflow.windowVisible || workflow.loadingPlugins {
                try await Task.sleep(for: .milliseconds(15))
            }
            try await Task.sleep(for: .milliseconds(140))
            try #require(workflow.pickerWindow === window && window.isVisible && !workflow.loadingPlugins)
            func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
            try key(moving ? "\u{F701}" : "\u{F700}", code: moving ? 125 : 126, flags: [.function, .numericPad])
            try await Task.sleep(for: .milliseconds(120))
            try #require(current.destinations.selection == (moving ? move.id : open.id), "Wrong keyboard selection")
            let start = ContinuousClock.now
            try key("\r", code: 36)
            for _ in 0..<350 where window.isVisible && current.error == nil { try await Task.sleep(for: .milliseconds(15)) }
            try #require(!window.isVisible && workflow.draft == nil, "Picker stayed open. \(current.error ?? "No error")")
            print("Picker closed after \(start.duration(to: .now)) moving=\(moving)")
            for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) && workspace.notice == nil {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(FileManager.default.fileExists(atPath: marker.path), "\(workspace.notice ?? "Receiver did not report")")
            let paths = try JSONDecoder().decode([String].self, from: Data(contentsOf: marker))
            let expected = moving ? outputs : inputs
            #expect(paths.map { PhotoLibrary.canonicalPath(for: URL(filePath: $0)) } == expected.map(PhotoLibrary.canonicalPath(for:)))
            #expect(try expected.map { try Data(contentsOf: $0) } == images)
            #expect(inputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) != moving })
            for image in expected {
                #expect(FileManager.default.fileExists(atPath: image.deletingPathExtension().appendingPathExtension("xmp").path))
            }
            print("Received and decoded all \(paths.count) JPEGs. Verified paths and XMP. moving=\(moving)")
            try FileManager.default.removeItem(at: marker)
            try await Task.sleep(for: .milliseconds(400))
            if !moving {
                // Wait for the actual change notification before taking another
                // snapshot. Never substitute a newer file into an accepted job.
                for _ in 0..<200 where shoot.tab.captures.contains(where: { !$0.primary.isCurrent() }) {
                    try await Task.sleep(for: .milliseconds(15))
                }
                await shoot.tab.scanTask?.value
                try #require(shoot.tab.captures.map { $0.primary.url } == inputs)
                try #require(shoot.tab.captures.allSatisfy { $0.primary.isCurrent() })
                workspace.beginExport()
            }
        }
        await shoot.tab.scanTask?.value
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        await shoot.tab.scanTask?.value
        #expect(inputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                "Undo failed. \(workspace.jobOutcomes.first?.message ?? "No error")")
        #expect(outputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await workspace.writeTask?.value
    }

    private func wait(_ workspace: Workspace) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while workspace.exports.isWorking && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!workspace.exports.isWorking)
    }

    /// Opt-in only. Keep the temporary catalog open until Capture One is done with its files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_LIVE_CAPTURE_ONE"] != nil))
    func liveCaptureOneAddsOnlyMissingOriginals() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_LIVE_CAPTURE_ONE"])
        let shoot = try await Shoot(parent: URL(filePath: path), uniqueName: true, jobs: [nil, nil])
        let workspace = shoot.workspace
        defer { workspace.close(shoot.tab) }
        let package = try ExportNativePackage.bundled("CaptureOne")
        let originals = try shoot.tab.captures.map { try Data(contentsOf: $0.primary.url) }
        print("Disposable Capture One test in \(shoot.photos.path)")
        let first = try #require(shoot.tab.captures.first)
        for (index, count) in [(0, 1), (0, 2), (0, 2), (1, 2)] {
            let item = try package.destination(package.presets[index])
            workspace.exports.draft = nil
            if count == 1 { workspace.select(first.id, surfaceMode: .grid) } else { workspace.selectAll() }
            workspace.beginExport()
            let draft = try #require(workspace.exports.draft)
            draft.nativePackages = [package]
            draft.destinations = .init(items: [item], selection: item.id)
            try #require(draft.captures.count == count)
            try await workspace.sendToApplication(draft)
            let task = try #require(workspace.captureOneCatalogTask)
            let id = try #require(workspace.captureOneCatalogStatus?.id)
            await task.value
            let receipt = try #require(workspace.captureOneCatalogReceipts[id],
                                       "Capture One stopped before submission. \(workspace.jobOutcomes.first?.message ?? workspace.notice ?? "")")
            try #require(receipt.phase == .verified, "Unverified. \(receipt.detail ?? "")")
            let suffix = index == 0 ? ".cocatalog" : " Selects.cocatalog"
            #expect(receipt.catalog.lastPathComponent == shoot.photos.lastPathComponent + suffix)
            #expect(receipt.originals.count == count)
            print("Verified \(count) referenced originals in \(receipt.catalog.path)")
        }
        // A same-named document in a different folder can be reported with the old ID.
        let duplicateName = shoot.photos.lastPathComponent + " Selects"
        await #expect(throws: CaptureOneHandoffNotStarted.self) {
            try await CaptureOneCatalog.create(name: duplicateName, in: shoot.root, originals: [first.primary.url])
        }
        #expect(!FileManager.default.fileExists(atPath: shoot.root.appending(path: duplicateName + ".cocatalog").path))
        #expect(try shoot.tab.captures.map { try Data(contentsOf: $0.primary.url) } == originals)
    }

    @Test func automationTimeoutDoesNotWaitForALateResponse() async {
        await #expect(throws: CaptureOneVerificationPending.self) {
            let _: Int = try await CaptureOneCatalog.waitForAutomation(timeout: .milliseconds(15), expire: {}) { finish in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { finish(.success(1)) }
            }
        }
        try? await Task.sleep(for: .milliseconds(70))
    }

    @Test func pickerShowsTheResolvedCatalogNamesWithoutFilenames() async throws {
        _ = NSApplication.shared
        let shoot = try await Shoot()
        defer { shoot.remove() }
        var saved = SavedWorkspace()
        saved.externalEditorPreferences = ExternalEditorPreferences()
        saved.externalEditorPreferences?.target = .captureOne
        let draft = try #require(shoot.workspace.exports.draft)
        draft.destinations = .initial(for: saved)
        draft.chooseDestination(draft.destinations.selection)
        #expect(draft.destinations.items.compactMap { $0.previewTarget(in: draft) } == ["Shoot", "Shoot Selects"])
        #expect(draft.filenamePattern.isEmpty)
        guard let directory = ProcessInfo.processInfo.environment["FRAME_REVIEW_EXPORT_QA_DIRECTORY"] else { return }
        let panel = ExportWindowView(workspace: shoot.workspace)
            .environment(\.colorScheme, .dark)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: panel)
        let rect = NSRect(x: 0, y: 0, width: 420, height: 332)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(240))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let file = URL(filePath: directory, directoryHint: .isDirectory).appending(path: "Destinations.png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }

    @Test func nativePackagesAndFirstUsePreserveBothCatalogRecipes() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let source = try #require(ExportProtocol.pluginGuideURL).deletingLastPathComponent().appending(path: "ExportPlugins")
        let folder = shoot.root.appending(path: "Installed")
        try FileManager.default.copyItem(at: source, to: folder)
        let discovery = try ExportPluginRunner.discover(in: folder)
        #expect(discovery.issues.isEmpty && discovery.plugins.isEmpty && discovery.native.count == 3)
        let catalog = try #require(discovery.native.first { $0.action == .captureOneCatalog })
        var saved = SavedWorkspace()
        saved.externalEditorPreferences = ExternalEditorPreferences()
        saved.externalEditorPreferences?.target = .captureOne
        let initial = ExportDestinations.load(from: saved)
        #expect(initial.items.compactMap(\.catalogName) == ["{folder}", "{folder} Selects"])
        #expect(initial.selected?.catalogBehavior == .addOrCreate)
        let existing = shoot.photos.appending(path: "Shoot.cocatalog", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data().write(to: existing.appending(path: "Shoot.cocatalogdb"))
        let draft = try #require(shoot.workspace.exports.draft)
        let root = try #require(shoot.tab.scanRootIdentity)
        for (offset, recipe) in catalog.presets.enumerated() {
            let item = try catalog.destination(recipe)
            let groups = try await draft.exportNaming(for: item).groups(draft.captures)
            let plan = try await shoot.workspace.catalogPlan(groups, source: shoot.tab.lease, root: root,
                                                             window: .contactSheet, files: .primaryOriginal, behavior: .addOrCreate, jobID: UUID())
            let step = try #require(plan.first)
            #expect(step.request.preferredName == (offset == 0 ? "Shoot" : "Shoot Selects"))
            if offset != 0 { #expect(step.request.catalogName == "Shoot Selects") }
            #expect(step.existing == (offset == 0 ? existing : nil))
            #expect(step.request.originals.count == 2)
            #expect(item.files == .primaryOriginal)
        }
        try Data().write(to: shoot.photos.appending(path: "Shoot Selects.cocatalog"))
        let blocked = try await draft.exportNaming(for: catalog.destination(catalog.presets[1])).groups(draft.captures)
        await #expect(throws: HandoffAdmissionError.self) {
            try await shoot.workspace.catalogPlan(blocked, source: shoot.tab.lease, root: root,
                                                   window: .contactSheet, files: .primaryOriginal, behavior: .addOrCreate, jobID: UUID())
        }
        try Data().write(to: folder.appending(path: "CaptureOne/export"))
        let conflict = try ExportPluginRunner.discover(in: folder)
        #expect(conflict.native.count == 2 && conflict.issues.count == 1)
        #expect(throws: (any Error).self) { try ExportNaming.validateCatalog("{folder}/../x") }
        #expect(throws: (any Error).self) { try ExportNaming.validateCatalog("{original}") }
    }

    @Test(arguments: ["pending", "cancel", "refused", "success", "failed"])
    func groupedCatalogRequestsAdvanceOnlyAfterVerification(_ result: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try #require(workspace.exports.draft)
        let package = try ExportNativePackage.bundled("CaptureOne")
        var item = try package.destination(package.presets[0])
        item.catalogName = "{jobid} Selects"
        item.catalogBehavior = .ask
        draft.nativePackages = [package]
        draft.destinations = .init(items: [item], selection: item.id)
        await #expect(throws: ExportValuePrompt.self) { try await workspace.sendToApplication(draft) }
        #expect(workspace.captureOneCatalogRequest == nil)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
        draft.resolution.separate = true
        try await workspace.sendToApplication(draft)
        let first = try #require(workspace.captureOneCatalogRequest)
        let batch = try #require(first.batchID)
        #expect(first.originals.count == 1)
        let other = ReviewTab(lease: FolderLease(shoot.root))
        workspace.folderTabs.append(other)
        defer { workspace.close(other) }
        let task = try #require(workspace.createCaptureOneCatalog(first) { name, folder, originals in
            #expect(originals == first.originals.map(\.url))
            #expect(workspace.captureOneCatalogStatus?.id == batch)
            workspace.folderTabs.activate(other.id)
            if result == "pending" { throw CaptureOneVerificationPending(message: "Check this import.") }
            return folder.appending(path: name + ".cocatalog")
        })
        await task.value
        #expect(workspace.captureOneCatalogReceipts.count == 1)
        #expect(workspace.captureOneCatalogReceipts.values.first?.batchID == batch)
        if result == "pending" {
            #expect(workspace.captureOneCatalogRequest == nil)
            let record = try #require(workspace.captureOneCatalogReceipts.values.first)
            #expect(record.phase == .awaitingVerification)
            #expect(!record.canRetryImport)
            #expect(record.unverifiedStatus?.id == batch)
            let issue = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(issue.message?.contains("0 accepted · 0 failed · 1 unconfirmed · 1 unsent") == true)
            #expect(workspace.catalogDelivery.receipt(for: batch)?.id == record.id)
            let check = try #require(workspace.checkCaptureOneResult(batch) { catalog, urls, _ in
                #expect(urls == first.originals.map(\.url))
                return catalog
            })
            await check.value
            #expect(workspace.captureOneCatalogReceipts[record.id]?.phase == .verified)
            #expect(workspace.captureOneCatalogRequest == nil)
            #expect(workspace.captureOneCatalogReceipts.count == 1)
            let checked = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(checked.phase == .failed)
            #expect(checked.message?.contains("1 accepted · 1 unsent") == true)
        } else {
            #expect(!workspace.jobOutcomes.contains { $0.workflow == .captureOneCatalog })
            let second = try #require(workspace.captureOneCatalogRequest)
            #expect(second.batchID == batch)
            #expect(workspace.activeTab === other && second.source === shoot.tab.lease)
            #expect(Set([first.name, second.name]) == ["Alpha Selects", "Beta Selects"])
            #expect(second.originals.count == 1 && second.originals.first?.url != first.originals.first?.url)
            #expect(workspace.createCaptureOneCatalog(first) { _, _, _ in
                Issue.record("An old chooser submitted the same handoff twice.")
                return shoot.photos
            } == nil)
            if result == "cancel" {
                workspace.catalogDelivery.dismissRequest()
            } else if result == "refused" {
                second.name = "/"
                #expect(workspace.createCaptureOneCatalog(second) { _, _, _ in
                    Issue.record("An invalid destination was submitted.")
                    return shoot.photos
                } == nil)
            } else {
                let task = try #require(workspace.createCaptureOneCatalog(second) { name, folder, originals in
                    #expect(workspace.captureOneCatalogStatus?.id == batch)
                    #expect(originals == second.originals.map(\.url))
                    if result == "failed" { throw CaptureOneHandoffNotStarted(detail: "Unavailable.") }
                    return folder.appending(path: name + ".cocatalog")
                })
                await task.value
            }
            let status = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(status.phase == (result == "success" ? .done : result == "cancel" ? .stopped : .failed))
            #expect(status.message?.contains(result == "success" ? "2 accepted" : "1 accepted") == true)
            #expect(status.message?.contains(result == "failed" ? "1 failed" : "0 failed") == true)
            #expect(status.message?.contains(result == "cancel" || result == "refused" ? "1 unsent" : "0 unsent") == true)
            #expect(workspace.captureOneCatalogReceipts.count == (result == "success" ? 2 : 1))
            #expect(workspace.captureOneCatalogReceipts.values.allSatisfy { $0.batchID == batch })
        }
        #expect(workspace.jobOutcomes.count { $0.workflow == .captureOneCatalog } == 1)
        #expect(workspace.catalogDelivery.queue == nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
    }

    @Test func moveAndOpenResolvesMixedJobsBeforeCopyingAnyFiles() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try #require(workspace.exports.draft)
        let output = shoot.root.appending(path: "Selects")
        let conflicting = output.appending(path: "Beta/Photo1.jpg")
        try FileManager.default.createDirectory(at: conflicting.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Keep".utf8).write(to: conflicting)
        var item = try ExportDestination.application(URL(filePath: "/System/Applications/Preview.app"))
        item.applicationMove = .init()
        try draft.setDestinationFolder(output)
        draft.subfolderPattern = "../{jobid}"
        #expect(throws: TransferNamingError.self) { try draft.applicationMoveSettings(for: item) }
        draft.subfolderPattern = "{jobid}"
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.chooseDestination(item.id)
        var calls = 0
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in calls += 1 }
        await #expect(throws: ExportValuePrompt.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: "Alpha").path))
        draft.resolution.separate = true
        await #expect(throws: FileOperationError.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(calls == 0)
        #expect(try Data(contentsOf: conflicting) == Data("Keep".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.appending(path: "Alpha").path).isEmpty)
        #expect(draft.captures.flatMap(\.files).allSatisfy { $0.isCurrent() })
    }

    @Test func localFolderHandoffClosesPickerAndPublishesOnlyTheSelectedCopies() async throws {
        _ = NSApplication.shared
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let workflow = workspace.exports
        let draft = try #require(workflow.draft)
        let host = NSHostingController(rootView: ExportWindowView(workspace: workspace))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        workflow.windowVisible = false
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<100 where !workflow.windowVisible || workflow.loadingPlugins {
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(workflow.pickerWindow === window && window.isVisible && !workflow.loadingPlugins)

        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugins = shoot.root.appending(path: "Plugins")
        let output = shoot.root.appending(path: "Output", directoryHint: .isDirectory)
        for url in [plugins, output] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try FileManager.default.copyItem(at: repo.appending(path: "Examples/ExportExtensions/LocalFolder"),
                                         to: plugins.appending(path: "LocalFolder"))
        draft.plugins = try ExportPluginRunner.discover(in: plugins).plugins
        draft.select("org.framereview.local-folder")
        try draft.setDestinationFolder(output)
        draft.subfolderPattern = "{folder} Finals"
        draft.filenamePattern = "Proof_{sequence}"
        draft.fileTypes = [.jpeg, .xmp]
        try #require(draft.canStart)
        var accepted = 0
        workflow.start(draft, onAccepted: { _ in
            accepted += 1
            #expect(!window.isVisible)
        })
        try await wait(workspace)
        #expect(accepted == 1)
        #expect(!window.isVisible && workflow.draft == nil)
        let record = try #require(workflow.records.first)
        try #require(record.runnerReturned && record.accepted == 2, "\(record.message ?? record.runnerIssue ?? "No receipt")")
        let folder = output.appending(path: "Shoot Finals")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["Proof_0001.jpg", "Proof_0001.xmp", "Proof_0002.jpg", "Proof_0002.xmp"])
        for (index, capture) in shoot.tab.captures.enumerated() {
            for file in capture.files {
                let url = folder.appending(path: "Proof_000\(index + 1)." + file.url.pathExtension)
                #expect(try Data(contentsOf: url) == Data(contentsOf: file.url))
            }
        }
        workspace.beginExport()
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(70))
        #expect(window.isVisible && workflow.draft != nil && workflow.draft !== draft)
    }

    @Test func subfoldersRejectSymlinkEscapes() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let root = try #require(IngestDirectorySnapshot(shoot.root))
        let outside = root.url.appending(path: "outside")
        try FileManager.default.createSymbolicLink(at: outside, withDestinationURL: shoot.photos)
        let restricted = root.url.appending(path: "Private")
        await #expect(throws: ExportProtocolError.self) {
            try await ExportSubfolder.prepare(outside.appending(path: "test").path, in: root, excluding: restricted)
        }
        #expect(!FileManager.default.fileExists(atPath: shoot.photos.appending(path: "test").path))
        let requested = root.url.appending(path: "Client/Finals")
        let snapshot = try await ExportSubfolder.prepare(requested.path, in: root, excluding: restricted)
        #expect(snapshot.url.path == requested.path)
    }

    @Test func missingFieldsAndPerPhotoNamesNeverPickTheFirstAssignment() async throws {
        let shoot = try await Shoot(jobs: ["Alpha", nil])
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.filenamePattern = "{original}_{sequence}"
        let workspace = shoot.workspace
        let selected = draft.captures
        let destination = draft.destinations.selected
        let sidecar = shoot.photos.appending(path: "Photo0.xmp")
        let image = shoot.photos.appending(path: "Photo1.jpg")
        let bytes = try [sidecar, image].map { try Data(contentsOf: $0) }
        workspace.startExport(draft) { _, _, _, _ in Issue.record("Missing input sent to the exporter.") }
        try await wait(workspace)
        let prompt = try #require(draft.valuePrompt)
        #expect(prompt.missingFiles == ["jobid": ["Photo1.jpg"]])
        #expect(prompt.purposes["jobid"] == "name the destination folder")
        #expect(prompt.mixed == ["jobid"])
        #expect(draft.captures == selected && draft.destinations.selected == destination)
        #expect(workspace.exports.records.isEmpty)
        draft.valuePrompt = nil
        draft.resolution = .init(replacements: ["jobid": "Other"], separate: true)
        let split = try await draft.exportNaming().groups(draft.captures)
        #expect(Set(split.map(\.destination)) == ["Editorial/Alpha", "Editorial/Other"])
        draft.resolution = .init(replacements: ["jobid": "../wrong"])
        await #expect(throws: TransferNamingError.self) { try await draft.exportNaming().groups(draft.captures) }
        draft.resolution = .init(replacements: ["jobid": "Both"])
        workspace.startExport(draft) { _, manifest, output, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            #expect(job.destination == "Editorial/Both")
            #expect(job.captures.count == selected.count)
            #expect(job.options["album"] == .text("Shoot Album"))
            let result = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                         captures: job.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(result).write(to: output)
        }
        try await wait(workspace)
        #expect(workspace.exports.records.first?.hasConfirmedDelivery == true)
        #expect(try [sidecar, image].map { try Data(contentsOf: $0) } == bytes)
        #expect(!FileManager.default.fileExists(atPath: shoot.photos.appending(path: "Photo1.xmp").path))
    }

    /// Opt in to reading an installed preset. Only the test launcher sees prepared files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_NEXTCLOUD_PRESET"] != nil))
    func nextcloudPresetStagesJPEGsOffline() async throws {
        let filepath = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_NEXTCLOUD_PRESET"])
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: URL(filePath: filepath)))
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workflow = shoot.workspace.exports
        let draft = try #require(workflow.draft)
        draft.destinations = try #require(saved.exportDestinations)
        let item = try #require(draft.destinations.items.first { $0.plugin?.descriptor.identifier == "org.framereview.nextcloud" })
        let directory = URL(filePath: try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_PACKAGES"]))
        draft.plugins = try ExportPluginRunner.discover(in: directory).plugins
        let transmit = draft.destinations.items.filter { $0.plugin?.descriptor.identifier == "org.framereview.transmit-sftp" }
        for favorite in transmit {
            draft.chooseDestination(favorite.id)
            try #require(draft.canStart && draft.fileTypes == [.jpeg] && draft.filenamePattern.isEmpty)
            #expect(draft.options == favorite.plugin?.options)
            #expect(draft.destination == favorite.plugin?.destination)
            draft.options["subfolder"] = .text("{folder} Finals")
            draft.fileTypes = [.jpeg, .xmp]
            draft.filenamePattern = "{folder}_{sequence}"
            let custom = try draft.pluginSettings()
            let groups = try await draft.exportNaming().groups(draft.captures)
            #expect(groups.count == 1)
            #expect(groups.first?.options["subfolder"] == .text("Shoot Finals"))
            #expect(groups.first?.stems.values.contains("Shoot_0001") == true)
            draft.options["subfolder"] = .text("../other")
            #expect(throws: (any Error).self) { try draft.pluginSettings() }
            draft.chooseDestination(favorite.id)
            #expect(draft.options["subfolder"] == nil && draft.fileTypes == [.jpeg])
            draft.restore(custom)
            #expect(draft.options["subfolder"] == .text("{folder} Finals") && draft.fileTypes == [.jpeg, .xmp])
        }
        draft.select("org.framereview.nextcloud")
        #expect(!draft.expectsShareURL)
        #expect(draft.destination == "{folder}")
        draft.destinationText = "/Outgoing"
        #expect(!draft.expectsShareURL)
        draft.options["access"] = .text("Anyone with link, no expiry")
        #expect(draft.expectsShareURL)
        draft.chooseDestination(item.id)
        try #require(draft.fileTypes == [.jpeg] && draft.filenamePattern.isEmpty && draft.expectsShareURL)
        try #require(draft.canStart && draft.embedSavedXMP && item.copyLinkAutomatically == true)
        let expected = Set(draft.captures.compactMap { $0.raster?.url.lastPathComponent })
        var clipboard: [String] = []
        workflow.copyLinks = { clipboard.append($0); return true }
        shoot.workspace.startExport(draft) { _, manifest, output, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            #expect(job.extensionIdentifier == "org.framereview.nextcloud")
            #expect(job.destination == "Shoot")
            #expect(job.options["access"] == .text("Anyone with link, no expiry"))
            #expect(job.context == nil && job.captures.allSatisfy { $0.metadata == nil })
            #expect(job.captures.allSatisfy { $0.files.count == 1 && $0.files.first?.kind == .raster })
            #expect(Set(job.captures.flatMap(\.files).map { ($0.path as NSString).lastPathComponent }) == expected)
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: .accepted) },
                                          shareURL: "https://example.org/s/test")
            try JSONEncoder().encode(receipt).write(to: output)
        }
        try await wait(shoot.workspace)
        #expect(clipboard == ["https://example.org/s/test"])
        #expect(shoot.workspace.reviewStatusMessage.text == "Link copied")
    }

    @Test(arguments: ["success", "manual", "newerCopy", "missing", "invalid", "unverified", "stopped", "failed", "interrupted"])
    func copyVerifiedLinksOnce(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure(copyLink: mode != "manual")
        draft.resolution.separate = true
        var copies: [String] = []
        workspace.exports.copyLinks = { copies.append($0); return true }
        workspace.exports.clipboardChangeCount = { 0 }
        let original = try #require(draft.destinations.selected)
        var duplicate = draft.destinations.duplicate(original)
        duplicate.copyLinkAutomatically = false
        let restored = try JSONDecoder().decode(ExportDestination.self, from: JSONEncoder().encode(original))
        #expect(restored.copyLinkAutomatically == (mode != "manual"))
        #expect(duplicate.copyLinkAutomatically == false)
        workspace.startExport(draft) { _, path, result, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: path))
            let first = job.destination.hasSuffix("Alpha")
            var url: String? = "https://example.org/s/" + (first ? "A" : "B")
            if mode == "missing" { url = nil }
            if mode == "invalid" { url = "file:///private" }
            if mode == "stopped" { await workspace.exports.stop() }
            let status: ExportCaptureStatus = mode == "failed" ? .failed : .accepted
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: status) },
                                          shareURL: url, values: ["folder": "Outgoing/Shoot 2"],
                                          outputIssue: mode == "unverified" ? "Link unconfirmed" : nil)
            try JSONEncoder().encode(receipt).write(to: result)
            if mode == "interrupted" { throw CocoaError(.fileReadCorruptFile) }
        }
        if mode == "newerCopy" { workspace.exports.clipboardChangeCount = { 1 } }
        try await wait(workspace)
        let records = workspace.exports.records.reversed()
        let record = try #require(records.first)
        if mode == "success" || mode == "manual" || mode == "newerCopy" {
            #expect(records.count == 2)
            let links = records.compactMap(\.finishedLink)
            #expect(links.count == 2)
            #expect(copies == (mode == "success" ? [links.joined(separator: "\n")] : []))
            #expect(record.deliveryFolder == "Outgoing/Shoot 2")
            let link = try #require(record.finishedLink)
            let store = workspace.exports.store
            _ = try await store.updateDraft(record.id, link: link, status: .requested)
            await #expect(throws: ExportProtocolError.self) {
                try await store.updateDraft(record.id, link: link, status: .requested)
            }
            _ = try await store.updateDraft(record.id, link: link, status: .saved)
            try await workspace.exports.loadRecord(record.id)
            #expect(workspace.exports.record(for: record.id)?.draftStatus == .saved)
            #expect(copies.count == (mode == "success" ? 1 : 0))
        } else {
            #expect(copies.isEmpty)
            #expect(record.finishedLink == nil)
            if ["unverified", "invalid", "missing"].contains(mode) {
                #expect(record.accepted == 1)
                #expect(JobStatus.exportOutcome(record).phase == .failed)
                #expect(record.message != nil)
            }
        }
    }

    @Test(arguments: ["ok", "short", "duplicate", "unsafe", "both"])
    func directLinksMustBeCompleteBeforeCopying(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let draft = try shoot.configure("Outgoing", copyLink: true)
        let workflow = shoot.workspace.exports
        var copies: [String] = []
        workflow.copyLinks = { copies.append($0); return true }
        let links = ["https://example.org/s/A", "https://example.org/s/B"]
        shoot.workspace.startExport(draft) { _, manifest, result, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            var output = links
            if mode == "short" { output.removeLast() }
            if mode == "duplicate" { output[1] = links[0] }
            if mode == "unsafe" { output[0] = "file:///private" }
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                captures: job.captures.map { .init(id: $0.id, status: .accepted) },
                shareURL: mode == "both" ? links[0] : nil, shareURLs: output)
            try JSONEncoder().encode(receipt).write(to: result)
        }
        try await wait(shoot.workspace)
        let id = try #require(workflow.records.first?.id)
        let record = try await workflow.store.record(id)
        #expect(record.accepted == 2)
        #expect(record.finishedLink == nil)
        #expect(record.finishedLinks == (mode == "ok" ? links : []))
        #expect(copies == (mode == "ok" ? [links.joined(separator: "\n")] : []))
        #expect((record.message == nil) == (mode == "ok"))
    }

    @Test func draftRequiresRecipientAndExactLinkAndBindsContentToRequest() throws {
        let id = UUID()
        let link = "https://example.org/s/123"
        func make(_ address: String, body: String) -> ExportEmailRequest? {
            .init(jobID: id, recipient: address, subject: "Photos", body: body, link: link)
        }
        let address = "client@example.org"
        #expect(make("", body: link) == nil)
        #expect(make("a@example.org\nBcc: b@example.org", body: link) == nil)
        #expect(make(address, body: link + "extra") == nil)
        let request = try #require(make(address, body: link))
        #expect(request.requestID == make(address, body: link)?.requestID)
        #expect(request.requestID != make(address, body: "Hi\n" + link)?.requestID)
    }

    @Test(arguments: ["success", "pending", "failed", "stop", "stopPending"])
    func separateDestinationsStopAtTheFirstUnconfirmedHandoff(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure()
        let originalURLs = draft.captures.map(\.primary.url)
        let initial = try originalURLs.map { try Data(contentsOf: $0) }
        workspace.startExport(draft) { _, _, _, _ in Issue.record("The chooser was bypassed") }
        try await wait(workspace)
        let prompt = try #require(draft.valuePrompt)
        #expect(prompt.mixed == ["jobid"])
        #expect(workspace.exports.records.isEmpty)
        draft.valuePrompt = nil
        draft.resolution.separate = true
        let first = try #require(draft.captures.first)
        let firstName = first.storageStem == "Photo0" ? "Alpha" : "Beta"
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let bytes = try Data(contentsOf: manifestURL)
            let input = try JSONDecoder().decode(ExportJobManifest.self, from: bytes)
            #expect(input.protocolVersion == 2 && input.batchID != nil)
            #expect(input.captures.count == 1)
            #expect(input.context == ["folder": "Shoot"])
            #expect(input.options["album"] == .text("Shoot Album"))
            let capture = try #require(input.captures.first)
            let path = try #require(capture.files.first?.path)
            let index = path.contains("Studio_Photo0_") ? 0 : 1
            #expect(capture.metadata == ["caption": ["Caption \(index)"]])
            #expect(!String(decoding: bytes, as: UTF8.self).contains("originalPaths"))
            #expect(input.destination == (index == 0 ? "Editorial/Alpha" : "Editorial/Beta"))
            let isFirst = input.destination.hasSuffix(firstName)
            let statuses = await workspace.displayedJobStatuses
            let active = try #require(statuses.first { $0.workflow == .export })
            #expect(active.id == input.batchID)
            if isFirst, mode == "stop" || mode == "stopPending" { await workspace.exports.stop(jobID: active.id) }
            if isFirst, mode == "pending" || mode == "stopPending" { return }
            let status: ExportCaptureStatus = isFirst && mode == "failed" ? .failed : .accepted
            let output = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                         captures: [.init(id: capture.id, status: status, outputIdentifier: "remote-\(index)")],
                                         shareURL: "https://example.org/share/\(index)", galleryURL: "https://example.org/g/\(index)",
                                         values: ["id": "gallery-\(index)"])
            try JSONEncoder().encode(output).write(to: resultURL)
        }
        try await wait(workspace)
        let records = try await workspace.exports.store.recent()
        #expect(records.count == (mode == "success" ? 2 : 1))
        #expect(Set(records.compactMap(\.batchID)).count == 1)
        let parent = try #require(records.first?.batchID)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: parent))
        #expect(log.entries.count { $0.step == "Start" } == records.count)
        #expect(log.entries.count { $0.step == "Stop requested" } == (mode.hasPrefix("stop") ? 1 : 0))
        let result = try #require(workspace.jobOutcomes.first { $0.id == parent })
        #expect(result.phase == (mode == "success" ? .done : (mode.hasPrefix("stop") ? .stopped : .failed)))
        if mode == "stopPending" { #expect(result.message?.contains("1 unconfirmed · 1 unsent") == true) }
        #expect(result.message?.contains(mode == "success" ? "2 accepted" : "1 unsent") == true)
        #expect(workspace.jobOutcomes.allSatisfy { status in !records.contains { $0.id == status.id } })
        #expect(records.filter { $0.failed == 1 }.count == (mode == "failed" ? 1 : 0))
        for record in records {
            #expect(record.logJob.destination == "Studio · " + (record.manifest.destination.hasSuffix("Alpha") ? "Alpha" : "Beta"))
        }
        for record in records where record.accepted == 1 {
            #expect(record.galleryURL != nil && record.shareURL != nil && record.values?["id"] != nil)
        }
        #expect(try originalURLs.map { try Data(contentsOf: $0) } == initial)
    }
}
