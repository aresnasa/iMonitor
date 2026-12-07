//
//  ScreenLockShortcut.swift
//  iMonitor
//
//  The shortcut that starts the screen lock while iMonitor is unlocked. It is
//  user-recordable and persisted in UserDefaults. While the lock is active the
//  shortcut is consumed but does not unlock: the lock-screen password is the
//  only way out.
//

import Cocoa

enum ScreenLockShortcut {
    /// ⌃⌥⌘L, the historical default.
    static let `default` = GlobalShortcut(
        keyCode: 37,
        modifiers: [.control, .option, .command],
        keyLabel: "L",
        menuKeyEquivalent: "l")

    /// Keeps the established UserDefaults key prefix, so recordings made before
    /// the shared `GlobalShortcut` type existed still load.
    static let storage = StoredShortcut(prefix: "screenLockShortcut", default: `default`)

    static var current: GlobalShortcut { storage.current }

    static let changedNotification = Notification.Name("iMonitorScreenLockShortcutChanged")
}
