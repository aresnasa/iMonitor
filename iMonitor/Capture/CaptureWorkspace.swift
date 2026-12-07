//
//  CaptureWorkspace.swift
//  iMonitor
//
//  One overlay for the whole screenshot flow. The display is frozen once; the
//  same window shows the dimmed area selection, then switches in place to the
//  markup/OCR editor with the cropped image. No second window or second
//  capture pass.
//

import AppKit
import SwiftUI

final class CaptureSession: ObservableObject {
    enum Phase: Equatable {
        case selecting
        case editing
    }

    @Published var phase: Phase = .selecting
    @Published var croppedImage: CGImage?
    @Published var pixelatedImage: CGImage?
    @Published var blurredImage: CGImage?

    let fullImage: CGImage
    let screen: NSScreen
    let editAfter: Bool
    let selection: CaptureSelectionModel

    init(
        fullImage: CGImage, screen: NSScreen, editAfter: Bool,
        selection: CaptureSelectionModel
    ) {
        self.fullImage = fullImage
        self.screen = screen
        self.editAfter = editAfter
        self.selection = selection
    }
}

struct CaptureWorkspaceView: View {
    @ObservedObject var session: CaptureSession
    let onCancel: () -> Void
    let onSave: (CGImage) -> Void
    let onCopy: (CGImage) -> Void

    var body: some View {
        ZStack {
            if session.phase == .selecting {
                CaptureSelectionView(
                    image: session.fullImage,
                    model: session.selection,
                    onCancel: onCancel
                )
                .transition(.opacity)
            } else if let image = session.croppedImage {
                CaptureEditorView(
                    image: image,
                    pixelatedImage: session.pixelatedImage,
                    blurredImage: session.blurredImage,
                    onSave: onSave,
                    onCopy: onCopy,
                    onCancel: onCancel
                )
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: session.phase)
    }
}
