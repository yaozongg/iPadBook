// MacKBD — 把这台无头 Mac 的键盘和触控板变成 iPad 的硬件键鼠（全自动）。
// iPad 端（越狱）用 IOHIDUserDevice 创建真实的虚拟 USB 键盘+鼠标；这里抓取 Mac 输入转发过去。
//
// 模式（由 macctl / iPad 的键盘监听自动设置，也可 notifyutil -p com.ipadbook.mackbd.<mode>）：
//   auto    : 没有外接显示器 → 自动接管 iPad（断线自动重连）
//             有外接显示器   → 键鼠留在 Mac；指针推出右边缘进 iPad，在 iPad 推回左边缘回 Mac
//   sidecar : 随航中，键鼠留在 Mac，不连 iPad
//   off     : 完全不连
// 手动覆盖：⌃⌥⌘I
import AppKit
import CoreGraphics
import Foundation
import CoreAudio

// MARK: - 配置
let home = FileManager.default.homeDirectoryForCurrentUser.path
let dir = "\(home)/Documents/Scripts/mackbd"
let defaults = UserDefaults(suiteName: "com.ipadbook.mackbd")!
let ipadUDID = defaults.string(forKey: "udid") ?? "any"   // defaults write com.ipadbook.mackbd udid <UDID>；any = USB 上第一台设备
let sshKey = "\(home)/.ssh/jb_ed25519"
// ── iPad 模式时 Mac 喇叭静音（只听 iPad 自己的声音）；回到 Mac 模式、控制通道断开、MacKBD 退出时恢复原状 ──
let muteFlag = "\(home)/Documents/Scripts/mackbd/mac-muted-by-mackbd"   // 存在 = 是 MacKBD 静音的（崩溃后重启能恢复）
func defaultOutput() -> AudioObjectID? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var d = AudioObjectID(0); var sz = UInt32(MemoryLayout<AudioObjectID>.size)
    return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d) == noErr && d != 0 ? d : nil
}
func outMute(_ d: AudioObjectID) -> Bool? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var v = UInt32(0); var sz = UInt32(4); return AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &v) == noErr ? v != 0 : nil
}
func setOutMute(_ d: AudioObjectID, _ m: Bool) {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var v = UInt32(m ? 1 : 0); _ = AudioObjectSetPropertyData(d, &a, 0, nil, 4, &v)
}
var macMutedByUs = FileManager.default.fileExists(atPath: muteFlag)
func setMacMute(_ want: Bool) {
    guard want != macMutedByUs, let d = defaultOutput() else { return }
    if want {
        if outMute(d) == true { return }   // 本来就是静音：不接管，也就不会在回来时误开声音
        setOutMute(d, true); FileManager.default.createFile(atPath: muteFlag, contents: nil); macMutedByUs = true; log("iPad 模式：Mac 喇叭静音")
    } else {
        setOutMute(d, false); try? FileManager.default.removeItem(atPath: muteFlag); macMutedByUs = false; log("Mac 喇叭恢复")
    }
}
let remoteCmd = "/var/jb/usr/libexec/mackbd/pyhid /var/jb/usr/libexec/mackbd/mackbdd.py"
/// iPad 在家里网络上的地址不再写死：后台每 3 秒按名字查一次，只采用和 Mac 的 Wi‑Fi（en0）同一网段的 IPv4；查不到沿用上次的
final class LanIP {
    static let shared = LanIP()
    private let lock = NSLock(); private var ip = "iPad.local"
    var current: String { lock.lock(); defer { lock.unlock() }; return ip }
    private init() {
        Thread.detachNewThread { [self] in while true { autoreleasepool { refresh() }; Thread.sleep(forTimeInterval: 3) } }
    }
    private func refresh() {
        var net: UInt32 = 0, mask: UInt32 = 0
        var ia: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ia) == 0 {
            var p = ia
            while let q = p {
                if String(cString: q.pointee.ifa_name) == "en0", let a = q.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET), let m = q.pointee.ifa_netmask {
                    mask = UInt32(bigEndian: m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                    net = UInt32(bigEndian: a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }) & mask
                    break
                }
                p = q.pointee.ifa_next
            }
            freeifaddrs(ia)
        }
        guard mask != 0 else { return }
        var hints = addrinfo(); hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo("iPad.local", "22", &hints, &res) == 0 else { return }
        defer { freeaddrinfo(res) }
        var r = res
        while let x = r {
            var a = x.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if UInt32(bigEndian: a.s_addr) & mask == net {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN)); inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
                let s = String(cString: buf)
                lock.lock(); let changed = s != ip; ip = s; lock.unlock()
                if changed { log("iPad 在家里网络上的地址：\(s)") }
                return
            }
            r = x.pointee.ai_next
        }
    }
}
var lanHosts: [String] { (defaults.array(forKey: "hosts") as? [String]) ?? [LanIP.shared.current, "iPad.local"] }
let pointerScale = defaults.object(forKey: "pointerScale") as? Double ?? 1.0
let scrollStep = defaults.object(forKey: "scrollStep") as? Double ?? 12.0
let scrollSign = defaults.object(forKey: "scrollSign") as? Double ?? 1.0
let edgeSide = defaults.string(forKey: "edge") ?? "right"            // iPad 放在 Mac 屏幕的哪一边
let ipadWidth = defaults.object(forKey: "ipadWidth") as? Double ?? 1366 // iPad 横屏宽度（点）
let edgePush = 40.0                                                     // 推过边缘多少像素才切换
let linkIdle = 90.0                                                     // 回到 Mac 后链路保持多久（秒）
let padHostLinger = defaults.object(forKey: "padHostLinger") as? Double ?? 60   // 离开 Mac 模式后 PadHost 保留多久（秒）
let stateFile = "\(dir)/state"

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"
    FileHandle.standardError.write("\(f.string(from: Date())) \(s)\n".data(using: .utf8)!)
}

