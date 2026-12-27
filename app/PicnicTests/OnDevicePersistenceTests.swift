import XCTest
import Photos
import BackgroundTasks
import Combine
@testable import Picnic

/// What survives a relaunch: the on-device store, the scanner seeded from it,
/// eviction, the keeper's refill, and the background task request.
@MainActor
final class OnDevicePersistenceTests: XCTestCase {
    final class FakeAsset: PHAsset {
        var fakeID = ""
        override var localIdentifier: String { fakeID }
        override var mediaType: PHAssetMediaType { fakeType }
        var fakeType = PHAssetMediaType.image
    }

    /// Saves real copies, the only claim the scanner and keeper take unprobed.
    private func saveCopies(_ ids: [String]) {
        for id in ids { XCTAssertGreaterThan(WarmThumbCache.store(TestSupport.pixel(), for: id), 0) }
        addTeardownBlock { WarmThumbCache.purge(assetIDs: Set(ids)) }
    }

    private func asset(_ id: String) -> FakeAsset {
        let a = FakeAsset()
        a.fakeID = id
        return a
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("OnDeviceIDs-\(UUID().uuidString).json")
    }

    private func scan(_ scanner: OfflineMonthScanner, ids: [String]) async {
        let month = MonthBucket(year: 2026, month: 1, assets: ids.map(asset))
        scanner.scan(months: [month], isMonthSorted: { _ in false }, isUnsorted: { _ in true })
        while scanner.isScanning { try? await Task.sleep(nanoseconds: 10_000_000) }
        await scanner.waitForCompletion()
    }

    func testStoreRoundTripsAcrossFreshInstance() {
        let url = tempURL()
        let first = OnDeviceStore(url: url)
        first.add(["a", "b", "c"])
        first.remove(["b"])
        XCTAssertEqual(OnDeviceStore(url: url).ids, ["a", "c"])
    }

    /// The grid promised ~150 December photos the deck did not have: it counted
    /// stored ids whose photo iOS had since evicted.
    func testScannerCountsOnlyStoredIDsWithACopyBeforeAnyProbe() {
        let store = OnDeviceStore(url: tempURL())
        store.add(["a", "b", "evicted"])
        saveCopies(["a", "b"])
        let scanner = OfflineMonthScanner(store: store, probe: { _, _ in
            XCTFail("no probe may run before scan")
            return false
        })
        XCTAssertEqual(scanner.availableIDs, ["a", "b"])
        XCTAssertFalse(scanner.showsChecking, "a stored count must not wait on the scan")
    }

    func testEmptyStoreStillShowsChecking() {
        let scanner = OfflineMonthScanner(store: OnDeviceStore(url: tempURL()), probe: { _, _ in false })
        XCTAssertTrue(scanner.showsChecking)
    }

    func testScanProbesEverythingWithoutACopy() async {
        let store = OnDeviceStore(url: tempURL())
        store.add(["stored", "copied"])
        store.addNegatives(["staleNegative"])
        saveCopies(["copied", "staleNegative"])
        let probed = LockedList()
        let scanner = OfflineMonthScanner(store: store, probe: { asset, _ in
            probed.append(asset.localIdentifier)
            return false
        })
        await scan(scanner, ids: ["stored", "copied", "staleNegative", "new"])
        XCTAssertEqual(Set(probed.values), ["stored", "new"], "a photo with a copy needs no probe")
        XCTAssertEqual(scanner.availableIDs, ["copied", "staleNegative"])
        XCTAssertEqual(store.ids, ["copied", "staleNegative"], "a stored id that fails its probe leaves the store")
    }

    /// A video's saved copy is only its poster.
    func testVideoPosterDoesNotCountAsOnDevice() async {
        saveCopies(["clip"])
        let scanner = OfflineMonthScanner(store: OnDeviceStore(url: tempURL()), probe: { _, _ in false })
        let clip = asset("clip")
        clip.fakeType = .video
        scanner.scan(months: [MonthBucket(year: 2026, month: 1, assets: [clip])],
                     isMonthSorted: { _ in false }, isUnsorted: { _ in true })
        await scanner.waitForCompletion()
        XCTAssertEqual(scanner.availableIDs, [])
    }

