import Foundation

/// Presentation metadata crosses the bridge separately from paths/identities.
/// Native consumers localize keys; English stays available for older consumers
/// and diagnostic descriptions. Arguments are substituted once, never parsed
/// as format strings (filenames and OS diagnostics may contain braces/percent).
public struct ProductMessage: Codable, Sendable, Equatable {
    public let key: ProductMessageKey
    public let arguments: [String: String]
    public let count: UInt64?
    public let messages: [String: ProductMessage]?

    public init(_ key: ProductMessageKey, arguments: [String: String] = [:], count: UInt64? = nil,
                messages: [String: ProductMessage] = [:]) {
        self.key = key
        self.arguments = arguments
        self.count = count
        self.messages = messages.isEmpty ? nil : messages
    }

    public var english: String {
        let template = count == 1 ? key.englishSingular : key.english
        let source = count.map { template.replacingOccurrences(of: "%llu", with: String($0)) } ?? template
        let values = arguments.merging(messages?.mapValues(\.english) ?? [:]) { _, nested in nested }
        var result = ""
        var index = source.startIndex
        while index < source.endIndex {
            if source[index] == "{", let end = source[index...].firstIndex(of: "}"),
               let value = values[String(source[source.index(after: index)..<end])] {
                result += value
                index = source.index(after: end)
            } else {
                result.append(source[index])
                index = source.index(after: index)
            }
        }
        return result
    }

    /// `error` as people read it: its own message when it has one, otherwise
    /// `error.internal` naming its Swift description as a diagnostic code.
    public init(error: any Error) {
        if let error = error as? any ProductMessageError {
            self = error.productMessage
        } else {
            self.init(.error_internal, arguments: ["code": String(describing: error)])
        }
    }
}

/// An error that can reach people, described by a catalog key rather than its
/// Swift description (`String(describing:)` stays for diagnostics).
public protocol ProductMessageError: Error {
    var productMessage: ProductMessage { get }
}
