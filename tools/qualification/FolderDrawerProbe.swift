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
func label(_ e: AXUIElement) -> String {
  [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { ax(e, $0) as? String }.joined(
    separator: " | ")
}
func rect(_ e: AXUIElement) -> CGRect {
  var p = CGPoint.zero
  var s = CGSize.zero
  if let v = ax(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
  if let v = ax(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
  return CGRect(origin: p, size: s)
}
@main struct FolderDrawerProbe {
  @MainActor static func main() async {
    do { try await run() } catch {
      fputs("Folder shelf probe failed: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
  @MainActor static func run() async throws {
    guard CommandLine.arguments.count == 4, AXIsProcessTrusted(), CGPreflightPostEventAccess()
    else {
      throw NSError(
        domain: "FolderDrawerProbe", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Usage: folder-drawer-probe APP FIXTURES OUTPUT with trusted input"
        ])
    }
    let a = CommandLine.arguments
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.createsNewApplicationInstance = true
    cfg.arguments = ["-ApplePersistenceIgnoreState", "YES"]
    let app = try await NSWorkspace.shared.open(
      [URL(filePath: a[2])], withApplicationAt: URL(filePath: a[1]), configuration: cfg)
    defer { app.terminate() }
    app.activate()
    let pid = app.processIdentifier
    let ui = AXUIElementCreateApplication(app.processIdentifier)
    var rows: [[String: Any]] = []
    func pause(_ ms: Int = 400) async { try? await Task.sleep(for: .milliseconds(ms)) }
    func record(_ step: String) {
      var row: [String: Any] = [
        "step": step, "windows": (ax(ui, kAXWindowsAttribute) as? [AXUIElement] ?? []).map(label),
      ]
      if let f = ax(ui, kAXFocusedUIElementAttribute) {
        let e = f as! AXUIElement
        row["focusRole"] = ax(e, kAXRoleAttribute) as? String ?? ""
        row["focusLabel"] = label(e)
      }
      row["labels"] = elements(ui).map(label).filter { !$0.isEmpty }
      rows.append(row)
      print(step + ": " + String(describing: row["windows"]))
    }
    await pause(2500)
    guard
      let first = elements(ui).first(where: {
        (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true
      })
    else { throw CocoaError(.fileReadUnknown) }
    guard app.isActive, AXUIElementPerformAction(first, kAXPressAction as CFString) == .success
    else { throw CocoaError(.userCancelled) }
    await pause(700)
    record("Before pull")
    let grid = rect(first)
    let point = CGPoint(x: grid.midX, y: grid.midY)
    var hit: AXUIElement?
    var owner: pid_t = 0
    guard app.isActive,
      AXUIElementCopyElementAtPosition(
        AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
      let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid
    else { throw CocoaError(.userCancelled) }
    CGEvent(
      mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
      .post(tap: .cghidEventTap)
    await pause(100)
    // A small rebound during the same gesture must leave the shelf open.
    for index in 0...9 {
      let delta: Int32 = index < 8 ? 20 : index == 8 ? -12 : 0
      let wheel = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0,
        wheel3: 0)!
      wheel.location = point
      wheel.setIntegerValueField(
        .scrollWheelEventScrollPhase, value: index == 0 ? 1 : index == 9 ? 4 : 2)
      guard app.isActive else { throw CocoaError(.userCancelled) }
      wheel.post(tap: .cghidEventTap)
      await pause(40)
    }
    await pause(1000)
    record("After pull")
    try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(
      to: URL(filePath: a[3]))
    guard let before = rows.first?["labels"] as? [String],
      let after = rows.last?["labels"] as? [String],
      !before.contains("Folder Shelf"), after.contains("Folder Shelf")
    else {
      throw NSError(
        domain: "FolderDrawerProbe", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Pull did not reveal the folder shelf"])
    }
  }
}