    func testEvictedStoredPositiveLeavesMemoryAndStore() async {
        let url = tempURL()
        let store = OnDeviceStore(url: url)
        store.add(["kept", "evicted"])
        let scanner = OfflineMonthScanner(store: store, probe: { asset, _ in asset.localIdentifier == "kept" })
        await scan(scanner, ids: ["kept", "evicted"])
        XCTAssertEqual(scanner.availableIDs, ["kept"])
        XCTAssertEqual(OnDeviceStore(url: url).ids, ["kept"])
    }

    func testNewPositivesAndSortedPhotosPersist() async {
        let url = tempURL()
        let store = OnDeviceStore(url: url)
        store.add(["sortedAway"])
        let scanner = OfflineMonthScanner(store: store, probe: { _, _ in true })
        await scan(scanner, ids: ["fresh"])
        XCTAssertEqual(OnDeviceStore(url: url).ids, ["fresh"])
        XCTAssertEqual(scanner.availableIDs, ["fresh"])
    }

    func testRelaunchDoesNotReprobeStoredNegatives() async {
        let url = tempURL()
        let probed = LockedList()
        let first = OfflineMonthScanner(store: OnDeviceStore(url: url), probe: { asset, _ in
            probed.append(asset.localIdentifier)
            return asset.localIdentifier == "yes"
        })
        await scan(first, ids: ["yes", "no1", "no2"])
        XCTAssertEqual(Set(probed.values), ["yes", "no1", "no2"])

        // Relaunch: fresh store + scanner on the same files, one new photo.
        let second = LockedList()
        let relaunched = OfflineMonthScanner(store: OnDeviceStore(url: url), probe: { asset, _ in
            second.append(asset.localIdentifier)
            return false
        })
        await scan(relaunched, ids: ["yes", "no1", "no2", "new"])
        XCTAssertEqual(Set(second.values), ["yes", "new"], "only the stored positive's re-verify and the never-probed photo are probed")
    }

    /// The phone bug (Dec 2026): Feb 2026 wore the downloaded badge with zero
    /// photos ready offline, because the downloader's `completed` log outlived
    /// iOS evicting the photos. A scan given that log re-probes its claims, even
    /// stored negatives, and reports the missing ones so the log can drop them.
    func testRecheckReprobesClaimedNegativesAndReportsMissing() async {
        let url = tempURL()
        let first = OfflineMonthScanner(store: OnDeviceStore(url: url), probe: { _, _ in false })
        await scan(first, ids: ["evicted", "back"])
        XCTAssertEqual(OnDeviceStore(url: url).negativeIDs, ["evicted", "back"])

        let probed = LockedList()
        let scanner = OfflineMonthScanner(store: OnDeviceStore(url: url), probe: { asset, _ in
            probed.append(asset.localIdentifier)
            return asset.localIdentifier == "back"
        })
        var missing: [String] = []
        scanner.onMissing = { missing += $0 }
        let month = MonthBucket(year: 2026, month: 2, assets: ["evicted", "back"].map(asset))
        scanner.scan(months: [month], recheck: ["evicted", "back"], isMonthSorted: { _ in false }, isUnsorted: { _ in true })
        await scanner.waitForCompletion()
        XCTAssertEqual(Set(probed.values), ["evicted", "back"], "claimed photos are re-probed despite stored negatives")
        XCTAssertEqual(missing, ["evicted"])
        XCTAssertEqual(scanner.availableIDs, ["back"])
    }

    func testMarkAvailableTurnsStoredNegativeIntoPositive() async {
        let url = tempURL()
        let store = OnDeviceStore(url: url)
        let scanner = OfflineMonthScanner(store: store, probe: { _, _ in false })
        await scan(scanner, ids: ["a"])
        XCTAssertEqual(OnDeviceStore(url: url).negativeIDs, ["a"])

        scanner.markAvailable(["a"])
        XCTAssertEqual(scanner.availableIDs, ["a"])
        let reloaded = OnDeviceStore(url: url)
        XCTAssertEqual(reloaded.ids, ["a"])
        XCTAssertEqual(reloaded.negativeIDs, [], "a downloaded photo must not stay stored as a negative")
    }

