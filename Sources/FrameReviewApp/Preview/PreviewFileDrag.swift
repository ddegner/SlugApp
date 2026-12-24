import AppKit
import FrameReviewCore
import SwiftUI

extension Workspace {
    @discardableResult
    func openPhotosInPreview(_ captures: [PhotoCapture], lease: FolderLease,
                             application: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview"),
                             launch: ExportApplicationLauncher? = nil) -> Task<Void, Never>? {
        guard !captures.isEmpty else { return nil }
        guard let application else {
            notice = "Couldn’t find Preview."
            return nil
        }
        let request = PhotoFileSelection(captures, lease: lease)
        let id = UUID()
        transferWorkflow.previewRequests[id] = request
        // Preview only reads one image. A preference change cannot redirect an
        // accepted write or turn a sidecar-only save into a dependency.
        for capture in captures where hasScheduledMetadataAutosave(for: capture)
            && preferences.metadataWriteMode.requestsProjection(of: capture.raster ?? capture.primary, in: capture) {
            finishMetadataAutosave(for: capture.id)
        }
        let pending = metadataSaves.acceptedEdits.filter { edit in
            captures.contains { edit.writes($0.raster ?? $0.primary, in: $0) }
        }
        return Task {
            defer { transferWorkflow.previewRequests[id] = nil }
            do {
                for edit in pending { await edit.task?.value }
                let images = request.captures.map { $0.raster ?? $0.primary }
                for (capture, image) in zip(request.captures, images) {
                    if let issue = marksStore.entry(for: capture.id).failedWrites[image.url] {
                        throw HandoffAdmissionError(reason: issue.message)
                    }
                    let last = pending.last { $0.writes(image, in: capture) }
                    if let outcome = last?.result?.outcomes.first(where: { $0.id == capture.id }),
                       outcome.files.first(where: { $0.url == image.url })?.outcome != .verified {
                        throw HandoffAdmissionError(reason: "Couldn’t confirm the metadata for \(image.url.lastPathComponent).")
                    }
                    guard image.isCurrent() else { throw FileOperationError.changed(image.url) }
                }
                try Task.checkCancellation()
                let paths = images.map(\.url)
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
    var thumbnail = false
    var image: CGImage? = nil
    @State private var source = PreviewFileDragSource()

    func body(content: Content) -> some View {
        content
            .background { PreviewFileDragAnchor(source: source).allowsHitTesting(false).accessibilityHidden(true) }
            .simultaneousGesture(
                DragGesture(minimumDistance: 5).onChanged { _ in
                    guard enabled, let capture else { return }
                    source.begin(workspace: workspace, capture: capture, thumbnail: thumbnail, image: image)
                })
    }
}

@MainActor
private final class PreviewFileDragSource {
    weak var view: NSView?
    private let drag = ReviewPhotoDrag()

    func begin(workspace: Workspace, capture: PhotoCapture, thumbnail: Bool, image: CGImage?) {
        guard let view, let window = view.window, let event = NSApp.currentEvent,
            event.type == .leftMouseDragged, event.window === window,
            workspace.permitsReviewInteraction(in: window), let tab = workspace.activeTab,
            tab.byID[capture.id] == capture
        else { return }
        let photos = thumbnail ? workspace.capturesForDragging(capture, in: tab.previewMode) : [capture]
        drag.begin(
            from: view, event: event, grabbed: capture, captures: photos, lease: tab.lease, workspace: workspace,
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
