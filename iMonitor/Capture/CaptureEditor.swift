//
//  CaptureEditor.swift
//  iMonitor
//
//  Full-screen markup editor shown after a still capture. The image stays in
//  image-pixel coordinates; the view scales it to fit and maps gestures back.
//  Save flattens the annotations at the capture's full resolution.
//

import AppKit
import SwiftUI

final class CaptureEditorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct CaptureEditorView: View {
    let image: CGImage
    let pixelatedImage: CGImage?
    let blurredImage: CGImage?
    let onSave: (CGImage) -> Void
    let onCopy: (CGImage) -> Void
    let onCancel: () -> Void

    @State private var annotations: [CaptureAnnotation] = []
    @State private var draft: CaptureAnnotation?
    @State private var tool: CaptureTool = .rectangle
    @State private var color: NSColor = .systemRed
    @State private var ocrText = ""
    @State private var showOCR = false
    @State private var isOCRRunning = false
    @State private var copied = false
    @State private var frameEnabled = false
    @State private var textPromptPoint: CGPoint?
    @State private var textDraft = ""
    @FocusState private var textFieldFocused: Bool

    private let colorOptions: [(color: NSColor, name: String)] = [
        (.systemRed, "Red"),
        (.systemOrange, "Orange"),
        (.systemYellow, "Yellow"),
        (.systemGreen, "Green"),
        (.systemBlue, "Blue"),
        (.white, "White"),
        (.black, "Black"),
    ]

    private var nsImage: NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private var pixelatedNSImage: NSImage? {
        pixelatedImage.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
    }

    private var blurredNSImage: NSImage? {
        blurredImage.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
    }

    /// Annotation widths are in image pixels; on a Retina capture this keeps
    /// the visible stroke roughly constant after the editor scales it down.
    private var lineWidth: CGFloat { max(4, CGFloat(image.width) / 500) }

    private var fontSize: CGFloat { max(20, CGFloat(image.height) / 45) }

    /// Colored border width in image pixels; scales with the capture.
    private var frameWidth: CGFloat { max(6, CGFloat(image.width) / 300) }

    var body: some View {
        GeometryReader { geometry in
            let toolbarReserve: CGFloat = 110
            let maxWidth = max(1, geometry.size.width - 64)
            let maxHeight = max(1, geometry.size.height - toolbarReserve)
            let scale = min(
                maxWidth / CGFloat(image.width), maxHeight / CGFloat(image.height))
            let displaySize = CGSize(
                width: CGFloat(image.width) * scale,
                height: CGFloat(image.height) * scale)

            ZStack {
                Color(nsColor: .windowBackgroundColor).opacity(0.97).ignoresSafeArea()

                VStack(spacing: 12) {
                    Spacer(minLength: 16)
                    imageEditor(displaySize: displaySize, scale: scale)
                    Spacer(minLength: 8)
                    if textPromptPoint != nil {
                        textEntryBar
                    }
                    toolbar
                        .padding(.bottom, 18)
                }
            }
        }
        .sheet(isPresented: $showOCR) {
            OCRResultView(text: ocrText) {
                showOCR = false
            }
        }
        .overlay(alignment: .top) {
            if copied {
                Text("Copied")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .padding(.top, 18)
            }
        }
        .onExitCommand {
            if textPromptPoint != nil {
                cancelText()
            } else {
                onCancel()
            }
        }
    }

    // MARK: - Image and annotations

    private func imageEditor(displaySize: CGSize, scale: CGFloat) -> some View {
        ZStack {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: displaySize.width, height: displaySize.height)

            Canvas { context, size in
                for annotation in annotations {
                    draw(annotation, in: &context, size: size, scale: scale)
                }
                if let draft {
                    draw(draft, in: &context, size: size, scale: scale)
                }
                if frameEnabled {
                    let width = frameWidth * scale
                    let inset = width / 2
                    let rect = CGRect(origin: .zero, size: size)
                        .insetBy(dx: inset, dy: inset)
                    context.stroke(
                        Path(rect), with: .color(Color(nsColor: color)), lineWidth: width)
                }
            }
            .frame(width: displaySize.width, height: displaySize.height)
            .contentShape(Rectangle())
            .gesture(drawingGesture(scale: scale))
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
    }

