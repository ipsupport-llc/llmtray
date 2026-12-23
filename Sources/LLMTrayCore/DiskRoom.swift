import Foundation

/// The free disk space a model start needs. macOS swaps to the startup
/// disk: a Mac short of memory with no room left for swap files stalls
/// until the kernel's watchdog restarts it (seen with a 16.8 GB model and
/// a full disk). The runtime also refuses to load while memory is pressed
/// and swap can't grow; this catches a nearly full disk before the start.
public enum DiskRoom {
    /// Below this, no model starts: a few swap files' worth.
    public static let minimumBytes: Int64 = 5 << 30

    /// The state's message when a model mustn't start, nil when it may.
    public static func refusal(freeBytes: Int64?) -> String? {
        guard let free = freeBytes, free < minimumBytes else { return nil }
        let gb = String(format: "%.1f", Double(max(0, free)) / 1_073_741_824)
        return "not loaded: only \(gb) GB free on the disk -- macOS needs room there to swap while a model runs; free up some space and try again"
    }

    /// Free space where swap goes: the startup disk's VM volume (the
    /// home folder can be on another disk), as macOS counts it for
    /// something that must be stored (purgeable caches included).
    public static func freeBytes(at url: URL = URL(fileURLWithPath: "/System/Volumes/VM")) -> Int64? {
        for candidate in [url, URL(fileURLWithPath: "/")] {
            guard let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else { continue }
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
            if let plain = values.volumeAvailableCapacity { return Int64(plain) }
        }
        return nil
    }
}
