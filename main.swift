import Cocoa
import ApplicationServices

// MARK: - Settings model

enum Effect: Int, CaseIterable {
    case off, single, series, fade
    var title: String {
        switch self {
        case .off: return "Нет"
        case .single: return "Одиночный клик"
        case .series: return "Серия быстрых"
        case .fade: return "Длинная затухающая"
        }
    }
}

final class Profile {
    let key: String
    var effect: Effect { didSet { save() } }
    var level: Int { didSet { save() } }      // 1...4
    var count: Int { didSet { save() } }      // pulses in a series
    var gapMs: Int { didSet { save() } }      // pause between pulses of a series
    var fadeMs: Int { didSet { save() } }     // length of the fading effect
    var light: Bool { didSet { save() } }     // keyboard backlight effect

    init(key: String, effect: Effect, level: Int, count: Int, gapMs: Int, fadeMs: Int, light: Bool) {
        let d = UserDefaults.standard
        self.key = key
        self.effect = Effect(rawValue: d.object(forKey: key + ".effect") as? Int ?? effect.rawValue) ?? effect
        self.level = d.object(forKey: key + ".level") as? Int ?? level
        self.count = d.object(forKey: key + ".count") as? Int ?? count
        self.gapMs = d.object(forKey: key + ".gapMs") as? Int ?? gapMs
        self.fadeMs = d.object(forKey: key + ".fadeMs") as? Int ?? fadeMs
        self.light = d.object(forKey: key + ".light") as? Bool ?? light
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(effect.rawValue, forKey: key + ".effect")
        d.set(level, forKey: key + ".level")
        d.set(count, forKey: key + ".count")
        d.set(gapMs, forKey: key + ".gapMs")
        d.set(fadeMs, forKey: key + ".fadeMs")
        d.set(light, forKey: key + ".light")
    }
}

let enterP = Profile(key: "enter", effect: .fade,   level: 4, count: 3, gapMs: 55, fadeMs: 800, light: true)
let spaceP = Profile(key: "space", effect: .series, level: 3, count: 3, gapMs: 55, fadeMs: 500, light: true)
let otherP = Profile(key: "other", effect: .single, level: 1, count: 1, gapMs: 55, fadeMs: 300, light: false)

// Trackpad / system feedback
let touchP = Profile(key: "touch", effect: .single, level: 1, count: 1, gapMs: 55, fadeMs: 300, light: false)  // finger touches the trackpad
let zoomP  = Profile(key: "zoom",  effect: .single, level: 1, count: 1, gapMs: 55, fadeMs: 300, light: false)  // pinch-to-zoom ticks
let swipeP = Profile(key: "swipe", effect: .single, level: 3, count: 2, gapMs: 55, fadeMs: 400, light: false)  // multi-finger swipe

/// A zoom tick is played every time the pinch changes the scale by this many percent
var zoomStepPct: Int = UserDefaults.standard.object(forKey: "zoomStepPct") as? Int ?? 5 {
    didSet { UserDefaults.standard.set(zoomStepPct, forKey: "zoomStepPct") }
}
/// Ignore touches right after a key press – they are almost always palms resting on the trackpad
var touchIgnoreTyping: Bool = UserDefaults.standard.object(forKey: "touchIgnoreTyping") as? Bool ?? true {
    didSet { UserDefaults.standard.set(touchIgnoreTyping, forKey: "touchIgnoreTyping") }
}
/// A swipe is recognised once the fingers have moved this far, in percent of the trackpad size
var swipeThresholdPct: Int = UserDefaults.standard.object(forKey: "swipeThresholdPct") as? Int ?? 8 {
    didSet { UserDefaults.standard.set(swipeThresholdPct, forKey: "swipeThresholdPct") }
}
/// Which swipes count: 0 = three fingers, 1 = four fingers, 2 = three or four (a thumb often makes it four)
var swipeFingerMode: Int = UserDefaults.standard.object(forKey: "swipeFingerMode") as? Int ?? 2 {
    didSet { UserDefaults.standard.set(swipeFingerMode, forKey: "swipeFingerMode") }
}
/// Install new releases from GitHub by itself (otherwise only offer them in the menu)
var autoUpdate: Bool = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
    didSet { UserDefaults.standard.set(autoUpdate, forKey: "autoUpdate") }
}
var lastKeyTime: TimeInterval = 0        // system uptime of the last key press
var touchLastCount = 0                   // fingers on the trackpad in the previous frame
var swipeFingers = 0                     // finger count of the swipe being tracked (0 = none)
var swipeStartX: Float = 0, swipeStartY: Float = 0
var swipeFired = false                   // this swipe has already been announced
var swipeLostAt: TimeInterval = 0        // since when the swipe's finger count has been wrong (0 = it is right)
var zoomAccum: CGFloat = 0               // accumulated pinch scale since the last zoom tick
var lastTouchHaptic: TimeInterval = 0

