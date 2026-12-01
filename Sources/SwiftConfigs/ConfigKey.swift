import Foundation

/// Defines permission types for configuration keys
///
/// Used to enforce read-only or read-write access at compile time.
public protocol KeyAccess {
    /// Whether this permission type supports writing operations
    static var isWritable: Bool { get }
}

/// Read-only permission for configuration keys
///
/// Keys with this permission cannot be modified through the configuration system.
public enum ReadOnly: KeyAccess {
    public static var isWritable: Bool { false }
}

/// Read-write permission for configuration keys
///
/// Keys with this permission support both reading and writing operations.
public enum ReadWrite: KeyAccess {
    public static var isWritable: Bool { true }
}

/// Configuration key with specified value type and access permissions
///
/// Encapsulates all operations for a configuration value, including reading, writing,
/// existence checking, and change observation. The `Access` type parameter enforces
/// read-only or read-write permissions at compile time.
public struct ConfigKey<Value, Access: KeyAccess> {

    public let name: String
    private let _get: (StoreRegistryType) -> Value
    private let _throwingGet: (StoreRegistryType) throws -> Value
    private let _set: (StoreRegistryType, Value) -> Void
    private let _remove: (StoreRegistryType) throws -> Void
    private let _exists: (StoreRegistryType) -> Bool
    private let _listen: (StoreRegistryType, @escaping (Value) -> Void) -> Cancellation
    /// Store holding the raw value under `name`; `nil` for keys built from custom closures
    var backingStore: ((StoreRegistryType) -> ConfigStore)?

    /// Creates a configuration key with custom behavior
    ///
    /// - Parameters:
    ///   - key: The unique identifier for this configuration key
    ///   - get: Closure to retrieve the current value
    ///   - set: Closure to store a new value
    ///   - delete: Closure to remove the stored value
    ///   - exists: Closure to check if a value exists
    ///   - onChange: Closure to observe value changes
    ///
    /// - Note: Most users should use the convenience initializers instead of this low-level constructor.
    /// - Note: `throwingGet(registry:)` of a key created this way calls `get` and never throws.
    ///   Use `init(_:get:throwingGet:set:remove:exists:onChange:)` to surface read errors.
    public init(
        _ key: String,
        get: @escaping (StoreRegistryType) -> Value,
        set: @escaping (StoreRegistryType, Value) -> Void,
        remove: @escaping (StoreRegistryType) throws -> Void,
        exists: @escaping (StoreRegistryType) -> Bool,
        onChange: @escaping (StoreRegistryType, @escaping (Value) -> Void) -> Cancellation
    ) {
        self.init(
            key,
            get: get,
            throwingGet: get,
            set: set,
            remove: remove,
            exists: exists,
            onChange: onChange
        )
    }

    /// Creates a configuration key with custom behavior and a throwing read
    ///
    /// - Parameters:
    ///   - key: The unique identifier for this configuration key
    ///   - get: Closure to retrieve the current value, reporting failures to `ConfigSystem`'s error handler
    ///   - throwingGet: Closure to retrieve the current value, throwing failures to the caller
    ///   - set: Closure to store a new value
    ///   - remove: Closure to remove the stored value
    ///   - exists: Closure to check if a value exists
    ///   - onChange: Closure to observe value changes
    public init(
        _ key: String,
        get: @escaping (StoreRegistryType) -> Value,
        throwingGet: @escaping (StoreRegistryType) throws -> Value,
        set: @escaping (StoreRegistryType, Value) -> Void,
        remove: @escaping (StoreRegistryType) throws -> Void,
        exists: @escaping (StoreRegistryType) -> Bool,
        onChange: @escaping (StoreRegistryType, @escaping (Value) -> Void) -> Cancellation
    ) {
        name = key
        _get = get
        _throwingGet = throwingGet
        _set = set
        _remove = remove
        _exists = exists
        _listen = onChange
        backingStore = nil
    }

