import Foundation
import IOKit
import IOKit.graphics

final class SystemMonitor {
    var onUpdate: ((SystemMetrics, [ProcessResourceInfo]) -> Void)?

    private let interval: Int
    private let queue = DispatchQueue(label: "system-monitor", qos: .utility)

    private var timer: DispatchSourceTimer?

    // CPU delta tracking: flat array [user0,sys0,idle0,nice0, user1,sys1,idle1,nice1, ...]
    private var prevCpuTicks: [UInt64] = []
    private var numCPUCores: Int = 0

    // Per-process CPU delta tracking: pid -> (total_ns, timestamp)
    private var prevProcessCpu: [Int: (totalNs: UInt64, time: TimeInterval)] = [:]

    // Per-process disk delta tracking: pid -> (read_bytes, write_bytes)
    private var prevProcessDisk: [Int: (read: UInt64, write: UInt64)] = [:]

    // Per-process GPU time, derived from the accelerator's user clients
    private let processGPUSampler = ProcessGPUSampler()

    // System-wide disk throughput, derived from the block-storage drivers
    private let systemDiskSampler = SystemDiskIOSampler()

    init(interval: Int) {
        self.interval = interval
    }

    func start() {
        // Cancel any existing timer before creating a new one
        stop()

        AppLogger.info("SystemMonitor starting (interval=\(interval)s)")

        // Take initial samples for baseline
        _ = sampleCPU()
        processGPUSampler.resetBaseline()
        systemDiskSampler.resetBaseline()
        _ = sampleSystemDiskIO()
        _ = sampleProcesses()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in
            self?.sample()
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func sample() {
        let cpu = sampleCPU()
        let (memUsed, memTotal) = sampleMemory()
        let (processes, gpu) = sampleProcesses()
        let disk = sampleSystemDiskIO()

        let metrics = SystemMetrics(
            cpuUsage: cpu,
            memoryUsed: memUsed,
            memoryTotal: memTotal,
            gpuUsage: gpu,
            diskReadBytesPerSec: disk.readBytesPerSecond,
            diskWriteBytesPerSec: disk.writeBytesPerSecond
        )

        DispatchQueue.main.async {
            self.onUpdate?(metrics, processes)
        }
    }

    // MARK: - CPU (delta between two samples)

    private func sampleCPU() -> Double {
        var numCPU: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let result = host_processor_info(
            mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPU, &cpuInfo, &numCPUInfo)
        guard result == KERN_SUCCESS, let info = cpuInfo else { return 0 }
        defer {
            let size = vm_size_t(UInt(numCPUInfo) * UInt(MemoryLayout<Int32>.size))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let cores = Int(numCPU)
        numCPUCores = cores

        // Collect current ticks
        var currentTicks: [UInt64] = []
        currentTicks.reserveCapacity(cores * 4)
        for i in 0..<cores {
            let base = i * Int(CPU_STATE_MAX)
            currentTicks.append(UInt64(info[base + Int(CPU_STATE_USER)]))
            currentTicks.append(UInt64(info[base + Int(CPU_STATE_SYSTEM)]))
            currentTicks.append(UInt64(info[base + Int(CPU_STATE_IDLE)]))
            currentTicks.append(UInt64(info[base + Int(CPU_STATE_NICE)]))
        }

        // Compute delta from previous
        var usage: Double = 0
        if prevCpuTicks.count == currentTicks.count {
            var dUser: UInt64 = 0
            var dSystem: UInt64 = 0
            var dIdle: UInt64 = 0
            var dNice: UInt64 = 0

            for i in 0..<cores {
                let base = i * 4
                dUser += currentTicks[base] - prevCpuTicks[base]
                dSystem += currentTicks[base + 1] - prevCpuTicks[base + 1]
                dIdle += currentTicks[base + 2] - prevCpuTicks[base + 2]
                dNice += currentTicks[base + 3] - prevCpuTicks[base + 3]
            }

            let dActive = dUser + dSystem + dNice
            let dTotal = dActive + dIdle
            if dTotal > 0 {
                usage = Double(dActive) / Double(dTotal)
            }
        }

        prevCpuTicks = currentTicks
        return usage
    }

    // MARK: - Memory

    private func sampleMemory() -> (used: UInt64, total: UInt64) {
        var totalPhys: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &totalPhys, &size, nil, 0)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }

        guard result == KERN_SUCCESS else { return (0, totalPhys) }

        let pageSize = UInt64(vm_kernel_page_size)
        let active = UInt64(vmStats.active_count) * pageSize
        let wired = UInt64(vmStats.wire_count) * pageSize
        let compressed = UInt64(vmStats.compressor_page_count) * pageSize
        let used = active + wired + compressed

        return (used, totalPhys)
    }

