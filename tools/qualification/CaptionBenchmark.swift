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
func key(_ pid: Int32, _ code: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags
        e.postToPid(pid)
    }
}
func type(_ pid: Int32, _ value: String) {
    let units = Array(value.utf16)
    var start = 0
    while start < units.count {
        var end = min(start + 16, units.count)
        if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
        let chunk = Array(units[start..<end])
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            e.postToPid(pid)
        }
        start = end
    }
}
@main struct CaptionBenchmark {
 @MainActor static func main() async throws {
  let a=CommandLine.arguments
  guard a.count==4,AXIsProcessTrusted(),CGPreflightPostEventAccess() else{fatalError("Usage: caption-benchmark APP DISPOSABLE_FIXTURES OUTPUT; trusted input required")}
  let cfg=NSWorkspace.OpenConfiguration();cfg.createsNewApplicationInstance=true;cfg.arguments=["-ApplePersistenceIgnoreState","YES"]
  cfg.environment = ["FRAME_REVIEW_UI_SIDECAR": "YES"]
  if ProcessInfo.processInfo.environment["FRAME_REVIEW_TRACE"] == "YES" {
   cfg.environment["FRAME_REVIEW_TRACE"] = "YES"
  }
  let app=try await NSWorkspace.shared.open([URL(filePath:a[2])],withApplicationAt:URL(filePath:a[1]),configuration:cfg)
  defer{app.terminate()};app.activate();let pid=app.processIdentifier,ui=AXUIElementCreateApplication(app.processIdentifier)
  var rows:[[String:Any]]=[]
  func pause(_ ms:Int=10)async{try? await Task.sleep(for:.milliseconds(ms))}
  func wait(_ step:String,_ predicate:()->Bool)async throws{
   let deadline=ContinuousClock.now + .seconds(15)
   while !predicate(){
    guard ContinuousClock.now < deadline else{throw NSError(domain:"CaptionBenchmark",code:1,userInfo:[NSLocalizedDescriptionKey:"Timed out: "+step])}
    await pause()
   }
  }
  func title()->String{(ax(ui,kAXWindowsAttribute)as?[AXUIElement] ?? []).compactMap{ax($0,kAXTitleAttribute)as?String}.first{$0.hasPrefix("Frame_")} ?? ""}
  func focusValue()->String{guard let f=ax(ui,kAXFocusedUIElementAttribute)else{return "<none>"};let e=f as! AXUIElement;return (ax(e,kAXRoleAttribute)as?String ?? "")+":"+(ax(e,kAXValueAttribute)as?String ?? "")}
  func caption(_ index:Int)->String?{
   let url=URL(filePath:a[2]).appending(path:String(format:"Frame_%06d.xmp",index))
   guard let document=try? XMLDocument(contentsOf:url),let nodes=try? document.nodes(forXPath:"//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']")else{return nil}
   return nodes.first?.stringValue
  }
  try await wait("first contact sheet tile"){elements(ui).contains{(ax($0,kAXDescriptionAttribute)as?String)?.hasPrefix("Frame_000001.jpg")==true}}
  guard let tile=elements(ui).first(where:{(ax($0,kAXDescriptionAttribute)as?String)?.hasPrefix("Frame_000001.jpg")==true})else{fatalError("Missing first tile")}
  AXUIElementPerformAction(tile, kAXPressAction as CFString)
  try await wait("first photo selection"){(ax(tile,kAXValueAttribute)as?String)?.hasPrefix("Selected")==true}
  key(pid,15,flags:.maskCommand)
  try await wait("Preview"){title()=="Frame_000001"}
  key(pid,34)
  try await wait("Caption focus"){focusValue()=="AXTextArea:"}
  for index in 1...20 {
   let value="Qualification caption "+String(index)+": café"
   type(pid,value)
   try await wait("Caption input"){focusValue()=="AXTextArea:"+value}
   let start=DispatchTime.now().uptimeNanoseconds;key(pid,30,flags:.maskCommand)
   let wanted=String(format:"Frame_%06d",index+1)
   try await wait("Save & Next with independent readback"){
    title()==wanted && focusValue()=="AXTextArea:" && caption(index)==value
   }
   let confirmed = DispatchTime.now().uptimeNanoseconds
   // Recheck stability independently, outside the first successful observation.
   let saved = caption(index), next = title(), focus = focusValue()
   guard saved == value, next == wanted, focus == "AXTextArea:" else {
    throw NSError(domain: "CaptionBenchmark", code: 2,
                  userInfo: [NSLocalizedDescriptionKey: "Caption, photo or focus changed after save \(index)"])
   }
   let row: [String: Any] = [
    "index": index, "savedCaption": value, "readbackCaption": saved ?? "",
    "nextTitle": next, "focus": focus, "correct": true, "issuedNS": start,
    "saveAndNextMS": Double(confirmed - start) / 1e6
   ]
   rows.append(row);print(row)
   try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:URL(filePath:a[3]))
  }
  try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:URL(filePath:a[3]))
 }
}
