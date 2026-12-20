// touch2mouse v2: 10-point multitouch + trackpad-style gestures for a USB HID touchscreen on macOS.
//
// Reads raw Windows-style multitouch reports (usage page 0x0D) and synthesizes:
//   1 finger : tap = click, double tap = double click, drag = drag, long press = right click
//   2 fingers: scroll (with phases + momentum, so it behaves like a trackpad: rubber-band, swipe between
//              pages in Safari, etc.), pinch = zoom, twist = rotate, tap = right click
//   3-4 fingers: swipe up = Mission Control, down = App Exposé, left/right = switch Space
//
// Flags: --probe            log parsed contacts, post nothing
//        --dry-run          run the engine but print events instead of posting them
//        --simulate         feed scripted gestures into the engine (dry-run), then exit
//        --seconds N        exit after N seconds
//        --display-vendor 0xNNNN --display-model 0xNNNN   pick the touch display (default Slice20, else first external)
//        --swap-xy --flip-x --flip-y   fix touch orientation
//        --invert-scroll --invert-rotate   flip directions     --scroll-gain F --pinch-gain F
import Foundation
import IOKit.hid
import CoreGraphics
import ApplicationServices
import AppKit

// MARK: - options
let args = CommandLine.arguments
func hasFlag(_ f: String) -> Bool { args.contains(f) }
func strArg(_ f: String) -> String? {
    guard let i = args.firstIndex(of: f), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func intArg(_ f: String) -> Int? {
    guard let s = strArg(f) else { return nil }
    return s.hasPrefix("0x") ? Int(s.dropFirst(2), radix: 16) : Int(s)
}
func dblArg(_ f: String) -> Double? { strArg(f).flatMap { Double($0) } }

let verbose = hasFlag("--verbose")
func log(_ m: String) { if verbose { print(m) } }
let simulate = hasFlag("--simulate")
let probeMode = hasFlag("--probe")
let dryRun = hasFlag("--dry-run") || simulate
let swapXY = hasFlag("--swap-xy"), flipX = hasFlag("--flip-x"), flipY = hasFlag("--flip-y")
let scrollSign = hasFlag("--invert-scroll") ? -1.0 : 1.0
let navSwipes = !hasFlag("--no-swipe-nav")
let rotateSign = hasFlag("--invert-rotate") ? -1.0 : 1.0
let scrollGain = dblArg("--scroll-gain") ?? 1.0
let pinchGain = dblArg("--pinch-gain") ?? 1.0
let wantVendor = intArg("--display-vendor") ?? 0x220e, wantModel = intArg("--display-model") ?? 0x3567

// Tuning (screen points; the panel is ~5.6 pt/mm)
let tapSlop: CGFloat = 14          // finger jitter allowed during a tap / long press
let dragDelay = 0.08               // wait this long before a one-finger move becomes a drag (lets a 2nd finger land)
let longPressTime = 0.6
let twoFingerTapMax = 0.35
let twoDecide: Double = 14         // movement before a two-finger gesture is classified
let gestureGate: Double = 14       // extra movement before pinch/rotate events start
let swipeThreshold: Double = 100   // 3/4-finger swipe distance
let momentumDecay = 0.955          // per 60 Hz frame
let momentumMinSpeed = 25.0, momentumStartSpeed = 120.0

// MARK: - clock (virtual during --simulate)
var simTime: Double? = nil
func nowTime() -> Double { simTime ?? CFAbsoluteTimeGetCurrent() }

// MARK: - geometry
var xMax = 2496.0, yMax = 1680.0
var rawValueEvents = 0, reportCount = 0
var pendingSeconds: Double? = nil
func firstTouchSeen() {
    guard let s = pendingSeconds else { return }
    pendingSeconds = nil
    print("first touch seen; recording for \(Int(s))s")
    DispatchQueue.main.asyncAfter(deadline: .now() + s) { print("done; raw value events: \(rawValueEvents), reports received: \(reportCount)"); exit(0) }
}
var cachedBounds: CGRect?, cachedAt = 0.0
func touchDisplayBounds() -> CGRect? {
    let now = CFAbsoluteTimeGetCurrent()
    if let b = cachedBounds, now - cachedAt < 1 { return b }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    var found: CGRect?, fallback: CGRect?
    for id in ids.prefix(Int(n)) where CGDisplayIsBuiltin(id) == 0 {
        if Int(CGDisplayVendorNumber(id)) == wantVendor && Int(CGDisplayModelNumber(id)) == wantModel { found = CGDisplayBounds(id); break }
        if fallback == nil { fallback = CGDisplayBounds(id) }
    }
    cachedBounds = found ?? fallback; cachedAt = now
    return cachedBounds
}
func mapPoint(fx: Double, fy: Double) -> CGPoint? {
    guard let r = touchDisplayBounds() else { return nil }
    var x = fx, y = fy
    if swapXY { swap(&x, &y) }
    if flipX { x = 1 - x }
    if flipY { y = 1 - y }
    x = min(max(x, 0), 1); y = min(max(y, 0), 1)
    return CGPoint(x: r.minX + x * (r.width - 1), y: r.minY + y * (r.height - 1))
}
func centroid(_ p: [CGPoint]) -> CGPoint {
    CGPoint(x: p.map { $0.x }.reduce(0, +) / CGFloat(p.count), y: p.map { $0.y }.reduce(0, +) / CGFloat(p.count))
}
func dist(_ a: CGPoint, _ b: CGPoint) -> Double { Double(hypot(a.x - b.x, a.y - b.y)) }
func angle(_ a: CGPoint, _ b: CGPoint) -> Double { Double(atan2(b.y - a.y, b.x - a.x)) }
func angleDelta(_ a: Double, _ b: Double) -> Double {
    var d = a - b
    while d > .pi { d -= 2 * .pi }
    while d < -.pi { d += 2 * .pi }
    return d
}

// MARK: - event output
let typeNames: [CGEventType: String] = [.leftMouseDown: "leftDown", .leftMouseUp: "leftUp", .leftMouseDragged: "leftDrag",
                                         .rightMouseDown: "rightDown", .rightMouseUp: "rightUp", .mouseMoved: "move"]
func post(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, state: Int64 = 1) {
    if dryRun { print("MOUSE \(typeNames[type] ?? "?") (\(Int(p.x)),\(Int(p.y))) click#\(state)"); return }
    guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    e.setIntegerValueField(.mouseEventClickState, value: state)
    e.post(tap: .cghidEventTap)
}
var lastClickTime = 0.0, lastClickPt = CGPoint.zero, clickCount: Int64 = 0
func click(at p: CGPoint) {
    let t = nowTime()
    if t - lastClickTime < 0.45 && dist(p, lastClickPt) < 30 { clickCount += 1 } else { clickCount = 1 }
    lastClickTime = t; lastClickPt = p
    post(.leftMouseDown, p, state: clickCount); post(.leftMouseUp, p, state: clickCount)
}
func rightClick(at p: CGPoint) {
    post(.rightMouseDown, p, button: .right); post(.rightMouseUp, p, button: .right)
}

var scrollRemX = 0.0, scrollRemY = 0.0
// phase: 1 began 2 changed 4 ended (user scroll) ; momentum: 1 begin 2 continue 3 end
func emitScroll(dx: Double, dy: Double, phase: Int64, momentum: Int64) {
    scrollRemX += dx * scrollGain * scrollSign
    scrollRemY += dy * scrollGain * scrollSign
    let ix = Int32(scrollRemX.rounded(.towardZero)), iy = Int32(scrollRemY.rounded(.towardZero))
    scrollRemX -= Double(ix); scrollRemY -= Double(iy)
    if dryRun { print("SCROLL phase=\(phase) momentum=\(momentum) dx=\(ix) dy=\(iy)"); return }
    guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) else { return }
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(iy))
    e.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(ix))
    e.post(tap: .cghidEventTap)
}

