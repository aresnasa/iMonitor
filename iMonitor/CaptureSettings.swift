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
    /// Where captures go: the stored folder, or the user's Desktop.
    static var folderURL: URL {
        let stored = AppConfig.captureFolderPath
        if !stored.isEmpty {
            let expanded = (stored as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Folder path as shown in Settings, abbreviated with `~` where possible.
    static var folderDisplayPath: String {
        (folderURL.path as NSString).abbreviatingWithTildeInPath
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
