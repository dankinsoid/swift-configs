import Foundation

/// Keeps two stores in sync per key; writes go to every writable side
public struct SyncedConfigStore: ConfigStore {

    public var primary: ConfigStore { engine.primary }
    public var secondary: ConfigStore { engine.secondary }

    private let engine: SyncEngine
    private let repair: SyncRepairPolicy
    private let pass: SyncPass
    // Owned here so the eager write-back subscription lives exactly as long as the store.
    private let changeSubscription: Cancellation?

    public init(
        primary: ConfigStore,
        secondary: ConfigStore,
        resolve resolver: ConfigConflictResolver<String> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default
    ) {
        self.init(
            engine: SyncEngine(
                primary: primary,
                secondary: secondary,
                resolver: resolver,
                versioning: versioning,
                isCache: false,
                claim: nil
            ),
            repair: repair
        )
    }

    fileprivate init(engine: SyncEngine, repair: SyncRepairPolicy) {
        self.engine = engine
        self.repair = repair
        let pass = SyncPass(sync: repair.contains(.onChange) ? engine.syncAll : nil)
        self.pass = pass
        if repair.contains(.onChange) {
            let primaryCancellation = engine.primary.onChange(pass.requestSync)
            let secondaryCancellation = engine.secondary.onChange(pass.requestSync)
            changeSubscription = Cancellation {
                primaryCancellation.cancel()
                secondaryCancellation.cancel()
            }
        } else {
            changeSubscription = nil
        }
    }

    // MARK: - Read

    public func get(_ key: String) throws -> String? {
        try engine.value(for: key, writeBack: repair.contains(.onRead) && !pass.isBusy)
    }

    public func exists(_ key: String) throws -> Bool {
        if engine.isCache, !engine.isSidecar(key) {
            return try engine.primary.exists(key)
                || engine.primary.keys() == nil && engine.secondary.exists(key)
        }
        return try engine.primary.exists(key) || engine.secondary.exists(key)
    }

    public func keys() -> Set<String>? {
        engine.keys()
    }

    // MARK: - Fetch/Change notifications

    /// Fetches both stores; completion is called when both finish
    public func fetch(completion: @escaping (Error?) -> Void) {
        let mux = MultiplexCompletion(count: 2, completion: completion)
        engine.primary.fetch { mux.call(with: $0) }
        engine.secondary.fetch { mux.call(with: $0) }
    }

    public func onChange(_ listener: @escaping () -> Void) -> Cancellation {
        let primaryCancellation = engine.primary.onChange(listener)
        let secondaryCancellation = engine.secondary.onChange(listener)
        return Cancellation {
            primaryCancellation.cancel()
            secondaryCancellation.cancel()
        }
    }

    public func onChangeOfKey(_ key: String, _ listener: @escaping (String?) -> Void) -> Cancellation {
        let engine = engine
        let pass = pass
        let writeBack = repair.contains(.onChange)
        let lastValue = Locked(engine.reportingValue(for: key, writeBack: false))
        let refresh: (String?) -> Void = { _ in
            let value = engine.reportingValue(for: key, writeBack: writeBack && !pass.isBusy)
            // Our own write-back re-triggers this listener; emitting only real changes breaks the loop.
            let changed = lastValue.withWriterLock { last -> Bool in
                guard last != value else { return false }
                last = value
                return true
            }
            if changed {
                listener(value)
            }
        }
        let primaryCancellation = engine.primary.onChangeOfKey(key, refresh)
        let secondaryCancellation = engine.secondary.onChangeOfKey(key, refresh)
        return Cancellation {
            primaryCancellation.cancel()
            secondaryCancellation.cancel()
        }
    }

    // MARK: - Write

    /// A cache is writable only through its source, which stays authoritative
    public var isWritable: Bool {
        engine.isCache
            ? engine.primary.isWritable
            : engine.primary.isWritable || engine.secondary.isWritable
    }

    /// Writes to every writable side, stamping a modification date when versioning is enabled
    public func set(_ value: String?, for key: String) throws {
        guard isWritable else { throw Unsupported() }
        let modifiedAt = value == nil || engine.isSidecar(key) ? nil : engine.versioning.now?()
        try writeToWritableSides { store in
            try engine.write(value, modifiedAt: modifiedAt, for: key, to: store)
        }
    }

    public func removeAll() throws {
        guard isWritable else { throw Unsupported() }
        try writeToWritableSides { try $0.removeAll() }
    }

    /// Repairing between the two writes would restore the old value from the side not yet written
    private func writeToWritableSides(_ write: (ConfigStore) throws -> Void) throws {
        let errors = pass.perform { () -> [Error] in
            [engine.primary, engine.secondary].filter(\.isWritable).compactMap { store in
                do {
                    try write(store)
                    return nil
                } catch {
                    return error
                }
            }
        }
        if !errors.isEmpty {
            throw errors.count == 1 ? errors[0] : MultiplexConfigStore.Errors(errors: errors)
        }
    }
}

// MARK: - Convenience factories

public extension ConfigStore where Self == SyncedConfigStore {

    /// Keeps `primary` and `secondary` in sync, resolving conflicts with `resolve`
    static func synced(
        _ primary: ConfigStore,
        _ secondary: ConfigStore,
        resolve resolver: ConfigConflictResolver<String> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default
    ) -> SyncedConfigStore {
        SyncedConfigStore(primary: primary, secondary: secondary, resolve: resolver, versioning: versioning, repair: repair)
    }

