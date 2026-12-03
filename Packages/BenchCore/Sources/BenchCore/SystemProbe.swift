import Foundation

#if canImport(Darwin)
    import Darwin
#endif
#if os(iOS)
    import UIKit
    import os
#endif

/// Reads the device state that goes into every record. Each value that a
/// platform cannot provide is `nil` and is written as JSON null, never as a
/// made-up default.
public enum SystemProbe {
    /// Unix time read from a monotonic clock. The wall clock is read once per
    /// process; after that time advances with ContinuousClock, so an NTP
    /// adjustment in the middle of a run cannot stretch, shrink or reorder
    /// measured intervals. Unix-based values are still needed to line runs up
    /// with powermetrics samples, which are stamped on arrival in unix time.
    public static func now() -> Double {
        let d = Clock.anchorMono.duration(to: ContinuousClock.now)
        return Clock.anchorWall + Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
    }

    private enum Clock {
        static let anchorWall = Date().timeIntervalSince1970
        static let anchorMono = ContinuousClock.now
    }

    public static var deviceKind: String {
        #if os(iOS)
            return "iphone"
        #elseif os(macOS)
            return "mac"
        #else
            return "other"
        #endif
    }

    /// "Mac16,10" on a Mac (hw.model), "iPhone17,3" on an iPhone (hw.machine).
    public static var deviceModel: String {
        #if os(macOS)
            return sysctlString("hw.model") ?? "unknown"
        #elseif canImport(Darwin)
            return sysctlString("hw.machine") ?? "unknown"
        #else
            return "unknown"
        #endif
    }

    public static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
            let name = "iOS"
        #elseif os(macOS)
            let name = "macOS"
        #else
            let name = "other"
        #endif
        return "\(name) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    public static var ramBytes: Int { Int(ProcessInfo.processInfo.physicalMemory) }

    public static var lowPowerMode: Bool {
        #if canImport(Darwin)
            return ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
            return false
        #endif
    }

    public static var thermal: Thermal {
        #if canImport(Darwin)
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: return .nominal
            case .fair: return .fair
            case .serious: return .serious
            case .critical: return .critical
            @unknown default: return .critical
            }
        #else
            // Only reachable on Linux, where BenchCore is compiled for its
            // unit tests and never used to measure anything.
            return .nominal
        #endif
    }

    /// Physical footprint of this process: the number iOS uses to decide when
    /// to kill an app (jetsam), and what Activity Monitor shows as "Memory".
    public static var physFootprint: Int? {
        #if canImport(Darwin)
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? Int(info.phys_footprint) : nil
        #else
            return nil
        #endif
    }

    /// Memory this app can still allocate before iOS kills it. iOS only.
    public static var osAvailableMemory: Int? {
        #if os(iOS)
            return Int(os_proc_available_memory())
        #else
            return nil
        #endif
    }

    /// Battery level 0...1 on iPhone, nil elsewhere or if unknown.
    @MainActor
    public static func batteryLevel() -> Double? {
        #if os(iOS)
            UIDevice.current.isBatteryMonitoringEnabled = true
            let level = UIDevice.current.batteryLevel
            return level < 0 ? nil : Double(level)
        #else
            return nil
        #endif
    }

    #if canImport(Darwin)
        static func sysctlString(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
            return String(cString: buffer)
        }
    #endif

    /// Blocks until the thermal state is nominal, then waits `cooldown`
    /// seconds more. Returns the total wait. Throws on timeout rather than
    /// starting a measurement on a hot chip.
    public static func waitForNominal(cooldown: Double, timeout: Double, poll: Double = 5) async throws -> Double {
        let start = now()
        while thermal != .nominal {
            if now() - start > timeout {
                throw ThermalTimeout(waitedS: now() - start, state: thermal)
            }
            try await Task.sleep(nanoseconds: UInt64(poll * 1e9))
        }
        if cooldown > 0 { try await Task.sleep(nanoseconds: UInt64(cooldown * 1e9)) }
        return now() - start
    }
}

/// Samples phys_footprint on a background thread every `interval` seconds.
///
/// Sampling only between tokens misses the transient peak of a long prefill:
/// the iterator clears MLX's buffer cache right after it, before the harness
/// regains control. That transient is exactly what iOS jetsam reacts to.
public final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0
    private var running = true
    private let thread: Thread

    public init(interval: Double = 0.005) {
        let box = Box()
        thread = Thread {
            while true {
                guard let me = box.sampler else { return }
                if !me.sample() { return }
                Thread.sleep(forTimeInterval: interval)
            }
        }
        box.sampler = self
        thread.stackSize = 1 << 16
        thread.start()
    }

    private final class Box: @unchecked Sendable { weak var sampler: FootprintSampler? }

    /// Returns false once stopped.
    private func sample() -> Bool {
        let v = SystemProbe.physFootprint ?? 0
        lock.lock()
        defer { lock.unlock() }
        if v > peak { peak = v }
        return running
    }

    /// Stops sampling and returns the peak, or nil if the platform has no footprint.
    public func stop() -> Int? {
        _ = sample()
        lock.lock()
        running = false
        let p = peak
        lock.unlock()
        return SystemProbe.physFootprint == nil ? nil : p
    }
}

public struct ThermalTimeout: Error, CustomStringConvertible {
    public var waitedS: Double
    public var state: Thermal
    public var description: String { "thermal state still \(state) after \(Int(waitedS)) s" }
}

/// Append-only JSONL file. Each line is flushed as it is written so a crash
/// (or an iOS jetsam kill) loses at most the record in flight.
public final class JSONLWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    public func write(_ object: RecordObject) throws {
        lock.lock()
        defer { lock.unlock() }
        try handle.write(contentsOf: Data((object.serialized + "\n").utf8))
        try handle.synchronize()
    }
}
