//
//  ScreenRecordingSession.swift
//  iMonitor
//
//  One screen recording, either an animated GIF or an H.264 MP4. Frames come
//  from the display *below* the recording HUD, so the red frame and stop panel
//  never appear in the output. GIF frames are kept in memory and encoded when
//  the recording stops; MP4 frames are appended to an AVAssetWriter in real
//  time, which keeps memory flat for longer recordings.
//

import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ScreenRecordingError: LocalizedError {
    case noFrames
    case cancelled
    case writer(String)
    case encode(String)

    var errorDescription: String? {
        switch self {
        case .noFrames:
            return "No frames were recorded."
        case .cancelled:
            return "Recording cancelled."
        case .writer(let message), .encode(let message):
            return message
        }
    }
}

final class ScreenRecordingSession {
    enum Format: Hashable, CaseIterable {
        case gif
        case mp4

        var label: String {
            switch self {
            case .gif: return "GIF"
            case .mp4: return "MP4"
            }
        }

        var fileExtension: String {
            switch self {
            case .gif: return "gif"
            case .mp4: return "mp4"
            }
        }
    }

    /// Called on the main queue exactly once, when the file is written or the
    /// recording fails.
    var onFinish: ((Result<URL, Error>) -> Void)?

    let format: Format
    private let display: CGDirectDisplayID
    private let windowID: CGWindowID
    private let pixelRegion: CGRect?
    private let manualPrivacyRegions: [CGRect]
    private let autoPrivacy: Bool
    private let fps: Int
    private let maxFrames: Int
    private let maxDuration: TimeInterval
    private let maxWidth: Double
    private let queue: DispatchQueue
    private let outputURL: URL
    private let indicator: RecordingIndicatorController

    private var timer: DispatchSourceTimer?
    private var gifDestination: CGImageDestination?
    private var gifFrameCount = 0
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var frameIndex = 0
    private var startedAt = Date()
    private var firstFrameElapsed: TimeInterval?
    private var lastFrameElapsed: TimeInterval = 0
    private var autoPrivacyRegions: [CGRect] = []
    private var didInitialPrivacyScan = false
    private var isPrivacyScanRunning = false
    private var lastPrivacyScanElapsed: TimeInterval = -1
    private let privacyQueue = DispatchQueue(
        label: "com.aresnasa.iMonitor.privacy", qos: .utility)
    private let stopLock = NSLock()
    private var stopRequested = false
    private var didFinish = false

    init(
        format: Format, display: CGDirectDisplayID, windowID: CGWindowID,
        pixelRegion: CGRect?, manualPrivacyRegions: [CGRect], autoPrivacy: Bool,
        fps: Int, maxFrames: Int, maxDuration: TimeInterval,
        maxWidth: Double, queue: DispatchQueue, outputURL: URL,
        indicator: RecordingIndicatorController
    ) {
        self.format = format
        self.display = display
        self.windowID = windowID
        self.pixelRegion = pixelRegion
        self.manualPrivacyRegions = manualPrivacyRegions
        self.autoPrivacy = autoPrivacy
        self.fps = fps
        self.maxFrames = maxFrames
        self.maxDuration = maxDuration
        self.maxWidth = maxWidth
        self.queue = queue
        self.outputURL = outputURL
        self.indicator = indicator
    }

    func start() {
        guard !shouldStop else {
            finish()
            return
        }
        startedAt = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now(),
            repeating: .milliseconds(Int(1000.0 / Double(fps))),
            leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    /// The stop button / shortcut sets this; the capture loop notices at once:
    /// the timer is cancelled and the queued finish runs after any in-flight
    /// frame capture instead of waiting for the next tick.
    func requestStop() {
        stopLock.lock()
        let alreadyStopping = stopRequested
        stopRequested = true
        stopLock.unlock()
        guard !alreadyStopping else { return }
        queue.async { [weak self] in self?.finish() }
    }

    // MARK: - Capture loop

    private var shouldStop: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopRequested
    }

