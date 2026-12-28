import Foundation
import IOKit

/// Aggregate disk throughput from the IORegistry's block-storage drivers.
///
/// Every `IOBlockStorageDriver` node exposes a `Statistics` dictionary with
/// lifetime cumulative counters — `Bytes (Read)` and `Bytes (Write)` among
/// them. Summing the growth of those counters across all drivers between two
/// samples yields the machine's read/write rate, including external disks and
/// disk images.
///
/// Counters are diffed per driver (keyed by registry entry ID), not as one
/// grand total: a disk plugged in or ejected between samples therefore only
/// establishes its own baseline (or is dropped) instead of looking like a
/// spike or a negative delta.
final class SystemDiskIOSampler {
    struct Sample {
        let readBytesPerSecond: Double
        let writeBytesPerSecond: Double

        static let zero = Sample(readBytesPerSecond: 0, writeBytesPerSecond: 0)
    }

    private struct Counters {
        let read: UInt64
        let write: UInt64
    }

    private struct Driver {
        let id: UInt64
        let counters: Counters
    }

    private var previous: [UInt64: Counters] = [:]
    private var previousTime: TimeInterval = 0

    /// Drops the baseline so the next `sample()` only records one. Call when
    /// sampling starts, so a long pause cannot be reported as one huge
    /// interval.
    func resetBaseline() {
        previous.removeAll()
        previousTime = 0
    }

    func sample() -> Sample {
        let now = ProcessInfo.processInfo.systemUptime
        let drivers = Self.driverStatistics()

        var current: [UInt64: Counters] = [:]
        current.reserveCapacity(drivers.count)
        for driver in drivers {
            current[driver.id] = driver.counters
        }

        defer {
            previous = current
            previousTime = now
        }

        guard previousTime > 0, now > previousTime else { return .zero }

        let elapsed = now - previousTime
        var readDelta: UInt64 = 0
        var writeDelta: UInt64 = 0
        for (id, counters) in current {
            guard let old = previous[id] else { continue }
            // A counter that went backwards means the driver was reset (or the
            // entry ID was reused); skip that driver for this interval.
            if counters.read >= old.read { readDelta &+= counters.read - old.read }
            if counters.write >= old.write { writeDelta &+= counters.write - old.write }
        }

        return Sample(
            readBytesPerSecond: Double(readDelta) / elapsed,
            writeBytesPerSecond: Double(writeDelta) / elapsed)
    }

    private static func driverStatistics() -> [Driver] {
        var result: [Driver] = []
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IOBlockStorageDriver")
        guard
            IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
                == KERN_SUCCESS
        else { return result }
        defer { IOObjectRelease(iterator) }

        var instance = IOIteratorNext(iterator)
        while instance != 0 {
            defer { IOObjectRelease(instance) }

            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(instance, &entryID) == KERN_SUCCESS,
                let statistics = IORegistryEntryCreateCFProperty(
                    instance, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                let read = (statistics["Bytes (Read)"] as? NSNumber)?.uint64Value,
                let write = (statistics["Bytes (Write)"] as? NSNumber)?.uint64Value
            {
                result.append(
                    Driver(id: entryID, counters: Counters(read: read, write: write)))
            }
            instance = IOIteratorNext(iterator)
        }
        return result
    }
}
