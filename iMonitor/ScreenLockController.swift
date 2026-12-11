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

    /// Whether the input lock is currently active.
    private(set) var isLocked = false

    private var windows: [ScreenLockWindow] = []
    private let lockModel = ScreenLockModel()
    private let passwordQueue = DispatchQueue(
        label: "com.aresnasa.iMonitor.screenlock.password")
    private var passwordBuffer = ""
    private var inputTap: InputTap?
    private var cursorBeforeLock: CGPoint?
    private var appBeforeLock: NSRunningApplication?
    private var workspaceObserver: NSObjectProtocol?
    private var isPresentingAlert = false
    private var passwordEditorController: ScreenLockPasswordEditorController?
    private let touchIDAuthenticator = ScreenLockTouchIDAuthenticator()
    /// Pending automatic Touch ID re-request. Another process can take the
    /// system biometric prompt away from the lock screen; the lock retries so
    /// its own prompt is the one the next fingerprint read is matched against.
    private var touchIDRetryWorkItem: DispatchWorkItem?
    private var touchIDRetryCount = 0
    /// Set once the user starts typing a password. Automatic Touch ID claims
    /// stay out of the way until the user explicitly asks for Touch ID again.
    private var isEnteringPassword = false
    private let powerAssertion = ScreenLockPowerAssertion()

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
        guard !isLocked, !isPresentingAlert, passwordEditorController == nil else { return }

        guard AccessibilityPermission.isGranted else {
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            presentAccessibilityAlert()
            return
        }

        if !ScreenLockPassword.hasCustomPassword,
            !AppConfig.screenLockFirstUsePasswordSetupCompleted
        {
            presentFirstUsePasswordSetup()
            return
        }

        performLock()
    }

    /// Opens the password editor from Settings. This only changes configuration,
    /// so it does not need Accessibility; the lock itself still checks it.
    func presentPasswordEditor() {
        guard !isLocked, !isPresentingAlert, passwordEditorController == nil else { return }
        let mode: ScreenLockPasswordEditorMode =
            ScreenLockPassword.hasCustomPassword ? .settingsChange : .settingsSet
        presentPasswordEditor(mode: mode) { _ in }
    }

    private func presentFirstUsePasswordSetup() {
        presentPasswordEditor(mode: .firstUse) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .saved, .useDefault:
                self.performLock()
            case .cancelled:
                break
            }
        }
    }

    private func presentPasswordEditor(
        mode: ScreenLockPasswordEditorMode,
        onFinished: @escaping (ScreenLockPasswordEditorResult) -> Void
    ) {
        guard passwordEditorController == nil else { return }
        let editor = ScreenLockPasswordEditorController(mode: mode) { [weak self] result in
            guard let self = self else { return }
            self.passwordEditorController = nil
            onFinished(result)
        }
        passwordEditorController = editor
        editor.present()
    }

    private func performLock() {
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

        guard startInputTap() else {
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            presentTapFailureAlert()
            return
        }

        isLocked = true
        lockModel.passwordLength = 0
        lockModel.errorMessage = nil
        lockModel.touchIDAvailable = ScreenLockTouchIDAuthenticator.isAvailable
        lockModel.touchIDMessage = nil
        cancelTouchIDRetries()
        isEnteringPassword = false
        touchIDAuthenticator.cancel()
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
        parkCursor(touchIDAvailable: lockModel.touchIDAvailable)
        keepSystemAwake(true)
        AppLogger.info(
            "ScreenLock: locked (displays=\(windows.count), touchID=\(lockModel.touchIDAvailable))")

        // Another app's biometric prompt may already be in front at lock time;
        // its activation notification fired before the lock was up. Take that
        // prompt over too, so the user cannot authenticate the other app while
        // the lock is displayed.
        if lockModel.touchIDAvailable, !isEnteringPassword,
            !touchIDAuthenticator.isAuthenticating,
            let previous = appBeforeLock, Self.isBiometricUIApplication(previous)
        {
            AppLogger.info("ScreenLock: taking over the Touch ID prompt that was already up")
            claimTouchIDPrompt()
        }
    }

    func unlock(restoreUserContext: Bool = true) {
        guard isLocked else { return }
        isLocked = false

        // Restore input first: the cover windows should not disappear while the
        // underlying app still cannot receive events.
        stopInputTap()
        cancelTouchIDRetries()
        isEnteringPassword = false
        touchIDAuthenticator.cancel()
        lockModel.passwordLength = 0
        lockModel.errorMessage = nil
        lockModel.touchIDMessage = nil
        passwordQueue.sync { self.passwordBuffer = "" }
        closeWindows()
        keepSystemAwake(false)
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
            // InputTap already re-enabled it; drop a partial password because
            // the missing keystrokes would make it unusable.
            clearPasswordEntry()
        case .keyDown:
            // The lock shortcut starts the lock while unlocked; while locked it
            // must not be typed into the password field. This matters for
            // user-recorded chords containing Option without Command/Control.
            if !ScreenLockShortcut.current.matches(cgEvent: event) {
                handlePasswordKey(event)
            }
        case .leftMouseDown, .leftMouseUp:
            // The pointer is parked on the Touch ID button at the center of the
            // main display. Only left clicks are allowed through, and only the
            // lock cover is above every other window, so this cannot operate
            // the apps underneath.
            return Unmanaged.passUnretained(event)
        default:
            break
        }
        return nil
    }

    // MARK: - Touch ID

    /// The fingerprint button is an explicit choice: it restores Touch ID even
    /// if the user had started typing a password, and resets the retry budget.
    private func touchIDButtonPressed() {
        guard isLocked else { return }
        isEnteringPassword = false
        authenticateWithTouchID()
    }

    private func authenticateWithTouchID(isRetry: Bool = false) {
        guard isLocked else { return }
        if !isRetry {
            cancelTouchIDRetries()
        }
        AppLogger.info(
            isRetry
                ? "ScreenLock: re-claiming the Touch ID prompt"
                : "ScreenLock: Touch ID prompt requested")
        lockModel.touchIDMessage = "Waiting for Touch ID…"
        touchIDAuthenticator.authenticate { [weak self] result in
            // The authenticator calls back on the main queue.
            guard let self = self, self.isLocked else { return }
            switch result {
            case .success:
                AppLogger.info("ScreenLock: Touch ID authenticated")
                self.cancelTouchIDRetries()
                self.lockModel.touchIDMessage = nil
                self.requestUnlock()
            case .interrupted:
                // Another process presented a biometric prompt and the system
                // dismissed ours. The lock screen outranks it: re-assert the
                // lock prompt so the next fingerprint read unlocks iMonitor.
                AppLogger.info("ScreenLock: Touch ID prompt was taken over; retrying")
                self.scheduleTouchIDRetry()
            case .failure(let message):
                AppLogger.warn("ScreenLock: Touch ID failed: \(message)")
                self.cancelTouchIDRetries()
                self.lockModel.touchIDMessage = message
            }
        }
    }

    /// The system allows one biometric prompt at a time. When it interrupts the
    /// lock screen's evaluation, re-claim the prompt after a short delay. The
    /// retry count is bounded: if the competing app keeps asking, endless
    /// ping-ponging would make the sensor unusable.
    private func scheduleTouchIDRetry() {
        touchIDRetryWorkItem?.cancel()
        touchIDRetryWorkItem = nil
        guard !isEnteringPassword else { return }
        guard touchIDRetryCount < Self.touchIDRetryLimit else {
            touchIDRetryCount = 0
            lockModel.touchIDMessage =
                "Touch ID is in use by another app. Try again or type your password."
            AppLogger.warn("ScreenLock: giving up on re-claiming the Touch ID prompt")
            return
        }
        touchIDRetryCount += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isLocked, !self.isEnteringPassword else { return }
            self.touchIDRetryWorkItem = nil
            self.activateWindows()
            self.authenticateWithTouchID(isRetry: true)
        }
        touchIDRetryWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.touchIDRetryDelay, execute: work)
    }

    private func cancelTouchIDRetries() {
        touchIDRetryWorkItem?.cancel()
        touchIDRetryWorkItem = nil
        touchIDRetryCount = 0
    }

    /// Starting to type a password cancels a visible Touch ID prompt so the
    /// password field is never trapped behind the system dialog.
    private func cancelTouchIDForPasswordEntry() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            self.isEnteringPassword = true
            self.cancelTouchIDRetries()
            self.touchIDAuthenticator.cancel()
            self.lockModel.touchIDMessage = nil
        }
    }

    /// The screen-lock password always accepts the built-in default. If a
    /// custom password is configured, entering the default also clears it.
    private func requestUnlock(clearedCustomPassword: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            if clearedCustomPassword {
                ScreenLockPassword.clearCustomPassword()
                AppConfig.screenLockFirstUsePasswordSetupCompleted = true
            }
            self.unlock()
            if clearedCustomPassword {
                self.presentPasswordResetNotice()
            }
        }
    }

    // MARK: - Password entry

    /// Called on the event tap thread for each key-down while a password is
    /// required. All keyboard events are still swallowed for the rest of the
    /// system; only the password state machine below sees them.
    private func handlePasswordKey(_ event: CGEvent) {
        // A key-down means the user chose the password path; dismiss an active
        // Touch ID prompt. Key repeats are also harmless here.
        cancelTouchIDForPasswordEntry()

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

    /// Reads the characters produced by a key event. There is no complexity
    /// policy: any non-control characters the current keyboard layout produces
    /// are accepted. IME-composed text is not visible at this layer, but the
    /// default password `universe42` is always available as a fallback.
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
        let isPrintable = string.unicodeScalars.allSatisfy { scalar in
            // Skip controls and the private-use range the system uses for
            // function/arrow keys; those are not password characters.
            !CharacterSet.controlCharacters.contains(scalar)
                && !(scalar.value >= 0xE000 && scalar.value <= 0xF8FF)
        }
        return isPrintable ? string : nil
    }

    private func appendPassword(_ text: String) {
        passwordQueue.async { [weak self] in
            guard let self = self else { return }
            self.passwordBuffer += text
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

            if ScreenLockPassword.isDefaultPassword(candidate) {
                // The default password always unlocks. If a custom password is
                // set, it is cleared as part of the reset.
                let hadCustomPassword = ScreenLockPassword.hasCustomPassword
                self.passwordBuffer = ""
                DispatchQueue.main.async {
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = nil
                }
                self.requestUnlock(clearedCustomPassword: hadCustomPassword)
                return
            }

            if ScreenLockPassword.verifyCustomPassword(candidate) {
                self.passwordBuffer = ""
                DispatchQueue.main.async {
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = nil
                }
                self.requestUnlock()
            } else {
                self.passwordBuffer = ""
                DispatchQueue.main.async {
                    self.isEnteringPassword = false
                    self.lockModel.passwordLength = 0
                    self.lockModel.errorMessage = "Incorrect password"
                    NSHapticFeedbackManager.defaultPerformer.perform(
                        .generic, performanceTime: .now)
                }
            }
        }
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
                    onTouchID: { [weak self] in self?.touchIDButtonPressed() }))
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

    /// Park the pointer on the Touch ID button at the center of the main display
    /// when it is available; otherwise keep it at the bottom-center, away from
    /// hot corners. Mouse movement stays suppressed, so the pointer cannot
    /// wander; only left clicks are passed through to the lock cover.
    private func parkCursor(touchIDAvailable: Bool) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if touchIDAvailable {
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
        } else {
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.maxY - 100))
        }
    }

    @objc private func screensDidChange(_ notification: Notification) {
        guard isLocked else { return }
        AppLogger.info("ScreenLock: display configuration changed, rebuilding the cover")
        showWindows()
        activateWindows()
        parkCursor(touchIDAvailable: lockModel.touchIDAvailable)
    }

    @objc private func systemUIWillTakeOver(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLocked else { return }
            AppLogger.info("ScreenLock: releasing input for a system UI event")
            self.unlock(restoreUserContext: false)
        }
    }

    /// Keep the cover visible and the whole system awake while the lock is up:
    /// idle system sleep, display dimming and disk parking are suppressed, and
    /// the samplers stay out of App Nap. Letting the Mac sleep would turn the
    /// lock into the normal macOS login screen on wake, which is exactly what
    /// this feature is meant to avoid.
    private func keepSystemAwake(_ awake: Bool) {
        if awake {
            powerAssertion.acquire()
        } else {
            powerAssertion.release()
        }
    }

    /// If another app takes activation while locked, take it back. A secure
    /// text field in that app would otherwise enable Secure Event Input and
    /// prevent the tap from seeing the keyboard. System UI (login window,
    /// screensaver, SecurityAgent) is the exception: it must be allowed through,
    /// and the input tap must go with it. A biometric prompt from another app is
    /// dismissed and replaced by the lock screen's own Touch ID prompt.
    private func anotherAppDidActivate(_ notification: Notification) {
        guard isLocked,
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }

        let bundleID = app.bundleIdentifier ?? ""
        let executable = app.executableURL?.lastPathComponent ?? ""

        // The Touch ID prompt is hosted by coreautha. Reclaiming activation (or
        // releasing the lock) while it is up dismisses the prompt before the
        // user can touch the sensor, so leave it in front during evaluation.
        if Self.isBiometricUIApplication(app) {
            if touchIDAuthenticator.isAuthenticating {
                AppLogger.info("ScreenLock: leaving the Touch ID prompt in front")
                return
            }

            // The lock screen outranks other apps for Touch ID. Dismiss the
            // foreign prompt and immediately present ours again, so the next
            // fingerprint read unlocks iMonitor. The other app's request was
            // interrupted and can be retried after the lock is gone.
            if lockModel.touchIDAvailable, !isEnteringPassword {
                AppLogger.info(
                    "ScreenLock: another app requested Touch ID; reclaiming the prompt")
                claimTouchIDPrompt()
            } else {
                AppLogger.info("ScreenLock: dismissing another app's Touch ID prompt")
                activateWindows()
            }
            return
        }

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

    /// Puts the lock screen back in front, which dismisses the competing
    /// prompt, and immediately asks for Touch ID again.
    private func claimTouchIDPrompt() {
        cancelTouchIDRetries()
        activateWindows()
        authenticateWithTouchID(isRetry: true)
    }

    /// Whether the process is the system agent that hosts biometric prompts.
    private static func isBiometricUIApplication(_ app: NSRunningApplication) -> Bool {
        let bundleID = app.bundleIdentifier ?? ""
        let executable = app.executableURL?.lastPathComponent ?? ""
        return biometricUIBundleIdentifiers.contains(bundleID)
            || biometricUIExecutables.contains(executable)
    }

    private static let touchIDRetryLimit = 3
    private static let touchIDRetryDelay: TimeInterval = 0.25

    /// The biometric prompt process. It is deliberately separate from the
    /// system UI list below: that list releases the lock, which must not happen
    /// when our own Touch ID prompt appears.
    private static let biometricUIBundleIdentifiers: Set<String> = [
        "com.apple.LocalAuthentication.UIAgent"
    ]

    private static let biometricUIExecutables: Set<String> = [
        "coreautha"
    ]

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
                controller: self,
                eventMask: Self.blockedEventMask)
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

    private func presentPasswordResetNotice() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Custom Screen Lock Password Cleared"
        alert.informativeText = """
            The default password was accepted and the custom screen-lock password was
            cleared. The lock now uses the default password \(ScreenLockPassword.defaultPassword)
            until a new custom password is set in Settings › Screen Lock.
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
        eventMask: CGEventMask
    ) {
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

private final class ScreenLockModel: ObservableObject {
    @Published var passwordLength = 0
    @Published var errorMessage: String?
    @Published var touchIDAvailable = false
    @Published var touchIDMessage: String?
}

private struct ScreenLockView: View {
    @ObservedObject var lockModel: ScreenLockModel
    let onTouchID: () -> Void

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
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 24)

            passwordPrompt
                .offset(y: lockModel.touchIDAvailable ? -150 : 0)

            if lockModel.touchIDAvailable {
                touchIDButton
                if let message = lockModel.touchIDMessage {
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundColor(.orange.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                        .offset(y: 82)
                }
            }

            passwordHint
                .offset(y: 160)
        }
    }

    private var clock: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(spacing: 6) {
                Text(context.date, style: .time)
                    .font(.system(size: 56, weight: .thin, design: .rounded))
                Text(context.date, style: .date)
                    .font(.system(size: 15, weight: .regular))
                    .opacity(0.7)
            }
            .foregroundColor(.white)
        }
    }

    private var passwordPrompt: some View {
        VStack(spacing: 14) {
            // With Touch ID the fingerprint button is the central icon; the
            // lock icon would make the prompt tall enough to collide with it.
            if !lockModel.touchIDAvailable {
                Image(systemName: "lock.fill")
                    .font(.system(size: 40, weight: .regular))
            }
            Text("Screen Locked")
                .font(.system(size: 20, weight: .semibold))
            Text(
                lockModel.touchIDAvailable
                    ? "Touch ID or type your password"
                    : "Enter your iMonitor lock password"
            )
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

    private var touchIDButton: some View {
        Button(action: onTouchID) {
            VStack(spacing: 6) {
                Image(systemName: "touchid")
                    .font(.system(size: 44, weight: .light))
                Text("Use Touch ID")
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(.white)
            .frame(width: 112, height: 112)
            .background(Circle().fill(Color.white.opacity(0.08)))
            .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var passwordHint: some View {
        Text("Forgot it? The default reset password from Settings always works.")
            .font(.system(size: 10))
            .foregroundColor(.white.opacity(0.4))
    }
}
