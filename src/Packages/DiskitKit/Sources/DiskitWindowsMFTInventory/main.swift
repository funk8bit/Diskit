import DiskitScanner
import DiskitWindowsMFT
import DiskitWindowsMFTComparison
import WinSDK

@main
struct DiskitWindowsMFTInventoryMain {
    private enum VerificationError: Error, CustomStringConvertible {
        case missing(UInt64)
        case mismatch(UInt64)
        case identityMismatch(NTFSFileReference)

        var description: String {
            switch self {
            case let .missing(number):
                "sequential pass did not return sampled record \(number)"
            case let .mismatch(number):
                "sampled and sequential record \(number) differ"
            case let .identityMismatch(reference):
                "MFT reference \(reference.rawValue) does not match FILE_ID_INFO"
            }
        }
    }

    static func main() async {
        if CommandLine.arguments.count == 4 &&
            CommandLine.arguments[1] == "--record" {
            do {
                guard let number = UInt64(CommandLine.arguments[3]) else {
                    write("invalid record number\n", to: STD_ERROR_HANDLE)
                    ExitProcess(2)
                }
                let description = try NTFSRecordDiagnostics.describe(
                    driveRoot: CommandLine.arguments[2],
                    recordNumber: number
                )
                ExitProcess(NTFSInventoryOutput.deliver(description, exitCode: 0))
            } catch {
                write("\(error)\n", to: STD_ERROR_HANDLE)
                ExitProcess(1)
            }
        }
        guard CommandLine.arguments.count == 2 ||
                (CommandLine.arguments.count == 3 &&
                    [
                        "--stream", "--verify", "--semantic", "--semantic-path",
                        "--compare-path", "--allocation-breakdown",
                    ]
                        .contains(CommandLine.arguments[1]))
        else {
            write(
                """
                usage: diskit-windows-mft-inventory <drive-root>
                       diskit-windows-mft-inventory --stream <drive-root>
                       diskit-windows-mft-inventory --verify <drive-root>
                       diskit-windows-mft-inventory --semantic <drive-root>
                       diskit-windows-mft-inventory --semantic-path <absolute-path>
                       diskit-windows-mft-inventory --compare-path <absolute-path>
                       diskit-windows-mft-inventory --allocation-breakdown <drive-root>
                       diskit-windows-mft-inventory --record <drive-root> <record-number>
                exit status: 0 success; 1 failure, or --compare-path not equivalent;
                             2 usage; 4 the result could not be written to standard output

                """,
                to: STD_ERROR_HANDLE
            )
            ExitProcess(2)
        }
        do {
            if CommandLine.arguments.count == 3 &&
                CommandLine.arguments[1] == "--compare-path" {
                let result = try await NTFSLiveTreeComparison.compare(
                    path: CommandLine.arguments[2]
                )
                ExitProcess(NTFSInventoryOutput.deliver(
                    """
                    path=\(result.path)
                    selectedReference=\(result.selectedReference.rawValue)
                    mutation=\(mutationDescription(result.mutationBoundary.disposition))
                    ordinaryState=\(stateDescription(result.ordinary.state))
                    ordinaryNodes=\(result.ordinary.nodeCount)
                    ordinaryAllocatedBytes=\(result.ordinary.allocatedBytes)
                    ordinaryIssueCount=\(result.ordinary.terminalIssueCount)
                    ordinaryIssues=\(issueDescription(result.ordinary.terminalIssueCounts))
                    ordinarySignature=\(result.ordinary.digest)
                    ordinaryPlaceholders=directories:\(result.ordinary.placeholderDirectories) files:\(result.ordinary.placeholderFiles) fileBytes:\(result.ordinary.placeholderFileBytes)
                    mftState=\(stateDescription(result.mft.state))
                    mftNodes=\(result.mft.nodeCount)
                    mftAllocatedBytes=\(result.mft.allocatedBytes)
                    mftIssueCount=\(result.mft.terminalIssueCount)
                    mftIssues=\(issueDescription(result.mft.terminalIssueCounts))
                    mftSignature=\(result.mft.digest)
                    mftPlaceholders=directories:\(result.mft.placeholderDirectories) files:\(result.mft.placeholderFiles) fileBytes:\(result.mft.placeholderFileBytes)
                    mftTraversalState=\(stateDescription(result.mftTraversalOracle.state))
                    mftTraversalNodes=\(result.mftTraversalOracle.nodeCount)
                    mftTraversalAllocatedBytes=\(result.mftTraversalOracle.allocatedBytes)
                    mftTraversalIssueCount=\(result.mftTraversalOracle.terminalIssueCount)
                    mftTraversalIssues=\(issueDescription(result.mftTraversalOracle.terminalIssueCounts))
                    mftTraversalSignature=\(result.mftTraversalOracle.digest)
                    importMatchesTraversal=\(result.importMatchesTraversal)
                    mftProductNodes=\(result.mftProductPath.nodeCount)
                    mftProductAllocatedBytes=\(result.mftProductPath.allocatedBytes)
                    mftProductSignature=\(result.mftProductPath.digest)
                    productPathMatchesOracle=\(result.productPathMatchesOracle)
                    mismatchCount=\(result.mismatchCount)
                    \(mismatchDescription(result.mismatchSamples))
                    equivalent=\(result.equivalent)

                    """,
                    exitCode: result.equivalent ? 0 : 1
                ))
            }
            if CommandLine.arguments.count == 3 &&
                CommandLine.arguments[1] == "--semantic-path" {
                let (path, pathIdentity) = try NTFSPathIdentity.normalize(
                    path: CommandLine.arguments[2]
                )
                var builder = NTFSSemanticIndexBuilder()
                let stream = try NTFSNativeMFTReader.read(
                    driveRoot: path.driveRoot,
                    consume: { number, record in
                        builder.consume(recordNumber: number, record: record)
                    }
                )
                let index = try builder.finish(
                    bytesPerCluster: stream.geometry.bytesPerCluster
                )
                let volumeRoot = NTFSFileReference(rawValue: 5 |
                    UInt64(try rootSequence(index)) << 48)
                let selected = try index.resolve(
                    from: volumeRoot,
                    components: path.components
                )
                guard pathIdentity.volumeSerialNumber ==
                        stream.geometry.volumeSerialNumber,
                      pathIdentity.high == 0,
                      pathIdentity.low == selected.rawValue
                else {
                    throw VerificationError.identityMismatch(selected)
                }
                let subtree = try index.subtree(root: selected)
                let nodeByIdentity = Dictionary(
                    uniqueKeysWithValues: subtree.nodes.map { ($0.identity, $0) }
                )
                var allocatedBytes = try requiredNode(
                    selected,
                    in: nodeByIdentity
                ).allocatedBytes
                for edge in subtree.edges where edge.ownsAllocation {
                    let bytes = try requiredNode(edge.child, in: nodeByIdentity)
                        .allocatedBytes
                    let (sum, overflow) =
                        allocatedBytes.addingReportingOverflow(bytes)
                    guard !overflow else {
                        throw SemanticCommandError.allocationOverflow
                    }
                    allocatedBytes = sum
                }
                ExitProcess(NTFSInventoryOutput.deliver(
                    """
                    volume=\(stream.location.driveRoot)
                    path=\(CommandLine.arguments[2])
                    nodeCount=\(subtree.edges.count + 1)
                    uniqueRecords=\(subtree.nodes.count)
                    allocatedBytes=\(allocatedBytes)
                    selectedReference=\(selected.rawValue)
                    fileIdHigh=\(pathIdentity.high)
                    fileIdLow=\(pathIdentity.low)
                    identityMatches=true
                    cancelled=\(stream.stream.wasCancelled)
                    mutation=\(mutationDescription(stream.mutationBoundary.disposition))

                    """,
                    exitCode: 0
                ))
            }
            if CommandLine.arguments.count == 3 &&
                CommandLine.arguments[1] == "--allocation-breakdown" {
                var breakdown = NTFSAllocationBreakdown()
                let stream = try NTFSNativeMFTReader.read(
                    driveRoot: CommandLine.arguments[2],
                    consume: { number, record in
                        breakdown.consume(recordNumber: number, record: record)
                    }
                )
                let report = try breakdown.report(geometry: stream.geometry)
                ExitProcess(NTFSInventoryOutput.deliver(
                    "volume=\(stream.location.driveRoot)\n" +
                        report +
                        "mutation=\(mutationDescription(stream.mutationBoundary.disposition))\n",
                    exitCode: 0
                ))
            }
            if CommandLine.arguments.count == 3 &&
                CommandLine.arguments[1] == "--semantic" {
                var builder = NTFSSemanticIndexBuilder()
                let stream = try NTFSNativeMFTReader.read(
                    driveRoot: CommandLine.arguments[2],
                    consume: { number, record in
                        builder.consume(recordNumber: number, record: record)
                    }
                )
                let index = try builder.finish(
                    bytesPerCluster: stream.geometry.bytesPerCluster
                )
                // The whole volume is the query, so any same-name pair fails it.
                if let conflict = index.namespaceConflicts.first { throw conflict }
                let allocatedBytes = try index.nodes.reduce(UInt64(0)) {
                    let (sum, overflow) = $0.addingReportingOverflow($1.allocatedBytes)
                    guard !overflow else { throw SemanticCommandError.allocationOverflow }
                    return sum
                }
                ExitProcess(NTFSInventoryOutput.deliver(
                    """
                    volume=\(stream.location.driveRoot)
                    semanticRecords=\(index.nodes.count)
                    namespaceEdges=\(index.edges.count)
                    allocatedBytes=\(allocatedBytes)
                    cancelled=\(stream.stream.wasCancelled)
                    mutation=\(mutationDescription(stream.mutationBoundary.disposition))

                    """,
                    exitCode: 0
                ))
            }
            if CommandLine.arguments.count == 3 &&
                CommandLine.arguments[1] == "--verify" {
                let inventory = try NTFSNativeInventory.inspect(
                    driveRoot: CommandLine.arguments[2]
                )
                let expected = Dictionary(
                    uniqueKeysWithValues: inventory.fileRecordSamples.map {
                        ($0.returnedRecordNumber, $0.record)
                    }
                )
                var observed: [UInt64: NTFSFileRecord] = [:]
                let stream = try NTFSNativeMFTReader.read(
                    driveRoot: CommandLine.arguments[2],
                    consume: { number, record in
                        if expected[number] != nil {
                            observed[number] = record
                        }
                    }
                )
                for (number, record) in expected {
                    guard let actual = observed[number] else {
                        throw VerificationError.missing(number)
                    }
                    guard actual == record else {
                        throw VerificationError.mismatch(number)
                    }
                }
                ExitProcess(NTFSInventoryOutput.deliver(
                    """
                    volume=\(stream.location.driveRoot)
                    verifiedSamples=\(expected.count)
                    recordSlots=\(stream.recordSlotsRead)
                    parsedFileRecords=\(stream.parsedRecordCount)
                    zeroRecordSlots=\(stream.zeroRecordCount)

                    """,
                    exitCode: 0
                ))
            }
            if CommandLine.arguments.count == 3 {
                let result = try NTFSNativeMFTReader.read(
                    driveRoot: CommandLine.arguments[2],
                    consume: { _, _ in }
                )
                ExitProcess(NTFSInventoryOutput.deliver(
                    """
                    volume=\(result.location.driveRoot)
                    ntfsVersion=\(result.geometry.majorVersion).\(result.geometry.minorVersion)
                    mftExtents=\(result.extentPlan.runs.count)
                    mftValidDataLength=\(result.extentPlan.validDataLength)
                    recordSlots=\(result.recordSlotsRead)
                    parsedFileRecords=\(result.parsedRecordCount)
                    zeroRecordSlots=\(result.zeroRecordCount)
                    physicalReads=\(result.stream.readCount)
                    physicalBytesRead=\(result.stream.physicalBytesRead)
                    cancelled=\(result.stream.wasCancelled)
                    mutation=\(mutationDescription(result.mutationBoundary.disposition))

                    """,
                    exitCode: 0
                ))
            }
            let result = try NTFSNativeInventory.inspect(
                driveRoot: CommandLine.arguments[1]
            )
            let geometry = result.geometry
            let output = """
            volume=\(result.location.driveRoot)
            ntfsVersion=\(geometry.majorVersion).\(geometry.minorVersion)
            volumeSerial=\(geometry.volumeSerialNumber)
            bytesPerSector=\(geometry.bytesPerSector)
            bytesPerCluster=\(geometry.bytesPerCluster)
            bytesPerFileRecord=\(geometry.bytesPerFileRecord)
            mftValidDataLength=\(geometry.mftValidDataLength)
            mftStartLCN=\(geometry.mftStartLCN)
            usnRecords=\(result.usnRecords.count)
            sampledFileRecords=\(result.fileRecordSamples.count)

            """
            ExitProcess(NTFSInventoryOutput.deliver(output, exitCode: 0))
        } catch let error as NTFSInventoryError {
            write("MFT inventory failed: \(error.description)\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSNativeMFTReadError {
            write("MFT stream failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSMFTExtentError {
            write("MFT stream failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSMFTStreamError {
            write("MFT stream failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSNonresidentAttributeValueError {
            write("MFT attribute-list read failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSParseError {
            write("MFT stream failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSAllocationBreakdownError {
            write("MFT allocation breakdown failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSSemanticIndexError {
            write("MFT semantic index failed: \(String(describing: error))\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as SemanticCommandError {
            write("MFT semantic index failed: \(error.description)\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as VerificationError {
            write("MFT verification failed: \(error.description)\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        } catch let error as NTFSLiveTreeComparisonError {
            write(
                "MFT live-tree comparison failed: \(String(describing: error))\n",
                to: STD_ERROR_HANDLE
            )
            ExitProcess(1)
        } catch {
            write("MFT inventory failed: unexpected error\n", to: STD_ERROR_HANDLE)
            ExitProcess(1)
        }
    }

    private enum SemanticCommandError: Error, CustomStringConvertible {
        case allocationOverflow
        case missingVolumeRoot
        case missingSemanticNode

        var description: String {
            switch self {
            case .allocationOverflow: "allocation overflow"
            case .missingVolumeRoot: "missing NTFS volume-root record"
            case .missingSemanticNode: "semantic subtree referenced a missing node"
            }
        }
    }

    private static func rootSequence(
        _ index: NTFSSemanticIndex
    ) throws -> UInt16 {
        guard let root = index.nodes.first(where: {
            $0.identity.recordNumber == 5
        }) else {
            throw SemanticCommandError.missingVolumeRoot
        }
        return root.identity.sequenceNumber
    }

    private static func requiredNode(
        _ identity: NTFSFileReference,
        in nodes: [NTFSFileReference: NTFSSemanticNode]
    ) throws -> NTFSSemanticNode {
        guard let node = nodes[identity] else {
            throw SemanticCommandError.missingSemanticNode
        }
        return node
    }

    private static func mutationDescription(
        _ disposition: NTFSMutationDisposition
    ) -> String {
        switch disposition {
        case .stable:
            "stable"
        case let .changed(startUSN, endUSN):
            "changed:\(startUSN)-\(endUSN)"
        case .invalidated:
            "invalidated"
        case .unavailable:
            "unavailable"
        }
    }

    private static func stateDescription(_ state: CoreScanState) -> String {
        switch state {
        case .active: "active"
        case .completed: "completed"
        case .stale: "stale"
        case .cancelling: "cancelling"
        case .cancelled: "cancelled"
        case .failed: "failed"
        }
    }

    private static func issueDescription(
        _ issues: [ScanIssueCount]
    ) -> String {
        if issues.isEmpty { return "none" }
        return issues.map {
            "\($0.category.rawValue):\($0.count)"
        }.joined(separator: ",")
    }

    private static func mismatchDescription(
        _ mismatches: [NTFSNormalizedTreeMismatch]
    ) -> String {
        if mismatches.isEmpty { return "mismatchSamples=none" }
        return mismatches.enumerated().map { index, mismatch in
            """
            mismatch.\(index + 1).path=\(mismatch.path)
            mismatch.\(index + 1).ordinary=\(mismatch.ordinary ?? "missing")
            mismatch.\(index + 1).mft=\(mismatch.mft ?? "missing")
            """
        }.joined(separator: "\n")
    }

    /// Writes a diagnostic. Every caller then exits nonzero, so a failure
    /// here is not reported further: standard error is the stream that failed.
    /// Results go through `NTFSInventoryOutput.deliver`.
    private static func write(_ value: String, to standardHandle: DWORD) {
        _ = NTFSInventoryOutput.write(value, to: standardHandle)
    }
}
