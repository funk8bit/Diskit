#define _GNU_SOURCE

#include "CDiskitLinux.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/openat2.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#ifndef STATX_MNT_ID
#define STATX_MNT_ID 0x00001000U
#endif

/* Each fill function sets every field, so the struct needs no clearing
   here; its Swift caller has already initialized it once. */
static void du_fill_statx(
    const struct statx *status,
    DULinuxMetadata *metadata
) {
    metadata->device_major = status->stx_dev_major;
    metadata->device_minor = status->stx_dev_minor;
    metadata->inode = status->stx_ino;
    metadata->link_count = status->stx_nlink;
    metadata->mode = status->stx_mode;
    metadata->available = DU_LINUX_METADATA_USED_STATX;
    metadata->allocated_bytes = 0;
    metadata->mount_id = 0;
    if ((status->stx_mask & STATX_BLOCKS) != 0
        && status->stx_blocks <= UINT64_MAX / 512u) {
        metadata->allocated_bytes = status->stx_blocks * 512u;
        metadata->available |= DU_LINUX_METADATA_ALLOCATED_BYTES;
    }
    if ((status->stx_mask & STATX_MNT_ID) != 0) {
        metadata->mount_id = status->stx_mnt_id;
        metadata->available |= DU_LINUX_METADATA_MOUNT_ID;
    }
}

static void du_fill_stat(
    const struct stat *status,
    DULinuxMetadata *metadata
) {
    metadata->device_major = major(status->st_dev);
    metadata->device_minor = minor(status->st_dev);
    metadata->inode = status->st_ino;
    metadata->link_count = status->st_nlink;
    metadata->mode = status->st_mode;
    metadata->available = 0;
    metadata->allocated_bytes = 0;
    metadata->mount_id = 0;
    if (status->st_blocks >= 0
        && (uint64_t)status->st_blocks <= UINT64_MAX / 512u) {
        metadata->allocated_bytes = (uint64_t)status->st_blocks * 512u;
        metadata->available |= DU_LINUX_METADATA_ALLOCATED_BYTES;
    }
}

static int du_statx(
    int directory_descriptor,
    const char *name,
    int flags,
    DULinuxMetadata *metadata
) {
    struct statx status;
    unsigned int mask = STATX_BASIC_STATS | STATX_MNT_ID;
    if (statx(directory_descriptor, name, flags, mask, &status) == 0) {
        du_fill_statx(&status, metadata);
        return 0;
    }
    if (errno == EINVAL
        && statx(directory_descriptor, name, flags, STATX_BASIC_STATS, &status) == 0) {
        du_fill_statx(&status, metadata);
        return 0;
    }
    return -1;
}

int du_linux_metadata_at(
    int directory_descriptor,
    const char *name,
    int no_follow,
    DULinuxMetadata *metadata
) {
    int flags = no_follow ? AT_SYMLINK_NOFOLLOW : 0;
    if (du_statx(directory_descriptor, name, flags, metadata) == 0) {
        return 0;
    }
    if (errno != ENOSYS) {
        return -1;
    }
    struct stat status;
    if (fstatat(directory_descriptor, name, &status, flags) != 0) {
        return -1;
    }
    du_fill_stat(&status, metadata);
    return 0;
}

int du_linux_metadata_fd(int descriptor, DULinuxMetadata *metadata) {
    if (du_statx(descriptor, "", AT_EMPTY_PATH, metadata) == 0) {
        return 0;
    }
    if (errno != ENOSYS) {
        return -1;
    }
    struct stat status;
    if (fstat(descriptor, &status) != 0) {
        return -1;
    }
    du_fill_stat(&status, metadata);
    return 0;
}

static int du_openat2(
    int directory_descriptor,
    const char *path,
    uint64_t flags,
    uint64_t resolve
) {
    struct open_how how = {
        .flags = flags,
        .resolve = resolve,
    };
    return (int)syscall(
        SYS_openat2,
        directory_descriptor,
        path,
        &how,
        sizeof(how)
    );
}

