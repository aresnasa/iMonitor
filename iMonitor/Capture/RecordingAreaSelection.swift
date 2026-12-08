//
//  RecordingAreaSelection.swift
//  iMonitor
//
//  A lightweight live-screen selector shown before a GIF/MP4 recording. The
//  desktop stays visible (no frozen screenshot), everything outside the chosen
//  rectangle is dimmed, and the recording HUD later outlines exactly this area.
//  Return confirms the selection, Return with no selection records the whole
//  screen, and Esc cancels.
//
//  The shield enters the privacy step: the area is fixed, drags inside it add
//  opaque black redaction rectangles, and Auto OCR can additionally hide
//  emails, phone numbers, ID/card numbers and password-like text on every
//  recorded frame.
//

import AppKit
import SwiftUI

final class RecordingPrivacyModel: ObservableObject {
    /// Redaction rectangles relative to the selected area's origin.
    @Published var regions: [CGRect] = []
    @Published var draft: CGRect?
    @Published var autoEnabled: Bool
    @Published var isEditing = false

    init(autoEnabled: Bool) {
        self.autoEnabled = autoEnabled
    }
}

final class RecordingAreaSelectionController {
    /// The chosen rectangle in the overlay's top-left points (screen-relative),
    /// the selected format, the manual privacy regions (area-relative) and the
    /// Auto OCR flag.
    var onConfirm: ((CGRect, ScreenRecordingSession.Format, [CGRect], Bool) -> Void)?
    var onCancel: (() -> Void)?

    private let model = CaptureSelectionModel()
    private var privacy: RecordingPrivacyModel?
    private var window: NSWindow?
    private var screen: NSScreen?
    private var format: ScreenRecordingSession.Format = .gif
    private var localMonitor: Any?
    private var globalKeyMonitor: Any?
    private var didFinish = false
    private var privacyDraftStart: CGPoint?

    private enum Route {
        case none
        case toolbar
        case selection
        case privacy
    }
    private var route: Route = .none

    private static let barWidth: CGFloat = 400

    func present(on screen: NSScreen, initialFormat: ScreenRecordingSession.Format) {
        guard window == nil else { return }
        self.screen = screen
        format = initialFormat
        didFinish = false
        route = .none
        privacyDraftStart = nil

        let privacy = RecordingPrivacyModel(
            autoEnabled: AppConfig.captureAutoPrivacyOCR)
        self.privacy = privacy

        let view = RecordingAreaView(
            model: model,
            privacy: privacy,
            initialFormat: initialFormat,
            barWidth: Self.barWidth,
            onFormatChange: { [weak self] selected in self?.format = selected },
            onConfirm: { [weak self] in self?.confirm() },
            onCancel: { [weak self] in self?.cancel() })
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: screen.frame.size)
        hosting.autoresizingMask = [.width, .height]

