import Foundation
import Testing
@testable import FrameReviewApp

struct CaptureOneCatalogBackendTests {
    @Test func matchesThePackageOrItsDatabaseButNeverItsParent() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let catalog = try fixture.makePackage("Trip Selects", databaseName: "Original Name")

        #expect(CaptureOneCatalog.catalogDatabaseExists(at: catalog))
        #expect(CaptureOneCatalog.matchesCatalogLocation(catalog.path + "/", catalog: catalog))
        #expect(CaptureOneCatalog.matchesCatalogLocation(
            catalog.appending(path: "Original Name.cocatalogdb").path, catalog: catalog
        ))
        #expect(!CaptureOneCatalog.matchesCatalogLocation(fixture.folder.path, catalog: catalog))
        #expect(!CaptureOneCatalog.matchesCatalogLocation(catalog.path + " Backup", catalog: catalog))
    }

    @Test func rejectsSymlinkCatalogPackagesAndDatabases() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let catalog = try fixture.makePackage("Trip Selects", databaseName: "Trip Selects")
        let link = fixture.folder.appending(path: "Link.cocatalog")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: catalog)
        #expect(!CaptureOneCatalog.catalogDatabaseExists(at: link))

        let other = fixture.folder.appending(path: "Other.cocatalog", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: other.appending(path: "Other.cocatalogdb"),
                                                  withDestinationURL: catalog.appending(path: "Trip Selects.cocatalogdb"))
        #expect(!CaptureOneCatalog.catalogDatabaseExists(at: other))
    }

    @Test func verifiesAnExistingCatalogWithUnrelatedImagesAndStillRequiresEverySelectedPath() throws {
        let fixture = try CatalogFixture()
        defer { fixture.remove() }
        let catalog = try fixture.makePackage("Trip Selects", databaseName: "Trip Selects")
        let observed = ["/original/Selected.ARW", "/original/Unselected.ARW"]
        let selected = ["/original/Selected.ARW"]

        try CaptureOneCatalog.verifyCatalog(catalog, sourcePaths: selected, observed: observed, allowOtherImages: true)
        #expect(throws: (any Error).self) {
            try CaptureOneCatalog.verifyCatalog(catalog, sourcePaths: selected, observed: observed, allowOtherImages: false)
        }
        #expect(throws: CaptureOneVerificationPending.self) {
            try CaptureOneCatalog.verifyCatalog(catalog, sourcePaths: selected + ["/original/Missing.ARW"],
                                                observed: observed, allowOtherImages: true)
        }
    }

    private struct CatalogFixture {
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        func makePackage(_ name: String, databaseName: String) throws -> URL {
            let catalog = folder.appending(path: name + ".cocatalog", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
            try Data().write(to: catalog.appending(path: databaseName + ".cocatalogdb"))
            return catalog
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }
}
