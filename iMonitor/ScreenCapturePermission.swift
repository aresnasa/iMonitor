//
//  ScreenCapturePermission.swift
//  iMonitor
//
//  Screen Recording is a TCC permission: the app cannot read the screen (or
//  even know whether it may) without it. This is the single place that asks and
//  that deep-links to the right System Settings pane, matching
//  AccessibilityPermission's role for the input features.
//

import Cocoa
import CoreGraphics

enum ScreenCapturePermission {
    /// Whether iMonitor may capture the screen right now. Never prompts.
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Ask macOS to show the Screen Recording prompt. Returns the permission
    /// state after the prompt.
    @discardableResult
    static func request() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Deep link into the Screen Recording list in System Settings. The
    /// Privacy & Security pane moved between macOS releases, so try the known
    /// URLs in order and fall back to opening System Settings itself. Callers
    /// that run inside a menu tracking loop must dispatch this asynchronously.
    static func openSystemSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
        AppLogger.warn(
            "ScreenCapturePermission: Settings deep links failed; launching System Settings")
        NSWorkspace.shared.open(
            URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    /// Posted after the app returns to the foreground, so the Settings row can
    /// re-read the state after the user visited System Settings.
    static let mayHaveChangedNotification = Notification.Name(
        "iMonitorScreenCaptureMayHaveChanged")
}
