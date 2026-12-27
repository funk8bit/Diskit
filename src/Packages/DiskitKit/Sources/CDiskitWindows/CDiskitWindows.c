#ifdef _WIN32

#include "CDiskitWindows.h"

#include <windows.h>
#include <cfgmgr32.h>
#include <stdlib.h>

typedef struct DUDeviceRemoval {
    HCMNOTIFICATION notification;
    DUDeviceRemovalCallback callback;
    void *context;
} DUDeviceRemoval;

static DWORD CALLBACK du_device_notification(
    HCMNOTIFICATION notification,
    PVOID context,
    CM_NOTIFY_ACTION action,
    PCM_NOTIFY_EVENT_DATA data,
    DWORD size)
{
    (void)notification;
    (void)data;
    (void)size;
    DUDeviceRemoval *removal = (DUDeviceRemoval *)context;
    if (action == CM_NOTIFY_ACTION_DEVICEQUERYREMOVE ||
        action == CM_NOTIFY_ACTION_DEVICEREMOVEPENDING ||
        action == CM_NOTIFY_ACTION_DEVICEREMOVECOMPLETE) {
        removal->callback(removal->context);
    }
    return ERROR_SUCCESS;
}

void *du_register_device_removal(void *handle, DUDeviceRemovalCallback callback, void *context)
{
    DUDeviceRemoval *removal = (DUDeviceRemoval *)calloc(1, sizeof(DUDeviceRemoval));
    if (removal == NULL) return NULL;
    removal->callback = callback;
    removal->context = context;
    CM_NOTIFY_FILTER filter;
    ZeroMemory(&filter, sizeof(filter));
    filter.cbSize = sizeof(filter);
    filter.FilterType = CM_NOTIFY_FILTER_TYPE_DEVICEHANDLE;
    filter.u.DeviceHandle.hTarget = (HANDLE)handle;
    if (CM_Register_Notification(&filter, removal, du_device_notification, &removal->notification) != CR_SUCCESS) {
        free(removal);
        return NULL;
    }
    return removal;
}

void du_unregister_device_removal(void *registration)
{
    DUDeviceRemoval *removal = (DUDeviceRemoval *)registration;
    if (removal == NULL) return;
    CM_Unregister_Notification(removal->notification);
    free(removal);
}

#endif
