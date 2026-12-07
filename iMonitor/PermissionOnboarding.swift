//
//  PermissionOnboarding.swift
//  iMonitor
//
//  First-install permission walkthrough. iMonitor needs two macOS grants:
//  Accessibility (read and move other apps' menu-bar items) and Screen
//  Recording (capture the display for screenshots and GIFs). A denied app only
//  ever gets silence back from both APIs, so instead of letting the features
//  look broken, this window walks through both permissions with a sidebar,
//  triggers each system prompt, watches the TCC state, and moves to the next
//  step the moment a grant lands - no relaunch needed for Accessibility.
//

import Cocoa
import Combine
import SwiftUI

enum PermissionKind: String, CaseIterable, Identifiable {
    case accessibility
    case screenRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        }
    }

    var symbolName: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "camera.viewfinder"
        }
    }

    var summary: String {
        switch self {
        case .accessibility:
            return "Hides the menu-bar icons you choose and keeps the icons behind "
                + "the camera notch in reach."
        case .screenRecording:
            return "Lets iMonitor read the display for screenshots, GIF recordings "
                + "and SVG exports."
        }
    }

    var steps: [String] {
        switch self {
        case .accessibility:
            return [
                "Click \u{201C}Open System Settings\u{201D} below - iMonitor is already in the list.",
                "Turn on the switch next to iMonitor (unlock with Touch ID or your "
                    + "password if asked).",
                "Come back to this window - setup continues automatically.",
            ]
        case .screenRecording:
            return [
                "Click \u{201C}Open System Settings\u{201D} below - iMonitor is listed "
                    + "under Screen Recording.",
                "Turn on the switch next to iMonitor (unlock with Touch ID or your "
                    + "password if asked).",
                "Come back to this window - iMonitor picks the grant up automatically.",
            ]
        }
    }

    var grantedNote: String {
        switch self {
        case .accessibility:
            return "Hiding, the notch list and icon rearranging now work; no restart "
                + "needed. The permission can be reviewed any time in System Settings."
        case .screenRecording:
            return "Screenshots and recordings can read the display now. If macOS "
                + "still rejects a capture, relaunch iMonitor once from the button below."
        }
    }

    func openSystemSettings() {
        switch self {
        case .accessibility: AccessibilityPermission.openSystemSettings()
        case .screenRecording: ScreenCapturePermission.openSystemSettings()
        }
    }

    func request() {
        switch self {
        case .accessibility: AccessibilityPermission.request()
        case .screenRecording: ScreenCapturePermission.request()
        }
    }
}

/// Owns the walkthrough window. `AppDelegate` keeps one alive while the window
/// is open and drops it on `onFinished`.
final class PermissionOnboardingController: NSObject, NSWindowDelegate {

    /// The Accessibility grant was detected while the window was still up. The
    /// menu-bar features can start now.
    var onGranted: (() -> Void)?
    /// The user is done - granted, postponed, or window closed. The window is
    /// already gone when this runs.
    var onFinished: (() -> Void)?

    private var window: NSWindow?
    private var didFinish = false

    func present() {
        if window == nil {
            window = makeWindow()
        }
        // Deferred one tick: on a first launch this runs from
        // applicationDidFinishLaunching, and both the activation request and
        // ordering the window front are reliably honored only once the launch
        // has settled.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let window = self.window else { return }
            Self.activateApp()
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let view = PermissionOnboardingView(
            onGranted: { [weak self] in self?.grantDetected() },
            onFinish: { [weak self] in self?.finish() }
        )
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "iMonitor Setup"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = hosting
        window.setContentSize(hosting.fittingSize)
        return window
    }

    /// The grant usually lands while System Settings is frontmost; bring the
    /// walkthrough back so setup visibly completes instead of first looking
    /// like a no-op.
    private func grantDetected() {
        AccessibilityPermission.rememberGrantIfTrusted()
        Self.activateApp()
        window?.makeKeyAndOrderFront(nil)
        onGranted?()
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        AppConfig.permissionOnboardingCompleted = true
        window?.orderOut(nil)
        window = nil
        onFinished?()
    }

    private static func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        finish()
    }
}

/// The walkthrough: a sidebar with one row per permission and a detail pane
/// that explains, deep-links and auto-detects the grant. Both TCC states are
/// polled, so the window advances the moment the switches flip in System
/// Settings.
struct PermissionOnboardingView: View {

    let onGranted: () -> Void
    let onFinish: () -> Void

    @State private var step: PermissionKind = .accessibility
    @State private var accessibilityGranted = AccessibilityPermission.isGranted
    @State private var screenRecordingGranted = ScreenCapturePermission.isGranted
    @State private var requested: Set<PermissionKind> = []
    @State private var advanceWorkItem: DispatchWorkItem?

    /// Three quarters of a second is fast enough to feel automatic and cheap
    /// enough to run for the lifetime of the window (both checks read TCC).
    private let poll = Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()

    private var allGranted: Bool {
        accessibilityGranted && screenRecordingGranted
    }

