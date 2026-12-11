import AppKit
// 模拟拖窗口：窗口每帧跟着光标移动同样的距离（等同抓住标题栏拖）
let id = CGDirectDisplayID(CommandLine.arguments[1])!
let secs = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2])! : 8
let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let scr = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value == id }!
let f = scr.frame
let w = NSWindow(contentRect: NSRect(x: f.minX + 300, y: f.minY + 250, width: 700, height: 500), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false, screen: scr)
w.title = "拖动测试"
let sv = NSScrollView(frame: w.contentView!.bounds); let tv = NSTextView(frame: sv.bounds)
tv.font = .systemFont(ofSize: 13); tv.string = (0..<80).map { "第 \($0) 行 The quick brown fox 敏捷的棕色狐狸 0123456789 ABCDEFG" }.joined(separator: "\n")
sv.documentView = tv; w.contentView = sv; w.level = .floating; w.orderFrontRegardless()
let mainH = NSScreen.screens[0].frame.height
let src = CGEventSource(stateID: .hidSystemState)
let start = w.frame.origin; var t0: Date? = nil
Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
    if t0 == nil { t0 = Date() }
    let t = Date().timeIntervalSince(t0!); if t > secs + (Double(ProcessInfo.processInfo.environment["HOLD"] ?? "3") ?? 3) { exit(0) }; if t > secs { return }   // 停下后保持 3 秒再关窗口
    let a = t * 2.5, dx = cos(a) * 220 - 220, dy = sin(a) * 140
    let o = NSPoint(x: (start.x + dx).rounded(), y: (start.y + dy).rounded())
    w.setFrameOrigin(o)
    let cur = CGPoint(x: o.x + 350, y: mainH - (o.y + w.frame.height) + 12)   // 标题栏上的光标（全局，左上原点）
    if ProcessInfo.processInfo.environment["NOCURSOR"] == nil { CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: cur, mouseButton: .left)?.post(tap: .cghidEventTap) }
}
app.run()
