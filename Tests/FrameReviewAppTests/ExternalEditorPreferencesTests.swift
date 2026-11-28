import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExternalEditorPreferencesTests {
    @Test func fileChoicesSelectOriginalsAndExcludeCompanions() async throws {
        let fixture = try Fixture(["A.ARW", "A.JpEg", "A.XMP", "A.ACR", "A.WAV",
                                   "B.NEF", "B.TIF", "C.DNG", "D.JPG", "E.HEIC"])
        defer { fixture.remove() }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(fixture.photos) where scan.isComplete {
            captures = scan.captures
        }
        let jpegPair = try #require(captures.first { $0.filename == "A.ARW" })
        let tiffPair = try #require(captures.first { $0.filename == "B.NEF" })
        let rawOnly = try #require(captures.first { $0.filename == "C.DNG" })
        let jpegOnly = try #require(captures.first { $0.filename == "D.JPG" })
        let heicOnly = try #require(captures.first { $0.filename == "E.HEIC" })
        #expect(jpegPair.files.count == 5)

        #expect(names(.primaryOriginal, jpegPair) == ["A.ARW"])
        #expect(names(.rawOnly, jpegPair) == ["A.ARW"])
        #expect(names(.jpegOnly, jpegPair) == ["A.JpEg"])
        #expect(names(.allImageOriginals, jpegPair) == ["A.ARW", "A.JpEg"])
        #expect(names(.allImageOriginals, tiffPair) == ["B.NEF", "B.TIF"])
        #expect(names(.jpegOnly, tiffPair).isEmpty)
        #expect(names(.jpegOnly, rawOnly).isEmpty)
        #expect(names(.rawOnly, jpegOnly).isEmpty)
        #expect(names(.jpegOnly, jpegOnly) == ["D.JPG"])
        #expect(names(.primaryOriginal, heicOnly) == ["E.HEIC"])
        #expect(names(.jpegOnly, heicOnly).isEmpty)
    }

    @Test func olderCustomEditorAndPerAppSettingsSurviveReload() async throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        let stateURL = fixture.support.appending(path: "Workspace.json")
        let legacy = try JSONEncoder().encode(SavedWorkspace(externalEditorPath: editor.path))
        let wire = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        #expect(wire["externalEditorPreferences"] == nil)
        try legacy.write(to: stateURL)

        let workspace = try fixture.workspace()
        #expect(workspace.externalEditorTarget == .other)
        #expect(workspace.externalEditorFiles == .primaryOriginal)
        #expect(workspace.externalEditorScope == .focusedPhoto)
        #expect(workspace.externalEditor?.availableURL == editor)
        workspace.externalEditorFiles = .jpegOnly
        workspace.externalEditorScope = .selectedPhotos

        workspace.externalEditorTarget = .photoshop
        #expect(workspace.externalEditorFiles == .primaryOriginal)
        #expect(workspace.externalEditorScope == .focusedPhoto)
        workspace.externalEditorFiles = .allImageOriginals

        workspace.externalEditorTarget = .captureOne
        workspace.externalEditorFiles = .rawOnly
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = try fixture.workspace()
        #expect(reopened.externalEditorTarget == .captureOne)
        #expect(reopened.externalEditorFiles == .rawOnly)
        #expect(reopened.externalEditorScope == .selectedPhotos)
        reopened.externalEditorTarget = .photoshop
        #expect(reopened.externalEditorFiles == .allImageOriginals)
        #expect(reopened.externalEditorScope == .focusedPhoto)
        reopened.externalEditorTarget = .other
        #expect(reopened.externalEditorFiles == .jpegOnly)
        #expect(reopened.externalEditorScope == .selectedPhotos)
        #expect(reopened.externalEditor?.availableURL == editor)
        await reopened.writeTask?.value
    }

    @Test func differentCustomApplicationsKeepSeparateFileChoices() {
        var preferences = ExternalEditorPreferences()
        let matchingName = "/Applications/Retoucher.app"
        let otherLocation = "/Applications/Tools/Retoucher.app"
        preferences.setFiles(.rawOnly, for: .other, customPath: matchingName)
        preferences.setFiles(.jpegOnly, for: .other, customPath: otherLocation)
        preferences.setScope(.selectedPhotos, for: .other, customPath: matchingName)

        #expect(preferences.files(for: .other, customPath: matchingName) == .rawOnly)
        #expect(preferences.files(for: .other, customPath: otherLocation) == .jpegOnly)
        #expect(preferences.scope(for: .other, customPath: matchingName) == .selectedPhotos)
        #expect(preferences.scope(for: .other, customPath: otherLocation) == .focusedPhoto)
    }

    @Test func customEditorReceivesTheChosenFilesInReviewOrder() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG", "D.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let raw = try #require(tab.visible.first { $0.filename == "B.NEF" })
        let jpeg = try #require(tab.visible.first { $0.filename == "C.JPG" })
        tab.selection = [jpeg.id, raw.id, pair.id]
        tab.focus = pair.id
        workspace.saved.externalEditorPath = editor.path
        workspace.externalEditorTarget = .other
        workspace.externalEditorFiles = .allImageOriginals
        workspace.externalEditorScope = .focusedPhoto

        var launches: [[String]] = []
        let launch: @MainActor ([URL], URL, FolderLease) -> Void = { files, app, lease in
            #expect(app == editor)
            #expect(lease === tab.lease)
            launches.append(files.map(\.lastPathComponent))
        }
        workspace.openInEditor(launch: launch)
        workspace.externalEditorScope = .selectedPhotos
        workspace.externalEditorFiles = .jpegOnly
        workspace.openInEditor(launch: launch)
        #expect(launches == [["A.ARW", "A.JPG"], ["A.JPG", "C.JPG"]])
        #expect(workspace.currentJob == nil)
        #expect(workspace.dialog == nil)

        tab.selection = [raw.id]
        tab.focus = raw.id
        workspace.openInEditor(launch: launch)
        #expect(launches.count == 2)
        #expect(workspace.notice?.contains("no files matching") == true)
        workspace.close(tab)
        await workspace.writeTask?.value
    }

    @Test func captureOneCommandUsesItsOwnFileChoice() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG", "D.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let raw = try #require(tab.visible.first { $0.filename == "B.NEF" })
        let jpeg = try #require(tab.visible.first { $0.filename == "C.JPG" })
        tab.selection = [jpeg.id, raw.id, pair.id]
        tab.focus = pair.id

        workspace.externalEditorTarget = .captureOne
        workspace.externalEditorFiles = .jpegOnly
        workspace.openInEditor { _, _, _ in Issue.record("Capture One must use its catalog workflow.") }
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.source === tab.lease)
        #expect(request.originals.map(\.url.lastPathComponent) == ["A.JPG", "C.JPG"])
        #expect(request.unmatchedCount == 1)
        workspace.captureOneCatalogRequest = nil

        workspace.externalEditorTarget = .photoshop
        workspace.externalEditorFiles = .rawOnly
        workspace.beginCaptureOneCatalog()
        let catalogRequest = try #require(workspace.captureOneCatalogRequest)
        #expect(catalogRequest.originals.map(\.url.lastPathComponent) == ["A.JPG", "C.JPG"])
        workspace.captureOneCatalogRequest = nil
        workspace.close(tab)
        await workspace.writeTask?.value
    }

    private func names(_ choice: ExternalEditorFiles, _ capture: PhotoCapture) -> [String] {
        choice.files(for: capture).map(\.url.lastPathComponent)
    }

    private struct Fixture {
        let root: URL
        let photos: URL
        let support: URL
        private let defaultsSuite: String

        init(_ filenames: [String]) throws {
            root = URL(filePath: "/private/tmp/FrameReviewEditorTests-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            defaultsSuite = root.lastPathComponent
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for filename in filenames {
                try Data(filename.utf8).write(to: photos.appending(path: filename))
            }
        }

        @MainActor func workspace() throws -> Workspace {
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            return Workspace(supportDirectory: support, folderAccess: FolderAccess(defaults: defaults))
        }

        @MainActor func open() async throws -> (Workspace, ReviewTab) {
            let workspace = try workspace()
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.completedOnce)
            return (workspace, tab)
        }

        func makeEditor() throws -> URL {
            let app = root.appending(path: "Retoucher.app", directoryHint: .isDirectory)
            let executable = app.appending(path: "Contents/MacOS/Retoucher")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let info = ["CFBundleIdentifier": "org.framereview.test.retoucher", "CFBundlePackageType": "APPL",
                        "CFBundleName": "Retoucher", "CFBundleExecutable": "Retoucher"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            return app
        }

        func remove() {
            UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