// MARK: - keycode 映射
let keymap: [Int64: UInt8] = [
    0: 0x04, 1: 0x16, 2: 0x07, 3: 0x09, 4: 0x0B, 5: 0x0A, 6: 0x1D, 7: 0x1B, 8: 0x06, 9: 0x19,
    10: 0x64, 11: 0x05, 12: 0x14, 13: 0x1A, 14: 0x08, 15: 0x15, 16: 0x1C, 17: 0x17, 18: 0x1E,
    19: 0x1F, 20: 0x20, 21: 0x21, 22: 0x23, 23: 0x22, 24: 0x2E, 25: 0x26, 26: 0x24, 27: 0x2D,
    28: 0x25, 29: 0x27, 30: 0x30, 31: 0x12, 32: 0x18, 33: 0x2F, 34: 0x0C, 35: 0x13, 36: 0x28,
    37: 0x0F, 38: 0x0D, 39: 0x34, 40: 0x0E, 41: 0x33, 42: 0x31, 43: 0x36, 44: 0x38, 45: 0x11,
    46: 0x10, 47: 0x37, 48: 0x2B, 49: 0x2C, 50: 0x35, 51: 0x2A, 53: 0x29, 76: 0x58,
    122: 0x3A, 120: 0x3B, 99: 0x3C, 118: 0x3D, 96: 0x3E, 97: 0x3F, 98: 0x40, 100: 0x41,
    101: 0x42, 109: 0x43, 103: 0x44, 111: 0x45,
    123: 0x50, 124: 0x4F, 125: 0x51, 126: 0x52, 117: 0x4C, 115: 0x4A, 119: 0x4D, 116: 0x4B, 121: 0x4E,
    65: 0x63, 67: 0x55, 69: 0x57, 75: 0x54, 78: 0x56, 81: 0x67, 82: 0x62, 83: 0x59, 84: 0x5A,
    85: 0x5B, 86: 0x5C, 87: 0x5D, 88: 0x5E, 89: 0x5F, 91: 0x60, 92: 0x61, 71: 0x53,
]
let mediamap: [Int: UInt16] = [0: 0xE9, 1: 0xEA, 7: 0xE2, 16: 0xCD, 17: 0xB5, 18: 0xB6, 19: 0xB5, 20: 0xB6, 2: 0x6F, 3: 0x70]

