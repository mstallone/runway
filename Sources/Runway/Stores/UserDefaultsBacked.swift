import Foundation

extension UserDefaults {
    /// Reads a `String`-backed `RawRepresentable` value, falling back when unset or unrecognized.
    func enumValue<T: RawRepresentable>(forKey key: String, default fallback: T) -> T where T.RawValue == String {
        string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
    }

    /// Reads a stored `Bool`, returning `fallback` when the key is unset.
    func bool(forKey key: String, default fallback: Bool) -> Bool {
        object(forKey: key) as? Bool ?? fallback
    }
}

/// A `String`-raw enum persisted under a fixed `UserDefaults.standard` key with a default fallback.
/// Stores using an injected `UserDefaults` use `UserDefaults.enumValue(forKey:default:)` directly.
protocol UserDefaultsBacked: RawRepresentable where RawValue == String {
    static var key: String { get }
    static var fallback: Self { get }
}

extension UserDefaultsBacked {
    /// Live value read from `UserDefaults.standard`.
    static var current: Self {
        UserDefaults.standard.enumValue(forKey: key, default: fallback)
    }
}