/* Copies the path without its trailing separators and trailing `.`
   components, keeping `/` and a lone `.`. With either, path resolution
   follows a final link even for lstat and O_NOFOLLOW. */
static int du_copy_root_path(const char *path, char normalized[PATH_MAX]) {
    size_t length = strlen(path);
    if (length >= PATH_MAX) {
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(normalized, path, length + 1);
    for (;;) {
        while (length > 1 && normalized[length - 1] == '/') {
            length--;
        }
        if (length < 2 || normalized[length - 1] != '.'
            || normalized[length - 2] != '/') {
            break;
        }
        length--;
    }
    normalized[length] = '\0';
    return 0;
}

int du_linux_open_root(const char *path) {
    char normalized[PATH_MAX];
    if (du_copy_root_path(path, normalized) != 0) {
        return -1;
    }
    /* The opened folder must be the one checked. Opening an automount point
       mounts it, so the path then names another folder than lstat saw; the
       second round checks and opens that one. */
    for (int attempt = 0; attempt < 2; attempt++) {
        struct stat status;
        if (lstat(normalized, &status) != 0) {
            return -1;
        }
        if (S_ISLNK(status.st_mode)) {
            errno = ELOOP;
            return -1;
        }
        if (!S_ISDIR(status.st_mode)) {
            errno = ENOTDIR;
            return -1;
        }
        int descriptor = open(
            normalized,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        );
        if (descriptor < 0) {
            return -1;
        }
        struct stat opened;
        if (fstat(descriptor, &opened) != 0) {
            int code = errno;
            close(descriptor);
            errno = code;
            return -1;
        }
        if (opened.st_dev == status.st_dev && opened.st_ino == status.st_ino) {
            return descriptor;
        }
        close(descriptor);
    }
    errno = ESTALE;
    return -1;
}

int du_linux_open_child_directory(
    int parent_descriptor,
    const char *name
) {
    int descriptor = du_openat2(
        parent_descriptor,
        name,
        O_PATH | O_DIRECTORY | O_CLOEXEC,
        RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_SYMLINKS
    );
    if (descriptor >= 0) {
        return descriptor;
    }
    if (errno != ENOSYS && errno != EINVAL) {
        return -1;
    }
    return openat(
        parent_descriptor,
        name,
        O_PATH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    );
}

int du_linux_open_child_no_follow(
    int parent_descriptor,
    const char *name
) {
    return openat(
        parent_descriptor,
        name,
        O_PATH | O_CLOEXEC | O_NOFOLLOW
    );
}

int du_linux_open_readable_directory(int descriptor) {
    return openat(
        descriptor,
        ".",
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    );
}

int du_linux_open_parent_directory(int descriptor) {
    return openat(
        descriptor,
        "..",
        O_PATH | O_DIRECTORY | O_CLOEXEC
    );
}

int du_linux_open_beneath(
    int root_descriptor,
    const char *relative_path
) {
    return du_openat2(
        root_descriptor,
        relative_path,
        O_PATH | O_CLOEXEC,
        RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS
    );
}

int du_linux_open_directory_beneath(
    int root_descriptor,
    const char *relative_path
) {
    int descriptor = du_openat2(
        root_descriptor,
        relative_path,
        O_PATH | O_DIRECTORY | O_CLOEXEC,
        RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_SYMLINKS
            | RESOLVE_NO_XDEV
    );
    if (descriptor >= 0 || (errno != ENOSYS && errno != EINVAL)) {
        return descriptor;
    }
    return du_linux_walk_directory_beneath(
        root_descriptor,
        relative_path,
        du_linux_mount_id
    );
}

int du_linux_open_directory_beneath_crossing_mounts(
    int root_descriptor,
    const char *relative_path
) {
    return du_openat2(
        root_descriptor,
        relative_path,
        O_PATH | O_DIRECTORY | O_CLOEXEC,
        RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_SYMLINKS
    );
}

int du_linux_mount_id(int descriptor, uint64_t *mount_id) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/self/fdinfo/%d", descriptor);
    int information = open(path, O_RDONLY | O_CLOEXEC);
    if (information < 0) {
        return -1;
    }
    /* Read into the stack rather than through stdio, which allocates a FILE
       and its buffer on every call. Reading stops at the first whole line
       naming the mount, or at the end, as fgets did.
       simplified: only the first 127 bytes are read. A folder's mnt_id line
       is its third and ends by byte 65 (pos and flags come first); a longer
       fdinfo would need the lines read in a loop. */
    char line[128];
    size_t length = 0;
    unsigned long long value = 0;
    int found = 0;
    int ended = 0;
    while (!found && !ended) {
        ssize_t count = read(information, line + length, sizeof(line) - 1 - length);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count > 0) {
            length += (size_t)count;
        }
        ended = count <= 0 || length == sizeof(line) - 1;
        line[length] = '\0';
        for (const char *start = line; !found && *start != '\0';) {
            const char *end = strchr(start, '\n');
            if (end == NULL && !ended) {
                break;
            }
            found = sscanf(start, "mnt_id: %llu", &value) == 1;
            if (end == NULL) {
                break;
            }
            start = end + 1;
        }
    }
    close(information);
    if (!found) {
        errno = ENOTSUP;
        return -1;
    }
    *mount_id = value;
    return 0;
}