// Trackpad gesture events: CGEvent type 29, field 110 = IOHID event type (8 zoom, 5 rotate),
// field 113 = value, field 132 = phase (1 began, 2 changed, 4 ended). Verified offline via NSEvent(cgEvent:).
func emitGesture(hid: Int64, value: Double, phase: Int64, at p: CGPoint) {
    if dryRun { print("GESTURE \(hid == 8 ? "magnify" : "rotate") value=\(String(format: "%.4f", value)) phase=\(phase)"); return }
    guard let e = CGEvent(source: nil), let t = CGEventType(rawValue: 29),
          let fType = CGEventField(rawValue: 110), let fVal = CGEventField(rawValue: 113), let fPhase = CGEventField(rawValue: 132) else { return }
    e.type = t
    e.location = p
    e.setIntegerValueField(fType, value: hid)
    e.setDoubleValueField(fVal, value: value)
    e.setIntegerValueField(fPhase, value: phase)
    e.post(tap: .cghidEventTap)
}

func emitKey(_ code: CGKeyCode, flags: CGEventFlags, label: String) {
    log("KEY \(label)")
    if dryRun { print("KEY \(label)"); return }
    let table: [(CGKeyCode, CGEventFlags)] = [(59, .maskControl), (58, .maskAlternate), (56, .maskShift), (55, .maskCommand)]
    var cum: CGEventFlags = []
    var held: [(CGKeyCode, CGEventFlags)] = []
    func modEvent(_ k: CGKeyCode, _ f: CGEventFlags) {
        guard let e = CGEvent(source: nil) else { return }
        e.type = .flagsChanged
        e.setIntegerValueField(.keyboardEventKeycode, value: Int64(k))
        e.flags = f
        e.post(tap: .cghidEventTap)
    }
    for (k, f) in table where flags.contains(f) { cum.insert(f); held.append((k, f)); modEvent(k, cum) }
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }
    for (k, f) in held.reversed() { cum.remove(f); modEvent(k, cum) }
}

