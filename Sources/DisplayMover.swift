// DisplayMover — 菜单栏小工具：一键把窗口搬到另一块显示器，并可软断开外接屏
// 编译：swiftc -O -o DisplayMover Sources/DisplayMover.swift   （或直接 ./build.sh）
// 需要：系统设置 → 隐私与安全性 → 辅助功能 里勾选本程序（首次运行会弹出提示）
//
// 说明：
// - 窗口移动用纯 AppKit + CoreGraphics + Accessibility 实现，不依赖第三方库。
// - “断开外接屏 / 重新连接”调用 BetterDisplay 的命令行接口（可选，需已装 BetterDisplay，
//   并在 设置 → 应用程序 → 集成与 AI 里保持 “Enable CLI and MCP access” 开启）。
//   没装 BetterDisplay 时，移动窗口功能不受影响。

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - 显示器

struct DisplayInfo {
    let id: CGDirectDisplayID
    let name: String
    let bounds: CGRect      // 全局坐标（原点左上）
    let isBuiltin: Bool
}

enum DisplayTool {
    static func id(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static func cgBounds(_ screen: NSScreen) -> CGRect {
        CGDisplayBounds(id(of: screen))
    }

    static func infos() -> [DisplayInfo] {
        NSScreen.screens.map { s in
            let did = id(of: s)
            return DisplayInfo(id: did, name: s.localizedName, bounds: s.frame, isBuiltin: CGDisplayIsBuiltin(did) != 0)
        }
    }

    static func screen(id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { DisplayTool.id(of: $0) == id }
    }
}

// MARK: - 窗口（CoreGraphics 窗口列表，读取不需要辅助功能权限）

struct WindowItem {
    let owner: String
    let pid: pid_t
    let bounds: CGRect
    let isOnScreen: Bool
}

enum WindowTool {
    static func list() -> [WindowItem] {
        guard let raw = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var out: [WindowItem] = []
        for d in raw {
            guard let layer = d[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            let b = d[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let rect = CGRect(x: b["X"] as? CGFloat ?? 0, y: b["Y"] as? CGFloat ?? 0,
                              width: b["Width"] as? CGFloat ?? 0, height: b["Height"] as? CGFloat ?? 0)
            if rect.width < 20 || rect.height < 20 { continue }
            out.append(WindowItem(
                owner: d[kCGWindowOwnerName as String] as? String ?? "?",
                pid: d[kCGWindowOwnerPID as String] as? pid_t ?? 0,
                bounds: rect,
                isOnScreen: (d[kCGWindowIsOnscreen as String] as? Bool) ?? false
            ))
        }
        return out
    }

    /// 给定矩形，找出与它重叠面积最大的屏幕；完全不重叠则取中心最近的屏幕
    static func screen(for rect: CGRect) -> NSScreen? {
        var best: (NSScreen, CGFloat)? = nil
        for s in NSScreen.screens {
            let inter = DisplayTool.cgBounds(s).intersection(rect)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > 0, area > (best?.1 ?? 0) { best = (s, area) }
        }
        if let b = best { return b.0 }
        let c = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.min { a, b in
            let da = DisplayTool.cgBounds(a).midX - c.x
            let db = DisplayTool.cgBounds(b).midX - c.x
            return abs(da) < abs(db)
        }
    }

    static func nextScreen(after current: NSScreen?) -> NSScreen? {
        let all = NSScreen.screens
        guard all.count > 1 else { return nil }
        guard let cur = current, let idx = all.firstIndex(of: cur) else { return all.first }
        return all[(idx + 1) % all.count]
    }

    /// 计算目标矩形：按相对比例映射，过大则缩到目标屏内，并保证完全在目标屏内
    static func targetRect(for old: CGRect, on dest: NSScreen) -> CGRect {
        let dst = DisplayTool.cgBounds(dest)
        let src = screen(for: old).map { DisplayTool.cgBounds($0) } ?? old
        var r = old
        if src.width > 0, src.height > 0 {
            let relX = (old.origin.x - src.origin.x) / src.width
            let relY = (old.origin.y - src.origin.y) / src.height
            r.origin.x = dst.origin.x + relX * dst.width
            r.origin.y = dst.origin.y + relY * dst.height
        }
        r.size.width = min(old.width, dst.width)
        r.size.height = min(old.height, dst.height)
        if r.maxX > dst.maxX { r.origin.x = dst.maxX - r.width }
        if r.maxY > dst.maxY { r.origin.y = dst.maxY - r.height }
        if r.minX < dst.minX { r.origin.x = dst.minX }
        if r.minY < dst.minY { r.origin.y = dst.minY }
        return r
    }

    static func trusted() -> Bool { AXIsProcessTrusted() }

    static func promptTrust() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// 用辅助功能 API 找到 pid 下与给定矩形匹配的窗口并搬到 newRect（AX 坐标原点左上，与 CG 一致）
    static func moveWindow(pid: pid_t, old: CGRect, to newRect: CGRect) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else { return false }
        var candidates: [(AXUIElement, CGPoint, CGSize, Int)] = []
        for w in windows {
            var posVal: CFTypeRef?
            var sizeVal: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posVal)
            AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeVal)
            var pos = CGPoint.zero
            var size = CGSize.zero
            if let pv = posVal { AXValueGetValue(pv as! AXValue, .cgPoint, &pos) }
            if let sv = sizeVal { AXValueGetValue(sv as! AXValue, .cgSize, &size) }
            // 距离度量：位置差 + 大小差
            let dist = abs(pos.x - old.origin.x) + abs(pos.y - old.origin.y)
                + abs(size.width - old.width) + abs(size.height - old.height)
            candidates.append((w, pos, size, Int(dist)))
        }
        candidates.sort { $0.3 < $1.3 }
        guard let best = candidates.first else { return false }
        let w = best.0
        // 先设大小再设位置（避免大窗口被屏幕边界夹回）
        var s = newRect.size
        if let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
        var p = newRect.origin
        if let pv = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
        return true
    }
}

