import Cocoa
import Foundation

/// Manages self-update for the running app.
///
/// Two update methods are supported:
///
/// 1. **Homebrew** — used when the app was installed via the Homebrew cask
///    (`brew list --cask` has a Caskroom receipt) and `brew` is reachable.
///    Runs `brew update && brew upgrade --cask imonitor` on a background queue.
/// 2. **GitHub download** — used for every other install (DMG copied to
///    `/Applications`, a local build, etc.). Downloads the DMG asset of the
///    latest GitHub Release, verifies it, mounts it, atomically replaces the
///    installed `iMonitor.app`, re-applies the cask post-install fixups
///    (quarantine / signature check), and relaunches.
///
/// `checkForUpdate` asks the GitHub Releases API for the latest release and
/// compares its tag against `CFBundleShortVersionString`.
///
/// Designed to be UI-agnostic: the caller drives presentation. A single
/// `UpdateManager` instance must not be reused for concurrent updates —
/// `isBusy` guards against that.
final class UpdateManager {

    // MARK: - Types

    enum UpdateMethod: Equatable {
        case homebrew
        case github
    }

    enum UpdateError: LocalizedError {
        case notInstalledViaBrew
        case brewNotFound
        case brewCommandFailed(output: String)
        case network(String)
        case invalidResponse
        case noDownloadableAsset
        case downloadFailed(String)
        case installFailed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalledViaBrew:
                return """
                    iMonitor was not installed via Homebrew, so it cannot be \
                    updated with `brew upgrade`.
                    """
            case .brewNotFound:
                return "Homebrew (`brew`) was not found on this system."
            case .brewCommandFailed(let output):
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return "Homebrew update failed:\n\(trimmed)"
            case .network(let message):
                return "Could not check for updates:\n\(message)"
            case .invalidResponse:
                return "GitHub returned an unexpected response while checking for updates."
            case .noDownloadableAsset:
                return "The latest GitHub release does not contain a downloadable DMG."
            case .downloadFailed(let message):
                return "Download failed:\n\(message)"
            case .installFailed(let message):
                return "Installation failed:\n\(message)"
            }
        }
    }

    /// Details of the newest GitHub release.
    struct ReleaseInfo {
        /// Normalized version, without a leading `v` (e.g. `0.5.32`).
        let version: String
        /// Raw git tag (e.g. `v0.5.32`).
        let tag: String
        let htmlURL: URL?
        let dmgURL: URL
        let dmgName: String
        /// Asset size from the GitHub API, used as a fallback when the
        /// download response lacks a Content-Length.
        let dmgSize: Int64?
    }

    // MARK: - Constants

    static let repoOwner = "aresnasa"
    static let repoName = "iMonitor"

    /// Path to the app bundle as installed by the Homebrew Cask.
    static let installedAppPath = "/Applications/iMonitor.app"

    /// Cask name — must match `Casks/imonitor.rb` in the homebrew-tap repo.
    static let caskName = "imonitor"

    static let releasesPageURL = URL(
        string: "https://github.com/\(repoOwner)/\(repoName)/releases")!
    private static let latestReleaseURL = URL(
        string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!

    // MARK: - State

    /// Whether an update is currently in progress.
    private(set) var isUpdating: Bool = false

    /// Whether a version check request is in flight.
    private(set) var isChecking: Bool = false

    /// True while either a check or an update is running. UI should disable
    /// the trigger button while this is true.
    var isBusy: Bool { isUpdating || isChecking }

    /// Version of the running app.
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// True when the Homebrew update method is available for this install.
    var canUpdateViaBrew: Bool {
        Self.isInstalledViaBrew && Self.resolveBrewPath() != nil
    }

    // MARK: - Install detection

    /// Resolved absolute path to `brew`, or nil if not found.
    /// Prefers `/opt/homebrew/bin/brew` (Apple Silicon), then `/usr/local/bin/brew`
    /// (Intel), then a `which` lookup as a last resort.
    private static func resolveBrewPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/brew",
            "/usr/local/bin/brew",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        // Fall back to `which brew` — honours the user's shell PATH.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        task.arguments = ["brew"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return nil
        }
        guard task.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let resolved = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolved = resolved, !resolved.isEmpty,
            FileManager.default.isExecutableFile(atPath: resolved)
        else {
            return nil
        }
        return resolved
    }

    /// True if the running app appears to be the Homebrew Cask install.
    ///
    /// Checks the Caskroom receipt rather than just the bundle path: a
    /// manually-installed copy in `/Applications/iMonitor.app` is not managed
    /// by Homebrew and `brew upgrade` would not replace the running app.
    private static var isInstalledViaBrew: Bool {
        let fm = FileManager.default
        var prefixes: [String] = []
        if let brewPath = resolveBrewPath() {
            // Standard layout: <prefix>/bin/brew -> <prefix>
            let prefix = URL(fileURLWithPath: brewPath)
                .deletingLastPathComponent().deletingLastPathComponent().path
            prefixes.append(prefix)
        }
        prefixes.append(contentsOf: ["/opt/homebrew", "/usr/local"])
        for prefix in prefixes {
            if fm.fileExists(atPath: "\(prefix)/Caskroom/\(caskName)") {
                return true
            }
        }
        return false
    }

    // MARK: - Checking for updates

    /// Ask the GitHub Releases API for the latest release and compare it with
    /// the running app's version.
    ///
    /// The request is hard-bounded by short timeouts plus a watchdog, and the
    /// completion is guaranteed to fire exactly once on the main thread, even
    /// on a black-holed network — so the caller's busy state can never stick.
    ///
    /// - Parameter completion: Always called on the main thread with `nil`
    ///   when the app is already up to date, or `ReleaseInfo` when a newer
    ///   version exists.
    func checkForUpdate(completion: @escaping (Result<ReleaseInfo?, UpdateError>) -> Void) {
        guard !isBusy else { return }
        isChecking = true
        let current = currentVersion
        let gate = CompletionGate()

        let finish: (Result<ReleaseInfo?, UpdateError>) -> Void = { [weak self] result in
            guard gate.claim() else { return }
            DispatchQueue.main.async {
                self?.isChecking = false
                completion(result)
            }
        }

        var request = URLRequest(url: Self.latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("iMonitor/\(current)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)

        let task = session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            if let error = error {
                finish(.failure(.network(error.localizedDescription)))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                finish(.failure(.invalidResponse))
                return
            }
            guard http.statusCode == 200 else {
                var detail = "GitHub API returned HTTP \(http.statusCode)."
                if let data = data, let message = Self.apiErrorMessage(from: data) {
                    detail += " \(message)"
                }
                finish(.failure(.network(detail)))
                return
            }
            guard let data = data else {
                finish(.failure(.invalidResponse))
                return
            }
            do {
                let payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
                let version = Self.normalizedVersion(payload.tag_name)
                guard let asset = Self.pickDMGAsset(from: payload.assets, version: version),
                    let dmgURL = URL(string: asset.browser_download_url)
                else {
                    finish(.failure(.noDownloadableAsset))
                    return
                }
                let info = ReleaseInfo(
                    version: version,
                    tag: payload.tag_name,
                    htmlURL: payload.html_url.flatMap(URL.init(string:)),
                    dmgURL: dmgURL,
                    dmgName: asset.name,
                    dmgSize: asset.size
                )
                if Self.compareVersions(version, current) == .orderedDescending {
                    finish(.success(info))
                } else {
                    finish(.success(nil))
                }
            } catch {
                finish(.failure(.invalidResponse))
            }
        }
        task.resume()

        // Safety net: never let `isChecking` stay true if URLSession stalls.
        // `finish` is one-shot, so if the task already completed this is a no-op.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            finish(.failure(.network("The request to GitHub timed out.")))
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    /// One-shot latch for callbacks that can arrive from a URLSession task and
    /// from a timeout watchdog; ensures the completion runs exactly once.
    private final class CompletionGate {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    // MARK: - Performing updates

    /// Run the update flow with the given method.
    ///
    /// - Parameters:
    ///   - method: Homebrew upgrade or direct GitHub download.
    ///   - release: The release to install. Required by the GitHub method;
    ///     optional for Homebrew (used only for post-upgrade verification).
    ///   - onProgress: Called on the main thread with a user-facing status
    ///     message as the update advances.
    ///   - onDownloadProgress: Called on the main thread with the download
    ///     fraction (0...1) as the DMG downloads.
    ///   - onComplete: Called on the main thread with the result. On success
    ///     the app will be terminated shortly after this callback returns,
    ///     so any UI shown should be dismissable or informational only.
    func performUpdate(
        method: UpdateMethod,
        release: ReleaseInfo?,
        onProgress: @escaping (String) -> Void,
        onDownloadProgress: @escaping (Double) -> Void,
        onComplete: @escaping (Result<Void, UpdateError>) -> Void
    ) {
        guard !isBusy else { return }
        isUpdating = true

        let progress: (String) -> Void = { message in
            DispatchQueue.main.async { onProgress(message) }
        }
        let downloadProgress: (Double) -> Void = { fraction in
            DispatchQueue.main.async { onDownloadProgress(fraction) }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            // nil URL means there is nothing new to relaunch into.
            let result: Result<URL?, UpdateError>
            switch method {
            case .homebrew:
                progress("Running `brew update && brew upgrade --cask \(Self.caskName)`…")
                result = self.runBrewUpdate(release: release)
            case .github:
                if let release = release {
                    result =
                        self
                        .runGitHubUpdate(
                            release: release, progress: progress,
                            onDownloadProgress: downloadProgress
                        )
                        .map { Optional($0) }
                } else {
                    result = .failure(.invalidResponse)
                }
            }
            DispatchQueue.main.async {
                self.isUpdating = false
                switch result {
                case .success(let appURL):
                    onComplete(.success(()))
                    if let appURL = appURL {
                        self.scheduleRelaunchAndTerminate(appPath: appURL.path)
                    }
                case .failure(let error):
                    onComplete(.failure(error))
                }
            }
        }
    }

    /// Runs the actual brew commands synchronously. Returns the app bundle to
    /// relaunch on success, or nil when brew had nothing to upgrade.
    private func runBrewUpdate(release: ReleaseInfo?) -> Result<URL?, UpdateError> {
        guard Self.isInstalledViaBrew else { return .failure(.notInstalledViaBrew) }
        guard let brewPath = Self.resolveBrewPath() else { return .failure(.brewNotFound) }

        let appURL = URL(fileURLWithPath: Self.installedAppPath)
        let versionBefore =
            Bundle(path: appURL.path)?
            .infoDictionary?["CFBundleShortVersionString"] as? String

        // `brew update` then `brew upgrade --cask imonitor`.
        // We run them as a single shell invocation so `&&` short-circuits.
        let script =
            "\(Self.shellQuote(brewPath)) update && \(Self.shellQuote(brewPath)) upgrade --cask \(Self.caskName)"

        // Give brew a sane environment — inherit the current process env and
        // ensure PATH includes the standard brew locations.
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(existingPath)"

        let outcome = Self.runProcess("/bin/sh", ["-c", script], environment: env)
        guard outcome.status == 0 else {
            return .failure(.brewCommandFailed(output: outcome.output))
        }

        let versionAfter =
            Bundle(path: appURL.path)?
            .infoDictionary?["CFBundleShortVersionString"] as? String
        if let release = release {
            if let versionAfter = versionAfter,
                Self.compareVersions(versionAfter, release.version) == .orderedAscending
            {
                return .failure(
                    .brewCommandFailed(
                        output:
                            "Homebrew finished, but the installed app is still version \(versionAfter) (expected \(release.version)). "
                            + "Try `brew update && brew upgrade --cask \(Self.caskName)` manually.")
                )
            }
            return .success(appURL)
        }
        // Fallback path with no known target version: only relaunch when the
        // bundle actually changed, so a no-op `brew upgrade` (already current)
        // does not bounce the app every check cycle.
        if versionBefore != versionAfter {
            return .success(appURL)
        }
        return .success(nil)
    }

    /// Download the release DMG from GitHub, verify it, mount it, and replace
    /// the installed app bundle.
    private func runGitHubUpdate(
        release: ReleaseInfo,
        progress: @escaping (String) -> Void,
        onDownloadProgress: @escaping (Double) -> Void
    ) -> Result<URL, UpdateError> {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent(
            "iMonitor-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return .failure(
                .installFailed(
                    "Could not create a temporary directory: \(error.localizedDescription)"))
        }
        defer { try? fm.removeItem(at: workDir) }

        // 1. Download the DMG.
        let dmgName = release.dmgName.isEmpty ? "iMonitor.dmg" : release.dmgName
        let dmgURL = workDir.appendingPathComponent(dmgName)
        progress("Downloading iMonitor \(release.version) from GitHub…")
        if case .failure(let error) = Self.download(
            url: release.dmgURL, to: dmgURL, expectedSize: release.dmgSize,
            onProgress: onDownloadProgress)
        {
            return .failure(error)
        }

        // 2. Verify the DMG before mounting.
        progress("Verifying download…")
        let verify = Self.runProcess("/usr/bin/hdiutil", ["verify", dmgURL.path])
        guard verify.status == 0 else {
            return .failure(
                .downloadFailed(
                    "The downloaded disk image failed verification:\n\(verify.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                ))
        }

        // 3. Mount it read-only.
        progress("Mounting disk image…")
        let mountPoint = workDir.appendingPathComponent("mnt", isDirectory: true)
        do {
            try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        } catch {
            return .failure(
                .installFailed("Could not create a mount point: \(error.localizedDescription)"))
        }
        let attach = Self.runProcess(
            "/usr/bin/hdiutil",
            [
                "attach", dmgURL.path, "-nobrowse", "-readonly", "-noautoopen",
                "-mountpoint", mountPoint.path,
            ])
        guard attach.status == 0 else {
            return .failure(
                .installFailed(
                    "Could not mount the downloaded DMG:\n\(attach.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                ))
        }
        defer { _ = Self.runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"]) }

        // 4. Locate iMonitor.app inside the image.
        let sourceApp = mountPoint.appendingPathComponent("iMonitor.app")
        guard fm.fileExists(atPath: sourceApp.path) else {
            return .failure(.installFailed("iMonitor.app was not found inside the downloaded DMG."))
        }

        // 5. Make sure the DMG really contains the version we asked for.
        let bundledVersion =
            Bundle(path: sourceApp.path)?
            .infoDictionary?["CFBundleShortVersionString"] as? String
        if let bundledVersion = bundledVersion,
            Self.compareVersions(bundledVersion, release.version) != .orderedSame
        {
            return .failure(
                .installFailed(
                    "The downloaded app is version \(bundledVersion), expected \(release.version).")
            )
        }

        // 6. Replace the installed app atomically.
        let destination = Self.installDestination()
        progress("Installing iMonitor \(release.version)…")
        switch Self.replaceApp(at: destination, with: sourceApp) {
        case .failure(let error):
            return .failure(error)
        case .success:
            break
        }

        // 7. Post-install fixups (mirrors the Homebrew cask postflight).
        Self.postInstallFixup(at: destination)
        return .success(destination)
    }

    // MARK: - GitHub download helpers

    private struct ReleasePayload: Decodable {
        let tag_name: String
        let html_url: String?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int64?
        }
    }

    private static func apiErrorMessage(from data: Data) -> String? {
        struct APIError: Decodable { let message: String? }
        return (try? JSONDecoder().decode(APIError.self, from: data))?.message
    }

    /// Prefer the version-named DMG (`iMonitor-<version>.dmg`), otherwise the
    /// first `.dmg` asset, ignoring sidecar files like `.sha256`.
    private static func pickDMGAsset(
        from assets: [ReleasePayload.Asset], version: String
    ) -> ReleasePayload.Asset? {
        let preferred = "iMonitor-\(version).dmg".lowercased()
        if let exact = assets.first(where: { $0.name.lowercased() == preferred }) {
            return exact
        }
        return assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
    }

    /// Progress-reporting download delegate. Runs on the URLSession's serial
    /// delegate queue; the caller's `onProgress` is expected to hop to main.
    private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate {
        private let destination: URL
        private let expectedSize: Int64?
        private let onProgress: (Double) -> Void
        private let semaphore: DispatchSemaphore
        private let lock = NSLock()
        private var lastReported: Double = -1
        private var moveResult: Result<Void, UpdateError>?
        private var finalResult: Result<Void, UpdateError>?

        init(
            destination: URL,
            expectedSize: Int64?,
            onProgress: @escaping (Double) -> Void,
            semaphore: DispatchSemaphore
        ) {
            self.destination = destination
            self.expectedSize = expectedSize
            self.onProgress = onProgress
            self.semaphore = semaphore
        }

        func result() -> Result<Void, UpdateError> {
            lock.lock()
            defer { lock.unlock() }
            return finalResult ?? .failure(.downloadFailed("Download did not complete."))
        }

        private func report(_ raw: Double) {
            let fraction = min(max(raw, 0), 1)
            lock.lock()
            let shouldReport = fraction - lastReported >= 0.01 || fraction >= 1
            if shouldReport { lastReported = fraction }
            lock.unlock()
            if shouldReport { onProgress(fraction) }
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            let total =
                totalBytesExpectedToWrite > 0
                ? totalBytesExpectedToWrite : (expectedSize ?? 0)
            guard total > 0 else { return }
            report(Double(totalBytesWritten) / Double(total))
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse,
                !(200..<300).contains(http.statusCode)
            {
                lock.lock()
                moveResult = .failure(.downloadFailed("GitHub returned HTTP \(http.statusCode)."))
                lock.unlock()
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: location, to: destination)
                report(1)
                lock.lock()
                moveResult = .success(())
                lock.unlock()
            } catch {
                lock.lock()
                moveResult = .failure(
                    .downloadFailed(
                        "Could not save the downloaded file: \(error.localizedDescription)"))
                lock.unlock()
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
        ) {
            let result: Result<Void, UpdateError>
            if let error = error {
                result = .failure(.downloadFailed(error.localizedDescription))
            } else {
                lock.lock()
                let moved = moveResult
                lock.unlock()
                result = moved ?? .failure(.downloadFailed("The download did not produce a file."))
            }
            lock.lock()
            finalResult = result
            lock.unlock()
            semaphore.signal()
        }
    }

    /// Synchronous download of a URL to a local file with progress reporting.
    /// Only call off the main thread.
    private static func download(
        url: URL,
        to destination: URL,
        expectedSize: Int64?,
        onProgress: @escaping (Double) -> Void
    ) -> Result<Void, UpdateError> {
        let semaphore = DispatchSemaphore(value: 0)
        let delegate = FileDownloadDelegate(
            destination: destination, expectedSize: expectedSize,
            onProgress: onProgress, semaphore: semaphore)

        var request = URLRequest(url: url)
        request.setValue("iMonitor", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        let task = session.downloadTask(with: request)
        task.resume()

        if semaphore.wait(timeout: .now() + 150) == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            return .failure(.downloadFailed("The download timed out."))
        }
        session.finishTasksAndInvalidate()
        return delegate.result()
    }

    // MARK: - Install helpers

    /// Where the new app bundle should be installed. Prefers the standard
    /// `/Applications/iMonitor.app`; falls back to replacing the running copy
    /// when `/Applications` is not writable.
    private static func installDestination() -> URL {
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if FileManager.default.isWritableFile(atPath: applications.path) {
            return applications.appendingPathComponent("iMonitor.app")
        }
        return Bundle.main.bundleURL
    }

    /// Copy `sourceApp` next to `destination` with `ditto` (preserving the
    /// bundle's code signature and metadata), then swap it into place. The old
    /// bundle is moved aside and only deleted once the new one is in place, so
    /// a failure leaves the previous install intact.
    private static func replaceApp(at destination: URL, with sourceApp: URL)
        -> Result<Void, UpdateError>
    {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(
            ".iMonitor.app.staging-\(UUID().uuidString)")
        let backup = parent.appendingPathComponent(
            ".iMonitor.app.backup-\(UUID().uuidString)")

        let ditto = runProcess("/usr/bin/ditto", [sourceApp.path, staging.path])
        guard ditto.status == 0 else {
            try? fm.removeItem(at: staging)
            return .failure(
                .installFailed(
                    "Could not copy the new app to \(parent.path):\n\(ditto.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                ))
        }

        var movedOld = false
        if fm.fileExists(atPath: destination.path) {
            do {
                try fm.moveItem(at: destination, to: backup)
                movedOld = true
            } catch {
                try? fm.removeItem(at: staging)
                return .failure(
                    .installFailed(
                        "Could not replace \(destination.path): \(error.localizedDescription)"))
            }
        }

        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            if movedOld {
                try? fm.moveItem(at: backup, to: destination)
            }
            try? fm.removeItem(at: staging)
            return .failure(
                .installFailed(
                    "Could not move the new app into place: \(error.localizedDescription)"))
        }

        if movedOld {
            try? fm.removeItem(at: backup)
        }
        return .success(())
    }

    /// Mirrors the cask postflight: strip extended attributes (quarantine),
    /// keep a valid release signature (privacy grants are pinned to it), and
    /// re-sign ad-hoc only when the signature is broken.
    private static func postInstallFixup(at app: URL) {
        _ = runProcess("/usr/bin/xattr", ["-cr", app.path])

        let verify = runProcess("/usr/bin/codesign", ["--verify", app.path])
        if verify.status != 0 {
            let fm = FileManager.default
            let frameworks = app.appendingPathComponent("Contents/Frameworks")
            if let nested = try? fm.contentsOfDirectory(
                at: frameworks, includingPropertiesForKeys: nil)
            {
                for item in nested {
                    _ = runProcess(
                        "/usr/bin/codesign",
                        [
                            "--force", "--sign", "-", "--timestamp=none", item.path,
                        ])
                }
            }
            let entitlements = app.appendingPathComponent(
                "Contents/Resources/iMonitor-adhoc.entitlements")
            var args = ["--force", "--sign", "-", "--timestamp=none"]
            if fm.fileExists(atPath: entitlements.path) {
                args += ["--entitlements", entitlements.path]
            }
            args.append(app.path)
            _ = runProcess("/usr/bin/codesign", args)
        }

        // Touch the bundle so Launch Services picks up the signature.
        _ = runProcess("/usr/bin/touch", [app.path])
    }

    // MARK: - Process helpers

    /// Run a command synchronously and capture combined stdout/stderr.
    @discardableResult
    private static func runProcess(
        _ launchPath: String,
        _ arguments: [String],
        environment: [String: String]? = nil
    ) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = arguments
        if let environment = environment {
            task.environment = environment
        }
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        // Drain the pipe before waiting: a process writing more than the pipe
        // buffer would otherwise block forever.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Spawn a detached shell that waits briefly for this process to exit,
    /// then reopens the freshly-updated app bundle. Then terminate self.
    private func scheduleRelaunchAndTerminate(appPath: String) {
        // `sleep 1` gives the OS time to fully tear down the old process
        // before `open` tries to launch the new one. If 1s proves too short
        // in practice, bump to 2 — but longer delays feel broken to users.
        let script = "sleep 1; /usr/bin/open \(Self.shellQuote(appPath))"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        // Detach: stdout/stderr to /dev/null so the shell doesn't inherit
        // our pipes and keep them open.
        task.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        task.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try task.run()
            // Don't waitUntilExit — we want this to outlive us.
        } catch {
            // Last resort: log and terminate anyway. User can reopen manually.
            NSLog("iMonitor: failed to schedule relaunch: \(error)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            AppDelegate.quit()
        }
    }

    /// Quote a path for safe inclusion in a shell command line.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Version comparison

    private static func normalizedVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    private static func versionComponents(_ raw: String) -> [Int] {
        let cleaned = normalizedVersion(raw)
        return cleaned.split(separator: ".").map { part in
            let digits = part.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }

    /// Numeric component-wise version comparison. Missing components count as 0.
    private static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        let pa = versionComponents(a)
        let pb = versionComponents(b)
        let count = max(pa.count, pb.count)
        for index in 0..<count {
            let x = index < pa.count ? pa[index] : 0
            let y = index < pb.count ? pb[index] : 0
            if x != y {
                return x < y ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }
}