func openApp(_ name: String, label: String) {
    log("OPEN \(label)")
    if dryRun { print("OPEN \(label)"); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", name]
    try? p.run()
}

let navBundles: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "org.mozilla.firefox",
    "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser", "com.apple.finder", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]
func frontmostSupportsNav() -> Bool {
    if dryRun { return true }
    guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
    return navBundles.contains(id)
}

// MARK: - momentum
var momentumTimer: Timer?
var momVx = 0.0, momVy = 0.0, momStarted = false
func startMomentum(vx: Double, vy: Double) {
    momVx = vx; momVy = vy; momStarted = false
    momentumTimer?.invalidate()
    momentumTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
        let dt = 1.0 / 60
        if !momStarted {
            momStarted = true
            emitScroll(dx: momVx * dt, dy: momVy * dt, phase: 0, momentum: 1)
            return
        }
        momVx *= momentumDecay; momVy *= momentumDecay
        if hypot(momVx, momVy) < momentumMinSpeed {
            emitScroll(dx: 0, dy: 0, phase: 0, momentum: 3)
            t.invalidate(); momentumTimer = nil
            return
        }
        emitScroll(dx: momVx * dt, dy: momVy * dt, phase: 0, momentum: 2)
    }
}
func cancelMomentum() {
    guard momentumTimer != nil else { return }
    momentumTimer?.invalidate(); momentumTimer = nil
    emitScroll(dx: 0, dy: 0, phase: 0, momentum: 3)
}

// MARK: - gesture engine
struct Finger { var id: Int; var pt: CGPoint }
var fingers: [Int: Finger] = [:]

enum Mode { case idle, touching, dragging, twoUndecided, scrolling, pinching, multi, consumed }
var mode = Mode.idle
var lastN = 0
var startPt = CGPoint.zero, lastPt = CGPoint.zero, sessionStart = 0.0
var longPressGen = 0

// two-finger state
var c0 = CGPoint.zero, d0 = 0.0, a0 = 0.0, lastC = CGPoint.zero, lastD = 0.0, lastA = 0.0, twoStart = 0.0
var scrollSamples: [(Double, CGPoint)] = []
var pinchActive = false, rotActive = false

// multi-finger state
var mc0 = CGPoint.zero, r0 = 1.0
var scrollTotal = CGPoint.zero
func meanRadius(_ pts: [CGPoint], _ c: CGPoint) -> Double { pts.map { dist($0, c) }.reduce(0, +) / Double(max(pts.count, 1)) }

func sortedPoints() -> [CGPoint] { fingers.keys.sorted().compactMap { fingers[$0]?.pt } }

func armLongPress() {
    longPressGen += 1
    let g = longPressGen
    DispatchQueue.main.asyncAfter(deadline: .now() + longPressTime) {
        guard g == longPressGen, mode == .touching else { return }
        mode = .consumed
        rightClick(at: startPt)
    }
}

