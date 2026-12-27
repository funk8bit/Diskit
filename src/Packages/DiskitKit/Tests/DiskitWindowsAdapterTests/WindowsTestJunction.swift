import Foundation
import WinSDK

/// Junctions for fixtures. Creating one needs no privilege.
enum WindowsTestJunction {
    /// Makes the existing empty folder `link` a junction to `target`. The
    /// folder keeps its file ID.
    static func set(on link: URL, target: URL) throws {
        var linkPath = Array(link.path.utf16)
        linkPath.append(0)
        let handle = CreateFileW(
            linkPath,
            DWORD(GENERIC_WRITE),
            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
            nil,
            DWORD(OPEN_EXISTING),
            DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
            nil
        )
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { CloseHandle(handle) }
        let nativeTarget = target.path.replacingOccurrences(of: "/", with: "\\")
        let substitute = Array(("\\??\\" + nativeTarget).utf16)
        let printName = Array(nativeTarget.utf16)
        let pathUnits = substitute + [0] + printName + [0]
        let substituteBytes = substitute.count * 2
        let printBytes = printName.count * 2
        var buffer = [UInt8](repeating: 0, count: 16 + pathUnits.count * 2)
        put32(0xa000_0003, in: &buffer, at: 0)
        put16(UInt16(8 + pathUnits.count * 2), in: &buffer, at: 4)
        put16(0, in: &buffer, at: 8)
        put16(UInt16(substituteBytes), in: &buffer, at: 10)
        put16(UInt16(substituteBytes + 2), in: &buffer, at: 12)
        put16(UInt16(printBytes), in: &buffer, at: 14)
        for (index, unit) in pathUnits.enumerated() {
            put16(unit, in: &buffer, at: 16 + index * 2)
        }
        var returned: DWORD = 0
        let succeeded = buffer.withUnsafeMutableBytes {
            DeviceIoControl(
                handle,
                DWORD(FSCTL_SET_REPARSE_POINT),
                $0.baseAddress,
                DWORD($0.count),
                nil,
                0,
                &returned,
                nil
            )
        }
        guard succeeded else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func put16(_ value: UInt16, in bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private static func put32(_ value: UInt32, in bytes: inout [UInt8], at offset: Int) {
        for index in 0 ..< 4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(index * 8))
        }
    }
}
