import AppKit
import SwiftUI

@MainActor
final class InlineNameField: NSTextField, NSTextFieldDelegate {
    enum SelectionMode {
        case all
        case stem
    }

    enum Style {
        case toolbar
        case contactSheet
        case filmstrip

        @MainActor
        fileprivate func apply(to field: NSTextField) {
            field.focusRingType = .none
            field.maximumNumberOfLines = 1
            field.usesSingleLineMode = true
            switch self {
            case .toolbar:
                field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
                field.textColor = .labelColor
                field.isBezeled = false
                field.isBordered = false
                field.drawsBackground = false
            case .contactSheet:
                field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                field.isBezeled = true
                field.drawsBackground = true
            case .filmstrip:
                field.font = .systemFont(ofSize: 11)
                field.textColor = .labelColor
                field.isBezeled = false
                field.isBordered = false
                field.drawsBackground = false
                field.cell?.isScrollable = true
                field.cell?.wraps = false
            }
        }
    }

    var selectionMode: SelectionMode = .all
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var restoreFocus: (() -> Void)?
    var waitsForWindowFocus = false

    private var focusScheduled = false
    private var hasFocused = false
    private var finished = false

    init(frame: NSRect = .zero, title: String, label: String, selectionMode: SelectionMode, style: Style) {
        self.selectionMode = selectionMode
        super.init(frame: frame)
        stringValue = title
        style.apply(to: self)
        setAccessibilityLabel(label)
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if waitsForWindowFocus {
            focusWhenReady()
        }
    }

    func focusImmediately() {
        guard let window, !hasFocused, !finished else { return }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        guard window.makeFirstResponder(self), let editor = currentEditor() as? NSTextView else { return }
        hasFocused = true
        selectInitialRange(in: editor)
    }

    func focusWhenReady() {
        guard waitsForWindowFocus, window != nil, !hasFocused, !focusScheduled, !finished else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            focusScheduled = false
            focusImmediately()
        }
    }

    private func selectInitialRange(in editor: NSTextView) {
        switch selectionMode {
        case .all:
            editor.selectAll(nil)
        case .stem:
            let stem = (stringValue as NSString).deletingPathExtension as NSString
            if stem.length > 0 {
                editor.selectedRange = NSRange(location: 0, length: stem.length)
            } else {
                editor.selectAll(nil)
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            finish(with: textView.string, restoresFocus: true)
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            finish(with: nil, restoresFocus: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finish(with: nil, restoresFocus: false)
    }

    func cancelEditing() {
        finish(with: nil, restoresFocus: true)
    }

    private func finish(with proposed: String?, restoresFocus: Bool) {
        guard !finished else { return }
        finished = true
        // Capture and submit before resigning focus; end-editing must not cancel Return.
        let editingWindow = window
        let shouldRestoreFocus = restoresFocus && (currentEditor().map { editingWindow?.firstResponder === $0 } ?? false)
        if let proposed {
            onCommit?(proposed)
        } else {
            onCancel?()
        }
        if shouldRestoreFocus {
            if let restoreFocus {
                restoreFocus()
            } else {
                editingWindow?.makeFirstResponder(nil)
            }
        }
    }
}

// SwiftUI toolbar and filmstrip overlays hand keyboard focus to the attached native field
// asynchronously after window insertion because onAppear can precede field attachment.
struct InlineNameEditor: NSViewRepresentable {
    let title: String
    let label: String
    let selectionMode: InlineNameField.SelectionMode
    let style: InlineNameField.Style
    let commit: (String) -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> InlineNameField {
        let field = InlineNameField(title: title, label: label, selectionMode: selectionMode, style: style)
        field.waitsForWindowFocus = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: InlineNameField, context: Context) {
        field.selectionMode = selectionMode
        field.onCommit = commit
        field.onCancel = cancel
        field.setAccessibilityLabel(label)
        field.focusWhenReady()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: InlineNameField, context: Context) -> CGSize? {
        guard style == .filmstrip else { return nil }
        let fitting = nsView.fittingSize
        let width = proposal.width.map { min(max(44, fitting.width), $0) } ?? fitting.width
        return CGSize(width: width, height: fitting.height)
    }
}