    private func tick() {
        let elapsed = Date().timeIntervalSince(startedAt)
        if shouldStop || elapsed >= maxDuration || frameIndex >= maxFrames {
            finish()
            return
        }

        guard
            let image = IMDisplayCreateImageBelowWindow(display, windowID)
                ?? IMDisplayCreateImage(display)
        else {
            // A transient capture failure should not abort the recording.
            frameIndex += 1
            return
        }

        // Keep only the selected area; a full-screen selection keeps the whole
        // image (the crop is the display bounds).
        let source: CGImage
        if let pixelRegion,
            let cropped = image.cropping(
                to: pixelRegion.integral.intersection(
                    CGRect(x: 0, y: 0, width: image.width, height: image.height)))
        {
            source = cropped
        } else {
            source = image
        }

        let frameElapsed = Date().timeIntervalSince(startedAt)
        refreshPrivacyRegionsIfNeeded(source: source, elapsed: frameElapsed)
        let privacyRegions = manualPrivacyRegions + autoPrivacyRegions
        let redacted = PrivacyRedactor.redacted(source, regions: privacyRegions)
        let output = Self.downscaled(
            redacted, maxWidth: maxWidth, evenDimensions: format == .mp4)
        do {
            switch format {
            case .gif:
                // The capture loop can run slower than the nominal frame rate
                // (4K capture + scaling); use the real interval as the frame
                // delay so playback matches the wall clock.
                let delay: Double
                if lastFrameElapsed <= 0 {
                    delay = 1.0 / Double(fps)
                } else {
                    delay = min(
                        1.0, max(1.0 / 60.0, frameElapsed - lastFrameElapsed))
                }
                try appendGIFFrame(output, delay: delay)
            case .mp4:
                if firstFrameElapsed == nil { firstFrameElapsed = frameElapsed }
                try appendVideoFrame(
                    output,
                    at: frameElapsed - (firstFrameElapsed ?? frameElapsed))
            }
        } catch {
            finish(error: error)
            return
        }

        lastFrameElapsed = frameElapsed
        frameIndex += 1
        if Date().timeIntervalSince(startedAt) >= maxDuration { finish() }
    }

    // MARK: - Finishing

    private func finish(error: Error? = nil) {
        guard !didFinish else { return }
        didFinish = true
        timer?.cancel()
        timer = nil

        DispatchQueue.main.async { [indicator] in indicator.hide() }

        if let error {
            writer?.cancelWriting()
            removeOutputFile()
            report(.failure(error))
            return
        }

        // A quick stop before the first frame is a cancellation, not a capture
        // failure; don't leave an empty file or show an error alert.
        let hasFrames =
            format == .gif ? gifFrameCount > 0 : writer != nil
        guard hasFrames else {
            removeOutputFile()
            report(
                .failure(shouldStop ? ScreenRecordingError.cancelled : .noFrames))
            return
        }

        switch format {
        case .gif:
            finishGIF()
        case .mp4:
            finishMP4()
        }
    }

    private func removeOutputFile() {
        try? FileManager.default.removeItem(at: outputURL)
    }

    private func report(_ result: Result<URL, Error>) {
        DispatchQueue.main.async { [weak self] in
            self?.onFinish?(result)
        }
    }

    private func finishGIF() {
        guard gifFrameCount > 0, let destination = gifDestination else {
            report(.failure(ScreenRecordingError.noFrames))
            return
        }
        guard CGImageDestinationFinalize(destination) else {
            removeOutputFile()
            report(
                .failure(
                    ScreenRecordingError.encode(
                        "The GIF could not be written to \(outputURL.path).")))
            return
        }
        report(.success(outputURL))
    }

