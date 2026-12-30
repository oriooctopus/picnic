import Foundation
import SwiftData

// Compile stub so the acceptance tests can be recorded failing first.

struct JournalEvent {
    enum Kind: String { case swipe, group, albumDecision, albumTrim }
    let eventId: String
    let seq: Int
    let kind: Kind
    let at: String
    let itemId: String?
    let state: String?
}

struct LegacySources {
    var swipeJournalURL: URL?
    var albumsDirectory: URL?
    static let none = LegacySources()
}

enum BackupBannerLogic {
    static func count(waiting: [Date], unsupplied: Int, now: Date) -> Int? { nil }
}

@MainActor
final class EventJournal {
    typealias Send = (URLRequest) async throws -> (Data, URLResponse)
    var installId: String { "" }
    var unsupplied: Int { 0 }
    init(url: URL, send: @escaping Send, drainDelay: TimeInterval?, build: String) {}
    func events() -> [JournalEvent] { [] }
    func waiting() -> [JournalEvent] { [] }
    func drain(ignoreBackoff: Bool = false) async {}
}

extension SortStore {
    convenience init(context: ModelContext, journal: EventJournal, legacy: LegacySources) { self.init(context: context) }
    func decideAlbum(_ decision: RemoteDecision?, albumId: String, mediaKey: String) throws {}
    func saveAlbumTrim(_ trim: RemoteTrim, albumId: String, mediaKey: String) throws {}
    func restoreFromServer() async {}
}

extension DeckViewModel {
    var notSaved: Bool { false }
}
