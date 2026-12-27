public enum NTFSAllocationBreakdownError: Error, Equatable, Sendable {
    /// A cluster count, byte count or total including this record does not
    /// fit 64 bits, so the volume's accounting is invalid.
    case arithmeticOverflow(recordNumber: UInt64)
    /// The volume's cluster counts give no used or total byte count.
    case invalidVolumeGeometry
}

/// Splits a volume's allocation by where it lives, to explain a scan total
/// above the volume's used clusters. It counts streams the way the
/// semantic scan does (resident data at its 8-byte-aligned length, non-resident
/// data by the clusters its runs hold) and also the clusters the scan leaves
/// out, by record category. An extension record counts with an in-use base of
/// the same number and sequence; any other extension counts on the
/// `unresolvedExtensions` line, outside every total.
public struct NTFSAllocationBreakdown {
    private struct Record {
        var sequence: UInt16 = 0
        var isDirectory = false
        var parent: UInt64?
        var name = ""
        var hardLinks: UInt16 = 0
        var residentStreams: UInt64 = 0
        var residentBytes: UInt64 = 0
        var dataClusters: UInt64 = 0
        var sparseDataClusters: UInt64 = 0
        var indexClusters: UInt64 = 0
        var otherClusters: UInt64 = 0
        var overflowed = false

        static var counts: [WritableKeyPath<Record, UInt64>] {
            [\.residentStreams, \.residentBytes, \.dataClusters, \.sparseDataClusters,
             \.indexClusters, \.otherClusters]
        }

        mutating func add(_ value: UInt64, to field: WritableKeyPath<Record, UInt64>) {
            let (sum, overflow) = self[keyPath: field].addingReportingOverflow(value)
            self[keyPath: field] = sum
            overflowed = overflowed || overflow
        }
    }

    private struct Totals {
        var nodes: UInt64 = 0
        var residentStreams: UInt64 = 0
        var residentBytes: UInt64 = 0
        var dataHeldBytes: UInt64 = 0
        var dataSparseBytes: UInt64 = 0
        var directoryIndexBytes: UInt64 = 0
        var uncountedIndexBytes: UInt64 = 0
        var uncountedOtherBytes: UInt64 = 0
        var scanEquivalent: UInt64 = 0

        mutating func add(_ other: Totals, record number: UInt64) throws {
            let fields: [WritableKeyPath<Totals, UInt64>] = [
                \.nodes, \.residentStreams, \.residentBytes, \.dataHeldBytes, \.dataSparseBytes,
                \.directoryIndexBytes, \.uncountedIndexBytes, \.uncountedOtherBytes, \.scanEquivalent,
            ]
            for field in fields {
                self[keyPath: field] = try checked(
                    self[keyPath: field].addingReportingOverflow(other[keyPath: field]),
                    record: number
                )
            }
        }
    }

    private static let rootRecord: UInt64 = 5
    private static let extendRecord: UInt64 = 11
    private var records: [UInt64: Record] = [:]
    private var extensions: [UInt64: (base: NTFSFileReference, record: Record)] = [:]
    private var inUseRecords: UInt64 = 0

    public init() {}

    public mutating func consume(recordNumber: UInt64, record: NTFSFileRecord) {
        guard record.header.isInUse else { return }
        inUseRecords += 1
        let baseReference = record.header.baseFileRecord
        let isBase = baseReference.rawValue == 0
        var entry = Record()
        entry.sequence = record.header.sequenceNumber
        if isBase {
            entry.isDirectory = record.header.isDirectory
            entry.hardLinks = record.header.hardLinkCount
            let name = record.fileNames.first { $0.namespace != NTFSFileName.dosNamespace } ??
                record.fileNames.first
            if let name {
                entry.parent = name.parent.recordNumber
                entry.name = String(decoding: name.name, as: UTF16.self)
            }
        }
        for attribute in record.attributes {
            switch attribute.form {
            case let .resident(value):
                if attribute.typeCode == NTFSAttribute.dataType {
                    entry.add(1, to: \.residentStreams)
                    entry.add((UInt64(value.count) + 7) & ~UInt64(7), to: \.residentBytes)
                }
            case let .nonresident(stream):
                let held: WritableKeyPath<Record, UInt64> = switch attribute.typeCode {
                case NTFSAttribute.dataType: \.dataClusters
                case NTFSAttribute.indexAllocationType: \.indexClusters
                default: \.otherClusters
                }
                for run in stream.runs {
                    if run.startingLCN != nil {
                        entry.add(run.clusterCount, to: held)
                    } else if attribute.typeCode == NTFSAttribute.dataType {
                        entry.add(run.clusterCount, to: \.sparseDataClusters)
                    }
                }
            }
        }
        if isBase {
            records[recordNumber] = entry
        } else {
            extensions[recordNumber] = (baseReference, entry)
        }
    }

