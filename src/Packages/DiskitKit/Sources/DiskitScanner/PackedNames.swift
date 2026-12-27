/// Where one name's bytes lie in a packed buffer: its display
/// bytes at `start` and its comparison bytes at `comparisonStart`, which is
/// `start` when the two are the same bytes, stored once.
package struct NameSpan: Hashable, Sendable {
    package let start: Int
    package let comparisonStart: Int
    package let displayCount: UInt32
    package let comparisonCount: UInt32

    var displayRange: Range<Int> { start ..< start + Int(displayCount) }
    var comparisonRange: Range<Int> {
        comparisonStart ..< comparisonStart + Int(comparisonCount)
    }
}

/// An entry's name: owned text, or a span of the packed buffer an adapter
/// shares among one folder's entries. A packed name makes its
/// `String` or array only when one is asked for.
public struct DiscoveredName: Hashable, Sendable {
    private enum Storage: Sendable {
        case owned(display: String, comparison: [UInt8])
        case packed(buffer: [UInt8], span: NameSpan)
    }

    private let storage: Storage

    /// `comparison` defaults to the display name's UTF-8 bytes.
    public init(display: String, comparison: [UInt8]? = nil) {
        storage = .owned(
            display: display,
            comparison: comparison ?? Array(display.utf8)
        )
    }

    /// A raw name in a folder's packed buffer: the display name is its bytes
    /// decoded as UTF-8, invalid sequences repaired, as adapters decoded them.
    package init(packed buffer: [UInt8], span: NameSpan) {
        storage = .packed(buffer: buffer, span: span)
    }

    /// The same span in `buffer`: an adapter gathers a folder's names into
    /// scratch, then moves each name into the folder's finished buffer.
    /// An owned name is returned as it is.
    package func repacked(in buffer: [UInt8]) -> DiscoveredName {
        guard case let .packed(_, span) = storage else { return self }
        return DiscoveredName(packed: buffer, span: span)
    }

    public var display: String {
        switch storage {
        case let .owned(display, _): display
        case let .packed(buffer, span):
            String(decoding: buffer[span.displayRange], as: UTF8.self)
        }
    }

    public var comparison: [UInt8] {
        switch storage {
        case let .owned(_, comparison): comparison
        case let .packed(buffer, span): Array(buffer[span.comparisonRange])
        }
    }

    /// The display and comparison bytes in place, copying neither.
    func withBytes<Result>(
        _ body: (UnsafeBufferPointer<UInt8>, UnsafeBufferPointer<UInt8>) throws -> Result
    ) rethrows -> Result {
        switch storage {
        case let .owned(display, comparison):
            return try comparison.withUnsafeBufferPointer { comparisonBytes in
                if let result = try display.utf8.withContiguousStorageIfAvailable({
                    try body($0, comparisonBytes)
                }) {
                    return result
                }
                // A bridged string without contiguous UTF-8 is copied once.
                var native = display
                return try native.withUTF8 { try body($0, comparisonBytes) }
            }
        case let .packed(buffer, span):
            return try buffer.withUnsafeBufferPointer { bytes in
                try body(
                    UnsafeBufferPointer(rebasing: bytes[span.displayRange]),
                    UnsafeBufferPointer(rebasing: bytes[span.comparisonRange])
                )
            }
        }
    }

    // The same values `DiscoveredEntry`'s synthesized conformance compared
    // and hashed: the display string, then the comparison bytes.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.display == rhs.display && lhs.comparison == rhs.comparison
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(display)
        hasher.combine(comparison)
    }
}

