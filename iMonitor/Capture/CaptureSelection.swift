//
//  CaptureSelection.swift
//  iMonitor
//
//  Area selection before a screenshot. The frozen display is shown full-screen
//  dimmed outside the selection. The anchor is the pointer position at the
//  moment the overlay appears; moving the pointer updates the highlighted
//  rectangle, and a click confirms it. The controller feeds mouse positions
//  into the model via a local event monitor.
//

import AppKit
import SwiftUI

final class CaptureSelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let contentView {
            contentView.addCursorRect(contentView.bounds, cursor: .crosshair)
        }
    }
}

/// Anchor and current corner, in the overlay's top-left view coordinates.
final class CaptureSelectionModel: ObservableObject {
    @Published var start: CGPoint
    @Published var current: CGPoint

    init(initial: CGPoint) {
        start = initial
        current = initial
    }
}

struct CaptureSelectionView: View {
    let image: CGImage
    @ObservedObject var model: CaptureSelectionModel
    let onCancel: () -> Void

    private var nsImage: NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let selection = selectionRect(in: size)

            ZStack {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .clipped()

                // Dim everything except the selection hole. Even-odd fill
                // leaves the selected rectangle fully transparent.
                dimPath(in: size, hole: selection)
                    .fill(Color.black.opacity(0.52), style: FillStyle(eoFill: true))

                if let selection {
                    selectionBorder(selection)
                    sizeLabel(selection, in: size)
                }

                anchorMarker

                hint
            }
            .contentShape(Rectangle())
        }
        .ignoresSafeArea()
        .onExitCommand(perform: onCancel)
        .background(
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
        )
    }

    private var anchorMarker: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 7, height: 7)
            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
            .position(model.start)
            .allowsHitTesting(false)
    }

    private var hint: some View {
        VStack {
            Text("Move to size · Click to capture · Esc to cancel")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.65)))
                .padding(.top, 24)
            Spacer()
        }
    }

    private func dimPath(in size: CGSize, hole: CGRect?) -> Path {
        var path = Path()
        path.addRect(CGRect(origin: .zero, size: size))
        if let hole, hole.width > 0, hole.height > 0 {
            path.addRect(hole)
        }
        return path
    }

    private func selectionBorder(_ rect: CGRect) -> some View {
        ZStack {
            Rectangle()
                .path(in: rect)
                .stroke(Color.accentColor, lineWidth: 2)
            Rectangle()
                .path(in: rect.insetBy(dx: -1, dy: -1))
                .stroke(Color.white.opacity(0.85), lineWidth: 1)
        }
    }

    private func sizeLabel(_ rect: CGRect, in size: CGSize) -> some View {
        Text("\(Int(rect.width)) × \(Int(rect.height))")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.black.opacity(0.7)))
            .position(
                x: min(max(rect.midX, 50), size.width - 50),
                y: rect.minY > 32 ? rect.minY - 18 : rect.maxY + 18)
    }

    private func selectionRect(in size: CGSize) -> CGRect? {
        let rect = CaptureSelectionGeometry.normalizedRect(
            model.start, model.current, in: size)
        guard rect.width > 0 || rect.height > 0 else { return nil }
        return rect
    }
}

enum CaptureSelectionGeometry {
    /// Clamps both corners to the overlay and returns a positive-size rect.
    static func normalizedRect(_ a: CGPoint, _ b: CGPoint, in size: CGSize) -> CGRect {
        let x = max(0, min(a.x, b.x))
        let y = max(0, min(a.y, b.y))
        let maxX = min(size.width, max(a.x, b.x))
        let maxY = min(size.height, max(a.y, b.y))
        return CGRect(
            x: x, y: y,
            width: max(0, maxX - x), height: max(0, maxY - y))
    }
}
