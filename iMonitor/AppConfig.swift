import Foundation

enum AppConfig {
    @UserDefaultsWrapper(key: "networkInterval", default: 2)
    static var networkInterval: Int

    @UserDefaultsWrapper(key: "systemInterval", default: 5)
    static var systemInterval: Int

    @UserDefaultsWrapper(key: "statusBarRefreshInterval", default: 2.0)
    static var statusBarRefreshInterval: Double

    /// Width in points of the stats slot in the menu bar. The drawn content
    /// (three bars + network text) is narrower, so a value wider than the
    /// content shows up as empty space before the next icon. Applied live, no
    /// restart needed.
    @UserDefaultsWrapper(key: "statusBarWidth", default: 56.0)
    static var statusBarWidth: Double

    /// Range the Settings stepper offers; the widest network text ("↑999M")
    /// plus the bars no longer fit below the minimum.
    static let minimumStatusBarWidth: Double = 52
    static let maximumStatusBarWidth: Double = 120

    /// Left-to-right order of the resource columns in the process list
    /// (see ProcessColumn). Written by the Settings row order controls;
    /// unknown values are ignored and missing ones appended, so the list
    /// always shows every resource.
    @UserDefaultsWrapper(
        key: "processColumnOrder",
        default: ProcessColumn.allCases.map(\.rawValue))
    static var processColumnOrder: [String]

    @UserDefaultsWrapper(key: "colorTheme", default: "default")
    static var colorTheme: String

    // MARK: - Menu bar hiding (Hidden Bar feature)
    // Ported from dwarvesf/hidden (MIT License, © Dwarves Foundation).

    /// Arrow + separator in the menu bar: move the `|` separator left of the
    /// icons you want hidden, then click the arrow to hide or show them.
    @UserDefaultsWrapper(key: "hideMenuBarEnabled", default: true)
    static var hideMenuBarEnabled: Bool

    /// Re-hide automatically after `hideAutoCollapseSeconds`.
    @UserDefaultsWrapper(key: "hideAutoCollapseEnabled", default: true)
    static var hideAutoCollapseEnabled: Bool

    @UserDefaultsWrapper(key: "hideAutoCollapseSeconds", default: 10.0)
    static var hideAutoCollapseSeconds: Double

    /// Peek at the hidden icons while the pointer rests on an EMPTY part of the
    /// menu bar (the arrow's hidden side, past the app's menus, on no icon);
    /// they hide again once the pointer leaves the bar. Read live by the hover
    /// monitor, so toggling needs no restart.
    @UserDefaultsWrapper(key: "hideHoverToExpandEnabled", default: false)
    static var hideHoverToExpandEnabled: Bool

    /// How long the pointer must rest there before the hidden icons appear.
    /// Never below `minimumHoverExpandSeconds`, so a pointer merely passing
    /// through on its way to an app menu or another icon never counts.
    @UserDefaultsWrapper(key: "hideHoverExpandSeconds", default: 0.5)
    static var hideHoverExpandSeconds: Double

    static let minimumHoverExpandSeconds: Double = 0.5

    // MARK: - Notch overflow

    /// The little dropdown that lists the menu-bar icons squeezed behind the
    /// camera notch (so they can still be opened).
    @UserDefaultsWrapper(key: "notchOverflowEnabled", default: true)
    static var notchOverflowEnabled: Bool

    /// The icon arrangement the user set by ⌘-dragging the notch-overflow
    /// popup's rows, so re-reading the live bar does not discard it:
    /// `{"hidden": [bundle id...], "visible": [...]}`, in display order within
    /// each array. Empty until the user arranges something.
    @UserDefaultsWrapper(key: "menuBarArrangement", default: [String: [String]]())
    static var menuBarArrangement: [String: [String]]

    /// Manual Hidden/Visible pins for menu-bar items, keyed by owning bundle.
    /// A pin wins over the arrow-position section, so the Settings list can
    /// configure an app without moving its icon; ⌘-dragging a row in the
    /// dropdown writes the same pin. macOS 27 hides per bundle, which is what
    /// makes the pin enforceable; the legacy engine ignores it.
    @UserDefaultsWrapper(key: "menuBarItemSectionOverrides", default: [String: Bool]())
    static var menuBarItemSectionOverrides: [String: Bool]

    // MARK: - Updates

    /// Automatically check for and install new releases in the background, so
    /// the user does not have to open the menu and click Check for Updates.
    @UserDefaultsWrapper(key: "autoUpdateEnabled", default: true)
    static var autoUpdateEnabled: Bool