// MARK: - BetterDisplay 桥接（断开 / 重连外接屏）

enum BetterDisplay {
    static func cliPath() -> String? {
        let candidates = [
            "/usr/local/bin/betterdisplaycli",
            "/opt/homebrew/bin/betterdisplaycli",
            "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var available: Bool { cliPath() != nil }

    static func run(_ args: [String]) -> (Int32, String) {
        guard let cli = cliPath() else { return (-1, "未找到 betterdisplaycli") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func setConnected(name: String, on: Bool) -> (Int32, String) {
        run(["set", "-name=\(name)", "-connected=\(on ? "on" : "off")"])
    }
}

// MARK: - App 委托

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var lastExternalName: String?
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "DisplayMover")
            b.toolTip = "DisplayMover：把窗口搬到另一块屏"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuild(menu)

        // 单文件可执行没有 bundle，不能弹系统通知；改用菜单栏下方的瞬时提示（见 notify）
        if !WindowTool.trusted() { WindowTool.promptTrust() }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, let menu = self.statusItem.menu else { return }
            self.rebuild(menu)
        }
    }

    func menuWillOpen(_ menu: NSMenu) { rebuild(menu) }

    func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let screens = DisplayTool.infos()
        let trusted = WindowTool.trusted()

        let head = NSMenuItem(title: "显示器：\(screens.map { $0.name }.joined(separator: " / "))", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())

