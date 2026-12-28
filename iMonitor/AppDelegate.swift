import Cocoa
import ServiceManagement
import SwiftUI

@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate {

    /// Shared instance. `@NSApplicationMain` wires `NSApp.delegate` to this
    /// instance on launch; this convenience lets SwiftUI views reach the
    /// update flow without walking `NSApp.delegate` casts.
    static var shared: AppDelegate {
        NSApp.delegate as! AppDelegate
    }

    var statusBarItem: NSStatusItem!
    var statusBarIcon: StatusBarIconView!
    var panel: NSPanel!
    var contentView: ContentView!
    var network: Network!
    // Hidden Bar feature (ported from dwarvesf/hidden): the arrow/separator pair
    // that hides menu-bar icons, and the menu-bar items dropdown (popped from
    // the main icon - double-click or the menu entry - so it owns no status
    // item and can be toggled live).
    var hiddenBarController: HiddenBarController?
    var menuBarOverflowController: NotchOverflowController?
    // First-launch Accessibility walkthrough. Non-nil only while its window is
    // open; set up on demand and dropped when the user is done.
    private var permissionOnboardingController: PermissionOnboardingController?
    private var didSetupMenuBarFeatures = false
    let updateManager = UpdateManager()
    private var autoUpdateTimer: Timer?
    /// Background self-update cadence: a 30-minute tick polls whether a
    /// check is due, and an actual GitHub check runs at most every 6 hours
    /// (persisted across restarts). The short tick means checks deferred
    /// while the screen is locked happen soon after unlock.
    private static let autoUpdateTickInterval: TimeInterval = 30 * 60
    private static let autoUpdateInterval: TimeInterval = 6 * 60 * 60
    private static let autoUpdateLaunchDelay: TimeInterval = 15
    // Screen lock: covers every display and blocks keyboard/mouse input without
    // asking macOS to lock the session. The input tap exists only while locked.
    let screenLockController = ScreenLockController.shared
    // PNG / animated GIF / editable SVG captures of the display under the
    // pointer, driven by the global shortcuts below.
    let captureController = ScreenCaptureController()
    @ObservedObject var globalModel = SharedStore.globalModel
    @ObservedObject var systemDataModel = SharedStore.systemDataModel
    @ObservedObject var statusDataModel = SharedStore.statusDataModel
    private var refreshTimer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var mouseGlobalMonitor: Any?
    private var mouseLocalMonitor: Any?
    private var mouseExitWorkItem: DispatchWorkItem?
    // Set while the panel was opened without the mouse on it (from a menu-bar
    // menu): the leave-to-close rule waits until the user has moved into the
    // panel once, so it is not yanked away before they can reach it.
    private var panelAwaitingMouseCustody = false
    /// The dedicated settings window, kept alive between opens so its frame
    /// autosave and the SwiftUI state survive closing it.
    private var settingsWindow: NSWindow?

    /// Default size for the first run; afterwards the panel frame is autosaved
    /// under `panelFrameAutosaveName`, size and position both.
    private static let defaultPanelSize = NSSize(width: 580, height: 460)
    /// Content floor: narrower and the fixed CPU/MEM/GPU/network/disk columns
    /// run out of room and their labels start stacking letters vertically.
    private static let minimumPanelSize = NSSize(width: 560, height: 260)
    /// Upper bound for the content, user-resized or restored. A remembered frame
    /// can be corrupt (a resize that ran past the screen, a display that is
    /// gone); restoring it unchecked leaves the settings section - the content's
    /// top - below the screen.
    private static let maximumPanelSize = NSSize(width: 2400, height: 2400)
    private static let panelFrameAutosaveName = "iMonitorMainPanel"

    static func quit() {
        AppLogger.info("iMonitor quitting")
        NSApplication.shared.terminate(self)
    }

    /// Quit and reopen the app bundle. Used after a fresh Screen Recording
    /// grant, where macOS may not apply the permission to the running process.
    func relaunch() {
        let appPath = Bundle.main.bundlePath
        let quoted = "'" + appPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "sleep 1; open \(quoted)"]
        task.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        task.standardError = FileHandle(forWritingAtPath: "/dev/null")
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            AppDelegate.quit()
        }
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        AppLogger.installCrashHandlers()

        // Register as login item (auto-launch at startup)
        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status != .enabled {
                try? SMAppService.mainApp.register()
            }
        } else {
            SMLoginItemSetEnabled("com.aresnasa.iMonitor" as CFString, true)
        }

        self.contentView = ContentView()
        self.network = SharedStore.network
        CaptureSettings.migrateDurationDefaultsIfNeeded()

        // Width: bars(4*3+2*2=16) + gap(4) + fixed net text column(~31) plus
        // a little padding. Configurable in Settings › Menu Bar Icon, because
        // an overly wide slot reads as a gap before the next menu-bar icon.
        let statusBarWidth = Self.clampedStatusBarWidth
        self.statusBarItem = NSStatusBar.system.statusItem(withLength: statusBarWidth)
        // The stats icon is half of iMonitor's entire UI, so it gets the same
        // permanence as the chevron and the Hidden Bar arrow: an autosave name
        // gives macOS's menu-bar management (System Settings › Control Center)
        // a stable identity instead of the positional "Item-0", and forcing
        // visibility at every launch self-heals an accidental ⌘-drag removal or
        // Control Center toggle.
        self.statusBarItem.autosaveName = "imonitor_stats"
        self.statusBarItem.isVisible = true

        if let button = self.statusBarItem.button {
            button.action = #selector(togglePanel(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            self.statusBarIcon = StatusBarIconView()
            statusBarIcon.frame = NSRect(
                x: 0, y: 0, width: statusBarWidth, height: NSStatusBar.system.thickness)
            statusBarIcon.autoresizingMask = [.width, .height]

            button.subviews.forEach { $0.removeFromSuperview() }
            button.addSubview(statusBarIcon)
        }

        self.network.startListenNetwork()
        updateStatusBar()
        // A grant that is already in place is remembered before the features
        // start, so a later missing grant can be explained as "another
        // build/copy holds it" instead of looking like a first run.
        AccessibilityPermission.rememberGrantIfTrusted()
        startMenuBarFeaturesIfPossible()
        syncMenuBarOverflowController()
        // The dropdown owns no status item, so its on/off toggle can apply
        // live: keep the controller in step with the settings flag. The stats
        // item's width also re-applies live.
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferencesChanged),
            name: AppConfig.preferencesChangedNotification, object: nil)

        refreshTimer = Timer.scheduledTimer(
            withTimeInterval: AppConfig.statusBarRefreshInterval, repeats: true
        ) { [weak self] _ in
            self?.updateStatusBar()
            // The Hidden Bar arrow must stay on the bar: macOS's menu-bar
            // management can remove it mid-session, and only the app can put it
            // back. Cheap when it is still there (one boolean check).
            self?.hiddenBarController?.ensureArrowVisible()
        }

        restartAutoUpdateSchedule()

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.handleScreenLockShortcut(event) == true { return }
            if self?.handleCaptureShortcut(event) == true { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .shift] && event.charactersIgnoringModifiers == "m" {
                DispatchQueue.main.async { self?.togglePanel(self) }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // The Settings shortcut recorder owns every key while it is
            // capturing a chord, including the panel-toggle shortcut.
            if ShortcutRecorder.isAnyRecording { return event }
            if self?.handleScreenLockShortcut(event) == true { return nil }
            if self?.handleCaptureShortcut(event) == true { return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .shift] && event.charactersIgnoringModifiers == "m" {
                self?.togglePanel(self)
                return nil
            }
            return event
        }
    }

    /// Fired after the user comes back from System Settings (usually to grant
    /// Accessibility). Broadcasts so the menu-bar components re-read the permission.
    func applicationDidBecomeActive(_ notification: Notification) {
        NotificationCenter.default.post(
            name: AccessibilityPermission.mayHaveChangedNotification, object: nil)
        NotificationCenter.default.post(
            name: ScreenCapturePermission.mayHaveChangedNotification, object: nil)
        AccessibilityPermission.rememberGrantIfTrusted()
        // The first launch holds the menu-bar features back until Accessibility
        // is granted; the user comes back from System Settings with it granted,
        // so start them now.
        if !didSetupMenuBarFeatures, AccessibilityPermission.isGranted {
            setupHiddenBarFeatures()
        }
    }

    // MARK: - Hidden Bar features (ported from dwarvesf/hidden)

    /// Open System Settings straight to the Accessibility list. Used by the
    /// Hidden Bar context menu.
    func openAccessibilitySettingsPane() {
        AccessibilityPermission.openSystemSettings()
    }

    /// Start the menu-bar features as soon as Accessibility is available, and
    /// show the first-install walkthrough until both permissions are granted
    /// (or the user postponed it).
    private func startMenuBarFeaturesIfPossible() {
        let completed = AppConfig.permissionOnboardingCompleted
        if AccessibilityPermission.isGranted || completed {
            setupHiddenBarFeatures()
        }
        let allGranted =
            AccessibilityPermission.isGranted && ScreenCapturePermission.isGranted
        if allGranted || completed {
            return
        }
        presentPermissionOnboarding()
    }

    /// The walkthrough that points at System Settings › Privacy & Security ›
    /// Accessibility. Also offered from the gear menu, so a setup postponed
    /// with "Not Now" can be resumed later.
    func presentPermissionOnboarding() {
        if permissionOnboardingController == nil {
            let controller = PermissionOnboardingController()
            controller.onGranted = { [weak self] in
                self?.setupHiddenBarFeatures()
            }
            controller.onFinished = { [weak self] in
                self?.permissionOnboardingController = nil
                self?.setupHiddenBarFeatures()
            }
            permissionOnboardingController = controller
        }
        permissionOnboardingController?.present()
    }

    /// Keep the menu-bar items dropdown in step with its settings toggle.
    private func setupHiddenBarFeatures() {
        guard !didSetupMenuBarFeatures else { return }
        didSetupMenuBarFeatures = true
        AppLogger.info(
            "HiddenBar: launch flags hideMenuBar=\(AppConfig.hideMenuBarEnabled) "
                + "notchOverflow=\(AppConfig.notchOverflowEnabled) hasNotch=\(NotchOverflowController.hasNotch)"
        )
        if AppConfig.hideMenuBarEnabled {
            hiddenBarController = HiddenBarController()
        }
    }

    /// Keep the menu-bar items dropdown in step with its settings toggle.
    /// Unlike the arrow/separator, the dropdown owns no status item - it pops
    /// from the main icon on double-click or via the gear menu - so it can
    /// appear and disappear live, without a restart.
    private func syncMenuBarOverflowController() {
        if AppConfig.notchOverflowEnabled {
            guard menuBarOverflowController == nil else { return }
            let controller = NotchOverflowController()
            // The popup's Hidden/Visible split follows the Hidden Bar's arrow,
            // the same boundary its engine uses. nil when that feature is off:
            // the notch boundary stands in.
            controller.hiddenBoundary = { [weak self] in
                self?.hiddenBarController?.hiddenBoundaryX
            }
            // Native hiding is per app, so the popup must group the rows the
            // same way; otherwise one icon of a multi-icon app could read
            // "hidden" while the collapsed bar keeps it visible.
            controller.hidesByBundle = { [weak self] in
                self?.hiddenBarController?.hidesMenuBarItemsPerBundle ?? false
            }
            // Rearrangement drags borrow the Hidden Bar engine: icons are
            // only ⌘-draggable while the bar is expanded.
            controller.prepareForRearrangement = { [weak self] completion in
                guard let hiddenBar = self?.hiddenBarController else {
                    completion(false)
                    return
                }
                hiddenBar.temporarilyExpandForRearrangement(completion: completion)
            }
            controller.collapseAfterRearrangement = { [weak self] expanded in
                self?.hiddenBarController?.restoreAfterRearrangement(expanded: expanded)
            }
            menuBarOverflowController = controller
        } else {
            menuBarOverflowController = nil
        }
    }

    @objc private func preferencesChanged() {
        applyStatusBarWidth()
        syncMenuBarOverflowController()
        restartAutoUpdateSchedule()
    }

    /// Settings-selected width of the stats slot, kept inside the range the
    /// stepper offers (a stored value can be stale or hand-edited).
    private static var clampedStatusBarWidth: CGFloat {
        CGFloat(
            min(
                max(AppConfig.statusBarWidth, AppConfig.minimumStatusBarWidth),
                AppConfig.maximumStatusBarWidth))
    }

    /// Apply the width to the live item; the icon view fills the button, so
    /// it resizes with it and its content stays centered.
    private func applyStatusBarWidth() {
        guard let statusBarItem, let statusBarIcon else { return }
        let width = Self.clampedStatusBarWidth
        statusBarItem.length = width
        statusBarIcon.frame.size.width = width
        statusBarIcon.needsDisplay = true
    }

    /// Whether any of this app's windows is on screen. The auto-collapse timer
    /// defers while one is, so the menu bar does not reshuffle mid-task.
    var containerIsVisible: Bool {
        return panel?.isVisible ?? false
    }

    // Read by the Settings menu-bar items list, which uses the same boundary
    // and hiding granularity as the dropdown.
    var menuBarHiddenBoundaryX: CGFloat? {
        return hiddenBarController?.hiddenBoundaryX
    }

    var menuBarHidesItemsPerBundle: Bool {
        return hiddenBarController?.hidesMenuBarItemsPerBundle ?? false
    }

    /// Open the dedicated settings window (menu-bar menu, panel gear menu and
    /// ⌘, all route here). The panel itself no longer embeds the settings.
    func showSettingsFromMenuBar() {
        openSettingsWindow()
    }

    func openSettingsWindow() {
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingView(rootView: SettingsView())
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = []
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "iMonitor Settings"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.contentView = hosting
        if !window.setFrameUsingName("iMonitorSettingsWindow") {
            window.center()
        }
        window.setFrameAutosaveName("iMonitorSettingsWindow")
        settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Prompt to relaunch after a setting that only applies at launch changed.
    static func presentRestartPrompt() {
        let alert = NSAlert()
        alert.messageText = "Restart iMonitor"
        alert.informativeText = "This menu-bar change needs a restart to take effect."
        alert.addButton(withTitle: "Restart Now")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            quit()
        }
    }

    private func updateStatusBar() {
        guard let icon = statusBarIcon else { return }

        let themeColors = SharedStore.themeModel.colors
        icon.usedColor = themeColors.used.nsColor
        icon.overloadedColor = themeColors.overloaded.nsColor
        icon.freeColor = themeColors.free.nsColor

        icon.cpuUsage = systemDataModel.cpuUsage
        icon.memoryUsage =
            systemDataModel.memoryTotal > 0
            ? Double(systemDataModel.memoryUsed) / Double(systemDataModel.memoryTotal) : 0
        icon.gpuUsage = systemDataModel.gpuUsage
        icon.totalInBytes = statusDataModel.totalInBytes
        icon.totalOutBytes = statusDataModel.totalOutBytes

        let cpuPct = Int(round(systemDataModel.cpuUsage * 100))
        let memPct =
            systemDataModel.memoryTotal > 0
            ? Int(
                round(
                    Double(systemDataModel.memoryUsed) / Double(systemDataModel.memoryTotal) * 100))
            : 0
        let gpuPct = Int(round(systemDataModel.gpuUsage * 100))
        let memUsed = formatBytes(Int(systemDataModel.memoryUsed))
        let memTotal = formatBytes(Int(systemDataModel.memoryTotal))
        let upStr = formatBytes(statusDataModel.totalOutBytes) + "/s"
        let dnStr = formatBytes(statusDataModel.totalInBytes) + "/s"
        let diskReadStr = formatBytes(Int(systemDataModel.diskReadBytesPerSec.rounded())) + "/s"
        let diskWriteStr = formatBytes(Int(systemDataModel.diskWriteBytesPerSec.rounded())) + "/s"

        statusBarItem.button?.toolTip = """
            CPU: \(cpuPct)%
            Memory: \(memUsed)/\(memTotal) (\(memPct)%)
            GPU: \(gpuPct)%
            Disk Read: \(diskReadStr)
            Disk Write: \(diskWriteStr)
            ↑ Upload: \(upStr)
            ↓ Download: \(dnStr)
            """
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes <= 0 { return "0K" }
        let kb = Double(bytes) / 1024
        if kb < 1000 { return String(format: "%.0fK", kb) }
        let mb = kb / 1024
        if mb < 1000 { return String(format: "%.1fM", mb) }
        let gb = mb / 1024
        return String(format: "%.1fG", gb)
    }

    @objc func togglePanel(_ sender: AnyObject?) {
        // Right-click on the status bar item opens the gear menu instead of
        // toggling the panel. `sendAction(on: [.leftMouseUp, .rightMouseUp])`
        // is set on the button, so we inspect the current event type.
        if NSApp.currentEvent?.type == .rightMouseUp {
            showStatusBarMenu()
            return
        }

        // Double-click opens the menu-bar items dropdown instead of the panel.
        // The first click of the pair toggled the panel already; close it so
        // the list replaces it rather than stacking.
        if let event = NSApp.currentEvent, event.type == .leftMouseUp,
            event.clickCount > 1
        {
            if panel?.isVisible == true {
                closePanel()
            }
            showMenuBarItemsDropdown()
            return
        }

        updateStatusBar()

        if let panel = panel, panel.isVisible {
            closePanel()
            return
        }

        presentPanel()
    }

    /// The open half of the status-item click: activate, build and show the
    /// panel. Deliberately inspects no events, so menu actions can present it
    /// no matter which (possibly stale) event is current.
    private func presentPanel(autoHidesOnMouseLeave: Bool = true) {
        panelAwaitingMouseCustody = !autoHidesOnMouseLeave

        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        globalModel.viewShowing = true

        if panel == nil {
            // Resizable, so the process list can be widened past the fixed
            // minimum every row needs; the frame (size *and* position) is
            // autosaved, so the user's sizing survives the next launch.
            let hostingView = NSHostingView(rootView: contentView.withGlobalEnvironmentObjects())
            // The panel's size belongs to the user (and to the frame autosave):
            // without this, showing the settings section lets the hosting view's
            // fitting size grow the window (measured: 419 -> 3349 points tall,
            // most of the panel below the screen).
            if #available(macOS 13.0, *) {
                hostingView.sizingOptions = []
            }
            hostingView.frame.size = NSSize(
                width: Self.defaultPanelSize.width, height: Self.defaultPanelSize.height)

            let panel = NSPanel(
                contentRect: NSRect(origin: .zero, size: Self.defaultPanelSize),
                styleMask: [.titled, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.contentView = hostingView
            panel.title = "iMonitor"
            panel.isReleasedWhenClosed = false
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.delegate = self
            // Narrower than this and the fixed metrics lose their slots; a
            // height floor keeps the title bar, overview and a few rows
            // visible whatever is loaded.
            panel.contentMinSize = Self.minimumPanelSize
            panel.contentMaxSize = Self.maximumPanelSize
            // Anchor at the top-right under the menu bar on the first run;
            // afterwards the autosave restores the frame the user sized,
            // however it is now.
            if !panel.setFrameUsingName(Self.panelFrameAutosaveName) {
                positionPanelTopRight(panel)
            } else {
                Self.correctPanelFrame(of: panel)
            }
            panel.setFrameAutosaveName(Self.panelFrameAutosaveName)
            // Persist the corrected frame right away: AppKit would otherwise
            // keep the broken one until the panel next moves or resizes.
            panel.saveFrame(usingName: Self.panelFrameAutosaveName)
            self.panel = panel
        }

        // A panel that grew past the screen (a stale autosave, a display change,
        // a content-driven resize) would put the settings section at its top
        // below the screen; clamp it every time it is shown.
        Self.correctPanelFrame(of: panel)
        panel.orderFrontRegardless()
        panel.makeKey()
        startMouseMonitoring()
    }

    private func closePanel() {
        stopMouseMonitoring()
        panel.orderOut(self)
        globalModel.viewShowing = false
        panelAwaitingMouseCustody = false
    }

    /// Build and pop up the status-bar context menu (gear menu).
    /// Shown on right-click of the status item. The exact same menu the
    /// Hidden Bar arrow/separator shows (see makeConfigurationMenu).
    private func showStatusBarMenu() {
        let menu = makeConfigurationMenu()
        if let button = statusBarItem.button {
            // Pop up below the status item. `popUp(positioning:at:in:)` expects
            // a view; the button itself is a valid coordinate space. We place
            // the menu just below the button's bottom edge.
            let loc = NSPoint(x: 0, y: button.bounds.maxY + 4)
            menu.popUp(positioning: nil, at: loc, in: button)
        }
    }

    // MARK: - Shared menu-bar menu

    /// The one configuration menu, shared by every entry point: the main
    /// icon's gear menu and the Hidden Bar arrow/separator context menu are
    /// the same definition, and every action is handled here, so the entries
    /// cannot drift and configuration stays reachable from whichever icon the
    /// user can reach. (The gear menu used to lack Settings and the Auto
    /// Collapse toggle - chevron-only before, so they vanished whenever the
    /// chevron was hidden behind the notch or removed via Control Center -
    /// and the Hidden Bar menu lacked the update check.)
    func makeConfigurationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Screen lock. Shown here and on the Hidden Bar arrow's menu; the
        // configured shortcut is also handled globally by the key monitors, so
        // it works while another app is frontmost.
        let shortcut = ScreenLockShortcut.current
        let lockTitle =
            shortcut.menuKeyEquivalent.isEmpty
            ? "Lock Screen (\(shortcut.displayString))" : "Lock Screen"
        let lockItem = NSMenuItem(
            title: lockTitle,
            action: #selector(lockScreenFromMenu(_:)),
            keyEquivalent: shortcut.menuKeyEquivalent)
        if !shortcut.menuKeyEquivalent.isEmpty {
            lockItem.keyEquivalentModifierMask = shortcut.modifiers
        }
        lockItem.target = self
        menu.addItem(lockItem)

        // Screen capture: PNG, animated GIF, editable SVG and H.264 MP4. The
        // shortcuts are also handled globally by the key monitors, so they work
        // while another app is frontmost.
        let captureItem = NSMenuItem(title: "Capture", action: nil, keyEquivalent: "")
        let captureMenu = NSMenu()
        captureMenu.autoenablesItems = false
        addCaptureMenuItem(
            to: captureMenu, title: "Screenshot",
            shortcut: CaptureShortcut.screenshot.current,
            action: #selector(captureScreenshotFromMenu(_:)))
        addCaptureMenuItem(
            to: captureMenu,
            title: captureController.isRecordingGIF ? "Stop Recording" : "Record GIF",
            shortcut: CaptureShortcut.gif.current,
            action: #selector(recordGIFFromMenu(_:)))
        addCaptureMenuItem(
            to: captureMenu,
            title: captureController.isRecordingMP4 ? "Stop Recording" : "Record MP4",
            shortcut: CaptureShortcut.mp4.current,
            action: #selector(recordMP4FromMenu(_:)))
        addCaptureMenuItem(
            to: captureMenu, title: "Screenshot as SVG",
            shortcut: CaptureShortcut.svg.current,
            action: #selector(captureSVGFromMenu(_:)))
        captureMenu.addItem(NSMenuItem.separator())
        let openScreenshotsItem = NSMenuItem(
            title: "Open Screenshots Folder",
            action: #selector(openCapturesFolderFromMenu(_:)), keyEquivalent: "")
        openScreenshotsItem.target = self
        captureMenu.addItem(openScreenshotsItem)
        let openRecordingsItem = NSMenuItem(
            title: "Open Recordings & SVG Folder",
            action: #selector(openRecordingFolderFromMenu(_:)), keyEquivalent: "")
        openRecordingsItem.target = self
        captureMenu.addItem(openRecordingsItem)
        let screenRecordingItem = NSMenuItem(
            title: "iMonitor Screen Recording Permission\u{2026}",
            action: #selector(openScreenRecordingSettingsFromMenu(_:)), keyEquivalent: "")
        screenRecordingItem.target = self
        captureMenu.addItem(screenRecordingItem)
        captureItem.submenu = captureMenu
        menu.addItem(captureItem)

        menu.addItem(NSMenuItem.separator())

        // Check for Updates…
        let updateTitle: String
        if updateManager.isUpdating {
            updateTitle = "Updating iMonitor…"
        } else if updateManager.isChecking {
            updateTitle = "Checking for Updates…"
        } else {
            updateTitle = "Check for Updates…"
        }
        let updateItem = NSMenuItem(
            title: updateTitle,
            action: #selector(performUpdateFromMenu(_:)),
            keyEquivalent: "")
        updateItem.target = self
        updateItem.isEnabled = !updateManager.isBusy
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        var hasBarSection = false

        // Menu-bar dropdown: lists the icons (hidden ones included) and
        // activates them. Offered whenever the dropdown feature is enabled -
        // it pops from this icon (double-click works too), and doubles as a
        // backdoor when the hidden-bar arrow was removed via Control Center.
        if AppConfig.notchOverflowEnabled, menuBarOverflowController != nil {
            let overflowItem = NSMenuItem(
                title: "Show Menu-bar Items\u{2026}",
                action: #selector(showNotchItemsFromMenu(_:)),
                keyEquivalent: "")
            overflowItem.target = self
            menu.addItem(overflowItem)
            hasBarSection = true
        }

        // Collapsed bar: full expansion. A click on the arrow does the same,
        // but this menu is also the main icon's gear menu - the way in when
        // the arrow sits behind the notch or was removed via Control Center.
        if let controller = hiddenBarController, controller.isCollapsed {
            let expandItem = NSMenuItem(
                title: "Expand Menu Bar",
                action: #selector(expandMenuBarFromMenu(_:)),
                keyEquivalent: "")
            expandItem.target = self
            menu.addItem(expandItem)
            hasBarSection = true
        }

        // Auto Collapse flips the Hidden Bar's own timer, so the item only
        // exists while that feature is running. A setting, so a checkmark
        // shows its state, like any macOS menu toggle.
        if hiddenBarController != nil {
            let autoCollapseItem = NSMenuItem(
                title: "Auto Collapse",
                action: #selector(toggleAutoCollapseFromMenu(_:)),
                keyEquivalent: "")
            autoCollapseItem.target = self
            autoCollapseItem.state = AppConfig.hideAutoCollapseEnabled ? .on : .off
            if #available(macOS 26.0, *) {
                // macOS 26+ menus reserve the leading checkmark column only
                // while some item shows a state image: unchecked, the toggle
                // would leave every title flush against the edge, and checking
                // it would shift them all sideways. An invisible checkmark
                // keeps the column - the usual menu indentation - in both states.
                autoCollapseItem.offStateImage = Self.uncheckedStatePlaceholder()
            }
            menu.addItem(autoCollapseItem)
            hasBarSection = true
        }

        if hasBarSection {
            menu.addItem(NSMenuItem.separator())
        }

        // Settings… opens the panel with the settings section showing.
        let settingsItem = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettingsFromMenu(_:)),
            keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // One walkthrough for both TCC grants: Accessibility (menu-bar
        // features) and Screen Recording (screenshots/recordings). The stale
        // grant case keeps its targeted title because it needs the special
        // remove-the-old-entry guidance.
        let staleGrant =
            AppConfig.accessibilityGrantedOnce && !AccessibilityPermission.isGranted
        let permissionsItem = NSMenuItem(
            title: staleGrant
                ? "Fix Accessibility Permission\u{2026}"
                : "Permissions Setup\u{2026}",
            action: #selector(showPermissionSetupFromMenu(_:)),
            keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: "Quit iMonitor",
            action: #selector(quitFromMenu(_:)),
            keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    /// A transparent stand-in for the menu checkmark, at the size the system
    /// draws it: the "checkmark" symbol at the menu font's size, small scale,
    /// semibold (13×11 pt at the default size, measured on macOS 27). The
    /// default onStateImage cannot be measured instead - it reports 18×17 and
    /// is scaled down when drawn, while a custom image is drawn as-is.
    private static func uncheckedStatePlaceholder() -> NSImage {
        let configuration = NSImage.SymbolConfiguration(
            pointSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .semibold, scale: .small)
        let size =
            NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)?.size ?? NSSize(width: 13, height: 11)
        return NSImage(size: size, flipped: false) { _ in true }
    }

    @objc private func performUpdateFromMenu(_ sender: AnyObject?) {
        performUpdate()
    }

    /// Adds one capture entry with the recorded shortcut's key equivalent, so
    /// the menu documents the global chord. Non-character keys (arrows, F-keys)
    /// cannot be menu key equivalents and are shown in the title instead.
    private func addCaptureMenuItem(
        to menu: NSMenu, title: String, shortcut: GlobalShortcut, action: Selector
    ) {
        let displayTitle =
            shortcut.menuKeyEquivalent.isEmpty
            ? "\(title) (\(shortcut.displayString))" : title
        let item = NSMenuItem(
            title: displayTitle, action: action, keyEquivalent: shortcut.menuKeyEquivalent)
        if !shortcut.menuKeyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = shortcut.modifiers
        }
        item.target = self
        menu.addItem(item)
    }

    @objc private func captureScreenshotFromMenu(_ sender: AnyObject?) {
        captureFromMenu(.screenshot)
    }

    @objc private func recordGIFFromMenu(_ sender: AnyObject?) {
        captureFromMenu(.gif)
    }

    @objc private func recordMP4FromMenu(_ sender: AnyObject?) {
        captureFromMenu(.mp4)
    }

    @objc private func captureSVGFromMenu(_ sender: AnyObject?) {
        captureFromMenu(.svg)
    }

    @objc private func openCapturesFolderFromMenu(_ sender: AnyObject?) {
        // Menu actions run inside the menu's tracking loop; opening another app
        // from here can be ignored, so let the loop unwind first.
        DispatchQueue.main.async {
            try? FileManager.default.createDirectory(
                at: CaptureSettings.screenshotFolderURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(CaptureSettings.screenshotFolderURL)
        }
    }

    @objc private func openRecordingFolderFromMenu(_ sender: AnyObject?) {
        DispatchQueue.main.async {
            try? FileManager.default.createDirectory(
                at: CaptureSettings.recordingFolderURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(CaptureSettings.recordingFolderURL)
        }
    }

    @objc private func openScreenRecordingSettingsFromMenu(_ sender: AnyObject?) {
        // Same tracking-loop delay as above, plus activation: the status menu
        // comes from a nonactivating accessory app, and macOS 27's Settings
        // deep link is only handled for the frontmost app. When the permission
        // is missing, ask first so macOS shows its own Screen Recording prompt.
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if !ScreenCapturePermission.isGranted {
                _ = ScreenCapturePermission.request()
            }
            AppLogger.info("Capture: opening Screen Recording settings")
            ScreenCapturePermission.openSystemSettings()
        }
    }

    /// Menu-triggered captures wait for the tracking loop to unwind and for the
    /// panel to close, so the menu/panel do not appear in the image. Also used
    /// by the panel's own gear menu (SwiftUI) below.
    func captureFromMenu(_ kind: CaptureKind) {
        if panel?.isVisible == true {
            closePanel()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            switch kind {
            case .screenshot:
                self.captureController.captureScreenshot()
            case .gif:
                self.captureController.recordGIF()
            case .mp4:
                self.captureController.recordMP4()
            case .svg:
                self.captureController.captureSVG()
            }
        }
    }

    @objc private func lockScreenFromMenu(_ sender: AnyObject?) {
        // Let the menu's tracking loop unwind before an app-level cover appears.
        DispatchQueue.main.async { [weak self] in
            self?.screenLockController.lock()
        }
    }

    /// The configured lock shortcut (default ⌃⌥⌘L) starts the screen lock.
    /// While locked it is consumed but does not unlock: the lock-screen password
    /// is the only way out.
    private func handleScreenLockShortcut(_ event: NSEvent) -> Bool {
        // While the Settings recorder is capturing a new chord, let the event
        // reach its local monitor instead of treating it as a lock request.
        if ShortcutRecorder.isAnyRecording { return false }
        guard ScreenLockShortcut.current.matches(event) else { return false }

        if screenLockController.isLocked {
            return true
        }

        DispatchQueue.main.async { [weak self] in
            self?.screenLockController.lock()
        }
        return true
    }

    /// The configured capture shortcuts (default ⌃⌥⌘S / ⌃⌥⌘G / ⌃⌥⌘V / ⌃⌥⌘R).
    /// The lock's HID tap already swallows keys while locked, but the guard keeps
    /// the intent explicit if a tap ever fails to install.
    private func handleCaptureShortcut(_ event: NSEvent) -> Bool {
        if ShortcutRecorder.isAnyRecording { return false }
        guard !screenLockController.isLocked else { return false }

        let action: (() -> Void)?
        if CaptureShortcut.screenshot.current.matches(event) {
            action = { [weak self] in self?.captureController.captureScreenshot() }
        } else if CaptureShortcut.gif.current.matches(event) {
            action = { [weak self] in self?.captureController.recordGIF() }
        } else if CaptureShortcut.mp4.current.matches(event) {
            action = { [weak self] in self?.captureController.recordMP4() }
        } else if CaptureShortcut.svg.current.matches(event) {
            action = { [weak self] in self?.captureController.captureSVG() }
        } else {
            action = nil
        }

        guard let action else { return false }
        DispatchQueue.main.async(execute: action)
        return true
    }

    @objc private func showNotchItemsFromMenu(_ sender: AnyObject?) {
        // This action runs while the gear menu's tracking loop is still
        // unwinding. Present the dropdown after it has closed, or the status
        // item's pop-up can be swallowed by the menu that sent the action.
        DispatchQueue.main.async { [weak self] in
            self?.showMenuBarItemsDropdown()
        }
    }

    /// The menu-bar items dropdown, popped from the main icon. Shared by the
    /// gear menu's entry and the status item's double-click. Safe to call from
    /// that button's own action: the list is only shown after an async
    /// snapshot (see NotchOverflowController.showOverflowMenu).
    func showMenuBarItemsDropdown() {
        AppLogger.info("Panel: showing the menu-bar items dropdown")
        guard let controller = menuBarOverflowController else { return }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        controller.showOverflowMenu(near: statusBarItem)
    }

    @objc private func showPermissionSetupFromMenu(_ sender: AnyObject?) {
        if AppConfig.accessibilityGrantedOnce, !AccessibilityPermission.isGranted {
            // The old grant no longer applies to this build; the alert walks
            // through removing the stale entries and re-adding this copy.
            AccessibilityPermission.presentHelp()
        } else {
            presentPermissionOnboarding()
        }
    }

    @objc private func quitFromMenu(_ sender: AnyObject?) {
        AppDelegate.quit()
    }

    @objc private func openSettingsFromMenu(_ sender: AnyObject?) {
        // Menu actions fire while the menu's tracking loop is still unwinding
        // (the gear menu itself pops from inside togglePanel's right-click
        // branch); activating the app and making the panel key in that state
        // does not stick. Let the loop unwind first.
        DispatchQueue.main.async { [weak self] in
            self?.showSettingsFromMenuBar()
        }
    }

    @objc private func openAccessibilityPaneFromMenu(_ sender: AnyObject?) {
        openAccessibilitySettingsPane()
    }

    @objc private func toggleAutoCollapseFromMenu(_ sender: AnyObject?) {
        hiddenBarController?.toggleAutoHide()
    }

    @objc private func expandMenuBarFromMenu(_ sender: AnyObject?) {
        hiddenBarController?.expandMenuBar()
    }

    /// Manual "Check for Updates…": checks GitHub for a newer release and
    /// installs it from the GitHub DMG by default. Any failure falls back to
    /// Homebrew when this install is managed by the cask.
    func performUpdate() {
        guard !updateManager.isBusy else { return }
        isUpdateProgressDismissed = false

        updateManager.checkForUpdate { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let release):
                guard let release = release else {
                    self.presentAlert(
                        title: "You're up to date",
                        message:
                            "iMonitor v\(self.updateManager.currentVersion) is the latest version.",
                        buttons: ["OK"])
                    return
                }
                AppLogger.info("Manual update: GitHub download for v\(release.version)")
                self.startUpdate(method: .github, release: release, automatic: false)
            case .failure(let error):
                if self.updateManager.canUpdateViaBrew {
                    AppLogger.warn(
                        "GitHub update check failed (\(error.localizedDescription)); falling back to Homebrew"
                    )
                    self.startUpdate(method: .homebrew, release: nil, automatic: false)
                } else {
                    self.presentUpdateCheckFailure(error)
                }
            }
        }
    }

    // MARK: - Automatic self-update

    /// (Re)arm the background self-update timer. Called at launch and after
    /// the Settings toggle changes.
    func restartAutoUpdateSchedule() {
        autoUpdateTimer?.invalidate()
        autoUpdateTimer = nil
        guard AppConfig.autoUpdateEnabled else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoUpdateLaunchDelay) {
            [weak self] in
            self?.autoUpdateCheckIfDue()
        }

        let timer = Timer(timeInterval: Self.autoUpdateTickInterval, repeats: true) {
            [weak self] _ in
            self?.autoUpdateCheckIfDue()
        }
        RunLoop.main.add(timer, forMode: .common)
        autoUpdateTimer = timer
    }

    /// Throttled background check: silently installs a newer release via the
    /// GitHub DMG, falling back to Homebrew if GitHub fails or is unreachable.
    private func autoUpdateCheckIfDue() {
        guard AppConfig.autoUpdateEnabled, !updateManager.isBusy,
            !screenLockController.isLocked
        else { return }
        let now = Date().timeIntervalSince1970
        if AppConfig.lastAutoUpdateCheck > 0,
            now - AppConfig.lastAutoUpdateCheck < Self.autoUpdateInterval
        {
            return
        }
        AppConfig.lastAutoUpdateCheck = now

        updateManager.checkForUpdate { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let release):
                guard let release = release else { return }
                AppLogger.info("Auto-update: downloading v\(release.version) from GitHub")
                self.isUpdateProgressDismissed = false
                self.startUpdate(method: .github, release: release, automatic: true)
            case .failure(let error):
                AppLogger.warn(
                    "Auto-update check failed (\(error.localizedDescription))")
                if self.updateManager.canUpdateViaBrew {
                    self.isUpdateProgressDismissed = false
                    self.startUpdate(method: .homebrew, release: nil, automatic: true)
                }
            }
        }
    }

    // MARK: - Update UI helpers

    private var updatingAlert: NSAlert?
    private var updatingProgressBar: NSProgressIndicator?
    private var updatingProgressLabel: NSTextField?
    /// Set when the user hides the progress alert during an update. Later
    /// stage messages must not pop it back up (one click is enough), while the
    /// update itself keeps running and relaunches when done.
    private var isUpdateProgressDismissed = false

    private func presentUpdateCheckFailure(_ error: UpdateManager.UpdateError) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unable to check for updates"
        alert.informativeText = error.errorDescription ?? "Unknown error."
        alert.addButton(withTitle: "Open Releases Page")
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(UpdateManager.releasesPageURL)
        }
    }

    private func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    private func startUpdate(
        method: UpdateManager.UpdateMethod,
        release: UpdateManager.ReleaseInfo?,
        automatic: Bool
    ) {
        updateManager.performUpdate(
            method: method,
            release: release,
            onProgress: { [weak self] message in
                guard let self = self else { return }
                // Automatic updates stay silent unless the user is looking at
                // the panel; manual updates always show progress.
                if !automatic || (self.panel?.isVisible ?? false) {
                    self.presentUpdatingSheet(message: message)
                }
            },
            onDownloadProgress: { [weak self] fraction in
                self?.updateDownloadProgress(fraction)
            },
            onComplete: { [weak self] result in
                guard let self = self else { return }
                self.dismissUpdatingSheet()
                switch result {
                case .success:
                    AppLogger.info(
                        "Update via \(method == .github ? "GitHub" : "Homebrew") finished")
                case .failure(let error):
                    switch method {
                    case .github:
                        if self.updateManager.canUpdateViaBrew {
                            AppLogger.warn(
                                "GitHub update failed (\(error.localizedDescription)); falling back to Homebrew"
                            )
                            self.startUpdate(
                                method: .homebrew, release: release, automatic: automatic)
                        } else if automatic {
                            AppLogger.error(
                                "Auto-update failed: \(error.localizedDescription)")
                        } else {
                            self.presentUpdateFailure(error, triedHomebrew: false)
                        }
                    case .homebrew:
                        if automatic {
                            AppLogger.error(
                                "Auto-update Homebrew fallback failed: \(error.localizedDescription)"
                            )
                        } else {
                            self.presentUpdateFailure(error, triedHomebrew: true)
                        }
                    }
                }
            }
        )
    }

    private func presentUpdatingSheet(message: String) {
        // Once hidden for this update attempt, stay hidden: the update keeps
        // running in the background and relaunches automatically.
        guard !isUpdateProgressDismissed else { return }
        if let alert = updatingAlert {
            alert.informativeText = message
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Updating iMonitor…"
        alert.informativeText = message + "\nThe app will relaunch automatically when done."
        let (accessory, bar, label) = makeUpdatingAccessoryView()
        alert.accessoryView = accessory
        updatingProgressBar = bar
        updatingProgressLabel = label
        alert.addButton(withTitle: "Hide")
        // Non-blocking: don't use runModal here, or the main queue could stop
        // draining and the update completion would never dismiss the alert.
        // The button only hides the alert; the update keeps running.
        alert.buttons.first?.action = #selector(dismissUpdatingAlertFromButton(_:))
        alert.buttons.first?.target = self
        // Size the accessory view before either presentation style; without
        // this, beginSheetModal shows the alert with no visible accessory.
        alert.layout()
        updatingAlert = alert
        if let panel = panel, panel.isVisible {
            alert.beginSheetModal(for: panel) { _ in }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            alert.window.center()
            alert.window.makeKeyAndOrderFront(nil)
        }
        if bar.isIndeterminate {
            bar.startAnimation(nil)
        }
    }

    /// Determinate download bar plus a percentage label. Starts indeterminate
    /// so non-download stages (Homebrew, verification, install) still show
    /// activity; the first progress callback switches it to a fill bar.
    private func makeUpdatingAccessoryView() -> (NSView, NSProgressIndicator, NSTextField) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 20))
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 2, width: 288, height: 16))
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = 0
        bar.isIndeterminate = true
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 296, y: 2, width: 44, height: 16)
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.alignment = .right
        label.textColor = .secondaryLabelColor
        container.addSubview(bar)
        container.addSubview(label)
        return (container, bar, label)
    }

    /// Update the download progress bar/label (main thread).
    private func updateDownloadProgress(_ fraction: Double) {
        guard let bar = updatingProgressBar else { return }
        let clamped = min(max(fraction, 0), 1)
        if bar.isIndeterminate {
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
        }
        bar.doubleValue = clamped
        updatingProgressLabel?.stringValue = "\(Int((clamped * 100).rounded()))%"
    }

    @objc private func dismissUpdatingAlertFromButton(_ sender: AnyObject?) {
        isUpdateProgressDismissed = true
        dismissUpdatingSheet()
    }

    private func dismissUpdatingSheet() {
        updatingProgressBar?.stopAnimation(nil)
        updatingProgressBar = nil
        updatingProgressLabel = nil
        guard let alert = updatingAlert else { return }
        updatingAlert = nil
        if let panel = panel, panel.attachedSheet === alert.window {
            panel.endSheet(alert.window)
        } else {
            alert.window.orderOut(nil)
        }
    }

    private func presentUpdateFailure(_ error: UpdateManager.UpdateError, triedHomebrew: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Update failed"
        alert.informativeText = error.errorDescription ?? "Unknown error."
        if triedHomebrew {
            alert.addButton(withTitle: "Open in Terminal")
            alert.addButton(withTitle: "Open Releases Page")
            alert.addButton(withTitle: "OK")
            switch runModal(alert) {
            case .alertFirstButtonReturn:
                openTerminalForManualUpdate()
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(UpdateManager.releasesPageURL)
            default:
                break
            }
        } else {
            alert.addButton(withTitle: "Open Releases Page")
            alert.addButton(withTitle: "OK")
            if runModal(alert) == .alertFirstButtonReturn {
                NSWorkspace.shared.open(UpdateManager.releasesPageURL)
            }
        }
    }

    /// Open Terminal with a pre-typed update command so the user can run it manually.
    private func openTerminalForManualUpdate() {
        let script = "brew update && brew upgrade --cask imonitor"
        let appleScript = """
            tell application \"Terminal\"
                activate
                do script \"\(script)\"
            end tell
            """
        if let script = NSAppleScript(source: appleScript) {
            var error: NSDictionary?
            script.executeAndReturnError(&error)
        }
    }

    private func presentAlert(title: String, message: String, buttons: [String]) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func startMouseMonitoring() {
        stopMouseMonitoring()

        mouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        ]) { [weak self] _ in
            self?.handleMouseCheck()
        }
        mouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        ]) { [weak self] event in
            self?.handleMouseCheck()
            return event
        }
    }

    private func stopMouseMonitoring() {
        if let monitor = mouseGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseGlobalMonitor = nil
        }
        if let monitor = mouseLocalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseLocalMonitor = nil
        }
        mouseExitWorkItem?.cancel()
        mouseExitWorkItem = nil
    }

    private func handleMouseCheck() {
        guard let panel = panel, panel.isVisible else {
            stopMouseMonitoring()
            return
        }

        // Mid-resize the pointer sits on (or just past) the window's edge, and
        // its coordinates trail the frame as the drag moves it: the leave-to-
        // close check below would read "outside" and shut the panel the user
        // is resizing.
        if panel.inLiveResize { return }

        let mouseLoc = NSEvent.mouseLocation
        let panelFrame = panel.frame

        // Check if mouse is over the status bar button
        if let button = statusBarItem.button {
            let buttonFrame =
                button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
            if buttonFrame.contains(mouseLoc) { return }
        }

        if panelFrame.contains(mouseLoc) {
            // Mouse is inside the panel — cancel any pending close; from now
            // on the normal leave-to-close applies.
            panelAwaitingMouseCustody = false
            mouseExitWorkItem?.cancel()
            mouseExitWorkItem = nil
        } else if panelAwaitingMouseCustody {
            // The panel was opened from a menu while the mouse was elsewhere;
            // keep it until the user has reached it once (or closes it via the
            // status item).
            return
        } else {
            // Mouse is outside — schedule close with a small delay to avoid flicker
            if mouseExitWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    if let panel = self.panel, panel.isVisible {
                        let loc = NSEvent.mouseLocation
                        if !panel.frame.contains(loc) {
                            // Check status bar button too
                            if let button = self.statusBarItem.button {
                                let btnFrame =
                                    button.window?.convertToScreen(
                                        button.convert(button.bounds, to: nil)) ?? .zero
                                if btnFrame.contains(loc) { return }
                            }
                            self.closePanel()
                        }
                    }
                }
                mouseExitWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
            }
        }
    }

    private func positionPanelTopRight(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let screenRect = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: screenRect.maxX - 440, y: screenRect.maxY - 10))
    }

    /// A restored frame can be stale or broken: clamp it into the screen it
    /// belongs to and to the allowed size, so the panel - and the settings
    /// section at its top - stays reachable.
    private static func correctPanelFrame(of panel: NSPanel) {
        let current = panel.frame
        let screen =
            NSScreen.screens.first { $0.visibleFrame.intersects(current) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let chrome = current.height - panel.contentRect(forFrameRect: current).height
        var content = panel.contentRect(forFrameRect: current).size
        content.width = min(max(content.width, minimumPanelSize.width), maximumPanelSize.width)
        content.height = min(max(content.height, minimumPanelSize.height), maximumPanelSize.height)
        content.width = min(content.width, visible.width)
        content.height = min(
            content.height, max(visible.height - chrome, minimumPanelSize.height))
        var frame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        // Keep the remembered top-left corner where it still fits.
        frame.origin.x = current.minX
        frame.origin.y = current.maxY - frame.height
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        guard frame != current else { return }
        AppLogger.info("Panel: correcting the remembered frame \(current) to \(frame)")
        panel.setFrame(frame, display: false)
    }

    func applicationWillResignActive(_ aNotification: Notification) {
        self.globalModel.viewShowing = false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Release the event tap if the app goes away while the screen lock is
        // up. No focus/cursor restoration: the app is quitting.
        screenLockController.unlock(restoreUserContext: false)
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        globalModel.viewShowing = false
    }
}