var lightFadeMs: Int = UserDefaults.standard.object(forKey: "lightFadeMs") as? Int ?? 700 {
    didSet { UserDefaults.standard.set(lightFadeMs, forKey: "lightFadeMs") }
}
var appEnabled: Bool = UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true {
    didSet { UserDefaults.standard.set(appEnabled, forKey: "enabled") }
}

// MARK: - Finger touch detection (private MultitouchSupport contact frames)

typealias MTContactCallback = @convention(c) (UnsafeRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

/// Called by MultitouchSupport on its own thread for every frame of finger data.
/// `data` is an array of MTTouch structs (96 bytes each). Per finger: the touch state is a 32-bit int at
/// offset 20 (0 not tracking, 1 start in range, 2 hover, 3 make touch, 4 touching, 5 break touch,
/// 6 linger, 7 out of range) and the normalised position (0...1 across the pad) are two floats at offset 32.
let touchCallback: MTContactCallback = { _, data, count, _, _ in
    var touching = Int(max(count, 0))
    var centerX: Float = 0, centerY: Float = 0
    var hasCenter = false
    if let data = data, count > 0 {
        var contact = 0
        var sumX: Float = 0, sumY: Float = 0
        var layoutOK = true
        for i in 0..<Int(count) {
            let base = i * 96
            let state = data.load(fromByteOffset: base + 20, as: Int32.self)
            if state < 0 || state > 7 { layoutOK = false; break }
            if state == 3 || state == 4 {
                contact += 1
                sumX += data.load(fromByteOffset: base + 32, as: Float.self)
                sumY += data.load(fromByteOffset: base + 36, as: Float.self)
            }
        }
        // If the struct layout ever changes, fall back to the plain finger count (and no swipes)
        if layoutOK {
            touching = contact
            if contact > 0 {
                centerX = sumX / Float(contact)
                centerY = sumY / Float(contact)
                hasCenter = centerX > -0.5 && centerX < 1.5 && centerY > -0.5 && centerY < 1.5   // false for NaN too
            }
        }
    }
    if touching > 0 && touchLastCount == 0 {
        DispatchQueue.main.async { handleTouchDown() }
    }
    touchLastCount = touching
    trackSwipe(fingers: touching, x: centerX, y: centerY, valid: hasCenter)
    return 0
}

/// Watches the centre of the fingers while 3 (or 4) are down and announces the swipe once it has
/// travelled far enough. Real fingers flicker (one lifts for a frame, a thumb joins), so the gesture is
/// only dropped after a short pause. Runs on the MultitouchSupport thread.
func trackSwipe(fingers: Int, x: Float, y: Float, valid: Bool) {
    let wanted: Bool
    switch swipeFingerMode {
    case 1:  wanted = fingers == 4
    case 2:  wanted = fingers == 3 || fingers == 4
    default: wanted = fingers == 3
    }
    let now = ProcessInfo.processInfo.systemUptime
    guard wanted, valid else {
        guard swipeFingers != 0 else { return }
        if fingers <= 1 || fingers >= 5 {            // the hand has left: the next swipe is a new one
            swipeFingers = 0; swipeFired = false; swipeLostAt = 0
        } else if swipeLostAt == 0 {
            swipeLostAt = now
        } else if now - swipeLostAt > 0.15 {
            swipeFingers = 0; swipeFired = false; swipeLostAt = 0
        }
        return
    }
    swipeLostAt = 0
    if swipeFingers == 0 {                           // a new gesture: start measuring here
        swipeFingers = fingers
        swipeStartX = x; swipeStartY = y
        swipeFired = false
        return
    }
    if swipeFingers != fingers {                     // a finger joined or left: the centre jumps, measure from here
        swipeFingers = fingers
        swipeStartX = x; swipeStartY = y
        return
    }
    if swipeFired { return }
    let dx = x - swipeStartX, dy = y - swipeStartY
    if (dx * dx + dy * dy).squareRoot() >= Float(max(swipeThresholdPct, 1)) / 100 {
        swipeFired = true
        DispatchQueue.main.async { handleSwipe() }
    }
}

// MARK: - Trackpad haptics (private MultitouchSupport + public fallback)

final class Haptics {
    private typealias ListFn    = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias GetIDFn   = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias CreateFn  = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
    private typealias OpenFn    = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ActuateFn = @convention(c) (UnsafeMutableRawPointer, Int32, UInt32, Float, Float) -> Int32
    private typealias RegisterFn = @convention(c) (UnsafeRawPointer, MTContactCallback) -> Void
    private typealias StartFn   = @convention(c) (UnsafeRawPointer, Int32) -> Void

    private var actuator: UnsafeMutableRawPointer?
    private var actuateFn: ActuateFn?
    private var devices: CFArray?                    // keeps the device refs alive for the touch callback
    private let queue = DispatchQueue(label: "keyhaptics.haptics")
    private var gen = 0
    private static let ids: [Int32] = [3, 4, 5, 6]   // light ... strong
    var hasPrivateActuator: Bool { actuator != nil }
    private(set) var hasTouchDetection = false

    init() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW),
              let l = dlsym(h, "MTDeviceCreateList"),
              let g = dlsym(h, "MTDeviceGetDeviceID"),
              let c = dlsym(h, "MTActuatorCreateFromDeviceID"),
              let o = dlsym(h, "MTActuatorOpen"),
              let a = dlsym(h, "MTActuatorActuate") else { return }

        let list   = unsafeBitCast(l, to: ListFn.self)
        let getID  = unsafeBitCast(g, to: GetIDFn.self)
        let create = unsafeBitCast(c, to: CreateFn.self)
        let open   = unsafeBitCast(o, to: OpenFn.self)

        guard let rawArr = list() else { return }
        let arr = Unmanaged<CFArray>.fromOpaque(rawArr).takeRetainedValue()
        devices = arr

        for i in 0..<CFArrayGetCount(arr) {
            guard let dev = CFArrayGetValueAtIndex(arr, i) else { continue }
            var id: UInt64 = 0
            guard getID(dev, &id) == 0, let act = create(id) else { continue }
            if open(act) == 0 {
                actuator = act
                actuateFn = unsafeBitCast(a, to: ActuateFn.self)
                startTouchDetection(handle: h, device: dev)
                break
            }
        }
    }

    /// Subscribes to finger frames of the same trackpad that owns the actuator
    private func startTouchDetection(handle: UnsafeMutableRawPointer, device: UnsafeRawPointer) {
        guard let r = dlsym(handle, "MTRegisterContactFrameCallback"),
              let s = dlsym(handle, "MTDeviceStart") else { return }
        unsafeBitCast(r, to: RegisterFn.self)(device, touchCallback)
        unsafeBitCast(s, to: StartFn.self)(device, 0)
        hasTouchDetection = true
    }

    func id(_ level: Int) -> Int32 { Haptics.ids[min(max(level, 1), 4) - 1] }

    func fireNow(_ id: Int32) {
        if let act = actuator, let fn = actuateFn {
            _ = fn(act, id, 0, 0, 0)
        } else {
            DispatchQueue.main.async {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        }
    }

    /// List of (delay in seconds, strength) for the chosen effect
    private func steps(_ p: Profile) -> [(Double, Int32)] {
        var out: [(Double, Int32)] = []
        switch p.effect {
        case .off:
            break
        case .single:
            out.append((0, id(p.level)))
        case .series:
            for i in 0..<max(p.count, 1) {
                out.append((Double(i * p.gapMs) / 1000.0, id(p.level)))
            }
        case .fade:
            let total = Double(max(p.fadeMs, 100)) / 1000.0
            var t = 0.0
            while t < total {
                let prog = t / total
                let idx = Int((Double(p.level - 1) * (1.0 - prog)).rounded())
                out.append((t, Haptics.ids[max(0, min(3, idx))]))
                t += 0.018 + 0.07 * prog      // pulses get weaker and sparser
            }
        }
        return out
    }

    func play(_ p: Profile) {
        let s = steps(p)
        queue.async {
            self.gen += 1
            let g = self.gen
            for step in s {
                self.queue.asyncAfter(deadline: .now() + step.0) {
                    if g == self.gen { self.fireNow(step.1) }
                }
            }
        }
    }
}