    private func drawingGesture(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard textPromptPoint == nil else { return }
                let start = imagePoint(value.startLocation, scale: scale)
                let current = imagePoint(value.location, scale: scale)

                if draft == nil {
                    var annotation = CaptureAnnotation(
                        kind: tool.kind,
                        start: start,
                        end: current,
                        color: color,
                        lineWidth: lineWidth,
                        fontSize: fontSize)
                    if tool == .pen {
                        annotation.points = [start]
                    }
                    draft = annotation
                }

                guard var updated = draft else { return }
                updated.end = current
                if tool == .pen {
                    if let last = updated.points.last {
                        let dx = current.x - last.x
                        let dy = current.y - last.y
                        if dx * dx + dy * dy >= 1 {
                            updated.points.append(current)
                        }
                    } else {
                        updated.points = [start, current]
                    }
                }
                draft = updated
            }
            .onEnded { value in
                guard let annotation = draft else { return }
                draft = nil
                let end = imagePoint(value.location, scale: scale)
                if tool == .text {
                    textPromptPoint = annotation.start
                    textDraft = ""
                    return
                }
                var finished = annotation
                finished.end = end
                if tool == .pen {
                    guard finished.points.count > 1 else { return }
                } else if abs(finished.end.x - finished.start.x) < 3
                    && abs(finished.end.y - finished.start.y) < 3
                {
                    return
                }
                annotations.append(finished)
            }
    }

    private func draw(
        _ annotation: CaptureAnnotation, in context: inout GraphicsContext,
        size: CGSize, scale: CGFloat
    ) {
        let color = Color(nsColor: annotation.color)
        let width = annotation.lineWidth * scale

        switch annotation.kind {
        case .rectangle, .ellipse:
            let rect = scaledRect(annotation, scale: scale)
            let path = annotation.kind == .ellipse ? Path(ellipseIn: rect) : Path(rect)
            context.stroke(path, with: .color(color), lineWidth: width)

        case .line, .arrow:
            var path = Path()
            path.move(to: scaled(annotation.start, scale: scale))
            path.addLine(to: scaled(annotation.end, scale: scale))
            context.stroke(
                path, with: .color(color),
                style: StrokeStyle(lineWidth: width, lineCap: .round))
            if annotation.kind == .arrow {
                drawArrowHead(
                    annotation, in: &context, scale: scale, color: color, width: width)
            }

        case .pen:
            guard annotation.points.count > 1 else { return }
            var path = Path()
            path.move(to: scaled(annotation.points[0], scale: scale))
            for point in annotation.points.dropFirst() {
                path.addLine(to: scaled(point, scale: scale))
            }
            context.stroke(
                path, with: .color(color),
                style: StrokeStyle(
                    lineWidth: width, lineCap: .round, lineJoin: .round))

        case .text:
            let text = Text(annotation.text)
                .font(.system(size: annotation.fontSize * scale, weight: .semibold))
                .foregroundColor(color)
            context.draw(
                text, at: scaled(annotation.start, scale: scale), anchor: .topLeading)

        case .pixelate, .blur:
            let source = annotation.kind == .pixelate ? pixelatedNSImage : blurredNSImage
            guard let source else { return }
            var clipped = context
            clipped.clip(to: Path(scaledRect(annotation, scale: scale)))
            clipped.draw(
                Image(nsImage: source),
                in: CGRect(origin: .zero, size: size))

        case .solid:
            let rect = scaledRect(annotation, scale: scale)
            context.fill(Path(rect), with: .color(.black))
        }
    }

    private func drawArrowHead(
        _ annotation: CaptureAnnotation, in context: inout GraphicsContext,
        scale: CGFloat, color: Color, width: CGFloat
    ) {
        let angle = atan2(
            annotation.end.y - annotation.start.y,
            annotation.end.x - annotation.start.x)
        let length = max(12, annotation.lineWidth * 4)
        let left = CGPoint(
            x: annotation.end.x - length * cos(angle - .pi / 7),
            y: annotation.end.y - length * sin(angle - .pi / 7))
        let right = CGPoint(
            x: annotation.end.x - length * cos(angle + .pi / 7),
            y: annotation.end.y - length * sin(angle + .pi / 7))

        var path = Path()
        path.move(to: scaled(left, scale: scale))
        path.addLine(to: scaled(annotation.end, scale: scale))
        path.addLine(to: scaled(right, scale: scale))
        context.stroke(
            path, with: .color(color),
            style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    private func scaled(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: point.x * scale, y: point.y * scale)
    }

    private func scaledRect(_ annotation: CaptureAnnotation, scale: CGFloat) -> CGRect {
        CGRect(
            x: min(annotation.start.x, annotation.end.x) * scale,
            y: min(annotation.start.y, annotation.end.y) * scale,
            width: abs(annotation.end.x - annotation.start.x) * scale,
            height: abs(annotation.end.y - annotation.start.y) * scale)
    }

    private func imagePoint(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        let x = min(max(0, point.x / scale), CGFloat(image.width))
        let y = min(max(0, point.y / scale), CGFloat(image.height))
        return CGPoint(x: x, y: y)
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 4) {
            ForEach(CaptureTool.allCases) { item in
                toolButton(item)
            }

            Divider().frame(height: 20)

            colorMenu

            Divider().frame(height: 20)

            Button {
                frameEnabled.toggle()
            } label: {
                Image(systemName: "square.dashed")
                    .font(.system(size: 15))
                    .frame(width: 28, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(
                                frameEnabled
                                    ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .foregroundColor(frameEnabled ? .accentColor : .primary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Colored frame around the image (uses the annotation color)")

            Divider().frame(height: 20)

            if isOCRRunning {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28, height: 26)
            } else {
                actionButton("text.viewfinder", help: "Recognize text (OCR)", action: runOCR)
            }

            Divider().frame(height: 20)

            actionButton("arrow.uturn.backward", help: "Undo (⌘Z)", action: undo)
                .disabled(annotations.isEmpty)
            actionButton("doc.on.doc", help: "Copy image (⌘C)", action: copy)
                .keyboardShortcut("c", modifiers: .command)
            actionButton("arrow.down.to.line", help: "Save PNG (⌘S)", action: save)
                .keyboardShortcut("s", modifiers: .command)

            Divider().frame(height: 20)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.red)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")

            Button(action: save) {
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.green)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Save and close")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
    }

    private func toolButton(_ item: CaptureTool) -> some View {
        let selected = tool == item
        return Button {
            tool = item
        } label: {
            Image(systemName: item.symbolName)
                .font(.system(size: 15))
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .foregroundColor(selected ? .accentColor : .primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.help)
    }

    private func actionButton(
        _ systemName: String, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var colorMenu: some View {
        Menu {
            ForEach(Array(colorOptions.enumerated()), id: \.offset) { _, option in
                Button(option.name) { color = option.color }
            }
        } label: {
            Circle()
                .fill(Color(nsColor: color))
                .frame(width: 18, height: 18)
                .overlay(Circle().stroke(Color.primary.opacity(0.3), lineWidth: 1))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Annotation color")
    }

    private var textEntryBar: some View {
        HStack(spacing: 8) {
            TextField("Text", text: $textDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .focused($textFieldFocused)
                .onSubmit(commitText)
                .onAppear {
                    DispatchQueue.main.async { textFieldFocused = true }
                }
            Button("Add", action: commitText)
            Button("Cancel", action: cancelText)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func commitText() {
        guard let point = textPromptPoint else { return }
        let text = textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        textPromptPoint = nil
        textDraft = ""
        guard !text.isEmpty else { return }
        annotations.append(
            CaptureAnnotation(
                kind: .text,
                start: point,
                end: point,
                text: text,
                color: color,
                lineWidth: lineWidth,
                fontSize: fontSize))
    }

    private func cancelText() {
        textPromptPoint = nil
        textDraft = ""
    }

    private func undo() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
    }

    private func flattenedImage() -> CGImage? {
        CaptureAnnotationRenderer.flatten(
            image: image, pixelated: pixelatedImage, blurred: blurredImage,
            frame: frameEnabled ? (color: color, width: frameWidth) : nil,
            annotations: annotations)
    }

    private func save() {
        guard let flattened = flattenedImage() else {
            NSSound.beep()
            return
        }
        onSave(flattened)
    }

    private func copy() {
        guard let flattened = flattenedImage() else {
            NSSound.beep()
            return
        }
        onCopy(flattened)
        withAnimation { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copied = false
        }
    }

    private func runOCR() {
        guard !isOCRRunning else { return }
        isOCRRunning = true
        ScreenshotOCR.recognizeText(in: image) { text in
            isOCRRunning = false
            ocrText = text ?? "No text was recognized."
            showOCR = true
        }
    }
}

struct OCRResultView: View {
    let text: String
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recognized Text")
                .font(.system(size: 13, weight: .semibold))

            ScrollView {
                Text(text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .textBackgroundColor))
            )

            HStack {
                Button("Copy Text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 380)
    }
}
