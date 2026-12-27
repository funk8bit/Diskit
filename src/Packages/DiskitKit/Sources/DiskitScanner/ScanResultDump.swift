import Foundation

/// The profilers' `--dump FILE`: every node of a finished result, one line per
/// node sorted by path, so two builds' results can be compared.
package enum ScanResultDump {
    /// Writes every node below and including `root`, one line per node sorted
    /// by path: the path relative to the scanned folder (`.` for it), kind,
    /// reported bytes (`-` when unknown), contributed and aggregate bytes,
    /// completeness and flags, tab-separated. Returns the report entry: the
    /// line count, or why the dump could not be written.
    package static func write(service: ScanService, scan: ScanID, root: NodeRecord, to path: String) async -> [String: Any] {
        var lines = [line(path: ".", record: root)]
        var pending = [(root.id, "")]
        do {
            while let (parent, prefix) = pending.popLast() {
                var cursor: TreePageCursor?
                repeat {
                    let page = try await service.treeChildren(TreeChildrenQuery(
                        scan: scan, root: root.id, parent: parent,
                        sort: TreeSortDescriptor(.name, ascending: true), pageSize: 1_000, cursor: cursor
                    ))
                    for row in page.items {
                        let rowPath = prefix + escaped(row.displayName)
                        lines.append(line(path: rowPath, record: row.record))
                        if row.hasChildren { pending.append((row.record.id, rowPath + "/")) }
                    }
                    cursor = page.nextCursor
                } while cursor != nil
            }
            lines.sort()
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        } catch {
            return ["path": path, "error": "could not write the dump: \(error)"]
        }
        return ["path": path, "lines": lines.count]
    }

    package static func line(path: String, record: NodeRecord) -> String {
        [
            path, "\(record.kind)", record.reportedBytes.map { "\($0)" } ?? "-",
            "\(record.contributedBytes)", "\(record.aggregateBytes)", "\(record.completeness)",
            "\(record.flags.rawValue)",
        ].joined(separator: "\t")
    }

    /// A name with the dump's separators escaped: backslash, tab, newline and
    /// carriage return.
    package static func escaped(_ name: String) -> String {
        var result = ""
        for character in name.unicodeScalars {
            switch character {
            case "\\": result += "\\\\"
            case "\t": result += "\\t"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            default: result.unicodeScalars.append(character)
            }
        }
        return result
    }
}
