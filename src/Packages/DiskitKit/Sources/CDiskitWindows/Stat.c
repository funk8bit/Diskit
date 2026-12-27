#ifdef _WIN32

#include "CDiskitWindows.h"

#include <windows.h>
#include <winternl.h>

// Exported by ntdll, but not declared by the SDK's winternl.h.
NTSYSCALLAPI NTSTATUS NTAPI NtQueryInformationFile(HANDLE, PIO_STATUS_BLOCK, PVOID, ULONG, FILE_INFORMATION_CLASS);

long du_windows_query_stat(void *handle, DUFileStatInformation *information)
{
    static const FILE_INFORMATION_CLASS fileStatInformation = (FILE_INFORMATION_CLASS)68;
    IO_STATUS_BLOCK status;
    return (long)NtQueryInformationFile(
        (HANDLE)handle, &status, information, (ULONG)sizeof *information, fileStatInformation);
}

// FILE_ALL_INFORMATION's fixed parts, from the driver kit, then room for a
// short name; a longer one is cut short (STATUS_BUFFER_OVERFLOW) after the
// fixed parts are filled.
typedef struct {
    LARGE_INTEGER creationTime, lastAccessTime, lastWriteTime, changeTime;
    ULONG fileAttributes;
} DUBasicInformation;
typedef struct {
    LARGE_INTEGER allocationSize, endOfFile;
    ULONG numberOfLinks;
    BOOLEAN deletePending, directory;
} DUStandardInformation;
typedef struct {
    DUBasicInformation basic;
    DUStandardInformation standard;
    LARGE_INTEGER indexNumber;
    ULONG eaSize;
    ACCESS_MASK access;
    LARGE_INTEGER currentByteOffset;
    ULONG mode, alignment, nameLength;
    WCHAR name[32];
} DUAllInformation;

long du_windows_query_id_and_allocation(void *handle, long long *fileID, long long *allocationSize)
{
    static const FILE_INFORMATION_CLASS fileAllInformation = (FILE_INFORMATION_CLASS)18;
    static const NTSTATUS bufferOverflow = (NTSTATUS)0x80000005L;
    DUAllInformation information;
    IO_STATUS_BLOCK status;
    NTSTATUS result = NtQueryInformationFile(
        (HANDLE)handle, &status, &information, (ULONG)sizeof information, fileAllInformation);
    if (result == bufferOverflow) result = 0;
    if (result < 0) return (long)result;
    *fileID = information.indexNumber.QuadPart;
    *allocationSize = information.standard.allocationSize.QuadPart;
    return (long)result;
}

typedef NTSTATUS (NTAPI *DUQueryInformationByName)(
    POBJECT_ATTRIBUTES, PIO_STATUS_BLOCK, PVOID, ULONG, FILE_INFORMATION_CLASS);

static INIT_ONCE byNameOnce = INIT_ONCE_STATIC_INIT;
static DUQueryInformationByName byNameQuery;

static BOOL CALLBACK du_resolve_by_name(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
    (void)once; (void)parameter; (void)context;
    // Looked up rather than imported: ntdll exports it from Windows 10 1703.
    byNameQuery = (DUQueryInformationByName)(void *)GetProcAddress(
        GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationByName");
    return TRUE;
}

long du_windows_query_stat_by_name(void *folder, const unsigned short *name, unsigned long byteCount,
    DUFileStatInformation *information)
{
    static const FILE_INFORMATION_CLASS fileStatInformation = (FILE_INFORMATION_CLASS)68;
    InitOnceExecuteOnce(&byNameOnce, du_resolve_by_name, NULL, NULL);
    if (byNameQuery == NULL) return (long)0xC0000002L; // STATUS_NOT_IMPLEMENTED
    if (byteCount > 0xFFFE) return (long)0xC0000106L; // STATUS_NAME_TOO_LONG
    // The call reads the name and never writes through Buffer.
    UNICODE_STRING objectName = {(USHORT)byteCount, (USHORT)byteCount, (PWSTR)name};
    OBJECT_ATTRIBUTES attributes = {sizeof attributes, (HANDLE)folder, &objectName, 0, NULL, NULL};
    IO_STATUS_BLOCK status;
    return (long)byNameQuery(&attributes, &status, information, (ULONG)sizeof *information, fileStatInformation);
}

#endif
