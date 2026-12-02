import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderSidebarIcon: View {
    let includesSubfolders: Bool
    var isHovered = false
    @State private var isPointerHovered = false
    private static let image = NSWorkspace.shared.icon(for: .folder)
    private static let restingImage: NSImage = {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let width = source.width
        let height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let gray = UInt8((Int(pixels[offset]) * 54 + Int(pixels[offset + 1]) * 183 + Int(pixels[offset + 2]) * 19) >> 8)
            pixels[offset] = gray
            pixels[offset + 1] = gray
            pixels[offset + 2] = gray
        }
        guard let result = context.makeImage() else { return image }
        return NSImage(cgImage: result, size: image.size)
    }()

    private var showsColor: Bool { isHovered || isPointerHovered }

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
        .onHover { isPointerHovered = $0 }
        .accessibilityHidden(true)
    }

    private var icon: some View {
        let size: CGFloat = includesSubfolders ? 14 : 18
        return Image(nsImage: showsColor ? Self.image : Self.restingImage)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }
}
