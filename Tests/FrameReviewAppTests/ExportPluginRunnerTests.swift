import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportPluginRunnerTests {
    @Test(arguments: ["export", "extension.json"])
    func approvalBelongsToTheReviewedLauncherAndDeclaration(_ name: String) async throws {
        let package = try TestPackage()
        defer { package.remove() }
        let installed = try package.discover()
        let member = package.directory.appending(path: name)
        let data = try Data(contentsOf: member)
        try data.write(to: member, options: .atomic)
        if name == "export" { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: member.path) }
        await #expect(throws: (any Error).self) { try await ExportPluginRunner.verifyInstallation(installed) }
    }

    @Test func packageCachesDoNotBlockTheChosenExporter() async throws {
        let package = try TestPackage()
        defer { package.remove() }
        let installed = try package.discover()
        try Data("Finder".utf8).write(to: package.directory.appending(path: ".DS_Store"))
        let cache = package.directory.appending(path: "__pycache__", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data("bytecode".utf8).write(to: cache.appending(path: "export.pyc"))
        try await ExportPluginRunner.verifyInstallation(installed)
        #expect(try package.discover().identity == installed.identity)
    }

    private struct TestPackage {
        let root = FileManager.default.temporaryDirectory.appending(path: "frame-review-plugin-\(UUID().uuidString)",
                                                                    directoryHint: .isDirectory)
        var directory: URL { root.appending(path: "Exporter", directoryHint: .isDirectory) }

        init() throws {
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                let descriptor = ExportPluginDescriptor(identifier: "org.example.retry", displayName: "Example",
                                                        destinationLabel: "Folder", acceptedFileKinds: [.raster], supportsRetry: true)
                try JSONEncoder().encode(descriptor).write(to: directory.appending(path: "extension.json"))
                let launcher = directory.appending(path: "export")
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
            } catch {
                remove()
                throw error
            }
        }

        func discover() throws -> InstalledExportPlugin {
            try #require(try ExportPluginRunner.discover(in: root).plugins.first)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
