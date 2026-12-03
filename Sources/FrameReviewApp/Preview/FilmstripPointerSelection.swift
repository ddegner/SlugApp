import AppKit
import FrameReviewCore
import SwiftUI

/// A press keeps its original target and selection until release, preserving batch drag membership.
@MainActor
final class FilmstripPointerSelection {
    private let target: FrozenMenuTarget
    private let navigation: UInt64
    private let captures: Int
    private weak var window: NSWindow?
    private var deactivation: NSObjectProtocol?
    private var cancelled = false
    private var dragged = false

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture) {
        target = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
        navigation = tab.navigationGeneration
        captures = tab.captureGeneration
        window = workspace.previewWindow
        if let window {
            deactivation = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelled = true }
            }
        }
    }

    func update(translation: CGSize) {
        if hypot(translation.width, translation.height) >= 5 { dragged = true }
    }

    func cancel() { cancelled = true }

    func finish(translation: CGSize, choose: () -> Void) {
        defer { disconnect() }
        update(translation: translation)
        guard !cancelled, !dragged, window?.isKeyWindow == true,
              target.tab.navigationGeneration == navigation,
              target.tab.captureGeneration == captures,
              target.tab.lease === target.lease,
              target.resolveVisible() != nil else { return }
        choose()
    }

    private func disconnect() {
        if let deactivation { NotificationCenter.default.removeObserver(deactivation) }
        deactivation = nil
    }

    isolated deinit { disconnect() }
}
