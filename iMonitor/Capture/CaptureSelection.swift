//
//  CaptureSelection.swift
//  iMonitor
//
//  Area selection and markup in one overlay, modelled on the system screenshot
//  UI: press at the top-left point (highlighted), drag to the opposite corner,
//  and everything outside the green selection is dimmed while the inside stays
//  bright. The selection toolbar then carries the whole markup toolset in
//  place — shapes, arrows, freehand, text, pixelate/blur/solid redaction, a
//  colour picker, OCR, undo/copy and confirm — so a screenshot never switches
//  to a second editor scene. The controller feeds mouse events in through a
//  local monitor.
//

import AppKit
import SwiftUI

final class CaptureSelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

enum SelectionHandle: CaseIterable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }
}

/// Markup state for the one overlay. Annotations use full-display pixel
/// coordinates (top-left origin), so they stay glued to the frozen screen
/// while the selection rectangle moves over it.
final class CaptureMarkupModel: ObservableObject {
    /// nil selects the move tool: drags inside the selection move it.
    @Published var tool: CaptureTool?
    @Published var color: NSColor = .systemRed
    @Published var annotations: [CaptureAnnotation] = []
    @Published var draft: CaptureAnnotation?
    /// Text insertion point in full-display pixels; non-nil while typing.
    @Published var textPromptPoint: CGPoint?
    @Published var textDraft = ""

    var isTextEntryActive: Bool { textPromptPoint != nil }

    func clearAnnotations() {
        annotations.removeAll()
        draft = nil
        textPromptPoint = nil
        textDraft = ""
    }
}

/// Selection rectangle and interactions in the overlay's top-left view points.
final class CaptureSelectionModel: ObservableObject {
    @Published private(set) var rect: CGRect?
    @Published private(set) var activeHandle: SelectionHandle?
    /// The pressed corner while a new selection is being dragged; cleared once
    /// the drag ends so the highlight settles on the finished top-left corner.
    @Published private(set) var anchorPoint: CGPoint?

    private enum Interaction {
        case none
        case dragging(start: CGPoint)
        case resizing(handle: SelectionHandle, original: CGRect)
        case moving(origin: CGPoint, original: CGRect)
    }

    private var interaction: Interaction = .none

    /// The highlighted corner: the pressed point while dragging, then the
    /// finished selection's top-left corner.
    var highlightedPoint: CGPoint? {
        guard let rect else { return nil }
        return anchorPoint ?? CGPoint(x: rect.minX, y: rect.minY)
    }

    func contains(_ point: CGPoint) -> Bool {
        rect?.contains(point) ?? false
    }

    func isHandleHit(_ point: CGPoint) -> Bool {
        guard let rect else { return false }
        return handleHit(at: point, in: rect) != nil
    }

    func mouseDown(at point: CGPoint, in size: CGSize) {
        let p = clamped(point, in: size)
        if let rect {
            if let handle = handleHit(at: p, in: rect) {
                activeHandle = handle
                anchorPoint = nil
                interaction = .resizing(handle: handle, original: rect)
                return
            }
            if rect.insetBy(dx: -6, dy: -6).contains(p) {
                activeHandle = nil
                anchorPoint = nil
                interaction = .moving(origin: p, original: rect)
                return
            }
        }

        // Pressing outside an existing selection starts a new one from here.
        activeHandle = nil
        anchorPoint = p
        interaction = .dragging(start: p)
        rect = CGRect(origin: p, size: .zero)
    }

    func mouseDragged(to point: CGPoint, in size: CGSize) {
        let p = clamped(point, in: size)
        switch interaction {
        case .dragging(let start):
            rect = normalized(start, p, in: size)
        case .resizing(let handle, let original):
            rect = resized(original, handle: handle, to: p, in: size)
        case .moving(let origin, let original):
            rect = moved(
                original, by: CGPoint(x: p.x - origin.x, y: p.y - origin.y), in: size)
        case .none:
            break
        }
    }

    func mouseUp(at point: CGPoint, in size: CGSize) {
        mouseDragged(to: point, in: size)
        interaction = .none
        activeHandle = nil
        anchorPoint = nil
        if let rect, rect.width < 4 || rect.height < 4 {
            self.rect = nil
        }
    }

    func reset() {
        rect = nil
        activeHandle = nil
        anchorPoint = nil
        interaction = .none
    }

