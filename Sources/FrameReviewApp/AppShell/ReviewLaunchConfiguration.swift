import AppKit

/// Test-host isolation is compiled out of the shipping application.
@MainActor
struct ReviewLaunchConfiguration {
    let defaults: UserDefaults
    let supportDirectory: URL?

    static let current: Self = {
        #if FRAME_REVIEW_UI_TEST_HOST
        let supplied = ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_SESSION"]
        let session = supplied.flatMap(UUID.init(uuidString:)) ?? UUID()
        let name = "com.degner.framereview.uitesthost." + session.uuidString
        let defaults = UserDefaults(suiteName: name) ?? .standard
        if ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_SIDECAR"] == "YES" {
            var preferences = ReviewPreferences()
            preferences.metadataWriteMode = .sidecar
            defaults.set(try? JSONEncoder().encode(preferences), forKey: "reviewPreferences")
        }
        ReviewUITestInputRecorder.start()
        if ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_FOLDERS"] == "YES" {
            defaults.set(true, forKey: "reviewPreviewShowsFolders")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "FrameReviewUITests/" + session.uuidString, directoryHint: .isDirectory)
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

