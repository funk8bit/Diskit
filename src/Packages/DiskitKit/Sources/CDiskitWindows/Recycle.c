#ifdef _WIN32

#define COBJMACROS
#include "CDiskitWindows.h"

#include <windows.h>
#include <shobjidl.h>
#include <shlobj.h>
#include <string.h>

/// The Shell's progress sink for one Recycle Bin request. It vetoes the
/// deletion once the caller cancels, unless the Shell is about to recycle
/// (not permanently delete) the item, and unless the requested item is still
/// the object the caller revalidated.
typedef struct DURecycleSink {
    IFileOperationProgressSink iface;
    const WCHAR *path;
    int legacyIdentity;
    unsigned long long volumeSerial;
    unsigned long long fileIDHigh;
    unsigned long long fileIDLow;
    volatile LONG *cancel;
    int fault;
    DWORD faultError;
    int cancelled;
    int checked;
    int refused;
    int changed;
    HRESULT failure;
    int deleted;
    HRESULT deleteResult;
} DURecycleSink;

static DURecycleSink *du_sink(IFileOperationProgressSink *sink)
{
    return (DURecycleSink *)sink;
}

/// The failure for a Win32 error; never a success, even for error 0.
static HRESULT du_win32_failure(DWORD error)
{
    return error == ERROR_SUCCESS ? E_FAIL : HRESULT_FROM_WIN32(error);
}

/// Whether a failure means the item is not there.
static int du_missing(HRESULT hr)
{
    return hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) || hr == HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
}

