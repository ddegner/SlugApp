import AppKit
import SwiftUI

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
                workspace?.placeSurveyWindow(window)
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
                        guard let self, let window, window.isMovable,
                              !window.styleMask.contains(.fullScreen) else { return }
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
    static func surveyFrame(awayFrom sheet: CGRect?, screens: [CGRect]) -> CGRect? {
        guard screens.count > 1, let primary = sheet ?? screens.first else { return nil }
        return screens.first { $0 != primary }
    }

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

/// Present in the current Space so the other display can keep receiving Contact Sheet keys.
/// The screen-sized frame must never replace the regular Preview's saved window placement.
@MainActor
final class SurveyWindowPresentation: NSObject {
    private struct Previous {
        let frame: CGRect
        let style: NSWindow.StyleMask
        let autosave: NSWindow.FrameAutosaveName
        let shadow: Bool
        let movable: Bool
        let transparentTitle: Bool
        let hiddenButtons: [NSWindow.ButtonType]
        let options: NSApplication.PresentationOptions
    }

    private weak var window: NSWindow?
    private var previous: Previous?
    private var backdrop: NSWindow?
    private let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    private var pending = false
    private var target: CGRect?

    func request(otherDisplay: CGRect?) {
        target = otherDisplay
        pending = true
    }

    func present(_ window: NSWindow, workspace: Workspace) {
        guard pending, let screen = window.screen ?? workspace.contactSheetWindow?.screen ?? NSScreen.main else { return }
        pending = false
        if self.window !== window, !window.styleMask.contains(.fullScreen) {
            self.window = window
            previous = Previous(frame: window.frame, style: window.styleMask, autosave: window.frameAutosaveName,
                                shadow: window.hasShadow, movable: window.isMovable,
                                transparentTitle: window.titlebarAppearsTransparent,
                                hiddenButtons: buttons.filter { window.standardWindowButton($0)?.isHidden == true },
                                options: NSApp.presentationOptions)
            if !window.frameAutosaveName.isEmpty { window.setFrameAutosaveName("") }
            // AppKit requires a titled window to regain keyboard focus from Contact Sheet.
            window.isMovable = false
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            for type in buttons { window.standardWindowButton(type)?.isHidden = true }
            window.hasShadow = false
            // A borderless backing fills the notch area and the rounded corners of the key window.
            let backing = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: true)
            backing.backgroundColor = ReviewTheme.canvas
            backing.ignoresMouseEvents = true
            backing.hasShadow = false
            backing.isExcludedFromWindowsMenu = true
            backing.isReleasedWhenClosed = false
            backing.setAccessibilityElement(false)
            window.addChildWindow(backing, ordered: .below)
            backdrop = backing
            NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        if self.window === window {
            updateSystemBars(for: window)
            fit(to: NSScreen.screens.first { $0.frame == target } ?? screen)
        }
        if target != nil {
            if let sheet = workspace.contactSheetWindow {
                sheet.makeKeyAndOrderFront(nil)
                workspace.focusPhoto(in: .contactSheet)
            } else { workspace.presentReviewWindow?(.contactSheet) }
        }
        target = nil
    }

    func updateSystemBars(for key: NSWindow) {
        guard let previous, let window else { return }
        let showSurvey = key === window || key.screen != window.screen
        let options: NSApplication.PresentationOptions = showSurvey ? [.autoHideDock, .autoHideMenuBar] : previous.options
        if NSApp.presentationOptions != options { NSApp.presentationOptions = options }
    }

    private func fit(to screen: NSScreen) {
        guard let window else { return }
        var safeFrame = screen.frame
        // AppKit can round a half-point height up into the display's top inset.
        safeFrame.size.height = (safeFrame.height - screen.safeAreaInsets.top).rounded(.down)
        if window.frame != safeFrame { window.setFrame(safeFrame, display: true) }
        // Child windows move with their parent. Always align the backing after moving Preview.
        if let backdrop, backdrop.frame != screen.frame { backdrop.setFrame(screen.frame, display: true) }
    }

    @objc private func displaysChanged() {
        if let screen = window?.screen ?? NSScreen.main { fit(to: screen) }
    }

    func leaveSurvey() {
        target = nil
        pending = false
        NotificationCenter.default.removeObserver(self)
        guard let previous else { return }
        self.previous = nil
        NSApp.presentationOptions = previous.options
        if let backdrop {
            window?.removeChildWindow(backdrop)
            backdrop.orderOut(nil)
            self.backdrop = nil
        }
        guard let window else { return }
        self.window = nil
        window.styleMask = previous.style
        window.titlebarAppearsTransparent = previous.transparentTitle
        for type in buttons { window.standardWindowButton(type)?.isHidden = previous.hiddenButtons.contains(type) }
        window.hasShadow = previous.shadow
        window.isMovable = previous.movable
        let fallback = PreviewWindowFramePlacement.fallbackFrame(
            for: previous.frame, visibleFrames: NSScreen.screens.map(\.visibleFrame), minimumSize: window.minSize)
        window.setFrame(fallback ?? previous.frame, display: window.isVisible)
        if !previous.autosave.isEmpty { window.setFrameAutosaveName(previous.autosave) }
    }
}
