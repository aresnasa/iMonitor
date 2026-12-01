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

    /// True when the current lock can be opened with the mouse-hold gesture or
    /// the unlock shortcut. A configured password disables both paths, so the
    /// keyboard-monitor fallback in AppDelegate must not bypass it.
    var canUnlockWithShortcut: Bool {
        isLocked && !lockModel.requiresPassword
    }

    private var windows: [ScreenLockWindow] = []
    private let lockModel = ScreenLockModel()
    private let holdQueue = DispatchQueue(label: "com.aresnasa.iMonitor.screenlock.hold")
    private var holdStartTime: DispatchTime?
    private let passwordQueue = DispatchQueue(
        label: "com.aresnasa.iMonitor.screenlock.password")
    private var passwordBuffer = ""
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

        // A focused SecureField in Settings enables Secure Event Input, which
        // can prevent a freshly installed keyboard tap from seeing events.
        for window in NSApp.windows {
            window.makeFirstResponder(nil)
        }

        let passwordRequired = ScreenLockPassword.isSet
        guard startInputTap(passwordRequired: passwordRequired) else {
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            presentTapFailureAlert()
            return
        }

        isLocked = true
        lockModel.isHolding = false
        lockModel.requiresPassword = passwordRequired
        lockModel.passwordLength = 0
        lockModel.errorMessage = nil
        passwordQueue.sync { self.passwordBuffer = "" }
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
        warpCursorToUnlockTarget(passwordRequired: passwordRequired)
        keepDisplayAwake(true)
        AppLogger.info(
            "ScreenLock: locked (displays=\(windows.count), password=\(passwordRequired))")
    }

    func unlock(restoreUserContext: Bool = true) {
        guard isLocked else { return }
        isLocked = false

        // Restore input first: the cover windows should not disappear while the
        // underlying app still cannot receive events.
        stopInputTap()
        cancelHold()
        lockModel.isHolding = false
        lockModel.passwordLength = 0
        lockModel.errorMessage = nil
        passwordQueue.sync { self.passwordBuffer = "" }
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
        type: CGEventType, event: CGEvent, passwordRequired: Bool
    ) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The tap was disabled (a slow callback, or Secure Event Input).
            // InputTap already re-enabled it; drop a hold that may be running.
            cancelHold()
            if passwordRequired {
                clearPasswordEntry()
            }
        case .keyDown:
            if passwordRequired {
                handlePasswordKey(event)
            } else if isUnlockShortcut(event) {
                cancelHold()
                requestUnlock()
            }
        case .leftMouseDown:
            if !passwordRequired {
                beginHold()
            }
        case .leftMouseUp:
            if !passwordRequired {
                releaseHold()
            }
        default:
            break
        }
        return nil
    }

    private func requestUnlock(recoveryUsed: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            if recoveryUsed {
                // Clear the stored password first so the next lock no longer
                // asks for it, then open the cover and tell the user.
                ScreenLockPassword.clear()
            }
            self.unlock()
            if recoveryUsed {
                self.presentRecoveryClearedNotice()
            }
        }
    }

    // MARK: - Hold to unlock

    private func beginHold() {
        holdQueue.async { [weak self] in
            guard let self = self else { return }
            self.holdStartTime = .now()
            DispatchQueue.main.async {
                guard self.isLocked else { return }
                self.lockModel.isHolding = true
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
                self.lockModel.isHolding = false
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
                self.lockModel.isHolding = false
            }
        }
    }

    // MARK: - Password entry

    /// Called on the event tap thread for each key-down while a password is
    /// required. All keyboard events are still swallowed for the rest of the
    /// system; only the password state machine below sees them.
    private func handlePasswordKey(_ event: CGEvent) {
        // Key repeats would append the same character over and over.
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch keyCode {
        case 36, 76:  // Return / keypad Enter
            submitPassword()
            return
        case 51, 117:  // Delete / forward delete
            deletePasswordCharacter()
            return
        case 53:  // Escape clears the field
            clearPasswordEntry()
            return
        default:
            break
        }

        // Command/Control combinations are shortcuts, not password text.
        let shortcutModifiers: CGEventFlags = [.maskCommand, .maskControl]
        if !event.flags.intersection(shortcutModifiers).isEmpty { return }

        guard let typed = printableString(for: event) else { return }
        appendPassword(typed)
    }

    /// The lock screen only accepts printable ASCII, matching what Settings
    /// accepts. The HID layer sees raw key events, so IME-composed text and
    /// non-ASCII input could not be reproduced reliably at unlock time.
    private func printableString(for event: CGEvent) -> String? {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(
            maxStringLength: buffer.count,
            actualStringLength: &length,
            unicodeString: &buffer)
        guard length > 0, length <= buffer.count else { return nil }

        let string = String(utf16CodeUnits: buffer, count: length)
        guard !string.isEmpty else { return nil }
        let isPrintableASCII = string.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && scalar.value >= 0x20 && scalar.value < 0x7F
        }
        return isPrintableASCII ? string : nil
    }

    private func appendPassword(_ text: String) {
        passwordQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.passwordBuffer.count < ScreenLockPassword.maximumLength else { return }
            self.passwordBuffer += text
            if self.passwordBuffer.count > ScreenLockPassword.maximumLength {
                self.passwordBuffer = String(
                    self.passwordBuffer.prefix(ScreenLockPassword.maximumLength))
            }
            let count = self.passwordBuffer.count
            DispatchQueue.main.async {
                self.lockModel.passwordLength = count
                self.lockModel.errorMessage = nil
            }
        }
    }

    private func deletePasswordCharacter() {
        passwordQueue.async { [weak self] in
            guard let self = self, !self.passwordBuffer.isEmpty else { return }
            self.passwordBuffer.removeLast()
            let count = self.passwordBuffer.count
            DispatchQueue.main.async {
                self.lockModel.passwordLength = count
                self.lockModel.errorMessage = nil
            }
        }
    }

    private func clearPasswordEntry() {
        passwordQueue.async { [weak self] in
            guard let self = self else { return }
            self.passwordBuffer = ""
            DispatchQueue.main.async {
                self.lockModel.passwordLength = 0
                self.lockModel.errorMessage = nil
            }
        }
    }

    private func submitPassword() {
        passwordQueue.async { [weak self] in
            guard let self = self else { return }
            let candidate = self.passwordBuffer
            guard !candidate.isEmpty else { return }

            if ScreenLockPassword.isRecoveryCode(candidate) {
                self.passwordBuffer = ""
                AppLogger.info("ScreenLock: recovery code accepted; clearing the password")
                DispatchQueue.main.async {
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = nil
                }
                self.requestUnlock(recoveryUsed: true)
                return
            }

            if ScreenLockPassword.verify(candidate) {
                self.passwordBuffer = ""
                DispatchQueue.main.async {
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = nil
                }
                self.requestUnlock()
            } else {
                self.passwordBuffer = ""
                DispatchQueue.main.async {
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = "Incorrect password"
                    NSHapticFeedbackManager.defaultPerformer.perform(
                        .generic, performanceTime: .now)
                }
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
                    lockModel: lockModel,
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

    /// Park the pointer where it is useful: on the hold ring in the middle of
    /// the main display, or out of the way when the lock asks for a password.
    /// Mouse movement is suppressed by the tap either way.
    private func warpCursorToUnlockTarget(passwordRequired: Bool) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if passwordRequired {
            // Bottom-center, not a corner: parking the pointer in a hot corner
            // could trigger Mission Control / Quick Note while locked.
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.maxY - 100))
        } else {
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }

    @objc private func screensDidChange(_ notification: Notification) {
        guard isLocked else { return }
        AppLogger.info("ScreenLock: display configuration changed, rebuilding the cover")
        showWindows()
        activateWindows()
        warpCursorToUnlockTarget(passwordRequired: lockModel.requiresPassword)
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

    private func startInputTap(passwordRequired: Bool) -> Bool {
        guard
            let tap = InputTap(
                controller: self,
                eventMask: Self.blockedEventMask,
                passwordRequired: passwordRequired)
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

    private func presentRecoveryClearedNotice() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Screen Lock Password Cleared"
        alert.informativeText = """
            The recovery code was accepted and the screen was unlocked. Set a new
            password in Settings › Screen Lock, or leave it empty to use the mouse-hold
            and \u{2303}\u{2325}\u{2318}L unlock instead.
            """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - The event tap

/// One installed tap and the thread running its run loop. The tap is created
/// before the thread starts (so failure is known immediately) and is enabled on
/// the thread, because a CGEventTap's source must live on the run loop that
/// services it.
private final class InputTap {
    private weak var controller: ScreenLockController?
    private let passwordRequired: Bool
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let stateLock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private let stopped = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?
    private var cancelled = false
    private var didStop = false

    init?(
        controller: ScreenLockController,
        eventMask: CGEventMask,
        passwordRequired: Bool
    ) {
        self.controller = controller
        self.passwordRequired = passwordRequired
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
        return controller.handleLockedEvent(
            type: type, event: event, passwordRequired: passwordRequired)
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

private final class ScreenLockModel: ObservableObject {
    /// True when a lock password is configured; the hold gesture and the
    /// unlock shortcut are disabled in that mode.
    @Published var requiresPassword = false
    @Published var passwordLength = 0
    @Published var errorMessage: String?
    @Published var isHolding = false
}

private struct ScreenLockView: View {
    @ObservedObject var lockModel: ScreenLockModel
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

            clock
                .offset(y: lockModel.requiresPassword ? -210 : -150)

            if lockModel.requiresPassword {
                passwordPrompt
                passwordHint
                    .offset(y: 160)
            } else {
                holdIndicator
                holdHint
                    .offset(y: 150)
            }
        }
    }

    private var clock: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(spacing: 6) {
                Text(context.date, style: .time)
                    .font(.system(size: 72, weight: .thin, design: .rounded))
                Text(context.date, style: .date)
                    .font(.system(size: 17, weight: .regular))
                    .opacity(0.7)
            }
            .foregroundColor(.white)
        }
    }

    private var passwordPrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .regular))
            Text("Screen Locked")
                .font(.system(size: 20, weight: .semibold))
            Text("Enter your iMonitor lock password")
                .font(.system(size: 12))
                .opacity(0.65)

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.white.opacity(0.08))
                if lockModel.passwordLength == 0 {
                    Text("Password")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.3))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                } else {
                    HStack(spacing: 6) {
                        ForEach(0..<min(lockModel.passwordLength, 16), id: \.self) { _ in
                            Circle()
                                .fill(Color.white.opacity(0.9))
                                .frame(width: 7, height: 7)
                        }
                        if lockModel.passwordLength > 16 {
                            Text("…")
                                .font(.system(size: 13))
                                .foregroundColor(.white.opacity(0.6))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                }
            }
            .frame(width: 260, height: 44)

            Text(lockModel.errorMessage ?? " ")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.red.opacity(0.9))
                .opacity(lockModel.errorMessage == nil ? 0 : 1)

            Text("Press Return to unlock")
                .font(.system(size: 12))
                .opacity(0.65)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 40)
    }

    private var passwordHint: some View {
        Text("Forgot it? Use the recovery code, then press Return.")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.4))
    }

    private var holdHint: some View {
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
    }

    private var holdIndicator: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.15), lineWidth: 4)
            Circle()
                .trim(from: 0, to: lockModel.isHolding ? 1 : 0)
                .stroke(
                    Color.white.opacity(0.9),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(
                    lockModel.isHolding
                        ? .linear(duration: holdDuration) : .easeOut(duration: 0.15),
                    value: lockModel.isHolding
                )
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundColor(.white)
        }
        .frame(width: 116, height: 116)
    }
}
