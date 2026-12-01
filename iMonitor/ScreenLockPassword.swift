//
//  ScreenLockPassword.swift
//  iMonitor
//
//  Screen-lock password storage. A custom password is optional; the built-in
//  default password "universe42" always unlocks and also resets a custom one.
//  This is a convenience screen lock, not a security boundary: macOS itself is
//  never locked.
//
//  Custom passwords are stored as a salted SHA-256 hash in UserDefaults, never
//  as plain text. There is deliberately no complexity policy: the user can set
//  any non-empty password they can type again.
//

import CryptoKit
import Foundation

enum ScreenLockPassword {
    /// The default unlock password, and the reset code for a custom password.
    /// Entering it at the lock screen always unlocks; if a custom password is
    /// configured, it is cleared at the same time.
    static let defaultPassword = "universe42"

    static let changedNotification = Notification.Name("iMonitorScreenLockPasswordChanged")

    private static let saltKey = "screenLockPasswordSalt"
    private static let hashKey = "screenLockPasswordHash"

    /// Whether the user has configured a password of their own. When false the
    /// lock screen uses `defaultPassword`.
    static var hasCustomPassword: Bool {
        let salt = UserDefaults.standard.data(forKey: saltKey) ?? Data()
        let hash = UserDefaults.standard.data(forKey: hashKey) ?? Data()
        return !salt.isEmpty && !hash.isEmpty
    }

    /// Stores a custom password. Empty input is ignored (use
    /// `clearCustomPassword()` to go back to the default password). Any
    /// non-empty string is accepted.
    static func setCustomPassword(_ password: String) {
        guard !password.isEmpty else { return }
        let salt = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        let hash = digest(password, salt: salt)
        let defaults = UserDefaults.standard
        defaults.set(salt, forKey: saltKey)
        defaults.set(hash, forKey: hashKey)
        NotificationCenter.default.post(name: changedNotification, object: nil)
    }

    /// Reverts to `defaultPassword`.
    static func clearCustomPassword() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: saltKey)
        defaults.removeObject(forKey: hashKey)
        NotificationCenter.default.post(name: changedNotification, object: nil)
    }

    static func isDefaultPassword(_ input: String) -> Bool {
        input == defaultPassword
    }

    /// Verifies a configured custom password. The default password is checked
    /// separately by `isDefaultPassword` and is not stored here.
    static func verifyCustomPassword(_ password: String) -> Bool {
        guard hasCustomPassword else { return false }
        let defaults = UserDefaults.standard
        guard let salt = defaults.data(forKey: saltKey),
            let stored = defaults.data(forKey: hashKey)
        else { return false }

        let candidate = digest(password, salt: salt)
        guard candidate.count == stored.count else { return false }
        // Constant-time comparison: the cost is irrelevant for a 32-byte hash,
        // and it keeps verification from leaking a matching prefix.
        var difference: UInt8 = 0
        for (lhs, rhs) in zip(candidate, stored) {
            difference |= lhs ^ rhs
        }
        return difference == 0
    }

    private static func digest(_ password: String, salt: Data) -> Data {
        Data(SHA256.hash(data: salt + Data(password.utf8)))
    }
}
