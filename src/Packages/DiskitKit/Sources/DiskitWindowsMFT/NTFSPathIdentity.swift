import WinSDK

/// The volume serial number and 128-bit file ID that Windows reports for a
/// path, without following a final reparse point. An MFT subtree scan checks
/// that the record it resolved by name is this same object.
public struct NTFSPathIdentity: Equatable, Sendable {
    public let volumeSerialNumber: UInt64
    public let high: UInt64
    public let low: UInt64

    public init(volumeSerialNumber: UInt64, high: UInt64, low: UInt64) {
        self.volumeSerialNumber = volumeSerialNumber
        self.high = high
        self.low = low
    }

    /// True when this identity names `reference` on the volume `serialNumber`.
    public func matches(
        _ reference: NTFSFileReference,
        volumeSerialNumber serialNumber: UInt64
    ) -> Bool {
        volumeSerialNumber == serialNumber && high == 0 && low == reference.rawValue
    }

    /// Opens `path` once, without following a final reparse point, and
    /// returns its identity with the path Windows normalizes through that
    /// object (`FILE_NAME_NORMALIZED`): each component in its stored case,
    /// 8.3 short names expanded and intermediate junctions resolved, as
    /// WinUI's `MFTScanTarget` does. The MFT name walk then matches stored
    /// names byte-exact; nothing is case-folded, so a case-sensitive
    /// directory keeps its case-variant entries apart. The supplied path is
    /// validated first, so a malformed one is refused before it is opened.
    public static func normalize(
        path: String
    ) throws -> (path: NTFSSemanticAbsolutePath, identity: NTFSPathIdentity) {
        try normalize(utf16: Array(path.utf16))
    }

    /// The same for the path's raw UTF-16 units, so a component with an
    /// unpaired surrogate, which a `String` would repair to U+FFFD, opens
    /// by its own name.
    public static func normalize(
        utf16 path: [UInt16]
    ) throws -> (path: NTFSSemanticAbsolutePath, identity: NTFSPathIdentity) {
        _ = try NTFSSemanticAbsolutePath(utf16: path)
        let units = path + [0]
        let handle = units.withUnsafeBufferPointer { buffer in
            CreateFileW(
                buffer.baseAddress,
                DWORD(FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT),
                nil
            )
        }
        guard handle != INVALID_HANDLE_VALUE, let handle else {
            throw NTFSInventoryError.io(
                operation: "open path for identity",
                code: UInt32(GetLastError())
            )
        }
        defer { CloseHandle(handle) }
        var information = FILE_ID_INFO()
        guard GetFileInformationByHandleEx(
            handle,
            FileIdInfo,
            &information,
            DWORD(MemoryLayout.size(ofValue: information))
        ) else {
            throw NTFSInventoryError.io(
                operation: "query path identity",
                code: UInt32(GetLastError())
            )
        }
        let bytes = withUnsafeBytes(of: &information.FileId.Identifier) {
            Array($0.prefix(16))
        }
        let identity = NTFSPathIdentity(
            volumeSerialNumber: UInt64(information.VolumeSerialNumber),
            high: decodeUInt64(bytes, at: 8),
            low: decodeUInt64(bytes, at: 0)
        )
        var normalized = try finalPath(handle)
        let prefix = Array(#"\\?\"#.utf16)
        if normalized.starts(with: prefix) { normalized.removeFirst(prefix.count) }
        // A UNC or volume-GUID result has no drive letter and is refused here.
        return (try NTFSSemanticAbsolutePath(utf16: normalized), identity)
    }

    /// `\\?\C:\…` with the object's stored names.
    private static func finalPath(_ handle: HANDLE) throws -> [UInt16] {
        var capacity = 512
        while capacity <= 32_768 {
            var buffer = [WCHAR](repeating: 0, count: capacity)
            let length = buffer.withUnsafeMutableBufferPointer {
                GetFinalPathNameByHandleW(
                    handle, $0.baseAddress, DWORD($0.count),
                    DWORD(FILE_NAME_NORMALIZED | VOLUME_NAME_DOS)
                )
            }
            guard length != 0 else {
                throw NTFSInventoryError.io(
                    operation: "normalize path",
                    code: UInt32(GetLastError())
                )
            }
            if Int(length) < capacity { return Array(buffer.prefix(Int(length))) }
            capacity = Int(length) + 1
        }
        throw NTFSInventoryError.io(
            operation: "normalize path",
            code: UInt32(ERROR_FILENAME_EXCED_RANGE)
        )
    }

    private static func decodeUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<8 {
            result |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return result
    }
}