func beginSingle(_ p: CGPoint) {
    mode = .touching; startPt = p; lastPt = p
    post(.mouseMoved, p)
    armLongPress()
}
func beginTwo(_ pts: [CGPoint], now: Double) {
    mode = .twoUndecided
    let a = pts[0], b = pts[1]
    c0 = centroid([a, b]); d0 = dist(a, b); a0 = angle(a, b)
    lastC = c0; lastD = d0; lastA = a0; twoStart = now
    scrollSamples = [(now, c0)]
    scrollTotal = .zero
    pinchActive = false; rotActive = false
    scrollRemX = 0; scrollRemY = 0
}
func beginMulti(_ pts: [CGPoint]) {
    mode = .multi; mc0 = centroid(pts); r0 = meanRadius(pts, mc0)
    log("multi-finger gesture begins with \(pts.count) fingers")
}

func endTwo(now: Double, momentum: Bool, allowTap: Bool) {
    switch mode {
    case .scrolling:
        emitScroll(dx: 0, dy: 0, phase: 4, momentum: 0)
        if navSwipes && momentum && abs(scrollTotal.x) > 160 && abs(scrollTotal.x) > 2.5 * abs(scrollTotal.y) && frontmostSupportsNav() {
            if scrollTotal.x > 0 { emitKey(33, flags: .maskCommand, label: "cmd+[ (Back)") }
            else { emitKey(30, flags: .maskCommand, label: "cmd+] (Forward)") }
            return
        }
        guard momentum else { return }
        let recent = scrollSamples.filter { now - $0.0 < 0.1 }
        if let f = recent.first, let l = recent.last, l.0 - f.0 > 0.015, now - l.0 < 0.08 {
            let dt = l.0 - f.0
            let vx = Double(l.1.x - f.1.x) / dt, vy = Double(l.1.y - f.1.y) / dt
            if hypot(vx, vy) > momentumStartSpeed { startMomentum(vx: vx, vy: vy) }
        }
    case .pinching:
        if pinchActive { emitGesture(hid: 8, value: 0, phase: 4, at: lastC) }
        if rotActive { emitGesture(hid: 5, value: 0, phase: 4, at: lastC) }
    case .twoUndecided:
        if allowTap && now - twoStart < twoFingerTapMax { post(.mouseMoved, lastC); rightClick(at: lastC) }
    default: break
    }
}

func twoUpdate(now: Double, pts: [CGPoint]) {
    let c = centroid(pts), d = dist(pts[0], pts[1]), a = angle(pts[0], pts[1])
    defer { lastC = c; lastD = d; lastA = a }
    switch mode {
    case .twoUndecided:
        let trans = dist(c, c0), pinch = abs(d - d0), rot = abs(angleDelta(a, a0)) * d / 2
        guard max(trans, pinch, rot) > twoDecide else { return }
        post(.mouseMoved, c0)
        if (pinch > trans * 1.2 && pinch >= rot) || (rot > trans * 1.2) {
            mode = .pinching
            lastD = d0; lastA = a0   // carry the movement so far into the first gesture event
            twoUpdate(now: now, pts: pts)
        } else {
            mode = .scrolling
            scrollTotal = CGPoint(x: c.x - c0.x, y: c.y - c0.y)
            emitScroll(dx: Double(c.x - c0.x), dy: Double(c.y - c0.y), phase: 1, momentum: 0)
            scrollSamples.append((now, c))
        }
    case .scrolling:
        scrollTotal.x += c.x - lastC.x; scrollTotal.y += c.y - lastC.y
        emitScroll(dx: Double(c.x - lastC.x), dy: Double(c.y - lastC.y), phase: 2, momentum: 0)
        scrollSamples.append((now, c))
        if scrollSamples.count > 24 { scrollSamples.removeFirst(scrollSamples.count - 24) }
    case .pinching:
        if !pinchActive && abs(d - d0) > gestureGate { pinchActive = true; lastD = d0; emitMagnify(c, d, first: true) }
        else if pinchActive { emitMagnify(c, d, first: false) }
        let arc = abs(angleDelta(a, a0)) * d / 2
        if !rotActive && arc > gestureGate { rotActive = true; lastA = a0; emitRotate(c, a, first: true) }
        else if rotActive { emitRotate(c, a, first: false) }
    default: break
    }
}
func emitMagnify(_ c: CGPoint, _ d: Double, first: Bool) {
    let mag = (d - lastD) / max(lastD, 1) * pinchGain
    emitGesture(hid: 8, value: mag, phase: first ? 1 : 2, at: c)
}
func emitRotate(_ c: CGPoint, _ a: Double, first: Bool) {
    // screen y points down, so a clockwise twist is a positive angle change; NSEvent rotation is counter-clockwise positive
    let deg = -angleDelta(a, lastA) * 180 / .pi * rotateSign
    emitGesture(hid: 5, value: deg, phase: first ? 1 : 2, at: c)
}

