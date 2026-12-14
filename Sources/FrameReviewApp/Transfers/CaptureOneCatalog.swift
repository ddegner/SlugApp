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
    private nonisolated static let scriptQueue = DispatchQueue(label: "com.degner.framereview.capture-one", qos: .userInitiated)

    static func create(name: String, in folder: URL, originals: [URL]) async throws -> URL {
        try await create(name: name, in: folder, originals: originals, beforeStage: nil)
    }

    static func create(
        name: String,
        in folder: URL,
        originals: [URL],
        beforeStage: (@Sendable (CaptureOneSubmissionStage) async throws -> Void)?
    ) async throws -> URL {
        let application: URL
        let destination: URL
        let sourcePaths: [String]
        let processIdentifier: pid_t
        do {
            (destination, sourcePaths) = try await onScriptQueue { _ in
                let catalog = try newCatalogURL(in: folder, name: name)
                try ensureAvailableCatalogPath(catalog)
                return (catalog, try originalPaths(originals, requireAvailable: true))
            }
            application = try installedApplication()
            processIdentifier = try await launchApplication(at: application)
            try await onScriptQueue { cancellation in
                let script = try authorizedScript(application: application, processIdentifier: processIdentifier,
                                                  cancellation: cancellation)
                try ensureAvailableCatalogPath(destination)
                try checkOpenCatalogNames(destination, script: script, cancellation: cancellation)
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            throw CaptureOneHandoffNotStarted(detail: error.localizedDescription)
        }
        if let beforeStage {
            try await beforeStage(.creatingCatalog)
        }
        let (documentID, collectionID) = try await onScriptQueue { cancellation in
            try makeAndConfigureCatalog(destination, application: application, cancellation: cancellation)
        }
        if let beforeStage {
            try await beforeStage(.importSubmitted)
        }
        try await onScriptQueue { cancellation in
            let script = try makeScript(application: application)
            let target = [NSAppleEventDescriptor(string: documentID), NSAppleEventDescriptor(string: collectionID)]
            try submitImport(documentID, sourcePaths: sourcePaths, catalog: destination, script: script,
                             createdCatalog: existingCatalogPath(destination), cancellation: cancellation)
            try verifyAfterImport(destination, sourcePaths: sourcePaths, allowOtherImages: false,
                                  minimumCount: sourcePaths.count, target: target, script: script,
                                  cancellation: cancellation)
        }
        try Task.checkCancellation()
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            _ = try await NSWorkspace.shared.open([destination], withApplicationAt: application,
                                                  configuration: configuration)
        } catch {
            throw CatalogError.couldNotOpen(destination.path, error.localizedDescription)
        }
        return destination
    }

    static func add(to catalog: URL, originals: [URL]) async throws -> URL {
        try await add(to: catalog, originals: originals, beforeStage: nil)
    }

    static func add(
        to catalog: URL,
        originals: [URL],
        beforeStage: (@Sendable (CaptureOneSubmissionStage) async throws -> Void)?
    ) async throws -> URL {
        let application: URL
        let destination: URL
        let sourcePaths: [String]
        let processIdentifier: pid_t
        let prepared: (documentID: String, collectionID: String, observedCount: Int, missing: [String])?
        do {
            (destination, sourcePaths) = try await onScriptQueue { _ in
                (try existingCatalogURL(catalog), try originalPaths(originals, requireAvailable: true))
            }
            application = try installedApplication()
            processIdentifier = try await launchApplication(at: application)
            prepared = try await onScriptQueue { cancellation in
                do {
                    return try prepareAddToCatalog(destination, sourcePaths: sourcePaths, application: application,
                                                   processIdentifier: processIdentifier, cancellation: cancellation)
                } catch let error as CancellationError {
                    throw error
                } catch let error as CaptureOneVerificationPending {
                    throw error
                } catch let failure as ScriptFailure {
                    throw CaptureOneHandoffNotStarted(detail: failure.preparationError().localizedDescription)
                }
            }
        } catch let error as CancellationError {
            throw error
        } catch let error as CaptureOneVerificationPending {
            throw error
        } catch let error as CaptureOneHandoffNotStarted {
            throw error
        } catch {
            throw CaptureOneHandoffNotStarted(detail: error.localizedDescription)
        }
        guard let prepared else { return destination }
        if let beforeStage {
            try await beforeStage(.importSubmitted)
        }
        return try await onScriptQueue { cancellation in
            let script = try makeScript(application: application)
            let target = [
                NSAppleEventDescriptor(string: prepared.documentID),
                NSAppleEventDescriptor(string: prepared.collectionID),
            ]
            try submitImport(prepared.documentID, sourcePaths: prepared.missing, catalog: destination, script: script,
                             createdCatalog: nil, cancellation: cancellation)
            try verifyAfterImport(destination, sourcePaths: sourcePaths, allowOtherImages: true,
                                  minimumCount: prepared.observedCount + prepared.missing.count,
                                  target: target, script: script, cancellation: cancellation)
            return destination
        }
    }

    static func check(catalog: URL, originals: [URL], allowOtherImages: Bool = false) async throws -> URL {
        let application = try installedApplication()
        let destination = try await onScriptQueue { _ in
            do { return try existingCatalogURL(catalog) }
            catch CatalogError.catalogUnavailable {
                throw pendingCatalog(catalog, detail: "Frame Review could not locate the catalog database on disk.")
            }
        }
        let processIdentifier = try await launchApplication(at: application)
        return try await onScriptQueue { cancellation in
            let sourcePaths = try originalPaths(originals, requireAvailable: false)
            let script = try authorizedScript(application: application, processIdentifier: processIdentifier,
                                              cancellation: cancellation)
            do {
                let documentID = try findCatalog(destination, script: script, cancellation: cancellation)
                let target = try allImagesTarget(documentID, application: application, catalog: destination,
                                                 script: script, cancellation: cancellation)
                let observed = try catalogImagePaths(destination, target: target, script: script, cancellation: cancellation)
                try verifyCatalog(destination, sourcePaths: sourcePaths, observed: observed, allowOtherImages: allowOtherImages)
            } catch let failure as ScriptFailure {
                throw pendingCatalog(destination, detail: failure.preparationError().localizedDescription)
            } catch CatalogError.catalogIdentityMismatch {
                throw pendingCatalog(destination, detail: "Capture One did not identify the requested catalog.")
            }
            return destination
        }
    }

    private static func launchApplication(at application: URL) async throws -> pid_t {
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.allowsRunningApplicationSubstitution = false
        let running: NSRunningApplication
        do {
            running = try await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
        } catch {
            throw CatalogError.couldNotLaunch(error.localizedDescription)
        }
        try Task.checkCancellation()
        guard running.bundleIdentifier == bundleIdentifier, running.processIdentifier > 0, !running.isTerminated,
              running.bundleURL?.resolvingSymlinksInPath().path == application.path else {
            throw CatalogError.captureOneNotReady
        }
        // NSWorkspace can return while Capture One is still opening its launch window.
        // Wait for launch to finish before the first document or import event.
        let deadline = ContinuousClock.now + .seconds(45)
        while !running.isFinishedLaunching {
            guard !running.isTerminated, ContinuousClock.now < deadline else { throw CatalogError.captureOneNotReady }
            try await Task.sleep(for: .milliseconds(100))
        }
        return running.processIdentifier
    }

    /// Apple events can outlive their AppleScript timeout while Capture One is launching.
    /// Expire the wait once, keep the receipt pending and prevent any later submission.
    nonisolated static func waitForAutomation<T: Sendable>(
        timeout: DispatchTimeInterval = .seconds(75), expire: @escaping @Sendable () -> Void,
        submit: @escaping @Sendable (@escaping @Sendable (Result<T, any Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let pending = Mutex<CheckedContinuation<T, any Error>?>(continuation)
            let finish: @Sendable (Result<T, any Error>) -> Void = { result in
                pending.withLock { value in
                    let once = value
                    value = nil
                    return once
                }?.resume(with: result)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                let waiter = pending.withLock { value in
                    let once = value
                    value = nil
                    return once
                }
                if let waiter {
                    expire()
                    waiter.resume(throwing: CaptureOneVerificationPending(
                        message: "Capture One did not respond. The operation could not be confirmed."
                    ))
                }
            }
            submit(finish)
        }
    }

    private static func onScriptQueue<T: Sendable>(
        _ work: @escaping @Sendable (CaptureOneScriptCancellation) throws -> T
    ) async throws -> T {
        let cancellation = CaptureOneScriptCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await waitForAutomation(expire: { cancellation.cancel() }) { finish in
                scriptQueue.async {
                    finish(Result {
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

    private nonisolated static func newCatalogURL(in folder: URL, name: String) throws -> URL {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\0")) == nil
        else { throw CatalogError.invalidName }

        let baseFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard folder.isFileURL, (try? baseFolder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CatalogError.invalidFolder
        }
        return baseFolder.appendingPathComponent(name + ".cocatalog", isDirectory: true)
    }

    private nonisolated static func existingCatalogURL(_ catalog: URL) throws -> URL {
        guard catalog.isFileURL, catalog.pathExtension.caseInsensitiveCompare("cocatalog") == .orderedSame else {
            throw CatalogError.invalidFolder
        }
        guard catalogDatabaseExists(at: catalog) else { throw CatalogError.catalogUnavailable(catalog.path) }
        return catalog.standardizedFileURL.resolvingSymlinksInPath()
    }

    private nonisolated static func makeAndConfigureCatalog(
        _ catalog: URL,
        application: URL,
        cancellation: CaptureOneScriptCancellation
    ) throws -> (documentID: String, collectionID: String) {
        let script = try makeScript(application: application)
        do {
            try ensureAvailableCatalogPath(catalog)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw CaptureOneHandoffNotStarted(detail: error.localizedDescription)
        }
        let documentID: String
        do {
            let created = try execute(script, handler: "makecatalog", with: [
                NSAppleEventDescriptor(string: catalog.deletingLastPathComponent().path),
                NSAppleEventDescriptor(string: catalog.deletingPathExtension().lastPathComponent)
            ], cancellation: cancellation)
            guard let id = created.stringValue, !id.isEmpty else {
                throw pendingCreation(catalog, detail: "Capture One did not identify the new catalog.")
            }
            documentID = id
        } catch let failure as ScriptFailure {
            if failure.outcomeUnknown { throw pendingCreation(catalog, detail: failure.message) }
            if isDefinitelyAbsent(catalog) {
                throw CaptureOneHandoffNotStarted(detail: failure.preparationError().localizedDescription)
            }
            throw failure.preparationError(createdCatalog: existingCatalogPath(catalog))
        }

        do {
            try confirmCatalog(catalog, documentID: documentID, script: script, cancellation: cancellation)
            let target = try allImagesTarget(documentID, application: application, catalog: catalog, script: script,
                                             cancellation: cancellation)
            let count = try execute(script, handler: "catalogimagecount", with: target, cancellation: cancellation)
            guard count.int32Value == 0 else { throw CatalogError.newCatalogNotEmpty(catalog.path) }
            try configureImport(documentID, allowDuplicateCandidates: true, script: script, cancellation: cancellation)
            guard let collectionID = target[1].stringValue else {
                throw CatalogError.script("Capture One did not identify the All Images collection in \(catalog.path).")
            }
            return (documentID, collectionID)
        } catch let failure as ScriptFailure {
            let detail = failure.preparationError(createdCatalog: existingCatalogPath(catalog)).localizedDescription
            throw CaptureOneImportNotSubmitted(detail: detail)
        } catch let error as CatalogError {
            throw CaptureOneImportNotSubmitted(detail: error.localizedDescription)
        }
    }

    private nonisolated static func prepareAddToCatalog(
        _ catalog: URL,
        sourcePaths: [String],
        application: URL,
        processIdentifier: pid_t,
        cancellation: CaptureOneScriptCancellation
    ) throws -> (documentID: String, collectionID: String, observedCount: Int, missing: [String])? {
        let script = try authorizedScript(application: application, processIdentifier: processIdentifier,
                                          cancellation: cancellation)
        let documentID = try findCatalog(catalog, script: script, cancellation: cancellation)
        let target = try allImagesTarget(documentID, application: application, catalog: catalog, script: script,
                                         cancellation: cancellation)
        let observed = try catalogImagePaths(catalog, target: target, script: script, cancellation: cancellation)
        let alreadyReferenced = Set(observed)
        let missing = sourcePaths.filter { !alreadyReferenced.contains($0) }
        if missing.isEmpty {
            try verifyCatalog(catalog, sourcePaths: sourcePaths, observed: observed, allowOtherImages: true)
            return nil
        }
        try confirmCatalog(catalog, documentID: documentID, script: script, cancellation: cancellation)
        try configureImport(documentID, allowDuplicateCandidates: false, script: script, cancellation: cancellation)
        guard let collectionID = target[1].stringValue else {
            throw CatalogError.script("Capture One did not identify the All Images collection in \(catalog.path).")
        }
        return (documentID, collectionID, observed.count, missing)
    }

    private nonisolated static func authorizedScript(application: URL, processIdentifier: pid_t,
                                                     cancellation: CaptureOneScriptCancellation) throws -> NSAppleScript {
        try checkAutomationPermission(processIdentifier: processIdentifier, cancellation: cancellation)
        return try makeScript(application: application)
    }

    private nonisolated static func checkAutomationPermission(processIdentifier: pid_t,
                                                               cancellation: CaptureOneScriptCancellation) throws {
        try cancellation.check()
        let target = NSAppleEventDescriptor(processIdentifier: processIdentifier)
        guard let address = target.aeDesc else {
            throw CatalogError.automationPreflightFailed(OSStatus(errAEWrongDataType))
        }

        // Capture One can take a moment to register for Apple events after launch.
        let deadline = ContinuousClock.now + .seconds(5)
        var status: OSStatus
        repeat {
            try cancellation.check()
            status = withExtendedLifetime(target) {
                AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, true)
            }
            if status != OSStatus(procNotFound) || ContinuousClock.now >= deadline { break }
            Thread.sleep(forTimeInterval: 0.25)
        } while true
        try cancellation.check()
        switch status {
        case noErr:
            return
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent):
            throw CatalogError.automationDenied
        case OSStatus(procNotFound):
            throw CatalogError.captureOneNotReady
        default:
            throw CatalogError.automationPreflightFailed(status)
        }
    }

    private nonisolated static func ensureAvailableCatalogPath(_ catalog: URL) throws {
        var existing = stat()
        guard lstat(catalog.path, &existing) != 0 else { throw CatalogError.catalogExists(catalog.lastPathComponent) }
        guard errno == ENOENT else { throw CatalogError.invalidFolder }
    }

    private nonisolated static func isDefinitelyAbsent(_ catalog: URL) -> Bool {
        var existing = stat()
        return lstat(catalog.path, &existing) != 0 && errno == ENOENT
    }

    private nonisolated static func originalPaths(_ originals: [URL], requireAvailable: Bool) throws -> [String] {
        guard !originals.isEmpty else { throw CatalogError.emptySelection }
        let sourcePaths = try originals.map { original in
            let source = URL(filePath: canonicalPath(original))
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

    private nonisolated static func confirmCatalog(_ catalog: URL, documentID: String, script: NSAppleScript,
                                                   cancellation: CaptureOneScriptCancellation) throws {
        let record = try execute(script, handler: "catalogidentity", with: [NSAppleEventDescriptor(string: documentID)],
                                 cancellation: cancellation)
        guard matchingDocumentID(record, catalog: catalog) == documentID else {
            throw CatalogError.catalogIdentityMismatch(catalog.path)
        }
    }

    /// Capture One can report the first document's ID for two open catalogs
    /// with the same name. Detect the collision before creating a second package.
    private nonisolated static func checkOpenCatalogNames(_ catalog: URL, script: NSAppleScript,
                                                           cancellation: CaptureOneScriptCancellation) throws {
        let documents: NSAppleEventDescriptor
        do {
            documents = try execute(script, handler: "catalogdocuments", with: [], cancellation: cancellation)
        } catch let failure as ScriptFailure {
            throw failure.preparationError()
        }
        guard documents.descriptorType == typeAEList else { throw CatalogError.catalogIdentityMismatch(catalog.path) }
        for index in 0..<documents.numberOfItems {
            guard let record = documents.atIndex(index + 1), let location = catalogLocation(record) else { continue }
            var url = URL(filePath: location)
            if url.pathExtension.lowercased() == "cocatalogdb" { url.deleteLastPathComponent() }
            if url.lastPathComponent == catalog.lastPathComponent {
                throw CatalogError.script("Close \(url.path) in Capture One before creating a catalog with the same name.")
            }
        }
    }

    private nonisolated static func catalogLocation(_ record: NSAppleEventDescriptor) -> String? {
        guard record.descriptorType == typeAEList, let id = record.atIndex(1)?.stringValue, !id.isEmpty else { return nil }
        return id.hasPrefix("/") ? id : record.atIndex(2)?.stringValue
    }

    private nonisolated static func findCatalog(_ catalog: URL, script: NSAppleScript,
                                                cancellation: CaptureOneScriptCancellation) throws -> String {
        func openDocumentID() throws -> String? {
            let documents = try execute(script, handler: "catalogdocuments", with: [], cancellation: cancellation)
            guard documents.descriptorType == typeAEList else { throw CatalogError.catalogIdentityMismatch(catalog.path) }
            for index in 0..<documents.numberOfItems {
                if let record = documents.atIndex(index + 1), let id = matchingDocumentID(record, catalog: catalog) {
                    return id
                }
            }
            return nil
        }

        if let id = try openDocumentID() { return id }
        _ = try execute(script, handler: "opencatalog", with: [NSAppleEventDescriptor(string: catalog.path)],
                        cancellation: cancellation)
        guard let id = try openDocumentID() else { throw CatalogError.catalogIdentityMismatch(catalog.path) }
        return id
    }

    private nonisolated static func matchingDocumentID(_ record: NSAppleEventDescriptor, catalog: URL) -> String? {
        guard let location = catalogLocation(record), matchesCatalogLocation(location, catalog: catalog) else { return nil }
        return record.atIndex(1)?.stringValue
    }

    nonisolated static func matchesCatalogLocation(_ location: String, catalog: URL) -> Bool {
        guard location.hasPrefix("/") else { return false }
        let reported = canonicalPath(URL(filePath: location))
        return reported == canonicalPath(catalog) || reported == catalogDatabaseURL(in: catalog).map(canonicalPath)
    }

    nonisolated static func canonicalPath(_ file: URL) -> String {
        if let resolved = realpath(file.path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return file.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private nonisolated static func allImagesTarget(_ documentID: String, application: URL, catalog: URL,
                                                     script: NSAppleScript, cancellation: CaptureOneScriptCancellation) throws
        -> [NSAppleEventDescriptor] {
        let id = NSAppleEventDescriptor(string: documentID)
        let collection = try execute(script, handler: "resolveallimages", with: [id, list(allImagesNames(in: application))],
                                     cancellation: cancellation)
        guard let collectionID = collection.stringValue, !collectionID.isEmpty else {
            throw CatalogError.script("Capture One did not identify the All Images collection in \(catalog.path).")
        }
        return [id, NSAppleEventDescriptor(string: collectionID)]
    }

    private nonisolated static func configureImport(_ documentID: String, allowDuplicateCandidates: Bool, script: NSAppleScript,
                                                    cancellation: CaptureOneScriptCancellation) throws {
        _ = try execute(script, handler: "configurecatalogimport", with: [
            NSAppleEventDescriptor(string: documentID), NSAppleEventDescriptor(boolean: allowDuplicateCandidates)
        ], cancellation: cancellation)
    }

    private nonisolated static func submitImport(_ documentID: String, sourcePaths: [String], catalog: URL,
                                                 script: NSAppleScript, createdCatalog: String?,
                                                 cancellation: CaptureOneScriptCancellation) throws {
        do {
            _ = try execute(script, handler: "submitcatalogimport", with: [
                NSAppleEventDescriptor(string: documentID), list(sourcePaths)
            ], cancellation: cancellation)
        } catch let failure as ScriptFailure {
            // Capture One can start the import even if its Apple event reply is lost.
            if failure.outcomeUnknown { throw pendingCatalog(catalog) }
            throw failure.preparationError(createdCatalog: createdCatalog)
        }
    }

    private nonisolated static func catalogImagePaths(_ catalog: URL, target: [NSAppleEventDescriptor], script: NSAppleScript,
                                                      cancellation: CaptureOneScriptCancellation) throws -> [String] {
        let result = try execute(script, handler: "catalogimagepaths", with: target, cancellation: cancellation)

        guard result.descriptorType == typeAEList else {
            throw pendingCatalog(catalog, detail: "Capture One returned no list of originals.")
        }
        return try (0..<result.numberOfItems).map { index in
            guard let path = result.atIndex(index + 1)?.stringValue, path.hasPrefix("/") else {
                throw pendingCatalog(catalog, detail: "Capture One returned an unreadable original path.")
            }
            return canonicalPath(URL(filePath: path))
        }
    }

    private nonisolated static func verifyAfterImport(_ catalog: URL, sourcePaths: [String], allowOtherImages: Bool,
                                                      minimumCount: Int, target: [NSAppleEventDescriptor],
                                                      script: NSAppleScript,
                                                      cancellation: CaptureOneScriptCancellation) throws {
        do {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                let count = try execute(script, handler: "catalogimagecount", with: target, cancellation: cancellation)
                if count.int32Value >= minimumCount { break }
                Thread.sleep(forTimeInterval: 0.75)
            }
            let observed = try catalogImagePaths(catalog, target: target, script: script, cancellation: cancellation)
            try verifyCatalog(catalog, sourcePaths: sourcePaths, observed: observed, allowOtherImages: allowOtherImages)
        } catch let failure as ScriptFailure {
            throw pendingCatalog(catalog, detail: failure.preparationError().localizedDescription)
        }
    }

    nonisolated static func verifyCatalog(_ catalog: URL, sourcePaths: [String], observed: [String],
                                          allowOtherImages: Bool) throws {
        let matches = Set(sourcePaths).intersection(observed)
        if !allowOtherImages, observed.count > matches.count {
            throw CatalogError.importMismatch(unexpected: observed.count - matches.count, catalog: catalog.path)
        }
        if matches.count != sourcePaths.count {
            throw pendingCatalog(catalog, detail: "Capture One lists \(matches.count) of \(sourcePaths.count) requested originals so far.")
        }
        guard catalogDatabaseExists(at: catalog) else {
            throw pendingCatalog(catalog, detail: "Frame Review could not locate the catalog database on disk.")
        }
    }

    private nonisolated static func pendingCreation(_ catalog: URL, detail: String) -> CaptureOneVerificationPending {
        CaptureOneVerificationPending(message: "Capture One may still be creating \(catalog.path). \(detail)")
    }

    private nonisolated static func pendingCatalog(_ catalog: URL, detail: String? = nil) -> CaptureOneVerificationPending {
        let detail = detail.map { " \($0)" } ?? " Capture One may still be importing."
        return CaptureOneVerificationPending(message: "The import at \(catalog.path) has not been verified.\(detail)")
    }

    private nonisolated static func existingCatalogPath(_ catalog: URL) -> String? {
        catalogDatabaseExists(at: catalog) ? catalog.path : nil
    }

    nonisolated static func catalogDatabaseExists(at catalog: URL) -> Bool {
        catalogDatabaseURL(in: catalog) != nil
    }

    private nonisolated static func catalogDatabaseURL(in catalog: URL) -> URL? {
        guard catalog.isFileURL, catalog.pathExtension.caseInsensitiveCompare("cocatalog") == .orderedSame,
              let package = try? catalog.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              package.isDirectory == true, package.isSymbolicLink == false else { return nil }
        let preferred = catalog.appendingPathComponent(catalog.deletingPathExtension().lastPathComponent + ".cocatalogdb")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        if let file = try? preferred.resourceValues(forKeys: keys) {
            return file.isRegularFile == true && file.isSymbolicLink == false ? preferred : nil
        }

        // Capture One can reopen an outer package that was renamed in Finder.
        guard let contents = try? FileManager.default.contentsOfDirectory(at: catalog,
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return nil }
        let databases = contents.filter { $0.pathExtension.caseInsensitiveCompare("cocatalogdb") == .orderedSame }
        guard databases.count == 1, let database = databases.first,
              let file = try? database.resourceValues(forKeys: keys), file.isRegularFile == true,
              file.isSymbolicLink == false else { return nil }
        return database
    }

    private nonisolated static func scriptSource(application: URL) -> String {
        let appPath = application.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        on makeCatalog(parentPath, catalogName)
            with timeout of 30 seconds
                tell application "\(appPath)"
                    set newCatalog to make new document with properties {kind:catalog, name:catalogName, path:parentPath}
                    return id of newCatalog
                end tell
            end timeout
        end makeCatalog

        on configureCatalogImport(catalogID, allowDuplicateCandidates)
            with timeout of 30 seconds
                tell application "\(appPath)"
                    set targetCatalog to document id catalogID
                    tell import settings of targetCatalog
                        if allowDuplicateCandidates then
                            try
                                if exclude duplicates then set exclude duplicates to false
                            end try
                        end if
                        try
                            if destination type is not current location then set destination type to current location
                            if backup then set backup to false
                            if eject card then set eject card to false
                            if erase after copy then set erase after copy to false
                        end try
                    end tell
                    my verifyInPlace(targetCatalog)
                end tell
            end timeout
            return true
        end configureCatalogImport

        on submitCatalogImport(catalogID, sourcePaths)
            with timeout of 30 seconds
                tell application "\(appPath)"
                    set targetCatalog to document id catalogID
                    my verifyInPlace(targetCatalog)
                    import targetCatalog source sourcePaths
                end tell
            end timeout
            return true
        end submitCatalogImport

        on verifyInPlace(targetCatalog)
            tell application "\(appPath)"
                tell import settings of targetCatalog
                    if destination type is not current location or backup or eject card or erase after copy then ¬
                        error "Capture One could not confirm an in-place import. Choose Add to Catalog and disable backup in Capture One’s importer."
                end tell
            end tell
        end verifyInPlace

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

        on catalogDocuments()
            with timeout of 5 seconds
                tell application "\(appPath)"
                    set catalogRecords to {}
                    repeat with candidate in documents
                        if kind of candidate is catalog then set end of catalogRecords to my catalogRecord(contents of candidate)
                    end repeat
                    return catalogRecords
                end tell
            end timeout
        end catalogDocuments

        on catalogIdentity(catalogID)
            with timeout of 5 seconds
                tell application "\(appPath)"
                    set targetCatalog to document id catalogID
                    if kind of targetCatalog is not catalog then return {}
                    return my catalogRecord(targetCatalog)
                end tell
            end timeout
        end catalogIdentity

        on catalogRecord(targetCatalog)
            tell application "\(appPath)" to set documentID to id of targetCatalog
            if documentID begins with "/" then return {documentID, ""}
            try
                with timeout of 5 seconds
                    tell application "\(appPath)" to set actualPath to path of targetCatalog
                end timeout
                if class of actualPath is not text then set actualPath to POSIX path of actualPath
                return {documentID, actualPath}
            on error
                return {documentID, ""}
            end try
        end catalogRecord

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
        var outcomeUnknown: Bool { code == -1712 || code == -600 || code == -609 || code == nil }

        func preparationError(createdCatalog: String? = nil) -> CatalogError {
            if isAutomationDenied { return .automationDenied }
            if code == -1712 { return .timedOut(createdCatalog) }
            return .script(message, createdCatalog: createdCatalog)
        }
    }

    private enum CatalogError: LocalizedError {
        case captureOneUnavailable, invalidName, invalidFolder, emptySelection, duplicateOriginal, automationDenied
        case captureOneNotReady, couldNotLaunch(String)
        case automationPreflightFailed(OSStatus)
        case invalidOriginal(String), catalogExists(String), timedOut(String?)
        case catalogUnavailable(String), catalogIdentityMismatch(String), newCatalogNotEmpty(String)
        case script(String, createdCatalog: String? = nil), couldNotOpen(String, String)
        case importMismatch(unexpected: Int, catalog: String)

        var errorDescription: String? {
            switch self {
            case .captureOneUnavailable:
                "Capture One 16 or later is required for catalog handoffs."
            case .captureOneNotReady:
                "Capture One did not become ready for Automation. Open Capture One and respond to any dialogs before trying again."
            case .couldNotLaunch(let message):
                "Frame Review could not open Capture One. \(message)"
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
            case .catalogUnavailable(let path):
                "Frame Review could not find a Capture One catalog database at \(path)."
            case .catalogIdentityMismatch(let path):
                "Capture One could not confirm that it opened the catalog at \(path). Another open catalog may have the same name."
            case .newCatalogNotEmpty(let path):
                "The new catalog at \(path) already contains images."
            case .timedOut(let catalog):
                if let catalog {
                    "Capture One stopped responding. The result at \(catalog) is unknown."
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
