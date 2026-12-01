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

/// Read-only store fed by pushed snapshots; `keys()` is `nil` until the first push.
final class SnapshotConfigStore: ConfigStore {

    private var snapshot: [String: String]?
    private let observer = ConfigStoreObserver()

    func push(_ values: [String: String]) {
        snapshot = values
        observer.notifyChange(values: { values[$0] })
    }

    var isWritable: Bool { false }
    func fetch(completion: @escaping (Error?) -> Void) { completion(nil) }
    func onChange(_ listener: @escaping () -> Void) -> Cancellation { observer.onChange(listener) }
    func onChangeOfKey(_ key: String, _ listener: @escaping (String?) -> Void) -> Cancellation {
        observer.onChangeOfKey(key, value: snapshot?[key], listener)
    }
    func get(_ key: String) throws -> String? { snapshot?[key] }
    func set(_ value: String?, for key: String) throws { throw StoreError() }
    func removeAll() throws { throw StoreError() }
    func keys() -> Set<String>? { snapshot.map { Set($0.keys) } }
}