    /// `timeIntervalSince1970` of the last automatic check. Throttles checks
    /// across restarts so rapid relaunches do not hammer GitHub.
    @UserDefaultsWrapper(key: "lastAutoUpdateCheck", default: 0.0)
    static var lastAutoUpdateCheck: Double

    // MARK: - Permission onboarding

    /// Whether the first-launch Accessibility walkthrough was dealt with -
    /// granted, postponed, or closed. Keeps it from reopening on every launch;
    /// the Settings row and the gear menu still cover a missing permission.
    @UserDefaultsWrapper(key: "permissionOnboardingCompleted", default: false)
    static var permissionOnboardingCompleted: Bool

    /// Whether this Mac granted Accessibility to iMonitor at least once. When a
    /// grant later stops applying (a rebuild without the signing certificate,
    /// or another copy), the help paths explain that stale-switch state instead
    /// of showing first-run setup instructions again.
    @UserDefaultsWrapper(key: "accessibilityGrantedOnce", default: false)
    static var accessibilityGrantedOnce: Bool

    // MARK: - Screen lock password

    /// Whether the first-use screen-lock password setup was completed - the user
    /// either chose a custom password or continued with the default. Keeps the
    /// setup editor from appearing before every lock.
    @UserDefaultsWrapper(key: "screenLockFirstUsePasswordSetupCompleted", default: false)
    static var screenLockFirstUsePasswordSetupCompleted: Bool

    // MARK: - Screen capture

    /// Legacy single capture folder. Kept as the fallback for both kinds, so
    /// a folder chosen before the per-kind split still applies.
    @UserDefaultsWrapper(key: "captureFolderPath", default: "")
    static var captureFolderPath: String

    /// Per-kind destination overrides. Empty falls back to captureFolderPath,
    /// which itself defaults to the user's Desktop.
    @UserDefaultsWrapper(key: "captureScreenshotFolderPath", default: "")
    static var captureScreenshotFolderPath: String

    @UserDefaultsWrapper(key: "captureRecordingFolderPath", default: "")
    static var captureRecordingFolderPath: String

    /// GIF recording length in seconds. Long enough to show a workflow without
    /// the user having to restart; the on-screen Stop button ends it earlier.
    @UserDefaultsWrapper(key: "captureGIFDuration", default: 15.0)
    static var captureGIFDuration: Double

    /// Show the OCR and blur-redaction actions on the screenshot selection
    /// toolbar instead of saving the selection immediately.
    @UserDefaultsWrapper(key: "captureEditBeforeSaving", default: true)
    static var captureEditBeforeSaving: Bool

    /// Detect personal information in GIF/MP4 recordings with Vision and
    /// black it out automatically. Per-recording regions can be added in the
    /// recording area selector.
    @UserDefaultsWrapper(key: "captureAutoPrivacyOCR", default: true)
    static var captureAutoPrivacyOCR: Bool

    static let captureGIFMinimumDuration: Double = 5
    static let captureGIFMaximumDuration: Double = 60

    /// MP4 maximum length in seconds; the recording can always be stopped
    /// early from the on-screen control.
    @UserDefaultsWrapper(key: "captureVideoDuration", default: 60.0)
    static var captureVideoDuration: Double

    static let captureVideoMinimumDuration: Double = 10
    static let captureVideoMaximumDuration: Double = 300

    /// GIF frames are downscaled to this width. Full Retina frames at 10 fps
    /// would make multi-megabyte files and take seconds to encode.
    static let captureGIFMaximumWidth: Double = 900

    /// MP4 frames are downscaled to this width; H.264 keeps 1600 px videos
    /// sharp enough for UI walkthroughs without recording 4K at 30 fps.
    static let captureVideoMaximumWidth: Double = 1600

    /// Posted after the settings pane changes any of the menu-bar options above.
    /// A notification rather than a setter, matching the mostly-static AppConfig.
    static let preferencesChangedNotification = Notification.Name("iMonitorPreferencesChanged")

    /// Call after changing the menu-bar options so live components re-read them.
    static func notifyPreferencesChanged(_ object: Any? = nil) {
        NotificationCenter.default.post(
            name: preferencesChangedNotification, object: object)
    }
}

@propertyWrapper
struct UserDefaultsWrapper<T> {
    let key: String
    let defaultValue: T

    init(key: String, default: T) {
        self.key = key
        self.defaultValue = `default`
    }

    var wrappedValue: T {
        get { UserDefaults.standard.object(forKey: key) as? T ?? defaultValue }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
