import Darwin
import Dispatch
import Foundation
import IOKit
import IOKit.storage
import MachO
import SystemConfiguration

/// Tracks whether every listed process was either included or legitimately left during the sample.
/// A PID that exited, or was reused by another process, between the listing and the revalidation read is
/// an expected race: it is skipped and counted as departed, and does not make the process list incomplete.
/// Only a revalidation read that fails for any other reason leaves a process unverified.
struct ProcessIdentityCoverage {
    /// Result of re-reading the start time of a listed PID after its task and resource reads.
    enum Revalidation: Equatable {
        case identity(ProcessIdentity)
        case gone
        case unreadable
    }

    enum Omission: Equatable {
        case revalidationUnavailable
    }

    private(set) var omissions: [Omission] = []
    private(set) var departedCount = 0

    var complete: Bool { omissions.isEmpty }

    /// Returns true when the listed process is confirmed and should be included in the snapshot.
    mutating func include(listed: ProcessIdentity, revalidation: Revalidation) -> Bool {
        switch revalidation {
        case let .identity(current) where current == listed:
            return true
        case .identity, .gone:
            departedCount += 1
            return false
        case .unreadable:
            omissions.append(.revalidationUnavailable)
            return false
        }
    }
}

public actor SystemMonitorCollector: MonitoringCollecting {
    private enum CounterKey: Hashable {
        case coreTotal(Int)
        case coreActive(Int)
        case diskRead
        case diskWrite
    }

    private enum ProcessCounterKey: Hashable {
        case cpu(ProcessIdentity)
        case diskRead(ProcessIdentity)
        case diskWrite(ProcessIdentity)
    }

    /// The last rate read from a helper capture, so a reused capture returns the same reading.
    private struct HelperCounterReading {
        let capturedAt: Date
        let reading: MetricReading
    }

    private struct RawProcess {
        let identity: ProcessIdentity
        let parentPID: Int32
        let name: String
        let path: String?
        let ownerUID: UInt32
        let cpu: MetricReading
        let memory: MetricReading
        let diskReadRate: MetricReading
        let diskWriteRate: MetricReading
        let diskReadTotal: MetricReading
        let diskWriteTotal: MetricReading
        let threadCount: Int32?
        let cpuTotalSeconds: MetricReading?
        let architecture: ProcessArchitecture
        let category: ProcessCategory
    }

    private struct CachedLaunchDiscovery {
        let refreshedAt: Date
        let result: LaunchDiscoveryResult
    }

    private struct CachedUserDiscovery {
        let refreshedAt: Date
        let result: UserDiscoveryResult
    }

    private struct CachedBundleMetadata {
        let bundleID: String?
        let title: String
        let executablePath: String?
    }

    /// Name and executable path are read once per ProcessIdentity and evicted with the identity.
    private struct CachedProcessText {
        let name: String
        let path: String?
    }

    /// The process table is read up to this many entries per sample; beyond it the snapshot is incomplete.
    static let maximumPIDCount = 16_384
    static let processEnumerationCapDetail = "Process enumeration stopped at the \(maximumPIDCount)-process cap of KERN_PROC_ALL; processes beyond the cap were not read."
    static let processIdentityOmissionDetail = "Process enumeration omitted processes whose identity could not be revalidated."
    private static let processTableAttempts = 4
    private static let applicationBundlePathCacheLimit = 4_096

    /// Mach absolute-time to nanosecond factor (125/3 on Apple Silicon, 1/1 on Intel). Read once.
    private static let machTimebase: (numer: UInt64, denom: UInt64)? = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.numer > 0, info.denom > 0 else { return nil }
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    /// Reads kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical. Nil when the sysctl fails.
    static func kernelMemoryPressureLevel() -> Int32? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size else { return nil }
        return level
    }

    private static let bundleMetadataCacheLimit = 256

    /// Core classes do not change while the app runs, so the device tree is read once per process.
    private static let hostProcessorTopology: ProcessorTopology? = ProcessorTopologyReader.read()

    private let advancedCollector: (any AdvancedMetricsCollecting)?
    private let memoryPressureLevelReader: @Sendable () -> Int32?
    private let ioReportCollector: IOReportCollector?
    private let hardwareSpecReader: HardwareSpecReader?
    private let powerCollector: (@Sendable (ComponentPowerReadings?, Date) -> SystemPowerSnapshot)?
    private let regularAppPIDsProvider: (@Sendable () -> Set<Int32>)?
    private var systemCounters = CounterDeltaTracker<CounterKey>()
    private var processCounters = CounterDeltaTracker<ProcessCounterKey>()
    private var helperCounterReadings: [ProcessCounterKey: HelperCounterReading] = [:]
    private var processTextCache: [ProcessIdentity: CachedProcessText] = [:]
    /// Keyed by standardized executable path; nil records a path with no enclosing .app bundle.
    private var applicationBundlePathCache: [String: String?] = [:]
    private var networkCounterTracker = NetworkInterfaceCounterTracker()
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pressureLevel: MemoryPressureLevel?
    private var pressureTimestamp: Date?
    private var cachedLaunchDiscovery: CachedLaunchDiscovery?
    private var cachedUserDiscovery: CachedUserDiscovery?
    private var bundleMetadataCache: [String: CachedBundleMetadata] = [:]
    private var bundleMetadataOrder: [String] = []

    public init(advancedCollector: (any AdvancedMetricsCollecting)? = nil,
                memoryPressureLevelReader: (@Sendable () -> Int32?)? = nil) {
        self.init(advancedCollector: advancedCollector,
                  memoryPressureLevelReader: memoryPressureLevelReader,
                  ioReportCollector: nil,
                  hardwareSpecReader: nil,
                  powerCollector: nil,
                  regularAppPIDsProvider: nil)
    }

    init(advancedCollector: (any AdvancedMetricsCollecting)? = nil,
         memoryPressureLevelReader: (@Sendable () -> Int32?)? = nil,
         ioReportCollector: IOReportCollector?,
         hardwareSpecReader: HardwareSpecReader?,
         powerCollector: (@Sendable (ComponentPowerReadings?, Date) -> SystemPowerSnapshot)?,
         regularAppPIDsProvider: (@Sendable () -> Set<Int32>)?) {
        self.advancedCollector = advancedCollector
        self.memoryPressureLevelReader = memoryPressureLevelReader ?? { Self.kernelMemoryPressureLevel() }
        self.ioReportCollector = ioReportCollector
        self.hardwareSpecReader = hardwareSpecReader
        self.powerCollector = powerCollector
        self.regularAppPIDsProvider = regularAppPIDsProvider
    }

    public func collect(at timestamp: Date) async -> MonitoringSnapshot {
        startMemoryPressureSourceIfNeeded()

        let advanced = await advancedCollector?.collectAdvancedMetrics(at: timestamp) ?? AdvancedMetricsSnapshot()
        let cpu = collectCPU(at: timestamp)
        let memory = collectMemory(at: timestamp)
        let disk = collectDisk(at: timestamp)
        let network = collectNetwork(at: timestamp)
        let regularAppPIDs = regularAppPIDsProvider?()
        let processResult = collectProcesses(at: timestamp,
                                             capacityCores: cpu.capacityCores,
                                             supplementedMetrics: advanced.perProcessSystemMetrics,
                                             regularAppPIDs: regularAppPIDs)
        let rawProcesses = processResult.processes
        let processIncompleteDetail = processResult.incompleteDetail
        let baseProcesses = linkProcesses(rawProcesses)
        let isHealthyNetworkStream = advanced.capabilities[.processNetwork]?.available == true
            && advanced.idleZeroInterval != nil
        let processes = baseProcesses.map { process in
            var values = advanced.perProcess[process.id] ?? [:]
            if values[.processGPUTime] == nil {
                values[.processGPUTime] = Self.missingAdvancedReading(.processGPUTime, unit: .seconds,
                                                                      timestamp: timestamp, snapshot: advanced,
                                                                      hasProvider: advancedCollector != nil)
            }
            if isHealthyNetworkStream, let zeroInterval = advanced.idleZeroInterval {
                let idleReading = Self.idleNetworkReading(for: process.id, interval: zeroInterval,
                                                          timestamp: timestamp)
                for kind in [MetricKind.processNetwork, .processNetworkReceive, .processNetworkTransmit]
                where values[kind] == nil {
                    values[kind] = idleReading
                }
            } else {
                if values[.processNetwork] == nil {
                    values[.processNetwork] = Self.missingAdvancedReading(.processNetwork, unit: .bytesPerSecond,
                                                                          timestamp: timestamp, snapshot: advanced,
                                                                          hasProvider: advancedCollector != nil)
                }
                if values[.processNetworkReceive] == nil {
                    values[.processNetworkReceive] = Self.missingAdvancedReading(.processNetworkReceive,
                        unit: .bytesPerSecond, timestamp: timestamp, snapshot: advanced,
                        hasProvider: advancedCollector != nil)
                }
                if values[.processNetworkTransmit] == nil {
                    values[.processNetworkTransmit] = Self.missingAdvancedReading(.processNetworkTransmit,
                        unit: .bytesPerSecond, timestamp: timestamp, snapshot: advanced,
                        hasProvider: advancedCollector != nil)
                }
            }
            return ProcessSnapshot(id: process.id, parentIdentity: process.parentIdentity,
                                   childIdentities: process.childIdentities, name: process.name,
                                   executablePath: process.executablePath, ownerUID: process.ownerUID,
                                   isCurrentUser: process.isCurrentUser, cpuPercent: process.cpuPercent,
                                   memoryBytes: process.memoryBytes,
                                   diskReadBytesPerSecond: process.diskReadBytesPerSecond,
                                   diskWriteBytesPerSecond: process.diskWriteBytesPerSecond,
                                   diskReadTotalBytes: process.diskReadTotalBytes,
                                   diskWriteTotalBytes: process.diskWriteTotalBytes,
                                   advancedMetrics: values, parentPID: process.parentPID,
                                   parentExecutablePath: process.parentExecutablePath,
                                   threadCount: process.threadCount,
                                   cpuTotalSeconds: process.cpuTotalSeconds,
                                   architecture: process.architecture,
                                   category: process.category)
        }
        let groups = buildProcessGroups(processes, timestamp: timestamp, regularAppPIDs: regularAppPIDs)
        let inventory = discoverLaunchEntries(processes: processes, at: timestamp)
        let sessions = discoverUsers(at: timestamp)

        let ioReport = ioReportCollector?.sample(at: timestamp)
        var advancedReadings = advanced.system
        var nativeCapabilityOverrides: [MetricKind: MetricAvailability] = [:]

        if let gpuPercent = ioReport?.gpuUtilizationPercent {
            advancedReadings[.gpu] = MetricReading(value: gpuPercent, unit: .percent,
                                                   timestamp: timestamp,
                                                   measurementInterval: ioReport?.interval)
            nativeCapabilityOverrides[.gpu] = MetricAvailability(available: true)
        }

        let collectedPower: SystemPowerSnapshot?
        if let powerCollector {
            let basePower = powerCollector(ioReport?.components, timestamp)
            if basePower.primaryPowerWatts?.value == nil,
               let fallbackEnergy = advanced.system[.energy],
               fallbackEnergy.value != nil {
                collectedPower = SystemPowerSnapshot(
                    systemPowerWatts: basePower.systemPowerWatts,
                    componentPowerWatts: fallbackEnergy,
                    adapterPowerWatts: basePower.adapterPowerWatts,
                    batteryPowerWatts: basePower.batteryPowerWatts,
                    cpuPowerWatts: basePower.cpuPowerWatts,
                    gpuPowerWatts: basePower.gpuPowerWatts,
                    anePowerWatts: basePower.anePowerWatts,
                    dramPowerWatts: basePower.dramPowerWatts,
                    powerSource: basePower.powerSource,
                    batteryPercent: basePower.batteryPercent,
                    batteryCharging: basePower.batteryCharging,
                    batteryTimeRemainingMinutes: basePower.batteryTimeRemainingMinutes,
                    adapterMaxWatts: basePower.adapterMaxWatts,
                    thermalState: basePower.thermalState
                )
            } else {
                collectedPower = basePower
            }
            if let primaryPower = collectedPower?.primaryPowerWatts, primaryPower.value != nil {
                advancedReadings[.energy] = primaryPower
                nativeCapabilityOverrides[.energy] = MetricAvailability(available: true)
            }
        } else {
            collectedPower = nil
        }

        if advancedReadings[.gpu] == nil {
            advancedReadings[.gpu] = MetricReading(unavailable: .percent, timestamp: timestamp,
                                                   reason: .unsupported)
        }
        if advancedReadings[.energy] == nil {
            advancedReadings[.energy] = MetricReading(unavailable: .watts, timestamp: timestamp,
                                                     reason: .unsupported)
        }

        let primaryNIC = network.interfaces.first(where: { $0.isUp && $0.includedInTotals })
            ?? network.interfaces.first(where: \.isUp)
        let hardware = hardwareSpecReader?.read(primaryNetworkInterface: primaryNIC)

        let system = SystemMetricsSnapshot(
            capacityCores: cpu.capacityCores,
            cpuPercent: cpu.total,
            perCoreCPUPercent: cpu.perCore,
            memoryUsedBytes: memory.used,
            memoryAvailableBytes: memory.available,
            memoryTotalBytes: memory.total,
            memoryAppBytes: memory.app,
            memoryWiredBytes: memory.wired,
            memoryCompressedBytes: memory.compressed,
            memoryCachedFilesBytes: memory.cachedFiles,
            memoryPressure: memory.pressure,
            swapUsedBytes: memory.swapUsed,
            swapTotalBytes: memory.swapTotal,
            diskReadBytesPerSecond: disk.readRate,
            diskWriteBytesPerSecond: disk.writeRate,
            networkReceiveBytesPerSecond: network.receiveRate,
            networkTransmitBytesPerSecond: network.transmitRate,
            networkInterfaces: network.interfaces,
            processorTopology: Self.hostProcessorTopology,
            power: collectedPower,
            hardware: hardware)

        let capabilities: [MetricKind: MetricAvailability] = [
            .totalCPU: Self.availability(for: cpu.total),
            .perCoreCPU: Self.availability(for: cpu.perCore),
            .physicalMemory: Self.availability(for: memory.used),
            .memoryPressure: MetricAvailability(available: memory.pressure.level != nil,
                                                reason: memory.pressure.unavailableReason),
            .swap: Self.availability(for: memory.swapUsed),
            .diskThroughput: Self.availability(for: [disk.readRate, disk.writeRate]),
            .networkThroughput: Self.availability(for: [network.receiveRate, network.transmitRate]),
            .processes: MetricAvailability(available: processResult.complete,
                                          reason: processResult.complete ? nil : .collectionFailed,
                                          detail: processIncompleteDetail),
            .startupItems: Self.availability(for: inventory.startupCoverage),
            .services: Self.availability(for: inventory.serviceCoverage),
            .userSessions: Self.availability(for: sessions.coverage),
            .history: MetricAvailability(available: false, reason: .notCollected),
            .gpu: advanced.capabilities[.gpu] ?? Self.availability(for: advancedReadings[.gpu]),
            .energy: advanced.capabilities[.energy] ?? Self.availability(for: advancedReadings[.energy]),
            .processGPUTime: advanced.capabilities[.processGPUTime]
                ?? Self.availability(for: processes.first?.advancedMetrics[.processGPUTime]),
            .processNetwork: advanced.capabilities[.processNetwork]
                ?? Self.availability(for: processes.first?.advancedMetrics[.processNetwork]),
            .processNetworkReceive: advanced.capabilities[.processNetworkReceive]
                ?? Self.availability(for: processes.first?.advancedMetrics[.processNetworkReceive]),
            .processNetworkTransmit: advanced.capabilities[.processNetworkTransmit]
                ?? Self.availability(for: processes.first?.advancedMetrics[.processNetworkTransmit]),
        ]

        var allCapabilities = capabilities
        allCapabilities.merge(advanced.capabilities) { _, incoming in incoming }
        allCapabilities.merge(nativeCapabilityOverrides) { _, native in native }
        let coverage: [String: DiscoveryCoverage] = [
            "processes": DiscoveryCoverage(complete: processResult.complete,
                                           reasons: processIncompleteDetail.map { [$0] } ?? []),
            "startupItems": inventory.startupCoverage,
            "services": inventory.serviceCoverage,
            "users": sessions.coverage,
        ]

        return MonitoringSnapshot(timestamp: timestamp, system: system, processes: processes,
                                  processGroups: groups, startupItems: inventory.startupItems,
                                  services: inventory.services, users: sessions.users,
                                  discoveryCoverage: coverage, capabilities: allCapabilities,
                                  advancedMetrics: advancedReadings)
    }

    private func collectCPU(at timestamp: Date) -> (capacityCores: Int, total: MetricReading, perCore: [MetricReading]) {
        var coreCount: natural_t = 0
        var infoCount: mach_msg_type_number_t = 0
        var info: processor_info_array_t?
        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                         &coreCount, &info, &infoCount)
        guard result == KERN_SUCCESS, let info, coreCount > 0 else {
            let unavailable = MetricReading(unavailable: .percent, timestamp: timestamp,
                                            reason: .collectionFailed, detail: "host_processor_info failed: \(result)")
            return (max(1, ProcessInfo.processInfo.activeProcessorCount), unavailable, [unavailable])
        }
        defer {
            let address = vm_address_t(bitPattern: info)
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size)
            vm_deallocate(mach_task_self_, address, size)
        }

        var perCore: [MetricReading] = []
        var totalActive: UInt64 = 0
        var totalTicks: UInt64 = 0
        var failure: MetricReading?
        for core in 0..<Int(coreCount) {
            let base = core * Int(CPU_STATE_MAX)
            let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let system = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            let idle = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            let active = user + system + nice
            let total = active + idle
            let totalResult = systemCounters.update(total, for: .coreTotal(core), at: timestamp)
            let activeResult = systemCounters.update(active, for: .coreActive(core), at: timestamp)
            if case let .delta(totalDelta, _) = totalResult,
               case let .delta(activeDelta, _) = activeResult,
               totalDelta > 0, activeDelta <= totalDelta {
                perCore.append(MetricReading(value: Double(activeDelta) / Double(totalDelta) * 100,
                                             unit: .percent, timestamp: timestamp))
                totalActive += activeDelta
                totalTicks += totalDelta
            } else {
                let reason = totalResult.unavailableReason ?? activeResult.unavailableReason ?? .collectionFailed
                let preferred = MetricReading(unavailable: .percent, timestamp: timestamp, reason: reason)
                perCore.append(preferred)
                if failure == nil { failure = preferred }
            }
        }

        let capacity = Int(coreCount)
        let systemTotal: MetricReading
        if perCore.count == capacity, perCore.allSatisfy(\.isAvailable), totalTicks > 0 {
            systemTotal = MetricReading(value: Double(totalActive) / Double(totalTicks) * 100,
                                        unit: .percent, timestamp: timestamp)
        } else {
            systemTotal = failure ?? MetricReading(unavailable: .percent, timestamp: timestamp,
                                                   reason: .warmingUp)
        }
        return (capacity, systemTotal, perCore)
    }

    private func collectMemory(at timestamp: Date) -> (used: MetricReading, available: MetricReading,
                                                       total: MetricReading, pressure: MemoryPressureSnapshot,
                                                       swapUsed: MetricReading, swapTotal: MetricReading,
                                                       app: MetricReading, wired: MetricReading,
                                                       compressed: MetricReading, cachedFiles: MetricReading) {
        var physicalBytes: UInt64 = 0
        var physicalLength = MemoryLayout<UInt64>.size
        let physicalResult = sysctlbyname("hw.memsize", &physicalBytes, &physicalLength, nil, 0)
        var pageSize: vm_size_t = 0
        let pageResult = host_page_size(mach_host_self(), &pageSize)
        var stats = vm_statistics64_data_t()
        var statsCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let statsResult = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(statsCount)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &statsCount)
            }
        }
        let memoryOK = physicalResult == 0 && pageResult == KERN_SUCCESS && statsResult == KERN_SUCCESS
        let memoryUsed: MetricReading
        let memoryAvailable: MetricReading
        let memoryTotal: MetricReading
        let memoryApp: MetricReading
        let memoryWired: MetricReading
        let memoryCompressed: MetricReading
        let memoryCachedFiles: MetricReading
        if memoryOK, physicalBytes > 0 {
            let breakdown = Self.memoryBreakdown(
                physicalBytes: physicalBytes,
                pageBytes: UInt64(pageSize),
                internalPages: UInt64(stats.internal_page_count),
                purgeablePages: UInt64(stats.purgeable_count),
                wirePages: UInt64(stats.wire_count),
                compressorPages: UInt64(stats.compressor_page_count),
                externalPages: UInt64(stats.external_page_count))
            memoryAvailable = MetricReading(value: Double(breakdown.availableBytes), unit: .bytes, timestamp: timestamp)
            memoryTotal = MetricReading(value: Double(physicalBytes), unit: .bytes, timestamp: timestamp)
            memoryUsed = MetricReading(value: Double(breakdown.usedBytes), unit: .bytes, timestamp: timestamp)
            memoryApp = MetricReading(value: Double(breakdown.appBytes), unit: .bytes, timestamp: timestamp)
            memoryWired = MetricReading(value: Double(breakdown.wiredBytes), unit: .bytes, timestamp: timestamp)
            memoryCompressed = MetricReading(value: Double(breakdown.compressedBytes), unit: .bytes, timestamp: timestamp)
            memoryCachedFiles = MetricReading(value: Double(breakdown.cachedFilesBytes), unit: .bytes, timestamp: timestamp)
        } else {
            let reason: MetricUnavailableReason = physicalResult == 0 ? .collectionFailed : .permissionDenied
            memoryUsed = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryAvailable = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryTotal = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryApp = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryWired = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryCompressed = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
            memoryCachedFiles = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: reason)
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapResult = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        let swapUsed: MetricReading
        let swapTotal: MetricReading
        if swapResult == 0 {
            swapUsed = MetricReading(value: Double(swap.xsu_used), unit: .bytes, timestamp: timestamp)
            swapTotal = MetricReading(value: Double(swap.xsu_total), unit: .bytes, timestamp: timestamp)
        } else {
            swapUsed = MetricReading(unavailable: .bytes, timestamp: timestamp,
                                     reason: .collectionFailed, detail: "vm.swapusage returned errno \(errno)")
            swapTotal = MetricReading(unavailable: .bytes, timestamp: timestamp,
                                      reason: .collectionFailed, detail: "vm.swapusage returned errno \(errno)")
        }

        return (memoryUsed, memoryAvailable, memoryTotal, resolveMemoryPressure(at: timestamp),
                swapUsed, swapTotal, memoryApp, memoryWired, memoryCompressed, memoryCachedFiles)
    }

    /// The OS-reported level is the baseline on every sample. Dispatch events refine it between samples:
    /// an event that already reported the same level keeps its (fresher) timestamp.
    /// Unavailable only when the sysctl fails and no event has arrived yet.
    private func resolveMemoryPressure(at timestamp: Date) -> MemoryPressureSnapshot {
        if let raw = memoryPressureLevelReader(), let level = Self.memoryPressureLevel(fromSysctl: raw) {
            if pressureLevel != level {
                pressureLevel = level
                pressureTimestamp = timestamp
            } else if pressureTimestamp == nil {
                pressureTimestamp = timestamp
            }
        }
        if let pressureLevel, let pressureTimestamp {
            return MemoryPressureSnapshot(level: pressureLevel, timestamp: pressureTimestamp)
        }
        return MemoryPressureSnapshot(unavailable: timestamp, reason: .collectionFailed)
    }

    static func memoryPressureLevel(fromSysctl raw: Int32) -> MemoryPressureLevel? {
        switch raw {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return nil
        }
    }

    private func collectDisk(at timestamp: Date) -> (readRate: MetricReading, writeRate: MetricReading) {
        guard let totals = diskByteTotals() else {
            let unavailable = MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp,
                                            reason: .collectionFailed, detail: "IOKit block-storage counters unavailable")
            systemCounters.remove(.diskRead)
            systemCounters.remove(.diskWrite)
            return (unavailable, unavailable)
        }
        let read = systemCounters.update(totals.read, for: .diskRead, at: timestamp)
            .reading(unit: .bytesPerSecond, timestamp: timestamp) { value, elapsed in Double(value) / elapsed }
        let write = systemCounters.update(totals.write, for: .diskWrite, at: timestamp)
            .reading(unit: .bytesPerSecond, timestamp: timestamp) { value, elapsed in Double(value) / elapsed }
        return (read, write)
    }

    private func diskByteTotals() -> (read: UInt64, write: UInt64)? {
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var read: UInt64 = 0
        var write: UInt64 = 0
        var found = false
        var visited = 0
        var service = IOIteratorNext(iterator)
        while service != 0 && visited < 128 {
            let currentService = service
            defer { IOObjectRelease(currentService) }
            visited += 1
            if let property = IORegistryEntryCreateCFProperty(currentService, "Statistics" as CFString,
                                                              kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let readCount = property["Bytes (Read)"] as? NSNumber,
               let writeCount = property["Bytes (Write)"] as? NSNumber {
                read &+= readCount.uint64Value
                write &+= writeCount.uint64Value
                found = true
            }
            service = IOIteratorNext(iterator)
        }
        if service != 0 { IOObjectRelease(service) }
        return found ? (read, write) : nil
    }

    private func collectNetwork(at timestamp: Date) -> (receiveRate: MetricReading, transmitRate: MetricReading,
                                                        interfaces: [NetworkInterfaceSnapshot]) {
        do {
            let result = networkCounterTracker.collect(try NetworkInterfaceReader.read(), at: timestamp)
            return (result.receiveRate, result.transmitRate, result.interfaces)
        } catch {
            networkCounterTracker.clear()
            let unavailable = MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp,
                                            reason: .collectionFailed, detail: String(describing: error))
            return (unavailable, unavailable, [])
        }
    }

    private func collectProcesses(at timestamp: Date,
                                  capacityCores: Int,
                                  supplementedMetrics: [ProcessIdentity: CollectedProcessSystemMetrics] = [:],
                                  regularAppPIDs: Set<Int32>? = nil)
        -> (processes: [RawProcess], complete: Bool, incompleteDetail: String?) {
        let table: ProcessTable
        switch Self.readProcessTable() {
        case let .success(value):
            table = value
        case let .failure(failure):
            return ([], false, failure.detail)
        }

        var records: [RawProcess] = []
        records.reserveCapacity(table.entries.count)
        var identities = Set<ProcessIdentity>()
        var identityCoverage = ProcessIdentityCoverage()

        for entry in table.entries {
            let rawPID = entry.kp_proc.p_pid
            // Zombies have exited and hold no task or resources; their reads fail, which would surface
            // as collection failures and history gaps for a process that is already gone.
            guard rawPID > 0, Int32(entry.kp_proc.p_stat) != SZOMB else { continue }
            let identity = Self.identity(of: entry)
            let parentPID = entry.kp_eproc.e_ppid
            let ownerUID = UInt32(entry.kp_eproc.e_ucred.cr_uid)
            let kernelName = Self.fixedCString(entry.kp_proc.p_comm)
            let supplement = supplementedMetrics[identity]
            let pFlag = UInt32(bitPattern: entry.kp_proc.p_flag)
            let architecture: ProcessArchitecture = (pFlag & UInt32(P_TRANSLATED)) != 0
                ? .rosetta
                : {
                    #if arch(arm64)
                    return .appleSilicon
                    #else
                    return .intel
                    #endif
                }()

            var task = proc_taskinfo()
            let taskSize = proc_pidinfo(rawPID, PROC_PIDTASKINFO, 0, &task,
                                        Int32(MemoryLayout<proc_taskinfo>.size))
            let taskAvailable = taskSize == MemoryLayout<proc_taskinfo>.size
            let taskErrno = errno
            let cpuReading: MetricReading
            let threadCount: Int32?
            let cpuTotalSeconds: MetricReading?
            let resolvedCPUNanos: UInt64?
            let cpuCapturedAt: Date?
            if taskAvailable, let timebase = Self.machTimebase {
                // proc_taskinfo CPU times are Mach absolute-time ticks, not nanoseconds.
                let ticks = task.pti_total_user &+ task.pti_total_system
                resolvedCPUNanos = Self.nanoseconds(fromMachTicks: ticks, timebase: timebase)
                cpuCapturedAt = nil
                threadCount = task.pti_threadnum
            } else if let helperNanos = supplement?.cpuTotalNanoseconds {
                resolvedCPUNanos = helperNanos
                cpuCapturedAt = supplement?.capturedAt
                threadCount = supplement?.threadCount
            } else {
                resolvedCPUNanos = nil
                cpuCapturedAt = nil
                threadCount = supplement?.threadCount
            }
            if let cpuNanos = resolvedCPUNanos {
                cpuTotalSeconds = MetricReading(value: Double(cpuNanos) / 1_000_000_000,
                                                unit: .seconds, timestamp: timestamp)
                cpuReading = processRateReading(cpuNanos, for: .cpu(identity), capturedAt: cpuCapturedAt,
                                                tick: timestamp, unit: .percent) { value, elapsed in
                    guard capacityCores > 0 else { return 0 }
                    return Double(value) / elapsed / 1_000_000_000 / Double(capacityCores) * 100
                }
            } else {
                processCounters.remove(.cpu(identity))
                let reason: MetricUnavailableReason = taskAvailable ? .collectionFailed
                    : (taskErrno == EPERM ? .permissionDenied : .collectionFailed)
                cpuReading = MetricReading(unavailable: .percent, timestamp: timestamp, reason: reason)
                cpuTotalSeconds = MetricReading(unavailable: .seconds, timestamp: timestamp, reason: reason)
            }

            var usage = rusage_info_v4()
            let usageStatus = withUnsafeMutableBytes(of: &usage) { bytes in
                proc_pid_rusage(rawPID, RUSAGE_INFO_V4,
                                bytes.baseAddress!.assumingMemoryBound(to: rusage_info_t?.self))
            }
            let usageErrno = errno
            let usageAvailable = usageStatus == 0
            let resolvedMemoryBytes: UInt64? = usageAvailable
                ? usage.ri_phys_footprint
                : (supplement?.memoryBytes ?? (taskAvailable ? task.pti_resident_size : nil))
            let resolvedDiskRead: UInt64? = usageAvailable ? usage.ri_diskio_bytesread : supplement?.diskReadBytes
            let resolvedDiskWrite: UInt64? = usageAvailable ? usage.ri_diskio_byteswritten : supplement?.diskWriteBytes
            // Helper disk counters are timed at their capture; local reads at the tick.
            let diskCapturedAt: Date? = usageAvailable ? nil : supplement?.capturedAt

            let fallbackReason: MetricUnavailableReason = usageErrno == EPERM ? .permissionDenied : .collectionFailed
            let memoryReading: MetricReading
            if let resolvedMemoryBytes {
                memoryReading = MetricReading(value: Double(resolvedMemoryBytes), unit: .bytes, timestamp: timestamp)
            } else {
                memoryReading = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: fallbackReason)
            }
            let diskReadTotal: MetricReading
            let diskReadRate: MetricReading
            if let resolvedDiskRead {
                diskReadTotal = MetricReading(value: Double(resolvedDiskRead), unit: .bytes, timestamp: timestamp)
                diskReadRate = processRateReading(resolvedDiskRead, for: .diskRead(identity), capturedAt: diskCapturedAt,
                                                  tick: timestamp, unit: .bytesPerSecond) { Double($0) / $1 }
            } else {
                processCounters.remove(.diskRead(identity))
                diskReadTotal = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: fallbackReason)
                diskReadRate = MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp, reason: fallbackReason)
            }
            let diskWriteTotal: MetricReading
            let diskWriteRate: MetricReading
            if let resolvedDiskWrite {
                diskWriteTotal = MetricReading(value: Double(resolvedDiskWrite), unit: .bytes, timestamp: timestamp)
                diskWriteRate = processRateReading(resolvedDiskWrite, for: .diskWrite(identity), capturedAt: diskCapturedAt,
                                                   tick: timestamp, unit: .bytesPerSecond) { Double($0) / $1 }
            } else {
                processCounters.remove(.diskWrite(identity))
                diskWriteTotal = MetricReading(unavailable: .bytes, timestamp: timestamp, reason: fallbackReason)
                diskWriteRate = MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp, reason: fallbackReason)
            }

            // Revalidation detects PID reuse during this sample. If the PID is gone or now belongs to another
            // start time, the task and resource reads above may describe a different process, so they are dropped.
            guard identityCoverage.include(listed: identity, revalidation: Self.revalidateIdentity(of: rawPID)) else {
                processCounters.remove(.cpu(identity))
                processCounters.remove(.diskRead(identity))
                processCounters.remove(.diskWrite(identity))
                continue
            }
            let text = processText(for: identity, pid: rawPID, kernelName: kernelName,
                                   fallbackPath: supplement?.executablePath)
            let category = Self.classifyProcessCategory(pid: rawPID, ownerUID: ownerUID,
                                                        executablePath: text.path,
                                                        regularAppPIDs: regularAppPIDs)
            records.append(RawProcess(identity: identity, parentPID: parentPID,
                                      name: text.name,
                                      path: text.path, ownerUID: ownerUID,
                                      cpu: cpuReading, memory: memoryReading,
                                      diskReadRate: diskReadRate, diskWriteRate: diskWriteRate,
                                      diskReadTotal: diskReadTotal, diskWriteTotal: diskWriteTotal,
                                      threadCount: threadCount,
                                      cpuTotalSeconds: cpuTotalSeconds,
                                      architecture: architecture,
                                      category: category))
            identities.insert(identity)
        }
        let liveCounterKeys = Set(identities.flatMap {
            [ProcessCounterKey.cpu($0), .diskRead($0), .diskWrite($0)]
        })
        processCounters.retain(liveCounterKeys)
        helperCounterReadings = helperCounterReadings.filter { liveCounterKeys.contains($0.key) }
        processTextCache = processTextCache.filter { identities.contains($0.key) }

        let incompleteDetail: String?
        if table.truncatedAtCap {
            incompleteDetail = Self.processEnumerationCapDetail
        } else if !identityCoverage.complete {
            incompleteDetail = Self.processIdentityOmissionDetail
        } else {
            incompleteDetail = nil
        }
        return (records, incompleteDetail == nil, incompleteDetail)
    }

    /// Rate of a per-process monotonic counter. A local read is timed at the collection tick. A helper value with a
    /// capture time is timed at that capture, because the helper refreshes asynchronously: a reused capture returns
    /// its stored reading (not 0 %), and a new one is rated over the true time between captures (not a 2x spike).
    private func processRateReading(_ value: UInt64, for key: ProcessCounterKey, capturedAt: Date?, tick: Date,
                                    unit: MetricUnit,
                                    valueTransform: (UInt64, TimeInterval) -> Double) -> MetricReading {
        guard let capturedAt else {
            return processCounters.update(value, for: key, at: tick)
                .reading(unit: unit, timestamp: tick, valueTransform: valueTransform)
        }
        if let stored = helperCounterReadings[key], stored.capturedAt == capturedAt {
            return stored.reading
        }
        let reading = processCounters.update(value, for: key, at: capturedAt)
            .reading(unit: unit, timestamp: capturedAt, valueTransform: valueTransform)
        helperCounterReadings[key] = HelperCounterReading(capturedAt: capturedAt, reading: reading)
        return reading
    }

    private enum ProcessEnumerationFailure: Error {
        case sysctl(Int32)
        case unstable

        var detail: String {
            switch self {
            case let .sysctl(code):
                return "Process enumeration failed: sysctl KERN_PROC_ALL returned errno \(code)."
            case .unstable:
                return "Process enumeration could not read a stable process table."
            }
        }
    }

    private struct ProcessTable {
        let entries: [kinfo_proc]
        /// True when the table reached maximumPIDCount, so processes beyond the cap were not read.
        let truncatedAtCap: Bool
    }

    /// Lists every process with one KERN_PROC_ALL sysctl. Unlike proc_pidinfo, this needs no per-process
    /// privilege, so processes owned by other users are included.
    private static func readProcessTable() -> Result<ProcessTable, ProcessEnumerationFailure> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let entrySize = MemoryLayout<kinfo_proc>.stride
        for attempt in 1...processTableAttempts {
            var requiredBytes = 0
            let sizeStatus = mib.withUnsafeMutableBufferPointer { name in
                sysctl(name.baseAddress, u_int(name.count), nil, &requiredBytes, nil, 0)
            }
            guard sizeStatus == 0 else { return .failure(.sysctl(errno)) }

            // Headroom absorbs processes started between the sizing call and the read.
            let estimated = requiredBytes / entrySize
            let capacity = min(maximumPIDCount, estimated + estimated / 8 + 64)
            let atCap = capacity == maximumPIDCount
            var table = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            var bytes = capacity * entrySize
            let readStatus = table.withUnsafeMutableBytes { buffer in
                mib.withUnsafeMutableBufferPointer { name in
                    sysctl(name.baseAddress, u_int(name.count), buffer.baseAddress, &bytes, nil, 0)
                }
            }
            if readStatus != 0 {
                let code = errno
                switch HelperProcessMetricsReader.decideFailedTableRead(errno: code, bytesReturned: bytes,
                                                                        bufferBytes: capacity * entrySize,
                                                                        entrySize: entrySize, atCap: atCap) {
                case let .truncated(entries):
                    guard let kept = HelperProcessMetricsReader.truncatedTableEntries(Array(table.prefix(entries))) else {
                        return .failure(.sysctl(code))
                    }
                    return .success(ProcessTable(entries: kept, truncatedAtCap: true))
                case .retry where attempt < processTableAttempts:
                    continue
                case .retry, .failure:
                    return .failure(.sysctl(code))
                }
            }
            let filled = min(bytes / entrySize, capacity)
            if filled < capacity {
                return .success(ProcessTable(entries: Array(table.prefix(filled)), truncatedAtCap: false))
            }
            if atCap {
                return .success(ProcessTable(entries: table, truncatedAtCap: true))
            }
            // The table may have grown past the buffer, so the next attempt sizes it again.
        }
        return .failure(.unstable)
    }

    private static func identity(of entry: kinfo_proc) -> ProcessIdentity {
        ProcessIdentity(pid: entry.kp_proc.p_pid,
                        startTime: ProcessStartTime(secondsSinceEpoch: Int64(entry.kp_proc.p_un.__p_starttime.tv_sec),
                                                    microseconds: Int32(entry.kp_proc.p_un.__p_starttime.tv_usec)))
    }

    /// Identities for every live process in the same KERN_PROC_ALL table that collectProcesses reads, so
    /// processes owned by other users (including root's) are covered. Zombies and pid <= 0 are skipped.
    /// A failed or unstable read returns no identities with a detail; a table cut at the cap keeps its identities.
    nonisolated static func processIdentityLookup() -> ProcessIdentityLookup {
        switch readProcessTable() {
        case let .failure(failure):
            return ProcessIdentityLookup(identities: [:], failureDetail: failure.detail)
        case let .success(table):
            var identities: [Int32: ProcessIdentity] = [:]
            identities.reserveCapacity(table.entries.count)
            for entry in table.entries {
                let pid = entry.kp_proc.p_pid
                guard pid > 0, Int32(entry.kp_proc.p_stat) != SZOMB else { continue }
                identities[pid] = identity(of: entry)
            }
            return ProcessIdentityLookup(identities: identities,
                                         failureDetail: table.truncatedAtCap ? processEnumerationCapDetail : nil)
        }
    }

    /// Re-reads one PID through KERN_PROC_PID, which also succeeds for other users' processes.
    /// A missing PID returns success with no record, so that case is reported as gone, not as a failure.
    private static func revalidateIdentity(of pid: pid_t) -> ProcessIdentityCoverage.Revalidation {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let status = mib.withUnsafeMutableBufferPointer { name in
            sysctl(name.baseAddress, u_int(name.count), &entry, &size, nil, 0)
        }
        if status != 0 {
            return errno == ESRCH || errno == ENOENT ? .gone : .unreadable
        }
        guard size == MemoryLayout<kinfo_proc>.size, entry.kp_proc.p_pid == pid else { return .gone }
        return .identity(identity(of: entry))
    }

    /// Name and path are read at most once per ProcessIdentity; evicted with the identity in collectProcesses.
    private func processText(for identity: ProcessIdentity, pid: pid_t, kernelName: String,
                             fallbackPath: String? = nil) -> CachedProcessText {
        if let cached = processTextCache[identity], cached.path != nil || fallbackPath == nil {
            return cached
        }
        let path = processPath(pid) ?? fallbackPath
        let text = CachedProcessText(name: Self.processName(executablePath: path, kernelName: kernelName),
                                     path: path)
        processTextCache[identity] = text
        return text
    }

    nonisolated static func classifyProcessCategory(pid: Int32,
                                                    ownerUID: UInt32?,
                                                    executablePath: String?,
                                                    regularAppPIDs: Set<Int32>?) -> ProcessCategory {
        if let regularAppPIDs, regularAppPIDs.contains(pid) {
            return .application
        }
        if let ownerUID, ownerUID == 0 || ownerUID < 500 {
            return .system
        }
        if let path = executablePath {
            if path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/")
                || path.hasPrefix("/usr/sbin/") || path.hasPrefix("/sbin/") {
                return .system
            }
            if regularAppPIDs == nil, Self.isTopLevelApplicationExecutable(path) {
                return .application
            }
        }
        return .background
    }

    private nonisolated static func isTopLevelApplicationExecutable(_ path: String) -> Bool {
        guard path.contains(".app/Contents/MacOS/") else { return false }
        let lower = path.lowercased()
        if lower.contains("/contents/frameworks/") || lower.contains("/contents/xpcservices/")
            || lower.contains("/contents/plugins/") || lower.contains("/contents/library/") {
            return false
        }
        return path.hasPrefix("/Applications/") || path.hasPrefix("/Users/")
    }

    /// The executable's last path component is the full name. The kernel's p_comm is truncated to MAXCOMLEN,
    /// so it is only the fallback when no executable path is available.
    static func processName(executablePath: String?, kernelName: String) -> String {
        if let executablePath {
            let lastComponent = (executablePath as NSString).lastPathComponent
            if !lastComponent.isEmpty { return lastComponent }
        }
        return kernelName
    }

    /// Converts Mach absolute-time ticks to nanoseconds as ticks * numer / denom, split so the
    /// intermediate product cannot overflow for any realistic counter. Saturates instead of wrapping.
    static func nanoseconds(fromMachTicks ticks: UInt64, timebase: (numer: UInt64, denom: UInt64)) -> UInt64 {
        let whole = ticks / timebase.denom
        let remainder = ticks % timebase.denom
        let (wholeNanos, wholeOverflow) = whole.multipliedReportingOverflow(by: timebase.numer)
        let (remainderNanos, remainderOverflow) = remainder.multipliedReportingOverflow(by: timebase.numer)
        guard !wholeOverflow, !remainderOverflow else { return UInt64.max }
        let (total, totalOverflow) = wholeNanos.addingReportingOverflow(remainderNanos / timebase.denom)
        return totalOverflow ? UInt64.max : total
    }

    private func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let size = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard size > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).standardizedFileURL.path
    }

    private func linkProcesses(_ raw: [RawProcess]) -> [ProcessSnapshot] {
        // PIDs are unique within one listing, but a trap here would abort the whole app, so keep the first on any clash.
        let byPID = Dictionary(raw.map { ($0.identity.pid, $0.identity) }, uniquingKeysWith: { first, _ in first })
        let rawByPID = Dictionary(raw.map { ($0.identity.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: raw, by: \.parentPID)
        let currentUID = UInt32(getuid())
        return raw.map { process in
            let parent = byPID[process.parentPID]
            let parentPath = rawByPID[process.parentPID]?.path
            let childIDs = (children[process.identity.pid] ?? []).map(\.identity).sorted { $0.pid < $1.pid }
            return ProcessSnapshot(id: process.identity, parentIdentity: parent,
                                   childIdentities: childIDs, name: process.name,
                                   executablePath: process.path, ownerUID: process.ownerUID,
                                   isCurrentUser: process.ownerUID == currentUID,
                                   cpuPercent: process.cpu, memoryBytes: process.memory,
                                   diskReadBytesPerSecond: process.diskReadRate,
                                   diskWriteBytesPerSecond: process.diskWriteRate,
                                   diskReadTotalBytes: process.diskReadTotal,
                                   diskWriteTotalBytes: process.diskWriteTotal,
                                   parentPID: process.parentPID > 0 ? process.parentPID : nil,
                                   parentExecutablePath: parentPath,
                                   threadCount: process.threadCount,
                                   cpuTotalSeconds: process.cpuTotalSeconds,
                                   architecture: process.architecture,
                                   category: process.category)
        }
    }

    private struct BundleGroupKey: Hashable {
        let bundlePath: String
        let ownerUID: UInt32?
    }

    private func buildProcessGroups(_ processes: [ProcessSnapshot],
                                    timestamp: Date,
                                    regularAppPIDs: Set<Int32>? = nil) -> [ProcessGroupSnapshot] {
        buildGroupsCore(processes, timestamp: timestamp, regularAppPIDs: regularAppPIDs)
    }

    nonisolated static func groupProcessesForTesting(_ processes: [ProcessSnapshot],
                                                     timestamp: Date,
                                                     regularAppPIDs: Set<Int32>? = nil) -> [ProcessGroupSnapshot] {
        var metadataCache: [String: (bundleID: String?, title: String, executablePath: String?)] = [:]
        return buildGroupsStatic(processes, timestamp: timestamp, regularAppPIDs: regularAppPIDs,
                                 bundlePathProvider: { applicationBundlePathStatic($0) }) { path in
            if let cached = metadataCache[path] { return cached }
            let defaultTitle = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let bundle = Bundle(url: URL(fileURLWithPath: path))
            let title = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? defaultTitle
            let result = (bundle?.bundleIdentifier, title, bundle?.executableURL?.standardizedFileURL.path)
            metadataCache[path] = result
            return result
        }
    }

    private func buildGroupsCore(_ processes: [ProcessSnapshot],
                                 timestamp: Date,
                                 regularAppPIDs: Set<Int32>?) -> [ProcessGroupSnapshot] {
        Self.buildGroupsStatic(processes, timestamp: timestamp, regularAppPIDs: regularAppPIDs,
                               bundlePathProvider: { applicationBundlePath($0) }) { path in
            let meta = bundleMetadata(at: path)
            return (meta.bundleID, meta.title, meta.executablePath)
        }
    }

    private nonisolated static func buildGroupsStatic(
        _ processes: [ProcessSnapshot],
        timestamp: Date,
        regularAppPIDs: Set<Int32>?,
        bundlePathProvider: (String) -> String?,
        metadataProvider: (String) -> (bundleID: String?, title: String, executablePath: String?)
    ) -> [ProcessGroupSnapshot] {
        let byID = Dictionary(processes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var appGroups: [BundleGroupKey: (identity: ApplicationHistoryIdentity, mainExecutablePath: String?,
                                          members: [ProcessSnapshot])] = [:]
        var assigned = Set<ProcessIdentity>()

        for process in processes.sorted(by: { $0.id.pid < $1.id.pid }) {
            guard let (bundlePath, bundleID, title, mainExecutablePath) = appRootInfo(for: process, byID: byID,
                                                                                      bundlePathProvider: bundlePathProvider,
                                                                                      metadataProvider: metadataProvider) else {
                continue
            }
            let appID = (bundleID.flatMap { $0.isEmpty ? nil : "bundle:\($0)" }) ?? "bundle:\(bundlePath)"
            let history = ApplicationHistoryIdentity(id: appID, name: title,
                                                     executablePath: bundlePath,
                                                     association: .applicationBundle)
            let key = BundleGroupKey(bundlePath: bundlePath, ownerUID: process.ownerUID)
            if appGroups[key] == nil {
                appGroups[key] = (history, mainExecutablePath, [])
            }
            appGroups[key]?.members.append(process)
            assigned.insert(process.id)
        }

        var output: [ProcessGroupSnapshot] = []
        for (key, group) in appGroups {
            let members = uniqueStaticProcesses(group.members)
            let leader = preferredBundleLeader(from: members, mainExecutablePath: group.mainExecutablePath)
            let category = groupCategory(for: members, leader: leader, association: .applicationBundle,
                                         bundlePath: key.bundlePath, regularAppPIDs: regularAppPIDs)
            output.append(makeStaticGroup(root: leader, title: group.identity.name,
                                          association: .applicationBundle, history: group.identity,
                                          members: members, category: category, timestamp: timestamp))
        }

        for process in processes.sorted(by: { $0.id.pid < $1.id.pid }) where !assigned.contains(process.id) {
            if let parentID = process.parentIdentity, let parent = byID[parentID], isLaunchdStatic(parent) {
                let descendants = sameOwnerStaticDescendants(of: process, byID: byID, assigned: assigned,
                                                             bundlePathProvider: bundlePathProvider,
                                                             metadataProvider: metadataProvider)
                let members = uniqueStaticProcesses([process] + descendants)
                assigned.formUnion(members.map(\.id))
                let history = historyStaticIdentity(for: process, association: .parentProcess)
                let category = groupCategory(for: members, leader: process, association: .parentProcess,
                                             bundlePath: nil, regularAppPIDs: regularAppPIDs)
                output.append(makeStaticGroup(root: process, title: process.name,
                                              association: .parentProcess, history: history,
                                              members: members, category: category, timestamp: timestamp))
            } else {
                assigned.insert(process.id)
                let history = historyStaticIdentity(for: process, association: .standalone)
                let category = groupCategory(for: [process], leader: process, association: .standalone,
                                             bundlePath: nil, regularAppPIDs: regularAppPIDs)
                output.append(makeStaticGroup(root: process, title: process.name,
                                              association: .standalone, history: history,
                                              members: [process], category: category, timestamp: timestamp))
            }
        }
        return output.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private nonisolated static func preferredBundleLeader(from members: [ProcessSnapshot],
                                                          mainExecutablePath: String?) -> ProcessSnapshot {
        if let mainExecutablePath,
           let exact = members.first(where: { $0.executablePath == mainExecutablePath }) {
            return exact
        }
        if let topLevel = members.first(where: {
            guard let path = $0.executablePath?.lowercased() else { return false }
            return !path.contains("/contents/frameworks/")
                && !path.contains("/contents/xpcservices/")
                && !path.contains("/contents/plugins/")
        }) {
            return topLevel
        }
        return members[0]
    }

    private nonisolated static func groupCategory(for members: [ProcessSnapshot],
                                                  leader: ProcessSnapshot,
                                                  association: ProcessGroupAssociation,
                                                  bundlePath: String?,
                                                  regularAppPIDs: Set<Int32>?) -> ProcessCategory {
        if let regularAppPIDs, members.contains(where: { regularAppPIDs.contains($0.id.pid) }) {
            return .application
        }
        if members.contains(where: { $0.category == .application }) {
            return .application
        }
        if association == .applicationBundle,
           regularAppPIDs == nil,
           let bundlePath,
           !bundlePath.hasPrefix("/System/"),
           (leader.ownerUID ?? 501) >= 500 {
            return .application
        }
        if leader.category == .system {
            return .system
        }
        return .background
    }

    private nonisolated static func sameOwnerStaticDescendants(
        of root: ProcessSnapshot,
        byID: [ProcessIdentity: ProcessSnapshot],
        assigned: Set<ProcessIdentity>,
        bundlePathProvider: (String) -> String?,
        metadataProvider: (String) -> (bundleID: String?, title: String, executablePath: String?)
    ) -> [ProcessSnapshot] {
        var descendants: [ProcessSnapshot] = []
        var queue = root.childIdentities
        var visited = Set<ProcessIdentity>()
        while let next = queue.popLast() {
            guard visited.insert(next).inserted, !assigned.contains(next), let child = byID[next],
                  child.ownerUID == root.ownerUID else { continue }
            if appRootInfo(for: child, byID: byID, bundlePathProvider: bundlePathProvider,
                           metadataProvider: metadataProvider) != nil { continue }
            descendants.append(child)
            queue.append(contentsOf: child.childIdentities)
        }
        return descendants
    }

    private nonisolated static func uniqueStaticProcesses(_ processes: [ProcessSnapshot]) -> [ProcessSnapshot] {
        var seen = Set<ProcessIdentity>()
        return processes.filter { seen.insert($0.id).inserted }
    }

    private nonisolated static func makeStaticGroup(root: ProcessSnapshot, title: String,
                                                    association: ProcessGroupAssociation,
                                                    history: ApplicationHistoryIdentity,
                                                    members: [ProcessSnapshot],
                                                    category: ProcessCategory,
                                                    timestamp: Date) -> ProcessGroupSnapshot {
        ProcessGroupSnapshot(
            id: root.id, title: title, ownerUID: root.ownerUID, executablePath: history.executablePath,
            association: association, historyIdentity: history,
            members: members.map(\.id),
            cpuPercent: combineRates(members.map(\.cpuPercent), unit: .percent, timestamp: timestamp),
            memoryBytes: combineRates(members.map(\.memoryBytes), unit: .bytes, timestamp: timestamp),
            diskReadBytesPerSecond: combineRates(members.map(\.diskReadBytesPerSecond),
                                                 unit: .bytesPerSecond, timestamp: timestamp),
            diskWriteBytesPerSecond: combineRates(members.map(\.diskWriteBytesPerSecond),
                                                  unit: .bytesPerSecond, timestamp: timestamp),
            networkReceiveBytesPerSecond: combineRates(members.map { $0.advancedMetrics[.processNetworkReceive] ??
                MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp, reason: .unsupported) },
                unit: .bytesPerSecond, timestamp: timestamp),
            networkTransmitBytesPerSecond: combineRates(members.map { $0.advancedMetrics[.processNetworkTransmit] ??
                MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp, reason: .unsupported) },
                unit: .bytesPerSecond, timestamp: timestamp),
            category: category)
    }

    private nonisolated static func appRootInfo(
        for process: ProcessSnapshot,
        byID: [ProcessIdentity: ProcessSnapshot],
        bundlePathProvider: (String) -> String?,
        metadataProvider: (String) -> (bundleID: String?, title: String, executablePath: String?)
    ) -> (bundlePath: String, bundleID: String?, title: String, executablePath: String?)? {
        var current: ProcessSnapshot? = process
        var visited = Set<ProcessIdentity>()
        while let candidate = current, visited.insert(candidate.id).inserted {
            if let path = candidate.executablePath, let bundlePath = bundlePathProvider(path) {
                let metadata = metadataProvider(bundlePath)
                return (bundlePath, metadata.bundleID, metadata.title, metadata.executablePath)
            }
            guard let parentID = candidate.parentIdentity, let parent = byID[parentID],
                  parent.ownerUID == candidate.ownerUID else { break }
            current = parent
        }
        return nil
    }

    private nonisolated static func applicationBundlePathStatic(_ executablePath: String) -> String? {
        let components = (executablePath as NSString).pathComponents
        guard let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(components.prefix(index + 1)))
    }

    private nonisolated static func historyStaticIdentity(for process: ProcessSnapshot,
                                                          association: ProcessGroupAssociation) -> ApplicationHistoryIdentity {
        let path = process.executablePath
        let stable = path.map { "executable:\($0)" }
            ?? "process:\(process.id.pid):\(process.id.startTime.secondsSinceEpoch):\(process.id.startTime.microseconds)"
        return ApplicationHistoryIdentity(id: stable, name: process.name,
                                          executablePath: path, association: association)
    }

    private nonisolated static func isLaunchdStatic(_ process: ProcessSnapshot) -> Bool {
        process.id.pid == 1 || process.executablePath == "/sbin/launchd" || process.name == "launchd"
    }

    private func bundleMetadata(at bundlePath: String) -> CachedBundleMetadata {
        if let cached = bundleMetadataCache[bundlePath] { return cached }
        let bundle = Bundle(url: URL(fileURLWithPath: bundlePath))
        let bundleID = bundle?.bundleIdentifier
        let defaultTitle = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
        let title = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? defaultTitle
        let execPath = bundle?.executableURL?.standardizedFileURL.path
        let metadata = CachedBundleMetadata(bundleID: bundleID, title: title, executablePath: execPath)
        if bundleMetadataOrder.count >= Self.bundleMetadataCacheLimit {
            let evicted = bundleMetadataOrder.removeFirst()
            bundleMetadataCache.removeValue(forKey: evicted)
        }
        bundleMetadataOrder.append(bundlePath)
        bundleMetadataCache[bundlePath] = metadata
        return metadata
    }

    /// Executable paths come from processPath, which already standardizes them, so they are only split here.
    /// Results are memoized per path; the cache is cleared whole when it reaches its size cap.
    private func applicationBundlePath(_ executablePath: String) -> String? {
        if let cached = applicationBundlePathCache[executablePath] { return cached }
        let bundlePath = Self.applicationBundlePathStatic(executablePath)
        if applicationBundlePathCache.count >= Self.applicationBundlePathCacheLimit {
            applicationBundlePathCache.removeAll(keepingCapacity: true)
        }
        applicationBundlePathCache[executablePath] = .some(bundlePath)
        return bundlePath
    }

    private static func missingAdvancedReading(_ kind: MetricKind, unit: MetricUnit, timestamp: Date,
                                               snapshot: AdvancedMetricsSnapshot,
                                               hasProvider: Bool) -> MetricReading {
        if let capability = snapshot.capabilities[kind], !capability.available {
            return MetricReading(unavailable: unit, timestamp: timestamp,
                                 reason: capability.reason ?? .notCollected, detail: capability.detail)
        }
        return MetricReading(unavailable: unit, timestamp: timestamp,
                             reason: hasProvider ? .notCollected : .unsupported)
    }

    /// The current process snapshot proves it remained alive through collection; its start must predate the interval.
    nonisolated static func processLifetimeCoversNetworkInterval(_ identity: ProcessIdentity,
                                                                 interval: DateInterval) -> Bool {
        guard interval.duration > 0, interval.duration.isFinite else { return false }
        let startedAt = Date(timeIntervalSince1970: Double(identity.startTime.secondsSinceEpoch)
                             + Double(identity.startTime.microseconds) / 1_000_000)
        return startedAt <= interval.start
    }

    nonisolated static func idleNetworkReading(for identity: ProcessIdentity, interval: DateInterval,
                                               timestamp: Date) -> MetricReading {
        guard processLifetimeCoversNetworkInterval(identity, interval: interval) else {
            return MetricReading(unavailable: .bytesPerSecond, timestamp: timestamp, reason: .notCollected,
                                 detail: "Process began after the network measurement interval.")
        }
        return MetricReading(value: 0, unit: .bytesPerSecond, timestamp: interval.end,
                             measurementInterval: interval)
    }

    private static func fixedCString<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { bytes in
            let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
    }

    private nonisolated static func isRoutineLifecycleUnavailability(_ reason: MetricUnavailableReason?) -> Bool {
        switch reason {
        case .warmingUp, .processExited, .identityChanged:
            return true
        default:
            return false
        }
    }

    private nonisolated static func intervalsMatchWithinJitter(_ lhs: DateInterval, _ rhs: DateInterval) -> Bool {
        abs(lhs.start.timeIntervalSince(rhs.start)) <= 0.05 && abs(lhs.end.timeIntervalSince(rhs.end)) <= 0.05
    }

    nonisolated static func combineRates(_ readings: [MetricReading], unit: MetricUnit,
                                         timestamp: Date) -> MetricReading {
        guard !readings.isEmpty else {
            return MetricReading(unavailable: unit, timestamp: timestamp, reason: .notCollected)
        }
        let availableValues = readings.compactMap(\.value)
        let unavailableReadings = readings.filter { !$0.isAvailable }
        let nonRoutineUnavailableCount = unavailableReadings.filter {
            !isRoutineLifecycleUnavailability($0.unavailableReason)
        }.count
        var isPartial = readings.contains(where: \.isPartial)
            || (!availableValues.isEmpty && nonRoutineUnavailableCount > 0)
        guard !availableValues.isEmpty else {
            let unavailable = unavailableReadings.first(where: {
                $0.unavailableReason == .permissionDenied
                    || $0.unavailableReason == .collectionFailed
                    || $0.unavailableReason == .sleepGap
            }) ?? unavailableReadings.first(where: { $0.unavailableReason == .counterReset })
                ?? unavailableReadings.first(where: {
                    $0.unavailableReason == .processExited || $0.unavailableReason == .identityChanged
                }) ?? unavailableReadings.first
            return MetricReading(unavailable: unit, timestamp: timestamp,
                                 reason: unavailable?.unavailableReason ?? .collectionFailed,
                                 detail: unavailable?.detail, isPartial: isPartial)
        }
        let total = availableValues.reduce(0, +)
        let availableReadings = readings.filter(\.isAvailable)
        let measurementInterval: DateInterval?
        if let firstInterval = availableReadings.first?.measurementInterval,
           availableReadings.allSatisfy({
               if let other = $0.measurementInterval {
                   return intervalsMatchWithinJitter(firstInterval, other)
               }
               return false
           }) {
            measurementInterval = firstInterval
        } else {
            measurementInterval = nil
        }
        let hasExplicitMeasurementInterval = availableReadings.contains { $0.measurementInterval != nil }
        let hasIncompatibleMeasurementIntervals = hasExplicitMeasurementInterval && measurementInterval == nil
        if hasIncompatibleMeasurementIntervals { isPartial = true }
        var details = readings.compactMap(\.detail)
        if nonRoutineUnavailableCount > 0 {
            details.append("Partial: \(nonRoutineUnavailableCount) of \(readings.count) members unavailable")
        }
        if hasIncompatibleMeasurementIntervals {
            details.append("Some rate contributors have missing or incompatible measurement intervals")
        }
        var seenDetails = Set<String>()
        let detail = details.filter { seenDetails.insert($0).inserted }.joined(separator: "; ")
        return MetricReading(value: total, unit: unit, timestamp: timestamp,
                             detail: detail.isEmpty ? nil : detail, isPartial: isPartial,
                             measurementInterval: measurementInterval)
    }

    private func startMemoryPressureSourceIfNeeded() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                             queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [weak self, weak source] in
            guard let rawEvents = source?.data.rawValue else { return }
            Task { await self?.receiveMemoryPressure(rawEvents) }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func receiveMemoryPressure(_ rawEvents: UInt) {
        let events = DispatchSource.MemoryPressureEvent(rawValue: rawEvents)
        if events.contains(.critical) { pressureLevel = .critical }
        else if events.contains(.warning) { pressureLevel = .warning }
        else if events.contains(.normal) { pressureLevel = .normal }
        pressureTimestamp = Date()
    }

    private func discoverLaunchEntries(processes: [ProcessSnapshot], at timestamp: Date) -> LaunchDiscoveryResult {
        let refreshInterval: TimeInterval = 30
        if let cachedLaunchDiscovery {
            let age = timestamp.timeIntervalSince(cachedLaunchDiscovery.refreshedAt)
            if age >= 0, age < refreshInterval {
                let runningPaths = Set(processes.compactMap(\.executablePath))
                func refreshState(_ entries: [DiscoveredEntrySnapshot]) -> [DiscoveredEntrySnapshot] {
                    entries.map { entry in
                        let isRunning = cachedLaunchDiscovery.result.programPaths[entry.id]
                            .map(runningPaths.contains) ?? false
                        return DiscoveredEntrySnapshot(id: entry.id, kind: entry.kind, name: entry.name,
                                                       path: entry.path, ownerUID: entry.ownerUID,
                                                       state: isRunning ? .running : .unknown,
                                                       detail: entry.detail)
                    }
                }
                return LaunchDiscoveryResult(
                    startupItems: refreshState(cachedLaunchDiscovery.result.startupItems),
                    services: refreshState(cachedLaunchDiscovery.result.services),
                    startupCoverage: cachedLaunchDiscovery.result.startupCoverage,
                    serviceCoverage: cachedLaunchDiscovery.result.serviceCoverage,
                    programPaths: cachedLaunchDiscovery.result.programPaths)
            }
        }
        let result = LaunchDiscovery.collect(processes: processes)
        cachedLaunchDiscovery = CachedLaunchDiscovery(refreshedAt: timestamp, result: result)
        return result
    }

    private func discoverUsers(at timestamp: Date) -> UserDiscoveryResult {
        let refreshInterval: TimeInterval = 20
        if let cachedUserDiscovery {
            let age = timestamp.timeIntervalSince(cachedUserDiscovery.refreshedAt)
            if age >= 0, age < refreshInterval { return cachedUserDiscovery.result }
        }
        let result = UserDiscovery.collect()
        cachedUserDiscovery = CachedUserDiscovery(refreshedAt: timestamp, result: result)
        return result
    }

    /// Splits physical memory the way Activity Monitor does. App memory is internal pages that are not
    /// purgeable; cached files are file-backed plus purgeable pages. `used` is App + Wired + Compressed,
    /// clamped to physical memory. The four categories are each clamped to physical memory as well.
    static func memoryBreakdown(physicalBytes: UInt64, pageBytes: UInt64,
                                internalPages: UInt64, purgeablePages: UInt64,
                                wirePages: UInt64, compressorPages: UInt64,
                                externalPages: UInt64)
        -> (usedBytes: UInt64, availableBytes: UInt64,
            appBytes: UInt64, wiredBytes: UInt64, compressedBytes: UInt64, cachedFilesBytes: UInt64) {
        func bytes(_ pages: UInt64) -> UInt64 {
            let (raw, overflow) = pages.multipliedReportingOverflow(by: pageBytes)
            return overflow ? physicalBytes : min(physicalBytes, raw)
        }
        let nonReclaimableInternal = internalPages - min(internalPages, purgeablePages)
        let appBytes = bytes(nonReclaimableInternal)
        let wiredBytes = bytes(wirePages)
        let compressedBytes = bytes(compressorPages)
        let cachedFilesBytes = bytes(externalPages + purgeablePages)
        let usedBytes = min(physicalBytes, appBytes + wiredBytes + compressedBytes)
        return (usedBytes, physicalBytes - usedBytes, appBytes, wiredBytes, compressedBytes, cachedFilesBytes)
    }

    /// Capability for a discovery source. An incomplete source carries its reasons as the detail.
    private static func availability(for coverage: DiscoveryCoverage) -> MetricAvailability {
        guard !coverage.complete else { return MetricAvailability(available: true) }
        let joined = coverage.reasons.joined(separator: "; ")
        let detail = joined.isEmpty ? "Collection was incomplete." : joined
        let limit = 600
        let shortened = detail.count > limit ? String(detail.prefix(limit)) + "..." : detail
        return MetricAvailability(available: false, reason: .collectionFailed, detail: shortened)
    }

    private static func availability(for reading: MetricReading?) -> MetricAvailability {
        guard let reading else { return MetricAvailability(available: false, reason: .notCollected) }
        return MetricAvailability(available: reading.isAvailable,
                                  reason: reading.unavailableReason, detail: reading.detail)
    }

    private static func availability(for readings: [MetricReading]) -> MetricAvailability {
        guard !readings.isEmpty else { return MetricAvailability(available: false, reason: .notCollected) }
        guard readings.allSatisfy(\.isAvailable) else {
            let unavailable = readings.first(where: { !$0.isAvailable })
            return MetricAvailability(available: false, reason: unavailable?.unavailableReason ?? .collectionFailed,
                                      detail: unavailable?.detail)
        }
        return MetricAvailability(available: true)
    }
}