int du_linux_walk_directory_beneath(
    int root_descriptor,
    const char *relative_path,
    int (*mount_id)(int, uint64_t *)
) {
    size_t length = strlen(relative_path);
    if (length >= PATH_MAX) {
        errno = ENAMETOOLONG;
        return -1;
    }
    char path[PATH_MAX];
    memcpy(path, relative_path, length + 1);
    /* A mount that cannot be read cannot be shown to be the root's. */
    uint64_t root_mount = 0;
    if (mount_id(root_descriptor, &root_mount) != 0) {
        errno = EXDEV;
        return -1;
    }
    int current = fcntl(root_descriptor, F_DUPFD_CLOEXEC, 0);
    if (current < 0) {
        return -1;
    }
    char *cursor = path;
    while (current >= 0 && *cursor != '\0') {
        char *separator = strchr(cursor, '/');
        if (separator != NULL) {
            *separator = '\0';
        }
        if (*cursor != '\0' && strcmp(cursor, ".") != 0) {
            if (strcmp(cursor, "..") == 0) {
                close(current);
                errno = EXDEV;
                return -1;
            }
            int next = openat(
                current,
                cursor,
                O_PATH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            );
            int code = errno;
            close(current);
            if (next < 0) {
                errno = code;
                return -1;
            }
            uint64_t mount = 0;
            if (mount_id(next, &mount) != 0 || mount != root_mount) {
                close(next);
                errno = EXDEV;
                return -1;
            }
            current = next;
        }
        if (separator == NULL) {
            break;
        }
        cursor = separator + 1;
    }
    return current;
}

_Static_assert(
    offsetof(struct dirent, d_reclen) == offsetof(struct dirent64, d_reclen)
        && offsetof(struct dirent, d_name) == offsetof(struct dirent64, d_name)
        && sizeof(((struct dirent *)0)->d_ino) == sizeof(((struct dirent64 *)0)->d_ino),
    "getdents64 records are read as struct dirent"
);

ssize_t du_linux_read_directory(int descriptor, void *buffer, size_t size) {
    return getdents64(descriptor, buffer, size);
}

int du_linux_block_device_identity(
    const char *path,
    uint64_t *device_major,
    uint64_t *device_minor
) {
    struct stat status;
    if (stat(path, &status) != 0) {
        return -1;
    }
    if (!S_ISBLK(status.st_mode)) {
        errno = ENOTBLK;
        return -1;
    }
    *device_major = major(status.st_rdev);
    *device_minor = minor(status.st_rdev);
    return 0;
}

int du_linux_rename_no_replace(const char *source, const char *destination) {
    return (int)syscall(SYS_renameat2, AT_FDCWD, source, AT_FDCWD, destination, 1u);
}