    /// Reads the value, reporting failures to `ConfigSystem`'s error handler and falling back to the default
    public func get(registry: StoreRegistryType) -> Value {
        _get(registry)
    }

    /// Reads the value, throwing failures instead of reporting them to `ConfigSystem`'s error handler
    ///
    /// Throws the underlying store or decoding error, including a failure to cache the default value.
    /// A missing value still yields the default.
    public func throwingGet(registry: StoreRegistryType) throws -> Value {
        try _throwingGet(registry)
    }

    public func set(registry: StoreRegistryType, _ newValue: Value) {
        _set(registry, newValue)
    }

    /// Removes the stored value for this key
    ///
    /// - Warning: Silently ignores deletion errors. Use `try _remove(registry)` directly if error handling is needed.
    public func remove(registry: StoreRegistryType) {
        try? _remove(registry)
    }

    public func exists(registry: StoreRegistryType) -> Bool {
        _exists(registry)
    }

    public func onChange(registry: StoreRegistryType, _ observer: @escaping (Value) -> Void) -> Cancellation {
        _listen(registry, observer)
    }

    /// Transforms this key to work with a different value type
    ///
    /// - Parameters:
    ///   - transform: Function to convert from this key's value type to the target type
    ///   - reverseTransform: Function to convert from the target type back to this key's value type
    /// - Returns: A new key that operates on the transformed value type
    /// - Note: Both transform functions must be pure and reversible for consistent behavior.
    public func map<T>(
        _ transform: @escaping (Value) -> T,
        _ reverseTransform: @escaping (T) -> Value
    ) -> ConfigKey<T, Access> {
        var key = ConfigKey<T, Access>(
            name,
            get: { registry in
                transform(self.get(registry: registry))
            },
            throwingGet: { registry in
                try transform(self.throwingGet(registry: registry))
            },
            set: { registry, newValue in
                self.set(registry: registry, reverseTransform(newValue))
            },
            remove: { registry in
                self.remove(registry: registry)
            },
            exists: { registry in
                self.exists(registry: registry)
            },
            onChange: { registry, observer in
                self.onChange(registry: registry) { newValue in
                    observer(transform(newValue))
                }
            }
        )
        key.backingStore = backingStore
        return key
    }
}

public extension ConfigKey {

    /// Combines two configuration keys into a read-only key derived from both values
    ///
    /// The combined value is recomputed via `transform` on every read and on every change
    /// of either source key. The result is read-only because a combined value cannot be
    /// decomposed back into the two source values.
    ///
    /// - Parameters:
    ///   - a: The first source key
    ///   - b: The second source key
    ///   - transform: Function that derives the combined value from both source values
    /// - Returns: A read-only key whose value is `transform(a, b)`
    static func combine<A, AAccess, B, BAccess>(
        _ a: ConfigKey<A, AAccess>,
        _ b: ConfigKey<B, BAccess>,
        _ transform: @escaping (A, B) -> Value
    ) -> ConfigKey<Value, ReadOnly> {
        ConfigKey<Value, ReadOnly>(
            "\(a.name)+\(b.name)",
            get: { registry in
                transform(a.get(registry: registry), b.get(registry: registry))
            },
            throwingGet: { registry in
                try transform(a.throwingGet(registry: registry), b.throwingGet(registry: registry))
            },
            set: { _, _ in },
            remove: { _ in },
            exists: { registry in
                a.exists(registry: registry) && b.exists(registry: registry)
            },
            onChange: { registry, observer in
                let emit = { observer(transform(a.get(registry: registry), b.get(registry: registry))) }
                let cancelA = a.onChange(registry: registry) { _ in emit() }
                let cancelB = b.onChange(registry: registry) { _ in emit() }
                return Cancellation {
                    cancelA.cancel()
                    cancelB.cancel()
                }
            }
        )
    }