/// One folder's raw names, gathered for one packed buffer. An
/// adapter lends one to each listing and reuses it, so gathering allocates
/// only while it grows past every folder before.
package struct PackedNameScratch: Sendable {
    private var bytes: [UInt8] = []

    package init() {}

    /// Appends a raw name, stored once as both display and comparison bytes.
    package mutating func append(_ raw: UnsafeRawBufferPointer) -> NameSpan {
        let start = bytes.count
        bytes.append(contentsOf: raw)
        return NameSpan(
            start: start,
            comparisonStart: start,
            displayCount: UInt32(raw.count),
            comparisonCount: UInt32(raw.count)
        )
    }

    /// Appends a UTF-16 name, as Windows and NTFS store names:
    /// its display bytes are the units as UTF-8, each unpaired surrogate
    /// repaired as `String(decoding:as: UTF16.self)` repairs it, and its
    /// comparison bytes are the units' UTF-16LE bytes, stored after them,
    /// at the next even offset.
    package mutating func append(utf16 units: UnsafeBufferPointer<UInt16>) -> NameSpan {
        let start = bytes.count
        _ = transcode(
            units.makeIterator(),
            from: UTF16.self,
            to: UTF8.self,
            stoppingOnError: false
        ) { bytes.append($0) }
        let displayEnd = bytes.count
        // The UTF-16LE bytes start at an even offset, so they can be read
        // in place as aligned UTF-16 units, as a Windows name passed to the
        // system must be.
        if !displayEnd.isMultiple(of: 2) { bytes.append(0) }
        let comparisonStart = bytes.count
        for unit in units {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit >> 8))
        }
        return NameSpan(
            start: start,
            comparisonStart: comparisonStart,
            displayCount: UInt32(displayEnd - start),
            comparisonCount: UInt32(units.count * 2)
        )
    }

    /// The names gathered, in one exactly sized buffer: one allocation, none
    /// for a folder without names. Empties the scratch, keeping its capacity.
    package mutating func take() -> [UInt8] {
        defer { bytes.removeAll(keepingCapacity: true) }
        guard !bytes.isEmpty else { return [] }
        return bytes.withUnsafeBufferPointer { Array($0) }
    }

    /// The names gathered, shared rather than copied: a lent listing's
    /// entries pack into it.
    package var buffer: [UInt8] { bytes }

    /// Empties the scratch, keeping its capacity if asked. The buffer stays
    /// in place only once nothing else shares it.
    package mutating func removeAll(keepingCapacity: Bool) {
        bytes.removeAll(keepingCapacity: keepingCapacity)
    }
}

/// The store's names, packed into one growing buffer. A `NameID`
/// indexes `spans`. Copies share both arrays until one changes, as the
/// store's arrays of names did.
struct NameArena: Sendable {
    private(set) var bytes: [UInt8] = []
    private(set) var spans: [NameSpan] = []

    var count: Int { spans.count }
    /// Names stored before the spans grow, for developer attribution.
    var capacity: Int { spans.capacity }

    func contains(_ id: NameID) -> Bool { spans.indices.contains(Int(id.rawValue)) }

    /// Makes the display string, for a name that is shown.
    func display(_ index: Int) -> String {
        String(decoding: bytes[spans[index].displayRange], as: UTF8.self)
    }

    /// The display bytes in place.
    func withDisplayBytes<Result>(
        _ index: Int,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> Result
    ) rethrows -> Result {
        let range = spans[index].displayRange
        return try bytes.withUnsafeBufferPointer {
            try body(UnsafeBufferPointer(rebasing: $0[range]))
        }
    }

    /// The comparison bytes, sharing the arena's storage.
    func comparison(_ index: Int) -> ArraySlice<UInt8> {
        bytes[spans[index].comparisonRange]
    }

    /// The order of two names' display strings, as `String` comparison
    /// orders them: negative, zero or positive. ASCII names, whose strings
    /// order and compare as their bytes do, are compared in place; any other
    /// pair is decoded first.
    /// simplified: two `String`s per comparison involving a non-ASCII name
    /// over 15 bytes, so sorting such a folder by name allocates per
    /// comparison. Upgrade path: compare normalized scalars in place, or
    /// decode each name once per page.
    func displayOrder(_ left: Int, _ right: Int) -> Int {
        if left == right { return 0 }
        let leftRange = spans[left].displayRange
        let rightRange = spans[right].displayRange
        let inPlace: Int? = bytes.withUnsafeBufferPointer { stored in
            let leftBytes = stored[leftRange]
            let rightBytes = stored[rightRange]
            guard !leftBytes.contains(where: { $0 >= 0x80 }),
                  !rightBytes.contains(where: { $0 >= 0x80 }) else { return nil }
            // One pass to the first difference orders them; with none, the
            // shorter name comes first.
            for (leftByte, rightByte) in zip(leftBytes, rightBytes) where leftByte != rightByte {
                return leftByte < rightByte ? -1 : 1
            }
            return leftBytes.count == rightBytes.count ? 0 : leftBytes.count < rightBytes.count ? -1 : 1
        }
        if let inPlace { return inPlace }
        let leftName = display(left)
        let rightName = display(right)
        if leftName == rightName { return 0 }
        return leftName < rightName ? -1 : 1
    }

