import Foundation

extension ConfigKey {

    /// Name, default and access come from `primary`; read-only sides are never written to.
    /// `versioning` needs both keys backed by a store (built with `store:` or `in:`).
    /// `isEqual` decides which side differs; equal sides are never re-resolved.
    public static func synced<P2: KeyAccess>(
        _ primary: Self,
        _ secondary: ConfigKey<Value, P2>,
        resolve resolver: ConfigConflictResolver<Value> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default,
        isEqual: @escaping (Value, Value) -> Bool
    ) -> Self {
        assert(
            !versioning.isEnabled || (primary.backingStore != nil && secondary.backingStore != nil),
            "Versioning of '\(primary.name)' needs keys backed by a store to keep modification dates in"
        )
        let primarySide = SyncedKeySide(key: primary, versioning: versioning)
        let secondarySide = SyncedKeySide(key: secondary, versioning: versioning)

        func read(
            _ registry: StoreRegistryType,
            writeBack: Bool,
            _ getPrimary: (StoreRegistryType) throws -> Value,
            _ getSecondary: (StoreRegistryType) throws -> Value
        ) rethrows -> Value {
            switch (primary.exists(registry: registry), secondary.exists(registry: registry)) {
            case (false, false):
                return try getPrimary(registry)
            case (true, false):
                let value = try getPrimary(registry)
                if writeBack {
                    secondarySide.write(value, modifiedAt: primarySide.modifiedAt(registry), registry: registry)
                }
                return value
            case (false, true):
                let value = try getSecondary(registry)
                if writeBack {
                    primarySide.write(value, modifiedAt: secondarySide.modifiedAt(registry), registry: registry)
                }
                return value
            case (true, true):
                let primaryValue = try getPrimary(registry)
                let secondaryValue = try getSecondary(registry)
                // Equal sides skip the resolver so non-idempotent resolvers can't feed back on themselves.
                guard !isEqual(primaryValue, secondaryValue) else { return primaryValue }
                let primaryVersion = Versioned(value: primaryValue, modifiedAt: primarySide.modifiedAt(registry))
                let secondaryVersion = Versioned(value: secondaryValue, modifiedAt: secondarySide.modifiedAt(registry))
                let winner = resolver.resolve(primary: primaryVersion, secondary: secondaryVersion)
                if writeBack {
                    let modifiedAt = isEqual(winner, primaryValue)
                        ? primaryVersion.modifiedAt
                        : isEqual(winner, secondaryValue) ? secondaryVersion.modifiedAt : versioning.now?()
                    if !isEqual(winner, primaryValue) {
                        primarySide.write(winner, modifiedAt: modifiedAt, registry: registry)
                    }
                    if !isEqual(winner, secondaryValue) {
                        secondarySide.write(winner, modifiedAt: modifiedAt, registry: registry)
                    }
                }
                return winner
            }
        }

        func canWriteBack(on policy: SyncRepairPolicy) -> Bool {
            repair.contains(policy) && !SyncedKeyWrites.isWriting(primary.name)
        }

        var key = Self.init(primary.name) { registry in
            read(registry, writeBack: canWriteBack(on: .onRead), primary.get, secondary.get)
        } throwingGet: { registry in
            try read(registry, writeBack: canWriteBack(on: .onRead), primary.throwingGet, secondary.throwingGet)
        } set: { registry, newValue in
            let modifiedAt = versioning.now?()
            SyncedKeyWrites.perform(primary.name) {
                primarySide.write(newValue, modifiedAt: modifiedAt, registry: registry)
                secondarySide.write(newValue, modifiedAt: modifiedAt, registry: registry)
            }
        } remove: { registry in
            SyncedKeyWrites.perform(primary.name) {
                primarySide.remove(registry: registry)
                secondarySide.remove(registry: registry)
            }
        } exists: { registry in
            primary.exists(registry: registry) || secondary.exists(registry: registry)
        } onChange: { registry, observer in
            let lastValue = Locked(read(registry, writeBack: false, primary.get, secondary.get))
            let refresh: () -> Void = {
                let value = read(registry, writeBack: canWriteBack(on: .onChange), primary.get, secondary.get)
                // Our own write-back re-triggers this listener; emitting only real changes breaks the loop.
                let changed = lastValue.withWriterLock { last -> Bool in
                    guard !isEqual(last, value) else { return false }
                    last = value
                    return true
                }
                if changed {
                    observer(value)
                }
            }
            let primaryCancellation = primary.onChange(registry: registry) { _ in refresh() }
            let secondaryCancellation = secondary.onChange(registry: registry) { _ in refresh() }
            return Cancellation {
                primaryCancellation.cancel()
                secondaryCancellation.cancel()
            }
        }
        key.backingStore = primary.backingStore
        return key
    }

    /// Creates a key that keeps two keys in sync using key paths
    public static func synced<P2: KeyAccess>(
        _ primary: KeyPath<Configs.Keys, Self>,
        _ secondary: KeyPath<Configs.Keys, ConfigKey<Value, P2>>,
        resolve resolver: ConfigConflictResolver<Value> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default,
        isEqual: @escaping (Value, Value) -> Bool
    ) -> Self {
        synced(
            Configs.Keys()[keyPath: primary],
            Configs.Keys()[keyPath: secondary],
            resolve: resolver,
            versioning: versioning,
            repair: repair,
            isEqual: isEqual
        )
    }
}

