//
//  GlobalShortcut.swift
//  iMonitor
//
//  A user-recordable global chord plus its UserDefaults storage and the
//  Settings recorder. Shared by the screen-lock and screen-capture shortcuts.
//

import Cocoa
import Combine

/// A key chord: physical key code plus the main modifiers. The label and the
/// menu key equivalent are stored alongside so a recorder round-trip does not
/// lose how the key should be displayed.
struct GlobalShortcut: Equatable {
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let keyLabel: String
    /// A single-character key equivalent for NSMenuItem, or "" for keys the
    /// menu system cannot represent (arrows, function keys, Return, …).
    let menuKeyEquivalent: String

    static let mainModifiers: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift,
    ]

    func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let pressed = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection(Self.mainModifiers)
        return event.keyCode == keyCode && pressed == modifiers
    }

    /// The screen-lock HID tap sees `CGEvent`s, not `NSEvent`s. Modifier raw
    /// values are the same, so only the key code and flags need converting.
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
    static func make(from event: NSEvent) -> GlobalShortcut? {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection(mainModifiers)
        let strongModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        guard !modifiers.intersection(strongModifiers).isEmpty else { return nil }

        return GlobalShortcut(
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

/// Persists one shortcut under a key prefix. The four stored keys keep the
/// established screen-lock layout (`screenLockShortcutKeyCode`, …), so existing
/// user recordings survive this type's introduction.
struct StoredShortcut {
    let prefix: String
    let `default`: GlobalShortcut

    var current: GlobalShortcut {
        let defaults = UserDefaults.standard
        guard
            let storedKeyCode = defaults.object(forKey: "\(prefix)KeyCode") as? Int,
            storedKeyCode >= 0,
            storedKeyCode <= Int(UInt16.max),
            let storedModifiers = defaults.object(forKey: "\(prefix)Modifiers") as? Int
        else {
            return `default`
        }

        let modifiers = NSEvent.ModifierFlags(rawValue: UInt(storedModifiers))
            .intersection(GlobalShortcut.mainModifiers)
        let strongModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        guard !modifiers.intersection(strongModifiers).isEmpty else { return `default` }

        return GlobalShortcut(
            keyCode: UInt16(storedKeyCode),
            modifiers: modifiers,
            keyLabel: defaults.string(forKey: "\(prefix)KeyLabel") ?? `default`.keyLabel,
            menuKeyEquivalent: defaults.string(forKey: "\(prefix)MenuKeyEquivalent")
                ?? `default`.menuKeyEquivalent)
    }

    func save(_ shortcut: GlobalShortcut) {
        let defaults = UserDefaults.standard
        defaults.set(Int(shortcut.keyCode), forKey: "\(prefix)KeyCode")
        defaults.set(Int(shortcut.modifiers.rawValue), forKey: "\(prefix)Modifiers")
        defaults.set(shortcut.keyLabel, forKey: "\(prefix)KeyLabel")
        defaults.set(shortcut.menuKeyEquivalent, forKey: "\(prefix)MenuKeyEquivalent")
    }
}

/// Settings-side shortcut recorder. It installs a local event monitor only
/// while recording, so the next chord is captured before the menu bar or the
/// app's own shortcut handlers can act on it.
final class ShortcutRecorder: ObservableObject {
    /// True while any recorder is capturing. AppDelegate must let those events
    /// reach the recorder instead of treating a matching chord as an action.
    static var isAnyRecording = false

    @Published private(set) var isRecording = false
    @Published private(set) var shortcut: GlobalShortcut

    var defaultShortcut: GlobalShortcut { storage.default }

    private let storage: StoredShortcut
    private var monitor: Any?

    init(storage: StoredShortcut) {
        self.storage = storage
        self.shortcut = storage.current
    }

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
        shortcut = storage.current
        isRecording = true
        Self.isAnyRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown,
        ]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        Self.isAnyRecording = false
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func reset() {
        stop()
        storage.save(storage.default)
        shortcut = storage.default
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
            guard let shortcut = GlobalShortcut.make(from: event) else {
                NSSound.beep()
                return nil
            }
            storage.save(shortcut)
            self.shortcut = shortcut
            stop()
            return nil
        default:
            return event
        }
    }
}
