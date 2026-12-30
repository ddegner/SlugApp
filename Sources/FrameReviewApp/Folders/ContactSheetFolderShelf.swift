import AppKit
import SwiftUI

struct ContactSheetFolderPull {
    private static let pullDistance: CGFloat = 68
    private static let closeDistance: CGFloat = 8
    private var distance: CGFloat = 0
    private var lastWheelTime: TimeInterval?
    private var revealedDuringGesture = false
    private var wasOpen = false

    mutating func scroll(delta: CGFloat, isAtTop: Bool, isOpen: Bool, phase: NSEvent.Phase,
                         momentum: Bool, time: TimeInterval) -> Bool? {
        if isOpen != wasOpen || phase == .began || phase == .cancelled || phase == .ended ||
            (phase.isEmpty && lastWheelTime.map { time - $0 > 0.35 } == true) {
            distance = 0
            revealedDuringGesture = false
            wasOpen = isOpen
        }
        guard !momentum, phase != .cancelled, phase != .ended else { return nil }
        lastWheelTime = time
        if isOpen {
            guard !revealedDuringGesture else { return nil }
            distance = min(0, distance + delta)
            if distance <= -Self.closeDistance {
                distance = 0
                wasOpen = false
                return false
            }
        } else if isAtTop {
            distance = max(0, distance + delta)
            if distance >= Self.pullDistance {
                revealedDuringGesture = true
                distance = 0
                wasOpen = true
                return true
            }
        } else {
            distance = 0
        }
        return nil
    }
}

struct ContactSheetFolderShelf: View {
    static let height: CGFloat = 78
    enum Destination: Identifiable, Equatable {
        case local(FolderReference)
        case remote([String])

        var id: String {
            switch self {
            case .local(let reference): reference.path
            case .remote(let path): ServerFolder.pathText(path)
            }
        }

        var name: String {
            switch self {
            case .local(let reference): reference.name
            case .remote(let path): path.last ?? "/"
            }
        }
    }

    let parent: Destination?
    let children: [Destination]
    let open: (Destination) -> Void
    let close: () -> Void
    var canOpen = true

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
                .disabled(!canOpen)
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
                .frame(height: Self.height - 6)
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
        .frame(height: Self.height)
        .background { ReviewBarBackground() }
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Shelf")
    }

    private func folder(_ reference: Destination) -> some View {
        Button {
            open(reference)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: "folder").font(.system(size: 19))
                Text(verbatim: reference.name).lineLimit(1).frame(maxWidth: 145)
            }
            .padding(.horizontal, 4)
            .frame(minWidth: 65, minHeight: 50)
        }
        .buttonStyle(.bordered)
        .disabled(!canOpen)
        .accessibilityLabel(Text(verbatim: reference.name))
        .accessibilityIdentifier("folder-shelf-child." + reference.name)
        .help(reference.id)
    }
}
