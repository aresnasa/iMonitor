//
//  ScreenLockTouchID.swift
//  iMonitor
//
//  Touch ID support for the screen lock. LocalAuthentication owns the system
//  biometric prompt; this wrapper only reports availability and maps failures
//  to short messages for the lock screen.
//

import Foundation
import LocalAuthentication

final class ScreenLockTouchIDAuthenticator {
    enum Result {
        case success
        /// The system dismissed an in-flight prompt before it completed, for
        /// example because another process presented its own biometric prompt.
        /// The caller may retry while it still owns the screen.
        case interrupted
        case failure(String)
    }

    private var context: LAContext?
    /// Invalidates completions from a cancelled or superseded evaluation.
    private var generation = 0

    /// True from the moment the system prompt is requested until it is
    /// dismissed. The lock controller must not reclaim activation from the
    /// prompt's process while this is set: doing so cancels the evaluation.
    private(set) var isAuthenticating = false

    /// Whether this Mac can currently offer Touch ID (sensor present, enrolled,
    /// not locked out).
    static var isAvailable: Bool {
        let context = LAContext()
        var error: NSError?
        let canEvaluate = context.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics, error: &error)
        return canEvaluate && context.biometryType == .touchID
    }

    func authenticate(completion: @escaping (Result) -> Void) {
        cancel()

        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.localizedCancelTitle = "Cancel"

        var error: NSError?
        guard
            context.canEvaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics, error: &error),
            context.biometryType == .touchID
        else {
            completion(.failure("Touch ID is unavailable. Type your password instead."))
            return
        }

        generation += 1
        let currentGeneration = generation
        self.context = context
        isAuthenticating = true

        context.evaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            localizedReason: "Unlock the iMonitor screen lock"
        ) { [weak self] success, error in
            DispatchQueue.main.async {
                guard let self = self, currentGeneration == self.generation else { return }
                self.context = nil
                self.isAuthenticating = false
                if success {
                    completion(.success)
                } else if let error = error as? LAError, error.code == .systemCancel {
                    completion(.interrupted)
                } else {
                    completion(.failure(Self.message(for: error)))
                }
            }
        }
    }

    /// Cancels an in-flight prompt. Its completion is ignored.
    func cancel() {
        generation += 1
        context?.invalidate()
        context = nil
        isAuthenticating = false
    }

    private static func message(for error: Error?) -> String {
        guard let error = error as? LAError else {
            return "Touch ID failed. Type your password or try again."
        }
        switch error.code {
        case .userCancel, .appCancel:
            return "Touch ID canceled. Type your password or try again."
        case .authenticationFailed:
            return "Touch ID didn't match. Try again or type your password."
        case .biometryLockout:
            return "Touch ID is locked. Type your password."
        case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
            return "Touch ID is unavailable. Type your password."
        default:
            return "Touch ID failed. Type your password or try again."
        }
    }
}
