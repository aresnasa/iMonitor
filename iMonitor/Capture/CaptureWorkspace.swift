//
//  CaptureWorkspace.swift
//  iMonitor
//
//  One overlay for the whole screenshot flow. The display is frozen once; the
//  same overlay selects the area and carries the complete markup toolbar in
//  place (shapes, arrows, freehand, text, pixelate/blur/solid redaction, OCR,
//  undo/copy and confirm), so a screenshot never switches to a separate editor
//  scene.
//

import AppKit
import SwiftUI

final class CaptureSession: ObservableObject {
    /// Full-display redaction layers, generated on demand when a redaction
    /// tool is chosen; the preview and the flattened export share them.
    @Published var pixelatedFull: CGImage?
    @Published var blurredFull: CGImage?
    @Published var ocrText = ""
    @Published var showOCR = false
    @Published var isOCRRunning = false
    @Published var showCopied = false

    let fullImage: CGImage
    let screen: NSScreen
    /// Edit before saving: show the markup and OCR actions in the toolbar.
    let quickActions: Bool
    let selection: CaptureSelectionModel
    let markup = CaptureMarkupModel()

    init(
        fullImage: CGImage, screen: NSScreen, quickActions: Bool,
        selection: CaptureSelectionModel
    ) {
        self.fullImage = fullImage
        self.screen = screen
        self.quickActions = quickActions
        self.selection = selection
    }
}

struct CaptureWorkspaceView: View {
    @ObservedObject var session: CaptureSession
    let onOCR: () -> Void
    let onCopy: () -> Void
    let onConfirmSelection: () -> Void
    let onCancel: () -> Void
    let onRedactionLayersNeeded: () -> Void

    var body: some View {
        CaptureSelectionView(
            image: session.fullImage,
            model: session.selection,
            markup: session.markup,
            redactionPixelated: session.pixelatedFull,
            redactionBlurred: session.blurredFull,
            showsQuickActions: session.quickActions,
            isOCRRunning: session.isOCRRunning,
            isCopied: session.showCopied,
            onOCR: onOCR,
            onCopy: onCopy,
            onConfirm: onConfirmSelection,
            onCancel: onCancel,
            onRedactionLayersNeeded: onRedactionLayersNeeded
        )
        .sheet(isPresented: $session.showOCR) {
            OCRResultView(text: session.ocrText) {
                session.showOCR = false
            }
        }
    }
}
