//
//  RecordingIndicator.swift
//  iMonitor
//
//  The recording HUD: a red frame around the display being recorded plus a
//  small floating control with the elapsed time and a Stop button. Both windows
//  are excluded from screen capture in two ways - sharingType = .none and the
//  GIF frames are captured *below* the frame window - so the red border never
//  ends up in the saved GIF. The frame is click-through; only the control takes
//  input, and it is a nonactivating panel so stopping does not pull focus away
//  from the app being recorded.
//

import AppKit
import SwiftUI

final class RecordingIndicatorController {
    /// Called once when the user presses Stop (or the panel's stop control).
    var onStop: (() -> Void)?

    private var borderWindow: NSWindow?
    private var controlPanel: NSPanel?
    private var didStop = false

    /// Window number of the red frame, used to capture the display below it.
    var frameWindowID: CGWindowID {
        CGWindowID(borderWindow?.windowNumber ?? 0)
    }

    /// `region` is in the selector overlay's top-left points, relative to the
    /// screen. nil (or a full-screen rect) draws the frame around the whole
    /// display; a smaller rect outlines just the recorded area.
    func show(on screen: NSScreen, region: CGRect?, startedAt: Date, label: String) {
        hide()
        didStop = false

        let borderFrame: CGRect
        if let region, region.width >= 4, region.height >= 4 {
            borderFrame = CGRect(
                x: screen.frame.minX + region.minX,
                y: screen.frame.minY + screen.frame.height - region.maxY,
                width: region.width,
                height: region.height)
        } else {
            borderFrame = screen.frame
        }

        let border = NSWindow(
            contentRect: borderFrame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false)
        border.level = .screenSaver
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.ignoresMouseEvents = true
        border.sharingType = .none
        border.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
        ]
        border.isReleasedWhenClosed = false
        border.contentView = NSHostingView(rootView: RecordingBorderView())
        border.setFrame(borderFrame, display: true)
        border.orderFrontRegardless()

        let size = NSSize(width: 232, height: 44)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.level = NSWindow.Level(
            rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.sharingType = .none
        panel.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
        ]
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(
            rootView: RecordingControlView(
                startedAt: startedAt, formatLabel: label
            ) { [weak self] in
                self?.requestStop()
            })
        let visible = screen.visibleFrame
        let panelWidth = size.width
        let panelHeight = size.height
        let x: CGFloat
        let y: CGFloat
        if let region, region.width >= 4, region.height >= 4 {
            let frame = borderFrame
            x = min(
                max(visible.minX + 12, frame.midX - panelWidth / 2),
                visible.maxX - panelWidth - 12)
            if frame.minY - panelHeight - 12 >= visible.minY + 12 {
                y = frame.minY - panelHeight - 12
            } else if frame.maxY + 12 + panelHeight <= visible.maxY - 12 {
                y = frame.maxY + 12
            } else {
                y = min(
                    max(visible.minY + 12, frame.maxY - panelHeight - 12),
                    visible.maxY - panelHeight - 12)
            }
        } else {
            x = visible.midX - panelWidth / 2
            y = visible.maxY - panelHeight - 12
        }
        panel.setFrame(
            NSRect(x: x, y: y, width: panelWidth, height: panelHeight),
            display: true)
        panel.orderFrontRegardless()

        borderWindow = border
        controlPanel = panel
    }

    func hide() {
        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil
        controlPanel?.orderOut(nil)
        controlPanel?.close()
        controlPanel = nil
    }

    private func requestStop() {
        guard !didStop else { return }
        didStop = true
        onStop?()
    }
}

private struct RecordingBorderView: View {
    var body: some View {
        Rectangle()
            .strokeBorder(Color.red.opacity(0.9), lineWidth: 6)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

private struct RecordingControlView: View {
    let startedAt: Date
    let formatLabel: String
    let onStop: () -> Void

    @State private var now = Date()
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
            Text("Recording \(formatLabel)")
                .font(.system(size: 11, weight: .semibold))
            Text(elapsed)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
            Spacer(minLength: 6)
            Button("Stop", action: onStop)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(width: 232, height: 44)
        .background(Capsule().fill(.ultraThinMaterial))
        .overlay(
            Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .onReceive(tick) { now = $0 }
    }

    private var elapsed: String {
        let seconds = max(0, Int(now.timeIntervalSince(startedAt)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
