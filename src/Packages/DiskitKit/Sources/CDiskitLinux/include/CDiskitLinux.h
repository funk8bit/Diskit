#ifndef C_DISKIT_LINUX_H
#define C_DISKIT_LINUX_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

enum {
    DU_LINUX_METADATA_ALLOCATED_BYTES = 1u << 0,
    DU_LINUX_METADATA_MOUNT_ID = 1u << 1,
    DU_LINUX_METADATA_USED_STATX = 1u << 2,
};

typedef struct {
    uint64_t device_major;
    uint64_t device_minor;
    uint64_t mount_id;
    uint64_t inode;
    uint64_t allocated_bytes;
    uint64_t link_count;
    uint32_t mode;
    uint32_t available;
} DULinuxMetadata;

int du_linux_metadata_at(
    int directory_descriptor,
    const char *name,
    int no_follow,
    DULinuxMetadata *metadata
);

int du_linux_metadata_fd(int descriptor, DULinuxMetadata *metadata);

int du_linux_open_root(const char *path);

int du_linux_open_child_directory(
    int parent_descriptor,
    const char *name
);

int du_linux_open_child_no_follow(
    int parent_descriptor,
    const char *name
);

int du_linux_open_readable_directory(int descriptor);

int du_linux_open_parent_directory(int descriptor);

int du_linux_open_beneath(
    int root_descriptor,
    const char *relative_path
);

/* A directory beneath the root, through directories only: no symbolic
   links and no mount crossings. Returns an O_PATH descriptor. */
int du_linux_open_directory_beneath(
    int root_descriptor,
    const char *relative_path
);

/* A directory beneath the root, through directories only: no symbolic
   links, and crossing mounts wherever the path does. One openat2 call, with
   no fallback: -1 with ENOSYS or EINVAL where openat2 is unavailable, and
   with ENAMETOOLONG for a path of PATH_MAX bytes or more. Returns an O_PATH
   descriptor. */
int du_linux_open_directory_beneath_crossing_mounts(
    int root_descriptor,
    const char *relative_path
);

/* The mount an open descriptor is on, as /proc/self/fdinfo names it (from
   Linux 3.15, before openat2 and the statx mount ID). Returns -1 when it
   cannot be read. */
int du_linux_mount_id(int descriptor, uint64_t *mount_id);

/* What du_linux_open_directory_beneath does where openat2 is unavailable:
   opens one component at a time without following links, and refuses `..`,
   a component `mount_id` places on another mount than the root and one it
   cannot place, each with EXDEV. Tests call it to run this walk where
   openat2 exists, and substitute the mount lookup. */
int du_linux_walk_directory_beneath(
    int root_descriptor,
    const char *relative_path,
    int (*mount_id)(int, uint64_t *)
);

/* One getdents64 call: the records of the folder open as `descriptor`,
   laid out as struct dirent, into `buffer`. Returns the bytes written, 0 at
   the folder's end, or -1 with errno set. */
ssize_t du_linux_read_directory(int descriptor, void *buffer, size_t size);

int du_linux_block_device_identity(
    const char *path,
    uint64_t *device_major,
    uint64_t *device_minor
);

int du_linux_rename_no_replace(const char *source, const char *destination);

#endif