// MARK: - 与 iPad 的连接
final class Link {
    private var proc: Process?
    private var inPipe: FileHandle?
    private let q = DispatchQueue(label: "mackbd.write")
    var onDrop: (() -> Void)?
    private(set) var route = ""
    var isUp: Bool { proc?.isRunning ?? false }

    private func sshArgs(_ extra: [String], host: String) -> [String] {
        ["-i", sshKey, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", host == "ipad-awdl" ? "ConnectTimeout=8" : "ConnectTimeout=2",   // AWDL 建连要 1–4 秒
         "-o", "ServerAliveInterval=2", "-o", "ServerAliveCountMax=2", "-o", "StrictHostKeyChecking=accept-new",
         "-o", "HostKeyAlias=ipadbook-ipad", "-o", "Compression=no", "-o", "IPQoS=lowdelay", "-T"]
            + extra + ["root@\(host)", remoteCmd]
    }

    func connect() -> Bool {
        if isUp { return true }
        var routes: [(String, [String])] = [
            ("USB", sshArgs(["-o", "ProxyCommand=\(dir)/usbmux_proxy.py \(ipadUDID) 22"], host: "ipad-usb"))]
        for h in lanHosts { routes.append((h, sshArgs([], host: h))) }
        routes.append(("AWDL", sshArgs(["-o", "ProxyCommand=\(dir)/awdlpipe 22"], host: "ipad-awdl")))   // 没有 USB、也没有家里网络：经 AWDL 直连
        for (name, args) in routes where tryRoute(name, args) { route = name; return true }
        return false
    }

    private func tryRoute(_ name: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = args
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.global().async {
            ok = String(data: o.fileHandleForReading.availableData, encoding: .utf8)?.contains("READY") ?? false
            sem.signal()
        }
        if sem.wait(timeout: .now() + (name == "AWDL" ? 10 : 4)) == .timedOut || !ok { p.terminate(); return false }   // AWDL 建连 + ssh 握手要更久
        proc = p; inPipe = i.fileHandleForWriting
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.proc = nil; self?.inPipe = nil; self?.onDrop?() }
        }
        log("link up via \(name)")
        if name == "AWDL" { watchUpgradeFromAWDL(p, port: 22, what: "键鼠通道") }
        return true
    }

    func send(_ report: [UInt8]) {
        guard let h = inPipe else { return }
        let frame = Data([UInt8(report.count)] + report)
        q.async { try? h.write(contentsOf: frame) }
    }

    func close() {
        guard proc != nil else { return }
        let h = inPipe, p = proc
        inPipe = nil
        q.async { try? h?.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p?.isRunning == true { p?.terminate() } }
        log("link closed")
    }
}

// MARK: - iPad 控制通道（padctl:7124）：iPad 报告 PadView 是否在前台；Mac 可让 iPad 打开 / 收起 PadView
final class Ctl {
    private var proc: Process?
    private var inH: FileHandle?
    var onFront: ((Bool) -> Void)?
    var lastRx = Date()
    private(set) var route = ""
    var isUp: Bool { proc?.isRunning ?? false }

