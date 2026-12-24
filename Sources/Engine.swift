// Detection and the quit decision. See DESIGN.md for why it is shaped this way —
// briefly: Discord hides its window instead of destroying it, and a window on
// another Space reads as off-screen, so neither destruction events nor
// on-screen-ness can be trusted. Counts can.

import Cocoa
import ApplicationServices

final class Engine {
    static let shared = Engine()

    private var tap: CFMachPort?
    private(set) var isRunning = false

    /// A window does not vanish on mouse-down; Spotify's close animation outlasts
    /// 300ms. Act on the first settled check rather than waiting a fixed delay.
    private let checkDelays: [TimeInterval] = [0.25, 0.25, 0.30, 0.40]

    /// Chrome owns a dozen tiny helper surfaces that are not real windows.
    private let minWindowSide: CGFloat = 100

    /// AX calls block until the target app answers. These run in the event-tap
    /// callback on every click, so an uncapped query lets one hung app stall input.
    private let axTimeout: Float = 0.2

    private lazy var systemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, axTimeout)
        return el
    }()

    private func appElement(_ pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, axTimeout)
        return el
    }

    // MARK: Lifecycle

    func start() {
        guard !isRunning, AXIsProcessTrusted() else { return }
        // leftMouseDown for the red button, keyDown for Cmd+W.
        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.keyDown.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                        place: .headInsertEventTap,
                                        options: .listenOnly,
                                        eventsOfInterest: CGEventMask(mask),
                                        callback: { _, type, event, _ in
                                            Engine.shared.handle(type: type, event: event)
                                            return Unmanaged.passUnretained(event)
                                        },
                                        userInfo: nil) else { return }
        tap = t
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        isRunning = true
    }

    func stop() {
        guard let t = tap else { isRunning = false; return }
        CGEvent.tapEnable(tap: t, enable: false)
        CFMachPortInvalidate(t)
        tap = nil
        isRunning = false
    }

    /// Neither obvious signal survives a revoked grant: `AXIsProcessTrusted()` caches
    /// inside a running process and `CGEvent.tapIsEnabled` stays true while the tap
    /// delivers nothing. Both measured. Only a real AX call tells the truth.
    var hasPermission: Bool {
        guard AXIsProcessTrusted() else { return false }
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide,
                                                kAXFocusedApplicationAttribute as CFString, &value)
        // .apiDisabled is the explicit "Accessibility is off for you" answer.
        return err != .apiDisabled && err != .notImplemented
    }

    func refresh() {
        if Prefs.shared.enabled && AXIsProcessTrusted() { start() } else { stop() }
    }

    // MARK: Triggers
    //
    // A trigger is only a hint. The decision comes from window state afterwards, so a
    // false trigger is free — a Cmd+W that closed a tab leaves the window in place.

    private func handle(type: CGEventType, event: CGEvent) {
        // macOS disables a tap that ever runs long. Re-arm rather than going deaf.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        guard Prefs.shared.enabled else { return }

        switch type {
        case .leftMouseDown:
            guard let pid = closeButtonPid(at: event.location) else { return }
            schedule(pid: pid)

        case .keyDown:
            // Only the key identity and modifier flags are read; nothing is recorded.
            guard event.flags.contains(.maskCommand),
                  event.getIntegerValueField(.keyboardEventKeycode) == 13 else { return }  // 13 = W
            guard let pid = frontmostPid() else { return }
            schedule(pid: pid)

        default:
            return
        }
    }

    private func schedule(pid: pid_t) {
        // No baseline, no reasoning — the same stance as the `before == 0` guard.
        guard let before = realWindowCount(pid: pid) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + checkDelays[0]) { [weak self] in
            self?.consider(pid: pid, before: before, attempt: 0)
        }
    }

    private func closeButtonPid(at point: CGPoint) -> pid_t? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide,
                                               Float(point.x), Float(point.y), &element) == .success,
              let el = element else { return nil }
        var sub: CFTypeRef?
        let isClose = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub) == .success
            && (sub as? String) == kAXCloseButtonSubrole as String
        guard isClose || pointIsOnWindowCloseButton(point, hit: el) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success else { return nil }
        return pid
    }

    /// Discord Phoenix draws its content view over the real traffic lights, so the
    /// hit test answers with that view (AXUnknown) even when the click lands on the
    /// red button. The window still lists its native close button, so ask the window
    /// and compare frames. Minimize and zoom have frames of their own and never match.
    private func pointIsOnWindowCloseButton(_ point: CGPoint, hit: AXUIElement) -> Bool {
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &win) == .success,
              let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() else { return false }
        var btn: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w as! AXUIElement, kAXCloseButtonAttribute as CFString, &btn) == .success,
              let b = btn, CFGetTypeID(b) == AXUIElementGetTypeID(),
              let frame = frame(of: b as! AXUIElement) else { return false }
        return frame.contains(point)
    }

    private func frame(of el: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &size) == .success,
              let p = pos, let z = size,
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(z as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// NSWorkspace answered pid -1 for Discord Phoenix on Cmd+W, so fall back to
    /// asking Accessibility which app has focus.
    private func frontmostPid() -> pid_t? {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid > 0 { return pid }
        var app: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &app) == .success,
              let a = app, CFGetTypeID(a) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(a as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    // MARK: Decide

    /// Counts, never `CFEqual` identity: AXUIElement refs to one window are not
    /// reliably equal across fetches (Discord's are not). The rule itself is in
    /// Decision.swift, kept pure so it can be unit tested.
    private func consider(pid: pid_t, before: Int, attempt: Int) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        let bundleId = app.bundleIdentifier ?? ""

        // Only real, Dock-visible apps. Menu bar agents legitimately run windowless.
        guard app.activationPolicy == .regular else { return }
        guard !Prefs.shared.excluded.contains(bundleId) else { return }
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }

        // Either read failing falls through to the retry below rather than being
        // decided on. An unanswered app is not an app without windows.
        if let after = realWindowCount(pid: pid),
           let onScreen = onScreenWindowCount(pid: pid),
           Decision.shouldQuit(before: before, after: after, onScreen: onScreen) {
            quit(app, bundleId: bundleId, windowsAtDecision: after)
            return
        }
        // Not settled — the close may still be animating, or the app is too busy to
        // answer. Retry a few times, then give up and leave the app alone.
        let next = attempt + 1
        guard next < checkDelays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + checkDelays[next]) { [weak self] in
            self?.consider(pid: pid, before: before, attempt: next)
        }
    }

    /// Re-checks after the grace period: reopening a window during it cancels the
    /// quit, which is the entire point of having one.
    private func quit(_ app: NSRunningApplication, bundleId: String, windowsAtDecision: Int) {
        let name = app.localizedName ?? bundleId
        let delay = Prefs.shared.quitDelay
        guard delay > 0 else {
            app.terminate()
            Prefs.shared.noteQuit(appName: name)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard !app.isTerminated else { return }
            // Both reads must succeed. Previously a failed count came back as 0 and
            // `0 <= windowsAtDecision` waved the quit through, so the safety net had
            // the very hole it was meant to catch.
            guard let now = self.realWindowCount(pid: app.processIdentifier),
                  let visible = self.onScreenWindowCount(pid: app.processIdentifier),
                  now <= windowsAtDecision, visible == 0 else { return }
            app.terminate()
            Prefs.shared.noteQuit(appName: name)
        }
    }

    // MARK: Window inspection

    /// Windows in the AX list, across every Space. `nil` means the question could not
    /// be answered: the app did not reply inside `axTimeout`, or the element is gone.
    ///
    /// Reporting a failed query as 0 made "no answer" and "no windows" the same value.
    /// That is not what quit Chrome with a window still open — there the query
    /// SUCCEEDED and handed back an empty list, see DESIGN.md — but it is the same hole
    /// one step earlier, and the re-check in `quit()` had it too. A failure is not an
    /// observation.
    private func realWindowCount(pid: pid_t) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement(pid),
                                           kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.filter { isRealWindow($0) }.count
    }

    /// Small permanent utility surfaces would otherwise keep an app alive forever.
    private func isRealWindow(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success,
              let raw = value, CFGetTypeID(raw) == AXValueGetTypeID() else { return true }
        var size = CGSize.zero
        guard AXValueGetValue(raw as! AXValue, .cgSize, &size) else { return true }
        return size.width >= minWindowSide && size.height >= minWindowSide
    }

    /// Detects hide-instead-of-destroy, and vetoes a quit while anything is visible.
    /// Never used to judge another window as gone — an off-Space window also reads as
    /// not on screen. `nil` means the window server did not answer; as above, that is
    /// not an observation of emptiness.
    private func onScreenWindowCount(pid: pid_t) -> Int? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var count = 0
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner == pid,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let visible = w[kCGWindowIsOnscreen as String] as? Bool, visible,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let width = b["Width"] as? CGFloat, let height = b["Height"] as? CGFloat,
                  width >= minWindowSide, height >= minWindowSide else { continue }
            count += 1
        }
        return count
    }
}
