@testable import SwiftConfigs
import XCTest

final class BootstrapTests: XCTestCase {

    private let key = ROConfigKey<String>("value", in: .default, default: "fallback")
    private let failingKey = ROConfigKey<String>("value", in: .secure, default: "fallback")

    func testRepeatedBootstrapReplacesStoresAndErrorHandler() {
        let first = FailureRecorder()
        let second = FailureRecorder()

        ConfigSystem.bootstrap([.default: .inMemory(["value": "first"]), .secure: FailingConfigStore()], errorHandler: first.record)
        XCTAssertEqual(Configs()[key], "first")

        ConfigSystem.bootstrap([.default: .inMemory(["value": "second"]), .secure: FailingConfigStore()], errorHandler: second.record)
        XCTAssertEqual(Configs()[key], "second")
        _ = Configs()[failingKey]

        XCTAssertTrue(first.all.isEmpty)
        XCTAssertEqual(second.all.count, 1)
        guard case .retrievalFailed = second.all.first else {
            return XCTFail("Unexpected failures: \(second.all)")
        }
    }

    func testRepeatedDefaultBootstrapReplacesStores() {
        let failures = FailureRecorder()

        ConfigSystem.defaultBootstrap([.default: .inMemory(["value": "first"])], errorHandler: failures.record)
        XCTAssertEqual(Configs()[key], "first")

        ConfigSystem.defaultBootstrap([.default: .inMemory(["value": "second"])], errorHandler: failures.record)
        XCTAssertEqual(Configs()[key], "second")

        XCTAssertTrue(failures.all.isEmpty)
    }
}
