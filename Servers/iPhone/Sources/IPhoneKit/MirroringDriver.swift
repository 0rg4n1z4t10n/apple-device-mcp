import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MCPKit
import ScreenCaptureKit

/// Sees and drives the phone through the iPhone Mirroring app (macOS 15+, iOS 18+): the window
/// is captured with ScreenCaptureKit and input is posted as ordinary mouse and keyboard events.
public final class MirroringDriver: PhoneDriver {
    public static let bundleIdentifier = "com.apple.ScreenContinuity"
    public let name = "iphone-mirroring"

    /// Put the Mac's pointer back where it was after each gesture.
    public var restoreCursor = true
    /// Bring iPhone Mirroring to the front before input. Events go to the frontmost window.
    public var activateBeforeInput = true

    public enum DragMode: String { case auto, mouse, wheel }
    /// How swipes are sent. Since macOS 26, iPhone Mirroring ignores synthetic vertical mouse
    /// drags, so `auto` sends vertical swipes as trackpad-style scroll gestures and the rest as drags.
    public var dragMode: DragMode = .auto
    /// Flip the scroll gesture direction if swipes scroll the wrong way on this Mac.
    public var invertWheel = false

    private let source = CGEventSource(stateID: .hidSystemState)
    private lazy var keyMap: [Character: KeyboardLayout.Stroke] = KeyboardLayout.currentMap()

    public init() {}

    struct WindowInfo {
        let id: CGWindowID
        let frame: CGRect
        let onScreen: Bool
        let title: String?
    }

    // MARK: Locating the app and its window

