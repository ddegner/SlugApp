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
    return [root] + (ax(root, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { elements($0, depth: depth + 1) }
}
func label(_ e: AXUIElement) -> String {
    [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { ax(e, $0) as? String }.joined(separator: " | ")
}
func rect(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = ax(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = ax(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
func key(_ pid: Int32, _ code: CGKeyCode, flags: CGEventFlags = [], repeating: Bool = false) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags
        if repeating && down { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        e.postToPid(pid)
    }
}
func type(_ pid: Int32, _ value: String) {
    let units = Array(value.utf16)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        e.postToPid(pid)
    }
}
func click(_ e: AXUIElement, vertical: Double = 0.4) {
    let r = rect(e), p = CGPoint(x: r.midX, y: r.minY + r.height * vertical)
    for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
}

@main struct FolderDrawerProbe {
 @MainActor static func main() async throws {
  let a=CommandLine.arguments,cfg=NSWorkspace.OpenConfiguration();cfg.createsNewApplicationInstance=true;cfg.arguments=["-ApplePersistenceIgnoreState","YES"]
  let app=try await NSWorkspace.shared.open([URL(filePath:a[2])],withApplicationAt:URL(filePath:a[1]),configuration:cfg)
  defer{app.terminate()};app.activate();let pid=app.processIdentifier,ui=AXUIElementCreateApplication(app.processIdentifier)
  var rows:[[String:Any]]=[]
  func pause(_ ms:Int=400)async{try? await Task.sleep(for:.milliseconds(ms))}
  func record(_ step:String){var row:[String:Any]=["step":step,"windows":(ax(ui,kAXWindowsAttribute)as?[AXUIElement] ?? []).map(label)];if let f=ax(ui,kAXFocusedUIElementAttribute){let e=f as! AXUIElement;row["focusRole"]=ax(e,kAXRoleAttribute)as?String ?? "";row["focusLabel"]=label(e)};row["labels"]=elements(ui).map(label).filter{!$0.isEmpty};rows.append(row);print(step+": "+String(describing:row["windows"]))}
  await pause(2500)
  guard let first=elements(ui).first(where:{(ax($0,kAXDescriptionAttribute)as?String)?.hasPrefix("Frame_000001.jpg")==true})else{fatalError("first tile")}
  click(first);await pause(700);record("Before pull")
  let grid=rect(first)
  let point=CGPoint(x:grid.midX,y:grid.midY)
  CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:point,mouseButton:.left)?.post(tap:.cghidEventTap)
  for index in 0..<8 {
   let wheel=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:20,wheel2:0,wheel3:0)!
   wheel.location=point
   wheel.setIntegerValueField(.scrollWheelEventScrollPhase,value:index == 0 ? 1 : 2)
   wheel.post(tap:.cghidEventTap)
   await pause(40)
  }
  let settle=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:-12,wheel2:0,wheel3:0)!
  settle.location=point;settle.setIntegerValueField(.scrollWheelEventScrollPhase,value:2);settle.post(tap:.cghidEventTap)
  await pause(40)
  let end=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:0,wheel2:0,wheel3:0)!
  end.location=point;end.setIntegerValueField(.scrollWheelEventScrollPhase,value:4);end.post(tap:.cghidEventTap)
  await pause(1000);record("After pull")
  try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:URL(filePath:a[3]))
 }
}
