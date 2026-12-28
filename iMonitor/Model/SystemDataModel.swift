import Foundation

class SystemDataModel: ObservableObject {
    @Published var cpuUsage: Double = 0.0
    @Published var memoryUsed: UInt64 = 0
    @Published var memoryTotal: UInt64 = 0
    @Published var gpuUsage: Double = 0.0
    @Published var diskReadBytesPerSec: Double = 0
    @Published var diskWriteBytesPerSec: Double = 0

    /// Rate that fills a disk bar completely. Disk throughput has no natural
    /// 0-100% scale, so bars map linearly onto 0...1 GiB/s; with the shared
    /// overload threshold they turn red from ~870 MiB/s upward.
    private static let diskRateFullScaleBytesPerSec: Double = 1024 * 1024 * 1024

    public func update(metrics: SystemMetrics) {
        cpuUsage = metrics.cpuUsage
        memoryUsed = metrics.memoryUsed
        memoryTotal = metrics.memoryTotal
        gpuUsage = metrics.gpuUsage
        diskReadBytesPerSec = metrics.diskReadBytesPerSec
        diskWriteBytesPerSec = metrics.diskWriteBytesPerSec
    }

    /// Bar fill (0...1) for the current read rate.
    var diskReadFraction: Double { diskFraction(diskReadBytesPerSec) }

    /// Bar fill (0...1) for the current write rate.
    var diskWriteFraction: Double { diskFraction(diskWriteBytesPerSec) }

    private func diskFraction(_ rate: Double) -> Double {
        guard rate > 0 else { return 0 }
        return min(rate / Self.diskRateFullScaleBytesPerSec, 1)
    }
}