    func testProgressCoversOnlyPhotosWithoutACopy() async {
        let store = OnDeviceStore(url: tempURL())
        store.add(["copied"])
        saveCopies(["copied"])
        let scanner = OfflineMonthScanner(store: store, probe: { _, _ in true })
        var totals: [Int] = []
        let sink = scanner.$progress.sink { if let p = $0 { totals.append(p.total) } }
        defer { sink.cancel() }
        await scan(scanner, ids: ["copied", "n1", "n2"])
        XCTAssertEqual(Set(totals), [2])
        XCTAssertNil(scanner.progress)
        XCTAssertFalse(scanner.showsChecking)
        XCTAssertEqual(scanner.availableIDs, ["copied", "n1", "n2"])
    }

    /// The other half of the phone bug: the keeper counted stored ids as
    /// secured, so it reported 300 and never fetched the evicted ones again.
    func testKeeperRefetchesAStoredPhotoWhoseCopyIsGone() async {
        let store = OnDeviceStore(url: tempURL())
        store.add(["copied", "evicted"])
        saveCopies(["copied"])
        addTeardownBlock { WarmThumbCache.purge(assetIDs: ["evicted"]) }
        let probed = LockedList(), downloaded = LockedList()
        let keeper = OfflineKeeper(store: store, probe: { probed.append($0.localIdentifier); return false }, download: { asset, _ in
            downloaded.append(asset.localIdentifier)
            return await DeckPrefetcher.keepCopy(TestSupport.pixel(), for: asset.localIdentifier)
        })
        let month = MonthBucket(year: 2026, month: 1, assets: ["copied", "evicted"].map(asset))
        var reported: [String] = []
        for _ in 0..<2 {
            _ = await keeper.runInBackground(months: [month], isMonthSorted: { _ in false }, isUnsorted: { _ in true },
                                             onAvailable: { reported += $0 })
        }
        XCTAssertEqual(probed.values, ["evicted"])
        XCTAssertEqual(downloaded.values, ["evicted"], "fetched once, then its copy is enough")
        XCTAssertEqual(reported, ["evicted"])
        XCTAssertEqual(keeper.availableCount, 2)
    }

    func testBackgroundRequestProperties() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let request = OfflineKeeperBackground.makeRequest(now: now)
        XCTAssertEqual(request.identifier, "com.oliverullman.picnic.offlineKeeper")
        XCTAssertTrue(request.requiresNetworkConnectivity)
        XCTAssertFalse(request.requiresExternalPower)
        XCTAssertEqual(request.earliestBeginDate, now.addingTimeInterval(OfflineKeeperBackground.minimumInterval))
    }

    func testPlistDeclaresTaskIdentifierAndProcessingMode() {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertEqual(permitted, [OfflineKeeperBackground.taskIdentifier, OfflineDownloadBackground.taskIdentifier])
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String], ["processing"])
    }

    /// The scan grows the id list while a size read is still running. The
    /// older read's answer must still show (it used to be discarded, leaving
    /// "Checking" up for the whole scan), and a stale read finishing after a
    /// newer one must not overwrite it.
    func testStorageMeterPublishesOlderReadWhileNewerIsPending() async {
        let first = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let meter = OfflineStorageMeter(load: { missing in
            // First read sizes ["a"]; second sizes ["a", "b"] (a not merged yet).
            (missing.count == 1 ? first : second).wait()
            return (Dictionary(uniqueKeysWithValues: missing.map { ($0, Int64(10)) }), 0)
        })
        meter.update(ids: ["a"])
        meter.update(ids: ["a", "b"])
        first.signal()
        await waitUntil { meter.bytes != nil }
        XCTAssertEqual(meter.bytes, 10, "the first read's total must show while the second is still running")
        second.signal()
        await waitUntil { meter.bytes == 20 }
        XCTAssertEqual(meter.bytes, 20)
    }

    /// Polls `condition` for up to 2 s, so a regression fails instead of hanging.
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testStorageMeterIgnoresStaleReadFinishingLast() async {
        let first = DispatchSemaphore(value: 0)
        let meter = OfflineStorageMeter(load: { missing in
            if missing.count == 1 { first.wait() }
            return (Dictionary(uniqueKeysWithValues: missing.map { ($0, Int64(10)) }), 0)
        })
        meter.update(ids: ["a"])
        meter.update(ids: ["a", "b"])
        await waitUntil { meter.bytes != nil }
        XCTAssertEqual(meter.bytes, 20)
        first.signal()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(meter.bytes, 20, "the older read must not replace the newer total")
    }
}

/// Probe closures are @Sendable, so the order they record needs a lock.
private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