    private func clamped(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: min(max(0, point.x), size.width),
            y: min(max(0, point.y), size.height))
    }

    private func normalized(_ a: CGPoint, _ b: CGPoint, in size: CGSize) -> CGRect {
        let x = max(0, min(a.x, b.x))
        let y = max(0, min(a.y, b.y))
        let maxX = min(size.width, max(a.x, b.x))
        let maxY = min(size.height, max(a.y, b.y))
        return CGRect(
            x: x, y: y,
            width: max(0, maxX - x), height: max(0, maxY - y))
    }

    private func handleHit(at point: CGPoint, in rect: CGRect) -> SelectionHandle? {
        for handle in SelectionHandle.allCases {
            let center = handle.point(in: rect)
            if abs(point.x - center.x) <= 10, abs(point.y - center.y) <= 10 {
                return handle
            }
        }
        return nil
    }

    private func resized(
        _ original: CGRect, handle: SelectionHandle, to point: CGPoint, in size: CGSize
    ) -> CGRect {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX = point.x
            minY = point.y
        case .top: minY = point.y
        case .topRight:
            maxX = point.x
            minY = point.y
        case .right: maxX = point.x
        case .bottomRight:
            maxX = point.x
            maxY = point.y
        case .bottom: maxY = point.y
        case .bottomLeft:
            minX = point.x
            maxY = point.y
        case .left: minX = point.x
        }

        let x = max(0, min(minX, maxX))
        let y = max(0, min(minY, maxY))
        let width = min(size.width - x, abs(maxX - minX))
        let height = min(size.height - y, abs(maxY - minY))
        return CGRect(x: x, y: y, width: max(0, width), height: max(0, height))
    }

    private func moved(_ original: CGRect, by delta: CGPoint, in size: CGSize) -> CGRect {
        var rect = original.offsetBy(dx: delta.x, dy: delta.y)
        rect.origin.x = min(max(0, rect.origin.x), max(0, size.width - rect.width))
        rect.origin.y = min(max(0, rect.origin.y), max(0, size.height - rect.height))
        return rect
    }
}

enum CaptureSelectionGeometry {
    static let actionBarWidth: CGFloat = 560
    static let compactActionBarWidth: CGFloat = 200
    static let actionBarHeight: CGFloat = 44
    static let actionBarGap: CGFloat = 10
    static let actionBarMargin: CGFloat = 12

    /// The floating toolbar follows the selection: below it when there is
    /// room, otherwise above it, and tucked inside the bottom edge of the
    /// selection when neither side fits. Horizontally it centres on the
    /// selection and is clamped to the screen.
    ///
    /// The controller uses the same rect to let clicks through to the SwiftUI
    /// buttons, so the visual bar and its hit area can never drift apart.
    static func actionBarRect(
        for selection: CGRect?, toolbarWidth: CGFloat, in size: CGSize
    ) -> CGRect {
        let width = min(toolbarWidth, max(0, size.width - actionBarMargin * 2))
        let height = actionBarHeight

        guard let selection, selection.width >= 4, selection.height >= 4 else {
            return CGRect(
                x: (size.width - width) / 2,
                y: size.height - 64,
                width: width, height: height)
        }

        let maxX = max(actionBarMargin, size.width - actionBarMargin - width)
        let x = min(
            max(actionBarMargin, selection.midX - width / 2), maxX)

        let y: CGFloat
        if selection.maxY + actionBarGap + height + actionBarMargin
            <= size.height
        {
            y = selection.maxY + actionBarGap
        } else if selection.minY - actionBarGap - height >= actionBarMargin {
            y = selection.minY - actionBarGap - height
        } else {
            // No room outside the box: dock to the bottom inside it.
            y = min(
                max(actionBarMargin, selection.maxY - actionBarGap - height),
                max(actionBarMargin, size.height - actionBarMargin - height))
        }

        return CGRect(x: x, y: y, width: width, height: height)
    }
}

struct CaptureSelectionView: View {
    let image: CGImage
    @ObservedObject var model: CaptureSelectionModel
    @ObservedObject var markup: CaptureMarkupModel
    /// Full-display redaction layers, generated on demand by the controller.
    let redactionPixelated: CGImage?
    let redactionBlurred: CGImage?
    let showsQuickActions: Bool
    let isOCRRunning: Bool
    let isCopied: Bool
    let onOCR: () -> Void
    let onCopy: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onRedactionLayersNeeded: () -> Void