    func connect() -> Bool {
        if isUp { return true }
        let routes: [(String, String, [String])] = [
            ("USB", "/usr/bin/python3", ["-I", "\(dir)/usbmux_proxy.py", ipadUDID, "7124"]),
            ("LAN", "/usr/bin/nc", ["-G", "1", LanIP.shared.current, "7124"]),   // -G 1：iPad 不在家里网络上时 1 秒就放弃（以前要等一分多钟）
            ("AWDL", "\(dir)/awdlpipe", ["7124"])]   // 没有 USB、也没有家里网络：经 AWDL 直连 iPad 上的中转服务
        for (name, exe, args) in routes where tryRoute(name, exe, args) { route = name; return true }
        return false
    }
    private func tryRoute(_ name: String, _ exe: String, _ args: [String]) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let rd = o.fileHandleForReading
        let sem = DispatchSemaphore(value: 0); var first = ""
        DispatchQueue.global().async { first = String(data: rd.availableData, encoding: .utf8) ?? ""; sem.signal() }
        if sem.wait(timeout: .now() + (name == "AWDL" ? 6 : 3)) == .timedOut || !first.contains("front") { p.terminate(); return false }
        proc = p; inH = i.fileHandleForWriting
        log("ctl up via \(name)")
        if name == "AWDL" { watchUpgradeFromAWDL(p, port: 7124, what: "控制通道") }
        handle(first)
        lastRx = Date()
        DispatchQueue.global().async { [weak self] in
            while true {
                let d = rd.availableData
                if d.isEmpty { break }
                self?.lastRx = Date()
                self?.handle(String(data: d, encoding: .utf8) ?? "")
            }
        }
        // 心跳：每 2 秒问一次 padctl，5 秒没回音 = 这条线路已经不通（比如 iPad 离开了家里网络），结束它，按 USB → 家里网络 → AWDL 重连
        let w = DispatchSource.makeTimerSource(queue: .global()); w.schedule(deadline: .now() + 2, repeating: 2)
        w.setEventHandler { [weak self, weak p] in
            guard let self = self, let p = p, p.isRunning else { w.cancel(); return }
            try? self.inH?.write(contentsOf: Data("ping\n".utf8))
            if Date().timeIntervalSince(self.lastRx) > 5 { log("ctl \(name) 5 秒无回应，重连"); p.terminate(); w.cancel() }
        }
        w.resume()
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.proc = nil; self?.inH = nil; log("ctl down"); setMacMute(false) } }   // 不知道 iPad 在干什么了：Mac 喇叭先恢复
        return true
    }
    private func handle(_ text: String) {
        for line in text.split(separator: "\n") where line.hasPrefix("front ") {
            let f = line.hasSuffix("1")
            DispatchQueue.main.async { self.onFront?(f) }
        }
    }
    func send(_ cmd: String) { try? inH?.write(contentsOf: (cmd + "\n").data(using: .utf8)!) }
}

/// 家里网络上 iPad 的某个端口现在能不能连上（0.5 秒内）——用来从 AWDL 换回家里网络
func lanReachable(_ port: UInt16) -> Bool {
    let host = LanIP.shared.current
    let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { return false }; defer { close(fd) }
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { return false }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if r == 0 { return true }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, 500) == 1 else { return false }
    var err: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size); getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0
}
/// 在 AWDL 上时每 10 秒看一下家里网络；通了就结束 AWDL 那条（重连时会先选家里网络），免得 AWDL 一直开着干扰 Wi‑Fi
func watchUpgradeFromAWDL(_ p: Process, port: UInt16, what: String) {
    let t = DispatchSource.makeTimerSource(queue: .global()); t.schedule(deadline: .now() + 10, repeating: 10)
    t.setEventHandler { [weak p] in
        guard let p = p, p.isRunning else { t.cancel(); return }
        if lanReachable(port) { log("\(what)：家里网络恢复，从 AWDL 换回"); p.terminate(); t.cancel() }
    }
    t.resume()
}

// MARK: - 主逻辑
_ = LanIP.shared   // 启动时就开始找 iPad 的地址
setMacMute(false)   // 上次异常退出时留下的静音：先恢复，等知道模式再说
enum Mode: String { case auto, sidecar, off }