    func runningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).first
    }

    func ensureRunning() async throws -> NSRunningApplication {
        if let app = runningApp() { return app }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier) else {
            throw ToolError("iPhone Mirroring isn't installed. It needs macOS 15 or later, an Apple silicon or T2 Mac, and an iPhone on iOS 18 or later signed in to the same Apple Account.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        // Give it time to connect and draw the phone.
        for _ in 0..<40 {
            if window(pid: app.processIdentifier) != nil { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return app
    }

    func window(pid: pid_t) -> WindowInfo? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var best: WindowInfo?
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  let number = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  frame.width >= 120, frame.height >= 200
            else { continue }
            let info = WindowInfo(id: CGWindowID(number), frame: frame,
                                  onScreen: (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                                  title: w[kCGWindowName as String] as? String)
            if let b = best {
                // Prefer on-screen windows, then the biggest.
                if (info.onScreen && !b.onScreen) || (info.onScreen == b.onScreen && info.frame.width * info.frame.height > b.frame.width * b.frame.height) {
                    best = info
                }
            } else {
                best = info
            }
        }
        return best
    }

    func locate() async throws -> (NSRunningApplication, WindowInfo) {
        let app = try await ensureRunning()
        if app.isHidden { _ = app.unhide() }
        guard let win = window(pid: app.processIdentifier) else {
            throw ToolError("iPhone Mirroring is running but has no window. Open it and connect to your iPhone (keep the iPhone locked and nearby).")
        }
        if !win.onScreen {
            _ = app.activate()
            try await Task.sleep(nanoseconds: 400_000_000)
            if let again = window(pid: app.processIdentifier) { return (app, again) }
        }
        return (app, win)
    }

    func prepareForInput() async throws -> WindowInfo {
        try Permissions.requireAccessibility()
        let (app, win) = try await locate()
        if activateBeforeInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            _ = app.activate()
            try await Task.sleep(nanoseconds: 350_000_000)
        }
        // Re-read the frame: activation can move or resize the window.
        return window(pid: app.processIdentifier) ?? win
    }

    func screenPoint(_ p: Point, in frame: CGRect) -> CGPoint {
        // Stay a point inside the edges so the window frame itself is never hit.
        let x = frame.minX + 1 + min(max(p.x, 0), 1) * (frame.width - 2)
        let y = frame.minY + 1 + min(max(p.y, 0), 1) * (frame.height - 2)
        return CGPoint(x: x, y: y)
    }

    // MARK: PhoneDriver

    public func status() async -> [String: JSONValue] {
        var s: [String: JSONValue] = [
            "backend": .string(name),
            "accessibilityPermission": .bool(Permissions.accessibility),
            "screenRecordingPermission": .bool(Permissions.screenRecording),
            "installed": .bool(NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier) != nil),
        ]
        if let app = runningApp() {
            s["running"] = true
            s["frontmost"] = .bool(NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier)
            if let w = window(pid: app.processIdentifier) {
                s["window"] = [
                    "x": .double(w.frame.minX), "y": .double(w.frame.minY),
                    "width": .double(w.frame.width), "height": .double(w.frame.height),
                    "onScreen": .bool(w.onScreen),
                ]
            } else {
                s["window"] = .null
            }
        } else {
            s["running"] = false
        }
        return s
    }

    public func capture() async throws -> Capture {
        try Permissions.requireScreenRecording()
        let (_, win) = try await locate()
        let image: CGImage
        do {
            image = try await captureWithScreenCaptureKit(win)
        } catch {
            image = try captureWithScreencapture(win)
        }
        return Capture(image: image, size: Size(width: Double(win.frame.width), height: Double(win.frame.height)))
    }

    func captureWithScreenCaptureKit(_ win: WindowInfo) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let scWindow = content.windows.first(where: { $0.windowID == win.id }) else {
            throw ToolError("ScreenCaptureKit can't see the iPhone Mirroring window.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int((filter.contentRect.width * scale).rounded()))
        config.height = max(1, Int((filter.contentRect.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    func captureWithScreencapture(_ win: WindowInfo) throws -> CGImage {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("iphone-mcp-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let r = try ProcessRunner().run("/usr/sbin/screencapture", ["-x", "-o", "-l", String(win.id), "-t", "png", tmp.path], timeout: 15)
        guard r.status == 0, let data = try? Data(contentsOf: tmp) else {
            throw ToolError("Couldn't capture the iPhone Mirroring window: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return try ImageCodec.decode(data)
    }

    public func tap(at p: Point, count: Int) async throws {
        let win = try await prepareForInput()
        let pt = screenPoint(p, in: win.frame)
        try await withCursorRestored {
            postMouse(.mouseMoved, pt)
            try await pause(0.04)
            for i in 1...max(1, count) {
                postMouse(.leftMouseDown, pt, clickState: Int64(i))
                try await pause(0.06)
                postMouse(.leftMouseUp, pt, clickState: Int64(i))
                try await pause(0.08)
            }
        }
    }

    public func longPress(at p: Point, duration: Double) async throws {
        let win = try await prepareForInput()
        let pt = screenPoint(p, in: win.frame)
        try await withCursorRestored {
            postMouse(.mouseMoved, pt)
            try await pause(0.04)
            postMouse(.leftMouseDown, pt)
            try await pause(duration)
            postMouse(.leftMouseUp, pt)
        }
    }

    public func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws {
        let win = try await prepareForInput()
        let start = screenPoint(a, in: win.frame)
        let end = screenPoint(b, in: win.frame)
        let dx = Double(end.x - start.x), dy = Double(end.y - start.y)
        let vertical = abs(dy) > abs(dx)
        if dragMode == .wheel || (dragMode == .auto && vertical && hold < 0.05) {
            try await wheelSwipe(at: start, dx: dx, dy: dy, duration: duration)
            return
        }
        let steps = max(8, Int(duration * 60))
        let path = CoordinateMapper.path(from: Point(x: Double(start.x), y: Double(start.y)),
                                         to: Point(x: Double(end.x), y: Double(end.y)), steps: steps)
        try await withCursorRestored {
            postMouse(.mouseMoved, start)
            try await pause(0.04)
            postMouse(.leftMouseDown, start)
            try await pause(max(0.02, hold))
            for p in path.dropFirst() {
                postMouse(.leftMouseDragged, CGPoint(x: p.x, y: p.y))
                try await pause(max(0.005, duration / Double(steps)))
            }
            try await pause(0.03)
            postMouse(.leftMouseUp, end)
        }
    }

    /// A two-finger trackpad scroll that moves content the way a finger swipe of (dx, dy) would.
    func wheelSwipe(at start: CGPoint, dx: Double, dy: Double, duration: Double) async throws {
        let sign: Double = invertWheel ? -1 : 1
        let steps = max(6, Int(duration * 60))
        try await withCursorRestored {
            postMouse(.mouseMoved, start)
            try await pause(0.05)
            postScroll(at: start, dx: 0, dy: 0, phase: 1) // began
            var sentX = 0, sentY = 0
            for i in 1...steps {
                let tx = Int((sign * dx * Double(i) / Double(steps)).rounded())
                let ty = Int((sign * dy * Double(i) / Double(steps)).rounded())
                postScroll(at: start, dx: Int32(tx - sentX), dy: Int32(ty - sentY), phase: 2) // changed
                sentX = tx
                sentY = ty
                try await pause(max(0.005, duration / Double(steps)))
            }
            postScroll(at: start, dx: 0, dy: 0, phase: 4) // ended
            try await pause(0.1)
        }
    }

    func postScroll(at p: CGPoint, dx: Int32, dy: Int32, phase: Int64) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.location = p
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        e.post(tap: .cghidEventTap)
    }

    public func typeText(_ text: String) async throws {
        _ = try await prepareForInput()
        for part in TypingPlan.plan(text) {
            switch part {
            case .key(let k):
                postKey(k.keyCode, flags: [])
            case .text(let s):
                for ch in s {
                    if let stroke = keyMap[ch] {
                        postKey(stroke.keyCode, flags: stroke.flags)
                    } else {
                        postUnicode(String(ch))
                    }
                    try await pause(0.012)
                }
            }
            try await pause(0.02)
        }
    }

    public func press(_ key: NamedKey, modifiers: Modifiers) async throws {
        _ = try await prepareForInput()
        postKey(key.keyCode, flags: Self.flags(modifiers))
    }

    public func goHome() async throws { try await menuCommand("1", keyCode: 18) }
    public func appSwitcher() async throws { try await menuCommand("2", keyCode: 19) }
    public func spotlight() async throws { try await menuCommand("3", keyCode: 20) }
    /// Control Center is View > Control Center (⌘4) on macOS 27 and later.
    public func controlCenter() async throws { try await menuCommand("4", keyCode: 21) }

    public func launch(bundleId: String) async throws -> Bool { false }

    // MARK: Event helpers

    static func flags(_ m: Modifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        return f
    }

    func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    func withCursorRestored(_ body: () async throws -> Void) async throws {
        let saved = CGEvent(source: nil)?.location
        defer {
            if restoreCursor, let saved {
                CGWarpMouseCursorPosition(saved)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
        }
        try await body()
    }

    func postMouse(_ type: CGEventType, _ point: CGPoint, clickState: Int64 = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clickState)
        e.post(tap: .cghidEventTap)
    }

    func postKey(_ code: UInt16, flags: CGEventFlags) {
        let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
            (.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59),
        ]
        var held: CGEventFlags = []
        for (flag, keyCode) in modifierKeys where flags.contains(flag) {
            held.insert(flag)
            postRawKey(keyCode, down: true, flags: held)
        }
        postRawKey(CGKeyCode(code), down: true, flags: flags)
        postRawKey(CGKeyCode(code), down: false, flags: flags)
        for (flag, keyCode) in modifierKeys.reversed() where flags.contains(flag) {
            held.remove(flag)
            postRawKey(keyCode, down: false, flags: held)
        }
    }

    func postRawKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        e.post(tap: .cghidEventTap)
        usleep(6000)
    }

    func postUnicode(_ s: String) {
        var units = Array(s.utf16)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            e.post(tap: .cghidEventTap)
            usleep(6000)
        }
    }

    /// Runs an iPhone Mirroring menu command (View > Home Screen is ⌘1, App Switcher ⌘2,
    /// Spotlight ⌘3). It presses the menu item through Accessibility, which works with any
    /// keyboard layout and language, and falls back to the key shortcut.
    func menuCommand(_ cmdChar: String, keyCode: UInt16) async throws {
        _ = try await prepareForInput()
        if let app = runningApp(), pressMenuItem(pid: app.processIdentifier, cmdChar: cmdChar) {
            try await pause(0.3)
            return
        }
        postKey(keyCode, flags: .maskCommand)
        try await pause(0.3)
    }

    func pressMenuItem(pid: pid_t, cmdChar: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = axElement(app, kAXMenuBarAttribute) else { return false }
        for barItem in axChildren(menuBar) {
            for menu in axChildren(barItem) {
                for item in axChildren(menu) {
                    guard let ch = axValue(item, "AXMenuItemCmdChar") as? String,
                          ch.caseInsensitiveCompare(cmdChar) == .orderedSame
                    else { continue }
                    // 0 means the Command key alone.
                    let mods = (axValue(item, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue ?? 0
                    guard mods == 0 else { continue }
                    if let enabled = axValue(item, kAXEnabledAttribute) as? Bool, !enabled { return false }
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    func axElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = axValue(element, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    func axChildren(_ element: AXUIElement) -> [AXUIElement] {
        (axValue(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
}
