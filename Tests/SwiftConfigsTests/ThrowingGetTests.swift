@testable import SwiftConfigs
import XCTest

final class ThrowingGetTests: XCTestCase {

    private var store = InMemoryConfigStore()
    private var secureStore = FailingConfigStore()
    private var failures = FailureRecorder()

    override func setUp() {
        super.setUp()
        store = InMemoryConfigStore()
        secureStore = FailingConfigStore()
        failures = FailureRecorder()
        ConfigSystem.bootstrap([.default: store, .secure: secureStore], errorHandler: failures.record)
    }

    func testThrowsStoreErrorForReadOnlyKey() {
        let key = ROConfigKey<String>("token", in: .secure, default: "fallback")

        XCTAssertThrowsError(try Configs().throwingGet(key)) { error in
            XCTAssertTrue(error is StoreError)
        }
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testThrowsStoreErrorForReadWriteKey() {
        let key = RWConfigKey<String>("token", in: .secure, default: "fallback")

        XCTAssertThrowsError(try Configs().throwingGet(key)) { error in
            XCTAssertTrue(error is StoreError)
        }
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testThrowsDecodeErrorForCodableKey() throws {
        try store.set("not json", for: "payload")
        let key = RWConfigKey<Payload>("payload", in: .default, default: Payload(id: 0))

        XCTAssertThrowsError(try Configs().throwingGet(key)) { error in
            XCTAssertTrue(error is DecodingError)
        }
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testThrowsDecodeErrorForReadOnlyStringConvertibleKey() throws {
        try store.set("not a number", for: "count")
        let key = ROConfigKey<Int>("count", in: .default, default: 0)

        XCTAssertThrowsError(try Configs().throwingGet(key))
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testReturnsStoredValue() throws {
        try store.set(#"{"id":7}"#, for: "payload")
        let key = RWConfigKey<Payload>("payload", in: .default, default: Payload(id: 0))

        XCTAssertEqual(try Configs().throwingGet(key), Payload(id: 7))
    }

    func testReturnsDefaultWhenValueIsMissing() {
        let key = ROConfigKey<String>("missing", in: .default, default: "fallback")

        XCTAssertEqual(try Configs().throwingGet(key), "fallback")
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testThrowsWhenCachingDefaultValueFails() {
        let failingWrites = FailingConfigStore(getResult: .success(nil))
        let key = RWConfigKey<String>("token", store: failingWrites, default: "fallback", cacheDefaultValue: true)

        XCTAssertThrowsError(try Configs().throwingGet(key)) { error in
            XCTAssertTrue(error is StoreError)
        }
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testSubscriptReportsFailureAndReturnsDefault() {
        let key = ROConfigKey<String>("token", in: .secure, default: "fallback")

        XCTAssertEqual(Configs()[key], "fallback")
        XCTAssertEqual(failures.all.count, 1)
        guard case .retrievalFailed(key: "token", _) = failures.all.first else {
            return XCTFail("Unexpected failures: \(failures.all)")
        }
    }

    func testOverrideTakesPrecedenceOverStore() {
        let key = ROConfigKey<String>("token", in: .secure, default: "fallback")

        XCTAssertEqual(try Configs().with(key, "override").throwingGet(key), "override")
    }

    func testKeyPathOverload() {
        XCTAssertThrowsError(try Configs().throwingGet(\.secureToken))
        XCTAssertThrowsError(try Configs().secrets.throwingGet(\.token))
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testWrappers() {
        let ro = ROConfig(ROConfigKey<String>("token", in: .secure, default: "fallback"))
        let rw = RWConfig(RWConfigKey<String>("token", in: .secure, default: "fallback"))

        XCTAssertThrowsError(try ro.throwingGet())
        XCTAssertThrowsError(try rw.throwingGet())
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testMappedKeyThrows() {
        let key = RWConfigKey<String>("token", in: .secure, default: "fallback").map({ $0.count }, { String($0) })

        XCTAssertThrowsError(try Configs().throwingGet(key))
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testCombinedKeysThrow() {
        let failing = RWConfigKey<String>("token", in: .secure, default: "fallback")
        let healthy = RWConfigKey<String>("user", in: .default, default: "anonymous")
        let readOnly = ROConfigKey<String>.combine(failing, healthy) { $0 + $1 }
        let readWrite = RWConfigKey<String>.combine(healthy, failing, { $0 + $1 }, { ($0, $0) })

        XCTAssertThrowsError(try Configs().throwingGet(readOnly))
        XCTAssertThrowsError(try Configs().throwingGet(readWrite))
        XCTAssertTrue(failures.all.isEmpty)
    }

    func testMigrationKeyThrowsDecodeErrorOfOldValue() throws {
        try store.set("not a number", for: "old-count")
        let oldKey = RWConfigKey<Int>("old-count", in: .default, default: 0)
        let newKey = RWConfigKey<Int>("new-count", in: .default, default: 0)
        let key = RWConfigKey<Int>.migration(from: oldKey, to: newKey)

        XCTAssertThrowsError(try Configs().throwingGet(key))
        XCTAssertTrue(failures.all.isEmpty)
        XCTAssertFalse(Configs().exists(newKey))
    }

    func testCustomKeyWithoutThrowingGetReadsThroughGet() {
        let key = ROConfigKey<Int>("custom") { _ in
            42
        } set: { _, _ in
        } remove: { _ in
        } exists: { _ in
            true
        } onChange: { _, _ in
            Cancellation {}
        }

        XCTAssertEqual(try Configs().throwingGet(key), 42)
    }
}

private struct Payload: Codable, Equatable {
    var id: Int
}

private extension Configs.Keys {

    var secureToken: ROConfigKey<String> {
        ConfigKey("token", in: .secure, default: "fallback")
    }

    var secrets: Secrets { Secrets() }

    struct Secrets: ConfigNamespaceKeys {

        var token: RWConfigKey<String> {
            ConfigKey("token", in: .secure, default: "fallback")
        }
    }
}
