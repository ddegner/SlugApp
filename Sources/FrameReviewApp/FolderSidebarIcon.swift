import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

struct FolderSidebarIcon: View {
    let includesSubfolders: Bool
    @State private var isHovered = false
    private static let image = NSWorkspace.shared.icon(for: .folder)
    private static let restingImage: NSImage = {
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let source = CIImage(cgImage: pixels)
        let gray = source.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let result = context.createCGImage(gray, from: source.extent) else { return image }
        return NSImage(cgImage: result, size: image.size)
    }()

    var body: some View {
        ZStack {
            if includesSubfolders {
                icon.offset(x: 2, y: -1.5)
                icon.offset(x: -2, y: 1.5)
            } else {
                icon
            }
        }
        .frame(width: 18, height: 18)
        .contentShape(Rectangle())
        .overlay {
            FolderRowHoverTracking { isHovered = $0 }
        }
        .accessibilityHidden(true)
    }

    private var icon: some View {
        Image(nsImage: isHovered ? Self.image : Self.restingImage)
            .resizable()
            .scaledToFit()
            .frame(width: includesSubfolders ? 14 : 18, height: includesSubfolders ? 14 : 18)
    }
}
