//
//  ScreenLockPasswordEditor.swift
//  iMonitor
//
//  The standalone "set / change screen-lock password" window. It is used in
//  three places: the first-use prompt before locking, "Set Password…" in
//  Settings, and "Change Password…" when a custom password already exists.
//
//  There is deliberately no complexity policy: only a non-empty new password
//  and a matching confirmation are required. The built-in default password
//  `universe42` always unlocks and resets a custom password.
//

import Cocoa
import SwiftUI

enum ScreenLockPasswordEditorMode {
    /// No custom password yet; the editor is shown as part of the lock action.
    case firstUse
    /// Settings › Screen Lock › Set Password…, with no custom password yet.
    case settingsSet
    /// Settings › Screen Lock › Change Password…, with a custom password set.
    case settingsChange

    var title: String {
        switch self {
        case .firstUse, .settingsSet:
            return "Set Screen Lock Password"
        case .settingsChange:
            return "Change Screen Lock Password"
        }
    }

    var primaryButton: String {
        switch self {
        case .firstUse:
            return "Set Password & Lock"
        case .settingsSet:
            return "Set Password"
        case .settingsChange:
            return "Save New Password"
        }
    }

    var allowsUseDefault: Bool {
        switch self {
        case .firstUse, .settingsChange:
            return true
        case .settingsSet:
            return false
        }
    }

    var useDefaultTitle: String {
        switch self {
        case .firstUse:
            return "Use Default & Lock"
        case .settingsChange:
            return "Use Default"
        case .settingsSet:
            return "Use Default"
        }
    }

    var needsCurrentPassword: Bool {
        self == .settingsChange
    }
}

enum ScreenLockPasswordEditorResult {
    case saved
    case useDefault
    case cancelled
}

/// Owns the password editor window. `ScreenLockController` keeps one alive while
/// it is open and drops it from the completion callback.
final class ScreenLockPasswordEditorController: NSObject, NSWindowDelegate {
    private let mode: ScreenLockPasswordEditorMode
    private let onFinished: (ScreenLockPasswordEditorResult) -> Void
    private var window: NSWindow?
    private var didFinish = false

    init(
        mode: ScreenLockPasswordEditorMode,
        onFinished: @escaping (ScreenLockPasswordEditorResult) -> Void
    ) {
        self.mode = mode
        self.onFinished = onFinished
        super.init()
    }

    func present() {
        if window == nil {
            window = makeWindow()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let window = self.window else { return }
            Self.activateApp()
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let view = ScreenLockPasswordEditorView(
            mode: mode,
            onSave: { [weak self] current, newPassword, confirmation in
                self?.save(
                    currentPassword: current,
                    newPassword: newPassword,
                    confirmation: confirmation) ?? "The editor is no longer available."
            },
            onUseDefault: { [weak self] in self?.useDefault() },
            onCancel: { [weak self] in self?.finish(.cancelled) }
        )
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = mode.title
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self
        window.contentView = hosting
        window.setContentSize(hosting.fittingSize)
        return window
    }

    private func save(
        currentPassword: String,
        newPassword: String,
        confirmation: String
    ) -> String? {
        guard !newPassword.isEmpty else {
            return "Enter a new password."
        }
        guard newPassword == confirmation else {
            return "The new passwords do not match."
        }
        if mode.needsCurrentPassword {
            let currentIsValid =
                ScreenLockPassword.verifyCustomPassword(currentPassword)
                || ScreenLockPassword.isDefaultPassword(currentPassword)
            guard currentIsValid else {
                return "Current password is incorrect."
            }
        }

        ScreenLockPassword.setCustomPassword(newPassword)
        AppConfig.screenLockFirstUsePasswordSetupCompleted = true
        finish(.saved)
        return nil
    }

    private func useDefault() {
        ScreenLockPassword.clearCustomPassword()
        AppConfig.screenLockFirstUsePasswordSetupCompleted = true
        finish(.useDefault)
    }

    private func finish(_ result: ScreenLockPasswordEditorResult) {
        guard !didFinish else { return }
        didFinish = true
        window?.orderOut(nil)
        window?.close()
        window = nil
        // Let the window and its SecureField finish closing before a first-use
        // caller installs the input tap and shows the lock cover.
        let completion = onFinished
        DispatchQueue.main.async {
            completion(result)
        }
    }

    func windowWillClose(_ notification: Notification) {
        finish(.cancelled)
    }

    private static func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct ScreenLockPasswordEditorView: View {
    let mode: ScreenLockPasswordEditorMode
    let onSave: (String, String, String) -> String?
    let onUseDefault: () -> Void
    let onCancel: () -> Void

    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmation = ""
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case current
        case new
        case confirm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode.title)
                .font(.system(size: 15, weight: .semibold))
            Text(description)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if mode.needsCurrentPassword {
                labeledField(
                    "Current password", text: $currentPassword, field: .current)
            }
            labeledField("New password", text: $newPassword, field: .new)
            labeledField("Confirm new password", text: $confirmation, field: .confirm)

            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.red.opacity(0.9))
            }

            Text(
                "No length or character rules. The default password universe42 always "
                    + "unlocks and resets a custom password."
            )
            .font(.system(size: 9))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if mode.allowsUseDefault {
                    Button(mode.useDefaultTitle, action: useDefault)
                        .controlSize(.small)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(mode.primaryButton, action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440, alignment: .leading)
        .onAppear {
            focusedField = mode.needsCurrentPassword ? .current : .new
        }
        .onChange(of: currentPassword) { _ in
            errorMessage = nil
        }
        .onChange(of: newPassword) { _ in
            errorMessage = nil
        }
        .onChange(of: confirmation) { _ in
            errorMessage = nil
        }
    }

    private var description: String {
        switch mode {
        case .firstUse:
            return """
                The screen lock always asks for a password. Set a custom one now, \
                or continue with the default password and lock immediately.
                """
        case .settingsSet:
            return """
                The screen lock currently uses the default password. Set a custom \
                password to use instead; locking always asks for it.
                """
        case .settingsChange:
            return """
                Choose a new screen-lock password. The current password may be your \
                custom password or the default universe42.
                """
        }
    }

    private func labeledField(
        _ label: String,
        text: Binding<String>,
        field: Field
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            SecureField(label, text: text)
                .textFieldStyle(.roundedBorder)
                .focused($focusedField, equals: field)
                .onSubmit(save)
        }
    }

    private func save() {
        if let error = onSave(currentPassword, newPassword, confirmation) {
            errorMessage = error
        }
    }

    private func useDefault() {
        onUseDefault()
    }
}
