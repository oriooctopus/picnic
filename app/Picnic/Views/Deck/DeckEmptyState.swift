/// Which empty-deck message to show. Pure so the branch order is testable.
enum DeckEmptyState: Equatable {
    case loading, downloadsMissing, allSorted

    /// Nothing unsorted means the month is sorted out, whatever the download
    /// filters say: "Checking what's downloaded" there is a lie that also
    /// hides that the user is done.
    static func kind(itemsExist: Bool, unsortedCount: Int, loadedOnly: Bool, offlineOnly: Bool,
                     isProbing: Bool, isOnline: Bool) -> DeckEmptyState {
        guard itemsExist, unsortedCount > 0 else { return .allSorted }
        if loadedOnly && (isProbing || isOnline) { return .loading }
        if offlineOnly || loadedOnly { return .downloadsMissing }
        return .allSorted
    }
}
