import AppKit
import SwiftUI

enum ContactSheetFolderShelfStyle {
    case strip, cards

    static let current: Self = ProcessInfo.processInfo.arguments.contains("--contact-sheet-folder-cards")
        ? .cards : .strip

    var height: CGFloat { self == .strip ? 50 : 78 }
    var pullDistance: CGFloat { self == .strip ? 68 : 110 }
    var closeDistance: CGFloat { self == .strip ? 8 : 24 }
}

struct ContactSheetFolderPull {
    let style: ContactSheetFolderShelfStyle
    private var distance: CGFloat = 0
    private var lastWheelTime: TimeInterval?
    private var revealedDuringGesture = false
    private(set) var isOpen = false

    mutating func scroll(delta: CGFloat, isAtTop: Bool, phase: NSEvent.Phase,
                         momentum: Bool, time: TimeInterval) -> Bool? {
        if phase == .began || phase == .cancelled || phase == .ended ||
            (phase.isEmpty && lastWheelTime.map { time - $0 > 0.35 } == true) {
            distance = 0
            revealedDuringGesture = false
        }
        guard !momentum, phase != .cancelled, phase != .ended else { return nil }
        lastWheelTime = time
        if isOpen {
            guard !revealedDuringGesture else { return nil }
            distance = min(0, distance + delta)
            if distance <= -style.closeDistance { return close() }
        } else if isAtTop {
            distance = max(0, distance + delta)
            if distance >= style.pullDistance {
                revealedDuringGesture = true
                return open()
            }
        } else {
            distance = 0
        }
        return nil
    }

    mutating func open() -> Bool? {
        guard !isOpen else { return nil }
        distance = 0
        isOpen = true
        return true
    }

    @discardableResult
    mutating func close() -> Bool? {
        distance = 0
        revealedDuringGesture = false
        guard isOpen else { return nil }
        isOpen = false
        return false
    }
}

struct ContactSheetFolderShelf: View {
    let style: ContactSheetFolderShelfStyle
    let parent: FolderReference?
    let children: [FolderReference]
    let open: (FolderReference) -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let parent {
                Button {
                    open(parent)
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "arrow.up.folder").font(.system(size: 19))
                        Text("Up One Folder").font(.caption)
                    }
                    .frame(width: 100, height: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Open Parent Folder")
                .accessibilityIdentifier("folder-shelf-parent")
                .help("Open Parent Folder")
                Divider().padding(.vertical, 8)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(children) { child in
                        folder(child)
                    }
                }
                .frame(height: style.height - 6)
            }
            .scrollIndicators(.visible)
            Button(action: close) {
                Image(systemName: "xmark")
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Hide Folder Shelf")
            .help("Hide Folder Shelf")
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: style.height)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Shelf")
    }

    private func folder(_ reference: FolderReference) -> some View {
        Button {
            open(reference)
        } label: {
            if style == .strip {
                Label(reference.name, systemImage: "folder")
                    .lineLimit(1)
                    .frame(maxWidth: 190)
                    .padding(.horizontal, 5)
                    .frame(minHeight: 25)
            } else {
                VStack(spacing: 5) {
                    Image(systemName: "folder").font(.system(size: 19))
                    Text(verbatim: reference.name).lineLimit(1).frame(maxWidth: 145)
                }
                .padding(.horizontal, 4)
                .frame(minWidth: 65, minHeight: 50)
            }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text(verbatim: reference.name))
        .accessibilityIdentifier("folder-shelf-child." + reference.name)
        .help(reference.path)
    }
}
