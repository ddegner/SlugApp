import AppKit
import FrameReviewCore
import SwiftUI

struct SurveyCanvas: View {
    let workspace: Workspace
    let tab: ReviewTab
    let focus: FocusState<PreviewFocus?>.Binding
    @State private var aspects: [PhotoFile: CGFloat] = [:]
    @State private var hover: String?
    @State private var lift: SurveyLift?
    @State private var landingDepth: [String: Int] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let survey = tab.survey
        let orientation = workspace.preferences.lightTableOrientation
        GeometryReader { proxy in
            let captures = survey.frames
            // Keep image requests and source geometry stable while only the display slots move.
            let held = lift.flatMap {
                $0.source.size == proxy.size && $0.source.orientation == orientation &&
                    $0.source.ids == captures.map(\.id) ? $0 : nil
            }
            let tiles = held?.source.tiles ?? SurveyLayout.frames(
                aspects: captures.map { aspects[$0.primary] ?? 1.5 }, in: proxy.size,
                rowCounts: survey.rowCounts, orientation: orientation
            )
            ZStack(alignment: .topLeading) {
                Color(nsColor: ReviewTheme.canvas)
                if captures.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tag").font(.title)
                        Text(workspace.shortcutHelp("Tag photos in Contact Sheet to compare them here", for: .toggleTag))
                    }
                    .foregroundStyle(.white.opacity(0.66))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let held {
                    ForEach(captures.filter { held.source.moving.contains($0.id) }) { photo in
                        if let slot = held.slots[photo.id] {
                            Rectangle().fill(.white.opacity(0.055))
                                .overlay {
                                    Rectangle().strokeBorder(.white.opacity(held.changed ? 0.55 : 0.22), lineWidth: 1.5)
                                }
                                .frame(width: slot.width, height: slot.height)
                                .position(x: slot.midX, y: slot.midY)
                                .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: slot)
                                .allowsHitTesting(false)
                        }
                    }
                }
                ForEach(captures) { capture in
                    if let i = survey.position[capture.id], tiles.indices.contains(i) {
                        let tile = tiles[i]
                        let depth = held?.depth[capture.id]
                        let stack = held == nil ? landingDepth[capture.id] : depth
                        let photo = SurveyPhoto(workspace: workspace, tab: tab, capture: capture, lease: tab.lease,
                                                size: tile.size, active: survey.focus == capture.id,
                                                selected: tab.selection.contains(capture.id),
                                                isLifted: depth != nil) { ratio in
                            if abs((aspects[capture.primary] ?? 1.5) - ratio) > 0.003 { aspects[capture.primary] = ratio }
                        }
                        SurveyTile(photo: photo, slot: held?.slots[capture.id] ?? tile,
                                   lift: depth == nil ? nil : held, depth: depth ?? 0)
                            .zIndex(stack.map { 10 - Double(min(3, $0)) } ?? 0)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                SurveyPointerSurface(workspace: workspace, tab: tab, photos: captures, tiles: tiles,
                                     orientation: orientation, lift: $lift)
                    .accessibilityHidden(true)
                if let line = held?.pendingRow?.indicator {
                    Capsule().fill(.tint).frame(width: line.width, height: line.height)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .position(x: line.midX, y: line.midY).allowsHitTesting(false)
                } else if held == nil, let hover, let i = survey.position[hover], tiles.indices.contains(i) {
                    let capture = captures[i]
                    Button {
                        workspace.removeSurveyAction(capture).perform()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white).frame(width: 24, height: 24)
                            .background(.black.opacity(0.7), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .reviewWindowControl()
                    .accessibilityLabel("Untag \(workspace.displayFilename(for: capture))")
                    .help(workspace.shortcutHelp(ShortcutCommand.removeFromSurvey.title, for: .removeFromSurvey))
                    .position(x: tiles[i].maxX - 18, y: tiles[i].maxY - 18)
                }
            }
            .onContinuousHover { phase in
                if held == nil, case .active(let point) = phase, let i = tiles.firstIndex(where: {
                    $0.contains(point) && point.x > $0.maxX - 64 && point.y > $0.maxY - 64
                }) {
                    hover = captures[i].id
                } else { hover = nil }
            }
            .task(id: held == nil) {
                // A landing photo stays above its neighbors for the duration of the slide.
                if let held { landingDepth = held.depth }
                else if !landingDepth.isEmpty {
                    try? await Task.sleep(for: .seconds(SurveyLift.reflowDuration + 0.03))
                    if !Task.isCancelled { landingDepth = [:] }
                }
            }
            .onChange(of: tiles, initial: true) { _, rects in survey.tiles = rects }
            .onChange(of: orientation) {
                survey.tiles = tiles
                hover = nil
            }
            .onChange(of: survey.layoutGeneration) { _, _ in
                survey.tiles = tiles
                hover = nil
                lift = nil
            }
        }
        .clipped()
        .focusable()
        .focusEffectDisabled()
        .focused(focus, equals: .canvas)
        .accessibilityIdentifier("survey-canvas")
    }
}

