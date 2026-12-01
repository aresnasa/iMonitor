//
//  ScreenLockController.swift
//  iMonitor
//
//  Locks the screen without asking macOS to lock the login session. Every
//  display is covered by a borderless window and a CGEventTap swallows the
//  keyboard, mouse and trackpad events so the apps underneath cannot be
//  operated. Background apps keep running (nothing is suspended), and the
//  login window / screen saver / system lock is never invoked.
//
//  Performance: the tap exists only while the lock is on. There is no polling
//  loop and no per-event work beyond a few branches; the unlocked app pays no
//  input-tap cost at all. The cover windows use a plain gradient (no blur or
//  material), and the only timer is the 1 Hz clock while the lock is visible.
//

import Cocoa
import SwiftUI

final class ScreenLockController: NSObject {

    static let shared = ScreenLockController()

    /// How long the primary mouse button must be held to unlock. The pointer is
    /// parked on the ring in the middle of the main display while locked, so a
    /// held click is an unambiguous "open the lock" gesture.
    static let holdToUnlockDuration: TimeInterval = 2.0

    /// Whether the input lock is currently active.
    private(set) var isLocked = false

    private var windows: [ScreenLockWindow] = []
    private let holdModel = ScreenLockHoldModel()
    private let holdQueue = DispatchQueue(label: "com.aresnasa.iMonitor.screenlock.hold")
    private var holdStartTime: DispatchTime?
    private var inputTap: InputTap?
    private var cursorBeforeLock: CGPoint?
    private var activity: NSObjectProtocol?
    private var appBeforeLock: NSRunningApplication?
    private var workspaceObserver: NSObjectProtocol?
    private var isPresentingAlert = false

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.anotherAppDidActivate(notification)
        }
        // A sleep, screen saver, logout or switch to the login window must be
        // allowed to take input back: an active HID tap would otherwise swallow
        // the keystrokes meant for the macOS password field too.
        for name in [
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willPowerOffNotification,
        ] {
            workspaceCenter.addObserver(
                self, selector: #selector(systemUIWillTakeOver(_:)), name: name, object: nil)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let workspaceObserver = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    // MARK: - Lock / unlock

    func lock() {
        guard !isLocked, !isPresentingAlert else { return }

        guard AccessibilityPermission.isGranted else {
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            presentAccessibilityAlert()
            return
        }
        guard startInputTap() else {
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            presentTapFailureAlert()
            return
        }

        isLocked = true
        holdModel.isHolding = false
        appBeforeLock = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
        }
        cursorBeforeLock = CGEvent(source: nil)?.location

        showWindows()
        guard !windows.isEmpty else {
            AppLogger.error("ScreenLock: no displays to cover")
            unlock()
            return
        }
        activateWindows()
        warpCursorToUnlockTarget()
        keepDisplayAwake(true)
        AppLogger.info("ScreenLock: locked (displays=\(windows.count))")
    }

    func unlock(restoreUserContext: Bool = true) {
        guard isLocked else { return }
        isLocked = false

        // Restore input first: the cover windows should not disappear while the
        // underlying app still cannot receive events.
        stopInputTap()
        cancelHold()
        holdModel.isHolding = false
        closeWindows()
        keepDisplayAwake(false)
        if restoreUserContext {
            if let cursor = cursorBeforeLock {
                CGWarpMouseCursorPosition(cursor)
            }
            if let app = appBeforeLock {
                _ = app.activate(options: [.activateIgnoringOtherApps])
            }
        }
        cursorBeforeLock = nil
        appBeforeLock = nil
        AppLogger.info("ScreenLock: unlocked")
    }

    /// Called by the event tap (on its own thread) for every event that reaches
    /// it while locked. Returning nil suppresses the event for the whole system.
    fileprivate func handleLockedEvent(
        type: CGEventType, event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The tap was disabled (a slow callback, or Secure Event Input).
            // InputTap already re-enabled it; drop a hold that may be running.
            cancelHold()
        case .keyDown:
            if isUnlockShortcut(event) {
                cancelHold()
                requestUnlock()
            }
        case .leftMouseDown:
            beginHold()
        case .leftMouseUp:
            releaseHold()
        default:
            break
        }
        return nil
    }

    private func requestUnlock() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            self.unlock()
        }
    }

    // MARK: - Hold to unlock

    private func beginHold() {
        holdQueue.async { [weak self] in
            guard let self = self else { return }
            self.holdStartTime = .now()
            DispatchQueue.main.async {
                guard self.isLocked else { return }
                self.holdModel.isHolding = true
            }
        }
    }

    private func releaseHold() {
        holdQueue.async { [weak self] in
            guard let self = self else { return }
            var heldLongEnough = false
            if let start = self.holdStartTime {
                let elapsed =
                    Double(
                        DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds)
                    / 1_000_000_000
                heldLongEnough = elapsed >= Self.holdToUnlockDuration
            }
            self.holdStartTime = nil
            DispatchQueue.main.async {
                self.holdModel.isHolding = false
            }
            if heldLongEnough {
                self.requestUnlock()
            }
        }
    }

    private func cancelHold() {
        holdQueue.async { [weak self] in
            guard let self = self else { return }
            self.holdStartTime = nil
            DispatchQueue.main.async {
                self.holdModel.isHolding = false
            }
        }
    }

    // MARK: - Unlock shortcut

    /// ⌃⌥⌘L. These are the flags a CGEvent carries; Caps Lock and Fn are
    /// deliberately ignored so the chord still works with Caps Lock on.
    private func isUnlockShortcut(_ event: CGEvent) -> Bool {
        let modifiers: CGEventFlags = [
            .maskControl, .maskAlternate, .maskCommand, .maskShift,
        ]
        let pressed = event.flags.intersection(modifiers)
        return pressed == [.maskControl, .maskAlternate, .maskCommand]
            && event.getIntegerValueField(.keyboardEventKeycode) == 37  // kVK_ANSI_L
    }

    // MARK: - Cover windows

    private func showWindows() {
        closeWindows()
        for screen in NSScreen.screens {
            let window = ScreenLockWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false)
            window.level = .screenSaver
            window.backgroundColor = .black
            window.isOpaque = true
            window.hasShadow = false
            window.isMovableByWindowBackground = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [
                .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
            ]
            window.appearance = NSAppearance(named: .darkAqua)

            let hostingView = NSHostingView(
                rootView: ScreenLockView(
                    holdModel: holdModel,
                    holdDuration: Self.holdToUnlockDuration))
            if #available(macOS 13.0, *) {
                hostingView.sizingOptions = []
            }
            hostingView.frame = NSRect(origin: .zero, size: screen.frame.size)
            window.contentView = hostingView
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            windows.append(window)
        }
        windows.first?.makeKey()
    }

    private func activateWindows() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        windows.first?.makeKey()
    }

    private func closeWindows() {
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        windows.removeAll()
    }

    /// Park the pointer on the hold ring in the middle of the main display.
    /// Mouse movement is suppressed by the tap, so the pointer cannot wander
    /// off to a hot corner or another app while the lock is up.
    private func warpCursorToUnlockTarget() {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
    }

    @objc private func screensDidChange(_ notification: Notification) {
        guard isLocked else { return }
        AppLogger.info("ScreenLock: display configuration changed, rebuilding the cover")
        showWindows()
        activateWindows()
        warpCursorToUnlockTarget()
    }

    @objc private func systemUIWillTakeOver(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            AppLogger.info("ScreenLock: releasing input for a system UI event")
            self.unlock(restoreUserContext: false)
        }
    }

    /// Keep the cover visible and the session awake while the lock is up. Both
    /// display sleep and idle system sleep are suppressed: letting the Mac sleep
    /// would turn the lock into the normal macOS login screen on wake, which is
    /// exactly what this feature is meant to avoid.
    private func keepDisplayAwake(_ awake: Bool) {
        if awake {
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled],
                reason: "iMonitor screen lock is active")
        } else if let activity = activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    /// If another app takes activation while locked, take it back. A secure
    /// text field in that app would otherwise enable Secure Event Input and
    /// prevent the tap from seeing the keyboard. System UI (login window,
    /// screensaver, SecurityAgent) is the exception: it must be allowed through,
    /// and the input tap must go with it.
    private func anotherAppDidActivate(_ notification: Notification) {
        guard isLocked,
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }

        let bundleID = app.bundleIdentifier ?? ""
        let executable = app.executableURL?.lastPathComponent ?? ""
        if Self.systemUIBundleIdentifiers.contains(bundleID)
            || Self.systemUIExecutables.contains(executable)
        {
            AppLogger.info("ScreenLock: system UI activated; releasing the input lock")
            // Not directly here: this handler can be delivered while the lock
            // is still being set up, and the unlock must not close its windows
            // from underneath that call stack.
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isLocked else { return }
                self.unlock(restoreUserContext: false)
            }
            return
        }

        AppLogger.info(
            "ScreenLock: re-activating the lock over \(app.localizedName ?? "another app")")
        activateWindows()
    }

    private static let systemUIBundleIdentifiers: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.SecurityAgent",
        "com.apple.ScreenSaver.Engine",
        "com.apple.screensaver",
    ]

    private static let systemUIExecutables: Set<String> = [
        "loginwindow", "SecurityAgent", "ScreenSaverEngine",
    ]

    // MARK: - Event tap

    private func startInputTap() -> Bool {
        guard
            let tap = InputTap(
                controller: self, eventMask: Self.blockedEventMask)
        else {
            AppLogger.error("ScreenLock: CGEvent.tapCreate failed")
            return false
        }
        guard tap.start() else {
            AppLogger.error("ScreenLock: event tap did not start")
            return false
        }
        inputTap = tap
        return true
    }

    private func stopInputTap() {
        inputTap?.stop()
        inputTap = nil
    }

    /// Everything the HID layer can deliver that would let the user operate the
    /// Mac: all keyboard, pointing-device, wheel and tablet events, plus
    /// NX_SYSDEFINED (14) for media/brightness/volume keys. NX_SYSDEFINED has
    /// no CGEventType constant, but a locked Mac should swallow it too.
    private static let blockedEventMask: CGEventMask = {
        let types: [CGEventType] = [
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .keyDown, .keyUp, .flagsChanged,
            .scrollWheel, .tabletPointer, .tabletProximity,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        ]
        var mask: CGEventMask = 0
        for type in types {
            mask |= CGEventMask(1) << CGEventMask(type.rawValue)
        }
        mask |= CGEventMask(1) << 14  // NX_SYSDEFINED
        // NX_ZOOM (28) and the app-defined gesture ranges (29-31): trackpad
        // pinch/swipe gestures are not part of CGEventType, but they still move
        // through the HID tap when their raw bits are in the mask.
        for rawValue in 28...31 {
            mask |= CGEventMask(1) << CGEventMask(rawValue)
        }
        return mask
    }()

    // MARK: - Permission alerts

    private func presentAccessibilityAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Accessibility Permission Needed"
        if AppConfig.accessibilityGrantedOnce {
            alert.informativeText = """
                Blocking the keyboard and mouse needs the Accessibility permission, but \
                the grant iMonitor had no longer applies to this build or copy. macOS ties \
                the permission to the exact app build.

                Remove every iMonitor entry in System Settings › Privacy & Security › \
                Accessibility with the minus button, then grant this copy again.
                """
        } else {
            alert.informativeText = """
                Blocking the keyboard and mouse needs the Accessibility permission \
                (System Settings › Privacy & Security › Accessibility).
                """
        }
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            AccessibilityPermission.request()
            AccessibilityPermission.openSystemSettings()
        }
    }

    private func presentTapFailureAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Can't Lock the Keyboard"
        alert.informativeText = """
            iMonitor could not install the input event tap. Make sure Accessibility \
            (and, if macOS lists it separately, Input Monitoring) is granted to this \
            copy of iMonitor, then try again.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            AccessibilityPermission.request()
            AccessibilityPermission.openSystemSettings()
        }
    }
}

// MARK: - The event tap

/// One installed tap and the thread running its run loop. The tap is created
/// before the thread starts (so failure is known immediately) and is enabled on
/// the thread, because a CGEventTap's source must live on the run loop that
/// services it.
private final class InputTap {
    private weak var controller: ScreenLockController?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let stateLock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private let stopped = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?
    private var cancelled = false
    private var didStop = false

    init?(controller: ScreenLockController, eventMask: CGEventMask) {
        self.controller = controller
        guard
            let port = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventMask,
                callback: screenLockEventTapCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        self.tap = port
        self.source = source
    }

    deinit {
        if let tap = tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    func start() -> Bool {
        // The thread closure retains self, so the tap cannot be deallocated
        // while the run loop or the cleanup still needs it.
        let thread = Thread { self.run() }
        thread.name = "iMonitor.ScreenLock.EventTap"
        thread.qualityOfService = .userInteractive
        thread.start()

        guard ready.wait(timeout: .now() + 1) == .success else {
            stop()
            return false
        }
        stateLock.lock()
        let started = !cancelled && runLoop != nil
        stateLock.unlock()
        if !started {
            stop()
        }
        return started
    }

    func stop() {
        stateLock.lock()
        if didStop {
            stateLock.unlock()
            return
        }
        didStop = true
        cancelled = true
        let loop = runLoop
        stateLock.unlock()

        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let loop = loop {
            CFRunLoopStop(loop)
        }
        _ = stopped.wait(timeout: .now() + 1)
    }

    private func run() {
        guard let tap = tap, let source = source else {
            ready.signal()
            stopped.signal()
            return
        }

        let loop = CFRunLoopGetCurrent()
        stateLock.lock()
        runLoop = loop
        let startCancelled = cancelled
        stateLock.unlock()

        CFRunLoopAddSource(loop, source, .commonModes)
        if !startCancelled {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        ready.signal()

        // Close the small window between `ready` and CFRunLoopRun: a stop that
        // lands here must not leave an enabled tap behind.
        stateLock.lock()
        let stopNow = cancelled
        stateLock.unlock()
        if startCancelled || stopNow {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(loop, source, .commonModes)
            invalidate()
            stopped.signal()
            return
        }

        CFRunLoopRun()

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(loop, source, .commonModes)
        invalidate()
        stopped.signal()
    }

    private func invalidate() {
        if let tap = tap, CFMachPortIsValid(tap) {
            CFMachPortInvalidate(tap)
        }
    }

    fileprivate func handle(
        type: CGEventType, event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }
        guard let controller = controller else { return nil }
        return controller.handleLockedEvent(type: type, event: event)
    }
}

private func screenLockEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo = userInfo else { return nil }
    let tap = Unmanaged<InputTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(type: type, event: event)
}

// MARK: - Cover window & view

private final class ScreenLockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class ScreenLockHoldModel: ObservableObject {
    @Published var isHolding = false
}

private struct ScreenLockView: View {
    @ObservedObject var holdModel: ScreenLockHoldModel
    let holdDuration: TimeInterval

    var body: some View {
        ZStack {
            // A flat gradient composites for free; blur/material on a 5K display
            // would burn GPU for a screen nobody is looking at.
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.07, blue: 0.10),
                    Color(red: 0.01, green: 0.01, blue: 0.02),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 6) {
                    Text(context.date, style: .time)
                        .font(.system(size: 72, weight: .thin, design: .rounded))
                    Text(context.date, style: .date)
                        .font(.system(size: 17, weight: .regular))
                        .opacity(0.7)
                }
                .foregroundColor(.white)
                .offset(y: -150)
            }

            holdIndicator

            VStack(spacing: 8) {
                Text("Screen Locked")
                    .font(.system(size: 20, weight: .semibold))
                Text("Keyboard and mouse input is disabled. Apps keep running.")
                    .font(.system(size: 12))
                    .opacity(0.65)
                Text(
                    "Hold the left mouse button for \(Int(holdDuration)) seconds, then release, to unlock"
                )
                .font(.system(size: 12, weight: .medium))
                Text("or press ⌃⌥⌘L")
                    .font(.system(size: 12, design: .monospaced))
                    .opacity(0.65)
            }
            .multilineTextAlignment(.center)
            .foregroundColor(.white)
            .padding(.horizontal, 40)
            .offset(y: 150)
        }
    }

    private var holdIndicator: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.15), lineWidth: 4)
            Circle()
                .trim(from: 0, to: holdModel.isHolding ? 1 : 0)
                .stroke(
                    Color.white.opacity(0.9),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(
                    holdModel.isHolding
                        ? .linear(duration: holdDuration) : .easeOut(duration: 0.15),
                    value: holdModel.isHolding
                )
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundColor(.white)
        }
        .frame(width: 116, height: 116)
    }
}