extension ConfigKey where Value: Equatable {

    /// Creates a key that keeps two keys in sync, comparing values with `==`
    public static func synced<P2: KeyAccess>(
        _ primary: Self,
        _ secondary: ConfigKey<Value, P2>,
        resolve resolver: ConfigConflictResolver<Value> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default
    ) -> Self {
        synced(primary, secondary, resolve: resolver, versioning: versioning, repair: repair, isEqual: ==)
    }

    /// Creates a key that keeps two keys in sync using key paths, comparing values with `==`
    public static func synced<P2: KeyAccess>(
        _ primary: KeyPath<Configs.Keys, Self>,
        _ secondary: KeyPath<Configs.Keys, ConfigKey<Value, P2>>,
        resolve resolver: ConfigConflictResolver<Value> = .primary,
        versioning: ConfigVersioning = .none,
        repair: SyncRepairPolicy = .default
    ) -> Self {
        synced(primary, secondary, resolve: resolver, versioning: versioning, repair: repair, isEqual: ==)
    }
}

/// Repairing between the two writes of a set would restore the old value from the side not yet written.
/// Keyed by name because the observing key is usually a different instance than the writing one.
private enum SyncedKeyWrites {

    private static let inFlight = Locked<[String: Int]>([:])

    static func isWriting(_ name: String) -> Bool {
        inFlight.withReaderLock { $0[name] != nil }
    }

    static func perform(_ name: String, _ body: () -> Void) {
        inFlight.withWriterLock { $0[name, default: 0] += 1 }
        defer {
            inFlight.withWriterLock { inFlight in
                inFlight[name] = inFlight[name].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
        }
        body()
    }
}

private struct SyncedKeySide<Value, Access: KeyAccess> {

    let key: ConfigKey<Value, Access>
    let versioning: ConfigVersioning

    func modifiedAt(_ registry: StoreRegistryType) -> Date? {
        guard versioning.isEnabled, let store = key.backingStore?(registry) else { return nil }
        return versioning.modifiedAt(of: key.name, in: store)
    }

    func write(_ value: Value, modifiedAt: Date?, registry: StoreRegistryType) {
        guard isWritable(registry) else { return }
        key.set(registry: registry, value)
        stamp(modifiedAt, registry: registry)
    }

    func remove(registry: StoreRegistryType) {
        guard isWritable(registry) else { return }
        key.remove(registry: registry)
        stamp(nil, registry: registry)
    }

    private func isWritable(_ registry: StoreRegistryType) -> Bool {
        Access.isWritable && key.backingStore?(registry).isWritable ?? true
    }

    private func stamp(_ date: Date?, registry: StoreRegistryType) {
        guard versioning.isEnabled, let store = key.backingStore?(registry) else { return }
        versioning.setModifiedAt(date, of: key.name, in: store)
    }
}

/// How a synced key or store records when each side was last written
public struct ConfigVersioning {

    let now: (() -> Date)?

    var isEnabled: Bool { now != nil }

    /// No modification dates; `ConfigConflictResolver.newest` then always picks the primary side
    public static var none: ConfigVersioning {
        ConfigVersioning(now: nil)
    }

    /// Every write stamps a `<name>.modifiedAt` sidecar key next to the value in the same store
    public static var modificationDate: ConfigVersioning {
        modificationDate(now: { Date() })
    }

    /// Stamps modification dates taken from `now`
    public static func modificationDate(now: @escaping () -> Date) -> ConfigVersioning {
        ConfigVersioning(now: now)
    }

    static let sidecarSuffix = ".modifiedAt"

    static func sidecarKey(for key: String) -> String {
        key + sidecarSuffix
    }

    func modifiedAt(of key: String, in store: ConfigStore) -> Date? {
        let sidecar = Self.sidecarKey(for: key)
        do {
            return try store.get(sidecar)
                .flatMap(Double.init)
                .map(Date.init(timeIntervalSince1970:))
        } catch {
            ConfigSystem.fail(.retrievalFailed(key: sidecar, error))
            return nil
        }
    }

    func setModifiedAt(_ date: Date?, of key: String, in store: ConfigStore) {
        let sidecar = Self.sidecarKey(for: key)
        do {
            try store.set(date.map { String($0.timeIntervalSince1970) }, for: sidecar)
        } catch {
            ConfigSystem.fail(.storingFailed(key: sidecar, error))
        }
    }
}

/// When a synced key or store writes the resolved value back to the side that differs
public struct SyncRepairPolicy: OptionSet, Hashable, CaseIterable {

    public var rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static var allCases: [SyncRepairPolicy] {
        [.onRead, .onChange, [], [.onRead, .onChange]]
    }

    /// Write back whenever the value is read
    public static let onRead = SyncRepairPolicy(rawValue: 1 << 0)
    /// Write back whenever either side reports a change
    public static let onChange = SyncRepairPolicy(rawValue: 1 << 1)

    public static let `default`: SyncRepairPolicy = [.onRead, .onChange]
}
