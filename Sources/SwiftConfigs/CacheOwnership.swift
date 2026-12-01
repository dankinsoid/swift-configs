import Foundation

/// The slice of a backing storage a store reads and writes: keys starting with `prefix` in `base`
struct ConfigStoreKeyScope: Hashable {

    let base: AnyHashable
    let prefix: String

    func overlaps(_ other: ConfigStoreKeyScope) -> Bool {
        base == other.base && (prefix.hasPrefix(other.prefix) || other.prefix.hasPrefix(prefix))
    }

    func appending(prefix suffix: String) -> ConfigStoreKeyScope {
        ConfigStoreKeyScope(base: base, prefix: prefix + suffix)
    }

    /// `nil` for value-type stores with no known backing storage; those are never reported
    static func of(_ store: ConfigStore) -> ConfigStoreKeyScope? {
        if let scoped = store as? KeyScopedConfigStore {
            return scoped.keyScope
        }
        if type(of: store) is AnyClass {
            return ConfigStoreKeyScope(base: ObjectIdentifier(store as AnyObject), prefix: "")
        }
        return nil
    }
}

protocol KeyScopedConfigStore {
    var keyScope: ConfigStoreKeyScope? { get }
}

/// Checked on cache writes, not at creation: `bootstrap` builds a replacement before releasing the old store
final class CacheClaim {

    static var onConflict: (String) -> Void = { assertionFailure($0) }

    private static let live = Locked<[ObjectIdentifier: ConfigStoreKeyScope]>([:])

    private let scope: ConfigStoreKeyScope
    private var didReport = false

    init?(cache: ConfigStore) {
        #if DEBUG
            guard let scope = ConfigStoreKeyScope.of(cache) else { return nil }
            self.scope = scope
            Self.live.withWriterLock { $0[ObjectIdentifier(self)] = scope }
        #else
            return nil
        #endif
    }

    deinit {
        Self.live.withWriterLock { _ = $0.removeValue(forKey: ObjectIdentifier(self)) }
    }

    func assertExclusive() {
        let id = ObjectIdentifier(self)
        let hasRival = Self.live.withReaderLock { live in
            live.contains { $0.key != id && $0.value.overlaps(scope) }
        }
        guard hasRival, !didReport else { return }
        didReport = true
        Self.onConflict(
            "Another live .cached store writes to the same cache (prefix '\(scope.prefix)'). "
                + "Keep one .cached store per cache, or give each its own .prefix(...)."
        )
    }
}
