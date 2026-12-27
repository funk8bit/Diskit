import Foundation

/// The encoded bytes of one large snapshot array, reused while it is
/// unchanged. Selection, tree and emphasis commands republish the whole
/// snapshot, and re-encoding thousands of unchanged map items dominated each
/// reply.
struct EncodedFragment<Value: Encodable & Equatable> {
    private var value: Value?
    private var data = Data()

    mutating func encoded(_ next: Value, with encoder: JSONEncoder) throws -> Data {
        if let value, value == next { return data }
        data = try encoder.encode(next)
        value = next
        return data
    }
}

enum JSONFragments {
    /// The `"key":[]` member text that `splice` replaces, made once per key.
    static func member(_ key: String) -> Data { Data("\"\(key)\":[]".utf8) }

    /// Replaces the one `member` (`"key":[]`, from `member(_:)`) of `encoded`
    /// with `"key":fragment`, in place, so a held buffer is reused.
    ///
    /// Quotes inside encoded strings are always escaped, so the unescaped
    /// member text can only be a key. Returns false, leaving `encoded`
    /// unchanged, when it does not occur exactly once (for example, a
    /// dictionary key with the same text); callers then encode the whole value
    /// instead.
    static func splice(_ encoded: inout Data, member: Data, fragment: Data) -> Bool {
        guard let found = encoded.range(of: member),
              encoded.range(of: member, in: found.upperBound..<encoded.endIndex) == nil else { return false }
        encoded.replaceSubrange(found.upperBound - 2..<found.upperBound, with: fragment)
        return true
    }
}
