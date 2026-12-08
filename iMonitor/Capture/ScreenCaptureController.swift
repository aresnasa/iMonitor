//
//  ScreenCaptureController.swift
//  iMonitor
//
//  Captures the display under the pointer as PNG, animated GIF, or editable
//  SVG. Stills and GIF frames come from CGDisplayCreateImage (through the
//  Objective-C shim that keeps its deprecation warning out of Swift); SVG is
//  built by SVGVectorizer. Screen Recording is a TCC permission, checked and
//  requested here.
//

import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

final class ScreenCaptureController {
    private let queue = DispatchQueue(
        label: "com.aresnasa.iMonitor.capture", qos: .userInitiated)

    /// True from the start of a capture until its file is written (GIF: until
    /// the recording and encoding finish). Read on the main thread.
    private var isCapturing = false

    /// The active GIF/MP4 recording, if any. Owns the frame timer, the encoder
    /// and the red recording HUD.
    private var activeRecording: ScreenRecordingSession?
    /// The live-screen area selector shown before a recording starts.
    private var recordingAreaSelector: RecordingAreaSelectionController?

    /// The menu uses these to turn "Record …" into "Stop Recording".
    var isRecordingGIF: Bool { activeRecording?.format == .gif }
    var isRecordingMP4: Bool { activeRecording?.format == .mp4 }

    /// The single capture overlay, when open, selecting a screenshot area.
    /// Also blocks a second capture.
    private var captureWindow: NSWindow?
    private var captureSession: CaptureSession?
    private var selectionMonitor: Any?
    private var globalKeyMonitor: Any?
    private var previousApp: NSRunningApplication?
    /// Which view owns the current mouse gesture: the floating toolbar, the
    /// SwiftUI markup canvas, or the selection model. Continuing an in-flight
    /// route keeps drags working even when the toolbar follows the selection
    /// and moves under the cursor.
    private enum OverlayMouseRoute {
        case none
        case toolbar
        case selection
        case markup
    }
    private var mouseRoute: OverlayMouseRoute = .none
    private var isPreparingRedactionLayers = false

    // MARK: - Public actions

    /// Screenshots first show an area-selection overlay (dimmed outside, clear
    /// inside). The cropped selection then opens the editor, or saves directly
    /// when Edit before saving is off.
    func captureScreenshot() {
        guard !isCapturing, captureWindow == nil, recordingAreaSelector == nil else {
            NSSound.beep()
            return
        }
        guard requireScreenRecordingPermission() else { return }

        isCapturing = true
        play("Tink")
        previousApp = NSWorkspace.shared.frontmostApplication

        let screen = targetScreen()
        let display = displayID(for: screen)
        let quickActions = AppConfig.captureEditBeforeSaving

        queue.async { [weak self] in
            guard let self else { return }
            guard let image = IMDisplayCreateImage(display) else {
                DispatchQueue.main.async {
                    self.isCapturing = false
                    self.reportFailure(
                        "The display could not be captured. Check that iMonitor has the "
                            + "Screen Recording permission, then try again.")
                }
                return
            }
            DispatchQueue.main.async {
                self.isCapturing = false
                self.presentWorkspace(
                    fullImage: image, screen: screen, quickActions: quickActions)
            }
        }
    }

    func captureSVG() {
        captureStill(asSVG: true)
    }

    func recordGIF() {
        toggleRecording(.gif)
    }

    func recordMP4() {
        toggleRecording(.mp4)
    }

    /// Starts a recording through the live-screen area selector, or stops the
    /// active one. Pressing the same (or the other) recording shortcut again
    /// acts as Stop (or cancels an open selector).
    private func toggleRecording(_ format: ScreenRecordingSession.Format) {
        if let active = activeRecording {
            active.requestStop()
            return
        }
        if let selector = recordingAreaSelector {
            selector.cancel()
            return
        }
        guard !isCapturing, captureWindow == nil else {
            NSSound.beep()
            return
        }
        guard requireScreenRecordingPermission() else { return }

        let screen = targetScreen()
        let selector = RecordingAreaSelectionController()
        selector.onConfirm = { [weak self] rect, selectedFormat, regions, auto in
            self?.recordingAreaSelector = nil
            self?.startRecording(
                selectedFormat, screen: screen, region: rect,
                privacyRegions: regions, autoPrivacy: auto)
        }
        selector.onCancel = { [weak self] in
            self?.recordingAreaSelector = nil
        }
        recordingAreaSelector = selector
        selector.present(on: screen, initialFormat: format)
    }

