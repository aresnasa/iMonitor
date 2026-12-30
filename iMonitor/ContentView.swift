import SwiftUI

struct ContentView: View {
    @ObservedObject var viewModel = SharedStore.listViewModel
    @ObservedObject var systemData = SharedStore.systemDataModel
    @ObservedObject var statusData = SharedStore.statusDataModel
    @ObservedObject var themeModel = SharedStore.themeModel
    @ObservedObject var globalModel = SharedStore.globalModel
    @ObservedObject var ipViewModel = SharedStore.ipListViewModel
    let appVersion = Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.accentColor)
                Text("iMonitor")
                    .font(.system(size: 13, weight: .semibold))
                Text("v\(appVersion)")
                    .foregroundColor(.secondary)
                    .font(.system(size: 11, weight: .regular))
                Spacer()
                Button(action: { AppDelegate.shared.captureFromMenu(.screenshot) }) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(
                    "Take a screenshot (\(CaptureShortcut.screenshot.current.displayString)) — "
                        + "change the shortcut in Settings › Screen Capture")
                Button(action: openLogFolder) {
                    Image(systemName: "doc.text.viewfinder")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open log")
                // Gear menu: Settings + Check for Updates… + Quit.
                // A SwiftUI Menu renders as a dropdown when the label is tapped,
                // satisfying the "click gear in top-right to update" requirement
                // without adding a separate button.
                Menu {
                    Button(action: { AppDelegate.shared.openSettingsWindow() }) {
                        menuLabel("Settings…", systemName: "gearshape")
                    }
                    Divider()
                    Button(action: {
                        // Locking covers the panel; close the menu first.
                        DispatchQueue.main.async {
                            AppDelegate.shared.screenLockController.lock()
                        }
                    }) {
                        menuLabel("Lock Screen", systemName: "lock")
                    }
                    Menu {
                        Button(action: { AppDelegate.shared.captureFromMenu(.screenshot) }) {
                            menuLabel("Screenshot", systemName: "camera")
                        }
                        Button(action: { AppDelegate.shared.captureFromMenu(.gif) }) {
                            menuLabel("Record GIF", systemName: "record.circle")
                        }
                        Button(action: { AppDelegate.shared.captureFromMenu(.mp4) }) {
                            menuLabel("Record MP4", systemName: "video")
                        }
                        Button(action: { AppDelegate.shared.captureFromMenu(.svg) }) {
                            menuLabel("Screenshot as SVG", systemName: "square.on.circle")
                        }
                    } label: {
                        menuLabel("Capture", systemName: "camera")
                    }
                    Divider()
                    Button(action: { AppDelegate.shared.performUpdate() }) {
                        menuLabel("Check for Updates…", systemName: "arrow.clockwise")
                    }
                    Divider()
                    Button(action: AppDelegate.quit) {
                        menuLabel("Quit iMonitor", systemName: "power", color: .red)
                    }
                } label: {
                    Image(systemName: settingsIconName)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Settings · Capture · Updates · Quit")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            // System overview
            VStack(spacing: 6) {
                UsageBarRow(
                    label: "CPU", pct: systemData.cpuUsage,
                    detail: formatPercent(systemData.cpuUsage), themeColors: themeModel.colors)
                UsageBarRow(
                    label: "MEM", pct: memUsage,
                    detail: formatMem(systemData.memoryUsed, total: systemData.memoryTotal),
                    themeColors: themeModel.colors)
                UsageBarRow(
                    label: "GPU", pct: systemData.gpuUsage,
                    detail: formatPercent(systemData.gpuUsage), themeColors: themeModel.colors)

                HStack(alignment: .center, spacing: 8) {
                    Text("DISK")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 28, alignment: .leading)
                    VStack(spacing: 3) {
                        DiskRateBarRow(
                            direction: "R",
                            fraction: systemData.diskReadFraction,
                            detail: formatRate(systemData.diskReadBytesPerSec),
                            themeColors: themeModel.colors)
                        DiskRateBarRow(
                            direction: "W",
                            fraction: systemData.diskWriteFraction,
                            detail: formatRate(systemData.diskWriteBytesPerSec),
                            themeColors: themeModel.colors)
                    }
                    // Let the two bars absorb the remaining width instead of
                    // a Spacer: GeometryReader rows need a concrete width.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("↑\(formatRate(Double(statusData.totalOutBytes)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text("↓\(formatRate(Double(statusData.totalInBytes)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            // View mode + sort bar
            HStack(spacing: 0) {
                Text("View")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.trailing, 4)
                ForEach(ViewMode.allCases, id: \.self) { mode in
                    Button(action: { globalModel.viewMode = mode }) {
                        Text(mode.displayName)
                            .font(
                                .system(
                                    size: 10,
                                    weight: globalModel.viewMode == mode ? .semibold : .regular)
                            )
                            .foregroundColor(
                                globalModel.viewMode == mode ? .accentColor : .secondary
                            )
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(
                                        globalModel.viewMode == mode
                                            ? Color.accentColor.opacity(0.12) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if globalModel.viewMode == .process {
                    Divider()
                        .frame(height: 12)
                        .padding(.horizontal, 6)
                    Text("Sort")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.trailing, 2)
                    ForEach(SortField.toolbarFields, id: \.self) { field in
                        SortFieldControl(field: field)
                    }
                }

                Spacer()

                if globalModel.viewMode == .ip {
                    Text("app connections · Δ per \(AppConfig.networkInterval)s")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            Divider()

            // Process list / IP list
            //
            // Fill the panel's width explicitly: a ScrollView sizes to its
            // content's ideal width otherwise, so the list shrank to a narrow
            // column and floated in the middle of a widened panel.
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 0) {
                    if globalModel.viewMode == .process {
                        let maxTotal =
                            viewModel.items
                            .map { $0.inBytes + $0.outBytes }
                            .max() ?? 0
                        ForEach(viewModel.items) { entity in
                            ProcessRow(processEntity: entity, maxTotal: maxTotal)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 3)
                        }
                    } else {
                        if ipViewModel.items.isEmpty {
                            Text("No external connections in this interval")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                        } else {
                            let maxTotal =
                                ipViewModel.items
                                .map { $0.totalBytes }
                                .max() ?? 0
                            ForEach(ipViewModel.items) { entity in
                                IPRow(entity: entity, maxTotal: maxTotal)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 3)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            // The list takes every point the panel has left after the fixed
            // header/overview/sort chrome (and the settings pane when shown).
            // A fixed cap here left the lower half of a resized panel empty;
            // rows already scroll, so growing the viewport just shows more of
            // them.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color("ContentBGColor"))
    }

    private var settingsIconName: String {
        if #available(macOS 12.0, *) { return "gearshape" } else { return "gear" }
    }

    /// Cross-version menu label. `Label(_:systemImage:)` needs macOS 13+;
    /// on older systems we fall back to an HStack of Image + Text.
    @ViewBuilder
    private func menuLabel(_ title: String, systemName: String, color: Color? = nil) -> some View {
        if #available(macOS 13.0, *) {
            if let color = color {
                Label(title, systemImage: systemName).foregroundColor(color)
            } else {
                Label(title, systemImage: systemName)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: systemName)
                    .foregroundColor(color)
                Text(title)
                    .foregroundColor(color)
            }
        }
    }

    private func openLogFolder() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/iMonitor")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let logFile = dir.appendingPathComponent("imonitor.log")
        // Select the log file if it exists, otherwise just open the folder
        let fileToSelect = FileManager.default.fileExists(atPath: logFile.path) ? logFile.path : nil
        NSWorkspace.shared.selectFile(fileToSelect, inFileViewerRootedAtPath: dir.path)
    }

    private var memUsage: Double {
        systemData.memoryTotal > 0
            ? Double(systemData.memoryUsed) / Double(systemData.memoryTotal) : 0
    }

    private func formatPercent(_ value: Double) -> String {
        let pct = value * 100
        if pct < 0.1 { return "0%" }
        if pct < 10 { return String(format: "%.1f%%", pct) }
        return String(format: "%.0f%%", pct)
    }

    /// Bytes-per-second label for the overview's network/disk lines. Zero is
    /// shown as "0K/s" rather than the list's em-dash placeholder.
    private func formatRate(_ bytesPerSecond: Double) -> String {
        let bytes = Int(bytesPerSecond.rounded())
        guard bytes > 0 else { return "0K/s" }
        let text = formatBytesCompact(bytes: bytes)
        return text == "—" ? "0K/s" : text + "/s"
    }

    private func formatMem(_ used: UInt64, total: UInt64) -> String {
        guard total > 0 else { return "—" }
        let usedStr = formatMemValue(used)
        let totalStr = formatMemValue(total)
        return "\(usedStr)/\(totalStr)"
    }

    private func formatMemValue(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb < 1 {
            let mb = Double(bytes) / 1_048_576
            return String(format: "%.0fM", mb)
        }
        if gb < 10 { return String(format: "%.1fG", gb) }
        return String(format: "%.0fG", gb)
    }
}

/// Top-level sort control. NET and DISK open a metric picker so their total,
/// directional, and read/write values are all reachable without crowding the bar.
private struct SortFieldControl: View {
    let field: SortField
    @ObservedObject private var viewModel = SharedStore.listViewModel

    var body: some View {
        let isActive = viewModel.sortField.group == field
        let displayedField = isActive ? viewModel.sortField : field
        let hasSubfields = field.subfields.count > 1
        HStack(spacing: 0) {
            // The main area always performs sorting. The default NET/DISK values
            // are their totals; choosing a subfield makes that the direct action.
            Button(action: { viewModel.sortTapped(displayedField) }) {
                HStack(spacing: 2) {
                    Text(displayedField.displayName)
                    // Reserve the direction arrow's slot so the bar stays put.
                    Image(systemName: viewModel.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .opacity(isActive ? 1 : 0)
                }
                .padding(.leading, 6)
                .padding(.trailing, hasSubfields ? 0 : 6)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Sort by \(displayedField.detailDisplayName) · click again to reverse")

            if hasSubfields {
                Button(action: presentSortMenu) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Choose a \(field.displayName) subfield")
            }
        }
        .font(.system(size: 10, weight: isActive ? .semibold : .regular))
        .foregroundColor(isActive ? .accentColor : .secondary)
        .background(
            RoundedRectangle(cornerRadius: 3)
                .fill(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .fixedSize()
    }

    private func presentSortMenu() {
        guard let event = NSApp.currentEvent,
            let contentView = event.window?.contentView ?? NSApp.keyWindow?.contentView
        else { return }

        let selectionHandler = SortMenuSelectionHandler { [weak viewModel] field in
            viewModel?.sortTapped(field)
        }
        let menu = NSMenu()
        for option in field.subfields {
            let item = NSMenuItem(
                title: option.detailDisplayName,
                action: #selector(SortMenuSelectionHandler.select(_:)),
                keyEquivalent: "")
            item.target = selectionHandler
            item.representedObject = option.rawValue
            item.state = viewModel.sortField == option ? .on : .off
            item.attributedTitle = NSAttributedString(
                string: option.detailDisplayName,
                attributes: [.font: NSFont.systemFont(ofSize: 10)])
            menu.addItem(item)
        }

        // The system MenuStyle ignores label fonts on macOS. A plain button plus
        // native menu keeps the toolbar compact without giving up menu behavior.
        withExtendedLifetime(selectionHandler) {
            NSMenu.popUpContextMenu(menu, with: event, for: contentView)
        }
    }
}

private final class SortMenuSelectionHandler: NSObject {
    private let onSelect: (SortField) -> Void

    init(onSelect: @escaping (SortField) -> Void) {
        self.onSelect = onSelect
    }

    @objc func select(_ item: NSMenuItem) {
        guard let rawValue = item.representedObject as? String,
            let field = SortField(rawValue: rawValue)
        else { return }
        onSelect(field)
    }
}

struct UsageBarRow: View {
    let label: String
    let pct: Double
    let detail: String
    let themeColors: ThemeColors

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 28, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(themeColors.free.color)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(barColor)
                        .frame(width: geo.size.width * CGFloat(min(max(pct, 0), 1)))
                }
            }
            .frame(height: 8)

            Text(String(format: "%.0f%%", pct * 100))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(barColor)
                .frame(width: 32, alignment: .trailing)

            Text(detail)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 72, alignment: .trailing)
        }
    }

    private var barColor: Color {
        themeColors.barColor(for: pct)
    }
}

/// One compact bar for a disk rate (R or W). Length is the rate as a
/// fraction of the shared recent-peak scale in `SystemDataModel`.
struct DiskRateBarRow: View {
    let direction: String
    let fraction: Double
    let detail: String
    let themeColors: ThemeColors

    var body: some View {
        HStack(spacing: 4) {
            Text(direction)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 8, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(themeColors.free.color)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(barColor)
                        .frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)))
                }
            }
            .frame(height: 6)

            Text(detail)
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(fraction >= ThemeModel.overloadedThreshold ? barColor : .secondary)
                .frame(width: 46, alignment: .trailing)
        }
        .help("Disk \(direction == "R" ? "read" : "write") rate · bar relative to recent peak")
    }

    /// Same threshold and palette as the CPU/MEM/GPU bars: the fill (and its
    /// value) turns to the overloaded color once the rate approaches the
    /// recent peak.
    private var barColor: Color {
        themeColors.barColor(for: fraction)
    }
}

