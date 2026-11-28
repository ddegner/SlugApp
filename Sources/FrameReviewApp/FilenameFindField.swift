import AppKit
import SwiftUI

struct FilenameFindField: NSViewRepresentable {
    @Binding var query: String
    let focusRequest: UUID?
    let onCancel: () -> Void

    static func endEditing(in window: NSWindow?) {
        guard let window, window.firstResponder is FilenameFindEditor else { return }
        window.makeFirstResponder(nil)
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FilenameFindTextField {
        let field = FilenameFindTextField()
        field.placeholderString = "Search filenames"
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel("Find photos")
        field.setAccessibilityIdentifier("filenameFilter")
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchAction(_:))
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FilenameFindTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: nsView.intrinsicContentSize.height)
    }

    func updateNSView(_ field: FilenameFindTextField, context: Context) {
        context.coordinator.input = self
        if let editor = field.currentEditor() as? NSTextView {
            // Keep the native editor's caret and undo history for live queries.
            if editor.string != query, !editor.hasMarkedText() {
                field.stringValue = query
                editor.string = query
                editor.setSelectedRange(NSRange(location: query.utf16.count, length: 0))
            }
        } else if field.stringValue != query {
            field.stringValue = query
        }
        field.requestFocus(focusRequest)
    }

    static func dismantleNSView(_ field: FilenameFindTextField, coordinator: Coordinator) {
        field.delegate = nil
        field.target = nil
        field.action = nil
        coordinator.stopObservingUndo()
        if field.currentEditor() != nil { endEditing(in: field.window) }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var input: FilenameFindField
        private var undoObservers: [NSObjectProtocol] = []

        init(_ input: FilenameFindField) { self.input = input }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? FilenameFindTextField else { return }
            field.updateTextColor(isEditing: true)
            guard let undoManager = field.currentEditor()?.undoManager else { return }
            stopObservingUndo()
            // An undo can change the editor without sending a native search action.
            let changes: [Notification.Name] = [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange]
            undoObservers = changes.map { name in
                NotificationCenter.default.addObserver(forName: name, object: undoManager, queue: .main) { [weak self, weak field] _ in
                    MainActor.assumeIsolated {
                        guard let field else { return }
                        self?.searchAction(field)
                    }
                }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            searchAction(field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? FilenameFindTextField)?.updateTextColor(isEditing: false)
            stopObservingUndo()
        }

        func stopObservingUndo() {
            undoObservers.forEach(NotificationCenter.default.removeObserver)
            undoObservers.removeAll()
        }

        @objc func searchAction(_ field: NSSearchField) {
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            let value = editor?.string ?? field.stringValue
            if input.query != value { input.query = value }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)), !textView.hasMarkedText() else { return false }
            input.onCancel()
            return true
        }
    }
}

final class FilenameFindTextField: NSSearchField {
    override class var cellClass: AnyClass? {
        get { FilenameFindTextCell.self }
        set {}
    }

    private var focusRequest: UUID?
    private var fulfilledFocusRequest: UUID?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTextColor(isEditing: currentEditor() != nil)
        focusIfRequested()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTextColor(isEditing: currentEditor() != nil)
    }

    func updateTextColor(isEditing: Bool) {
        let color = ReviewTheme.isDark(effectiveAppearance)
            ? (isEditing ? ReviewTheme.activeText : ReviewTheme.inactiveText)
            : NSColor.controlTextColor
        textColor = color
        if isEditing, let editor = currentEditor() as? NSTextView, !editor.hasMarkedText() {
            editor.textColor = color
        }
    }

    func requestFocus(_ request: UUID?) {
        focusRequest = request
        focusIfRequested()
    }

    private func focusIfRequested() {
        guard let request = focusRequest, request != fulfilledFocusRequest, let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window,
                  self.focusRequest == request, self.fulfilledFocusRequest != request else { return }
            if self.currentEditor() == nil, !window.makeFirstResponder(self) { return }
            self.fulfilledFocusRequest = request
            (self.currentEditor() as? NSTextView)?.selectAll(nil)
        }
    }
}

private final class FilenameFindTextCell: NSSearchFieldCell {
    private lazy var findEditor: FilenameFindEditor = {
        let editor = FilenameFindEditor()
        editor.isFieldEditor = true
        editor.allowsUndo = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.usesFontPanel = false
        editor.usesFindPanel = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { findEditor }
}

private final class FilenameFindEditor: NSTextView {
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let text = pasteboard.string(forType: .string), text.rangeOfCharacter(from: .newlines) != nil else {
            return super.readSelection(from: pasteboard, type: type)
        }
        // Keep line-by-line filenames separate, including filenames that contain spaces.
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        let replacement = lines.enumerated().map { index, line in
            guard index < lines.count - 1 else { return line }
            return line + (line.hasSuffix(",") || line.hasSuffix(";") ? " " : ", ")
        }.joined()
        let range = selectedRange()
        guard performValidatedReplacement(in: range, with: NSAttributedString(string: replacement)) else { return false }
        setSelectedRange(NSRange(location: range.location + replacement.utf16.count, length: 0))
        return true
    }
}
