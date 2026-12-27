import Testing
@testable import DiskitWindowsMFT

@Suite("NTFS USN mutation boundary")
struct NTFSUSNBoundaryTests {
    @Test func versionZeroJournalStateIsParsedWithCheckedBounds() throws {
        var bytes = [UInt8](repeating: 0, count: 56)
        put64(11, in: &bytes, at: 0)
        put64(100, in: &bytes, at: 8)
        put64(250, in: &bytes, at: 16)
        put64(80, in: &bytes, at: 24)
        put64(UInt64(Int64.max), in: &bytes, at: 32)
        put64(32 * 1_024 * 1_024, in: &bytes, at: 40)
        put64(4 * 1_024 * 1_024, in: &bytes, at: 48)

        let state = try NTFSUSNJournalParser.parseVersion0(
            bytes,
            bytesReturned: bytes.count
        )
        #expect(state == NTFSUSNJournalState(
            journalID: 11,
            firstUSN: 100,
            nextUSN: 250,
            lowestValidUSN: 80,
            maximumUSN: Int64.max,
            maximumSize: 32 * 1_024 * 1_024,
            allocationDelta: 4 * 1_024 * 1_024
        ))
        #expect(throws: NTFSUSNJournalParseError.invalidBuffer) {
            try NTFSUSNJournalParser.parseVersion0(bytes, bytesReturned: 55)
        }
    }

    @Test func boundaryClassifiesStableChangedInvalidatedAndUnavailable() {
        let start = state(id: 7, next: 100, lowest: 20)
        #expect(boundary(start, start).disposition == .stable)
        #expect(boundary(start, state(id: 7, next: 140, lowest: 20)).disposition ==
            .changed(startUSN: 100, endUSN: 140))
        #expect(boundary(start, state(id: 8, next: 140, lowest: 20)).disposition ==
            .invalidated)
        #expect(boundary(start, state(id: 7, next: 140, lowest: 101)).disposition ==
            .invalidated)
        #expect(NTFSMutationBoundary(
            before: .unavailable(windowsError: 1),
            after: .available(start)
        ).disposition == .unavailable)
    }

    private func state(
        id: UInt64,
        next: Int64,
        lowest: Int64
    ) -> NTFSUSNJournalState {
        NTFSUSNJournalState(
            journalID: id,
            firstUSN: 0,
            nextUSN: next,
            lowestValidUSN: lowest,
            maximumUSN: Int64.max,
            maximumSize: 1,
            allocationDelta: 1
        )
    }

    private func boundary(
        _ before: NTFSUSNJournalState,
        _ after: NTFSUSNJournalState
    ) -> NTFSMutationBoundary {
        NTFSMutationBoundary(
            before: .available(before),
            after: .available(after)
        )
    }

    private func put64(_ value: UInt64, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<8 {
            bytes[offset + index] =
                UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
        }
    }
}