    /// Throws `NTFSAllocationBreakdownError` naming the record whose counts,
    /// bytes or contribution to a total overflow, rather than trapping.
    public func report(geometry: NTFSVolumeGeometry) throws -> String {
        let cluster = UInt64(geometry.bytesPerCluster)
        let (volumeBytes, volumeOverflow) = geometry.totalClusters.multipliedReportingOverflow(by: cluster)
        guard !volumeOverflow, geometry.freeClusters <= geometry.totalClusters else {
            throw NTFSAllocationBreakdownError.invalidVolumeGeometry
        }
        let used = (geometry.totalClusters - geometry.freeClusters) * cluster
        let overflowed = records.filter { $0.value.overflowed }.map { $0.key } +
            extensions.filter { $0.value.record.overflowed }.map { $0.key }
        if let number = overflowed.min() {
            throw NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: number)
        }

        // Extensions join their bases here, so consumption order does not matter.
        var bases = records
        var unresolved: [(number: UInt64, record: Record)] = []
        for (number, item) in extensions.sorted(by: { $0.key < $1.key }) {
            guard var base = bases[item.base.recordNumber],
                  base.sequence == item.base.sequenceNumber
            else {
                unresolved.append((number, item.record))
                continue
            }
            for field in Record.counts { base.add(item.record[keyPath: field], to: field) }
            guard !base.overflowed else {
                throw NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: number)
            }
            bases[item.base.recordNumber] = base
        }

        func lineTotals(_ record: Record, number: UInt64) throws -> Totals {
            func bytes(_ clusters: UInt64) throws -> UInt64 {
                try checked(clusters.multipliedReportingOverflow(by: cluster), record: number)
            }
            var line = Totals()
            line.nodes = 1
            line.residentStreams = record.residentStreams
            line.residentBytes = record.residentBytes
            line.dataHeldBytes = try bytes(record.dataClusters)
            line.dataSparseBytes = try bytes(record.sparseDataClusters)
            if record.isDirectory {
                line.directoryIndexBytes = try bytes(record.indexClusters)
            } else {
                line.uncountedIndexBytes = try bytes(record.indexClusters)
            }
            line.uncountedOtherBytes = try bytes(record.otherClusters)
            let scan = try checked(
                line.residentBytes.addingReportingOverflow(line.dataHeldBytes), record: number
            )
            line.scanEquivalent = try checked(
                scan.addingReportingOverflow(line.directoryIndexBytes), record: number
            )
            return line
        }

        var categoryOf: [UInt64: String] = [:]
        func category(_ number: UInt64) -> String {
            if let known = categoryOf[number] { return known }
            var chain: [UInt64] = []
            var current = number
            var result = "user"
            while chain.count < 256 {
                if let known = categoryOf[current] { result = known; break }
                if current < 16 && current != Self.rootRecord {
                    result = current == Self.extendRecord && current != number ? "extend" : "system"
                    break
                }
                chain.append(current)
                guard let parent = records[current]?.parent, parent != current,
                      current != Self.rootRecord else { break }
                current = parent
            }
            for member in chain { categoryOf[member] = result }
            return result
        }

        var totals: [String: Totals] = [:]
        var scan: UInt64 = 0
        var multiLinkNodes: UInt64 = 0
        var multiLinkBytes: UInt64 = 0
        var systemLines: [(number: UInt64, line: String)] = []
        var extendNodes: [(bytes: UInt64, line: String)] = []
        for (number, record) in bases.sorted(by: { $0.key < $1.key }) {
            let kind = category(number)
            let line = try lineTotals(record, number: number)
            try totals[kind, default: Totals()].add(line, record: number)
            scan = try checked(scan.addingReportingOverflow(line.scanEquivalent), record: number)
            if record.hardLinks > 1 && !record.isDirectory {
                multiLinkNodes += 1
                multiLinkBytes = try checked(
                    multiLinkBytes.addingReportingOverflow(line.scanEquivalent), record: number
                )
            }
            // One of the two index fields is zero.
            let detail = "name=\(record.name) scan=\(line.scanEquivalent) resident=\(line.residentBytes) " +
                "data=\(line.dataHeldBytes) sparse=\(line.dataSparseBytes) " +
                "index=\(line.directoryIndexBytes + line.uncountedIndexBytes) other=\(line.uncountedOtherBytes)"
            if kind == "system" {
                systemLines.append((number, "system.\(number) \(detail)"))
            } else if kind == "extend" {
                let held = try checked(
                    line.scanEquivalent.addingReportingOverflow(line.uncountedIndexBytes), record: number
                )
                let bytes = try checked(
                    held.addingReportingOverflow(line.uncountedOtherBytes), record: number
                )
                extendNodes.append((bytes, "extend.\(number) \(detail)"))
            }
        }
        var lost = Totals()
        for (number, record) in unresolved {
            try lost.add(try lineTotals(record, number: number), record: number)
        }

        var lines = [
            "bytesPerCluster=\(cluster)",
            "bytesPerFileRecord=\(geometry.bytesPerFileRecord)",
            "volumeTotalBytes=\(volumeBytes)",
            "volumeUsedBytes=\(used)",
            "mftValidDataLength=\(geometry.mftValidDataLength)",
            "inUseRecords=\(inUseRecords)",
            "baseRecords=\(records.count)",
            "scanEquivalentBytes=\(scan)",
            "scanMinusUsedBytes=\(scan >= used ? "\(scan - used)" : "-\(used - scan)")",
            "multiLinkFiles=\(multiLinkNodes) multiLinkScanBytes=\(multiLinkBytes)",
        ]
        for kind in ["system", "extend", "user"] {
            let sum = totals[kind, default: Totals()]
            lines.append(
                "category.\(kind) nodes=\(sum.nodes) scan=\(sum.scanEquivalent) " +
                    "residentStreams=\(sum.residentStreams) residentBytes=\(sum.residentBytes) " +
                    "dataHeld=\(sum.dataHeldBytes) dataSparse=\(sum.dataSparseBytes) " +
                    "directoryIndex=\(sum.directoryIndexBytes) uncountedIndex=\(sum.uncountedIndexBytes) " +
                    "uncountedOther=\(sum.uncountedOtherBytes)"
            )
        }
        lines.append(
            "unresolvedExtensions records=\(unresolved.count) " +
                "residentStreams=\(lost.residentStreams) residentBytes=\(lost.residentBytes) " +
                "dataHeld=\(lost.dataHeldBytes) dataSparse=\(lost.dataSparseBytes) " +
                "index=\(lost.uncountedIndexBytes) other=\(lost.uncountedOtherBytes)"
        )
        lines += systemLines.sorted { $0.number < $1.number }.map(\.line)
        lines += extendNodes.sorted { $0.bytes > $1.bytes }.prefix(15).map(\.line)
        return lines.joined(separator: "\n") + "\n"
    }
}

/// An overflow-reporting result's value, or the record it invalidates.
private func checked(
    _ result: (partialValue: UInt64, overflow: Bool),
    record number: UInt64
) throws -> UInt64 {
    guard !result.overflow else {
        throw NTFSAllocationBreakdownError.arithmeticOverflow(recordNumber: number)
    }
    return result.partialValue
}
