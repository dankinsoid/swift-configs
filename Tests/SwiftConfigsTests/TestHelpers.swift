@testable import SwiftConfigs

struct StoreError: Error {}

final class FailingConfigStore: ConfigStore {

    let getResult: Result<String?, Error>

    init(getResult: Result<String?, Error> = .failure(StoreError())) {
        self.getResult = getResult
    }

    var isWritable: Bool { true }
    func fetch(completion: @escaping (Error?) -> Void) { completion(nil) }
    func onChange(_ listener: @escaping () -> Void) -> Cancellation { Cancellation {} }
    func onChangeOfKey(_ key: String, _ listener: @escaping (String?) -> Void) -> Cancellation { Cancellation {} }
    func get(_ key: String) throws -> String? { try getResult.get() }
    func set(_ value: String?, for key: String) throws { throw StoreError() }
    func exists(_ key: String) throws -> Bool { throw StoreError() }
    func removeAll() throws { throw StoreError() }
    func keys() -> Set<String>? { nil }
}

final class FailureRecorder {

    private(set) var all: [ConfigFail] = []

    func record(_ fail: ConfigFail) {
        all.append(fail)
    }
}