/// Only neighbors and landing frames animate. The held photo follows the hand directly.
private struct SurveyTile: View {
    let photo: SurveyPhoto
    let slot: CGRect
    let lift: SurveyLift?
    let depth: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let frame = lift?.pickupFrame(photo.size, depth: depth) ?? slot
        let travel = lift?.translation(of: frame) ?? .zero
        let count = lift?.source.moving.count ?? 0
        photo
            .frame(width: frame.width, height: frame.height)
            .overlay {
                if lift != nil { Rectangle().strokeBorder(.white.opacity(0.8), lineWidth: 1) }
            }
            .shadow(color: .black.opacity(lift == nil ? 0 : 0.65), radius: lift == nil ? 0 : 12, y: 5)
            .rotationEffect(.degrees(reduceMotion ? 0 : Double(depth) * 4))
            .overlay(alignment: .topTrailing) {
                if count > 1, depth == 0 {
                    Text(count.formatted()).font(.headline).foregroundStyle(.white)
                        .padding(7).background(.tint, in: Circle()).padding(5)
                        .transition(.identity)
                }
            }
            .opacity(depth >= 3 ? 0 : 1)
            .position(x: frame.midX, y: frame.midY)
            .animation(reduceMotion ? nil : .snappy(duration: lift == nil ? SurveyLift.reflowDuration : 0.13), value: lift != nil)
            .offset(travel)
            .animation(lift != nil || reduceMotion ? nil : .snappy(duration: SurveyLift.reflowDuration), value: lift == nil ? slot : .zero)
    }
}

/// Show marks briefly on the affected photo, including when inspecting a single frame.
struct SurveyMarkFeedback: View {
    let workspace: Workspace
    let captureID: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayed: Marks?

    private struct Marks: Equatable {
        var rating: Int
        var label: LocalLabel
        var tagged: Bool

        var isEmpty: Bool { rating == 0 && label == .none && !tagged }
    }

    private var marks: Marks {
        let entry = workspace.marksStore.entry(for: captureID)
        return Marks(rating: entry.displayedRating ?? 0,
                     label: .effectiveClass(portable: entry.displayedLabel, local: entry.localMark?.label ?? .none),
                     tagged: entry.displayedTag)
    }

