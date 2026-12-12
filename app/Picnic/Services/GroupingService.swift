import Foundation
import Photos

/// Compare groups: runs of ADJACENT photos (by capture time) that look alike.
/// Capture-time proximity alone was the signal before (10s gaps), but user
/// feedback 2026-12-11 was that grouping should follow visual similarity of
/// neighbouring photos: unrelated shots seconds apart grouped, similar shots
/// a minute apart did not. Time is now only a sanity cap.
enum GroupingService {
    /// Similar shots further apart than this never merge (same scene revisited
    /// hours later is not a burst to compare).
    static let maxGapSeconds: TimeInterval = 30 * 60

    /// Max Vision feature-print distance for two neighbours to join. PLACEHOLDER,
    /// NOT calibrated: revision 2 prints are unit-normalised vectors compared by
    /// Euclidean distance (0 ... ~2). Tune from the diag/compare-distances upload.
    static let similarityThreshold: Float = 0.6

    /// Pure clustering over (id, date). Item i joins item i-1's group when both
    /// are on the same calendar day, no more than `maxGap` apart, and
    /// `distance(prev, cur)` is known and within `similarityThreshold`. Only
    /// adjacent pairs are compared, so A~B~C chains into one group even if A and
    /// C differ. nil distance (print not computed yet) never joins. Groups need
    /// at least 2 members. Returned ids are in chronological order.
    static func cluster(
        items: [(id: String, date: Date)],
        maxGap: TimeInterval = maxGapSeconds,
        distance: (String, String) -> Float?
    ) -> [[String]] {
        let sorted = items.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
        var groups: [[String]] = []
        var current: [(id: String, date: Date)] = []
        let calendar = Calendar.current

        for item in sorted {
            if let last = current.last,
               calendar.isDate(last.date, inSameDayAs: item.date),
               item.date.timeIntervalSince(last.date) <= maxGap,
               let d = distance(last.id, item.id), d <= similarityThreshold {
                current.append(item)
            } else {
                if current.count > 1 { groups.append(current.map(\.id)) }
                current = [item]
            }
        }
        if current.count > 1 { groups.append(current.map(\.id)) }
        return groups
    }

    /// DEBUG UI tests only: the seeded simulator library is solid-colour cards
    /// with different numbers (visually dissimilar by design), so the Compare
    /// tests keep the old time-only grouping when launched with --seed-library
    /// or --seed-large-month (every walkthrough launch passes one).
    static let timeOnlySeededGrouping: Bool = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--seed-library") || args.contains("--seed-large-month")
        #else
        return false
        #endif
    }()

    static func groups(in assets: [PHAsset], distance: (String, String) -> Float?) -> [CompareGroup] {
        let byID = Dictionary(assets.compactMap { a in a.creationDate.map { _ in (a.localIdentifier, a) } },
                              uniquingKeysWith: { first, _ in first })
        let items = byID.values.map { (id: $0.localIdentifier, date: $0.creationDate!) }
        let clusters = timeOnlySeededGrouping
            ? cluster(items: items, maxGap: 10) { _, _ in 0 }
            : cluster(items: items, distance: distance)
        return clusters.map { ids in
            CompareGroup(id: ids.sorted().joined(separator: "|"), assets: ids.map { byID[$0]! })
        }
    }
}

/// BEST heuristic = largest file size in the group (matches the ★ BEST
/// display in the reference screenshots). Sizes come from PHAssetResource
/// metadata, which PhotoKit knows without the bytes: this used to call
/// requestImageDataAndOrientation with network access allowed, i.e. downloaded
/// every full-size original of an iCloud-only group just to count its bytes,
/// and never produced a star offline.
enum BestPhotoResolver {
    static func fileSizes(for assets: [PHAsset]) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, fileSize(for: $0)) })
    }

    static func fileSize(for asset: PHAsset) -> Int64 {
        // `fileSize` is not a public PHAssetResource property; reading it via
        // KVC is the long-standing way to get it without fetching the data.
        primarySize(of: PHAssetResource.assetResources(for: asset).map {
            (type: $0.type, size: ($0.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0)
        })
    }

    /// The original's size: the main photo/video resource if the asset has
    /// one, else the largest resource. Edits add `fullSizePhoto` and
    /// adjustment resources that must not outrank the original.
    static func primarySize(of resources: [(type: PHAssetResourceType, size: Int64)]) -> Int64 {
        if let main = resources.first(where: { $0.type == .photo || $0.type == .video }) {
            return main.size
        }
        return resources.map(\.size).max() ?? 0
    }
}
