import AppKit
import FrameReviewCore
import SwiftUI

struct PrintLayoutPreview: View {
    let model: PrintLayoutModel
    private enum Zoom: String { case fitAll, fitWidth, manual }
    @State private var zoom: Zoom = .fitAll
    @State private var manualFactor: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1
    @State private var visibleRect = CGRect.zero
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            if model.plan.pages.indices.contains(model.page), let selection = model.selection {
                let page = model.plan.pages[model.page]
                // SwiftUI may draw this page after closing or reopening has replaced the model's sources.
                let sources = model.sources
                let previews = model.serverPreviews?.images ?? [:]
                GeometryReader { proxy in
                    canvas(page, viewport: proxy.size, selection: selection, sources: sources, previews: previews)
                }
                Divider()
                navigation
            } else {
                VStack {
                    if model.isReading {
                        ProgressView("Reading Photos…").controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.active || palette.dark ? Color(nsColor: .underPageBackgroundColor) : palette.panel)
        .onChange(of: model.selection?.id) {
            zoom = .fitAll
            manualFactor = 1
        }
    }

    private var navigation: some View {
        HStack(spacing: 8) {
            Picker("Preview Zoom", selection: $zoom) {
                Text("Fit All").tag(Zoom.fitAll)
                Text("Fit Width").tag(Zoom.fitWidth)
                if zoom == .manual { Text("Custom Zoom").tag(Zoom.manual) }
            }
            .labelsHidden()
            .accessibilityIdentifier("Print Preview Zoom")
            .controlSize(.small)
            .fixedSize()
            Spacer()
            if model.plan.pages.count > 1 {
                Button("Previous Page", systemImage: "chevron.left") { model.page -= 1 }
                    .disabled(model.page == 0)
                Text("Page \(model.page + 1) of \(model.plan.pages.count)")
                    .font(.callout.monospacedDigit())
                    .accessibilityIdentifier("Print Page Number")
                Button("Next Page", systemImage: "chevron.right") { model.page += 1 }
                    .disabled(model.page == model.plan.pages.count - 1)
            }
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background { ReviewBarBackground() }
    }

    private func canvas(
        _ page: PhotoPrintLayout.Page, viewport: CGSize, selection: PrintSelection,
        sources: [PhotoPrintLayout.Source], previews: [Int: PrintPhoto]
    ) -> some View {
        let padding: CGFloat = 22
        let fitWidth = max(1, viewport.width - 2 * padding) / page.size.width
        let fitAll = min(fitWidth, max(1, viewport.height - 2 * padding) / page.size.height)
        let base = zoom == .fitWidth ? fitWidth : fitAll
        let current = zoom == .manual ? manualFactor * fitAll : base
        let scale = min(10, max(fitAll / 3, current * magnification))
        let width = page.size.width * scale
        let height = page.size.height * scale
        let content = CGSize(width: max(viewport.width, width + 2 * padding),
                             height: max(viewport.height, height + 2 * padding))
        let origin = CGPoint(x: (content.width - width) / 2, y: (content.height - height) / 2)
        let visible = (visibleRect.isEmpty ? CGRect(origin: .zero, size: viewport) : visibleRect)
            .offsetBy(dx: -origin.x, dy: -origin.y)
            .insetBy(dx: -64, dy: -64)
        let visibleOnPaper = visible.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color.white.shadow(color: .black.opacity(0.22), radius: 7, y: 3)
                ForEach(page.placements.filter { $0.frame.intersects(visibleOnPaper) || $0.label?.intersects(visibleOnPaper) == true }) { placement in
                    let i = placement.sourceIndex
                    let source = sources[i]
                    PrintPreviewPhoto(placement: placement, photo: previews[i] ?? selection.photo(at: i), source: source,
                                      media: model.media, scale: scale) { anchor in
                        model.crop(i, anchor: anchor)
                    }
                    if let label = placement.label {
                        Text(verbatim: source.filename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.system(size: 8 * scale))
                            .foregroundStyle(.black)
                            .frame(width: label.width * scale, height: label.height * scale)
                            .position(x: label.midX * scale, y: label.midY * scale)
                    }
                }
                ForEach(page.horizontalCutGuides, id: \.self) { y in
                    cutGuide(from: CGPoint(x: 0, y: y * scale), to: CGPoint(x: width, y: y * scale))
                }
                ForEach(page.verticalCutGuides, id: \.self) { x in
                    cutGuide(from: CGPoint(x: x * scale, y: 0), to: CGPoint(x: x * scale, y: height))
                }
            }
            .frame(width: width, height: height)
            .position(x: content.width / 2, y: content.height / 2)
            .frame(width: content.width, height: content.height)
        }
        .onScrollGeometryChange(for: CGRect.self, of: \.visibleRect) { _, visible in visibleRect = visible }
        .simultaneousGesture(
            MagnifyGesture()
                .updating($magnification) { value, factor, _ in factor = value.magnification }
                .onEnded { value in
                    manualFactor = min(10, max(fitAll / 3, current * value.magnification)) / fitAll
                    zoom = .manual
                }
        )
        .id(selection.id)
    }