func multiUpdate(pts: [CGPoint]) {
    let n = pts.count
    guard n >= 3 && n <= 5 else { mode = .consumed; return }
    let c = centroid(pts), ratio = meanRadius(pts, c) / max(r0, 1)
    let dx = Double(c.x - mc0.x), dy = Double(c.y - mc0.y)
    if n >= 4 {
        if ratio < 0.72 {            // fingers pinch together (thumb + fingers): Launchpad / Apps
            mode = .consumed
            if FileManager.default.fileExists(atPath: "/System/Applications/Launchpad.app") { openApp("Launchpad", label: "Launchpad") }
            else { openApp("Apps", label: "Apps (Launchpad)") }
            return
        }
        if ratio > 1.4 {             // fingers spread: Show Desktop
            mode = .consumed
            emitKey(103, flags: .maskSecondaryFn, label: "F11 (Show Desktop)")
            return
        }
    }
    guard n <= 4, max(abs(dx), abs(dy)) > swipeThreshold, abs(ratio - 1) < 0.3 else { return }
    mode = .consumed
    let fnCtrl: CGEventFlags = [.maskControl, .maskSecondaryFn]
    if abs(dx) > abs(dy) {
        if dx < 0 { emitKey(124, flags: fnCtrl, label: "ctrl+right (next Space)") }
        else { emitKey(123, flags: fnCtrl, label: "ctrl+left (previous Space)") }
    } else {
        if dy < 0 { emitKey(126, flags: fnCtrl, label: "ctrl+up (Mission Control)") }
        else { emitKey(125, flags: fnCtrl, label: "ctrl+down (App Exposé)") }
    }
}

func finishSession(now: Double) {
    log("touch ends (mode \(mode))")
    switch mode {
    case .touching: click(at: startPt)
    case .dragging: post(.leftMouseUp, lastPt)
    case .twoUndecided, .scrolling, .pinching: endTwo(now: now, momentum: true, allowTap: true)
    default: break
    }
    mode = .idle; longPressGen += 1
}

func countChanged(from old: Int, to new: Int, now: Double) {
    if new == 0 { finishSession(now: now); return }
    let pts = sortedPoints()
    if old == 0 {
        cancelMomentum(); sessionStart = now
        log("touch begins with \(new) finger(s)")
        if new == 1 { beginSingle(pts[0]) } else if new == 2 { beginTwo(pts, now: now) } else { beginMulti(pts) }
        return
    }
    if new > old {
        switch mode {
        case .touching, .dragging:
            if mode == .dragging { post(.leftMouseUp, lastPt) }
            longPressGen += 1
            if new == 2 { beginTwo(pts, now: now) } else { beginMulti(pts) }
        case .twoUndecided, .scrolling, .pinching:
            endTwo(now: now, momentum: false, allowTap: false)
            beginMulti(pts)
        case .multi: mc0 = centroid(pts); r0 = meanRadius(pts, mc0)
        default: break
        }
    } else {
        switch mode {
        case .twoUndecided, .scrolling, .pinching:
            endTwo(now: now, momentum: true, allowTap: true)
            mode = .consumed
        case .multi: if new < 3 { mode = .consumed } else { mc0 = centroid(pts); r0 = meanRadius(pts, mc0) }
        default: break
        }
    }
}

func update() {
    let now = nowTime()
    let n = fingers.count
    if n != lastN { let old = lastN; lastN = n; countChanged(from: old, to: n, now: now) }
    guard n > 0 else { return }
    let pts = sortedPoints()
    switch mode {
    case .touching:
        lastPt = pts[0]
        if dist(pts[0], startPt) > Double(tapSlop) && now - sessionStart >= dragDelay {
            mode = .dragging; longPressGen += 1
            post(.leftMouseDown, startPt); post(.leftMouseDragged, pts[0])
        }
    case .dragging:
        lastPt = pts[0]; post(.leftMouseDragged, pts[0])
    case .twoUndecided, .scrolling, .pinching:
        if pts.count >= 2 { twoUpdate(now: now, pts: Array(pts.prefix(2))) }
    case .multi:
        multiUpdate(pts: pts)
    default: break
    }
}

