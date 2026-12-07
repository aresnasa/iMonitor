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
    /// user's Desktop.
    private static func resolvedFolderURL(_ override: String) -> URL {
        let stored = override.isEmpty ? AppConfig.captureFolderPath : override
        if !stored.isEmpty {
            let expanded = (stored as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Recorded GIF length, clamped to the range the Settings stepper offers.
    static var gifDuration: TimeInterval {
        min(
            max(AppConfig.captureGIFDuration, AppConfig.captureGIFMinimumDuration),
            AppConfig.captureGIFMaximumDuration)
    }

    static let gifFramesPerSecond = 10
}

/// What a menu-triggered capture should produce.
enum CaptureKind {
    case screenshot
    case gif
    case svg
}