    private func startRecording(
        _ format: ScreenRecordingSession.Format, screen: NSScreen, region: CGRect,
        privacyRegions: [CGRect], autoPrivacy: Bool
    ) {
        let display = displayID(for: screen)
        let fps =
            format == .gif
            ? CaptureSettings.gifFramesPerSecond : CaptureSettings.videoFramesPerSecond
        let duration =
            format == .gif ? CaptureSettings.gifDuration : CaptureSettings.videoDuration
        let maxFrames = max(1, Int((duration * Double(fps)).rounded()))
        let maxWidth =
            format == .gif
            ? AppConfig.captureGIFMaximumWidth : AppConfig.captureVideoMaximumWidth
        let url = destinationURL(kind: "Recording", extension: format.fileExtension)
        let regionPixels = pixelRegion(for: region, screen: screen, display: display)
        let scaleX = regionPixels.width / max(1, region.width)
        let scaleY = regionPixels.height / max(1, region.height)
        let privacyPixels = privacyRegions.map {
            CGRect(
                x: $0.minX * scaleX, y: $0.minY * scaleY,
                width: $0.width * scaleX, height: $0.height * scaleY
            ).integral
        }

        let indicator = RecordingIndicatorController()
        indicator.onStop = { [weak self] in
            self?.activeRecording?.requestStop()
        }
        indicator.show(
            on: screen, region: region, startedAt: Date(), label: format.label)
        let session = ScreenRecordingSession(
            format: format, display: display, windowID: indicator.frameWindowID,
            pixelRegion: regionPixels, manualPrivacyRegions: privacyPixels,
            autoPrivacy: autoPrivacy, fps: fps, maxFrames: maxFrames,
            maxDuration: duration, maxWidth: maxWidth, queue: queue,
            outputURL: url, indicator: indicator)
        session.onFinish = { [weak self] result in
            guard let self else { return }
            self.activeRecording = nil
            self.isCapturing = false
            switch result {
            case .success(let savedURL):
                AppLogger.info(
                    "Capture: \(format.label) saved to \(savedURL.path)")
                NSSound(named: NSSound.Name("Glass"))?.play()
            case .failure(let error):
                if let recordingError = error as? ScreenRecordingError,
                    case .cancelled = recordingError
                {
                    return
                }
                self.reportFailure(error.localizedDescription)
            }
        }
        activeRecording = session
        isCapturing = true
        play("Pop")
        AppLogger.info(
            "Capture: \(format.label) recording started "
                + "(max \(Int(duration))s at \(fps) fps, "
                + "region \(Int(region.width))x\(Int(region.height)), "
                + "privacy \(privacyPixels.count) manual / auto \(autoPrivacy))")

        // Let the WindowServer composite the HUD before the first frame; the
        // frames are captured below it so the red border stays out of the file.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            session.start()
        }
    }

    /// The area behind the selector rectangle, in display pixels.
    private func pixelRegion(
        for region: CGRect, screen: NSScreen, display: CGDirectDisplayID
    ) -> CGRect {
        let pixelWidth = CGFloat(CGDisplayPixelsWide(display))
        let pixelHeight = CGFloat(CGDisplayPixelsHigh(display))
        let scaleX = pixelWidth / screen.frame.width
        let scaleY = pixelHeight / screen.frame.height
        return CGRect(
            x: region.minX * scaleX,
            y: region.minY * scaleY,
            width: region.width * scaleX,
            height: region.height * scaleY
        ).integral.intersection(
            CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
    }

    // MARK: - Stills

    private func captureStill(asSVG: Bool) {
        guard !isCapturing, captureWindow == nil, recordingAreaSelector == nil else {
            NSSound.beep()
            return
        }
        guard requireScreenRecordingPermission() else { return }

        isCapturing = true
        play("Tink")

        let display = displayID(for: targetScreen())
        let kind = asSVG ? "Vector" : "Screenshot"
        let fileExtension = asSVG ? "svg" : "png"
        let url = destinationURL(kind: kind, extension: fileExtension)

        queue.async { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.isCapturing = false }
            }
            guard let image = IMDisplayCreateImage(display) else {
                self.reportFailure(
                    "The display could not be captured. Check that iMonitor has the "
                        + "Screen Recording permission, then try again.")
                return
            }

            if asSVG {
                let start = Date()
                let svg = SVGVectorizer.render(image)
                do {
                    try svg.write(to: url, atomically: true, encoding: .utf8)
                    let milliseconds = Int(Date().timeIntervalSince(start) * 1000)
                    AppLogger.info(
                        "Capture: SVG saved to \(url.path) (\(milliseconds) ms)")
                } catch {
                    self.reportFailure(
                        "The SVG could not be written: \(error.localizedDescription)")
                }
            } else {
                self.writePNG(image, to: url)
            }
        }
    }

    private func writePNG(_ image: CGImage, to url: URL) {
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            reportFailure("The PNG encoder could not be created.")
            return
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            reportFailure("The screenshot could not be written to \(url.path).")
            return
        }
        AppLogger.info("Capture: PNG saved to \(url.path)")
    }

    // MARK: - Unified selection + editor overlay

    private func presentWorkspace(
        fullImage: CGImage, screen: NSScreen, quickActions: Bool
    ) {
        guard captureWindow == nil else { return }

        // The selection stays empty until the user presses the first corner,
        // which is highlighted. Dragging from there shapes the box.
        let selection = CaptureSelectionModel()
        let session = CaptureSession(
            fullImage: fullImage, screen: screen, quickActions: quickActions,
            selection: selection)
        captureSession = session
        mouseRoute = .none
        isPreparingRedactionLayers = false

        let view = CaptureWorkspaceView(
            session: session,
            onOCR: { [weak self] in
                guard let self, let session = self.captureSession else { return }
                self.recognizeSelectionText(session: session)
            },
            onCopy: { [weak self] in
                guard let self, let session = self.captureSession else { return }
                self.copySelection(session: session)
            },
            onConfirmSelection: { [weak self] in
                guard let self, let session = self.captureSession else { return }
                self.confirmSelection(session: session)
            },
            onCancel: { [weak self] in
                self?.closeCaptureOverlay()
            },
            onRedactionLayersNeeded: { [weak self] in
                guard let self, let session = self.captureSession else { return }
                self.prepareRedactionLayers(session: session)
            })

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: screen.frame.size)
        hosting.autoresizingMask = [.width, .height]

        let window = CaptureSelectionWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
        ]
        window.acceptsMouseMovedEvents = true
        window.contentView = hosting
        window.setFrame(screen.frame, display: true)

        // The overlay must be the key window of the active app, otherwise Esc
        // follows the previous frontmost app and never reaches iMonitor.
        // activate(ignoringOtherApps:) still forces activation for LSUIElement
        // apps where the cooperative activate() can be refused.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeKey()

        captureWindow = window
        NSCursor.crosshair.set()

        installSelectionMonitor(window: window, session: session)
    }

    /// Tracks the pointer while the screenshot selection is open. The monitor
    /// is removed when the overlay closes; events over the bottom action bar,
    /// the drawing canvas, the text field and the OCR sheet are passed through
    /// so their SwiftUI controls work.
    private func installSelectionMonitor(window: NSWindow, session: CaptureSession) {
        selectionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            guard let self, self.captureWindow === window else { return event }
            // Sheets and the text field own their events while they are open.
            if session.showOCR || session.markup.isTextEntryActive { return event }

            switch event.type {
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                let point = self.viewPoint(for: event, in: window)
                let hasSelection =
                    session.selection.rect.map {
                        $0.width >= 4 && $0.height >= 4
                    } ?? false
                let barWidth =
                    session.quickActions
                    ? CaptureSelectionGeometry.actionBarWidth
                    : CaptureSelectionGeometry.compactActionBarWidth
                let barRect = CaptureSelectionGeometry.actionBarRect(
                    for: session.selection.rect, toolbarWidth: barWidth,
                    in: window.frame.size)

                // Continue whatever the mouse-down started, even if the
                // selection (and its floating toolbar) moves under the cursor.
                switch self.mouseRoute {
                case .toolbar, .markup:
                    if event.type == .leftMouseUp { self.mouseRoute = .none }
                    return event
                case .selection:
                    switch event.type {
                    case .leftMouseDragged:
                        session.selection.mouseDragged(
                            to: point, in: window.frame.size)
                    default:
                        session.selection.mouseUp(at: point, in: window.frame.size)
                    }
                    if event.type == .leftMouseUp { self.mouseRoute = .none }
                    return nil
                case .none:
                    break
                }

                // Only a press starts a new gesture; stray drags pass through.
                guard event.type == .leftMouseDown else { return event }

                if hasSelection, barRect.contains(point) {
                    self.mouseRoute = .toolbar
                    return event
                }

                // Inside the selection, an active drawing tool paints instead
                // of moving the box; handles still resize it.
                if session.markup.tool != nil, hasSelection,
                    session.selection.contains(point),
                    !session.selection.isHandleHit(point)
                {
                    self.mouseRoute = .markup
                    return event
                }

                // Pressing outside the box starts a new selection; the old
                // annotations refer to the previous area.
                if hasSelection, !session.selection.contains(point) {
                    session.markup.clearAnnotations()
                }

                self.mouseRoute = .selection
                session.selection.mouseDown(at: point, in: window.frame.size)
                return nil
            case .keyDown:
                if event.keyCode == 53 {  // Esc
                    DispatchQueue.main.async { self.closeCaptureOverlay() }
                    return nil
                }
                if event.keyCode == 36 || event.keyCode == 76 {  // Return / keypad Enter
                    DispatchQueue.main.async { self.confirmSelection(session: session) }
                    return nil
                }
                return event
            default:
                return event
            }
        }

        // Fallback for the moment before activation takes effect (or if the
        // cooperative activation is refused): catch Esc even when another app
        // is frontmost. Text entry and the OCR sheet have their own Esc, but
        // they only run while iMonitor is active, where the global monitor
        // does not see our own events.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard event.keyCode == 53, let self else { return }
            DispatchQueue.main.async { self.closeCaptureOverlay() }
        }
    }

    private func removeSelectionMonitor() {
        if let monitor = selectionMonitor {
            NSEvent.removeMonitor(monitor)
            selectionMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
    }

    /// Mouse event position in the overlay's top-left view coordinates.
    private func viewPoint(for event: NSEvent, in window: NSWindow) -> CGPoint {
        let point = event.locationInWindow
        let height = window.frame.height
        return CGPoint(
            x: min(max(0, point.x), window.frame.width),
            y: min(max(0, height - point.y), height))
    }

    private func confirmSelection(session: CaptureSession) {
        guard let image = renderedSelection(session: session) else { return }
        play("Glass")
        saveScreenshotAndClose(image)
    }

    private func copySelection(session: CaptureSession) {
        guard let image = renderedSelection(session: session) else { return }
        let representation = NSBitmapImageRep(cgImage: image)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            reportFailure("The selection could not be encoded for the clipboard.")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
        play("Tink")
        session.showCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak session] in
            session?.showCopied = false
        }
    }

    /// The selection as image pixels inside the one frozen display image.
    private func pixelRect(for rect: CGRect, session: CaptureSession) -> CGRect {
        let scaleX = CGFloat(session.fullImage.width) / session.screen.frame.width
        let scaleY = CGFloat(session.fullImage.height) / session.screen.frame.height
        return CGRect(
            x: rect.minX * scaleX,
            y: rect.minY * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        ).integral.intersection(
            CGRect(
                x: 0, y: 0,
                width: session.fullImage.width, height: session.fullImage.height))
    }

    private func croppedSelection(session: CaptureSession) -> CGImage? {
        guard let rect = session.selection.rect, rect.width >= 4, rect.height >= 4 else {
            return nil
        }
        let cropRect = pixelRect(for: rect, session: session)
        guard cropRect.width >= 1, cropRect.height >= 1 else { return nil }
        return session.fullImage.cropping(to: cropRect)
    }

    /// The cropped selection with every annotation baked in. Redaction layers
    /// are generated on demand if the export happens before they finished
    /// loading.
    private func renderedSelection(session: CaptureSession) -> CGImage? {
        guard let rect = session.selection.rect, rect.width >= 4, rect.height >= 4 else {
            return nil
        }
        let cropRect = pixelRect(for: rect, session: session)
        guard cropRect.width >= 1, cropRect.height >= 1 else { return nil }

        let annotations = session.markup.annotations
        guard !annotations.isEmpty else {
            return session.fullImage.cropping(to: cropRect)
        }

        let needsPixelate = annotations.contains { $0.kind == .pixelate }
        let needsBlur = annotations.contains { $0.kind == .blur }
        let pixelated =
            needsPixelate
            ? (session.pixelatedFull
                ?? CaptureAnnotationRenderer.pixelatedImage(session.fullImage))
            : session.pixelatedFull
        let blurred =
            needsBlur
            ? (session.blurredFull
                ?? CaptureAnnotationRenderer.blurredImage(session.fullImage))
            : session.blurredFull

        guard
            let flattened = CaptureAnnotationRenderer.flatten(
                image: session.fullImage,
                pixelated: pixelated,
                blurred: blurred,
                frame: nil,
                annotations: annotations)
        else { return nil }
        return flattened.cropping(to: cropRect)
    }

    /// OCR runs on the selection; the result opens in the sheet.
    private func recognizeSelectionText(session: CaptureSession) {
        guard !session.isOCRRunning, let cropped = croppedSelection(session: session) else {
            return
        }
        session.isOCRRunning = true
        ScreenshotOCR.recognizeText(in: cropped) { [weak session] text in
            guard let session else { return }
            session.isOCRRunning = false
            session.ocrText = text ?? "No text was recognized."
            session.showOCR = true
        }
    }

    /// Generates the full-display redaction layers the first time a redaction
    /// tool is chosen, off the main thread so the toolbar stays responsive.
    private func prepareRedactionLayers(session: CaptureSession) {
        guard session.pixelatedFull == nil || session.blurredFull == nil,
            !isPreparingRedactionLayers
        else { return }
        isPreparingRedactionLayers = true
        let image = session.fullImage
        queue.async { [weak self, weak session] in
            let pixelated = CaptureAnnotationRenderer.pixelatedImage(image)
            let blurred = CaptureAnnotationRenderer.blurredImage(image)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.captureSession === session else { return }
                self.isPreparingRedactionLayers = false
                session?.pixelatedFull = pixelated
                session?.blurredFull = blurred
            }
        }
    }

    private func saveScreenshotAndClose(_ image: CGImage) {
        let url = destinationURL(kind: "Screenshot", extension: "png")
        queue.async { [weak self] in
            self?.writePNG(image, to: url)
            DispatchQueue.main.async { self?.closeCaptureOverlay() }
        }
    }

    private func closeCaptureOverlay() {
        removeSelectionMonitor()
        mouseRoute = .none
        isPreparingRedactionLayers = false
        captureSession = nil
        guard let window = captureWindow else {
            restorePreviousApp()
            return
        }
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        captureWindow = nil
        restorePreviousApp()
    }

    private func restorePreviousApp() {
        if let previousApp,
            previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            previousApp.activate(options: [.activateIgnoringOtherApps])
        }
        previousApp = nil
    }

    // MARK: - Permission, display, files

    private func requireScreenRecordingPermission() -> Bool {
        if ScreenCapturePermission.isGranted { return true }

        // The TCC prompt and the Settings deep link need the app in front.
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        if ScreenCapturePermission.request() { return true }

        let alert = NSAlert()
        alert.messageText = "Screen Recording Permission Needed"
        alert.informativeText = """
            iMonitor needs the Screen Recording permission to capture the display.

            Enable iMonitor under System Settings › Privacy & Security › Screen \
            Recording. macOS may ask you to relaunch iMonitor after granting it.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenCapturePermission.openSystemSettings()
        }
        return false
    }

    /// The display containing the pointer, so the shortcut targets what the
    /// user is looking at on a multi-monitor Mac.
    private func targetScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        if let number = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        {
            return CGDirectDisplayID(number.uint32Value)
        }
        return CGMainDisplayID()
    }

    private func destinationURL(kind: String, extension fileExtension: String) -> URL {
        // "Screenshot" covers edited and immediate PNGs; GIF recordings and
        // SVG exports share the recording folder.
        let folder =
            kind == "Screenshot"
            ? CaptureSettings.screenshotFolderURL : CaptureSettings.recordingFolderURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "iMonitor \(kind) \(formatter.string(from: Date()))"

        var url = folder.appendingPathComponent("\(base).\(fileExtension)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(index)).\(fileExtension)")
            index += 1
        }
        return url
    }

    private func reportFailure(_ message: String) {
        AppLogger.error("Capture: \(message)")
        DispatchQueue.main.async {
            NSSound.beep()
            let alert = NSAlert()
            alert.messageText = "Capture Failed"
            alert.informativeText = message
            alert.runModal()
        }
    }

    private func play(_ name: String) {
        DispatchQueue.main.async {
            NSSound(named: NSSound.Name(name))?.play()
        }
    }
}