        let window = CaptureSelectionWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
        ]
        window.acceptsMouseMovedEvents = true
        window.contentView = hosting
        window.setFrame(screen.frame, display: true)

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        self.window = window
        NSCursor.crosshair.set()

        installMonitors(for: window)
    }

    /// The gear menu/shortcut can cancel an open selector.
    func cancel() {
        finish(with: nil)
    }

    // MARK: - Events

    private func installMonitors(for window: NSWindow) {
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            guard let self, self.window === window else { return event }

            switch event.type {
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                let point = self.viewPoint(for: event, in: window)
                let size = window.frame.size

                switch self.route {
                case .toolbar:
                    if event.type == .leftMouseUp { self.route = .none }
                    return event
                case .selection:
                    switch event.type {
                    case .leftMouseDragged:
                        self.model.mouseDragged(to: point, in: size)
                    default:
                        self.model.mouseUp(at: point, in: size)
                    }
                    if event.type == .leftMouseUp { self.route = .none }
                    return nil
                case .privacy:
                    self.updatePrivacyDraft(at: point)
                    if event.type == .leftMouseUp {
                        self.commitPrivacyDraft()
                        self.route = .none
                    }
                    return nil
                case .none:
                    break
                }

                guard event.type == .leftMouseDown else { return event }

                if let rect = self.model.rect, rect.width >= 4, rect.height >= 4,
                    CaptureSelectionGeometry.actionBarRect(
                        for: rect, toolbarWidth: Self.barWidth, in: size
                    ).contains(point)
                {
                    self.route = .toolbar
                    return event
                }

                if self.privacy?.isEditing == true, let rect = self.model.rect,
                    rect.width >= 4, rect.height >= 4
                {
                    // Privacy rectangles are drawn inside the fixed area.
                    guard rect.contains(point) else { return nil }
                    let local = CGPoint(
                        x: point.x - rect.minX, y: point.y - rect.minY)
                    self.privacyDraftStart = local
                    self.privacy?.draft = CGRect(origin: local, size: .zero)
                    self.route = .privacy
                    return nil
                }

                self.route = .selection
                self.model.mouseDown(at: point, in: size)
                return nil
            case .keyDown:
                if event.keyCode == 53 {  // Esc: back out privacy, then cancel
                    DispatchQueue.main.async { self.handleEscape() }
                    return nil
                }
                if event.keyCode == 36 || event.keyCode == 76 {  // Return
                    DispatchQueue.main.async { self.confirm() }
                    return nil
                }
                return event
            default:
                return event
            }
        }

        // Same fallback as the screenshot overlay: if iMonitor is not the
        // frontmost app yet, Esc/Return would otherwise go to the previous app.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self else { return }
            if event.keyCode == 53 {
                DispatchQueue.main.async { self.handleEscape() }
            } else if event.keyCode == 36 || event.keyCode == 76 {
                DispatchQueue.main.async { self.confirm() }
            }
        }
    }

    private func removeMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    private func viewPoint(for event: NSEvent, in window: NSWindow) -> CGPoint {
        let point = event.locationInWindow
        let height = window.frame.height
        return CGPoint(
            x: min(max(0, point.x), window.frame.width),
            y: min(max(0, height - point.y), height))
    }

    // MARK: - Privacy drawing

    private func updatePrivacyDraft(at point: CGPoint) {
        guard let privacy, let rect = model.rect, rect.width >= 4,
            let start = privacyDraftStart
        else { return }
        let local = CGPoint(
            x: min(max(0, point.x - rect.minX), rect.width),
            y: min(max(0, point.y - rect.minY), rect.height))
        privacy.draft = CGRect(
            x: min(start.x, local.x),
            y: min(start.y, local.y),
            width: abs(local.x - start.x),
            height: abs(local.y - start.y))
    }

    private func commitPrivacyDraft() {
        guard let privacy, let draft = privacy.draft else { return }
        privacy.draft = nil
        privacyDraftStart = nil
        guard draft.width >= 8, draft.height >= 8 else { return }
        privacy.regions.append(draft)
    }

    // MARK: - Finish

    private func handleEscape() {
        if let privacy, privacy.isEditing {
            privacy.isEditing = false
            privacy.draft = nil
            privacyDraftStart = nil
            return
        }
        cancel()
    }

    private func confirm() {
        guard let size = window?.frame.size else { return }
        let regions = privacy?.regions ?? []
        let auto = privacy?.autoEnabled ?? false
        if let rect = model.rect, rect.width >= 4, rect.height >= 4 {
            finish(with: rect, regions: regions, auto: auto)
        } else {
            // Return with no selection records the whole screen.
            finish(
                with: CGRect(origin: .zero, size: size),
                regions: [], auto: auto)
        }
    }

    private func finish(
        with rect: CGRect?, regions: [CGRect] = [], auto: Bool = false
    ) {
        guard !didFinish else { return }
        didFinish = true
        removeMonitors()
        window?.orderOut(nil)
        window?.close()
        window = nil
        NSCursor.arrow.set()
        if let rect {
            onConfirm?(rect, format, regions, auto)
        } else {
            onCancel?()
        }
    }
}

private struct RecordingAreaView: View {
    @ObservedObject var model: CaptureSelectionModel
    @ObservedObject var privacy: RecordingPrivacyModel
    let barWidth: CGFloat
    let onFormatChange: (ScreenRecordingSession.Format) -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var format: ScreenRecordingSession.Format

    private let selectionColor = Color(red: 0.25, green: 0.85, blue: 0.52)
    private let privacyColor = Color.red

    init(
        model: CaptureSelectionModel,
        privacy: RecordingPrivacyModel,
        initialFormat: ScreenRecordingSession.Format,
        barWidth: CGFloat,
        onFormatChange: @escaping (ScreenRecordingSession.Format) -> Void,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.model = model
        self.privacy = privacy
        self.barWidth = barWidth
        self.onFormatChange = onFormatChange
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _format = State(initialValue: initialFormat)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rect = model.rect

            ZStack {
                // The window is transparent, so the live desktop stays
                // visible; only the area outside the selection is dimmed.
                dimPath(in: size, hole: rect)
                    .fill(Color.black.opacity(0.38), style: FillStyle(eoFill: true))

                if let rect {
                    if rect.width > 0, rect.height > 0 {
                        Rectangle()
                            .path(in: rect)
                            .stroke(selectionColor, lineWidth: 2)
                    }

                    if privacy.isEditing {
                        privacyOverlay(in: rect)
                        privacyHint
                        privacyBar(in: size)
                    } else {
                        if rect.width >= 12, rect.height >= 12 {
                            handles(rect)
                            dimensions(rect)
                        }
                        if let point = model.highlightedPoint {
                            Circle()
                                .fill(selectionColor)
                                .frame(width: 11, height: 11)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .position(point)
                        }
                        if rect.width >= 4, rect.height >= 4 {
                            areaBar(in: size)
                        }
                    }
                } else {
                    hint
                }
            }
            .contentShape(Rectangle())
        }
        .ignoresSafeArea()
        .onExitCommand(perform: onCancel)
        .onHover { inside in
            if inside {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - Area selection

    private var hint: some View {
        VStack {
            Text(
                "Drag to select the area to record · Return for the full screen · "
                    + "Esc to cancel"
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.7)))
            .padding(.top, 24)
            Spacer()
        }
    }

