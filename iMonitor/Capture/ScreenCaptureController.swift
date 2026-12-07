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

    /// The single capture overlay, when open (selection or editor phase).
    /// Also blocks a second capture.
    private var captureWindow: NSWindow?
    private var captureSession: CaptureSession?
    private var selectionMonitor: Any?
    private var previousApp: NSRunningApplication?

    // MARK: - Public actions

    /// Screenshots first show an area-selection overlay (dimmed outside, clear
    /// inside). The cropped selection then opens the editor, or saves directly
    /// when Edit before saving is off.
    func captureScreenshot() {
        guard !isCapturing, captureWindow == nil else {
            NSSound.beep()
            return
        }
        guard requireScreenRecordingPermission() else { return }

        isCapturing = true
        play("Tink")
        previousApp = NSWorkspace.shared.frontmostApplication

        let screen = targetScreen()
        let display = displayID(for: screen)
        let editAfter = AppConfig.captureEditBeforeSaving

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
                    fullImage: image, screen: screen, editAfter: editAfter)
            }
        }
    }

    func captureSVG() {
        captureStill(asSVG: true)
    }

    func recordGIF() {
        guard !isCapturing, captureWindow == nil else {
            NSSound.beep()
            return
        }
        guard requireScreenRecordingPermission() else { return }

        isCapturing = true
        play("Pop")

        let display = displayID(for: targetScreen())
        let fps = CaptureSettings.gifFramesPerSecond
        let frameCount = max(1, Int((CaptureSettings.gifDuration * Double(fps)).rounded()))
        let maxWidth = AppConfig.captureGIFMaximumWidth
        let captureQueue = queue

        captureQueue.async { [weak self] in
            guard let self else { return }
            var frames: [CGImage] = []
            frames.reserveCapacity(frameCount)
            var ticks = 0

            let timer = DispatchSource.makeTimerSource(queue: captureQueue)
            timer.schedule(
                deadline: .now(),
                repeating: .milliseconds(Int(1000.0 / Double(fps))),
                leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                guard let self else {
                    timer.cancel()
                    return
                }
                ticks += 1
                if let image = IMDisplayCreateImage(display) {
                    frames.append(Self.downscaled(image, maxWidth: maxWidth))
                }
                if ticks >= frameCount {
                    timer.cancel()
                    self.finishGIF(frames: frames, fps: fps)
                }
            }
            timer.resume()
        }
    }

    // MARK: - Stills

    private func captureStill(asSVG: Bool) {
        guard !isCapturing, captureWindow == nil else {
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
        fullImage: CGImage, screen: NSScreen, editAfter: Bool
    ) {
        guard captureWindow == nil else { return }

        // The anchor is the pointer position when the overlay appears; moving
        // the pointer (or dragging) resizes the box from there.
        let selection = CaptureSelectionModel(initial: initialSelectionPoint(on: screen))
        let session = CaptureSession(
            fullImage: fullImage, screen: screen, editAfter: editAfter,
            selection: selection)
        captureSession = session

        let view = CaptureWorkspaceView(
            session: session,
            onCancel: { [weak self] in
                self?.closeCaptureOverlay()
            },
            onSave: { [weak self] flattened in
                self?.saveEditedScreenshot(flattened)
            },
            onCopy: { [weak self] flattened in
                self?.copyToPasteboard(flattened)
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
        window.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        captureWindow = window
        NSCursor.crosshair.set()

        installSelectionMonitor(window: window, session: session)
    }

    /// Tracks the pointer while the selection phase is active. The monitor is
    /// removed on confirm, so the editor phase receives normal events.
    private func installSelectionMonitor(window: NSWindow, session: CaptureSession) {
        selectionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            guard let self, self.captureWindow === window,
                session.phase == .selecting
            else { return event }

            switch event.type {
            case .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                session.selection.current = self.viewPoint(for: event, in: window)
                if event.type == .leftMouseUp {
                    // Let the monitor callback return before it is removed.
                    DispatchQueue.main.async { self.confirmSelection(session: session) }
                    return nil
                }
                return event.type == .mouseMoved ? event : nil
            case .keyDown:
                if event.keyCode == 53 {  // Esc
                    DispatchQueue.main.async { self.closeCaptureOverlay() }
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func removeSelectionMonitor() {
        if let monitor = selectionMonitor {
            NSEvent.removeMonitor(monitor)
            selectionMonitor = nil
        }
    }

    /// Pointer position at overlay time, converted to top-left view points.
    private func initialSelectionPoint(on screen: NSScreen) -> CGPoint {
        let mouse = NSEvent.mouseLocation
        let localX = mouse.x - screen.frame.minX
        let localTopY = screen.frame.height - (mouse.y - screen.frame.minY)
        return CGPoint(
            x: min(max(0, localX), screen.frame.width),
            y: min(max(0, localTopY), screen.frame.height))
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
        guard session.phase == .selecting else { return }
        let rect = CaptureSelectionGeometry.normalizedRect(
            session.selection.start, session.selection.current, in: session.screen.frame.size)
        guard rect.width >= 4, rect.height >= 4 else { return }
        finishSelection(rect, session: session)
    }

    /// Crops the one frozen image and either saves it or switches the same
    /// overlay to the editor. No second window and no second screen capture.
    private func finishSelection(_ rect: CGRect, session: CaptureSession) {
        removeSelectionMonitor()

        let scaleX = CGFloat(session.fullImage.width) / session.screen.frame.width
        let scaleY = CGFloat(session.fullImage.height) / session.screen.frame.height
        let pixelRect = CGRect(
            x: rect.minX * scaleX,
            y: rect.minY * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        ).integral.intersection(
            CGRect(
                x: 0, y: 0,
                width: session.fullImage.width, height: session.fullImage.height))

        guard pixelRect.width >= 1, pixelRect.height >= 1,
            let cropped = session.fullImage.cropping(to: pixelRect)
        else {
            closeCaptureOverlay()
            return
        }

        play("Glass")

        guard session.editAfter else {
            let url = destinationURL(kind: "Screenshot", extension: "png")
            queue.async { [weak self] in
                self?.writePNG(cropped, to: url)
                DispatchQueue.main.async { self?.closeCaptureOverlay() }
            }
            return
        }

        session.pixelatedImage = CaptureAnnotationRenderer.pixelatedImage(cropped)
        session.blurredImage = CaptureAnnotationRenderer.blurredImage(cropped)
        session.croppedImage = cropped
        session.phase = .editing
        NSCursor.arrow.set()
    }

    private func saveEditedScreenshot(_ image: CGImage) {
        let url = destinationURL(kind: "Screenshot", extension: "png")
        writePNG(image, to: url)
        closeCaptureOverlay()
    }

    private func closeCaptureOverlay() {
        removeSelectionMonitor()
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
    private func copyToPasteboard(_ image: CGImage) {
        let representation = NSBitmapImageRep(cgImage: image)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            reportFailure("The edited screenshot could not be encoded for the clipboard.")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
        AppLogger.info("Capture: edited screenshot copied to the clipboard")
        play("Tink")
    }

    // MARK: - GIF

    private func finishGIF(frames: [CGImage], fps: Int) {
        defer {
            DispatchQueue.main.async { [weak self] in
                self?.isCapturing = false
                NSSound(named: NSSound.Name("Glass"))?.play()
            }
        }
        guard !frames.isEmpty else {
            reportFailure("No GIF frames could be captured.")
            return
        }

        let url = destinationURL(kind: "Recording", extension: "gif")
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.gif.identifier as CFString, frames.count, nil)
        else {
            reportFailure("The GIF encoder could not be created.")
            return
        }

        let loop: [CFString: Any] = [kCGImagePropertyGIFLoopCount: 0]
        CGImageDestinationSetProperties(
            destination, [kCGImagePropertyGIFDictionary: loop] as CFDictionary)

        let delay = 1.0 / Double(fps)
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ]
        ]
        for frame in frames {
            CGImageDestinationAddImage(destination, frame, frameProperties as CFDictionary)
        }

        guard CGImageDestinationFinalize(destination) else {
            reportFailure("The GIF could not be written to \(url.path).")
            return
        }
        AppLogger.info("Capture: GIF saved to \(url.path) (\(frames.count) frames)")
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

    private static func downscaled(_ image: CGImage, maxWidth: Double) -> CGImage {
        guard Double(image.width) > maxWidth else { return image }
        let scale = maxWidth / Double(image.width)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
