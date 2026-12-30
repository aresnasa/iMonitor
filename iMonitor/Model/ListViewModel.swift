import Foundation

enum SortField: String, CaseIterable {
    case cpu = "CPU"
    case memory = "MEM"
    case network = "NET"
    case networkDownload = "NET ↓"
    case networkUpload = "NET ↑"
    case gpu = "GPU"
    case disk = "DISK"
    case diskRead = "DISK R"
    case diskWrite = "DISK W"

    static let toolbarFields: [SortField] = [.cpu, .memory, .network, .gpu, .disk]

    var displayName: String { rawValue }

    var detailDisplayName: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .network: return "Network Total (↓ + ↑)"
        case .networkDownload: return "Network Download ↓"
        case .networkUpload: return "Network Upload ↑"
        case .gpu: return "GPU"
        case .disk: return "Disk Total (R + W)"
        case .diskRead: return "Disk Read"
        case .diskWrite: return "Disk Write"
        }
    }

    var group: SortField {
        switch self {
        case .networkDownload, .networkUpload: return .network
        case .diskRead, .diskWrite: return .disk
        default: return self
        }
    }

    var subfields: [SortField] {
        switch self {
        case .network: return [.network, .networkDownload, .networkUpload]
        case .disk: return [.disk, .diskRead, .diskWrite]
        default: return [self]
        }
    }
}

class ListViewModel: ObservableObject {

    @Published var items: [ProcessEntity] = []
    @Published var sortField: SortField = .network {
        didSet { resort() }
    }
    /// Sort direction: `false` = descending (largest first, the default),
    /// `true` = ascending. Applies to whichever `SortField` is selected.
    @Published var sortAscending: Bool = false {
        didSet { resort() }
    }

    var globalModel = SharedStore.globalModel
    var gcCounter = 0

    public func updateData(newItems: [ProcessEntity]) {
        // Merge and sort a local snapshot, then publish once. Assigning each
        // metric through the @Published array used to emit several view updates
        // per process on every network frame.
        var updatedItems = shouldClearItemsForReduceSomeMemory() ? [] : items
        var pid2IndexForItems = [Int: Int]()
        var pidInNewItems = Set<Int>()
        for i in 0..<updatedItems.count {
            pid2IndexForItems[updatedItems[i].pid] = i
        }

        for newItem in newItems {
            if let i = pid2IndexForItems[newItem.pid] {
                var item = updatedItems[i]
                item.inBytes = newItem.inBytes
                item.outBytes = newItem.outBytes
                item.cpuUsage = newItem.cpuUsage
                item.memoryUsed = newItem.memoryUsed
                item.gpuUsage = newItem.gpuUsage
                item.diskReadBytes = newItem.diskReadBytes
                item.diskWriteBytes = newItem.diskWriteBytes
                updatedItems[i] = item
            } else {
                updatedItems.append(newItem)
            }
            pidInNewItems.insert(newItem.pid)
        }

        updatedItems.removeAll { !pidInNewItems.contains($0.pid) }
        items = sort(items: updatedItems)
    }

    private func resort() {
        items = sort(items: items)
    }

    /// Tapping a sort field selects it, keeping the current direction;
    /// tapping the already-selected field reverses the order.
    func sortTapped(_ field: SortField) {
        if sortField == field {
            sortAscending.toggle()
        } else {
            sortField = field
        }
    }

    func sort(items: [ProcessEntity]) -> [ProcessEntity] {
        items.sorted { lhs, rhs in
            let order: ComparisonResult
            switch sortField {
            case .cpu:
                order = Self.compare(lhs.cpuUsage, rhs.cpuUsage)
            case .memory:
                order = Self.compare(lhs.memoryUsed, rhs.memoryUsed)
            case .gpu:
                order = Self.compare(lhs.gpuUsage, rhs.gpuUsage)
            case .network:
                order = Self.compare(lhs.inBytes + lhs.outBytes, rhs.inBytes + rhs.outBytes)
            case .networkDownload:
                order = Self.compare(lhs.inBytes, rhs.inBytes)
            case .networkUpload:
                order = Self.compare(lhs.outBytes, rhs.outBytes)
            case .disk:
                order = Self.compare(
                    lhs.diskReadBytes + lhs.diskWriteBytes,
                    rhs.diskReadBytes + rhs.diskWriteBytes)
            case .diskRead:
                order = Self.compare(lhs.diskReadBytes, rhs.diskReadBytes)
            case .diskWrite:
                order = Self.compare(lhs.diskWriteBytes, rhs.diskWriteBytes)
            }
            // Ties always fall back to name A→Z, whatever the metric direction.
            if order == .orderedSame { return lhs.name < rhs.name }
            return sortAscending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    public func shouldClearItemsForReduceSomeMemory() -> Bool {
        gcCounter += 1
        if !self.globalModel.viewShowing && gcCounter >= 50 {
            gcCounter = 0
            return true
        }
        return false
    }
}
