import Foundation

/// Bulk iCloud downloads stop below this much free space on the phone.
enum FreeSpace {
    static let minimumBytes: Int64 = 1_000_000_000

    /// Free space as iOS Settings counts it (purgeable files included), the
    /// number the Download screen shows. The larger of the two readings
    /// because the purgeable-aware one can come back 0.
    nonisolated static func bytes() -> Int64? {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
            forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return [values?.volumeAvailableCapacity.map(Int64.init), values?.volumeAvailableCapacityForImportantUsage]
            .compactMap { $0 }.max()
    }

    /// Whether `adding` more bytes would leave less than the minimum free.
    nonisolated static func isLow(free: Int64?, adding: Int64 = 0) -> Bool {
        guard let free else { return false }
        return free - adding < minimumBytes
    }
}