    private func cutGuide(from start: CGPoint, to end: CGPoint) -> some View {
        Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
        .stroke(.gray.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        .allowsHitTesting(false)
    }
}

private struct PrintPreviewPhoto: View {
    let placement: PhotoPrintLayout.Placement
    let photo: PrintPhoto
    let source: PhotoPrintLayout.Source
    let media: MediaPipeline
    let scale: CGFloat
    let crop: (CGPoint) -> Void
    @State private var image: CGImage?
    @State private var showIssues = false
    @State private var startAnchor: CGPoint?

    var body: some View {
        let frame = placement.frame
        let extent = placement.image
        let width = frame.width * scale, height = frame.height * scale
        let swapsAxes = !placement.clockwiseTurns.isMultiple(of: 2)
        let unrotatedWidth = swapsAxes ? extent.height : extent.width
        let unrotatedHeight = swapsAxes ? extent.width : extent.height
        let resolution = max(width, height) * 2
        let pixels = [128, 256, 512, 1_024, 1_600].first { CGFloat($0) >= resolution } ?? 1_600
        let request = source.pixels == nil ? nil : photo.preview(for: source, pixels: pixels)
        ZStack(alignment: .topTrailing) {
            ZStack {
                Color(nsColor: .separatorColor).opacity(0.16)
                if let image {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: unrotatedWidth * scale, height: unrotatedHeight * scale)
                        .rotationEffect(.degrees(Double(placement.clockwiseTurns) * 90))
                        .position(x: (extent.midX - frame.minX) * scale, y: (extent.midY - frame.minY) * scale)
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(cropGesture, including: placement.issues.contains(.cropped) ? .gesture : .none)
            .accessibilityLabel(photo.filename)

            if !placement.issues.isEmpty, min(width, height) >= 12 {
                Button {
                    showIssues.toggle()
                } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .orange)
                        .font(.system(size: min(17, min(width, height) / 2)))
                }
                .buttonStyle(.plain)
                .padding(min(5, min(width, height) / 8))
                .accessibilityLabel("Print issues for \(photo.filename)")
                .help(placement.issues.map(\.message).joined(separator: "\n"))
                .popover(isPresented: $showIssues) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: photo.filename).font(.headline)
                        ForEach(placement.issues.indices, id: \.self) { i in
                            Text(placement.issues[i].message)
                        }
                    }
                    .frame(maxWidth: 275, alignment: .leading)
                    .padding(12)
                }
            }
        }
        .position(x: frame.midX * scale, y: frame.midY * scale)
        .task(id: request) {
            guard let request else { image = nil; return }
            if let decoded = try? await media.image(for: request, priority: .visible), !Task.isCancelled {
                image = decoded.image
            }
        }
    }

    private var cropGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                let dx = (placement.image.width - placement.frame.width) * scale
                let dy = (placement.image.height - placement.frame.height) * scale
                let initial = startAnchor ?? CGPoint(
                    x: dx > 0.01 ? (placement.frame.minX - placement.image.minX) * scale / dx : 0.5,
                    y: dy > 0.01 ? (placement.frame.minY - placement.image.minY) * scale / dy : 0.5
                )
                startAnchor = initial
                crop(CGPoint(x: dx > 0.01 ? min(1, max(0, initial.x - value.translation.width / dx)) : 0.5,
                             y: dy > 0.01 ? min(1, max(0, initial.y - value.translation.height / dy)) : 0.5))
            }
            .onEnded { _ in startAnchor = nil }
    }
}
