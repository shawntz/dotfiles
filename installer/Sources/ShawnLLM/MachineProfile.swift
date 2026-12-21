import Darwin
import Foundation
import Metal

/// What this Mac brings to running models.
public struct MachineProfile: Equatable, Sendable {
    /// `Apple M5`.
    public var chip: String
    /// `Mac17,2`.
    public var model: String
    public var memoryBytes: Int64
    /// The most memory macOS lets the GPU use. A model and its context have to fit in it.
    public var gpuLimitBytes: Int64

    public init(chip: String, model: String = "", memoryBytes: Int64, gpuLimitBytes: Int64) {
        self.chip = chip
        self.model = model
        self.memoryBytes = memoryBytes
        self.gpuLimitBytes = gpuLimitBytes
    }

    public static func current() -> MachineProfile {
        let memory = Int64(ProcessInfo.processInfo.physicalMemory)
        return MachineProfile(chip: sysctlString("machdep.cpu.brand_string") ?? "Apple silicon",
                              model: sysctlString("hw.model") ?? "",
                              memoryBytes: memory, gpuLimitBytes: gpuLimit(memory: memory))
    }

    /// `iogpu.wired_limit_mb` when somebody set it, else what Metal recommends, else three quarters of the memory
    /// (a virtual machine can have no Metal device).
    private static func gpuLimit(memory: Int64) -> Int64 {
        if let megabytes = sysctlInt("iogpu.wired_limit_mb"), megabytes > 0 { return min(memory, megabytes * 1_048_576) }
        if let recommended = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize, recommended > 0 { return Int64(recommended) }
        return memory / 4 * 3
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func sysctlInt(_ name: String) -> Int64? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        // Some of these are 32-bit. The unused high bytes stay 0, and every Mac here is little-endian.
        return value
    }
}

/// Sizes as people read them, in powers of ten like Finder and Hugging Face.
public enum ByteText {
    public static func short(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if value >= 1e12 { return String(format: "%.1f TB", value / 1e12) }
        if value >= 99.95e9 { return String(format: "%.0f GB", value / 1e9) }
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0f MB", value / 1e6) }
        return String(format: "%.0f KB", max(0, value / 1e3))
    }

    /// Memory is sold in powers of two: a 24 GB Mac has 25.8 billion bytes.
    public static func memory(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_073_741_824).rounded())) GB"
    }
}