    /// `source.keys() == nil` means "not loaded yet": the cache answers. Once it returns a set,
    /// cache keys missing from it are deleted, so give the cache its own `.prefix(...)` store.
    /// One live `.cached` per cache: two over one cache rewrite each other's keys forever (debug builds assert).
    static func cached(_ source: ConfigStore, in cache: ConfigStore) -> SyncedConfigStore {
        SyncedConfigStore(
            engine: SyncEngine(
                primary: source,
                secondary: cache,
                resolver: .primary,
                versioning: .none,
                isCache: true,
                claim: CacheClaim(cache: cache)
            ),
            repair: .default
        )
    }
}

// MARK: - Engine

private struct SyncEngine {

    let primary: ConfigStore
    let secondary: ConfigStore
    let resolver: ConfigConflictResolver<String>
    let versioning: ConfigVersioning
    /// The primary is the source of truth: write-back flows only into the secondary,
    /// and keys absent from a loaded primary are removed from the secondary.
    let isCache: Bool
    let claim: CacheClaim?

    func isSidecar(_ key: String) -> Bool {
        versioning.isEnabled && key.hasSuffix(ConfigVersioning.sidecarSuffix)
    }

    func keys() -> Set<String>? {
        let all: Set<String>?
        if isCache {
            all = primary.keys() ?? secondary.keys()
        } else if let primaryKeys = primary.keys() {
            all = primaryKeys.union(secondary.keys() ?? [])
        } else {
            all = secondary.keys()
        }
        return all?.filter { !isSidecar($0) }
    }

    func value(for key: String, writeBack: Bool) throws -> String? {
        if isSidecar(key) {
            return try primary.get(key) ?? secondary.get(key)
        }
        let primaryValue = try primary.get(key)
        if isCache, primaryValue == nil, primary.keys() != nil {
            if writeBack, secondary.isWritable, try secondary.exists(key) {
                try write(nil, modifiedAt: nil, for: key, to: secondary)
            }
            return nil
        }
        let secondaryValue = try secondary.get(key)
        switch (primaryValue, secondaryValue) {
        case (nil, nil):
            return nil
        case let (primaryValue?, nil):
            if writeBack {
                writeBackReporting(primaryValue, modifiedAt: modifiedAt(of: key, in: primary), for: key, to: secondary)
            }
            return primaryValue
        case let (nil, secondaryValue?):
            if writeBack, !isCache {
                writeBackReporting(secondaryValue, modifiedAt: modifiedAt(of: key, in: secondary), for: key, to: primary)
            }
            return secondaryValue
        case let (primaryValue?, secondaryValue?):
            guard primaryValue != secondaryValue else { return primaryValue }
            let primaryVersion = Versioned(value: primaryValue, modifiedAt: modifiedAt(of: key, in: primary))
            let secondaryVersion = Versioned(value: secondaryValue, modifiedAt: modifiedAt(of: key, in: secondary))
            let winner = resolver.resolve(primary: primaryVersion, secondary: secondaryVersion)
            if writeBack {
                let modifiedAt = winner == primaryValue
                    ? primaryVersion.modifiedAt
                    : winner == secondaryValue ? secondaryVersion.modifiedAt : versioning.now?()
                if winner != primaryValue, !isCache {
                    writeBackReporting(winner, modifiedAt: modifiedAt, for: key, to: primary)
                }
                if winner != secondaryValue {
                    writeBackReporting(winner, modifiedAt: modifiedAt, for: key, to: secondary)
                }
            }
            return winner
        }
    }

    /// Store change notifications can't carry errors, so failures go to `ConfigSystem`'s handler
    func reportingValue(for key: String, writeBack: Bool) -> String? {
        do {
            return try value(for: key, writeBack: writeBack)
        } catch {
            ConfigSystem.fail(.retrievalFailed(key: key, error))
            return nil
        }
    }

    func syncAll() {
        for key in (primary.keys() ?? []).union(secondary.keys() ?? []) where !isSidecar(key) {
            _ = reportingValue(for: key, writeBack: true)
        }
    }

    func write(_ value: String?, modifiedAt: Date?, for key: String, to store: ConfigStore) throws {
        claim?.assertExclusive()
        try store.set(value, for: key)
        if versioning.isEnabled, !isSidecar(key) {
            versioning.setModifiedAt(modifiedAt, of: key, in: store)
        }
    }

    /// A failed repair must not fail the read that triggered it
    private func writeBackReporting(_ value: String, modifiedAt: Date?, for key: String, to store: ConfigStore) {
        guard store.isWritable else { return }
        do {
            try write(value, modifiedAt: modifiedAt, for: key, to: store)
        } catch {
            ConfigSystem.fail(.storingFailed(key: key, error))
        }
    }

    private func modifiedAt(of key: String, in store: ConfigStore) -> Date? {
        versioning.isEnabled ? versioning.modifiedAt(of: key, in: store) : nil
    }
}

/// Brackets our own writes: changes they report trigger one sync afterwards, never a nested one
private final class SyncPass {

    private let lock = ReadWriteLock()
    private let sync: (() -> Void)?
    private var isRunning = false
    private var isPending = false

    init(sync: (() -> Void)?) {
        self.sync = sync
    }

    var isBusy: Bool {
        lock.withReaderLock { isRunning }
    }

    func requestSync() {
        guard let sync, enter(markingPending: true) else { return }
        sync()
        drain()
    }

    func perform<T>(_ body: () throws -> T) rethrows -> T {
        guard enter(markingPending: false) else { return try body() }
        defer { drain() }
        return try body()
    }

    private func enter(markingPending: Bool) -> Bool {
        lock.withWriterLock {
            if isRunning {
                isPending = isPending || markingPending
                return false
            }
            isRunning = true
            return true
        }
    }

    private func drain() {
        while lock.withWriterLock({ () -> Bool in
            if isPending, sync != nil {
                isPending = false
                return true
            }
            isPending = false
            isRunning = false
            return false
        }) {
            sync?()
        }
    }
}
