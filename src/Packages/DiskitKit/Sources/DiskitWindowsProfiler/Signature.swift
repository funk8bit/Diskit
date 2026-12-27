import DiskitScanner
import Foundation

/// Developer equivalence check. Scans one directory at a time, so
/// hard-link ownership follows the deterministic traversal order, and
/// writes one canonical row per node in raw-path order. A row starts with the
/// node's raw path: `.` for the root, then `/` and each component's raw name
/// bytes (`HierarchyItem.comparisonName`; UTF-16LE on Windows) in lowercase hex,
/// so a name repaired for display keeps its own identity; the display path
/// follows in its own column, and owners are named by raw path.
/// Two builds agree when their row files are identical.
enum ProfilerSignature {
    static func rows(
        service: ScanService,
        scan: ScanID,
        root: NodeID,
        progress: ScanProgress
    ) async throws -> [String] {
        var items: [NodeID: HierarchyItem] = [:]
        var focuses = [root]
        var queried: Set<NodeID> = []
        while let focus = focuses.popLast() {
            guard queried.insert(focus).inserted else { continue }
            let page = try await service.projection(HierarchyQuery(
                scan: scan,
                focusedNode: focus,
                visibleDepth: 64
            ))
            for item in page.items {
                items[item.record.id] = item
                if item.hasHiddenDescendants { focuses.append(item.record.id) }
            }
        }
        var paths: [NodeID: (raw: String, display: String)] = [:]
        var unresolved = Array(items.values)
        while !unresolved.isEmpty {
            var deferred: [HierarchyItem] = []
            for item in unresolved {
                if let parent = item.record.parent {
                    guard let path = paths[parent] else {
                        deferred.append(item)
                        continue
                    }
                    paths[item.record.id] = (
                        path.raw + "/" + hex(item.comparisonName),
                        path.display + "/" + item.displayName
                    )
                } else {
                    paths[item.record.id] = (".", ".")
                }
            }
            guard deferred.count < unresolved.count else {
                throw ProfilerSignatureError.missingParent
            }
            unresolved = deferred
        }
        // Raw paths are unique, so sorting by them is a total order.
        var seen: Set<String> = []
        for path in paths.values where !seen.insert(path.raw).inserted {
            throw ProfilerSignatureError.duplicatePath(path.raw)
        }
        let ordered = items.values.sorted {
            paths[$0.record.id]!.raw < paths[$1.record.id]!.raw
        }
        var rows = ordered.map { item -> String in
            let record = item.record
            let path = paths[record.id]!
            let owner = record.storageOwner.flatMap { paths[$0]?.raw } ?? "-"
            let completeness: String
            switch record.completeness {
            case .discovering:
                completeness = "discovering"
            case .complete:
                completeness = "complete"
            case let .incomplete(knownBytes, reasons):
                completeness = "incomplete:\(knownBytes):\(reasons.rawValue)"
            }
            return [
                path.raw,
                "display=\(path.display)",
                "kind=\(record.kind.rawValue)",
                "reported=\(record.reportedBytes.map(String.init) ?? "-")",
                "contributed=\(record.contributedBytes)",
                "aggregate=\(record.aggregateBytes)",
                completeness,
                "flags=\(record.flags.rawValue)",
                "owner=\(owner)",
            ].joined(separator: "\t")
        }
        rows.append("issues=\(progress.issueCount)\t" + progress.issueCounts.map {
            "\($0.category.rawValue):\($0.count)"
        }.joined(separator: ","))
        return rows
    }

    /// FNV-1a over the rows, for a short receipt line.
    static func digest(_ rows: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for row in rows {
            for byte in row.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
            hash = (hash ^ 0x0A) &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private static let hexDigits = Array("0123456789abcdef")

    private static func hex(_ bytes: [UInt8]) -> String {
        var text = ""
        text.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            text.append(hexDigits[Int(byte >> 4)])
            text.append(hexDigits[Int(byte & 0x0F)])
        }
        return text
    }
}

enum ProfilerSignatureError: Error {
    case missingParent
    /// Two nodes share a raw path, which no adapter should deliver.
    case duplicatePath(String)
}