// MARK: - Keyboard backlight (private CoreBrightness)

final class Backlight {
    private typealias SetFn = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
    private typealias GetFn = @convention(c) (AnyObject, Selector, UInt64) -> Float

    private var client: NSObject?
    private var setFn: SetFn?
    private var getFn: GetFn?
    private let setSel = NSSelectorFromString("setBrightness:forKeyboard:")
    private let getSel = NSSelectorFromString("brightnessForKeyboard:")
    private var kbID: UInt64 = 1
    private let queue = DispatchQueue(label: "keyhaptics.backlight")
    private var gen = 0
    private var base: Float?
    var isAvailable: Bool { client != nil && setFn != nil && getFn != nil }

    init() {
        _ = Bundle(path: "/System/Library/PrivateFrameworks/CoreBrightness.framework")?.load()
        guard let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return }
        let c = cls.init()
        guard c.responds(to: setSel), c.responds(to: getSel) else { return }
        setFn = unsafeBitCast(class_getMethodImplementation(cls, setSel), to: SetFn.self)
        getFn = unsafeBitCast(class_getMethodImplementation(cls, getSel), to: GetFn.self)
        let idsSel = NSSelectorFromString("copyKeyboardBacklightIDs")
        if c.responds(to: idsSel),
           let ids = c.perform(idsSel)?.takeUnretainedValue() as? [NSNumber],
           let first = ids.first {
            kbID = first.uint64Value
        }
        client = c
    }

    /// Turns the backlight off instantly and fades it back in over fadeMs milliseconds
    func flash(fadeMs: Int) {
        guard isAvailable, let client = client, let setFn = setFn, let getFn = getFn else { return }
        queue.async {
            self.gen += 1
            let g = self.gen
            if self.base == nil { self.base = getFn(client, self.getSel, self.kbID) }
            guard let base = self.base, base > 0.01 else { self.base = nil; return }
            _ = setFn(client, self.setSel, 0, self.kbID)
            let total = Double(max(fadeMs, 50)) / 1000.0
            let steps = max(Int(total / 0.016), 3)
            for i in 1...steps {
                self.queue.asyncAfter(deadline: .now() + Double(i) * 0.016) {
                    guard g == self.gen else { return }
                    let p = Float(i) / Float(steps)
                    _ = setFn(client, self.setSel, base * p, self.kbID)
                    if i == steps { self.base = nil }
                }
            }
        }
    }

    /// On quit, restore the original brightness if we are in the middle of a fade
    func restore() {
        guard isAvailable, let client = client, let setFn = setFn else { return }
        queue.sync {
            self.gen += 1
            if let b = self.base {
                _ = setFn(client, self.setSel, b, self.kbID)
                self.base = nil
            }
        }
    }
}