    @FocusState private var textFieldFocused: Bool

    private let selectionColor = Color(red: 0.25, green: 0.85, blue: 0.52)
    private let colorOptions: [(color: NSColor, name: String)] = [
        (.systemRed, "Red"),
        (.systemOrange, "Orange"),
        (.systemYellow, "Yellow"),
        (.systemGreen, "Green"),
        (.systemBlue, "Blue"),
        (.white, "White"),
        (.black, "Black"),
    ]

    /// Annotation widths are in display pixels; drawing scales them to points.
    private var lineWidth: CGFloat { max(4, CGFloat(image.width) / 500) }
    private var fontSize: CGFloat { max(20, CGFloat(image.height) / 45) }

    private var nsImage: NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private var pixelatedNSImage: NSImage? {
        redactionPixelated.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
    }

    private var blurredNSImage: NSImage? {
        redactionBlurred.map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rect = model.rect
            let scale = size.width / CGFloat(image.width)

            ZStack {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .clipped()

                dimPath(in: size, hole: rect)
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))

                if let rect {
                    if rect.width > 0, rect.height > 0 {
                        selectionBorder(rect)
                    }
                    if rect.width >= 12, rect.height >= 12 {
                        handles(rect)
                        dimensions(rect)
                    }
                    if let point = model.highlightedPoint {
                        topLeftHighlight(at: point)
                    }
                    if markup.tool != nil, rect.width >= 4, rect.height >= 4 {
                        annotationCanvas(in: rect, screen: size, scale: scale)
                    }
                    if rect.width >= 4, rect.height >= 4 {
                        actionBar(size: size)
                    }
                } else {
                    hint
                }

                if markup.isTextEntryActive, let point = markup.textPromptPoint {
                    textEntryBar(at: point, screen: size, scale: scale)
                }

