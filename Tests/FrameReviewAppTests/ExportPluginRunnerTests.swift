import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ExportPluginRunnerTests {
    @Test func sameLengthInPlaceEditToNestedHelperChangesRetryIdentity() throws {
        let package = try TestPackage()
        defer { package.remove() }
        let dependencies = package.directory.appending(path: "dependencies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dependencies, withIntermediateDirectories: false)
        let helper = dependencies.appending(path: "export.py")
        try Data("exit(0)\n".utf8).write(to: helper)
        let original = try package.discover().identity
        #expect(original.hasRetryProof)
        #expect(try package.discover().identity == original)

        let file = try FileHandle(forWritingTo: helper)
        try file.write(contentsOf: Data("exit(1)\n".utf8))
        try file.close()

        #expect(try package.discover().identity != original)
    }

    @Test func finderMetadataIsIgnoredButAPythonCacheChangesIdentity() throws {
        let package = try TestPackage()
        defer { package.remove() }
        let original = try package.discover().identity
        try Data("Finder".utf8).write(to: package.directory.appending(path: ".DS_Store"))
        #expect(try package.discover().identity == original)

        let cache = package.directory.appending(path: "__pycache__", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data("bytecode".utf8).write(to: cache.appending(path: "export.pyc"))
        #expect(try package.discover().identity != original)
    }

    @Test func aHelperDirectoryNamedLikeFinderMetadataChangesRetryIdentity() throws {
        let package = try TestPackage()
        defer { package.remove() }
        let manager = FileManager.default
        let member = package.directory.appending(path: ".DS_Store")
        try Data("Finder".utf8).write(to: member)
        let original = try package.discover().identity

        try manager.removeItem(at: member)
        try manager.createDirectory(at: member, withIntermediateDirectories: false)
        let helper = member.appending(path: "helper.py")
        try Data("exit(0)\n".utf8).write(to: helper)
        let withHelper = try package.discover().identity
        #expect(withHelper.hasRetryProof)
        #expect(withHelper != original)

        let file = try FileHandle(forWritingTo: helper)
        try file.write(contentsOf: Data("exit(1)\n".utf8))
        try file.close()
        #expect(try package.discover().identity != withHelper)
    }

    @Test func aSymbolicLinkNamedLikeFinderMetadataCannotProveRetryIdentity() throws {
        let package = try TestPackage()
        defer { package.remove() }
        let manager = FileManager.default
        let member = package.directory.appending(path: ".DS_Store")
        try Data("Finder".utf8).write(to: member)
        #expect(try package.discover().identity.hasRetryProof)

        let external = package.root.appending(path: "external.py")
        try Data("exit(0)\n".utf8).write(to: external)
        try manager.removeItem(at: member)
        try manager.createSymbolicLink(at: member, withDestinationURL: external)
        #expect(!(try package.discover().identity.hasRetryProof))
    }

    @Test func aSymbolicHelperDoesNotRemoveTheExporterButCannotProveItsIdentity() throws {
        let package = try TestPackage()
        defer { package.remove() }
        let external = package.root.appending(path: "external.py")
        try Data("exit(0)\n".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: package.directory.appending(path: "helper.py"), withDestinationURL: external)

        let plugin = try package.discover()
        #expect(plugin.descriptor.supportsRetry == true)
        #expect(!plugin.identity.hasRetryProof)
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