/// S_OK when `path`, opened without following a reparse point, is the
/// expected object; S_FALSE when it is another object or gone; otherwise the
/// failure that kept the check from completing.
static HRESULT du_identity_matches(const DURecycleSink *state, const WCHAR *path)
{
    HANDLE handle = INVALID_HANDLE_VALUE;
    if (state->fault == DU_RECYCLE_FAULT_OPEN) {
        SetLastError(state->faultError);
    } else {
        handle = CreateFileW(path, FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    }
    if (handle == INVALID_HANDLE_VALUE) {
        HRESULT hr = du_win32_failure(GetLastError());
        return du_missing(hr) ? S_FALSE : hr;
    }
    BOOL queried = FALSE;
    int matches = 0;
    if (state->fault == DU_RECYCLE_FAULT_QUERY) {
        SetLastError(state->faultError);
    } else if (state->legacyIdentity) {
        BY_HANDLE_FILE_INFORMATION info;
        queried = GetFileInformationByHandle(handle, &info);
        if (queried) {
            unsigned long long low = ((unsigned long long)info.nFileIndexHigh << 32) | info.nFileIndexLow;
            matches = info.dwVolumeSerialNumber == state->volumeSerial
                && state->fileIDHigh == 0 && low == state->fileIDLow;
        }
    } else {
        FILE_ID_INFO info;
        queried = GetFileInformationByHandleEx(handle, FileIdInfo, &info, sizeof(info));
        if (queried) {
            unsigned long long low = 0, high = 0;
            memcpy(&low, info.FileId.Identifier, 8);
            memcpy(&high, info.FileId.Identifier + 8, 8);
            matches = info.VolumeSerialNumber == state->volumeSerial
                && high == state->fileIDHigh && low == state->fileIDLow;
        }
    }
    HRESULT result = !queried ? du_win32_failure(GetLastError()) : matches ? S_OK : S_FALSE;
    CloseHandle(handle);
    return result;
}

static HRESULT STDMETHODCALLTYPE du_query_interface(IFileOperationProgressSink *sink, REFIID riid, void **object)
{
    if (IsEqualIID(riid, &IID_IUnknown) || IsEqualIID(riid, &IID_IFileOperationProgressSink)) {
        *object = sink;
        return S_OK;
    }
    *object = NULL;
    return E_NOINTERFACE;
}

// The sink lives on the worker's stack for the whole operation.
static ULONG STDMETHODCALLTYPE du_add_ref(IFileOperationProgressSink *sink) { (void)sink; return 2; }
static ULONG STDMETHODCALLTYPE du_release(IFileOperationProgressSink *sink) { (void)sink; return 1; }
static HRESULT STDMETHODCALLTYPE du_start(IFileOperationProgressSink *sink) { (void)sink; return S_OK; }
static HRESULT STDMETHODCALLTYPE du_finish(IFileOperationProgressSink *sink, HRESULT result)
{
    (void)sink; (void)result;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE du_pre_rename(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item, LPCWSTR name)
{
    (void)sink; (void)flags; (void)item; (void)name;
    return E_ABORT;
}
static HRESULT STDMETHODCALLTYPE du_post_rename(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item,
    LPCWSTR name, HRESULT result, IShellItem *created)
{
    (void)sink; (void)flags; (void)item; (void)name; (void)result; (void)created;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE du_pre_move(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item,
    IShellItem *folder, LPCWSTR name)
{
    (void)sink; (void)flags; (void)item; (void)folder; (void)name;
    return E_ABORT;
}
static HRESULT STDMETHODCALLTYPE du_post_move(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item,
    IShellItem *folder, LPCWSTR name, HRESULT result, IShellItem *created)
{
    (void)sink; (void)flags; (void)item; (void)folder; (void)name; (void)result; (void)created;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE du_pre_delete(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item)
{
    DURecycleSink *state = du_sink(sink);
    // The last point before the Shell removes anything.
    if (InterlockedCompareExchange(state->cancel, 0, 0) != 0) {
        state->cancelled = 1;
        return E_ABORT;
    }
    // Without this flag the Shell would destroy the item: the volume has no
    // Recycle Bin, or the item is too large for it. Never fall back.
    if ((flags & TSF_DELETE_RECYCLE_IF_POSSIBLE) == 0) {
        state->refused = 1;
        return E_ABORT;
    }
    // The requested item is checked again as the Shell takes it. A folder
    // goes to the Recycle Bin whole, so the first item is the requested one;
    // anything else is refused.
    if (state->checked) {
        state->changed = 1;
        return E_ABORT;
    }
    state->checked = 1;
    // A check that can't complete is a failure with its cause, not a change.
    WCHAR *path = NULL;
    HRESULT hr = state->fault == DU_RECYCLE_FAULT_DISPLAY_NAME ? du_win32_failure(state->faultError)
        : IShellItem_GetDisplayName(item, SIGDN_FILESYSPATH, &path);
    if (FAILED(hr) || path == NULL) {
        state->failure = FAILED(hr) ? hr : E_UNEXPECTED;
        return E_ABORT;
    }
    hr = du_identity_matches(state, path);
    CoTaskMemFree(path);
    if (FAILED(hr)) {
        state->failure = hr;
        return E_ABORT;
    }
    if (hr != S_OK) {
        state->changed = 1;
        return E_ABORT;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE du_post_delete(IFileOperationProgressSink *sink, DWORD flags, IShellItem *item,
    HRESULT result, IShellItem *created)
{
    (void)flags; (void)item; (void)created;
    DURecycleSink *state = du_sink(sink);
    state->deleted = 1;
    state->deleteResult = result;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE du_pre_new(IFileOperationProgressSink *sink, DWORD flags, IShellItem *folder, LPCWSTR name)
{
    (void)sink; (void)flags; (void)folder; (void)name;
    return E_ABORT;
}
static HRESULT STDMETHODCALLTYPE du_post_new(IFileOperationProgressSink *sink, DWORD flags, IShellItem *folder,
    LPCWSTR name, LPCWSTR templateName, DWORD attributes, HRESULT result, IShellItem *item)
{
    (void)sink; (void)flags; (void)folder; (void)name; (void)templateName; (void)attributes; (void)result; (void)item;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE du_progress(IFileOperationProgressSink *sink, UINT total, UINT done)
{
    (void)sink; (void)total; (void)done;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE du_timer(IFileOperationProgressSink *sink) { (void)sink; return S_OK; }

static IFileOperationProgressSinkVtbl du_sink_vtable = {
    du_query_interface, du_add_ref, du_release,
    du_start, du_finish,
    du_pre_rename, du_post_rename,
    du_pre_move, du_post_move,
    du_pre_move, du_post_move, // copy has the move signature
    du_pre_delete, du_post_delete,
    du_pre_new, du_post_new,
    du_progress, du_timer, du_timer, du_timer,
};

typedef struct DURecycleRequest {
    DURecycleSink sink;
    int result;
    long hresult;
} DURecycleRequest;

static int du_recycle_on_thread(DURecycleRequest *request)
{
    IShellItem *item = NULL;
    IFileOperation *operation = NULL;
    DWORD cookie = 0;
    HRESULT hr = SHCreateItemFromParsingName(request->sink.path, NULL, &IID_IShellItem, (void **)&item);
    if (FAILED(hr)) {
        request->hresult = hr;
        return du_missing(hr) ? DU_RECYCLE_CHANGED : DU_RECYCLE_FAILED;
    }
    hr = CoCreateInstance(&CLSID_FileOperation, NULL, CLSCTX_ALL, &IID_IFileOperation, (void **)&operation);
    if (SUCCEEDED(hr)) {
        hr = IFileOperation_SetOperationFlags(operation,
            FOF_ALLOWUNDO | FOF_NO_UI | FOFX_RECYCLEONDELETE | FOFX_EARLYFAILURE);
    }
    if (SUCCEEDED(hr)) hr = IFileOperation_Advise(operation, &request->sink.iface, &cookie);
    if (SUCCEEDED(hr)) hr = IFileOperation_DeleteItem(operation, item, NULL);
    if (SUCCEEDED(hr)) hr = IFileOperation_PerformOperations(operation);
    BOOL aborted = FALSE;
    if (operation != NULL) {
        IFileOperation_GetAnyOperationsAborted(operation, &aborted);
        if (cookie != 0) IFileOperation_Unadvise(operation, cookie);
        IFileOperation_Release(operation);
    }
    IShellItem_Release(item);
    request->hresult = hr;
    if (request->sink.cancelled) return DU_RECYCLE_CANCELLED;
    if (request->sink.refused) return DU_RECYCLE_REFUSED;
    if (FAILED(request->sink.failure)) {
        request->hresult = request->sink.failure;
        return DU_RECYCLE_FAILED;
    }
    if (request->sink.changed) return DU_RECYCLE_CHANGED;
    if (FAILED(hr)) return DU_RECYCLE_FAILED;
    if (aborted || !request->sink.deleted) return DU_RECYCLE_FAILED;
    if (FAILED(request->sink.deleteResult)) {
        request->hresult = request->sink.deleteResult;
        return DU_RECYCLE_FAILED;
    }
    return DU_RECYCLE_DONE;
}

// IFileOperation needs a single-threaded apartment of its own.
static DWORD WINAPI du_recycle_thread(LPVOID context)
{
    DURecycleRequest *request = (DURecycleRequest *)context;
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    if (FAILED(hr)) {
        request->hresult = hr;
        request->result = DU_RECYCLE_FAILED;
        return 0;
    }
    request->result = du_recycle_on_thread(request);
    CoUninitialize();
    return 0;
}

void du_windows_recycle_cancel(long *cancel)
{
    InterlockedExchange((volatile LONG *)cancel, 1);
}

int du_windows_recycle(const unsigned short *path, int legacyIdentity, unsigned long long volumeSerial,
    unsigned long long fileIDHigh, unsigned long long fileIDLow, long *cancel, long *hresult)
{
    return du_windows_recycle_fault(path, legacyIdentity, volumeSerial, fileIDHigh, fileIDLow, cancel, hresult,
        DU_RECYCLE_FAULT_NONE, 0);
}

int du_windows_recycle_fault(const unsigned short *path, int legacyIdentity, unsigned long long volumeSerial,
    unsigned long long fileIDHigh, unsigned long long fileIDLow, long *cancel, long *hresult,
    int fault, unsigned long error)
{
    DURecycleRequest request;
    ZeroMemory(&request, sizeof(request));
    request.sink.iface.lpVtbl = &du_sink_vtable;
    request.sink.path = (const WCHAR *)path;
    request.sink.legacyIdentity = legacyIdentity;
    request.sink.volumeSerial = volumeSerial;
    request.sink.fileIDHigh = fileIDHigh;
    request.sink.fileIDLow = fileIDLow;
    request.sink.cancel = (volatile LONG *)cancel;
    request.sink.fault = fault;
    request.sink.faultError = error;
    request.result = DU_RECYCLE_FAILED;
    HANDLE thread = CreateThread(NULL, 0, du_recycle_thread, &request, 0, NULL);
    if (thread == NULL) {
        *hresult = HRESULT_FROM_WIN32(GetLastError());
        return DU_RECYCLE_FAILED;
    }
    // Unbounded: cancellation reaches the Shell only at PreDeleteItem. Its
    // preparation before that (for a folder, sizing it against the Recycle
    // Bin's quota) and the recycle after it run to the end, and the result
    // must be known.
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
    *hresult = request.hresult;
    return request.result;
}

#endif
