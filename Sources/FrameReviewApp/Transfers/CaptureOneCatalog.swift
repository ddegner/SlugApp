import AppKit
import Carbon
import Darwin
import Synchronization

struct CaptureOneVerificationPending: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? { message }
}

private final class CaptureOneScriptCancellation: Sendable {
    private let cancelled = Mutex(false)

    func cancel() {
        cancelled.withLock { $0 = true }
    }

    func check() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }
}

@MainActor
enum CaptureOneCatalog {
    private nonisolated static let bundleIdentifier = "com.captureone.captureone16"
    private static let scriptQueue = DispatchQueue(label: "com.degner.framereview.capture-one", qos: .userInitiated)

    static func create(name: String, in folder: URL, originals: [URL]) async throws -> URL {
        let application = try installedApplication()
        let catalog = try await onScriptQueue { cancellation in
            try createCatalog(in: folder, name: name, originals: originals, application: application,
                              cancellation: cancellation)
        }
        try Task.checkCancellation()
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            _ = try await NSWorkspace.shared.open([catalog], withApplicationAt: application,
                                                   configuration: configuration)
        } catch {
            throw CatalogError.couldNotOpen(catalog.path, error.localizedDescription)
        }
        return catalog
    }

    static func check(catalog: URL, originals: [URL]) async throws -> URL {
        let application = try installedApplication()
        return try await onScriptQueue { cancellation in
            guard catalog.isFileURL, catalog.pathExtension.caseInsensitiveCompare("cocatalog") == .orderedSame else {
                throw CatalogError.invalidFolder
            }
            let catalog = catalog.standardizedFileURL.resolvingSymlinksInPath()
            guard catalogDatabaseExists(at: catalog) else {
                throw CaptureOneVerificationPending(message: "Frame Review could not find \(catalog.path) to verify the import.")
            }
            let sourcePaths = try originalPaths(originals, requireAvailable: false)
            let script = try makeScript(application: application)
            try checkAutomationPermission(script: script, application: application, cancellation: cancellation)
            try verifyCatalog(catalog, sourcePaths: sourcePaths, script: script,
                              collectionNames: allImagesNames(in: application), mayOpen: true,
                              cancellation: cancellation)
            return catalog
        }
    }

    private static func onScriptQueue<T: Sendable>(
        _ work: @escaping @Sendable (CaptureOneScriptCancellation) throws -> T
    ) async throws -> T {
        let cancellation = CaptureOneScriptCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                scriptQueue.async {
                    continuation.resume(with: Result {
                        try cancellation.check()
                        return try work(cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func installedApplication() throws -> URL {
        let standard = URL(filePath: "/Applications/Capture One.app", directoryHint: .isDirectory)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .compactMap(\.bundleURL)
            .sorted { first, second in
                let firstVersion = Bundle(url: first)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                let secondVersion = Bundle(url: second)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                let order = firstVersion.compare(secondVersion, options: .numeric)
                return order == .orderedSame ? first.path < second.path : order == .orderedDescending
            }
        let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
        let candidates = [standard] + running + [registered].compactMap { $0 }
        guard let application = candidates.first(where: { Bundle(url: $0)?.bundleIdentifier == bundleIdentifier }) else {
            throw CatalogError.captureOneUnavailable
        }
        return application.resolvingSymlinksInPath()
    }

    private nonisolated static func createCatalog(in folder: URL, name: String, originals: [URL],
                                                   application: URL,
                                                   cancellation: CaptureOneScriptCancellation) throws -> URL {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\0")) == nil
        else { throw CatalogError.invalidName }

        let baseFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard folder.isFileURL, (try? baseFolder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CatalogError.invalidFolder
        }
        let sourcePaths = try originalPaths(originals, requireAvailable: true)

        let catalogURL = baseFolder.appendingPathComponent(name + ".cocatalog", isDirectory: true)
        try ensureAvailableCatalogPath(catalogURL)

        let script = try makeScript(application: application)
        let collectionNames = allImagesNames(in: application)
        try checkAutomationPermission(script: script, application: application, cancellation: cancellation)
        try ensureAvailableCatalogPath(catalogURL)

        let documentID: String
        do {
            let created = try execute(script, handler: "makecatalog", with: [
                NSAppleEventDescriptor(string: baseFolder.path),
                NSAppleEventDescriptor(string: name)
            ], cancellation: cancellation)
            guard let id = created.stringValue, !id.isEmpty else {
                throw pendingCreation(catalogURL, detail: "Capture One did not identify the new catalog.")
            }
            documentID = id
        } catch let failure as ScriptFailure {
            if failure.code == -1712 || failure.code == nil {
                throw pendingCreation(catalogURL, detail: failure.message)
            }
            throw failure.preparationError(catalog: existingCatalogPath(catalogURL))
        }

        do {
            _ = try execute(script, handler: "configurecatalogimport", with: [
                NSAppleEventDescriptor(string: documentID),
                NSAppleEventDescriptor(string: catalogURL.path),
                list(collectionNames)
            ], cancellation: cancellation)
        } catch let failure as ScriptFailure {
            throw failure.preparationError(catalog: existingCatalogPath(catalogURL))
        }

        // The import Apple event may succeed even if we lose its reply.
        do {
            _ = try execute(script, handler: "submitcatalogimport", with: [
                NSAppleEventDescriptor(string: documentID),
                list(sourcePaths)
            ], cancellation: cancellation)
        } catch let failure as ScriptFailure {
            if failure.isAutomationDenied { throw CatalogError.automationDenied }
            if failure.code == -1712 || failure.code == nil { throw pendingCatalog(catalogURL) }
            throw CatalogError.script(failure.message, createdCatalog: existingCatalogPath(catalogURL))
        }

        try verifyCatalog(catalogURL, sourcePaths: sourcePaths, script: script,
                          collectionNames: collectionNames, mayOpen: false, cancellation: cancellation)
        return catalogURL
    }

    private nonisolated static func checkAutomationPermission(
        script: NSAppleScript, application: URL, cancellation: CaptureOneScriptCancellation
    ) throws {
        do {
            _ = try execute(script, handler: "checkcaptureone", with: [], cancellation: cancellation)
        } catch let failure as ScriptFailure {
            throw failure.preparationError(catalog: nil)
        }
        try cancellation.check()

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first { candidate in
            candidate.processIdentifier > 0 && !candidate.isTerminated &&
                candidate.bundleURL?.resolvingSymlinksInPath().path == application.path
        }
        guard let running else { throw CatalogError.automationPreflightFailed(OSStatus(procNotFound)) }
        let target = NSAppleEventDescriptor(processIdentifier: running.processIdentifier)
        guard let address = target.aeDesc else {
            throw CatalogError.automationPreflightFailed(OSStatus(errAEWrongDataType))
        }

        // A version probe can succeed without authorizing the other commands used here.
        try cancellation.check()
        let status = withExtendedLifetime(target) {
            AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, true)
        }
        try cancellation.check()
        switch status {
        case noErr:
            return
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent):
            throw CatalogError.automationDenied
        default:
            throw CatalogError.automationPreflightFailed(status)
        }
    }

    private nonisolated static func ensureAvailableCatalogPath(_ catalog: URL) throws {
        var existing = stat()
        guard lstat(catalog.path, &existing) != 0 else { throw CatalogError.catalogExists(catalog.lastPathComponent) }
        guard errno == ENOENT else { throw CatalogError.invalidFolder }
    }

    private nonisolated static func originalPaths(_ originals: [URL], requireAvailable: Bool) throws -> [String] {
        guard !originals.isEmpty else { throw CatalogError.emptySelection }
        let sourcePaths = try originals.map { original in
            let source = original.standardizedFileURL.resolvingSymlinksInPath()
            guard original.isFileURL, !requireAvailable ||
                    (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw CatalogError.invalidOriginal(original.lastPathComponent)
            }
            return source.path
        }
        guard Set(sourcePaths).count == sourcePaths.count else { throw CatalogError.duplicateOriginal }
        return sourcePaths
    }

    private nonisolated static func allImagesNames(in application: URL) -> [String] {
        let name = "All Images"
        guard let bundle = Bundle(url: application) else { return [name] }
        let names = bundle.localizations.compactMap { localization -> String? in
            guard let file = bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil,
                                        localization: localization),
                  let data = try? Data(contentsOf: file),
                  let strings = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            else { return nil }
            return strings[name]
        }
        return [name] + Set(names).subtracting([name]).sorted()
    }

    private nonisolated static func list(_ strings: [String]) -> NSAppleEventDescriptor {
        let descriptor = NSAppleEventDescriptor.list()
        for (index, string) in strings.enumerated() {
            descriptor.insert(NSAppleEventDescriptor(string: string), at: index + 1)
        }
        return descriptor
    }

    private nonisolated static func makeScript(application: URL) throws -> NSAppleScript {
        guard let script = NSAppleScript(source: scriptSource(application: application)) else {
            throw CatalogError.script("Couldn’t prepare the Capture One command.")
        }
        return script
    }

    private nonisolated static func execute(_ script: NSAppleScript, handler: String,
                                            with parameters: [NSAppleEventDescriptor],
                                            cancellation: CaptureOneScriptCancellation) throws -> NSAppleEventDescriptor {
        let arguments = NSAppleEventDescriptor.list()
        for (index, parameter) in parameters.enumerated() { arguments.insert(parameter, at: index + 1) }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
                                           eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: handler), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
        var errorInfo: NSDictionary?
        try cancellation.check()
        let result = script.executeAppleEvent(event, error: &errorInfo) as NSAppleEventDescriptor?
        if let errorInfo {
            throw ScriptFailure(code: errorInfo[NSAppleScript.errorNumber] as? Int,
                                message: errorInfo[NSAppleScript.errorMessage] as? String ??
                                    "Capture One returned an unknown error.")
        }
        guard let result else {
            throw ScriptFailure(code: nil, message: "Capture One returned no result.")
        }
        return result
    }

    private nonisolated static func verifyCatalog(_ catalog: URL, sourcePaths: [String], script: NSAppleScript,
                                                  collectionNames: [String], mayOpen: Bool,
                                                  cancellation: CaptureOneScriptCancellation) throws {
        let result: NSAppleEventDescriptor
        do {
            let path = NSAppleEventDescriptor(string: catalog.path)
            var document = try execute(script, handler: "findcatalog", with: [path], cancellation: cancellation)
            if (document.stringValue ?? "").isEmpty, mayOpen {
                _ = try execute(script, handler: "opencatalog", with: [path], cancellation: cancellation)
                document = try execute(script, handler: "findcatalog", with: [path], cancellation: cancellation)
            }
            guard let documentID = document.stringValue, !documentID.isEmpty else {
                throw pendingCatalog(catalog, detail: "The requested catalog is not open in Capture One.")
            }
            let id = NSAppleEventDescriptor(string: documentID)
            let collection = try execute(script, handler: "resolveallimages", with: [id, list(collectionNames)],
                                         cancellation: cancellation)
            guard let collectionID = collection.stringValue, !collectionID.isEmpty else {
                throw pendingCatalog(catalog, detail: "Capture One did not identify the catalog’s All Images collection.")
            }
            let target = [id, NSAppleEventDescriptor(string: collectionID)]
            if !mayOpen {
                let deadline = ContinuousClock.now + .seconds(20)
                while ContinuousClock.now < deadline {
                    let count = try execute(script, handler: "catalogimagecount", with: target,
                                            cancellation: cancellation)
                    if count.int32Value >= sourcePaths.count { break }
                    Thread.sleep(forTimeInterval: 0.75)
                }
            }
            result = try execute(script, handler: "catalogimagepaths", with: target, cancellation: cancellation)
        } catch let failure as ScriptFailure {
            throw pendingCatalog(catalog, detail: failure.isAutomationDenied ?
                CatalogError.automationDenied.localizedDescription : failure.message)
        }

        guard result.descriptorType == typeAEList else {
            throw pendingCatalog(catalog, detail: "Capture One returned no list of originals.")
        }
        let observedPaths = try (0..<result.numberOfItems).map { index in
            guard let path = result.atIndex(index + 1)?.stringValue, path.hasPrefix("/") else {
                throw pendingCatalog(catalog, detail: "Capture One returned an unreadable original path.")
            }
            return URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        let expected = Set(sourcePaths)
        let observed = Set(observedPaths)
        let unexpected = observedPaths.count - expected.intersection(observed).count
        if unexpected > 0 {
            throw CatalogError.importMismatch(unexpected: unexpected, catalog: catalog.path)
        }
        if observed != expected {
            throw pendingCatalog(catalog, detail: "Capture One lists \(observed.count) of \(sourcePaths.count) requested originals so far.")
        }
        guard catalogDatabaseExists(at: catalog) else {
            throw pendingCatalog(catalog, detail: "Frame Review could not locate the catalog database on disk.")
        }
    }

    private nonisolated static func pendingCreation(_ catalog: URL, detail: String) -> CaptureOneVerificationPending {
        CaptureOneVerificationPending(message: "Capture One may still be creating \(catalog.path). Check that location in Capture One before trying again. \(detail)")
    }

    private nonisolated static func pendingCatalog(_ catalog: URL, detail: String? = nil) -> CaptureOneVerificationPending {
        let detail = detail.map { " \($0)" } ?? " Capture One may still be importing."
        return CaptureOneVerificationPending(message: "The import at \(catalog.path) has not been verified.\(detail)")
    }

    private nonisolated static func existingCatalogPath(_ catalog: URL) -> String? {
        catalogDatabaseExists(at: catalog) ? catalog.path : nil
    }

    private nonisolated static func catalogDatabaseExists(at catalog: URL) -> Bool {
        let database = catalog.appendingPathComponent(catalog.deletingPathExtension().lastPathComponent + ".cocatalogdb")
        return (try? database.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private nonisolated static func scriptSource(application: URL) -> String {
        let appPath = application.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        on checkCaptureOne()
            with timeout of 20 seconds
                tell application "\(appPath)" to return version
            end timeout
        end checkCaptureOne

        on makeCatalog(parentPath, catalogName)
            with timeout of 30 seconds
                tell application "\(appPath)"
                    set newCatalog to make new document with properties {kind:catalog, name:catalogName, path:parentPath}
                    return id of newCatalog
                end tell
            end timeout
        end makeCatalog

        on configureCatalogImport(catalogID, expectedPath, collectionNames)
            with timeout of 30 seconds
                tell application "\(appPath)"
                    set targetCatalog to document id catalogID
                    if (kind of targetCatalog) is not catalog then error "Capture One did not create a catalog."
                    if not my matchesPath(targetCatalog, expectedPath) then error "Capture One created the catalog at a different location."
                    set allImages to my catalogWideCollection(targetCatalog, collectionNames)
                    if (count images of allImages) is not 0 then error "The new catalog is not empty."
                    tell import settings of targetCatalog
                        try
                            if exclude duplicates then set exclude duplicates to false
                        end try
                        try
                            if destination type is not current location then set destination type to current location
                            if backup then set backup to false
                            if eject card then set eject card to false
                            if erase after copy then set erase after copy to false
                        end try
                        if destination type is not current location or backup or eject card or erase after copy then ¬
                            error "Capture One could not confirm an in-place import. Choose Add to Catalog and disable backup in Capture One’s importer."
                    end tell
                end tell
            end timeout
            return true
        end configureCatalogImport

        on submitCatalogImport(catalogID, sourcePaths)
            with timeout of 30 seconds
                tell application "\(appPath)" to import document id catalogID source sourcePaths
            end timeout
            return true
        end submitCatalogImport

        on openCatalog(expectedPath)
            with timeout of 15 seconds
                tell application "\(appPath)" to open {POSIX file expectedPath}
            end timeout
            return true
        end openCatalog

        on resolveAllImages(catalogID, collectionNames)
            with timeout of 5 seconds
                tell application "\(appPath)"
                    set allImages to my catalogWideCollection(document id catalogID, collectionNames)
                    return id of allImages
                end tell
            end timeout
        end resolveAllImages

        on catalogImageCount(catalogID, collectionID)
            with timeout of 5 seconds
                tell application "\(appPath)" to return count images of collection id collectionID of document id catalogID
            end timeout
        end catalogImageCount

        on catalogImagePaths(catalogID, collectionID)
            with timeout of 5 seconds
                tell application "\(appPath)" to return path of every image of collection id collectionID of document id catalogID
            end timeout
        end catalogImagePaths

        on findCatalog(expectedPath)
            with timeout of 5 seconds
                tell application "\(appPath)"
                    repeat with candidate in documents
                        if kind of candidate is catalog and my matchesPath(candidate, expectedPath) then return id of candidate
                    end repeat
                end tell
            end timeout
            return ""
        end findCatalog

        on matchesPath(targetCatalog, expectedPath)
            with timeout of 5 seconds
                tell application "\(appPath)" to set actualPath to path of targetCatalog
            end timeout
            if class of actualPath is not text then set actualPath to POSIX path of actualPath
            considering case
                return actualPath is expectedPath or actualPath is (expectedPath & "/")
            end considering
        end matchesPath

        on catalogWideCollection(targetCatalog, collectionNames)
            with timeout of 5 seconds
                tell application "\(appPath)"
                    repeat with collectionName in collectionNames
                        set localizedName to contents of collectionName
                        if exists collection localizedName of targetCatalog then
                            set candidate to collection localizedName of targetCatalog
                            if user of candidate is false then return candidate
                        end if
                    end repeat
                end tell
            end timeout
            error "Capture One did not expose the catalog’s All Images collection."
        end catalogWideCollection
        """
    }

    private struct ScriptFailure: Error {
        let code: Int?
        let message: String

        var isAutomationDenied: Bool { code == -1743 || code == -1744 }

        func preparationError(catalog: String?) -> CatalogError {
            if isAutomationDenied { return .automationDenied }
            if code == -1712 { return .timedOut(catalog) }
            return .script(message, createdCatalog: catalog)
        }
    }

    private enum CatalogError: LocalizedError {
        case captureOneUnavailable, invalidName, invalidFolder, emptySelection, duplicateOriginal, automationDenied
        case automationPreflightFailed(OSStatus)
        case invalidOriginal(String), catalogExists(String), timedOut(String?)
        case script(String, createdCatalog: String? = nil), couldNotOpen(String, String)
        case importMismatch(unexpected: Int, catalog: String)

        var errorDescription: String? {
            switch self {
            case .captureOneUnavailable:
                "Capture One 16 or later is required to create a catalog."
            case .invalidName:
                "Enter a catalog name without slashes or colons."
            case .invalidFolder:
                "The catalog folder is unavailable."
            case .emptySelection:
                "Select at least one photo to create a Capture One catalog."
            case .duplicateOriginal:
                "The selection contains the same original photo more than once."
            case .automationDenied:
                "Allow Frame Review to control Capture One in System Settings → Privacy & Security → Automation."
            case .automationPreflightFailed(let status):
                "macOS could not check Automation access to Capture One (error \(status)). Open Capture One and check for any dialogs before trying again."
            case .invalidOriginal(let name):
                "The original photo \(name) is unavailable."
            case .catalogExists(let name):
                "\(name) already exists. Choose a different catalog name."
            case .timedOut(let catalog):
                if let catalog {
                    "Capture One stopped responding. Check \(catalog) before trying again."
                } else {
                    "Capture One did not respond. Check for a macOS Automation prompt or an open dialog in Capture One."
                }
            case .script(let message, let catalog):
                catalog.map { "\(message) Capture One created \($0)." } ?? message
            case .couldNotOpen(let catalog, let message):
                "Capture One created and verified \(catalog), but it could not be brought to the front. \(message)"
            case .importMismatch(let unexpected, let catalog):
                "Capture One lists \(unexpected) unexpected or duplicate originals. Review \(catalog) in Capture One."
            }
        }
    }
}
