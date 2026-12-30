import XCTest
import Combine
@testable import Picnic

/// Every swipe calls SortStore.setState -> recordActivity. MonthCardView
/// observes SortStore, so any objectWillChange a swipe fires re-renders the
/// month grid behind the open deck mid-animation (the post-swipe freeze).
@MainActor
final class SortStoreStreakTests: XCTestCase {
    func testSwipesOnADayAlreadyCountedPublishNothing() throws {
        let container = try TestSupport.inMemoryContainer()
        let store = SortStore(context: container.mainContext)
        // First sort of the day may legitimately bump the streak.
        try store.setState(.kept, forID: "a", monthKey: "2026-10")
        XCTAssertEqual(store.streakCount, 1)

        var published = 0
        let sub = store.objectWillChange.sink { published += 1 }
        try store.setState(.markedForDelete, forID: "b", monthKey: "2026-10")
        try store.setState(.kept, forID: "c", monthKey: "2026-10")
        sub.cancel()

        XCTAssertEqual(published, 0, "a same-day swipe must not republish SortStore")
        XCTAssertEqual(store.streakCount, 1)
        XCTAssertEqual(store.state(forID: "c"), .kept)
    }
}
