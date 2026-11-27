import CoreGraphics
import FrameReviewCore
import SwiftUI

struct InspectorHistogram: Equatable, Sendable {
    static let binCount = 64
    static let maximumSampleSide = 160

    let red: [Int]
    let green: [Int]
    let blue: [Int]
    let peak: Int
    let sampleCount: Int
    let source: ReviewImageSource

    var sourceLabel: String {
        switch source {
        case .embeddedRAW: "Camera preview RGB"
        case .raster: "Image preview RGB"
        case .renderedRAW: "Rendered preview RGB"
        }
    }

    init?(image: CGImage, source: ReviewImageSource) {
        guard !Task.isCancelled, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1, Double(Self.maximumSampleSide) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let stride = width * 4
        var pixels = [UInt8](repeating: 0, count: stride * height)

        let copied = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: stride, space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Nearest-neighbor sampling retains the original pixel values instead of averaging nearby tones.
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard copied, !Task.isCancelled else { return nil }

        var red = [Int](repeating: 0, count: Self.binCount)
        var green = red
        var blue = red
        var sampleCount = 0
        for offset in Swift.stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[offset + 3])
            guard alpha != 0 else { continue }
            red[Self.binIndex(pixels[offset], alpha: alpha)] += 1
            green[Self.binIndex(pixels[offset + 1], alpha: alpha)] += 1
            blue[Self.binIndex(pixels[offset + 2], alpha: alpha)] += 1
            sampleCount += 1
        }

        guard sampleCount > 0, !Task.isCancelled else { return nil }
        self.red = red
        self.green = green
        self.blue = blue
        self.peak = max(red.max() ?? 0, green.max() ?? 0, blue.max() ?? 0)
        self.sampleCount = sampleCount
        self.source = source
    }

    private static func binIndex(_ channel: UInt8, alpha: Int) -> Int {
        let encoded = Int(channel)
        let straight = alpha == 255 ? encoded : (encoded * 255 + alpha / 2) / alpha
        return min(binCount - 1, straight * binCount / 256)
    }
}

enum InspectorHistogramState {
    case loading
    case available(InspectorHistogram)
    case unavailable
}

struct InspectorHistogramProvider<Content: View>: View {
    private struct Work: Equatable {
        let request: ReviewImageRequest
        let lease: ObjectIdentifier
    }

    let capture: PhotoCapture
    let media: MediaPipeline
    let lease: FolderLease
    let preferPairedJPEG: Bool
    @ViewBuilder let content: (InspectorHistogramState) -> Content
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var finished: (work: Work, state: InspectorHistogramState)?

    var body: some View {
        let work = Work(
            request: reviewRequest(capture, representation: .thumbnail, pixels: 384, pairedJPEG: preferPairedJPEG),
            lease: ObjectIdentifier(lease)
        )
        let state = finished?.work == work ? finished?.state ?? .loading : .loading
        content(state)
            .task(id: isPaneVisible ? work : nil) {
                guard isPaneVisible, finished?.work != work else { return }
                defer { withExtendedLifetime(lease) {} }
                do {
                    let state = try await load(work.request)
                    guard !Task.isCancelled else { return }
                    finished = (work, state)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { finished = (work, .unavailable) }
                }
            }
    }

    private func load(_ request: ReviewImageRequest) async throws -> InspectorHistogramState {
        let thumbnail: ReviewImage
        if let cached = media.peekCachedThumbnail(for: request) {
            thumbnail = cached
        } else {
            // Let visible decoding take precedence when the photographer is moving between frames.
            try await Task.sleep(for: .milliseconds(80))
            if let cached = media.peekCachedThumbnail(for: request) {
                thumbnail = cached
            } else {
                thumbnail = try await media.image(for: request, priority: .prefetch)
            }
        }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            InspectorHistogram(image: thumbnail.image, source: thumbnail.source)
        }
        let histogram = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return histogram.map(InspectorHistogramState.available) ?? .unavailable
    }
}

struct InspectorHistogramGraph: View {
    let state: InspectorHistogramState
    let compact: Bool

    var body: some View {
        if compact {
            chart.frame(width: 64, height: 18)
        } else {
            VStack(spacing: 4) {
                chart.frame(height: 68)
                    .padding(3)
                    .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 4))
                HStack {
                    Text("Shadows")
                    Spacer(minLength: 4)
                    Text(sourceLabel ?? " ")
                    Spacer(minLength: 4)
                    Text("Highlights")
                }
                .font(.caption2)
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
        }
    }

    private var sourceLabel: String? {
        if case .available(let histogram) = state { return histogram.sourceLabel }
        return nil
    }

    @ViewBuilder
    private var chart: some View {
        switch state {
        case .available(let histogram):
            graph(histogram)
        case .loading:
            if !compact {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Loading histogram")
            } else {
                Color.clear.accessibilityHidden(true)
            }
        case .unavailable:
            if !compact {
                Text("Histogram unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            } else {
                Color.clear.accessibilityHidden(true)
            }
        }
    }

    private func graph(_ histogram: InspectorHistogram) -> some View {
        Canvas { context, size in
            let channels: [([Int], Color)] = [(histogram.red, .red), (histogram.green, .green), (histogram.blue, .blue)]
            let baseline = max(0, size.height - 1)
            for (counts, color) in channels {
                var line = Path()
                for (index, count) in counts.enumerated() {
                    let x = CGFloat(index) / CGFloat(counts.count - 1) * size.width
                    let y = baseline - CGFloat(count) / CGFloat(histogram.peak) * max(0, baseline - 1)
                    let point = CGPoint(x: x, y: y)
                    if index == 0 { line.move(to: point) }
                    else { line.addLine(to: point) }
                }
                var fill = line
                fill.addLine(to: CGPoint(x: size.width, y: baseline))
                fill.addLine(to: CGPoint(x: 0, y: baseline))
                fill.closeSubpath()
                context.fill(fill, with: .color(color.opacity(0.2)))
                context.stroke(line, with: .color(color.opacity(0.9)), lineWidth: compact ? 0.7 : 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(histogram.sourceLabel) histogram")
        .accessibilityAddTraits(.isImage)
    }
}
