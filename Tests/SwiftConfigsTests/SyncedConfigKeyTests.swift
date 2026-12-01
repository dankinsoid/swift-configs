@testable import SwiftConfigs
import XCTest

final class SyncedConfigKeyTests: XCTestCase {

    private var local = InMemoryConfigStore()
    private var cloud = InMemoryConfigStore()
    private var failures = FailureRecorder()

    override func setUp() {
        super.setUp()
        local = InMemoryConfigStore()
        cloud = InMemoryConfigStore()
        failures = FailureRecorder()
        ConfigSystem.bootstrap([.default: InMemoryConfigStore()], errorHandler: failures.record)
    }

    private func bestScore(
        resolve: ConfigConflictResolver<Int> = .max,
        repair: SyncRepairPolicy = .default
    ) -> RWConfigKey<Int> {
        .synced(
            RWConfigKey("best", store: local, default: 0),
            RWConfigKey("best", store: cloud, default: 0),
            resolve: resolve,
            repair: repair
        )
    }

    // MARK: - Read

    func testReturnsDefaultWhenNeitherSideExists() {
        XCTAssertEqual(Configs()[bestScore()], 0)
        XCTAssertNil(local.get("best"))
        XCTAssertNil(cloud.get("best"))
    }

    func testEmptyPrimaryTakesSecondaryValue() {
        cloud.values["best"] = "128"

        XCTAssertEqual(Configs()[bestScore()], 128)
        XCTAssertEqual(local.get("best"), "128")
    }

    func testEmptySecondaryTakesPrimaryValue() {
        local.values["best"] = "64"

        XCTAssertEqual(Configs()[bestScore()], 64)
        XCTAssertEqual(cloud.get("best"), "64")
    }

    func testMaxResolverWritesWinnerToLosingSide() {
        local.values["best"] = "2048"
        cloud.values["best"] = "512"

        XCTAssertEqual(Configs()[bestScore()], 2048)
        XCTAssertEqual(local.get("best"), "2048")
        XCTAssertEqual(cloud.get("best"), "2048")
    }

    func testEmptyRepairPolicyLeavesSidesUntouchedOnRead() {
        local.values["best"] = "2048"
        cloud.values["best"] = "512"

        XCTAssertEqual(Configs()[bestScore(repair: [])], 2048)
        XCTAssertEqual(cloud.get("best"), "512")
    }

    func testSynthesizedWinnerConvergesInsteadOfFeedingBack() {
        local.values["best"] = "1"
        cloud.values["best"] = "2"
        let key = bestScore(resolve: .custom(+))

        XCTAssertEqual(Configs()[key], 3)
        XCTAssertEqual(Configs()[key], 3)
        XCTAssertEqual(local.get("best"), "3")
        XCTAssertEqual(cloud.get("best"), "3")
    }

    // MARK: - Read-only sides

