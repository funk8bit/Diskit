#ifndef CDISKITWINDOWS_H
#define CDISKITWINDOWS_H

/// Called when Windows asks to remove, or has removed, the device behind a
/// registered handle. It runs on a system thread and must close every handle
/// on that device before returning, so the removal can go ahead.
typedef void (*DUDeviceRemovalCallback)(void *context);

/// Registers for removal of the device that holds `handle` (an open file or
/// directory handle). Returns an opaque registration, or NULL.
void *du_register_device_removal(void *handle, DUDeviceRemovalCallback callback, void *context);

/// Ends a registration and waits for a callback in progress. Never call it
/// from the callback.
void du_unregister_device_removal(void *registration);

enum {
    DU_RECYCLE_DONE = 0,
    /// The Shell would have deleted the item permanently; nothing was removed.
    DU_RECYCLE_REFUSED = 1,
    /// The item at `path` is not the expected object, or is gone; nothing was
    /// removed.
    DU_RECYCLE_CHANGED = 2,
    /// Anything else, including a check of the item that could not complete;
    /// `hresult` holds the cause.
    DU_RECYCLE_FAILED = 3,
    /// `cancel` was set before the Shell took the item; nothing was removed.
    DU_RECYCLE_CANCELLED = 4,
};

/// Moves the item at `path` (UTF-16, NUL-terminated) to the Recycle Bin
/// through the Shell, on a thread of its own. As the Shell takes the item, it
/// must be the object with this volume serial and file ID (a legacy identity
/// is the 32-bit serial and 64-bit file index, high 0), the Shell must be
/// about to recycle it and `cancel` must still be zero; otherwise the
/// operation is abandoned before anything is removed. Never deletes as a
/// fallback. `hresult` receives the Shell's result.
int du_windows_recycle(const unsigned short *path, int legacyIdentity, unsigned long long volumeSerial,
    unsigned long long fileIDHigh, unsigned long long fileIDLow, long *cancel, long *hresult);

enum {
    DU_RECYCLE_FAULT_NONE = 0,
    DU_RECYCLE_FAULT_DISPLAY_NAME = 1,
    DU_RECYCLE_FAULT_OPEN = 2,
    DU_RECYCLE_FAULT_QUERY = 3,
};

/// For tests: `du_windows_recycle`, except that one step of the check as the
/// Shell takes the item (the item's path, its open or its identity query, by
/// `fault`) reports the Win32 `error` instead of being made.
int du_windows_recycle_fault(const unsigned short *path, int legacyIdentity, unsigned long long volumeSerial,
    unsigned long long fileIDHigh, unsigned long long fileIDLow, long *cancel, long *hresult,
    int fault, unsigned long error);

/// Sets a `du_windows_recycle` cancel flag from any thread.
void du_windows_recycle_cancel(long *cancel);

/// Renames the object open as `handle` (with delete access) to `name`, of
/// `count` UTF-16 units, inside the folder open as `folder`, never replacing
/// an existing name. Returns the NTSTATUS.
long du_windows_rename_relative(void *handle, void *folder, const unsigned short *name, unsigned long count);

/// FILE_STAT_INFORMATION, from the driver kit (Windows 10 1709 and later):
/// an NTFS object's 64-bit file ID, sizes, attributes and link count.
typedef struct DUFileStatInformation {
    long long fileID;
    long long creationTime;
    long long lastAccessTime;
    long long lastWriteTime;
    long long changeTime;
    long long allocationSize;
    long long endOfFile;
    unsigned long fileAttributes;
    unsigned long reparseTag;
    unsigned long numberOfLinks;
    unsigned long effectiveAccess;
} DUFileStatInformation;

/// `NtQueryInformationFile(FileStatInformation)` on `handle`, one call in place
/// of the identity and standard queries. Returns the NTSTATUS.
long du_windows_query_stat(void *handle, DUFileStatInformation *information);

/// `NtQueryInformationByName(FileStatInformation)` for `name`, `byteCount`
/// bytes of UTF-16, relative to the folder open as `folder`: the entry is
/// measured without a handle of its own. Returns the NTSTATUS, STATUS_NOT_IMPLEMENTED where the system lacks it.
long du_windows_query_stat_by_name(void *folder, const unsigned short *name, unsigned long byteCount,
    DUFileStatInformation *information);

/// `NtQueryInformationFile(FileAllInformation)` on `handle`, one call giving
/// its 64-bit file ID (`FileInternalInformation`) and the allocation its
/// standard query reports, which for an NTFS folder is its index's, cached or
/// not; `FileStatInformation` can report 0 for a folder whose index is not
/// loaded. The name is not returned. Returns the NTSTATUS.
long du_windows_query_id_and_allocation(void *handle, long long *fileID, long long *allocationSize);

#endif
