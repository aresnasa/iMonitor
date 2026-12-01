//
//  ScreenLockPassword.swift
//  iMonitor
//
//  Optional password for the iMonitor screen lock. The password is stored as a
//  salted SHA-256 hash in UserDefaults, never as plain text. Like the lock
//  itself this is a convenience feature, not a security boundary: the macOS
//  session stays unlocked and the fixed recovery code below can clear it.
//

import CryptoKit
import Foundation

enum ScreenLockPassword {
    /// Deliberate recovery code. Typing this at the lock screen clears the
    /// stored password and unlocks, so forgetting the password cannot strand
    /// the Mac on the iMonitor cover.
    static let recoveryCode = "universe42"

    static let maximumLength = 64
    static let changedNotification = Notification.Name("iMonitorScreenLockPasswordChanged")

    private static let saltKey = "screenLockPasswordSalt"
    private static let hashKey = "screenLockPasswordHash"

    /// Whether a lock password has been configured.
    static var isSet: Bool {
        let salt = UserDefaults.standard.data(forKey: saltKey) ?? Data()
        let hash = UserDefaults.standard.data(forKey: hashKey) ?? Data()
        return !salt.isEmpty && !hash.isEmpty
    }

    /// Stores a new password. Returns false when the password is empty, too
    /// long, or contains anything outside printable ASCII: the lock screen
    /// captures keys at the HID layer, so non-ASCII/IME input could not be
    /// reproduced reliably at unlock time.
    @discardableResult
    static func set(_ password: String) -> Bool {
        guard isValid(password) else { return false }
        let salt = Data((0..<16).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        let hash = digest(password, salt: salt)
        let defaults = UserDefaults.standard
        defaults.set(salt, forKey: saltKey)
        defaults.set(hash, forKey: hashKey)
        NotificationCenter.default.post(name: changedNotification, object: nil)
        return true
    }

    static func verify(_ password: String) -> Bool {
        guard isSet else { return false }
        let defaults = UserDefaults.standard
        guard let salt = defaults.data(forKey: saltKey),
            let stored = defaults.data(forKey: hashKey)
        else { return false }

        let candidate = digest(password, salt: salt)
        guard candidate.count == stored.count else { return false }
        // Constant-time comparison: the cost is irrelevant for a 32-byte hash,
        // and it keeps the verification from leaking a matching prefix.
        var difference: UInt8 = 0
        for (lhs, rhs) in zip(candidate, stored) {
            difference |= lhs ^ rhs
        }
        return difference == 0
    }

    /// Removes the stored password. The next lock uses the hold / shortcut
    /// unlock instead.
    static func clear() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: saltKey)
        defaults.removeObject(forKey: hashKey)
        NotificationCenter.default.post(name: changedNotification, object: nil)
    }

    static func isRecoveryCode(_ input: String) -> Bool {
        input == recoveryCode
    }

    private static func isValid(_ password: String) -> Bool {
        guard !password.isEmpty, password.count <= maximumLength else { return false }
        return password.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && scalar.value >= 0x20 && scalar.value < 0x7F
        }
    }

    private static func digest(_ password: String, salt: Data) -> Data {
        Data(SHA256.hash(data: salt + Data(password.utf8)))
    }
}
