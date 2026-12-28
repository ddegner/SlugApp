import AppKit
import FrameReviewCore
import SwiftUI

extension Workspace {
    @discardableResult
    func openPhotosInPreview(_ captures: [PhotoCapture], lease: FolderLease,
                             chooseFolder: @MainActor (Int) -> URL? = ServerPreviewHandoff.chooseFolder,
                             application: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview"),
                             launch: ExportApplicationLauncher? = nil) -> Task<Void, Never>? {
        guard !captures.isEmpty else { return nil }
        guard let application else {
            notice = "Couldn’t find Preview."
            return nil
        }
        let request = PhotoFileSelection(captures, lease: lease)
        if lease.url.scheme == "slug" {
            return openServerCopiesInPreview(request, application: application, chooseFolder: chooseFolder, launch: launch)
        }
        let id = UUID()
        acceptFileCommand(request, access: .image(pairedJPEG: true))
        return Task {
            defer { finishFileCommand(request) }
            do {
                try await awaitEarlierMetadata(for: request)
                let paths = request.captures.map { reviewSource($0, pairedJPEG: true).url }
                if let launch { try await launch(paths, application, lease) }
                else { try await openExternalFiles(paths, application, lease, afterMove: false) }
            } catch {
                if !(error is CancellationError) {
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: .failed, message: error.localizedDescription,
                                             titleOverride: "Couldn’t Open in Preview"))
                }
            }
        }
    }

    func revealPhotos(_ captures: [PhotoCapture]) {
        guard !captures.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(captures.map { $0.primary.url })
    }
}

/// SwiftUI owns the gesture. AppKit hands off original URLs because SwiftUI's transferable
/// file drags stage copies, which would change open-in-place and internal move behavior.
struct PreviewOutgoingDrag: ViewModifier {
    let workspace: Workspace
    let capture: PhotoCapture?
    let enabled: Bool
    var image: CGImage? = nil
    @State private var source = PreviewFileDragSource()

    func body(content: Content) -> some View {
        content
            .background { PreviewFileDragAnchor(source: source).allowsHitTesting(false).accessibilityHidden(true) }
            .simultaneousGesture(
                DragGesture(minimumDistance: 5).onChanged { _ in
                    guard enabled, let capture else { return }
                    source.begin(workspace: workspace, capture: capture, image: image)
                })
    }
}

@MainActor
private final class PreviewFileDragSource {
    weak var view: NSView?
    private let drag = ReviewPhotoDrag()

    func begin(workspace: Workspace, capture: PhotoCapture, image: CGImage?) {
        guard let view, let window = view.window, let event = NSApp.currentEvent,
            event.type == .leftMouseDragged, event.window === window,
            workspace.permitsReviewInteraction(in: window), let tab = workspace.activeTab,
            tab.byID[capture.id] == capture
        else { return }
        drag.begin(
            from: view, event: event, grabbed: capture, captures: [capture], lease: tab.lease, workspace: workspace,
            image: image.map { NSImage(cgImage: $0, size: .zero) })
    }
}

private struct PreviewFileDragAnchor: NSViewRepresentable {
    let source: PreviewFileDragSource
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        source.view = view
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) { source.view = view }
    final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