    /// Combines two writable keys into a read-write key derived from both values
    ///
    /// Reads derive the combined value via `transform`; writes split it back into the two
    /// source values via `reverseTransform` and store each in its source key. Both sources
    /// must be writable.
    ///
    /// - Parameters:
    ///   - a: The first source key
    ///   - b: The second source key
    ///   - transform: Function that derives the combined value from both source values
    ///   - reverseTransform: Function that splits a combined value back into the two source values
    /// - Returns: A read-write key backed by both source keys
    /// - Warning: Writes are not atomic. The two source keys are set sequentially; if one
    ///   write fails or is ignored (e.g. its store is not writable), the sources may end up
    ///   in an inconsistent partial state.
    static func combine<A, B>(
        _ a: ConfigKey<A, ReadWrite>,
        _ b: ConfigKey<B, ReadWrite>,
        _ transform: @escaping (A, B) -> Value,
        _ reverseTransform: @escaping (Value) -> (A, B)
    ) -> ConfigKey<Value, ReadWrite> {
        ConfigKey<Value, ReadWrite>(
            "\(a.name)+\(b.name)",
            get: { registry in
                transform(a.get(registry: registry), b.get(registry: registry))
            },
            throwingGet: { registry in
                try transform(a.throwingGet(registry: registry), b.throwingGet(registry: registry))
            },
            set: { registry, newValue in
                let (newA, newB) = reverseTransform(newValue)
                a.set(registry: registry, newA)
                b.set(registry: registry, newB)
            },
            remove: { registry in
                a.remove(registry: registry)
                b.remove(registry: registry)
            },
            exists: { registry in
                a.exists(registry: registry) && b.exists(registry: registry)
            },
            onChange: { registry, observer in
                let emit = { observer(transform(a.get(registry: registry), b.get(registry: registry))) }
                let cancelA = a.onChange(registry: registry) { _ in emit() }
                let cancelB = b.onChange(registry: registry) { _ in emit() }
                return Cancellation {
                    cancelA.cancel()
                    cancelB.cancel()
                }
            }
        )
    }
}

public typealias ROConfigKey<Value> = ConfigKey<Value, ReadOnly>
public typealias RWConfigKey<Value> = ConfigKey<Value, ReadWrite>

@available(*, deprecated, renamed: "ROConfigKey")
public typealias ROKey<Value> = ConfigKey<Value, ReadOnly>
@available(*, deprecated, renamed: "RWConfigKey")
public typealias RWKey<Value> = ConfigKey<Value, ReadWrite>

public extension Configs {

    var keys: Keys { Keys() }

    struct Keys: ConfigNamespaceKeys {

        public init() {}

        /// Read-only permission for configuration keys
        ///
        /// Keys with this permission cannot be modified through the configuration system.
        @available(*, deprecated, renamed: "ReadOnly")
        public typealias ReadOnly = SwiftConfigs.ReadOnly

        /// Read-write permission for configuration keys
        ///
        /// Keys with this permission support both reading and writing operations.
        @available(*, deprecated, renamed: "ReadWrite")
        public typealias ReadWrite = SwiftConfigs.ReadWrite
    
        /// Configuration key with specified value type and access permissions
        ///
        /// Encapsulates all operations for a configuration value, including reading, writing,
        /// existence checking, and change observation. The `Access` type parameter enforces
        /// read-only or read-write permissions at compile time.
        @available(*, deprecated, renamed: "ConfigKey")
        public typealias Key<Value, Access: KeyAccess> = ConfigKey<Value, Access>
    }
}

public extension ConfigKey {