    private var privacyHint: some View {
        VStack {
            Text(
                "Drag over personal information to black it out · Auto OCR hides "
                    + "emails, phones and IDs · Esc to go back"
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.75)))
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

    private func dimensions(_ rect: CGRect) -> some View {
        Text("\(Int(rect.width)) x \(Int(rect.height))")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.75), radius: 2, y: 1)
            .position(
                x: min(max(rect.minX + 48, 48), 240),
                y: max(14, rect.minY - 13))
    }

    // MARK: - Privacy boxes

    private func privacyOverlay(in rect: CGRect) -> some View {
        ZStack {
            ForEach(Array(privacy.regions.enumerated()), id: \.offset) { _, region in
                privacyRect(region, in: rect, draft: false)
            }
            if let draft = privacy.draft {
                privacyRect(draft, in: rect, draft: true)
            }
        }
    }

    private func privacyRect(_ region: CGRect, in rect: CGRect, draft: Bool) -> some View {
        let frame = CGRect(
            x: rect.minX + region.minX,
            y: rect.minY + region.minY,
            width: region.width,
            height: region.height)
        return Rectangle()
            .fill(Color.black.opacity(draft ? 0.55 : 0.92))
            .frame(width: frame.width, height: frame.height)
            .overlay(
                Rectangle()
                    .stroke(
                        privacyColor.opacity(draft ? 0.7 : 0.85),
                        style: StrokeStyle(
                            lineWidth: 1, dash: draft ? [4, 3] : []))
            )
            .position(x: frame.midX, y: frame.midY)
    }

    // MARK: - Bars

    private func barFrame(in size: CGSize) -> CGRect {
        CaptureSelectionGeometry.actionBarRect(
            for: model.rect, toolbarWidth: barWidth, in: size)
    }

    private func areaBar(in size: CGSize) -> some View {
        let bar = barFrame(in: size)
        return HStack(spacing: 10) {
            cancelButton
            Spacer(minLength: 0)
            Text("Record")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            formatSelector
                .frame(width: 112)
            privacyButton
            Spacer(minLength: 0)
            confirmButton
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

    private func privacyBar(in size: CGSize) -> some View {
        let bar = barFrame(in: size)
        return HStack(spacing: 10) {
            cancelButton
            Spacer(minLength: 0)
            autoPrivacyButton
            Button("Clear") {
                privacy.regions.removeAll()
            }
            .font(.system(size: 10))
            .controlSize(.small)
            Button("Back") {
                privacy.isEditing = false
                privacy.draft = nil
            }
            .font(.system(size: 10))
            .controlSize(.small)
            Spacer(minLength: 0)
            confirmButton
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
        .help("Start recording (Return)")
    }

    private var privacyButton: some View {
        Button {
            privacy.isEditing = true
            privacy.draft = nil
        } label: {
            Image(
                systemName: privacy.autoEnabled
                    ? "shield.lefthalf.filled" : "shield"
            )
            .font(.system(size: 13))
            .frame(width: 26, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Privacy areas and Auto OCR")
    }

    private var autoPrivacyButton: some View {
        Button {
            privacy.autoEnabled.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(
                    systemName: privacy.autoEnabled
                        ? "shield.lefthalf.filled" : "shield")
                Text("Auto OCR")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(privacy.autoEnabled ? .accentColor : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        privacy.autoEnabled
                            ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Hide emails, phone numbers, ID/card numbers and password keywords")
    }

    private var formatSelector: some View {
        HStack(spacing: 2) {
            ForEach(ScreenRecordingSession.Format.allCases, id: \.self) { item in
                formatButton(item)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.secondary.opacity(0.14))
        )
    }

    private func formatButton(_ item: ScreenRecordingSession.Format) -> some View {
        let selected = format == item
        return Button {
            format = item
            onFormatChange(item)
        } label: {
            Text(item.label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(selected ? .white : .secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Record as \(item.label)")
    }
}