        let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "前台应用"
        let moveFront = NSMenuItem(title: "把「\(frontName)」窗口搬到另一块屏", action: #selector(moveFrontWindow), keyEquivalent: "m")
        moveFront.keyEquivalentModifierMask = [.command, .option]
        moveFront.target = self
        moveFront.isEnabled = trusted && screens.count > 1
        menu.addItem(moveFront)

        let moveMouse = NSMenuItem(title: "把鼠标下的窗口搬到另一块屏", action: #selector(moveMouseWindow), keyEquivalent: "")
        moveMouse.target = self
        moveMouse.isEnabled = trusted && screens.count > 1
        menu.addItem(moveMouse)

        if screens.count > 1 {
            for (i, s) in screens.enumerated() {
                guard let t = screens.first(where: { $0.id != s.id }) else { continue }
                let item = NSMenuItem(title: "把「\(s.name)」上的所有窗口搬到「\(t.name)」", action: #selector(moveAllFrom(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                item.isEnabled = trusted
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        if BetterDisplay.available {
            let ext = screens.first { !$0.isBuiltin }
            if let e = ext {
                lastExternalName = e.name
                let dis = NSMenuItem(title: "断开外接屏「\(e.name)」", action: #selector(disconnectExternal(_:)), keyEquivalent: "")
                dis.representedObject = e.name
                dis.target = self
                menu.addItem(dis)
            } else if let last = lastExternalName {
                let re = NSMenuItem(title: "重新连接「\(last)」", action: #selector(reconnectExternal(_:)), keyEquivalent: "")
                re.representedObject = last
                re.target = self
                menu.addItem(re)
            }
            let all = NSMenuItem(title: "断开所有非主屏", action: #selector(disconnectAllButMain), keyEquivalent: "")
            all.target = self
            menu.addItem(all)
        } else {
            let hint = NSMenuItem(title: "未找到 BetterDisplay（断开外接屏需要它）", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(.separator())
        if !trusted {
            let warn = NSMenuItem(title: "⚠︎ 需要辅助功能权限（点击授权）", action: #selector(requestTrust), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
        }
        let refresh = NSMenuItem(title: "刷新", action: #selector(refresh), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let quit = NSMenuItem(title: "退出 DisplayMover", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    // MARK: 动作

    @objc func refresh() { if let m = statusItem.menu { rebuild(m) } }
    @objc func requestTrust() { WindowTool.promptTrust() }

    /// 前台 app 可见的最大窗口
    func frontWindowItem() -> WindowItem? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let wins = WindowTool.list().filter { $0.pid == pid && $0.isOnScreen }
        return wins.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    @objc func moveFrontWindow() {
        guard let w = frontWindowItem() else { notify("没有找到前台窗口"); return }
        move(item: w)
    }

    @objc func moveMouseWindow() {
        let loc = NSEvent.mouseLocation
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let pt = CGPoint(x: loc.x, y: primaryH - loc.y)
        guard let w = WindowTool.list().first(where: { $0.isOnScreen && $0.bounds.contains(pt) }) else {
            notify("鼠标下没有窗口"); return
        }
        move(item: w)
    }

    func move(item w: WindowItem) {
        guard let cur = WindowTool.screen(for: w.bounds), let dest = WindowTool.nextScreen(after: cur) else {
            notify("只有一块屏幕，无需移动"); return
        }
        let newRect = WindowTool.targetRect(for: w.bounds, on: dest)
        if WindowTool.moveWindow(pid: w.pid, old: w.bounds, to: newRect) {
            notify("已把「\(w.owner)」搬到 \(dest.localizedName)")
        } else {
            notify("移动失败：请确认已授予辅助功能权限")
        }
    }

    @objc func moveAllFrom(_ sender: NSMenuItem) {
        let screens = DisplayTool.infos()
        guard sender.tag < screens.count else { return }
        let src = screens[sender.tag]
        guard let destInfo = screens.first(where: { $0.id != src.id }),
              let dest = DisplayTool.screen(id: destInfo.id),
              let srcScreen = DisplayTool.screen(id: src.id) else { return }
        let srcRect = DisplayTool.cgBounds(srcScreen)
        let wins = WindowTool.list().filter { $0.isOnScreen && srcRect.contains($0.bounds) }
        var moved = 0
        for w in wins where WindowTool.moveWindow(pid: w.pid, old: w.bounds, to: WindowTool.targetRect(for: w.bounds, on: dest)) {
            moved += 1
        }
        notify("已移动 \(moved) 个窗口到 \(dest.localizedName)")
    }

    @objc func disconnectExternal(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        lastExternalName = name
        let (code, out) = BetterDisplay.setConnected(name: name, on: false)
        notify(code == 0 ? "已断开「\(name)」" : "断开失败：\(out.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    @objc func reconnectExternal(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let (code, out) = BetterDisplay.setConnected(name: name, on: true)
        notify(code == 0 ? "已重新连接「\(name)」" : "重连失败：\(out.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    @objc func disconnectAllButMain() {
        let (code, _) = BetterDisplay.run(["perform", "-disconnectAllButMain"])
        notify(code == 0 ? "已断开所有非主屏" : "断开失败（退出码 \(code)）")
    }

    func notify(_ text: String) {
        NSLog("DisplayMover: \(text)")
        // 在菜单栏按钮下方闪一条提示，1.8 秒后消失
        if let b = statusItem.button {
            let label = NSTextField(labelWithString: text)
            label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            label.textColor = .labelColor
            label.sizeToFit()
            let w = label.frame.width + 20, h = label.frame.height + 10
            let win = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            win.level = .statusBar
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = true
            let bg = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
            bg.wantsLayer = true
            bg.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor
            bg.layer?.cornerRadius = 8
            label.frame = NSRect(x: 10, y: 5, width: label.frame.width, height: label.frame.height)
            bg.addSubview(label)
            win.contentView = bg
            if let screen = b.window?.screen ?? NSScreen.main {
                let f = screen.visibleFrame
                win.setFrameOrigin(NSPoint(x: f.maxX - w - 12, y: f.maxY - h - 4))
            }
            win.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { win.orderOut(nil) }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
