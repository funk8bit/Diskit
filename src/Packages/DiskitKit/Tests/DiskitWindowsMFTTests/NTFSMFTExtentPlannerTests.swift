import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS MFT extent planner")
struct NTFSMFTExtentPlannerTests {
    @Test func fragmentedBaseRunsRemainInVCNOrder() throws {
        let base = record(
            number: 0,
            sequence: 7,
            baseReference: 0,
            attributes: [
                data(
                    instance: 3,
                    lowestVCN: 0,
                    highestVCN: 5,
                    runs: [
                        NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: 40),
                        NTFSDataRun(startingVCN: 2, clusterCount: 4, startingLCN: 90),
                    ],
                    allocated: 24_576,
                    fileSize: 20_480,
                    valid: 18_432
                ),
            ]
        )

        let plan = try NTFSMFTExtentPlanner.makePlan(
            baseRecord: base,
            extensionRecords: [:]
        )

        #expect(plan.runs.map(\.startingLCN) == [40, 90])
        #expect(plan.validDataLength == 18_432)
        #expect(plan.fileSize == 20_480)
    }

    @Test func attributeListContinuationIsResolvedAndOrdered() throws {
        let extensionReference = NTFSFileReference(
            rawValue: UInt64(8) << 48 | 27
        )
        let base = record(
            number: 0,
            sequence: 7,
            baseReference: 0,
            attributes: [
                data(
                    instance: 3,
                    lowestVCN: 0,
                    highestVCN: 3,
                    runs: [
                        NTFSDataRun(startingVCN: 0, clusterCount: 4, startingLCN: 40),
                    ],
                    allocated: 32_768,
                    fileSize: 30_000,
                    valid: 28_000
                ),
            ],
            list: [
                listEntry(lowestVCN: 0, reference: NTFSFileReference(rawValue: 7 << 48)),
                listEntry(lowestVCN: 4, reference: extensionReference, instance: 9),
            ]
        )
        let continuation = record(
            number: 27,
            sequence: 8,
            baseReference: UInt64(7) << 48,
            attributes: [
                data(
                    instance: 9,
                    lowestVCN: 4,
                    highestVCN: 7,
                    runs: [
                        NTFSDataRun(startingVCN: 4, clusterCount: 4, startingLCN: 400),
                    ],
                    allocated: 0,
                    fileSize: 0,
                    valid: 0
                ),
            ]
        )

        let plan = try NTFSMFTExtentPlanner.makePlan(
            baseRecord: base,
            extensionRecords: [27: continuation]
        )

        #expect(plan.runs.map(\.startingVCN) == [0, 4])
        #expect(plan.runs.map(\.startingLCN) == [40, 400])
    }

    @Test func missingOrMismatchedContinuationIsRejected() throws {
        let reference = NTFSFileReference(rawValue: UInt64(8) << 48 | 27)
        let base = record(
            number: 0,
            sequence: 7,
            baseReference: 0,
            attributes: [
                data(
                    instance: 3,
                    lowestVCN: 0,
                    highestVCN: 3,
                    runs: [
                        NTFSDataRun(startingVCN: 0, clusterCount: 4, startingLCN: 40),
                    ],
                    allocated: 32_768,
                    fileSize: 30_000,
                    valid: 28_000
                ),
            ],
            list: [listEntry(lowestVCN: 4, reference: reference, instance: 9)]
        )
        #expect(throws: NTFSMFTExtentError.missingExtension(recordNumber: 27)) {
            try NTFSMFTExtentPlanner.makePlan(
                baseRecord: base,
                extensionRecords: [:]
            )
        }

        let wrongSequence = record(
            number: 27,
            sequence: 9,
            baseReference: UInt64(7) << 48,
            attributes: []
        )
        #expect(throws: NTFSMFTExtentError.invalidExtension(recordNumber: 27)) {
            try NTFSMFTExtentPlanner.makePlan(
                baseRecord: base,
                extensionRecords: [27: wrongSequence]
            )
        }
    }

    /// Base and extension identities match in full, as the
    /// semantic indexer matches them.
    @Test func partialBaseAndExtensionIdentitiesAreRejected() throws {
        func base(
            inUse: Bool = true,
            selfEntry: NTFSFileReference = NTFSFileReference(rawValue: 7 << 48),
            selfInstance: UInt16 = 3
        ) -> NTFSFileRecord {
            record(
                number: 0,
                sequence: 7,
                baseReference: 0,
                inUse: inUse,
                attributes: [
                    data(
                        instance: 3,
                        lowestVCN: 0,
                        highestVCN: 3,
                        runs: [
                            NTFSDataRun(startingVCN: 0, clusterCount: 4, startingLCN: 40),
                        ],
                        allocated: 65_536,
                        fileSize: 60_000,
                        valid: 56_000
                    ),
                ],
                list: [
                    listEntry(lowestVCN: 0, reference: selfEntry, instance: selfInstance),
                    listEntry(
                        lowestVCN: 4,
                        reference: NTFSFileReference(rawValue: UInt64(8) << 48 | 27),
                        instance: 9
                    ),
                ]
            )
        }
        func continuation(baseReference: UInt64 = UInt64(7) << 48, inUse: Bool = true) -> NTFSFileRecord {
            record(
                number: 27,
                sequence: 8,
                baseReference: baseReference,
                inUse: inUse,
                attributes: [
                    data(
                        instance: 9,
                        lowestVCN: 4,
                        highestVCN: 7,
                        runs: [
                            NTFSDataRun(startingVCN: 4, clusterCount: 4, startingLCN: 400),
                        ],
                        allocated: 0,
                        fileSize: 0,
                        valid: 0
                    ),
                ]
            )
        }
        func plan(_ base: NTFSFileRecord, _ continuation: NTFSFileRecord) throws -> NTFSMFTExtentPlan {
            try NTFSMFTExtentPlanner.makePlan(baseRecord: base, extensionRecords: [27: continuation])
        }
        // The full identities plan both extents.
        #expect(try plan(base(), continuation()).runs.map(\.startingLCN) == [40, 400])

        // An extension of another incarnation of record 0, or of no base.
        #expect(throws: NTFSMFTExtentError.invalidExtension(recordNumber: 27)) {
            try plan(base(), continuation(baseReference: UInt64(6) << 48))
        }
        #expect(throws: NTFSMFTExtentError.invalidExtension(recordNumber: 27)) {
            try plan(base(), continuation(baseReference: 0))
        }
        // Unused records.
        #expect(throws: NTFSMFTExtentError.invalidExtension(recordNumber: 27)) {
            try plan(base(), continuation(inUse: false))
        }
        #expect(throws: NTFSMFTExtentError.invalidBaseRecord) {
            try plan(base(inUse: false), continuation())
        }
        // Record 0's own list entry with the wrong sequence or instance.
        #expect(throws: NTFSMFTExtentError.invalidBaseRecord) {
            try plan(base(selfEntry: NTFSFileReference(rawValue: 6 << 48)), continuation())
        }
        #expect(throws: NTFSMFTExtentError.missingListedAttribute(recordNumber: 0, instance: 4)) {
            try plan(base(selfInstance: 4), continuation())
        }
    }

    @Test func gapsAndSparseRunsAreRejected() throws {
        let gap = record(
            number: 0,
            sequence: 7,
            baseReference: 0,
            attributes: [
                data(
                    instance: 3,
                    lowestVCN: 0,
                    highestVCN: 4,
                    runs: [
                        NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: 40),
                        NTFSDataRun(startingVCN: 3, clusterCount: 2, startingLCN: 90),
                    ],
                    allocated: 20_480,
                    fileSize: 20_000,
                    valid: 19_000
                ),
            ]
        )
        #expect(throws: NTFSMFTExtentError.discontinuousExtent(
            expectedVCN: 2,
            actualVCN: 3
        )) {
            try NTFSMFTExtentPlanner.makePlan(
                baseRecord: gap,
                extensionRecords: [:]
            )
        }

        let sparse = record(
            number: 0,
            sequence: 7,
            baseReference: 0,
            attributes: [
                data(
                    instance: 3,
                    lowestVCN: 0,
                    highestVCN: 1,
                    runs: [
                        NTFSDataRun(startingVCN: 0, clusterCount: 2, startingLCN: nil),
                    ],
                    allocated: 8_192,
                    fileSize: 8_000,
                    valid: 7_000
                ),
            ]
        )
        #expect(throws: NTFSMFTExtentError.sparseMFTData(startingVCN: 0)) {
            try NTFSMFTExtentPlanner.makePlan(
                baseRecord: sparse,
                extensionRecords: [:]
            )
        }
    }

    private func record(
        number: UInt32,
        sequence: UInt16,
        baseReference: UInt64,
        inUse: Bool = true,
        attributes: [NTFSAttribute],
        list: [NTFSAttributeListEntry] = []
    ) -> NTFSFileRecord {
        NTFSFileRecord(
            header: NTFSFileRecordHeader(
                sequenceNumber: sequence,
                hardLinkCount: 1,
                firstAttributeOffset: 48,
                flags: inUse ? NTFSFileRecordHeader.inUseFlag : 0,
                usedSize: 1_024,
                allocatedSize: 1_024,
                baseFileRecord: NTFSFileReference(rawValue: baseReference),
                recordNumber: number
            ),
            attributes: attributes,
            fileNames: [],
            attributeListEntries: list
        )
    }

    private func data(
        instance: UInt16,
        lowestVCN: UInt64,
        highestVCN: UInt64,
        runs: [NTFSDataRun],
        allocated: UInt64,
        fileSize: UInt64,
        valid: UInt64
    ) -> NTFSAttribute {
        NTFSAttribute(
            typeCode: NTFSAttribute.dataType,
            flags: 0,
            instance: instance,
            name: [],
            form: .nonresident(NTFSNonresidentAttribute(
                lowestVCN: lowestVCN,
                highestVCN: highestVCN,
                allocatedLength: allocated,
                fileSize: fileSize,
                validDataLength: valid,
                totalAllocated: nil,
                runs: runs
            ))
        )
    }

    private func listEntry(
        lowestVCN: UInt64,
        reference: NTFSFileReference,
        instance: UInt16 = 3
    ) -> NTFSAttributeListEntry {
        NTFSAttributeListEntry(
            typeCode: NTFSAttribute.dataType,
            lowestVCN: lowestVCN,
            segmentReference: reference,
            instance: instance,
            name: []
        )
    }
}
