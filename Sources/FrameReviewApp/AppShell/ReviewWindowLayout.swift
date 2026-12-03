import AppKit
import SwiftUI

struct ReviewLayoutCommands {
    let panelsAreHidden: Bool
    let togglePanels: (() -> Void)?
    let resetLayout: () -> Void
}

extension FocusedValues {
    @Entry var reviewLayoutCommands: ReviewLayoutCommands?
    @Entry var previewFilmstripPosition: Binding<FilmstripPosition>?
}

struct PreviewWindowFrameRegistration: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> RegistrationView {
        let view = RegistrationView()
        view.workspace = workspace
        return view
    }

    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        private var autosave: PreviewWindowFrameAutosave?
        private weak var configuredWindow: NSWindow?
        weak var workspace: Workspace?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, configuredWindow !== window else { return }
            // SwiftUI supplies initial placement as it creates the window.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, configuredWindow !== window else { return }
                configuredWindow = window
                let preferred = workspace?.contactSheetWindow?.screen ?? NSScreen.main
                let visibleFrames = [preferred].compactMap { $0?.visibleFrame }
                    + NSScreen.screens.filter { $0 != preferred }.map(\.visibleFrame)
                if autosave == nil {
                    autosave = PreviewWindowFrameAutosave(name: "Frame Review Preview", defaults: workspace?.defaults ?? .standard)
                }
                autosave?.attach(window, visibleFrames: visibleFrames)
            }
        }
    }
}

@MainActor
final class PreviewWindowFrameAutosave {
    private let name: NSWindow.FrameAutosaveName
    private let defaults: UserDefaults
    private weak var previousWindow: NSWindow?
    private var frameChanges: [NSObjectProtocol] = []

    init(name: NSWindow.FrameAutosaveName, defaults: UserDefaults = .standard) {
        self.name = name
        self.defaults = defaults
    }

    func attach(_ window: NSWindow, visibleFrames: [CGRect]) {
        guard previousWindow !== window else { return }
        if defaults !== UserDefaults.standard {
            frameChanges.forEach(NotificationCenter.default.removeObserver)
            frameChanges.removeAll()
            if let saved = defaults.string(forKey: "NSWindow Frame " + name) { window.setFrame(from: saved) }
            if let frame = PreviewWindowFramePlacement.fallbackFrame(
                for: window.frame, visibleFrames: visibleFrames, minimumSize: window.minSize) {
                window.setFrame(frame, display: true)
            }
            previousWindow = window
            for notification in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                frameChanges.append(NotificationCenter.default.addObserver(
                    forName: notification, object: window, queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window else { return }
                        self.defaults.set(window.frameDescriptor, forKey: "NSWindow Frame " + self.name)
                    }
                })
            }
            return
        }
        if let previousWindow, previousWindow.frameAutosaveName == name {
            // The closed Preview can still be retained while its replacement is created.
            previousWindow.setFrameAutosaveName("")
        }
        if window.setFrameUsingName(name),
           let frame = PreviewWindowFramePlacement.fallbackFrame(for: window.frame, visibleFrames: visibleFrames,
                                                                  minimumSize: window.minSize) {
            window.setFrame(frame, display: true)
        }
        if window.setFrameAutosaveName(name) {
            previousWindow = window
        }
    }

    isolated deinit { frameChanges.forEach(NotificationCenter.default.removeObserver) }
}

enum PreviewWindowFramePlacement {
    static func fallbackFrame(for frame: CGRect, visibleFrames: [CGRect], minimumSize: CGSize) -> CGRect? {
        guard let primary = visibleFrames.first else { return nil }
        let titleHeight: CGFloat = 24
        let titleWidth = min(frame.width, 120)
        let title = CGRect(x: frame.minX, y: frame.maxY - titleHeight, width: titleWidth, height: titleHeight)
        let hasReachableTitle = visibleFrames.contains { screen in
            let visibleTitle = title.intersection(screen)
            return visibleTitle.width >= titleWidth && visibleTitle.height >= 18
        }
        guard !hasReachableTitle else { return nil }
        let width = max(minimumSize.width, min(frame.width, primary.width))
        let height = max(minimumSize.height, min(frame.height, primary.height))
        let x = max(primary.minX, primary.midX - width / 2)
        let y = min(primary.midY - height / 2, primary.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