// MARK: - Globals and key event tap

let haptics = Haptics()
let backlight = Backlight()
var tapRef: CFMachPort?

func trigger(_ p: Profile) {
    if p.effect != .off { haptics.play(p) }
    if p.light { backlight.flash(fadeMs: lightFadeMs) }
}

/// A finger has just touched the trackpad (main thread)
func handleTouchDown() {
    guard appEnabled, touchP.effect == .single else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if touchIgnoreTyping, now - lastKeyTime < 0.5 { return }   // palm resting while typing
    if now - lastTouchHaptic < 0.06 { return }                 // debounce flickering contacts
    lastTouchHaptic = now
    haptics.fireNow(haptics.id(touchP.level))
}

/// Pinch-to-zoom / smart zoom (main thread). Plays a click every `zoomStepPct` percent of scale change.
func handleZoom(_ e: NSEvent) {
    guard appEnabled, zoomP.effect == .single else { return }
    if e.type == .smartMagnify {                               // two-finger double tap
        haptics.fireNow(haptics.id(zoomP.level))
        return
    }
    if e.phase.contains(.began) { zoomAccum = 0 }
    zoomAccum += e.magnification
    let step = CGFloat(max(zoomStepPct, 1)) / 100
    if abs(zoomAccum) >= step {
        zoomAccum = zoomAccum.truncatingRemainder(dividingBy: step)
        haptics.fireNow(haptics.id(zoomP.level))
    }
}