    init(
        _ name: String,
        store: @escaping (StoreRegistryType) -> ConfigStore,
        as transformer: ConfigTransformer<Value>,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool
    ) {
        self.init(name) { registry in
            Self.read(
                name,
                from: store(registry),
                as: transformer,
                default: defaultValue,
                cacheDefaultValue: cacheDefaultValue
            ) { fail, _ in
                ConfigSystem.fail(fail)
            }
        } throwingGet: { registry in
            try Self.read(
                name,
                from: store(registry),
                as: transformer,
                default: defaultValue,
                cacheDefaultValue: cacheDefaultValue
            ) { _, error in
                throw error
            }
        } set: { registry, newValue in
            let store = store(registry)
            if store.isWritable {
                do {
                    try store.set(transformer.encode(newValue), for: name)
                } catch {
                    ConfigSystem.fail(.storingFailed(key: name, error))
                }
            }
        } remove: { registry in
            let store = store(registry)
            if store.isWritable {
                try store.set(nil, for: name)
            }
        } exists: { registry in
            let store = store(registry)
            do {
                return try store.exists(name)
            } catch {
                ConfigSystem.fail(.existenceCheckFailed(key: name, error))
                return false
            }
        } onChange: { registry, observer in
            let store = store(registry)
            let cancellation = store.onChangeOfKey(name) { value in
                do {
                    if let value {
                        try observer(transformer.decode(value))
                    }
                } catch {
                    ConfigSystem.fail(.retrievalFailed(key: name, error))
                }
            }
            return cancellation
        }
        backingStore = store
    }

    private static func read(
        _ name: String,
        from store: ConfigStore,
        as transformer: ConfigTransformer<Value>,
        default defaultValue: () -> Value,
        cacheDefaultValue: Bool,
        onError: (ConfigFail, Error) throws -> Void
    ) rethrows -> Value {
        do {
            if let value = try store.get(name, as: transformer) {
                return value
            }
        } catch {
            try onError(.retrievalFailed(key: name, error), error)
        }
        let result = defaultValue()
        do {
            if cacheDefaultValue, store.isWritable, let value = try transformer.encode(result) {
                try store.set(value, for: name)
            }
        } catch {
            try onError(.storingFailed(key: name, error), error)
        }
        return result
    }

