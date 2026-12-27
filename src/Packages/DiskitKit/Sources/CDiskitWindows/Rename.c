#ifdef _WIN32

#include "CDiskitWindows.h"

#include <windows.h>
#include <winternl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

// FILE_RENAME_INFORMATION, from the driver kit.
typedef struct DUFileRenameInformation {
    union {
        BOOLEAN ReplaceIfExists;
        ULONG Flags;
    };
    HANDLE RootDirectory;
    ULONG FileNameLength;
    WCHAR FileName[1];
} DUFileRenameInformation;

typedef NTSTATUS (NTAPI *DUSetInformationFile)(HANDLE, PIO_STATUS_BLOCK, PVOID, ULONG, ULONG);

long du_windows_rename_relative(void *handle, void *folder, const unsigned short *name, unsigned long count)
{
    static const ULONG fileRenameInformation = 10;
    DUSetInformationFile set = (DUSetInformationFile)(void *)GetProcAddress(
        GetModuleHandleW(L"ntdll.dll"), "NtSetInformationFile");
    if (set == NULL) return (long)0xC0000002L; // STATUS_NOT_IMPLEMENTED
    // The call takes no less than the whole structure, so the name's bytes
    // follow its full size, not its offset; the total must fit a ULONG.
    if (count > (ULONG_MAX - sizeof(DUFileRenameInformation)) / sizeof(WCHAR)) {
        return (long)0xC0000106L; // STATUS_NAME_TOO_LONG
    }
    size_t bytes = (size_t)count * sizeof(WCHAR);
    size_t size = sizeof(DUFileRenameInformation) + bytes;
    DUFileRenameInformation *information = (DUFileRenameInformation *)calloc(1, size);
    if (information == NULL) return (long)0xC000009AL; // STATUS_INSUFFICIENT_RESOURCES
    information->ReplaceIfExists = FALSE;
    information->RootDirectory = (HANDLE)folder;
    information->FileNameLength = (ULONG)bytes;
    memcpy(information->FileName, name, bytes);
    IO_STATUS_BLOCK status;
    NTSTATUS result = set((HANDLE)handle, &status, information, (ULONG)size, fileRenameInformation);
    free(information);
    return (long)result;
}

#endif