// MARK: - HID input
let reportCallback: IOHIDReportCallback = { _, _, _, _, reportID, report, length in
    reportCount += 1; firstTouchSeen()
    guard reportID == 1, length >= 115 else { return }
    let off = length >= 116 ? 1 : 0
    let count = Int(report[off + 114])
    guard count <= 10 else { return }             // multi-report frames (>10 contacts) are ignored
    var seen = Set<Int>()
    var updated = fingers
    var log: [String] = []
    for i in 0..<count {
        let o = off + i * 11
        let b0 = report[o]
        let tip = b0 & 1 == 1, id = Int(b0 >> 2)
        let x = Double(Int(report[o + 3]) | Int(report[o + 4]) << 8)
        let y = Double(Int(report[o + 7]) | Int(report[o + 8]) << 8)
        if probeMode { log.append("id\(id)\(tip ? "" : "(up)") \(Int(x)),\(Int(y))") }
        guard tip, let p = mapPoint(fx: x / xMax, fy: y / yMax) else { continue }
        seen.insert(id)
        updated[id] = Finger(id: id, pt: p)
    }
    updated = updated.filter { seen.contains($0.key) }   // anything not reported as touching has lifted
    if probeMode { print("n=\(count) len=\(length) [\(log.joined(separator: " | "))]"); fflush(stdout) }
    fingers = updated
    if !probeMode { update() }
}

var hidManager: IOHIDManager?   // must stay alive for the callbacks to keep firing
func startHID() {
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    hidManager = mgr
    IOHIDManagerSetDeviceMatching(mgr, [kIOHIDDeviceUsagePageKey: 0x0D, kIOHIDDeviceUsageKey: 4] as CFDictionary)
    IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, device in
        for e in (IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement]) ?? [] {
            if IOHIDElementGetUsagePage(e) == 0x01 {
                if IOHIDElementGetUsage(e) == 0x30 { xMax = Double(IOHIDElementGetLogicalMax(e)) }
                if IOHIDElementGetUsage(e) == 0x31 { yMax = Double(IOHIDElementGetLogicalMax(e)) }
            }
        }
        print("touchscreen attached (range \(Int(xMax))x\(Int(yMax)))")
    }, nil)
    IOHIDManagerRegisterInputReportCallback(mgr, reportCallback, nil)
    IOHIDManagerRegisterInputValueCallback(mgr, { _, _, _, _ in rawValueEvents += 1; firstTouchSeen() }, nil)
    IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, _ in
        print("touchscreen removed")
        fingers = [:]; update(); cancelMomentum()
    }, nil)
    IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    let rc = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    if rc != kIOReturnSuccess { fputs(String(format: "IOHIDManagerOpen failed: 0x%08x\n", rc), stderr) }
}