    /// Creates a configuration key with a specific store and transformer
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - transformer: How to encode/decode values for storage
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Tip: Use when you need to ensure the key is written to a specific store or when the key may be useful before the config system is bootstrapped. For most use cases, prefer `init(_:in:as:default:cacheDefaultValue:)`
    init(
        _ key: String,
        store: ConfigStore,
        as transformer: ConfigTransformer<Value>,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) {
        self.init(
            key,
            store: { _ in store },
            as: transformer,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key for a specific category with a transformer
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - transformer: How to encode/decode values for storage
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Recommended for most use cases as it integrates with the configuration system. For direct store access, use `init(_:store:as:default:cacheDefaultValue:)`
    init(
        _ key: String,
        in category: ConfigCategory,
        as transformer: ConfigTransformer<Value>,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) {
        self.init(
            key,
            store: { $0.store(for: category) },
            as: transformer,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key for values that can be converted to/from strings
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Uses the built-in string conversion transformer for encoding/decoding
    /// - Tip: Use when you need to ensure the key is written to a specific store or when the key may be useful before the config system is bootstrapped. For most use cases, prefer `init(_:in:default:cacheDefaultValue:)`
    init(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) where Value: LosslessStringConvertible {
        self.init(
            key,
            store: { _ in store },
            as: .stringConvertable,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key for string-convertible values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Returns `nil` when the key doesn't exist or conversion fails.
    init<T>(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false
    ) where T: LosslessStringConvertible, Value == T? {
        self.init(
            key,
            store: store,
            as: .optional(.stringConvertable),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key in a category for string-convertible values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Recommended for most use cases as it integrates with the configuration system. For direct store access, use `init(_:store:default:cacheDefaultValue:)`
    init(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) where Value: LosslessStringConvertible {
        self.init(
            key,
            store: { $0.store(for: category) },
            as: .stringConvertable,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key in a category for string-convertible values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Returns `nil` when the key doesn't exist or conversion fails. Recommended for most use cases as it integrates with the configuration system
    init<T>(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false
    ) where T: LosslessStringConvertible, Value == T? {
        self.init(
            key,
            store: { $0.store(for: category) },
            as: .optional(.stringConvertable),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key for enum and raw representable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Stores the raw value and converts back to the enum type on retrieval.
    init(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) where Value: RawRepresentable, Value.RawValue: LosslessStringConvertible {
        self.init(
            key,
            store: store,
            as: .rawRepresentable,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key in a category for enum and raw representable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Stores the raw value and converts back to the enum type on retrieval.
    init(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false
    ) where Value: RawRepresentable, Value.RawValue: LosslessStringConvertible {
        self.init(
            key,
            in: category,
            as: .rawRepresentable,
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key in a category for enum and raw representable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Returns `nil` when the key doesn't exist or raw value conversion fails.
    init<T>(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false
    ) where T: RawRepresentable, T.RawValue: LosslessStringConvertible, T? == Value {
        self.init(
            key,
            in: category,
            as: .optional(.rawRepresentable),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key for enum and raw representable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    /// - Note: Returns `nil` when the key doesn't exist or raw value conversion fails.
    init<T>(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false
    ) where T: RawRepresentable, T.RawValue: LosslessStringConvertible, T? == Value {
        self.init(
            key,
            store: store,
            as: .optional(.rawRepresentable),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key for JSON-encoded Codable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    ///   - decoder: The JSON decoder to use for deserialization
    ///   - encoder: The JSON encoder to use for serialization
    @_disfavoredOverload
    init(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false,
        decoder: JSONDecoder = JSONDecoder(),
        encoder: JSONEncoder = JSONEncoder()
    ) where Value: Codable {
        self.init(
            key,
            store: store,
            as: .json(decoder: decoder, encoder: encoder),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates a configuration key in a category for JSON-encoded Codable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist
    ///   - cacheDefaultValue: Whether to store the default value on first access
    ///   - decoder: The JSON decoder to use for deserialization
    ///   - encoder: The JSON encoder to use for serialization
    @_disfavoredOverload
    init(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value,
        cacheDefaultValue: Bool = false,
        decoder: JSONDecoder = JSONDecoder(),
        encoder: JSONEncoder = JSONEncoder()
    ) where Value: Codable {
        self.init(
            key,
            in: category,
            as: .json(decoder: decoder, encoder: encoder),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key in a category for JSON-encoded Codable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - category: The configuration category (determines which store to use)
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    ///   - decoder: The JSON decoder to use for deserialization
    ///   - encoder: The JSON encoder to use for serialization
    /// - Note: Returns `nil` when the key doesn't exist or JSON decoding fails.
    @_disfavoredOverload
    init<T>(
        _ key: String,
        in category: ConfigCategory,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false,
        decoder: JSONDecoder = JSONDecoder(),
        encoder: JSONEncoder = JSONEncoder()
    ) where T: Codable, T? == Value {
        self.init(
            key,
            in: category,
            as: .optional(.json(decoder: decoder, encoder: encoder)),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }

    /// Creates an optional configuration key for JSON-encoded Codable values
    ///
    /// - Parameters:
    ///   - key: The configuration key name
    ///   - store: The configuration store to use
    ///   - defaultValue: Value returned when key doesn't exist (typically `nil`)
    ///   - cacheDefaultValue: Whether to store the default value on first access
    ///   - decoder: The JSON decoder to use for deserialization
    ///   - encoder: The JSON encoder to use for serialization
    /// - Note: Returns `nil` when the key doesn't exist or JSON decoding fails.
    @_disfavoredOverload
    init<T>(
        _ key: String,
        store: ConfigStore,
        default defaultValue: @escaping @autoclosure () -> Value = nil,
        cacheDefaultValue: Bool = false,
        decoder: JSONDecoder = JSONDecoder(),
        encoder: JSONEncoder = JSONEncoder()
    ) where T: Codable, T? == Value {
        self.init(
            key,
            store: store,
            as: .optional(.json(decoder: decoder, encoder: encoder)),
            default: defaultValue(),
            cacheDefaultValue: cacheDefaultValue
        )
    }
}

#if compiler(>=5.6)
    extension Configs.Keys: Sendable {}
    extension ConfigKey: @unchecked Sendable {}
#endif
