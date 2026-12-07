//
//  CaptureSelection.swift
//  iMonitor
//
//  Area selection before a screenshot: the frozen display is shown full-screen,
//  everything outside the drag rectangle is dimmed, and the selected area stays
//  at full brightness with a highlighted border. The capture controller crops
//  the frozen image to the rectangle and opens the editor (or saves directly).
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

struct CaptureSelectionView: View {
    let image: CGImage
    let onSelected: (CGRect) -> Void
    let onCancel: () -> Void

    @State private var start: CGPoint?
    @State private var current: CGPoint?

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

                hint
            }
            .contentShape(Rectangle())
            .gesture(selectionGesture(in: size))
        }
        .ignoresSafeArea()
        .onExitCommand(perform: onCancel)
        .background(
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
        )
    }

    private var hint: some View {
        VStack {
            Text("Drag to select · Esc to cancel")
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

    private func selectionGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if start == nil {
                    start = value.startLocation
                }
                current = value.location
            }
            .onEnded { value in
                let rect = normalizedRect(
                    start ?? value.startLocation, value.location, in: size)
                start = nil
                current = nil
                if rect.width >= 4, rect.height >= 4 {
                    onSelected(rect)
                } else {
                    onCancel()
                }
            }
    }

    private func selectionRect(in size: CGSize) -> CGRect? {
        guard let start, let current else { return nil }
        return normalizedRect(start, current, in: size)
    }

    private func normalizedRect(_ a: CGPoint, _ b: CGPoint, in size: CGSize) -> CGRect {
        let x = max(0, min(a.x, b.x))
        let y = max(0, min(a.y, b.y))
        let maxX = min(size.width, max(a.x, b.x))
        let maxY = min(size.height, max(a.y, b.y))
        return CGRect(
            x: x, y: y,
            width: max(0, maxX - x), height: max(0, maxY - y))
    }
}