    // MARK: - GPU

    /// Instantaneous accelerator utilization, used only where the per-client
    /// GPU counters are unavailable (e.g. Intel Macs). On Apple Silicon the
    /// property often samples 0 between short GPU bursts, which is why the
    /// interval-based sum in `sampleProcesses` is preferred.
    private func instantaneousDeviceUtilization() -> Double? {
        // Apple Silicon exposes live GPU utilization on the IOAccelerator node
        // (e.g. AGXAcceleratorG17X) under PerformanceStatistics ->
        // "Device Utilization %". The IOGPUDevice class does not exist on
        // Apple Silicon, so matching it alone reads 0 forever. Probe
        // IOAccelerator first and keep IOGPUDevice as a fallback.
        for serviceClass in ["IOAccelerator", "IOGPUDevice"] {
            if let utilization = maxDeviceUtilization(serviceClass: serviceClass) {
                return utilization
            }
        }
        return nil
    }

    /// Max "Device Utilization %" across all nodes of the given IORegistry
    /// class, as a 0.0-1.0 fraction. Returns nil when no node of that class
    /// exposes the key, so the caller can try another class.
    private func maxDeviceUtilization(serviceClass: String) -> Double? {
        var iter: io_iterator_t = 0
        let matching = IOServiceMatching(serviceClass)
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iter) }

        var found = false
        var maxUtilization: Double = 0
        var instance = IOIteratorNext(iter)
        while instance != 0 {
            defer { IOObjectRelease(instance) }

            if let stats = IORegistryEntryCreateCFProperty(
                instance, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                let utilization = stats["Device Utilization %"] as? Int
            {
                found = true
                let u = Double(utilization) / 100.0
                if u > maxUtilization { maxUtilization = u }
            }
            instance = IOIteratorNext(iter)
        }

        return found ? maxUtilization : nil
    }

    // MARK: - System disk I/O

    private func sampleSystemDiskIO() -> SystemDiskIOSampler.Sample {
        systemDiskSampler.sample()
    }

    // MARK: - Per-Process CPU, GPU, Memory & Disk I/O (delta-based)

    /// Returns the process rows plus the interval GPU utilization.
    ///
    /// GPU utilization is the total growth of every client's accumulated GPU
    /// time over the interval — the same counters behind the per-process GPU
    /// column. Unlike the accelerator's instantaneous "Device Utilization %",
    /// this captures short bursts and does not drop to 0 between them, so the
    /// overview matches the GPU work the list is reporting. The instantaneous
    /// value is only a fallback for systems without per-client counters.
    private func sampleProcesses() -> (processes: [ProcessResourceInfo], gpuUsage: Double) {
        let processGPU = processGPUSampler.sample()
        let gpuUsage =
            processGPU.isEmpty
            ? (instantaneousDeviceUtilization() ?? 0)
            : min(1, processGPU.values.reduce(0, +))

        let bufSize = 4096
        var pids = [pid_t](repeating: 0, count: bufSize)
        let result = proc_listpids(
            UInt32(PROC_ALL_PIDS), 0, &pids, Int32(bufSize * MemoryLayout<pid_t>.size))
        guard result > 0 else { return ([], gpuUsage) }

        let count = Int(result) / MemoryLayout<pid_t>.size
        let now = ProcessInfo.processInfo.systemUptime
        var results: [ProcessResourceInfo] = []
        var currentCpu: [Int: (totalNs: UInt64, time: TimeInterval)] = [:]
        var currentDisk: [Int: (read: UInt64, write: UInt64)] = [:]

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var taskInfo = proc_taskinfo()
            let infoSize = proc_pidinfo(
                pid, PROC_PIDTASKINFO, 0, &taskInfo, Int32(MemoryLayout<proc_taskinfo>.size))
            guard infoSize > 0 else { continue }

            let totalNs = UInt64(taskInfo.pti_total_user) + UInt64(taskInfo.pti_total_system)
            currentCpu[Int(pid)] = (totalNs, now)

            // Compute delta CPU% from previous sample
            var cpuPercent: Double = 0
            if let prev = prevProcessCpu[Int(pid)] {
                if totalNs >= prev.totalNs {
                    let deltaNs = Double(totalNs - prev.totalNs)
                    let deltaTime = now - prev.time
                    if deltaTime > 0 {
                        cpuPercent = (deltaNs / 1e9) / deltaTime
                    }
                }
            }

            // Compute per-process disk bytes for this interval from the
            // cumulative rusage counters.
            var diskReadBytes: UInt64 = 0
            var diskWriteBytes: UInt64 = 0
            if let disk = processDiskCounters(pid: pid) {
                currentDisk[Int(pid)] = (disk.read, disk.write)
                if let prev = prevProcessDisk[Int(pid)], disk.read >= prev.read,
                    disk.write >= prev.write
                {
                    diskReadBytes = disk.read - prev.read
                    diskWriteBytes = disk.write - prev.write
                }
            }

            results.append(
                ProcessResourceInfo(
                    pid: Int(pid),
                    name: getProcessName(pid: pid),
                    cpuUsage: cpuPercent,
                    memoryUsed: UInt64(taskInfo.pti_resident_size),
                    gpuUsage: Double(processGPU[Int(pid)] ?? 0),
                    diskReadBytes: diskReadBytes,
                    diskWriteBytes: diskWriteBytes
                ))
        }

        prevProcessCpu = currentCpu
        prevProcessDisk = currentDisk
        return (results, gpuUsage)
    }

    /// Cumulative bytes read from and written to disk by the process.
    /// `proc_pid_rusage` fails for processes owned by other users (EPERM);
    /// those simply report no per-process disk activity.
    private func processDiskCounters(pid: pid_t) -> (read: UInt64, write: UInt64)? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, rebound)
            }
        }
        guard result == 0 else { return nil }
        return (info.ri_diskio_bytesread, info.ri_diskio_byteswritten)
    }

    private func getProcessName(pid: pid_t) -> String {
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if len > 0 {
            let path = String(cString: pathBuffer)
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return "pid.\(pid)"
    }
}

struct SystemMetrics {
    let cpuUsage: Double  // 0.0 - 1.0
    let memoryUsed: UInt64  // bytes
    let memoryTotal: UInt64  // bytes
    let gpuUsage: Double  // 0.0 - 1.0
    let diskReadBytesPerSec: Double  // bytes/s
    let diskWriteBytesPerSec: Double  // bytes/s
}

struct ProcessResourceInfo {
    let pid: Int
    let name: String  // executable basename
    let cpuUsage: Double  // 0.0 - N.0 (can exceed 1.0 for multi-thread)
    let memoryUsed: UInt64  // resident size in bytes
    let gpuUsage: Double  // 0.0 - N.0 (can exceed 1.0 on parallel command buffers)
    let diskReadBytes: UInt64  // bytes read during the last sample interval
    let diskWriteBytes: UInt64  // bytes written during the last sample interval
}
