import Foundation
import SwiftData

enum PersistenceController {
    static let schema = Schema([
        AssetSortRecord.self,
        MonthSortMeta.self,
        StreakRecord.self,
        MirrorJobRecord.self,
        ReconcileConfirmJob.self,
        OutfitImportJob.self,
        CompareGroupResolution.self,
    ])

    /// A store that will not open is moved aside, never deleted, then opened
    /// fresh; the swipe journal restores the sort marks into it.
    static let container: ModelContainer = {
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            print("PersistenceController: STORE WOULD NOT OPEN, quarantining and starting fresh: \(error)")
            do {
                let moved = try quarantineStore(at: config.url, stamp: Int(Date().timeIntervalSince1970))
                print("PersistenceController: moved \(moved.map(\.path))")
                return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)])
            } catch {
                fatalError("Failed to create Picnic ModelContainer even after quarantining the store: \(error)")
            }
        }
    }()

    /// Renames the store file and its -shm/-wal siblings to `*.corrupt-<stamp>`; returns the new URLs.
    static func quarantineStore(at url: URL, stamp: Int) throws -> [URL] {
        var moved: [URL] = []
        for suffix in ["", "-shm", "-wal"] {
            let from = URL(fileURLWithPath: url.path + suffix)
            guard FileManager.default.fileExists(atPath: from.path) else { continue }
            let to = URL(fileURLWithPath: from.path + ".corrupt-\(stamp)")
            try FileManager.default.moveItem(at: from, to: to)
            moved.append(to)
        }
        return moved
    }
}
