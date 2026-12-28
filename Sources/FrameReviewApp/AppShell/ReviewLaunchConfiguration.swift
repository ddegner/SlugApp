import AppKit
#if FRAME_REVIEW_UI_TEST_HOST
import FrameReviewCore
#endif

/// Test-host isolation is compiled out of the shipping application.
@MainActor
struct ReviewLaunchConfiguration {
    let defaults: UserDefaults
    let supportDirectory: URL?

    #if FRAME_REVIEW_UI_TEST_HOST
    nonisolated static let sessionDirectory: URL = {
        let environment = ProcessInfo.processInfo.environment
        let session = environment["FRAME_REVIEW_UI_SESSION"].flatMap(UUID.init(uuidString:)) ?? UUID()
        var parent = FileManager.default.temporaryDirectory
        if let run = environment["SLUG_UI_RUN"].flatMap(UUID.init(uuidString:)) {
            parent.append(path: "Slug-UI-\(run)", directoryHint: .isDirectory)
        }
        let directory = parent.appending(path: "FrameReview-UI-\(session)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            fatalError("Could not prepare the UI test session: \(error)")
        }
        // Relaunch tests share this directory until their final launch.
        if environment["SLUG_UI_RELAUNCH"] != "YES" {
            atexit_b { try? FileManager.default.removeItem(at: directory) }
        }
        return directory
    }()
    #endif

    static let current: Self = {
        #if FRAME_REVIEW_UI_TEST_HOST
        let defaults = UserDefaults(suiteName: sessionDirectory.appending(path: "Preferences").path)!
        let environment = ProcessInfo.processInfo.environment
        if let appearance = environment["FRAME_REVIEW_UI_APPEARANCE"] {
            NSApplication.shared.appearance = NSAppearance(named: NSAppearance.Name(appearance))
        }
        let requested = environment["FRAME_REVIEW_UI_METADATA_MODE"].flatMap(MetadataWritePolicy.init(rawValue:))
        if let policy = requested ?? (environment["FRAME_REVIEW_UI_SIDECAR"] == "YES" ? .sidecar : nil) {
            var preferences = ReviewPreferences()
            preferences.metadataWriteMode = policy
            defaults.set(try? JSONEncoder().encode(preferences), forKey: "reviewPreferences")
        }
        ReviewUITestInputRecorder.start()
        if ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_FOLDERS"] == "YES" {
            defaults.set(true, forKey: "reviewPreviewShowsFolders")
        }
        let support = sessionDirectory.appending(path: "Support", directoryHint: .isDirectory)
        return Self(defaults: defaults, supportDirectory: support)
        #else
        return Self(defaults: .standard, supportDirectory: nil)
        #endif
    }()
}

#if FRAME_REVIEW_UI_TEST_HOST
@MainActor
enum ReviewUITestInputRecorder {
    private static var monitor: Any?
    private static var file: FileHandle?
    private static let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_INPUT_LOG"]

    static func start() {
        guard path != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) { event in
            record(event)
            return event
        }
    }

    private static let saveLog = ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_SAVE_LOG"]

    static func didFinishSave(_ name: String, mode: MetadataWritePolicy, verified: Bool) {
        guard let saveLog else { return }
        let time = DispatchTime.now().uptimeNanoseconds
        let row: [String: Any] = ["file": name, "mode": mode.rawValue, "verified": verified, "finishedNS": time]
        guard var data = try? JSONSerialization.data(withJSONObject: row),
              let output = try? FileHandle(forWritingTo: URL(filePath: saveLog)) else { return }
        defer { try? output.close() }
        data.append(0x0A)
        _ = try? output.seekToEnd()
        try? output.write(contentsOf: data)
    }

    private static var recent: [String] = []

    /// Count native receipt before any adapter consumes the event. Local monitor order is unspecified.
    static func record(_ event: NSEvent) {
        guard let path else { return }
        let key = event.type == .keyDown ? String(event.keyCode) : ""
        let identity = "\(event.timestamp):\(event.type.rawValue):\(key)"
        guard !recent.contains(identity) else { return }
        recent.append(identity)
        if recent.count > 64 { recent.removeFirst() }
        let record = ["type": String(event.type.rawValue), "key": event.type == .keyDown ? String(event.keyCode) : "",
                      "repeat": event.type == .keyDown ? String(event.isARepeat) : "false", "time": String(event.timestamp)]
        // The folder's sandbox grant may arrive after launch; open the receipt stream lazily.
        if file == nil {
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
            file = try? FileHandle(forWritingTo: URL(filePath: path))
            _ = try? file?.seekToEnd()
        }
        if var data = try? JSONSerialization.data(withJSONObject: record) {
            data.append(0x0A)
            try? file?.write(contentsOf: data)
        }
    }
}
#endif