    var body: some View {
        ZStack {
            if let displayed {
                HStack(spacing: 5) {
                    if displayed.tagged { Image(systemName: "tag.fill") }
                    if let swatch = displayed.label.swatchColor {
                        Circle().fill(Color(nsColor: swatch)).stroke(.white, lineWidth: 1).frame(width: 10, height: 10)
                    }
                    if displayed.rating > 0 {
                        Text(String(repeating: "★", count: min(5, displayed.rating)))
                    } else if displayed.isEmpty {
                        Image(systemName: "star")
                    }
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .reviewWindowControl()
                .lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(.black.opacity(0.75), in: Capsule())
                .padding(8)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .onChange(of: marks, initial: true) { old, new in
            if !new.isEmpty || !old.isEmpty { displayed = new }
        }
        .task(id: displayed) {
            guard let displayed else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            guard self.displayed == displayed else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) { self.displayed = nil }
        }
    }
}

private struct SurveyPhoto: View {
    let workspace: Workspace
    let tab: ReviewTab
    let capture: PhotoCapture
    let lease: FolderLease
    let size: CGSize
    let active: Bool
    let selected: Bool
    @Environment(\.reviewWindowContrast) private var windowContrast
    let isLifted: Bool
    let measured: (CGFloat) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    @State private var frame: PreviewLoadedFrame?
    @State private var failed = false

    private struct Work: Equatable {
        let request: ReviewImageRequest
        let lease: ObjectIdentifier
    }

    var body: some View {
        let pixels = PreviewRendition.fitPixels(for: size, displayScale: scale)
        let plan = PreviewRequestPlan(capture: capture, demand: .init(
            fitPixels: pixels, prefersPairedJPEG: workspace.preferences.preferPairedJPEG))
        let cached = workspace.media.peekCachedImage(for: plan.fit)
        let retained = frame.flatMap { $0.leaseID == ObjectIdentifier(lease) && $0.belongs(to: capture) ? $0.image : nil }
        let image = cached ?? retained ?? workspace.media.peekCachedThumbnail(for: plan.quick)
        let entry = workspace.marksStore.entry(for: capture.id)
        ZStack {
            Color(white: 0.12)
            if let image {
                Image(decorative: image.image, scale: 1).resizable().scaledToFit()
            } else if failed {
                Label(workspace.displayFilename(for: capture), systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if active {
                PreviewDisplayObserver(workspace: workspace, target: PreviewMarkTarget(tab: tab, capture: capture),
                                       image: image?.image, fits: false)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        .background {
            if selected && !isLifted {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(white: contrast == .increased ? 0.38 : 0.29))
                    .padding(-5)
                    .opacity(windowContrast.indicators)
            }
        }
        .overlay {
            if active && !isLifted {
                let tile = CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2)
                let style = ReviewTheme.photoCorners(dark: true, increasedContrast: contrast == .increased)
                Path(ContactSheetMounts.cornerPath(for: tile))
                    .stroke(Color(nsColor: style.color), style: StrokeStyle(lineWidth: style.width, lineCap: .round))
                    .opacity(windowContrast.indicators)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !isLifted { SurveyMarkFeedback(workspace: workspace, captureID: capture.id) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(workspace.displayFilename(for: capture))
        .accessibilityValue(PhotoAccessibilityDescription(
            selected: selected, tagged: entry.displayedTag, rating: entry.displayedRating,
            label: entry.displayedLabel ?? entry.displayMark?.label.title ?? "").value)
        .accessibilityHint(active ? "Current photo" : "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.chooseSurvey(capture.id) }
        .accessibilityAction(named: Text(ShortcutCommand.removeFromSurvey.title)) {
            workspace.removeSurveyAction(capture).perform()
        }
        .onChange(of: image?.pixelWidth, initial: true) { _, _ in
            if let image { measured(CGFloat(image.pixelWidth) / CGFloat(max(1, image.pixelHeight))) }
        }
        .task(id: Work(request: plan.fit, lease: ObjectIdentifier(lease))) {
            defer { withExtendedLifetime(lease) {} }
            failed = false
            if let cached { publish(cached, for: plan.fit); return }
            if let image, frame == nil { publish(image, for: plan.quick) }
            if image == nil, let quick = try? await workspace.media.image(for: plan.quick, priority: .visible) {
                publish(quick, for: plan.quick)
            }
            guard !Task.isCancelled else { return }
            if let fit = try? await workspace.media.image(for: plan.fit, priority: active ? .preview : .visible) {
                publish(fit, for: plan.fit)
            } else if !Task.isCancelled { failed = true }
        }
    }

    private func publish(_ image: ReviewImage, for request: ReviewImageRequest) {
        guard !Task.isCancelled, workspace.activeTab === tab, tab.lease === lease, tab.mode == .survey,
              tab.byID[capture.id] == capture, tab.survey.position[capture.id] != nil else { return }
        frame = PreviewLoadedFrame(captureID: capture.id, request: request, image: image, leaseID: ObjectIdentifier(lease))
        measured(CGFloat(image.pixelWidth) / CGFloat(max(1, image.pixelHeight)))
    }
}

/// Keep native file drags outside the canvas. Only a drag originating here can reorder these tiles.
struct SurveyPointerSurface: NSViewRepresentable {
    let workspace: Workspace
    let tab: ReviewTab
    let photos: [PhotoCapture]
    let tiles: [CGRect]
    let orientation: LightTableOrientation
    @Binding var lift: SurveyLift?

    func makeNSView(context: Context) -> Surface { Surface() }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.finishDrag()
        view.input = nil
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
        view.validateGesture()
    }

    final class Surface: PhotoHoverSurface {
        var input: SurveyPointerSurface? {
            didSet {
                if oldValue?.tiles != input?.tiles || oldValue?.photos != input?.photos { endPhotoHover() }
            }
        }
        private var press: (photo: PhotoCapture, point: CGPoint)?
        private var gesture: SurveyLift?
        private let fileDrag = ReviewPhotoDrag()
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func photoToolTip(at point: NSPoint) -> PhotoToolTip? {
            guard let input, gesture == nil, let index = input.tiles.firstIndex(where: { $0.contains(point) }),
                  input.photos.indices.contains(index) else { return nil }
            // Leave the corner button's own shortcut help unobstructed.
            let rect = input.tiles[index]
            if abs(point.x - (rect.maxX - 18)) <= 12, abs(point.y - (rect.maxY - 18)) <= 12 { return nil }
            return input.workspace.photoToolTip(for: input.photos[index], in: input.tab)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard let input, let window, input.workspace.permitsReviewInteraction(in: window),
                  let index = input.tiles.firstIndex(where: { $0.contains(point) }) else { return nil }
            let photo = input.photos[index]
            let actions = PhotoContextActions(workspace: input.workspace, tab: input.tab, capture: photo)
            return NSHostingMenu(rootView: PhotoContextMenu(actions: actions))
        }

        override func mouseDown(with event: NSEvent) {
            finishDrag()
            input?.workspace.windowRouter.thumbnailClick.finish(before: event)
            if event.modifierFlags.contains(.control) {
                if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            guard let input, let window, input.workspace.permitsReviewInteraction(in: window),
                  let index = input.tiles.firstIndex(where: { $0.contains(point) }) else { return }
            input.workspace.focusPhoto(in: .preview)
            press = (input.photos[index], point)
        }

        override func mouseUp(with event: NSEvent) {
            defer { finishDrag() }
            guard let press, let input, let index = input.photos.firstIndex(of: press.photo),
                  input.tiles.indices.contains(index) else { return }
            let point = convert(event.locationInWindow, from: nil)
            if let gesture {
                guard canMove(gesture, input: input) else { return }
                gesture.move(to: point)
                gesture.acceptPending()
                guard gesture.changed,
                      input.workspace.moveSurveyPhotos(into: gesture.board.rows, in: input.tab) else { return }
                if gesture.source.moving.count == 1, !input.tab.selection.contains(press.photo.id),
                   !input.workspace.hasUncommittedSelectionMetadata(in: input.tab.id) {
                    input.workspace.chooseSurvey(press.photo.id)
                }
                return
            }
            let tile = input.tiles[index]
            guard tile.contains(point) else { return }
            if event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .option]).isEmpty,
               let window {
                input.workspace.windowRouter.thumbnailClick.begin(press.photo, in: input.tab, mode: .survey,
                                                                  workspace: input.workspace, window: window)
                return
            }
            let location = CGPoint(x: (point.x - tile.minX) / tile.width, y: (point.y - tile.minY) / tile.height)
            input.workspace.chooseSurvey(press.photo.id, modifiers: event.modifierFlags,
                                         inspectAt: event.clickCount == 2 && event.modifierFlags.intersection([.command, .shift, .option]).isEmpty ? location : nil)
        }

        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let press, let input, let window, input.photos.contains(press.photo),
                  gesture != nil || hypot(point.x - press.point.x, point.y - press.point.y) >= 5 else { return }
            // A native file drag is only needed once the pointer leaves this board.
            // Within Survey, own the whole gesture, including mouse-up over the top inset.
            let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
            let onOtherScreen = window.screen?.frame.contains(screenPoint) == false
            if onOtherScreen || point.x < -5 || point.x > bounds.width + 5 || point.y > bounds.height + 5 {
                let image = thumbnail(press.photo, in: input)
                finishDrag()
                fileDrag.begin(from: self, event: event, grabbed: press.photo,
                               captures: input.workspace.capturesForDragging(press.photo, in: .survey),
                               lease: input.tab.lease, workspace: input.workspace, image: image)
                return
            }
            if gesture == nil {
                guard !input.tab.arrangementLoading,
                      let layout = SurveyDrag(ids: input.photos.map(\.id), tiles: input.tiles, size: bounds.size,
                                              grabbed: press.photo.id, selection: input.tab.selection,
                                              orientation: input.orientation),
                      let lift = SurveyLift(source: layout, grabbed: press.photo.id, start: press.point) else { return }
                gesture = lift
                input.lift = lift
                input.tab.survey.cancelDrag = { [weak self] in self?.finishDrag() }
                NSCursor.closedHand.push()
                NotificationCenter.default.addObserver(self, selector: #selector(cancelOnFocusLoss),
                    name: NSWindow.didResignKeyNotification, object: window)
            }
            gesture?.move(to: point)
        }

        private func thumbnail(_ photo: PhotoCapture, in input: SurveyPointerSurface) -> NSImage? {
            guard let index = input.tab.survey.position[photo.id], input.tiles.indices.contains(index) else { return nil }
            let pixels = PreviewRendition.fitPixels(for: input.tiles[index].size, displayScale: window?.backingScaleFactor ?? 1)
            let plan = PreviewRequestPlan(capture: photo, demand: .init(
                fitPixels: pixels, prefersPairedJPEG: input.workspace.preferences.preferPairedJPEG))
            let pipeline = input.workspace.media
            let image = pipeline.peekCachedImage(for: plan.fit) ?? pipeline.peekCachedThumbnail(for: plan.quick)
            return image.map { NSImage(cgImage: $0.image, size: .zero) }
        }

        private func canMove(_ gesture: SurveyLift, input: SurveyPointerSurface) -> Bool {
            gesture.source.ids == input.photos.map(\.id) && gesture.source.size == bounds.size &&
                gesture.source.orientation == input.orientation &&
                input.tab.mode == .survey && input.workspace.activeTab === input.tab &&
                !input.tab.arrangementLoading && !input.workspace.hasReviewModal
        }

        @objc private func cancelOnFocusLoss() { finishDrag() }

        fileprivate func validateGesture() {
            if let gesture, let input, !canMove(gesture, input: input) { finishDrag() }
        }

        fileprivate func finishDrag() {
            press = nil
            guard let gesture else { return }
            self.gesture = nil
            gesture.clearPending()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            NSCursor.pop()
            input?.tab.survey.cancelDrag = nil
            // Keep the preview until the initial Arrangement load resolves. Never flash the old order.
            if let task = input?.tab.arrangementTask, input?.tab.arrangementLoading == true {
                Task { [weak self] in
                    await task.value
                    if self?.input?.lift === gesture { self?.input?.lift = nil }
                }
            } else {
                input?.lift = nil
            }
        }
    }
}