final class Bridge {
    let link = Link()
    let ctl = Ctl()
    var ipadFront = false        // iPad 前台是 PadView（= Mac 模式）
    var padStop: DispatchWorkItem?
    var ctlConnecting = false, ctlNext = Date.distantPast
    var ctlLostAt: Date? = nil   // Mac 模式下控制通道意外断开的时间
    var mode: Mode = Mode(rawValue: (try? String(contentsOfFile: stateFile + ".mode", encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .auto
    var routing = false          // 输入是否正在发往 iPad
    var viaEdge = false          // 是否通过推边缘进入（才允许推回）
    var manualHold = false       // 手动热键关掉后，auto 不再自动抢回，直到模式变化
    var vx = 0.0, pushAcc = 0.0
    var mods: UInt8 = 0, keys: [UInt8] = [], buttons: UInt8 = 0
    var scrollAccY = 0.0, scrollAccX = 0.0
    var swallowKeyUp: Int64? = nil
    var tap: CFMachPort?
    var lastRouted = Date.distantPast
    var connecting = false
    var nextAttempt = Date.distantPast

    init() {
        link.onDrop = { [weak self] in
            guard let self = self else { return }
            if self.routing { log("link dropped while routing"); self.stopRouting(sound: false) }
            self.nextAttempt = Date().addingTimeInterval(3)
        }
        ctl.onFront = { [weak self] f in self?.setFront(f) }
    }

    /// PadView 到前台 → Mac 模式：键鼠留给 Mac、开 PadHost；离开前台 → iPad 模式：键鼠给 iPad，60 秒后关 PadHost
    var frontPending: DispatchWorkItem?
    var frontKnown = false
    /// 前台变化：回到 PadView 立刻生效；离开 PadView 要持续 1.5 秒才算（PadView 重启/闪一下不会把键鼠抢去 iPad 再抢回来）
    func setFront(_ f: Bool) {
        frontPending?.cancel(); frontPending = nil
        frontKnown = true
        guard f != ipadFront else { setMacMute(!f); return }   // 启动后第一次知道是 iPad 模式，也要静音
        if !f {
            let w = DispatchWorkItem { [weak self] in self?.frontPending = nil; self?.applyFront(false) }
            frontPending = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
            return
        }
        applyFront(true)
    }
    func applyFront(_ f: Bool) {
        guard f != ipadFront else { return }
        ipadFront = f
        log(f ? "iPad 前台 = PadView → Mac 模式" : "iPad 前台 = 其他 App → iPad 模式")
        setMacMute(!f)
        padStop?.cancel(); padStop = nil
        if f { stopRouting(sound: false); padHost(true) }
        else {
            let w = DispatchWorkItem { [weak self] in if self?.ipadFront == false { self?.padHost(false) } }
            padStop = w; DispatchQueue.main.asyncAfter(deadline: .now() + padHostLinger, execute: w)
        }
        tick()
    }

    func padHost(_ on: Bool) {
        let want = NSHomeDirectory() + "/Documents/Scripts/padlink/host/padhost.want"
        if on { FileManager.default.createFile(atPath: want, contents: nil) } else { try? FileManager.default.removeItem(atPath: want) }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = on ? ["kickstart", "gui/\(getuid())/com.ipadbook.padhost"] : ["kill", "TERM", "gui/\(getuid())/com.ipadbook.padhost"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
        log("PadHost \(on ? "启动" : "关闭")")
    }

    func ensureCtl() {
        guard !ctl.isUp, !ctlConnecting, Date() >= ctlNext else { return }
        ctlConnecting = true
        DispatchQueue.global().async {
            let ok = self.ctl.connect()
            DispatchQueue.main.async {
                self.ctlConnecting = false
                if ok { self.ctlLostAt = nil; return }
                self.ctlNext = Date().addingTimeInterval(3)
                guard self.ipadFront else { return }
                // Mac 模式下控制通道意外断了（iPad 上 padctl/PadView 可能被系统杀掉）：
                // 先保持 Mac 模式，直接走 USB 把 PadView 拉回来；40 秒还没恢复才切到 iPad 模式
                if self.ctlLostAt == nil {
                    self.ctlLostAt = Date(); log("控制通道意外断开 → 保持 Mac 模式，经 USB 直接拉起 PadView")
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    p.arguments = ["-i", sshKey, "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "HostKeyAlias=ipadbook-ipad",
                                   "-o", "ProxyCommand=/usr/bin/python3 -I \(dir)/usbmux_proxy.py \(ipadUDID) 22", "root@ipad-usb",
                                   "/var/jb/usr/bin/uiopen --bundleid com.ipadbook.padview"]
                    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run()
                } else if Date().timeIntervalSince(self.ctlLostAt!) > 40 { log("控制通道 40 秒未恢复 → 切到 iPad 模式"); self.ctlLostAt = nil; self.setFront(false) }
            }
        }
    }

    func writeState() {
        let s = "mode=\(mode.rawValue)\nrouting=\(routing ? "on" : "off")\nlink=\(link.isUp ? link.route : "down")\nexternal=\(hasExternalDisplay())\nctl=\(ctl.isUp ? ctl.route : "down")\nipad_front=\(ipadFront ? "PadView" : "other")\n"
        try? s.write(toFile: stateFile, atomically: true, encoding: .utf8)
        try? mode.rawValue.write(toFile: stateFile + ".mode", atomically: true, encoding: .utf8)
    }

    func setMode(_ m: Mode) {
        mode = m; manualHold = false
        log("mode -> \(m.rawValue)")
        if m != .auto { stopRouting(sound: false); link.close() }
        tick()
    }

    // 外接显示器（不含内屏、不含随航）
    func hasExternalDisplay() -> Bool {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        let sidecarNames = Set(NSScreen.screens.filter { $0.localizedName.localizedCaseInsensitiveContains("sidecar") }
            .compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        return ids.contains { CGDisplayIsBuiltin($0) == 0 && !sidecarNames.contains($0) && CGDisplayVendorNumber($0) != 0x1234 /* 我们的 iPad 虚拟屏 */ }
    }

    func desktopBounds() -> CGRect {
        var n: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetActiveDisplayList(n, &ids, &n)
        return ids.map { CGDisplayBounds($0) }.reduce(CGRect.null) { $0.union($1) }
    }

    /// 周期检查：auto + 无外接显示器 → 自动接管
    func tick() {
        defer { writeState() }
        ensureCtl()
        guard mode == .auto else { return }
        if ipadFront { if routing { stopRouting(sound: false) }; return }   // iPad 正在显示 Mac：键鼠留在 Mac
        let headless = !hasExternalDisplay()
        if headless && !routing && !manualHold && !connecting && Date() >= nextAttempt {
            connecting = true
            DispatchQueue.global().async {
                let ok = self.link.connect()
                DispatchQueue.main.async {
                    self.connecting = false
                    if ok && !self.ipadFront { self.startRouting(edge: false) } else if !ok { self.nextAttempt = Date().addingTimeInterval(5) }
                }
            }
        }
        // 有显示器、已回到 Mac、链路闲置过久 → 断开（iPad 上的"键盘"随之拔出，恢复屏幕键盘）
        if !headless && !routing && link.isUp && Date().timeIntervalSince(lastRouted) > linkIdle { link.close() }
    }

    func startRouting(edge: Bool) {
        guard !routing, link.isUp else { return }
        routing = true; viaEdge = edge; pushAcc = 0
        vx = edgeSide == "right" ? 0 : ipadWidth
        mods = 0; keys = []; buttons = 0
        CGAssociateMouseAndMouseCursorPosition(0)
        if !edge { NSSound(named: "Pop")?.play() }
        log("routing -> iPad via \(link.route)\(edge ? " (edge)" : "")")
        writeState()
    }

    func stopRouting(sound: Bool = true) {
        guard routing else { return }
        routing = false
        link.send([1, 0, 0, 0, 0, 0, 0, 0, 0]); link.send([2, 0, 0, 0, 0, 0, 0, 0])
        CGAssociateMouseAndMouseCursorPosition(1)
        lastRouted = Date()
        if viaEdge {   // 光标放回 Mac 屏幕边缘内侧
            let b = desktopBounds(), y = CGEvent(source: nil)?.location.y ?? b.midY
            CGWarpMouseCursorPosition(CGPoint(x: edgeSide == "right" ? b.maxX - 30 : b.minX + 30, y: y))
        }
        if sound { NSSound(named: "Bottle")?.play() }
        log("routing -> Mac")
        writeState()
    }

    func manualToggle() {
        if routing { stopRouting(); manualHold = true; return }
        manualHold = false
        DispatchQueue.global().async {
            let ok = self.link.connect()
            DispatchQueue.main.async {
                if ok { self.startRouting(edge: false) } else { NSSound(named: "Basso")?.play(); log("no route to iPad") }
            }
        }
    }

    func sendKbd() { link.send([1, mods, 0] + Array((keys + [0, 0, 0, 0, 0, 0]).prefix(6))) }

    func flagsToMods(_ raw: UInt64) -> UInt8 {
        var m: UInt8 = 0
        if raw & 0x1 != 0 { m |= 0x01 }; if raw & 0x2 != 0 { m |= 0x02 }
        if raw & 0x20 != 0 { m |= 0x04 }; if raw & 0x8 != 0 { m |= 0x08 }
        if raw & 0x2000 != 0 { m |= 0x10 }; if raw & 0x4 != 0 { m |= 0x20 }
        if raw & 0x40 != 0 { m |= 0x40 }; if raw & 0x10 != 0 { m |= 0x80 }
        return m
    }

    func sendMouse(dx: Int = 0, dy: Int = 0, wheel: Int = 0, pan: Int = 0) {
        func i16(_ v: Int) -> [UInt8] { let c = Int16(clamping: v); return [UInt8(truncatingIfNeeded: c), UInt8(truncatingIfNeeded: c >> 8)] }
        func i8(_ v: Int) -> UInt8 { UInt8(bitPattern: Int8(clamping: v)) }
        link.send([2, buttons] + i16(dx) + i16(dy) + [i8(wheel), i8(pan)])
    }

    /// Mac 端推边缘进入 iPad
    func checkEdgeEnter(_ e: CGEvent) {
        guard mode == .auto, !routing, !connecting, buttons == 0, !ipadFront else { return }   // Mac 模式（iPad 在显示 Mac）：光标推到边缘不切到 iPad，否则键鼠会被来回抢
        let dx = Double(e.getIntegerValueField(.mouseEventDeltaX))
        let b = desktopBounds(), x = e.location.x
        let atEdge = edgeSide == "right" ? (x >= b.maxX - 1 && dx > 0) : (x <= b.minX && dx < 0)
        if atEdge { pushAcc += abs(dx) } else { pushAcc = 0 }
        guard pushAcc > edgePush else { return }
        pushAcc = 0
        if link.isUp { startRouting(edge: true); return }
        connecting = true
        DispatchQueue.global().async {
            let ok = self.link.connect()
            DispatchQueue.main.async { self.connecting = false; if ok && !self.ipadFront { self.startRouting(edge: true) } }
        }
    }

    /// 返回 true 表示吞掉事件
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        let code = e.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyDown && code == 34 {
            let f = e.flags
            if f.contains(.maskControl) && f.contains(.maskAlternate) && f.contains(.maskCommand) {
                swallowKeyUp = 34
                DispatchQueue.main.async {
                    // 有控制通道：一键在"Mac 模式（iPad 显示 Mac）"和"iPad 模式"之间切换
                    if self.ctl.isUp { self.ctl.send(self.ipadFront ? "home" : "open"); self.manualHold = false }
                    else { self.manualToggle() }
                }
                return true
            }
        }
        if type == .keyUp, let s = swallowKeyUp, s == code { swallowKeyUp = nil; return true }
        guard routing else {
            if type == .mouseMoved { checkEdgeEnter(e) }
            return false
        }

        switch type {
        case .keyDown:
            if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
            if let u = keymap[code], !keys.contains(u) { keys.append(u); if keys.count > 6 { keys.removeFirst() }; sendKbd() }
        case .keyUp:
            if let u = keymap[code] { keys.removeAll { $0 == u }; sendKbd() }
        case .flagsChanged:
            if code == 57 { link.send([1, mods, 0, 0x39, 0, 0, 0, 0, 0]); link.send([1, mods, 0, 0, 0, 0, 0, 0, 0]); return true }
            if code == 63 { link.send([4, e.flags.contains(.maskSecondaryFn) ? 1 : 0]); return true }
            mods = flagsToMods(e.flags.rawValue); sendKbd()
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let rdx = Double(e.getIntegerValueField(.mouseEventDeltaX))
            let dx = rdx * pointerScale
            let dy = Double(e.getIntegerValueField(.mouseEventDeltaY)) * pointerScale
            sendMouse(dx: Int(dx.rounded()), dy: Int(dy.rounded()))
            if viaEdge && type == .mouseMoved {   // 估算 iPad 光标位置，推回边缘则回到 Mac
                vx = min(max(vx + dx, 0), ipadWidth)
                let back = edgeSide == "right" ? (vx <= 0 && rdx < 0) : (vx >= ipadWidth && rdx > 0)
                pushAcc = back ? pushAcc + abs(rdx) : 0
                if pushAcc > edgePush { pushAcc = 0; DispatchQueue.main.async { self.stopRouting(sound: false) } }
            }
        case .leftMouseDown: buttons |= 1; sendMouse()
        case .leftMouseUp: buttons &= ~1; sendMouse()
        case .rightMouseDown: buttons |= 2; sendMouse()
        case .rightMouseUp: buttons &= ~2; sendMouse()
        case .otherMouseDown: buttons |= 4; sendMouse()
        case .otherMouseUp: buttons &= ~4; sendMouse()
        case .scrollWheel:
            scrollAccY += e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) * scrollSign
            scrollAccX += e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) * scrollSign
            let wy = Int(scrollAccY / scrollStep), wx = Int(scrollAccX / scrollStep)
            if wy != 0 || wx != 0 {
                scrollAccY -= Double(wy) * scrollStep; scrollAccX -= Double(wx) * scrollStep
                sendMouse(wheel: wy, pan: -wx)
            }
        default:
            if type.rawValue == 14, let ns = NSEvent(cgEvent: e), ns.subtype.rawValue == 8 {
                let d1 = ns.data1
                let k = (d1 & 0xFFFF0000) >> 16, down = ((d1 & 0xFF00) >> 8) == 0xA
                if let u = mediamap[k] { link.send([3, UInt8(down ? u & 0xFF : 0), UInt8(down ? u >> 8 : 0)]) }
                return true
            }
            return false
        }
        return true
    }
}

// MARK: - main
let bridge = Bridge()
let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
if !AXIsProcessTrustedWithOptions(opts) { log("需要 辅助功能 权限") }
var mask: CGEventMask = 0
for t: CGEventType in [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp,
                       .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                       .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel] {
    mask |= CGEventMask(1) << t.rawValue
}
mask |= CGEventMask(1) << 14
guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                  eventsOfInterest: mask,
                                  callback: { _, type, e, _ in bridge.handle(type, e) ? nil : Unmanaged.passUnretained(e) },
                                  userInfo: nil) else {
    log("无法创建事件监听：请授予 辅助功能 和 输入监控 权限"); sleep(30); exit(1)
}
bridge.tap = tap
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
signal(SIGTERM) { _ in CGAssociateMouseAndMouseCursorPosition(1); if macMutedByUs, let d = defaultOutput() { setOutMute(d, false); try? FileManager.default.removeItem(atPath: muteFlag) }; exit(0) }

// 外部控制：notifyutil -p com.ipadbook.mackbd.{auto,sidecar,off,toggle}
let center = CFNotificationCenterGetDarwinNotifyCenter()
for name in ["auto", "sidecar", "off", "toggle", "open", "home"] {
    CFNotificationCenterAddObserver(center, nil, { _, _, n, _, _ in
        let s = (n?.rawValue as String?) ?? ""
        DispatchQueue.main.async {
            switch s.components(separatedBy: ".").last {
            case "auto": bridge.setMode(.auto)
            case "sidecar": bridge.setMode(.sidecar)
            case "off": bridge.setMode(.off)
            case "toggle": bridge.manualToggle()
            case "open": bridge.setMode(.auto); bridge.ctl.send("open")
            case "home": bridge.setMode(.auto); bridge.ctl.send("home")
            default: break
            }
        }
    }, "com.ipadbook.mackbd.\(name)" as CFString, nil, .deliverImmediately)
}
// 显示器插拔时立即重新判断
CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
    if !flags.contains(.beginConfigurationFlag) { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { bridge.tick() } }
}, nil)
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in bridge.tick() }
log("MacKBD ready, mode=\(bridge.mode.rawValue)")
NSApplication.shared.setActivationPolicy(.prohibited)
bridge.tick()
CFRunLoopRun()
