import AppKit
import FrameReviewCore
import SwiftUI

struct PrintLayoutView: View {
    let workspace: Workspace
    private var model: PrintLayoutModel { workspace.printLayout }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Page Type", selection: Binding(get: { model.type }, set: model.selectType)) {
                Text("Prints").tag(PhotoPrintLayout.PageType.prints)
                Text("Contact Sheet").tag(PhotoPrintLayout.PageType.contactSheet)
                Text("Strip").tag(PhotoPrintLayout.PageType.strip)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)
            .accessibilityIdentifier("Print Page Type")
            .padding(12)
            .disabled(model.activity != nil)

            Divider()
            PrintLayoutPreview(model: model)
                .inspector(isPresented: .constant(true)) {
                    PrintLayoutInspector(model: model)
                        .inspectorColumnWidth(min: 260, ideal: 295, max: 350)
                        .disabled(model.activity != nil)
                }
            Divider()
            footer
        }
        .frame(minWidth: 800, minHeight: 515)
        .background {
            Button("Print…") { submit() }
                .keyboardShortcut(workspace.shortcutLibrary.binding(for: .printPhotos)?.swiftUIShortcut)
                .disabled(!model.canPrint)
                .focusable(false).allowsHitTesting(false).accessibilityHidden(true)
                .frame(width: 0, height: 0).clipped()
        }
        .background { PrintLayoutRegistration(model: model).accessibilityHidden(true).allowsHitTesting(false) }
        .task(id: model.selection?.id) {
            if let selection = model.selection { await model.prepare(selection) }
        }
        .windowDismissBehavior(model.activity == nil ? .automatic : .disabled)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let message = model.notice ?? blockingIssue {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(blockingIssue == nil ? Color.secondary : Color.orange)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("Print Status")
            }
            HStack(spacing: 9) {
                Spacer()
                if let activity = model.activity {
                    if activity != .panel { ProgressView().controlSize(.small) }
                    Text(activity.message)
                }
                Button("Print…") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canPrint)
            }
            .foregroundStyle(.secondary)
            .font(.callout)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func submit() {
        Task {
            let id = UUID()
            defer {
                if workspace.printJobStatus?.id == id { workspace.printJobStatus = nil }
            }
            var receipt = ""
            await model.printPhotos(progress: { count, total, pdf in
                let status = JobStatus(id: id, workflow: .printPhotos, phase: total == 0 ? .preparing : .running,
                                       progress: total == 0 ? nil : .init(completed: count, total: total))
                workspace.printJobStatus = status
                guard total > 0 else { return }
                receipt = pdf == nil ? "\(count) of \(total) print segments accepted." : "PDF saved and verified."
                if count > 0 {
                    workspace.recordJobLog(jobID: id, workflow: .printPhotos, step: pdf == nil ? "Accepted" : "Verified",
                                           message: receipt, affectedPath: pdf?.path)
                }
                if count == total {
                    workspace.showJobOutcome(JobStatus(id: id, workflow: .printPhotos, phase: .done,
                                                       progress: status.progress, destination: pdf?.path, message: receipt))
                }
            }, onFailure: { issue in
                workspace.showJobOutcome(JobStatus(id: id, workflow: .printPhotos, phase: .failed,
                                                   message: receipt.isEmpty ? issue : "\(receipt) \(issue)"))
            })
        }
    }

    private var blockingIssue: String? {
        if model.printerMissing { return "Choose an available printer under Format for." }
        if let issue = model.plan.issue { return issue.message }
        return model.plan.pages.lazy.flatMap(\.placements)
            .first(where: { $0.issues.contains(where: \.blocksPrinting) })
            .flatMap { item in
                item.issues.first(where: \.blocksPrinting).map { "\(model.sources[item.sourceIndex].filename) · \($0.message)" }
            }
    }
}

private struct PrintLayoutRegistration: NSViewRepresentable {
    let model: PrintLayoutModel

    func makeNSView(context: Context) -> Registration {
        let view = Registration()
        view.model = model
        return view
    }

    func updateNSView(_ view: Registration, context: Context) {}

    final class Registration: NSView {
        weak var model: PrintLayoutModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            window.tabbingMode = .disallowed
            model?.window = window
            NotificationCenter.default.addObserver(self, selector: #selector(closed(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func closed(_ notification: Notification) { model?.close() }
    }
}

extension PhotoPrintLayout.Issue {
    var message: String {
        switch self {
        case .unavailable: "Recheck the folder in Review, then open Print Layout again."
        case .cropped: "Fill crops this photo. Drag the photo to adjust the crop."
        case .lowResolution(let ppi): "Low resolution at this size (\(ppi) ppi)."
        case .outsidePrintableArea: "The requested size won’t fit. Choose a larger paper size, fewer cells, or a smaller print size."
        case .embeddedPreview: "Uses the embedded RAW preview."
        case .noSpace: "Reduce the border or gap to make room for the photos."
        case .tooLongForRoll: "This photo exceeds the roll page limit. Try the other strip direction or a larger border."
        }
    }
}

extension PrintLengthUnit {
    func lengthText(_ points: CGFloat) -> String {
        let value = Double(points / self.points).formatted(.number.precision(.fractionLength(0...(self == .millimeters ? 1 : 2))))
        return "\(value) \(label)"
    }
}