// MARK: - simulator (feeds the engine scripted fingers; no hardware, nothing posted)
func runSimulation() {
    var t = 1000.0
    func frame(_ pts: [[Double]], dt: Double = 0.01) {
        simTime = t; t += dt
        var f: [Int: Finger] = [:]
        for (i, p) in pts.enumerated() { f[i + 1] = Finger(id: i + 1, pt: CGPoint(x: p[0], y: p[1])) }
        fingers = f; update()
    }
    func release() { frame([]) }
    func section(_ s: String) { print("\n### \(s)") }
    let ox = -700.0, oy = 480.0

    if hasFlag("--momentum-test") {
        section("fling: 2-finger swipe up 300pt in 0.15s, then lift")
        frame([[ox, oy + 300], [ox + 80, oy + 300]]); for i in 1...15 { frame([[ox, oy + 300 - Double(i) * 20], [ox + 80, oy + 300 - Double(i) * 20]]) }; release()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
        return
    }

    section("1. one-finger tap"); frame([[ox, oy]]); frame([[ox + 1, oy]], dt: 0.06); release()
    section("2. quick second tap (double click)"); t += 0.1; frame([[ox, oy]]); frame([[ox, oy]], dt: 0.05); release()
    section("3. one-finger drag")
    frame([[ox, oy]]); for i in 1...12 { frame([[ox + Double(i) * 10, oy]]) }; release()
    section("4. two-finger scroll up 200pt in 0.2s, then fling")
    frame([[ox, oy], [ox + 80, oy]]); for i in 1...20 { frame([[ox, oy - Double(i) * 10], [ox + 80, oy - Double(i) * 10]]) }; release()
    section("5. pinch spread 100 -> 260")
    frame([[ox, oy], [ox + 100, oy]]); for i in 1...16 { frame([[ox - Double(i) * 5, oy], [ox + 100 + Double(i) * 5, oy]]) }; release()
    section("6. rotate 60 degrees clockwise on screen")
    let r = 60.0
    frame([[ox - r, oy], [ox + r, oy]])
    for i in 1...12 { let a = Double(i) * 5 * .pi / 180
        frame([[ox - r * cos(a), oy - r * sin(a)], [ox + r * cos(a), oy + r * sin(a)]]) }
    release()
    section("7. two-finger tap (right click)"); t += 0.5; frame([[ox, oy], [ox + 80, oy]]); frame([[ox, oy], [ox + 80, oy]], dt: 0.08); release()
    section("8. three-finger swipe left")
    frame([[ox, oy], [ox + 60, oy], [ox + 120, oy]]); for i in 1...12 { frame([[ox - Double(i) * 12, oy], [ox + 60 - Double(i) * 12, oy], [ox + 120 - Double(i) * 12, oy]]) }; release()
    section("9. four-finger swipe up")
    frame([[ox, oy], [ox + 60, oy], [ox + 120, oy], [ox + 180, oy]]); for i in 1...12 { let y = oy - Double(i) * 12; frame([[ox, y], [ox + 60, y], [ox + 120, y], [ox + 180, y]]) }; release()
    section("11. five-finger pinch in (radius 90 -> 40)")
    func hand(_ r: Double) -> [[Double]] { (0..<5).map { i in let a = Double(i) * 2 * .pi / 5; return [ox + 200 + r * cos(a), oy + r * sin(a)] } }
    frame(hand(90)); for i in 1...12 { frame(hand(90 - Double(i) * 4.5)) }; release()
    section("12. five-finger spread (radius 50 -> 100)")
    frame(hand(50)); for i in 1...12 { frame(hand(50 + Double(i) * 5)) }; release()
    section("13. two-finger horizontal flick right (back)")
    frame([[ox, oy], [ox + 80, oy]]); for i in 1...16 { frame([[ox + Double(i) * 14, oy + 2], [ox + 80 + Double(i) * 14, oy + 2]]) }; release()
    section("10. one finger long press (waits 0.7s of real time)")
    frame([[ox, oy]])
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        release()
        print("\n### simulation done (momentum from #4 may still be printing)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }
    }
}

// MARK: - main
setvbuf(stdout, nil, _IOLBF, 0)
if simulate {
    runSimulation()
    CFRunLoopRun()
    exit(0)
}

print("touch2mouse v2: post-event access: \(CGPreflightPostEventAccess())")
if !probeMode && !dryRun && !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
if let r = touchDisplayBounds() { print("touch display bounds: \(r)") } else { print("WARNING: no external display found") }
startHID()
if hasFlag("--wait-for-touch"), let s = dblArg("--seconds") {
    pendingSeconds = s
    DispatchQueue.main.asyncAfter(deadline: .now() + 240) { print("gave up waiting; raw value events: \(rawValueEvents), reports received: \(reportCount)"); exit(0) }
} else if let s = dblArg("--seconds") {
    DispatchQueue.main.asyncAfter(deadline: .now() + s) { print("done; raw value events: \(rawValueEvents), reports received: \(reportCount)"); exit(0) }
}
if !probeMode && !dryRun {
    print("running; stop with: pkill -x touch2mouse")
    var wasTrusted = AXIsProcessTrusted()
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        let t = AXIsProcessTrusted()
        if t && !wasTrusted {   // permission was just granted: exit with 75 so the launcher restarts us with the new permission
            print("permission granted; restarting")
            exit(75)
        }
        wasTrusted = t
    }
}
CFRunLoopRun()
