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
func click(_ e: AXUIElement, vertical: Double = 0.4, count: Int64 = 1) {
    let r = rect(e), p = CGPoint(x: r.midX, y: r.minY + r.height * vertical)
    for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
        let event=CGEvent(mouseEventSource:nil,mouseType:kind,mouseCursorPosition:p,mouseButton:.left)!
        event.setIntegerValueField(.mouseEventClickState,value:count)
        event.post(tap:.cghidEventTap)
    }
}

@main struct FilmstripProbe {
 @MainActor static func main() async throws {
  let a=CommandLine.arguments
  guard a.count >= 4, AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
   throw NSError(domain:"FilmstripProbe",code:1,userInfo:[NSLocalizedDescriptionKey:"Usage: filmstrip-probe APP FIXTURES OUTPUT [bottom|left] [compare]; trusted input required"])
  }
  let orientation=a.count > 4 ? a[4] : "bottom",compare=a.count > 5 && a[5]=="compare"
  let cfg=NSWorkspace.OpenConfiguration();cfg.createsNewApplicationInstance=true
  cfg.arguments=["-ApplePersistenceIgnoreState","YES","-reviewLayout.preview.filmstripPosition",orientation]
  let app=try await NSWorkspace.shared.open([URL(filePath:a[2])],withApplicationAt:URL(filePath:a[1]),configuration:cfg)
  defer{app.terminate()};app.activate();let pid=app.processIdentifier,ui=AXUIElementCreateApplication(app.processIdentifier)
  var rows:[[String:Any]]=[]
  func pause(_ ms:Int=10)async{try? await Task.sleep(for:.milliseconds(ms))}
  func wait(_ step:String,_ predicate:()->Bool)async throws{
   let deadline=ContinuousClock.now + .seconds(12)
   while !predicate(){
    guard ContinuousClock.now < deadline else{throw NSError(domain:"FilmstripProbe",code:2,userInfo:[NSLocalizedDescriptionKey:"Timed out: "+step])}
    await pause()
   }
  }
  func title()->String{(ax(ui,kAXWindowsAttribute)as?[AXUIElement] ?? []).compactMap{ax($0,kAXTitleAttribute)as?String}.first{$0.hasPrefix("Frame_")} ?? ""}
  func persist()throws{try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:URL(filePath:a[3]))}
  try await wait("first photo"){elements(ui).contains{(ax($0,kAXDescriptionAttribute)as?String)?.hasPrefix("Frame_000001.jpg")==true}}
  guard let tile=elements(ui).first(where:{(ax($0,kAXDescriptionAttribute)as?String)?.hasPrefix("Frame_000001.jpg")==true})else{fatalError("Missing first tile")}
  click(tile)
  try await wait("first photo selection"){(ax(tile,kAXValueAttribute)as?String)?.hasPrefix("Selected")==true}
  key(pid,15,flags:.maskCommand)
  try await wait("Preview"){title()=="Frame_000001"}
  if compare{key(pid,4);try await wait("Compare"){title()=="Frame_000002"}}
  var current=compare ? 2 : 1
  for _ in 0..<5{
   current += 1;key(pid,124)
   try await wait("navigation"){title()==String(format:"Frame_%06d",current)}
  }
  for delay in [50,200,700] {
   guard let strip=elements(ui).first(where:{(ax($0,kAXDescriptionAttribute)as?String)=="Preview filmstrip"}),
    let tile=elements(strip).first(where:{(ax($0,kAXDescriptionAttribute)as?String)?.hasSuffix(".jpg")==true && (ax($0,kAXValueAttribute)as?String)?.hasPrefix("Selected")==true})else{fatalError("Missing selected filmstrip tile")}
   let clicked=title();click(tile);await pause(delay)
   current += 1
   let expected=String(format:"Frame_%06d",current)
   key(pid,124)
   try await wait("Right after filmstrip release"){title()==expected}
   let deadline=ContinuousClock.now + .seconds(max(0.7,NSEvent.doubleClickInterval+0.15))
   var correct=true
   while ContinuousClock.now < deadline{if title() != expected{correct=false};await pause(20)}
   rows.append(["delayMS":delay,"orientation":orientation,"compare":compare,"clicked":clicked,"expected":expected,"actual":title(),"correct":correct])
   try persist()
   guard correct else{throw NSError(domain:"FilmstripProbe",code:3,userInfo:[NSLocalizedDescriptionKey:"Selection replayed after newer keyboard navigation"])}
  }
  if compare{
   while current > 2{
    current -= 1;key(pid,123)
    try await wait("return to pinned reference"){title()==String(format:"Frame_%06d",current)}
   }
   try await wait("pinned reference tile"){
    guard let strip=elements(ui).first(where:{(ax($0,kAXDescriptionAttribute)as?String)=="Preview filmstrip"})else{return false}
    return elements(strip).contains{(ax($0,kAXDescriptionAttribute)as?String)=="Frame_000001.jpg"}
   }
   let strip=elements(ui).first{(ax($0,kAXDescriptionAttribute)as?String)=="Preview filmstrip"}!
   let reference=elements(strip).first{(ax($0,kAXDescriptionAttribute)as?String)=="Frame_000001.jpg"}!
   click(reference);await pause(60);click(reference,count:2)
   try await wait("double-click opens the pinned reference in 1-Up"){
    title()=="Frame_000001" && !elements(ui).contains{(ax($0,kAXDescriptionAttribute)as?String)=="Reference photo viewer"}
   }
   rows.append(["step":"pinnedReferenceDoubleClick","orientation":orientation,"correct":true])
  }
  try persist()
  print("Passed all three release-to-Right timings: \(orientation), Compare \(compare)")
 }
}