    func testReadOnlyKeyAccessSideIsNeverWritten() {
        local.values["best"] = "2048"
        cloud.values["best"] = "512"
        let key = RWConfigKey<Int>.synced(
            RWConfigKey("best", store: local, default: 0),
            ROConfigKey("best", store: cloud, default: 0),
            resolve: .max
        )

        XCTAssertEqual(Configs()[key], 2048)
        Configs()[key] = 4096

        XCTAssertEqual(local.get("best"), "4096")
        XCTAssertEqual(cloud.get("best"), "512")
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testReadOnlyStoreSideIsNeverWritten() {
        let remote = SnapshotConfigStore()
        remote.push(["best": "512"])
        local.values["best"] = "2048"
        let key = RWConfigKey<Int>.synced(
            RWConfigKey("best", store: local, default: 0),
            RWConfigKey("best", store: remote, default: 0),
            resolve: .max
        )

        XCTAssertEqual(Configs()[key], 2048)
        Configs()[key] = 4096

        XCTAssertEqual(try remote.get("best"), "512")
        XCTAssertTrue(failures.all.isEmpty)
    }

    // MARK: - Write

    func testSetWritesBothSides() {
        Configs()[bestScore()] = 256

        XCTAssertEqual(local.get("best"), "256")
        XCTAssertEqual(cloud.get("best"), "256")
    }

    func testRemoveClearsBothSidesAndModificationDates() {
        let key = snapshotKey()
        Configs()[key] = Snapshot(board: [2, 4])

        Configs().remove(key)

        XCTAssertTrue(local.values.isEmpty)
        XCTAssertTrue(cloud.values.isEmpty)
    }

    // MARK: - Versioning

    func testSetStampsModificationDateOnBothSides() {
        Configs()[snapshotKey(now: Date(timeIntervalSince1970: 100))] = Snapshot(board: [2])

        XCTAssertEqual(local.get("snapshot.modifiedAt"), "100.0")
        XCTAssertEqual(cloud.get("snapshot.modifiedAt"), "100.0")
    }

    func testNewestSideWinsAndKeepsItsDate() {
        write(Snapshot(board: [2]), at: 100, to: local)
        write(Snapshot(board: [2, 4, 8]), at: 200, to: cloud)

        XCTAssertEqual(Configs()[snapshotKey()], Snapshot(board: [2, 4, 8]))
        XCTAssertEqual(local.get("snapshot.modifiedAt"), "200.0")
        XCTAssertEqual(Configs()[snapshotKey()], Snapshot(board: [2, 4, 8]))
    }

    func testNewerPrimaryOverwritesOlderSecondary() {
        write(Snapshot(board: [16]), at: 300, to: local)
        write(Snapshot(board: [2]), at: 100, to: cloud)

        XCTAssertEqual(Configs()[snapshotKey()], Snapshot(board: [16]))
        XCTAssertEqual(try JSONDecoder().decode(Snapshot.self, from: Data(cloud.get("snapshot")!.utf8)), Snapshot(board: [16]))
        XCTAssertEqual(cloud.get("snapshot.modifiedAt"), "300.0")
    }

    func testDatedSecondaryBeatsUndatedPrimary() {
        local.values["snapshot"] = String(decoding: try! JSONEncoder().encode(Snapshot(board: [2])), as: UTF8.self)
        write(Snapshot(board: [4]), at: 100, to: cloud)

        XCTAssertEqual(Configs()[snapshotKey()], Snapshot(board: [4]))
        XCTAssertEqual(local.get("snapshot.modifiedAt"), "100.0")
    }

    func testEmptyPrimaryTakesSecondaryValueWithItsDate() {
        write(Snapshot(board: [32]), at: 100, to: cloud)

        XCTAssertEqual(Configs()[snapshotKey()], Snapshot(board: [32]))
        XCTAssertEqual(local.get("snapshot.modifiedAt"), "100.0")
    }

    // MARK: - Custom equality

    func testNonEquatableValueUsesEqualityClosure() {
        local.values["progress"] = #"{"level":3,"note":"local"}"#
        cloud.values["progress"] = #"{"level":5,"note":"cloud"}"#
        let key = progressKey()

        XCTAssertEqual(Configs()[key]?.level, 5)
        XCTAssertEqual(Configs()[RWConfigKey<Progress?>("progress", store: local)]?.note, "cloud")

        local.values["progress"] = #"{"level":5,"note":"edited"}"#
        XCTAssertEqual(Configs()[key]?.note, "edited")
        XCTAssertEqual(cloud.get("progress"), #"{"level":5,"note":"cloud"}"#)
    }

    // MARK: - Observation

    func testSecondaryChangeIsResolvedWrittenBackAndEmittedOnce() {
        local.values["best"] = "512"
        cloud.values["best"] = "512"
        var observed: [Int] = []
        let cancellation = Configs().onChange(of: bestScore()) { observed.append($0) }
        defer { cancellation.cancel() }

        try? cloud.set("1024", for: "best")
        try? cloud.set("256", for: "best")

        XCTAssertEqual(observed, [1024])
        XCTAssertEqual(local.get("best"), "1024")
        XCTAssertEqual(cloud.get("best"), "1024")
    }

    func testChangeWithoutOnChangeRepairIsEmittedButNotWrittenBack() {
        local.values["best"] = "512"
        var observed: [Int] = []
        let cancellation = Configs().onChange(of: bestScore(repair: .onRead)) { observed.append($0) }
        defer { cancellation.cancel() }

        try? cloud.set("1024", for: "best")

        XCTAssertEqual(observed, [1024])
        XCTAssertEqual(local.get("best"), "512")
    }

    func testSetWhileObservedIsNotUndoneByRepair() {
        local.values["best"] = "512"
        cloud.values["best"] = "512"
        var observed: [Int] = []
        let cancellation = Configs().onChange(of: bestScore()) { observed.append($0) }
        defer { cancellation.cancel() }

        Configs()[bestScore()] = 2

        XCTAssertEqual(observed, [2])
        XCTAssertEqual(local.get("best"), "2")
        XCTAssertEqual(cloud.get("best"), "2")
    }

    // MARK: - throwingGet

    func testThrowingGetThrowsPrimaryReadError() {
        let key = RWConfigKey<Int>.synced(
            RWConfigKey("best", store: FailingConfigStore(), default: 0),
            RWConfigKey("best", store: cloud, default: 0)
        )

        XCTAssertThrowsError(try Configs().throwingGet(key)) { error in
            XCTAssertTrue(error is StoreError)
        }
    }

    func testThrowingGetThrowsSecondaryDecodeError() {
        local.values["best"] = "1"
        cloud.values["best"] = "not a number"
        let key = RWConfigKey<Int>.synced(
            RWConfigKey("best", store: local, default: 0),
            RWConfigKey("best", store: cloud, default: 0)
        )

        XCTAssertThrowsError(try Configs().throwingGet(key))
    }

    // MARK: - Resolvers

    func testNewestTreatsMissingDateAsOldest() {
        let resolver = ConfigConflictResolver<String>.newest
        let date = Date(timeIntervalSince1970: 1)
        func resolve(_ primaryDate: Date?, _ secondaryDate: Date?) -> String {
            resolver.resolve(primary: .init(value: "p", modifiedAt: primaryDate), secondary: .init(value: "s", modifiedAt: secondaryDate))
        }

        XCTAssertEqual(resolve(date, date + 1), "s")
        XCTAssertEqual(resolve(date + 1, date), "p")
        XCTAssertEqual(resolve(date, date), "p")
        XCTAssertEqual(resolve(nil, date), "s")
        XCTAssertEqual(resolve(date, nil), "p")
        XCTAssertEqual(resolve(nil, nil), "p")
    }

    func testUnionAndMergeResolvers() {
        let union = ConfigConflictResolver<Set<Int>>.union
        XCTAssertEqual(union.resolve(primary: .init(value: [1, 2], modifiedAt: nil), secondary: .init(value: [2, 3], modifiedAt: nil)), [1, 2, 3])

        let merge = ConfigConflictResolver<[String: Int]>.merge(values: .max)
        XCTAssertEqual(
            merge.resolve(primary: .init(value: ["a": 1, "b": 5], modifiedAt: nil), secondary: .init(value: ["b": 3, "c": 7], modifiedAt: nil)),
            ["a": 1, "b": 5, "c": 7]
        )
    }

    // MARK: - Helpers

    private struct Snapshot: Codable, Equatable {
        var board: [Int]
    }

    private struct Progress: Codable {
        var level: Int
        var note: String
    }

    private func progressKey() -> RWConfigKey<Progress?> {
        .synced(
            RWConfigKey("progress", store: local),
            RWConfigKey("progress", store: cloud),
            resolve: .custom { primary, secondary in
                (primary?.level ?? 0) >= (secondary?.level ?? 0) ? primary : secondary
            },
            isEqual: { $0?.level == $1?.level }
        )
    }

    private func snapshotKey(now: Date = Date()) -> RWConfigKey<Snapshot?> {
        .synced(
            RWConfigKey("snapshot", store: local),
            RWConfigKey("snapshot", store: cloud),
            resolve: .newest,
            versioning: .modificationDate(now: { now })
        )
    }

    private func write(_ snapshot: Snapshot, at timestamp: TimeInterval, to store: InMemoryConfigStore) {
        store.values["snapshot"] = String(decoding: try! JSONEncoder().encode(snapshot), as: UTF8.self)
        store.values["snapshot.modifiedAt"] = String(timestamp)
    }
}