    /// Writes GIF frames as they arrive instead of keeping every frame in
    /// memory, so the longer default length cannot balloon RAM. `delay` is the
    /// real time since the previous frame, keeping playback at wall-clock speed.
    private func appendGIFFrame(_ image: CGImage, delay: Double) throws {
        if gifDestination == nil {
            guard
                let destination = CGImageDestinationCreateWithURL(
                    outputURL as CFURL, UTType.gif.identifier as CFString,
                    maxFrames, nil)
            else {
                throw ScreenRecordingError.encode("The GIF encoder could not be created.")
            }
            let loop: [CFString: Any] = [kCGImagePropertyGIFLoopCount: 0]
            CGImageDestinationSetProperties(
                destination, [kCGImagePropertyGIFDictionary: loop] as CFDictionary)
            gifDestination = destination
        }
        guard let destination = gifDestination else {
            throw ScreenRecordingError.encode("The GIF encoder is not ready.")
        }
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ]
        ]
        CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
        gifFrameCount += 1
    }

    private func finishMP4() {
        guard let writer, let videoInput else {
            report(.failure(ScreenRecordingError.noFrames))
            return
        }
        let url = outputURL
        videoInput.markAsFinished()
        writer.finishWriting { [weak self] in
            guard let self else { return }
            if writer.status == .completed {
                self.report(.success(url))
            } else {
                self.removeOutputFile()
                self.report(
                    .failure(
                        ScreenRecordingError.writer(
                            writer.error?.localizedDescription
                                ?? "The MP4 could not be written to \(url.path).")))
            }
        }
    }

    // MARK: - Privacy

    /// The first frame is scanned synchronously so the opening frames of the
    /// recording are already redacted; later scans run on their own queue and
    /// replace the auto-detected boxes as the content changes.
    private func refreshPrivacyRegionsIfNeeded(source: CGImage, elapsed: TimeInterval) {
        guard autoPrivacy else { return }

        if !didInitialPrivacyScan {
            didInitialPrivacyScan = true
            autoPrivacyRegions = detectPrivacyRegions(in: source)
            return
        }

        guard !isPrivacyScanRunning, elapsed - lastPrivacyScanElapsed >= 0.75 else {
            return
        }
        isPrivacyScanRunning = true
        lastPrivacyScanElapsed = elapsed

        let ocrImage = Self.downscaled(
            source, maxWidth: 1000, evenDimensions: false)
        let scaleX = CGFloat(source.width) / CGFloat(ocrImage.width)
        let scaleY = CGFloat(source.height) / CGFloat(ocrImage.height)
        privacyQueue.async { [weak self] in
            guard let self else { return }
            let regions = PrivacyDetector.sensitiveRegions(in: ocrImage).map {
                CGRect(
                    x: $0.minX * scaleX, y: $0.minY * scaleY,
                    width: $0.width * scaleX, height: $0.height * scaleY)
            }
            self.queue.async {
                self.autoPrivacyRegions = regions
                self.isPrivacyScanRunning = false
            }
        }
    }

    private func detectPrivacyRegions(in source: CGImage) -> [CGRect] {
        let ocrImage = Self.downscaled(
            source, maxWidth: 1000, evenDimensions: false)
        let scaleX = CGFloat(source.width) / CGFloat(ocrImage.width)
        let scaleY = CGFloat(source.height) / CGFloat(ocrImage.height)
        return PrivacyDetector.sensitiveRegions(in: ocrImage).map {
            CGRect(
                x: $0.minX * scaleX, y: $0.minY * scaleY,
                width: $0.width * scaleX, height: $0.height * scaleY)
        }
    }

    // MARK: - MP4 writer

    private func appendVideoFrame(_ image: CGImage, at seconds: TimeInterval) throws {
        if writer == nil {
            try setUpWriter(width: image.width, height: image.height)
        }
        guard let input = videoInput, let adaptor,
            let pool = adaptor.pixelBufferPool
        else {
            throw ScreenRecordingError.writer("The video encoder is not ready.")
        }
        // Real-time capture: if the encoder is briefly busy, skip the frame
        // rather than blocking the timer.
        guard input.isReadyForMoreMediaData else { return }

        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
            let pixelBuffer = buffer
        else {
            throw ScreenRecordingError.writer("A video frame buffer could not be created.")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(pixelBuffer),
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else {
            throw ScreenRecordingError.writer("A video frame could not be drawn.")
        }
        context.interpolationQuality = .high
        context.draw(
            image,
            in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
            throw ScreenRecordingError.writer(
                writer?.error?.localizedDescription
                    ?? "A video frame could not be appended.")
        }
    }

    private func setUpWriter(width: Int, height: Int) throws {
        let outputWidth = max(2, width - (width % 2))
        let outputHeight = max(2, height - (height % 2))
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outputWidth,
            AVVideoHeightKey: outputHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outputWidth,
                kCVPixelBufferHeightKey as String: outputHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        guard writer.canAdd(input) else {
            throw ScreenRecordingError.writer("The MP4 encoder rejected the video input.")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw ScreenRecordingError.writer(
                writer.error?.localizedDescription
                    ?? "The MP4 encoder could not start.")
        }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.videoInput = input
        self.adaptor = adaptor
    }

    // MARK: - Frames

    /// Scales a captured frame for the output. H.264 requires even dimensions,
    /// so MP4 frames are trimmed by one pixel when needed.
    private static func downscaled(
        _ image: CGImage, maxWidth: Double, evenDimensions: Bool
    ) -> CGImage {
        var scale = 1.0
        if Double(image.width) > maxWidth {
            scale = maxWidth / Double(image.width)
        }
        var width = max(1, Int((Double(image.width) * scale).rounded()))
        var height = max(1, Int((Double(image.height) * scale).rounded()))
        if evenDimensions {
            width = max(2, width - (width % 2))
            height = max(2, height - (height % 2))
        }
        if width == image.width, height == image.height { return image }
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