/// A multi-finger swipe has just been recognised (main thread)
func handleSwipe() {
    guard appEnabled else { return }
    trigger(swipeP)
}

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        if let t = tapRef { CGEvent.tapEnable(tap: t, enable: true) }
    case .keyDown:
        lastKeyTime = ProcessInfo.processInfo.systemUptime
        guard appEnabled, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { break }
        switch event.getIntegerValueField(.keyboardEventKeycode) {
        case 36, 76: trigger(enterP)           // Return and keypad Enter
        case 49: trigger(spaceP)               // Space
        default:
            if otherP.effect == .single { haptics.fireNow(haptics.id(otherP.level)) }
        }
    default:
        break
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - Settings window

final class ClosureTarget: NSObject {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
    @objc func run() { fn() }
}

final class SettingsWindow {
    let window: NSWindow
    private var targets: [ClosureTarget] = []

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 700),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "KeyHaptics — Настройки"
        window.isReleasedWhenClosed = false
        build()
        window.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @discardableResult
    private func bind<T: NSControl>(_ c: T, _ fn: @escaping () -> Void) -> T {
        let t = ClosureTarget(fn)
        targets.append(t)
        c.target = t
        c.action = #selector(ClosureTarget.run)
        return c
    }

    private func labelRow(_ title: String, _ control: NSView) -> NSStackView {
        let l = NSTextField(labelWithString: title)
        l.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let s = NSStackView(views: [l, control])
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = 8
        return s
    }

    private func slider(_ lo: Int, _ hi: Int, _ value: Int, unit: String, ticks: Bool = false,
                        _ set: @escaping (Int) -> Void) -> NSView {
        let s = NSSlider(value: Double(value), minValue: Double(lo), maxValue: Double(hi), target: nil, action: nil)
        if ticks {
            s.numberOfTickMarks = hi - lo + 1
            s.allowsTickMarkValuesOnly = true
        }
        s.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let v = NSTextField(labelWithString: "\(value)\(unit)")
        v.widthAnchor.constraint(equalToConstant: 70).isActive = true
        bind(s) {
            let x = Int(s.doubleValue.rounded())
            v.stringValue = "\(x)\(unit)"
            set(x)
        }
        let row = NSStackView(views: [s, v])
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    private func separator() -> NSView {
        let b = NSBox()
        b.boxType = .separator
        b.widthAnchor.constraint(equalToConstant: 424).isActive = true
        return b
    }

    private func vstack(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 8
        return s
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        return l
    }

    /// Compact block: effect (off / single click), strength, test button + optional extra rows
    private func simpleSection(_ title: String, _ p: Profile, note hint: String? = nil, extra: [NSView] = []) -> NSView {
        let header = NSTextField(labelWithString: title)
        header.font = NSFont.boldSystemFont(ofSize: 14)

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["Нет", "Одиночный клик"])
        popup.selectItem(at: p.effect == .single ? 1 : 0)
        bind(popup) { p.effect = popup.indexOfSelectedItem == 1 ? .single : .off }

        let test = NSButton(title: "Проверить", target: nil, action: nil)
        bind(test) { haptics.fireNow(haptics.id(p.level)) }

        var rows: [NSView] = [header]
        if let hint = hint { rows.append(note(hint)) }
        rows.append(labelRow("Эффект", popup))
        rows.append(labelRow("Сила", slider(1, 4, p.level, unit: " / 4", ticks: true) { p.level = $0 }))
        rows.append(contentsOf: extra)
        rows.append(test)
        return vstack(rows)
    }

    private func section(_ title: String, _ p: Profile, note hint: String? = nil) -> NSView {
        let header = NSTextField(labelWithString: title)
        header.font = NSFont.boldSystemFont(ofSize: 14)

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: Effect.allCases.map { $0.title })
        popup.selectItem(at: p.effect.rawValue)
        bind(popup) { p.effect = Effect(rawValue: popup.indexOfSelectedItem) ?? .off }

        let cb = NSButton(checkboxWithTitle: "Подсветка: гаснет и плавно загорается", target: nil, action: nil)
        cb.state = p.light ? .on : .off
        bind(cb) { p.light = (cb.state == .on) }

        let test = NSButton(title: "Проверить", target: nil, action: nil)
        bind(test) { trigger(p) }

        var rows: [NSView] = [header]
        if let hint = hint { rows.append(note(hint)) }
        rows.append(contentsOf: [
            labelRow("Эффект", popup),
            labelRow("Сила", slider(1, 4, p.level, unit: " / 4", ticks: true) { p.level = $0 }),
            labelRow("Серия: число вибраций", slider(1, 8, p.count, unit: "", ticks: true) { p.count = $0 }),
            labelRow("Серия: пауза", slider(20, 200, p.gapMs, unit: " мс") { p.gapMs = $0 }),
            labelRow("Затухающая: длительность", slider(200, 2000, p.fadeMs, unit: " мс") { p.fadeMs = $0 }),
            cb,
            test
        ])
        return vstack(rows)
    }

    /// One page of the tab view: the stack is pinned to the top-left corner of the page
    private func page(_ views: [NSView]) -> (view: NSView, size: NSSize) {
        let content = vstack(views)
        content.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)
        content.translatesAutoresizingMaskIntoConstraints = false
        let holder = NSView()
        holder.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: holder.topAnchor),
            content.leadingAnchor.constraint(equalTo: holder.leadingAnchor)
        ])
        return (holder, content.fittingSize)
    }

    private func build() {
        // Tab 1: Enter and Space
        let keys = page([
            section("Enter", enterP), separator(),
            section("Пробел", spaceP)
        ])

        // Tab 2: all other keys + backlight timing
        let gh = NSTextField(labelWithString: "Подсветка")
        gh.font = NSFont.boldSystemFont(ofSize: 14)
        let others = page([
            simpleSection("Остальные клавиши", otherP), separator(),
            vstack([
                gh,
                labelRow("Время плавного возврата", slider(100, 2000, lightFadeMs, unit: " мс") { lightFadeMs = $0 })
            ])
        ])

        // Tab 3: trackpad – touch and zoom
        let ignoreTyping = NSButton(checkboxWithTitle: "Не вибрировать во время печати (ладони)", target: nil, action: nil)
        ignoreTyping.state = touchIgnoreTyping ? .on : .off
        bind(ignoreTyping) { touchIgnoreTyping = (ignoreTyping.state == .on) }

        let pad = page([
            simpleSection("Касание трекпада", touchP,
                          note: "Вибрация в момент, когда палец касается трекпада",
                          extra: [ignoreTyping]),
            separator(),
            simpleSection("Зум", zoomP,
                          note: "Щелчки при увеличении щипком (и двойном касании двумя пальцами)",
                          extra: [labelRow("Щелчок каждые", slider(2, 20, zoomStepPct, unit: " %") { zoomStepPct = $0 })])
        ])

        // Tab 4: multi-finger swipe – full set of effects
        let fingers = NSPopUpButton(frame: .zero, pullsDown: false)
        fingers.addItems(withTitles: ["3 пальца", "4 пальца", "3 или 4 пальца"])
        fingers.selectItem(at: min(max(swipeFingerMode, 0), 2))
        bind(fingers) { swipeFingerMode = fingers.indexOfSelectedItem }

        let swipe = page([
            section("Свайп несколькими пальцами", swipeP,
                    note: "Вибрация, когда вы проводите пальцами по трекпаду"),
            separator(),
            labelRow("Сколько пальцев", fingers),
            labelRow("Порог движения", slider(3, 30, swipeThresholdPct, unit: " %") { swipeThresholdPct = $0 })
        ])

        let tabView = NSTabView()
        let pages: [(String, (view: NSView, size: NSSize))] = [
            ("Enter и пробел", keys), ("Клавиши", others), ("Трекпад", pad), ("Свайп", swipe)
        ]
        for (title, p) in pages {
            let item = NSTabViewItem(identifier: title)
            item.label = title
            item.view = p.view
            tabView.addTabViewItem(item)
        }

        let w = pages.map { $0.1.size.width }.max() ?? 460
        let h = pages.map { $0.1.size.height }.max() ?? 400
        window.contentView = tabView
        window.setContentSize(NSSize(width: w + 20, height: h + 52))   // room for the tab bar and its bezel
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var retryTimer: Timer?
    private var settings: SettingsWindow?
    private var enabledItem: NSMenuItem!
    private var keysItem: NSMenuItem!
    private var inputMonitoringItem: NSMenuItem!
    private var updateItem: NSMenuItem!
    private var autoUpdateItem: NSMenuItem!
    private var zoomMonitor: Any?
    private var updateTimer: Timer?
    private var updater: Updater!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "⌨︎"

        updater = Updater(autoInstall: { autoUpdate }, quit: { NSApp.terminate(nil) })
        updater.onChange = { [weak self] in self?.refreshUpdateItem() }

        let menu = NSMenu()
        menu.autoenablesItems = false
        enabledItem = NSMenuItem(title: "Вибрация включена", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        enabledItem.state = appEnabled ? .on : .off
        menu.addItem(enabledItem)

        let s = NSMenuItem(title: "Настройки…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)

        menu.addItem(.separator())
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            let w = NSMenuItem(title: "⚠︎ Запущено из «Загрузок» — перенесите в «Программы»", action: nil, keyEquivalent: "")
            w.isEnabled = false
            menu.addItem(w)
        }
        keysItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        keysItem.isEnabled = false
        menu.addItem(keysItem)
        inputMonitoringItem = NSMenuItem(title: "Открыть настройки Input Monitoring…", action: #selector(openInputMonitoring), keyEquivalent: "")
        inputMonitoringItem.target = self
        menu.addItem(inputMonitoringItem)
        let info = [
            haptics.hasPrivateActuator ? "Вибрация: прямой доступ к трекпаду"
                                       : "Вибрация: fallback (только при касании трекпада)",
            haptics.hasTouchDetection ? "Касание трекпада: определяется" : "Касание трекпада: недоступно",
            backlight.isAvailable ? "Подсветка: доступна" : "Подсветка: недоступна"
        ]
        for t in info {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        refreshKeysItem()

        menu.addItem(.separator())
        updateItem = NSMenuItem(title: "", action: #selector(updateAction), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        autoUpdateItem = NSMenuItem(title: "Обновлять автоматически", action: #selector(toggleAutoUpdate), keyEquivalent: "")
        autoUpdateItem.target = self
        autoUpdateItem.state = autoUpdate ? .on : .off
        menu.addItem(autoUpdateItem)
        refreshUpdateItem()

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        // Look for a new release shortly after launch and then every 6 hours
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.updater.check() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            self?.updater.check()
        }

        // Pinch-to-zoom events from every app (gesture events don't need Input Monitoring)
        zoomMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.magnify, .smartMagnify]) { handleZoom($0) }

        startTap()
        refreshKeysItem()
        if tapRef == nil {
            CGRequestListenEventAccess()
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
                self?.startTap()
                guard tapRef != nil else { return }
                t.invalidate()
                self?.refreshKeysItem()
                // Input Monitoring granted while the app was running: key events only reach a fresh process
                self?.relaunch()
            }
        }
    }

    private func refreshKeysItem() {
        let ok = tapRef != nil
        keysItem.title = ok ? "Клавиши: слежение работает" : "Клавиши: нет доступа Input Monitoring"
        inputMonitoringItem.isHidden = ok
    }

    @objc private func openInputMonitoring() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Starts a fresh copy of this app and quits (not possible from a translocated or unbundled copy)
    private func relaunch() {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app"), !path.contains("/AppTranslocation/") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; open \"$0\"", path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        backlight.restore()
    }

    @objc private func toggleEnabled() {
        appEnabled.toggle()
        enabledItem.state = appEnabled ? .on : .off
    }

    @objc private func updateAction() {
        if case .available = updater.state { updater.install() } else { updater.check() }
    }

    @objc private func toggleAutoUpdate() {
        autoUpdate.toggle()
        autoUpdateItem.state = autoUpdate ? .on : .off
    }

    private func refreshUpdateItem() {
        let v = updater.currentVersion
        var title = "Проверить обновления…"
        var enabled = true
        switch updater.state {
        case .idle:               title = "Версия \(v) — проверить обновления…"
        case .checking:           title = "Проверяю обновления…"; enabled = false
        case .upToDate:           title = "Версия \(v) — обновлений нет"
        case .available(let n):   title = "Установить обновление \(n)…"
        case .working(let n):     title = "Устанавливаю обновление \(n)…"; enabled = false
        case .failed(let m):      title = "Обновление: \(m) — повторить"
        case .disabled(let m):    title = "Обновления отключены: \(m)"; enabled = false
        }
        updateItem.title = title
        updateItem.isEnabled = enabled
    }

    @objc private func openSettings() {
        if settings == nil { settings = SettingsWindow() }
        settings?.show()
    }

    private func startTap() {
        guard tapRef == nil, CGPreflightListenEventAccess() else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .listenOnly,
                                          eventsOfInterest: mask,
                                          callback: tapCallback,
                                          userInfo: nil) else { return }
        tapRef = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