    private var currentGranted: Bool {
        granted(step)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .frame(width: 680, height: 460)
        .onAppear {
            requestIfNeeded(step)
            restoreStep()
        }
        .onReceive(poll) { _ in refresh() }
        .onReceive(
            NotificationCenter.default.publisher(
                for: AccessibilityPermission.mayHaveChangedNotification)
        ) { _ in refresh() }
        .onReceive(
            NotificationCenter.default.publisher(
                for: ScreenCapturePermission.mayHaveChangedNotification)
        ) { _ in refresh() }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SETUP")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.secondary)
                .tracking(0.6)
                .padding(.horizontal, 8)
                .padding(.top, 4)

            ForEach(PermissionKind.allCases) { kind in
                sidebarRow(kind)
            }

            Spacer(minLength: 8)

            Text("Both permissions live in System Settings \u{203A} Privacy & Security.")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
        }
        .padding(10)
        .frame(width: 196)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.04))
    }

    private func sidebarRow(_ kind: PermissionKind) -> some View {
        let selected = step == kind
        let isGranted = granted(kind)
        return Button {
            step = kind
            requestIfNeeded(kind)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: kind.symbolName)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(kind.title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                Spacer(minLength: 4)
                Image(
                    systemName: isGranted
                        ? "checkmark.circle.fill" : "circle"
                )
                .font(.system(size: 11))
                .foregroundColor(isGranted ? .green : .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            if allGranted {
                summary
            } else {
                detailHeader
                statusRow
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        if currentGranted {
                            grantedNote
                        } else {
                            steps
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var detailHeader: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: currentGranted ? "checkmark.shield.fill" : step.symbolName)
                .font(.system(size: 26))
                .foregroundStyle(currentGranted ? Color.green : Color.accentColor)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(currentGranted ? "\(step.title) is ready" : "Allow \(step.title)")
                    .font(.system(size: 15, weight: .semibold))
                Text(step.summary)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            Image(
                systemName: currentGranted
                    ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .foregroundStyle(currentGranted ? Color.green : Color.orange)
            Text(step.title)
                .font(.system(size: 12, weight: .medium))
            Spacer()
            Text(currentGranted ? "Granted" : "Not granted")
                .font(.system(size: 11))
                .foregroundColor(currentGranted ? .green : .orange)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.2), lineWidth: 1)
        )
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(step.steps.enumerated()), id: \.offset) { index, text in
                stepRow(index + 1, text)
            }
        }
        .padding(.leading, 2)
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number).")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 14, alignment: .trailing)
            Text(text)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var grantedNote: some View {
        Text(step.grantedNote)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.green)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text("You're all set")
                        .font(.system(size: 15, weight: .semibold))
                    Text(
                        "Accessibility and Screen Recording are granted. Menu-bar "
                            + "features, screenshots and recordings are ready to use."
                    )
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(PermissionKind.allCases) { kind in
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(kind.title)
                            .font(.system(size: 11))
                        Spacer()
                        Text("Granted")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.08)))

            Text(
                "You can review both switches any time in System Settings \u{203A} "
                    + "Privacy & Security. If a screenshot is still rejected, relaunch "
                    + "iMonitor once."
            )
            .font(.system(size: 10))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if allGranted {
                Button("Done") { onFinish() }
                    .keyboardShortcut(.defaultAction)
                Button("Relaunch iMonitor") { AppDelegate.shared.relaunch() }
                    .help("Quit and reopen iMonitor so a fresh Screen Recording grant applies.")
                Spacer()
            } else {
                Button("Open System Settings") { step.openSystemSettings() }
                    .keyboardShortcut(.defaultAction)
                Button("Check Again") { refresh() }
                Spacer()
                Button("Not Now") { onFinish() }
                    .help(
                        "The related features stay off until both permissions are "
                            + "granted. Setup can be resumed from the gear menu."
                    )
            }
        }
    }

    // MARK: - Permission state

    private func granted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility: return accessibilityGranted
        case .screenRecording: return screenRecordingGranted
        }
    }

    private func requestIfNeeded(_ kind: PermissionKind) {
        guard !granted(kind), !requested.contains(kind) else { return }
        requested.insert(kind)
        // The system prompt also makes macOS list iMonitor in the pane, so the
        // user finds a switch instead of an empty list.
        kind.request()
    }

    /// Start on the first permission that still needs attention.
    private func restoreStep() {
        if !accessibilityGranted {
            step = .accessibility
        } else if !screenRecordingGranted {
            step = .screenRecording
        }
        requestIfNeeded(step)
    }

    private func refresh() {
        let ax = AccessibilityPermission.isGranted
        let sc = ScreenCapturePermission.isGranted
        let axChanged = ax != accessibilityGranted
        let scChanged = sc != screenRecordingGranted

        accessibilityGranted = ax
        screenRecordingGranted = sc

        if axChanged, ax {
            AccessibilityPermission.rememberGrantIfTrusted()
            onGranted()
        }

        guard axChanged || scChanged else { return }
        scheduleAdvance()
    }

    /// When a permission flips on, pause briefly so the green "Granted" state
    /// is visible, then jump to the other permission (or the summary) and
    /// trigger its prompt.
    private func scheduleAdvance() {
        advanceWorkItem?.cancel()
        let work = DispatchWorkItem {
            if !accessibilityGranted {
                step = .accessibility
            } else if !screenRecordingGranted {
                step = .screenRecording
            } else {
                return
            }
            requestIfNeeded(step)
        }
        advanceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }
}
