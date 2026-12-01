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
import Combine

struct ScreenLockShortcut: Equatable {
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let keyLabel: String
    /// A single-character key equivalent for NSMenuItem, or "" for keys the
    /// menu system cannot represent (arrows, function keys, Return, …).
    let menuKeyEquivalent: String

    /// ⌃⌥⌘L, the historical default.
    static let `default` = ScreenLockShortcut(
        keyCode: 37,
        modifiers: [.control, .option, .command],
        keyLabel: "L",
        menuKeyEquivalent: "l")

    static let changedNotification = Notification.Name("iMonitorScreenLockShortcutChanged")

    /// True while the Settings recorder is capturing keys. AppDelegate must
    /// let those events through to the recorder instead of treating a matching
    /// chord as a lock request.
    static var isRecording = false

    static let mainModifiers: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift,
    ]

    private static let keyCodeKey = "screenLockShortcutKeyCode"
    private static let modifiersKey = "screenLockShortcutModifiers"
    private static let keyLabelKey = "screenLockShortcutKeyLabel"
    private static let menuKeyEquivalentKey = "screenLockShortcutMenuKeyEquivalent"

    static var current: ScreenLockShortcut {
        let defaults = UserDefaults.standard
        guard
            let storedKeyCode = defaults.object(forKey: keyCodeKey) as? Int,
            storedKeyCode >= 0,
            storedKeyCode <= Int(UInt16.max),
            let storedModifiers = defaults.object(forKey: modifiersKey) as? Int
        else {
            return `default`
        }

        let modifiers = NSEvent.ModifierFlags(rawValue: UInt(storedModifiers))
            .intersection(mainModifiers)
        let strongModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        guard !modifiers.intersection(strongModifiers).isEmpty else { return `default` }

        return ScreenLockShortcut(
            keyCode: UInt16(storedKeyCode),
            modifiers: modifiers,
            keyLabel: defaults.string(forKey: keyLabelKey) ?? `default`.keyLabel,
            menuKeyEquivalent: defaults.string(forKey: menuKeyEquivalentKey)
                ?? `default`.menuKeyEquivalent)
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(Int(keyCode), forKey: Self.keyCodeKey)
        defaults.set(Int(modifiers.rawValue), forKey: Self.modifiersKey)
        defaults.set(keyLabel, forKey: Self.keyLabelKey)
        defaults.set(menuKeyEquivalent, forKey: Self.menuKeyEquivalentKey)
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let pressed = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection(Self.mainModifiers)
        return event.keyCode == keyCode && pressed == modifiers
    }

    /// The lock's HID tap sees `CGEvent`s, not `NSEvent`s. Modifier raw values
    /// are the same, so only the key code and flags need converting.
    func matches(cgEvent event: CGEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let pressed = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            .intersection(.deviceIndependentFlagsMask)
            .intersection(Self.mainModifiers)
        let eventKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
        return eventKeyCode == Int64(keyCode) && pressed == modifiers
    }

    var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyLabel
    }

    /// Builds a shortcut from a recorded key-down. Returns nil for a chord
    /// without ⌘/⌥/⌃: a bare key or Shift-only shortcut would swallow ordinary
    /// typing across the system.
    static func make(from event: NSEvent) -> ScreenLockShortcut? {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection(mainModifiers)
        let strongModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        guard !modifiers.intersection(strongModifiers).isEmpty else { return nil }

        return ScreenLockShortcut(
            keyCode: event.keyCode,
            modifiers: modifiers,
            keyLabel: label(for: event),
            menuKeyEquivalent: menuKeyEquivalent(for: event))
    }

    static func label(for event: NSEvent) -> String {
        if let special = specialKeyLabels[event.keyCode] {
            return special
        }
        if let characters = event.charactersIgnoringModifiers, !characters.isEmpty {
            if characters == " " { return "Space" }
            let trimmed = characters.trimmingCharacters(in: .whitespacesAndNewlines)
            if let first = trimmed.first,
                let scalar = String(first).unicodeScalars.first,
                !CharacterSet.controlCharacters.contains(scalar),
                !(scalar.value >= 0xE000 && scalar.value <= 0xF8FF)
            {
                return String(first).uppercased()
            }
        }
        if let ansi = ansiKeyLabels[event.keyCode] {
            return ansi
        }
        return "Key \(event.keyCode)"
    }

    static func menuKeyEquivalent(for event: NSEvent) -> String {
        if let characters = event.charactersIgnoringModifiers,
            characters.count == 1,
            let scalar = characters.unicodeScalars.first,
            scalar.isASCII,
            scalar.value > 0x20,
            scalar.value < 0x7F
        {
            return characters.lowercased()
        }
        // Control+letter arrives as a control character; fall back to the
        // physical key's ANSI character so the menu can still show it.
        return ansiKeyLabels[event.keyCode]?.lowercased() ?? ""
    }

    private static let specialKeyLabels: [UInt16: String] = [
        36: "↩", 76: "⌤", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// ANSI key-code fallback used when the event's characters are a control
    /// character (Control+letter) or empty. Matching itself is by key code, so
    /// this only affects the displayed label.
    private static let ansiKeyLabels: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C",
        9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
        34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
    ]
}

/// Settings-side shortcut recorder. It installs a local event monitor only
/// while recording, so the next chord is captured before the menu bar or the
/// app's own lock shortcut handler can act on it.
final class ScreenLockShortcutRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var shortcut = ScreenLockShortcut.current

    private var monitor: Any?

    deinit {
        stop()
    }

    func toggle() {
        if isRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRecording else { return }
        // A nonactivating Settings panel can be key without making the app
        // active; the local monitor only sees events delivered to the app.
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        shortcut = ScreenLockShortcut.current
        isRecording = true
        ScreenLockShortcut.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown,
        ]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        ScreenLockShortcut.isRecording = false
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func reset() {
        stop()
        ScreenLockShortcut.default.save()
        shortcut = ScreenLockShortcut.default
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecording else { return event }

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            // Clicking anywhere (including the recorder) ends recording and
            // is swallowed so it cannot trigger another control.
            stop()
            return nil
        case .flagsChanged:
            // Consume modifier changes while recording; the chord is evaluated
            // on the following key-down.
            return nil
        case .keyDown:
            if event.keyCode == 53 {  // Escape cancels
                stop()
                return nil
            }
            guard let shortcut = ScreenLockShortcut.make(from: event) else {
                NSSound.beep()
                return nil
            }
            shortcut.save()
            self.shortcut = shortcut
            stop()
            return nil
        default:
            return event
        }
    }
}
