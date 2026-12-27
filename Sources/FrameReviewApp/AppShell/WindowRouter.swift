import AppKit
import Combine
import FrameReviewCore
import Observation

@MainActor @Observable
final class WindowRouter {
    private final class Registration {
        weak var window: NSWindow?
        var isActive = true
        var becameKey: (() -> Void)?
        init(_ window: NSWindow) { self.window = window }
    }

    @ObservationIgnored private var registrations: [ReviewWindow: Registration] = [:]
    @ObservationIgnored private var keyChanges: AnyCancellable?
    @ObservationIgnored private var undoMonitor: Any?
    @ObservationIgnored private var undoChanges: AnyCancellable?
    @ObservationIgnored var reviewHistoryKey: ((ReviewHistoryDirection, NSWindow) -> Bool)?
    @ObservationIgnored var didBecomeKey: ((NSWindow) -> Void)?
    @ObservationIgnored let contactSheetFocus = ReviewFocusCoordinator(target: .grid)
    @ObservationIgnored let previewFocus = ReviewFocusCoordinator(target: .canvas)
    @ObservationIgnored let thumbnailClick = ThumbnailClick()
    private var keyRevision: UInt64 = 0
    private var presentationRevision: UInt64 = 0

    var keyWindow: NSWindow? { _ = keyRevision; return NSApp?.keyWindow }

    func window(for role: ReviewWindow) -> NSWindow? {
        guard let registration = registrations[role], registration.isActive else { return nil }
        return registration.window
    }

    func isPresented(_ role: ReviewWindow) -> Bool {
        _ = presentationRevision
        guard let registration = registrations[role] else { return true }
        guard registration.isActive, let window = registration.window else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    func register(_ window: NSWindow?, as role: ReviewWindow, becameKey: (() -> Void)? = nil) {
        guard let window else {
            // SwiftUI can retain a closed window and reuse it without moving its registration view.
            if registrations[role]?.isActive == true {
                registrations[role]?.isActive = false
                presentationRevision &+= 1
            }
            return
        }
        let opening = self.window(for: role) !== window
        if registrations[role]?.window !== window {
            registrations[role] = Registration(window)
            presentationRevision &+= 1
        } else if registrations[role]?.isActive == false {
            registrations[role]?.isActive = true
            presentationRevision &+= 1
        }
        if let becameKey { registrations[role]?.becameKey = becameKey }
        startMonitoring()
        if opening {
            // Wait for the first split layout. Re-activating an open window preserves its responder.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window(for: role) === window else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                let coordinator = role == .contactSheet ? contactSheetFocus : previewFocus
                coordinator.focusFoldersOnOpen(in: window)
            }
        }
    }

    func role(of window: NSWindow) -> ReviewWindow? {
        let owner = window.sheetParent ?? window
        return registrations.first { $0.value.window === owner }?.key
    }

    isolated deinit {
        if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
    }

    func startMonitoring() {
        guard keyChanges == nil else { return }
        let center = NotificationCenter.default
        let undoNotifications: [Notification.Name] = [
            .NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange
        ]
        undoChanges = Publishers.MergeMany(undoNotifications.map { center.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.keyRevision &+= 1 }
        undoMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard modifiers == .command || modifiers == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "z", let window = NSApp?.keyWindow,
                  (event.window ?? window) === window else { return event }
            let direction: ReviewHistoryDirection = modifiers.contains(.shift) ? .redo : .undo
            return self?.reviewHistoryKey?(direction, window) == true ? nil : event
        }
        keyChanges = center.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: center.publisher(for: NSWindow.didResignKeyNotification))
            .merge(with: center.publisher(for: NSWindow.didEndSheetNotification))
            .merge(with: center.publisher(for: NSWindow.didChangeOcclusionStateNotification))
            .merge(with: center.publisher(for: NSWindow.didMiniaturizeNotification))
            .merge(with: center.publisher(for: NSWindow.didDeminiaturizeNotification))
            .merge(with: center.publisher(for: NSWindow.willCloseNotification))
            .sink { [weak self] notification in
                guard let self else { return }
                keyRevision &+= 1
                presentationRevision &+= 1
                guard notification.name == NSWindow.didBecomeKeyNotification,
                      let window = notification.object as? NSWindow else { return }
                if let role = role(of: window) { registrations[role]?.becameKey?() }
                didBecomeKey?(window)
            }
    }
}