struct ProcessRow: View {
    var processEntity: ProcessEntity
    var maxTotal: Int
    @ObservedObject var processColumns = SharedStore.processColumnsModel
    @ObservedObject private var listViewModel = SharedStore.listViewModel

    var body: some View {
        let appInfo = getAppInfo(pid: processEntity.pid, name: processEntity.name)
        let inActive = processEntity.inBytes > 0
        let outActive = processEntity.outBytes > 0
        let diskReadActive = processEntity.diskReadBytes > 0
        let diskWriteActive = processEntity.diskWriteBytes > 0
        let anyActive = inActive || outActive || diskReadActive || diskWriteActive

        let total = processEntity.inBytes + processEntity.outBytes
        let totalRatio = maxTotal > 0 ? CGFloat(total) / CGFloat(maxTotal) : 0

        HStack(spacing: 6) {
            Image(nsImage: appInfo?.icon ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)

            Text(appInfo?.name ?? processEntity.name)
                .font(.system(size: 11, weight: anyActive ? .semibold : .regular))
                .foregroundColor(anyActive ? .primary : Color.primary.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 90, alignment: .leading)

            // Everything between the name and the metrics is empty slack: the
            // metrics stay right-aligned at any panel width (the name keeps
            // its column width so the values line up across rows).
            Spacer(minLength: 6)

            // Resource columns in the user's order (Settings). Only the slack
            // above absorbs a resize: the metric columns are fixed-size and
            // never wrap, so a narrow panel cannot stack their labels.
            ForEach(processColumns.order) { column in
                metricColumn(column, inActive: inActive, outActive: outActive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.07))
                        .frame(width: proxy.size.width * totalRatio)
                    Spacer(minLength: 0)
                }
            }
        )
    }

    /// One sortable resource column: a small label (CPU / MEM / GPU / R / W, or
    /// a ↓ / ↑ arrow for the network pair) before a monospaced value.
    @ViewBuilder
    private func metricColumn(
        _ column: ProcessColumn, inActive: Bool, outActive: Bool
    ) -> some View {
        switch column {
        case .cpu:
            metricValue(
                label: "CPU",
                value: formatProcessPercent(processEntity.cpuUsage),
                active: processEntity.cpuUsage > 0.001,
                sortField: .cpu)
        case .memory:
            metricValue(
                label: "MEM",
                value: formatBytesCompact(bytes: Int(processEntity.memoryUsed)),
                active: processEntity.memoryUsed > 0,
                sortField: .memory)
        case .gpu:
            metricValue(
                label: "GPU",
                value: formatGpuPercent(processEntity.gpuUsage),
                active: processEntity.gpuUsage > 0.001,
                sortField: .gpu)
        case .networkDown:
            metricValue(
                label: "↓",
                labelFont: .system(size: 9),
                value: formatBytesCompact(bytes: processEntity.inBytes),
                active: inActive,
                sortField: .networkDownload)
        case .networkUp:
            metricValue(
                label: "↑",
                labelFont: .system(size: 9),
                value: formatBytesCompact(bytes: processEntity.outBytes),
                active: outActive,
                sortField: .networkUpload)
        case .diskRead:
            metricValue(
                label: "R",
                value: formatBytesCompact(bytes: processEntity.diskReadBytes),
                active: processEntity.diskReadBytes > 0,
                sortField: .diskRead)
        case .diskWrite:
            metricValue(
                label: "W",
                value: formatBytesCompact(bytes: processEntity.diskWriteBytes),
                active: processEntity.diskWriteBytes > 0,
                sortField: .diskWrite)
        }
    }

    private func metricValue(
        label: String,
        labelFont: Font = .system(size: 8, weight: .medium),
        value: String,
        active: Bool,
        sortField: SortField
    ) -> some View {
        let isSortActive = listViewModel.sortField == sortField
        return Button(action: { listViewModel.sortTapped(sortField) }) {
            HStack(spacing: 1) {
                Text(label)
                    .font(labelFont)
                    .foregroundColor(
                        isSortActive
                            ? .accentColor
                            : (active ? .secondary : Color.secondary.opacity(0.35)))
                Text(value)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(
                        isSortActive
                            ? .accentColor
                            : (active ? .primary : Color.secondary.opacity(0.35))
                    )
                    .frame(width: 36, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Every row exposes the same metric action; the active one is accent-colored.
        .fixedSize()
        .help("Sort by \(sortField.detailDisplayName) · click again to reverse")
    }
}

struct IPRow: View {
    let entity: IpEntity
    let maxTotal: Int

    var body: some View {
        let appInfo = getAppInfo(pid: entity.pid, name: entity.processName)
        let inActive = entity.inBytes > 0
        let outActive = entity.outBytes > 0
        let anyActive = inActive || outActive
        let total = entity.totalBytes
        let totalRatio = maxTotal > 0 ? CGFloat(total) / CGFloat(maxTotal) : 0
        let displayName = appInfo?.name ?? entity.processName

        HStack(spacing: 6) {
            Image(nsImage: appInfo?.icon ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)

            // Process name (primary) + remote IP (secondary, indented below)
            VStack(alignment: .leading, spacing: 0) {
                Text(displayName)
                    .font(.system(size: 11, weight: anyActive ? .semibold : .regular))
                    .foregroundColor(anyActive ? .primary : Color.primary.opacity(0.6))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(entity.ip)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Connections
            HStack(spacing: 1) {
                Text("CONN")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundColor(.secondary)
                Text("\(entity.connections)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }

            // Down
            HStack(spacing: 1) {
                Text("↓")
                    .font(.system(size: 9))
                    .foregroundColor(inActive ? .secondary : Color.secondary.opacity(0.35))
                Text(formatBytesCompact(bytes: entity.inBytes))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(inActive ? .primary : Color.secondary.opacity(0.35))
                    .frame(width: 40, alignment: .trailing)
            }

            // Up
            HStack(spacing: 1) {
                Text("↑")
                    .font(.system(size: 9))
                    .foregroundColor(outActive ? .secondary : Color.secondary.opacity(0.35))
                Text(formatBytesCompact(bytes: entity.outBytes))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(outActive ? .primary : Color.secondary.opacity(0.35))
                    .frame(width: 40, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.07))
                        .frame(width: proxy.size.width * totalRatio)
                    Spacer(minLength: 0)
                }
            }
        )
    }
}

private func formatProcessPercent(_ value: Double) -> String {
    let pct = value * 100
    if pct < 0.1 { return "—" }
    if pct < 10 { return String(format: "%.1f%%", pct) }
    return String(format: "%.0f%%", pct)
}

/// Per-process GPU fraction of wall time. Values above 100% are real
/// (parallel command buffers) and shown as such.
private func formatGpuPercent(_ value: Double) -> String {
    let pct = value * 100
    if pct < 0.1 { return "—" }
    if pct < 10 { return String(format: "%.1f%%", pct) }
    if pct < 100 { return String(format: "%.0f%%", pct) }
    return String(format: "≥100%%")
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
