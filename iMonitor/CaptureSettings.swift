//
//  CaptureSettings.swift
//  iMonitor
//
//  Shortcuts, destination folder and recording limits for screen capture.
//

import Cocoa

enum CaptureShortcut {
    /// ⌃⌥⌘S — still PNG.
    static let screenshot = StoredShortcut(
        prefix: "captureShortcutScreenshot",
        default: GlobalShortcut(
            keyCode: 1,
            modifiers: [.control, .option, .command],
            keyLabel: "S",
            menuKeyEquivalent: "s"))

    /// ⌃⌥⌘G — animated GIF.
    static let gif = StoredShortcut(
        prefix: "captureShortcutGIF",
        default: GlobalShortcut(
            keyCode: 5,
            modifiers: [.control, .option, .command],
            keyLabel: "G",
            menuKeyEquivalent: "g"))

    /// ⌃⌥⌘V — editable SVG.
    static let svg = StoredShortcut(
        prefix: "captureShortcutSVG",
        default: GlobalShortcut(
            keyCode: 9,
            modifiers: [.control, .option, .command],
            keyLabel: "V",
            menuKeyEquivalent: "v"))

    /// ⌃⌥⌘R — H.264 MP4 video.
    static let mp4 = StoredShortcut(
        prefix: "captureShortcutMP4",
        default: GlobalShortcut(
            keyCode: 15,
            modifiers: [.control, .option, .command],
            keyLabel: "R",
            menuKeyEquivalent: "r"))
}

enum CaptureSettings {
    /// Where edited/immediate screenshots go.
    static var screenshotFolderURL: URL {
        resolvedFolderURL(AppConfig.captureScreenshotFolderPath)
    }

    /// Where GIF recordings and SVG exports go.
    static var recordingFolderURL: URL {
        resolvedFolderURL(AppConfig.captureRecordingFolderPath)
    }

    static var screenshotFolderDisplayPath: String {
        (screenshotFolderURL.path as NSString).abbreviatingWithTildeInPath
    }

    static var recordingFolderDisplayPath: String {
        (recordingFolderURL.path as NSString).abbreviatingWithTildeInPath
    }

    /// An override wins; otherwise the legacy single folder; otherwise the
    /// user's Desktop. A path that cannot be created or written falls back to
    /// the Desktop with a log entry instead of losing the capture.
    private static func resolvedFolderURL(_ override: String) -> URL {
        let stored = override.isEmpty ? AppConfig.captureFolderPath : override
        let desktop = desktopURL
        guard !stored.isEmpty else { return desktop }

        let expanded = (stored as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            AppLogger.warn(
                "Capture: cannot create \(url.path) (\(error.localizedDescription)); "
                    + "using the Desktop")
            return desktop
        }
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            AppLogger.warn("Capture: \(url.path) is not writable; using the Desktop")
            return desktop
        }
        return url
    }

    private static var desktopURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Recorded GIF length, clamped to the range the Settings stepper offers.
    static var gifDuration: TimeInterval {
        min(
            max(AppConfig.captureGIFDuration, AppConfig.captureGIFMinimumDuration),
            AppConfig.captureGIFMaximumDuration)
    }

    /// MP4 maximum length; the on-screen Stop button usually ends it sooner.
    static var videoDuration: TimeInterval {
        min(
            max(AppConfig.captureVideoDuration, AppConfig.captureVideoMinimumDuration),
            AppConfig.captureVideoMaximumDuration)
    }

    static let gifFramesPerSecond = 10
    static let videoFramesPerSecond = 30

    // MARK: - Folder state for Settings

    static var isScreenshotFolderCustom: Bool {
        !AppConfig.captureScreenshotFolderPath.isEmpty
    }

    static var isRecordingFolderCustom: Bool {
        !AppConfig.captureRecordingFolderPath.isEmpty
    }

    static func resetScreenshotFolder() {
        AppConfig.captureScreenshotFolderPath = ""
    }

    static func resetRecordingFolder() {
        AppConfig.captureRecordingFolderPath = ""
    }

    /// The old default (5 s) felt too short on the first recordings. Bump it
    /// once for users who never chose a length; an explicit later choice wins.
    static func migrateDurationDefaultsIfNeeded() {
        let key = "captureDurationDefaultsMigrated"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        if AppConfig.captureGIFDuration == 5.0 {
            AppConfig.captureGIFDuration = 15.0
        }
        UserDefaults.standard.set(true, forKey: key)
    }
}

/// What a menu-triggered capture should produce.
enum CaptureKind {
    case screenshot
    case gif
    case svg
    case mp4
}