    /// Whether name `index` is the name these bytes make, as `NameKey`
    /// compared: comparison bytes exactly and display strings by `String`
    /// equality, decoded only when their bytes differ.
    func matches(
        _ index: Int,
        display: UnsafeBufferPointer<UInt8>,
        comparison: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let span = spans[index]
        return bytes.withUnsafeBufferPointer { stored in
            guard UnsafeBufferPointer(rebasing: stored[span.comparisonRange])
                .elementsEqual(comparison) else { return false }
            let storedDisplay = UnsafeBufferPointer(rebasing: stored[span.displayRange])
            if storedDisplay.elementsEqual(display) { return true }
            return String(decoding: storedDisplay, as: UTF8.self)
                == String(decoding: display, as: UTF8.self)
        }
    }

    /// Appends a name, storing its comparison bytes only where they differ
    /// from its display bytes. The caller checks the id range.
    mutating func append(
        display: UnsafeBufferPointer<UInt8>,
        comparison: UnsafeBufferPointer<UInt8>
    ) -> NameID {
        let id = NameID(rawValue: UInt32(spans.count))
        let start = bytes.count
        bytes.append(contentsOf: display)
        var comparisonStart = start
        if !display.elementsEqual(comparison) {
            comparisonStart = bytes.count
            bytes.append(contentsOf: comparison)
        }
        spans.append(NameSpan(
            start: start,
            comparisonStart: comparisonStart,
            displayCount: UInt32(display.count),
            comparisonCount: UInt32(comparison.count)
        ))
        return id
    }
}

/// Finds an arena's names by their bytes without a key object per name:
/// open addressing over `UInt64` slots, each a name id below a
/// tag of its hash, zero when empty. The hash is `NameKey`'s, of the
/// comparison bytes alone.
struct NameIndex: Sendable {
    private var slots: [UInt64] = []
    private(set) var count = 0

    /// Names the index holds before it grows.
    var capacity: Int { slots.count - slots.count / 4 }

    static func hash(_ comparison: UnsafeBufferPointer<UInt8>) -> Int {
        var hasher = Hasher()
        hasher.combine(comparison.count)
        hasher.combine(bytes: UnsafeRawBufferPointer(comparison))
        return hasher.finalize()
    }

    private static func tag(_ hash: Int) -> UInt64 {
        (UInt64(UInt(bitPattern: hash)) >> 32) | 0x8000_0000
    }

    /// The name with these bytes, or the empty slot where it would go.
    func probe(
        hash: Int,
        display: UnsafeBufferPointer<UInt8>,
        comparison: UnsafeBufferPointer<UInt8>,
        in arena: NameArena
    ) -> (found: NameID?, slot: Int) {
        guard !slots.isEmpty else { return (nil, -1) }
        let mask = slots.count - 1
        let tag = Self.tag(hash)
        var index = hash & mask
        while true {
            let slot = slots[index]
            if slot == 0 { return (nil, index) }
            if slot >> 32 == tag {
                let id = UInt32(truncatingIfNeeded: slot)
                if arena.matches(Int(id), display: display, comparison: comparison) {
                    return (NameID(rawValue: id), index)
                }
            }
            index = (index + 1) & mask
        }
    }

    /// Grows, if needed, so one more name fits. Returns whether it grew,
    /// which moves every slot `probe` returned.
    @discardableResult
    mutating func reserveOneMore(in arena: NameArena) -> Bool {
        guard count + 1 > capacity else { return false }
        let size = max(16, slots.count * 2)
        slots = [UInt64](repeating: 0, count: size)
        let mask = size - 1
        arena.bytes.withUnsafeBufferPointer { bytes in
            for (id, span) in arena.spans.enumerated() where id < count {
                let hash = Self.hash(UnsafeBufferPointer(rebasing: bytes[span.comparisonRange]))
                var index = hash & mask
                while slots[index] != 0 { index = (index + 1) & mask }
                slots[index] = Self.tag(hash) << 32 | UInt64(id)
            }
        }
        return true
    }

    /// Stores `id` in the empty `slot` that `probe` returned after the last
    /// `reserveOneMore`.
    mutating func insert(_ id: NameID, hash: Int, at slot: Int) {
        slots[slot] = Self.tag(hash) << 32 | UInt64(id.rawValue)
        count += 1
    }
}
