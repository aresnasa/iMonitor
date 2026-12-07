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

    /// Deep link into the Screen Recording list in System Settings.
    static func openSystemSettings() {
        let url = URL(
            string:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )!
        NSWorkspace.shared.open(url)
    }

    /// Posted after the app returns to the foreground, so the Settings row can
    /// re-read the state after the user visited System Settings.
    static let mayHaveChangedNotification = Notification.Name(
        "iMonitorScreenCaptureMayHaveChanged")
}