                if isCopied {
                    VStack {
                        Text("Copied")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.black.opacity(0.65)))
                            .padding(.top, 24)
                        Spacer()
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .ignoresSafeArea()
        .onExitCommand {
            if markup.isTextEntryActive {
                cancelText()
            } else {
                onCancel()
            }
        }
        .onHover { inside in
            if inside {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private var hint: some View {
        VStack {
            Text("Click the top-left point and drag to the opposite corner · Esc to cancel")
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
        Rectangle()
            .path(in: rect)
            .stroke(selectionColor, lineWidth: 2)
    }

    private func handles(_ rect: CGRect) -> some View {
        ForEach(SelectionHandle.allCases, id: \.self) { handle in
            let point = handle.point(in: rect)
            Rectangle()
                .fill(selectionColor)
                .frame(width: 7, height: 7)
                .overlay(Rectangle().stroke(Color.white.opacity(0.9), lineWidth: 1))
                .position(point)
        }
    }

    private func topLeftHighlight(at point: CGPoint) -> some View {
        Circle()
            .fill(selectionColor)
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.4), radius: 2)
            .position(point)
    }

    private func dimensions(_ rect: CGRect) -> some View {
        Text("\(Int(rect.width)) x \(Int(rect.height))")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.75), radius: 2, y: 1)
            .position(
                x: min(max(rect.minX + 48, 48), 240),
                y: max(14, rect.minY - 13))
    }

    // MARK: - Markup canvas

    private func annotationCanvas(in rect: CGRect, screen: CGSize, scale: CGFloat) -> some View {
        Canvas { context, canvasSize in
            for annotation in markup.annotations {
                draw(
                    annotation, in: &context, canvasSize: canvasSize,
                    rect: rect, screen: screen, scale: scale)
            }
            if let draft = markup.draft {
                draw(
                    draft, in: &context, canvasSize: canvasSize,
                    rect: rect, screen: screen, scale: scale)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .contentShape(Rectangle())
        .gesture(drawingGesture(rect: rect, scale: scale))
        .position(x: rect.midX, y: rect.midY)
    }

    private func drawingGesture(rect: CGRect, scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !markup.isTextEntryActive, let tool = markup.tool else { return }
                let start = imagePoint(value.startLocation, rect: rect, scale: scale)
                let current = imagePoint(value.location, rect: rect, scale: scale)

                if markup.draft == nil {
                    var annotation = CaptureAnnotation(
                        kind: tool.kind,
                        start: start,
                        end: current,
                        color: markup.color,
                        lineWidth: lineWidth,
                        fontSize: fontSize)
                    if tool == .pen {
                        annotation.points = [start]
                    }
                    markup.draft = annotation
                }

                guard var updated = markup.draft else { return }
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
                markup.draft = updated
            }
            .onEnded { value in
                guard let annotation = markup.draft, let tool = markup.tool else { return }
                markup.draft = nil
                let end = imagePoint(value.location, rect: rect, scale: scale)
                if tool == .text {
                    markup.textPromptPoint = annotation.start
                    markup.textDraft = ""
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
                markup.annotations.append(finished)
            }
    }

    private func draw(
        _ annotation: CaptureAnnotation, in context: inout GraphicsContext,
        canvasSize: CGSize, rect: CGRect, screen: CGSize, scale: CGFloat
    ) {
        let color = Color(nsColor: annotation.color)
        let width = annotation.lineWidth * scale

        switch annotation.kind {
        case .rectangle, .ellipse:
            let path =
                annotation.kind == .ellipse
                ? Path(ellipseIn: scaledRect(annotation, rect: rect, scale: scale))
                : Path(scaledRect(annotation, rect: rect, scale: scale))
            context.stroke(path, with: .color(color), lineWidth: width)

        case .line, .arrow:
            var path = Path()
            path.move(to: scaled(annotation.start, rect: rect, scale: scale))
            path.addLine(to: scaled(annotation.end, rect: rect, scale: scale))
            context.stroke(
                path, with: .color(color),
                style: StrokeStyle(lineWidth: width, lineCap: .round))
            if annotation.kind == .arrow {
                drawArrowHead(
                    annotation, in: &context, rect: rect, scale: scale,
                    color: color, width: width)
            }

        case .pen:
            guard annotation.points.count > 1 else { return }
            var path = Path()
            path.move(to: scaled(annotation.points[0], rect: rect, scale: scale))
            for point in annotation.points.dropFirst() {
                path.addLine(to: scaled(point, rect: rect, scale: scale))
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
                text, at: scaled(annotation.start, rect: rect, scale: scale),
                anchor: .topLeading)

        case .pixelate, .blur:
            let source = annotation.kind == .pixelate ? pixelatedNSImage : blurredNSImage
            guard let source else { return }
            var clipped = context
            clipped.clip(to: Path(scaledRect(annotation, rect: rect, scale: scale)))
            clipped.draw(
                Image(nsImage: source),
                in: CGRect(
                    x: -rect.minX, y: -rect.minY,
                    width: screen.width, height: screen.height))

        case .solid:
            context.fill(
                Path(scaledRect(annotation, rect: rect, scale: scale)),
                with: .color(.black))
        }
    }

    private func drawArrowHead(
        _ annotation: CaptureAnnotation, in context: inout GraphicsContext,
        rect: CGRect, scale: CGFloat, color: Color, width: CGFloat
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
        path.move(to: scaled(left, rect: rect, scale: scale))
        path.addLine(to: scaled(annotation.end, rect: rect, scale: scale))
        path.addLine(to: scaled(right, rect: rect, scale: scale))
        context.stroke(
            path, with: .color(color),
            style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    private func scaled(_ point: CGPoint, rect: CGRect, scale: CGFloat) -> CGPoint {
        CGPoint(x: point.x * scale - rect.minX, y: point.y * scale - rect.minY)
    }

    private func scaledRect(
        _ annotation: CaptureAnnotation, rect: CGRect, scale: CGFloat
    ) -> CGRect {
        CGRect(
            x: min(annotation.start.x, annotation.end.x) * scale - rect.minX,
            y: min(annotation.start.y, annotation.end.y) * scale - rect.minY,
            width: abs(annotation.end.x - annotation.start.x) * scale,
            height: abs(annotation.end.y - annotation.start.y) * scale)
    }

    /// Canvas-local point to full-display pixels.
    private func imagePoint(
        _ local: CGPoint, rect: CGRect, scale: CGFloat
    ) -> CGPoint {
        let x = (local.x + rect.minX) / scale
        let y = (local.y + rect.minY) / scale
        return CGPoint(
            x: min(max(0, x), CGFloat(image.width)),
            y: min(max(0, y), CGFloat(image.height)))
    }

    // MARK: - Text entry

    private func textEntryBar(at point: CGPoint, screen: CGSize, scale: CGFloat) -> some View {
        let viewPoint = CGPoint(x: point.x * scale, y: point.y * scale)
        let halfWidth: CGFloat = 190
        let x = min(max(viewPoint.x, halfWidth + 12), screen.width - halfWidth - 12)
        let below = viewPoint.y + 30 + 44 <= screen.height
        let y = below ? viewPoint.y + 30 + 22 : viewPoint.y - 30 - 22

        return HStack(spacing: 8) {
            TextField("Text", text: $markup.textDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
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
        .fixedSize()
        .position(x: x, y: max(34, y))
    }

    private func commitText() {
        guard let point = markup.textPromptPoint else { return }
        let text = markup.textDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        markup.textPromptPoint = nil
        markup.textDraft = ""
        guard !text.isEmpty else { return }
        markup.annotations.append(
            CaptureAnnotation(
                kind: .text,
                start: point,
                end: point,
                text: text,
                color: markup.color,
                lineWidth: lineWidth,
                fontSize: fontSize))
    }

    private func cancelText() {
        markup.textPromptPoint = nil
        markup.textDraft = ""
    }

    // MARK: - Toolbar

    private func actionBar(size: CGSize) -> some View {
        let width =
            showsQuickActions
            ? CaptureSelectionGeometry.actionBarWidth
            : CaptureSelectionGeometry.compactActionBarWidth
        let bar = CaptureSelectionGeometry.actionBarRect(
            for: model.rect, toolbarWidth: width, in: size)

        return Group {
            if showsQuickActions {
                fullToolbar
            } else {
                simpleToolbar
            }
        }
        .padding(.horizontal, 10)
        .frame(width: bar.width, height: bar.height)
        .background(RoundedRectangle(cornerRadius: 12).fill(.ultraThinMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .position(x: bar.midX, y: bar.midY)
    }

    private var fullToolbar: some View {
        HStack(spacing: 5) {
            toolButton(nil)
            ForEach(CaptureTool.allCases) { item in
                if item == .pixelate {
                    Divider().frame(height: 18)
                }
                toolButton(item)
            }

            Divider().frame(height: 18)

            colorButton
            ocrButton
            undoButton
            copyButton

            Divider().frame(height: 18)

            cancelButton
            confirmButton
        }
    }

    private var simpleToolbar: some View {
        HStack(spacing: 10) {
            cancelButton
            Spacer(minLength: 0)
            confirmButton
        }
    }

    private func toolButton(_ item: CaptureTool?) -> some View {
        let selected = markup.tool == item
        return Button {
            markup.tool = item
            markup.draft = nil
            if item == .pixelate || item == .blur {
                onRedactionLayersNeeded()
            }
        } label: {
            Image(systemName: item?.symbolName ?? "cursorarrow")
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .foregroundColor(selected ? .accentColor : .primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item?.help ?? "Move the selection")
    }

    private var colorButton: some View {
        Button(action: cycleColor) {
            Circle()
                .fill(Color(nsColor: markup.color))
                .frame(width: 16, height: 16)
                .overlay(Circle().stroke(Color.primary.opacity(0.3), lineWidth: 1))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Annotation color (click to cycle)")
    }

    private var ocrButton: some View {
        Button(action: onOCR) {
            Group {
                if isOCRRunning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 13))
                }
            }
            .frame(width: 26, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOCRRunning)
        .help("Recognize text in the selection (OCR)")
    }

    private var undoButton: some View {
        Button {
            guard !markup.annotations.isEmpty else { return }
            markup.annotations.removeLast()
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(markup.annotations.isEmpty)
        .keyboardShortcut("z", modifiers: .command)
        .help("Undo the last annotation (⌘Z)")
    }

    private var copyButton: some View {
        Button(action: onCopy) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 13))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("c", modifiers: .command)
        .help("Copy the selection (⌘C)")
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.red)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Cancel (Esc)")
    }

    private var confirmButton: some View {
        Button(action: onConfirm) {
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(selectionColor)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("s", modifiers: .command)
        .help("Save the selection (Return or ⌘S)")
    }

    private func cycleColor() {
        guard
            let index = colorOptions.firstIndex(where: { $0.color == markup.color })
        else {
            markup.color = colorOptions[0].color
            return
        }
        markup.color = colorOptions[(index + 1) % colorOptions.count].color
    }
}
