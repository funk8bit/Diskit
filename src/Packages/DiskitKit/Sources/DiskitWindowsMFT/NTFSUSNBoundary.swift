import WinSDK

public enum NTFSUSNJournalParseError: Error, Equatable, Sendable {
    case invalidBuffer
}

public struct NTFSUSNJournalState: Equatable, Sendable {
    public let journalID: UInt64
    public let firstUSN: Int64
    public let nextUSN: Int64
    public let lowestValidUSN: Int64
    public let maximumUSN: Int64
    public let maximumSize: UInt64
    public let allocationDelta: UInt64
}

public enum NTFSUSNJournalObservation: Equatable, Sendable {
    case available(NTFSUSNJournalState)
    case unavailable(windowsError: UInt32)
}

public enum NTFSMutationDisposition: Equatable, Sendable {
    case stable
    case changed(startUSN: Int64, endUSN: Int64)
    case invalidated
    case unavailable
}

public struct NTFSMutationBoundary: Equatable, Sendable {
    public let before: NTFSUSNJournalObservation
    public let after: NTFSUSNJournalObservation

    public var disposition: NTFSMutationDisposition {
        guard case let .available(start) = before,
              case let .available(end) = after
        else {
            return .unavailable
        }
        guard start.journalID == end.journalID,
              end.nextUSN >= start.nextUSN,
              end.lowestValidUSN <= start.nextUSN
        else {
            return .invalidated
        }
        if start.nextUSN == end.nextUSN {
            return .stable
        }
        return .changed(startUSN: start.nextUSN, endUSN: end.nextUSN)
    }
}

public enum NTFSUSNJournalParser {
    public static let version0Size = 56

    public static func parseVersion0(
        _ bytes: [UInt8],
        bytesReturned: Int
    ) throws -> NTFSUSNJournalState {
        guard bytesReturned >= version0Size, bytesReturned <= bytes.count else {
            throw NTFSUSNJournalParseError.invalidBuffer
        }
        return NTFSUSNJournalState(
            journalID: readUInt64(bytes, at: 0),
            firstUSN: readInt64(bytes, at: 8),
            nextUSN: readInt64(bytes, at: 16),
            lowestValidUSN: readInt64(bytes, at: 24),
            maximumUSN: readInt64(bytes, at: 32),
            maximumSize: readUInt64(bytes, at: 40),
            allocationDelta: readUInt64(bytes, at: 48)
        )
    }

    private static func readInt64(_ bytes: [UInt8], at offset: Int) -> Int64 {
        Int64(bitPattern: readUInt64(bytes, at: offset))
    }

    private static func readUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<8 {
            result |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return result
    }
}

enum NTFSNativeUSNBoundary {
    // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 61, METHOD_BUFFERED, FILE_ANY_ACCESS)
    private static let queryUSNJournal = DWORD(0x0009_00F4)

    static func observe(_ handle: HANDLE) -> NTFSUSNJournalObservation {
        var output = [UInt8](
            repeating: 0,
            count: NTFSUSNJournalParser.version0Size
        )
        var returned: DWORD = 0
        let ok = output.withUnsafeMutableBytes {
            DeviceIoControl(
                handle,
                queryUSNJournal,
                nil,
                0,
                $0.baseAddress,
                DWORD($0.count),
                &returned,
                nil
            )
        }
        guard ok else {
            return .unavailable(windowsError: UInt32(GetLastError()))
        }
        do {
            return .available(try NTFSUSNJournalParser.parseVersion0(
                output,
                bytesReturned: Int(returned)
            ))
        } catch {
            return .unavailable(windowsError: UInt32(ERROR_INVALID_DATA))
        }
    }
}
