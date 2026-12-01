@testable import SwiftConfigs
import XCTest

final class SyncedConfigStoreTests: XCTestCase {

    private var failures = FailureRecorder()
    private var cacheConflicts: [String] = []
    private var defaultConflictHandler = CacheClaim.onConflict

    override func setUp() {
        super.setUp()
        failures = FailureRecorder()
        ConfigSystem.bootstrap([.default: InMemoryConfigStore()], errorHandler: failures.record)
        cacheConflicts = []
        defaultConflictHandler = CacheClaim.onConflict
        CacheClaim.onConflict = { [unowned self] in cacheConflicts.append($0) }
    }

    override func tearDown() {
        CacheClaim.onConflict = defaultConflictHandler
        XCTAssertTrue(cacheConflicts.isEmpty, "\(cacheConflicts)")
        super.tearDown()
    }

    // MARK: - Cached

    func testCachedValueSurvivesRestartAndDroppedKeyDisappears() throws {
        let disk = InMemoryConfigStore(["unrelated": "keep"])

        let source = SnapshotConfigStore()
        withExtendedLifetime(SyncedConfigStore.cached(source, in: .prefix("backend.", store: disk))) {
            source.push(["flag": "on", "limit": "5"])
        }
        XCTAssertEqual(disk.get("backend.flag"), "on")
        XCTAssertEqual(disk.get("backend.limit"), "5")

        let restartedSource = SnapshotConfigStore()
        let restarted = SyncedConfigStore.cached(restartedSource, in: .prefix("backend.", store: disk))
        XCTAssertEqual(try restarted.get("flag"), "on")
        XCTAssertEqual(try restarted.get("limit"), "5")
        XCTAssertTrue(try restarted.exists("limit"))
        XCTAssertEqual(restarted.keys(), ["flag", "limit"])

        restartedSource.push(["flag": "off"])

        XCTAssertEqual(try restarted.get("flag"), "off")
        XCTAssertNil(try restarted.get("limit"))
        XCTAssertFalse(try restarted.exists("limit"))
        XCTAssertEqual(disk.values, ["backend.flag": "off", "unrelated": "keep"])
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testCachedKeyReadsThroughConfigSystem() {
        let disk = InMemoryConfigStore(["backend.limit": "5"])
        let source = SnapshotConfigStore()
        ConfigSystem.bootstrap([.default: SyncedConfigStore.cached(source, in: .prefix("backend.", store: disk))], errorHandler: failures.record)
        let key = ROConfigKey<Int>("limit", in: .default, default: 0)

        XCTAssertEqual(Configs()[key], 5)

        source.push(["limit": "10"])
        XCTAssertEqual(Configs()[key], 10)

        source.push([:])
        XCTAssertEqual(Configs()[key], 0)
        XCTAssertNil(disk.get("backend.limit"))
    }

    func testCachedStoreIsWritableOnlyThroughItsSource() {
        let readOnlySource = SyncedConfigStore.cached(SnapshotConfigStore(), in: InMemoryConfigStore())
        XCTAssertFalse(readOnlySource.isWritable)
        XCTAssertThrowsError(try readOnlySource.set("1", for: "limit"))

        let source = InMemoryConfigStore()
        let cache = InMemoryConfigStore()
        let writable = SyncedConfigStore.cached(source, in: cache)
        XCTAssertNoThrow(try writable.set("1", for: "limit"))
        XCTAssertEqual(source.get("limit"), "1")
        XCTAssertEqual(cache.get("limit"), "1")
    }

    // MARK: - Cache ownership

    func testSecondLiveCachedStoreOverSameCacheIsReported() {
        let disk = InMemoryConfigStore()
        let source = SnapshotConfigStore()

        withExtendedLifetime(SyncedConfigStore.cached(SnapshotConfigStore(), in: .prefix("backend.", store: disk))) {
            withExtendedLifetime(SyncedConfigStore.cached(source, in: .prefix("backend.", store: disk))) {
                source.push(["flag": "on"])
            }
        }

        XCTAssertEqual(cacheConflicts.count, 1)
        cacheConflicts.removeAll()
    }

    func testNestedPrefixesOverSameStorageAreReported() {
        let disk = InMemoryConfigStore()
        let source = SnapshotConfigStore()

        withExtendedLifetime(SyncedConfigStore.cached(SnapshotConfigStore(), in: .prefix("backend.", store: disk))) {
            withExtendedLifetime(SyncedConfigStore.cached(source, in: .prefix("backend.v2.", store: disk))) {
                source.push(["flag": "on"])
            }
        }

        XCTAssertEqual(cacheConflicts.count, 1)
        cacheConflicts.removeAll()
    }

    func testUserDefaultsSuiteIsIdentifiedByName() throws {
        let suite = "swift-configs-tests.cache-ownership"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let source = SnapshotConfigStore()
        let first = try XCTUnwrap(UserDefaultsConfigStore(suiteName: suite))
        let second = try XCTUnwrap(UserDefaultsConfigStore(suiteName: suite))

        withExtendedLifetime(SyncedConfigStore.cached(SnapshotConfigStore(), in: .prefix("backend.", store: first))) {
            withExtendedLifetime(SyncedConfigStore.cached(source, in: .prefix("backend.", store: second))) {
                source.push(["flag": "on"])
            }
        }

        XCTAssertEqual(cacheConflicts.count, 1)
        cacheConflicts.removeAll()
    }

    func testDisjointPrefixesAreNotReported() {
        let disk = InMemoryConfigStore()
        let source = SnapshotConfigStore()

        withExtendedLifetime(SyncedConfigStore.cached(SnapshotConfigStore(), in: .prefix("a.", store: disk))) {
            withExtendedLifetime(SyncedConfigStore.cached(source, in: .prefix("b.", store: disk))) {
                source.push(["flag": "on"])
            }
        }
    }

    func testReplacedCachedStoreIsNotReported() {
        let disk = InMemoryConfigStore()
        let source = SnapshotConfigStore()
        var replaced: SyncedConfigStore? = .cached(SnapshotConfigStore(), in: .prefix("backend.", store: disk))
        let replacement = SyncedConfigStore.cached(source, in: .prefix("backend.", store: disk))

        replaced = nil
        withExtendedLifetime(replacement) {
            source.push(["flag": "on"])
        }

        XCTAssertNil(replaced)
        XCTAssertEqual(disk.get("backend.flag"), "on")
    }

    // MARK: - Synced

    func testReadWritesMissingSideAndResolvesConflicts() throws {
        let local = InMemoryConfigStore(["onlyLocal": "a", "both": "local"])
        let cloud = InMemoryConfigStore(["onlyCloud": "b", "both": "cloud"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .secondary, repair: .onRead)

        XCTAssertEqual(try store.get("onlyLocal"), "a")
        XCTAssertEqual(try store.get("onlyCloud"), "b")
        XCTAssertEqual(try store.get("both"), "cloud")

        XCTAssertEqual(local.values, ["onlyLocal": "a", "onlyCloud": "b", "both": "cloud"])
        XCTAssertEqual(cloud.values, local.values)
    }

    func testNewestWinsWithModificationDates() throws {
        let local = InMemoryConfigStore(["score": "10", "score.modifiedAt": "100.0"])
        let cloud = InMemoryConfigStore(["score": "20", "score.modifiedAt": "200.0"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .newest, versioning: .modificationDate, repair: .onRead)

        XCTAssertEqual(try store.get("score"), "20")
        XCTAssertEqual(local.values, cloud.values)
        XCTAssertEqual(store.keys(), ["score"])
    }

    func testNewestPrefersDatedPrimaryOverUndatedSecondary() throws {
        let local = InMemoryConfigStore(["score": "10", "score.modifiedAt": "100.0"])
        let cloud = InMemoryConfigStore(["score": "20"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .newest, versioning: .modificationDate, repair: .onRead)

        XCTAssertEqual(try store.get("score"), "10")
        XCTAssertEqual(cloud.values, local.values)
    }

    func testSetStampsAndRemoveDropsModificationDates() throws {
        let local = InMemoryConfigStore()
        let cloud = InMemoryConfigStore()
        let store = SyncedConfigStore.synced(
            local, cloud,
            resolve: .newest,
            versioning: .modificationDate(now: { Date(timeIntervalSince1970: 100) })
        )

        try store.set("1", for: "score")
        XCTAssertEqual(local.values, ["score": "1", "score.modifiedAt": "100.0"])
        XCTAssertEqual(cloud.values, local.values)

        try store.set(nil, for: "score")
        XCTAssertTrue(local.values.isEmpty)
        XCTAssertTrue(cloud.values.isEmpty)
    }

    func testRemoteChangeIsWrittenBackWithoutObservers() {
        let local = InMemoryConfigStore(["score": "10"])
        let cloud = InMemoryConfigStore(["score": "10"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .secondary)

        withExtendedLifetime(store) {
            try? cloud.set("30", for: "score")
        }

        XCTAssertEqual(local.get("score"), "30")
    }

    func testKeyObserverReceivesResolvedValueOnce() {
        let local = InMemoryConfigStore(["score": "10"])
        let cloud = InMemoryConfigStore(["score": "10"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .secondary)
        var observed: [String?] = []
        let cancellation = store.onChangeOfKey("score") { observed.append($0) }
        defer { cancellation.cancel() }

        try? cloud.set("30", for: "score")

        XCTAssertEqual(observed, ["30"])
        XCTAssertEqual(local.get("score"), "30")
    }

    func testSetWhileObservedIsNotUndoneByRepair() throws {
        let local = InMemoryConfigStore(["score": "10"])
        let cloud = InMemoryConfigStore(["score": "10"])
        let store = SyncedConfigStore.synced(local, cloud, resolve: .secondary)
        var observed: [String?] = []
        let cancellation = store.onChangeOfKey("score") { observed.append($0) }
        defer { cancellation.cancel() }

        try store.set("5", for: "score")

        XCTAssertEqual(observed, ["5"])
        XCTAssertEqual(local.get("score"), "5")
        XCTAssertEqual(cloud.get("score"), "5")
    }

    func testReadOnlySideIsSkippedSilently() throws {
        let remote = SnapshotConfigStore()
        remote.push(["score": "20"])
        let local = InMemoryConfigStore(["score": "10", "localOnly": "x"])
        let store = SyncedConfigStore.synced(local, remote, resolve: .primary)

        XCTAssertEqual(try store.get("score"), "10")
        XCTAssertEqual(try store.get("localOnly"), "x")
        try store.set("15", for: "score")

        XCTAssertEqual(try remote.get("score"), "20")
        XCTAssertEqual(local.get("score"), "15")
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testFetchCompletesAfterBothSides() {
        let store = SyncedConfigStore.synced(InMemoryConfigStore(), InMemoryConfigStore())
        let fetched = expectation(description: "fetch")

        store.fetch { error in
            XCTAssertNil(error)
            fetched.fulfill()
        }

        wait(for: [fetched], timeout: 1)
    }
}
