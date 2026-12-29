import AppKit
import ApplicationServices
import Foundation

func ax(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  AXUIElementCopyAttributeValue(element, key as CFString, &value)
  return value
}
func elements(_ root: AXUIElement, depth: Int = 0) -> [AXUIElement] {
  guard depth < 18 else { return [] }
  return [root]
    + (ax(root, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap {
      elements($0, depth: depth + 1)
    }
}
func rect(_ e: AXUIElement) -> CGRect {
  var p = CGPoint.zero
  var s = CGSize.zero
  if let v = ax(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
  if let v = ax(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
  return CGRect(origin: p, size: s)
}
func key(_ pid: Int32, _ code: CGKeyCode) {
  for down in [true, false] {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
    e.flags = []
    e.postToPid(pid)
  }
}
@MainActor func click(_ pid: Int32, _ e: AXUIElement, count: Int64 = 1) throws {
  let r = rect(e)
  let p = CGPoint(x: r.midX, y: r.minY + r.height * 0.4)
  var hit: AXUIElement?
  var owner: pid_t = 0
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit)
      == .success,
    let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid
  else { throw CocoaError(.userCancelled) }
  for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
    let event = CGEvent(
      mouseEventSource: nil, mouseType: kind, mouseCursorPosition: p, mouseButton: .left)!
    event.setIntegerValueField(.mouseEventClickState, value: count)
    event.post(tap: .cghidEventTap)
  }
}

@main struct FilmstripProbe {
  @MainActor static func main() async {
    do {
      try await run()
    } catch {
      fputs("Filmstrip probe failed: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }

  @MainActor static func run() async throws {
    let a = CommandLine.arguments
    guard a.count >= 4, AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
      throw NSError(
        domain: "FilmstripProbe", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Usage: filmstrip-probe APP FIXTURES OUTPUT [bottom|left] [compare]; trusted input required"
        ])
    }
    let orientation = a.count > 4 ? a[4] : "bottom"
    let compare = a.count > 5 && a[5] == "compare"
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.createsNewApplicationInstance = true
    cfg.arguments = [
      "-ApplePersistenceIgnoreState", "YES", "-reviewLayout.preview.filmstripPosition", orientation,
    ]
    let app = try await NSWorkspace.shared.open(
      [URL(filePath: a[2])], withApplicationAt: URL(filePath: a[1]), configuration: cfg)
    defer { app.terminate() }
    app.activate()
    let pid = app.processIdentifier
    let ui = AXUIElementCreateApplication(app.processIdentifier)
    var rows: [[String: Any]] = []
    func pause(_ ms: Int = 10) async { try? await Task.sleep(for: .milliseconds(ms)) }
    func wait(_ step: String, _ predicate: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(12)
      while !predicate() {
        guard ContinuousClock.now < deadline else {
          throw NSError(
            domain: "FilmstripProbe", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out: " + step])
        }
        await pause()
      }
    }
    func title() -> String {
      (ax(ui, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap {
        ax($0, kAXTitleAttribute) as? String
      }.first { $0.hasPrefix("Frame_") } ?? ""
    }
    func persist() throws {
      try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        .write(to: URL(filePath: a[3]))
    }
    func findTile(_ filename: String, inFilmstrip: Bool) async throws -> AXUIElement {
      var tile: AXUIElement?
      var lastFrame = CGRect.zero
      try await wait(filename) {
        var children = elements(ui)
        if inFilmstrip {
          guard
            let strip = children.first(where: {
              ax($0, kAXDescriptionAttribute) as? String == "Preview filmstrip"
            })
          else { return false }
          children = elements(strip)
        }
        guard
          let photo = children.first(where: {
            guard let label = ax($0, kAXDescriptionAttribute) as? String else { return false }
            return inFilmstrip ? label == filename : label.contains("\n" + filename)
          })
        else { return false }
        let frame = rect(photo)
        defer { lastFrame = frame }
        guard !frame.isEmpty, lastFrame == frame else { return false }
        tile = photo
        return true
      }
      guard let tile else { throw CocoaError(.fileReadUnknown) }
      return tile
    }
    let tile = try await findTile("Frame_000001.jpg", inFilmstrip: false)
    try click(pid, tile)
    key(pid, 49) // Space selects the focused photo.
    try await wait("first photo selection") {
      (ax(tile, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true
    }
    key(pid, 15)
    try await wait("Preview") { title() == "Frame_000001" }
    if compare {
      key(pid, 4)
      try await wait("Compare") { title() == "Frame_000002" }
    }
    var current = compare ? 2 : 1
    for _ in 0..<5 {
      current += 1
      key(pid, 124)
      try await wait("navigation") { title() == String(format: "Frame_%06d", current) }
    }
    for delay in [50, 200, 700] {
      // Filmstrip navigation changes the current frame independently of selection.
      let clicked = title()
      let tile = try await findTile(clicked + ".jpg", inFilmstrip: true)
      try click(pid, tile)
      await pause(delay)
      current += 1
      let expected = String(format: "Frame_%06d", current)
      key(pid, 124)
      try await wait("Right after filmstrip release") { title() == expected }
      let deadline = ContinuousClock.now + .seconds(max(0.7, NSEvent.doubleClickInterval + 0.15))
      var correct = true
      while ContinuousClock.now < deadline {
        if title() != expected { correct = false }
        await pause(20)
      }
      rows.append([
        "delayMS": delay, "orientation": orientation, "compare": compare, "clicked": clicked,
        "expected": expected, "actual": title(), "correct": correct,
      ])
      try persist()
      guard correct else {
        throw NSError(
          domain: "FilmstripProbe", code: 3,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Filmstrip navigation replayed after newer keyboard navigation"
          ])
      }
    }
    if compare {
      while current > 2 {
        current -= 1
        key(pid, 123)
        try await wait("return to pinned reference") {
          title() == String(format: "Frame_%06d", current)
        }
      }
      let reference = try await findTile("Frame_000001.jpg", inFilmstrip: true)
      try click(pid, reference)
      await pause(60)
      try click(pid, reference, count: 2)
      try await wait("double-click opens the pinned reference in 1-Up") {
        title() == "Frame_000001"
          && !elements(ui).contains {
            (ax($0, kAXDescriptionAttribute) as? String) == "Reference photo viewer"
          }
      }
      rows.append([
        "step": "pinnedReferenceDoubleClick", "orientation": orientation, "correct": true,
      ])
    }
    try persist()
    print("Passed all three release-to-Right timings: \(orientation), Compare \(compare)")
  }
}
