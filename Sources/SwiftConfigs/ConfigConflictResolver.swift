import Foundation

/// A value paired with the time it was last written, if known
public struct Versioned<Value> {

    public let value: Value
    /// `nil` when versioning is disabled or the value was written without a timestamp
    public let modifiedAt: Date?

    public init(value: Value, modifiedAt: Date?) {
        self.value = value
        self.modifiedAt = modifiedAt
    }
}

/// Consulted only when both sides hold a value and the values differ
public struct ConfigConflictResolver<Value> {

    private let _resolve: (Versioned<Value>, Versioned<Value>) -> Value

    /// Creates a resolver from a closure receiving the primary and the secondary value
    public init(_ resolve: @escaping (_ primary: Versioned<Value>, _ secondary: Versioned<Value>) -> Value) {
        _resolve = resolve
    }

    public func resolve(primary: Versioned<Value>, secondary: Versioned<Value>) -> Value {
        _resolve(primary, secondary)
    }

    /// The primary side always wins
    public static var primary: ConfigConflictResolver {
        ConfigConflictResolver { primary, _ in primary.value }
    }

    /// The secondary side always wins
    public static var secondary: ConfigConflictResolver {
        ConfigConflictResolver { _, secondary in secondary.value }
    }

    /// Needs `.modificationDate` versioning; a missing date counts as oldest, a tie picks the primary side
    public static var newest: ConfigConflictResolver {
        ConfigConflictResolver { primary, secondary in
            switch (primary.modifiedAt, secondary.modifiedAt) {
            case let (primaryDate?, secondaryDate?):
                return secondaryDate > primaryDate ? secondary.value : primary.value
            case (nil, _?):
                return secondary.value
            default:
                return primary.value
            }
        }
    }

    /// Resolves the conflict with a closure receiving the primary and the secondary value
    public static func custom(_ resolve: @escaping (_ primary: Value, _ secondary: Value) -> Value) -> ConfigConflictResolver {
        ConfigConflictResolver { primary, secondary in
            resolve(primary.value, secondary.value)
        }
    }

    /// One-sided entries are kept, so an entry removed on one side reappears from the other
    public static func merge<Key, Element>(
        values: ConfigConflictResolver<Element>
    ) -> ConfigConflictResolver where Value == [Key: Element] {
        ConfigConflictResolver { primary, secondary in
            primary.value.merging(secondary.value) { primaryElement, secondaryElement in
                values.resolve(
                    primary: Versioned(value: primaryElement, modifiedAt: primary.modifiedAt),
                    secondary: Versioned(value: secondaryElement, modifiedAt: secondary.modifiedAt)
                )
            }
        }
    }
}

public extension ConfigConflictResolver where Value: Comparable {

    /// The greater value wins
    static var max: ConfigConflictResolver {
        ConfigConflictResolver { Swift.max($0.value, $1.value) }
    }

    /// The smaller value wins
    static var min: ConfigConflictResolver {
        ConfigConflictResolver { Swift.min($0.value, $1.value) }
    }
}

public extension ConfigConflictResolver where Value: SetAlgebra {

    /// Both sides are combined into their union
    static var union: ConfigConflictResolver {
        ConfigConflictResolver { $0.value.union($1.value) }
    }
}
