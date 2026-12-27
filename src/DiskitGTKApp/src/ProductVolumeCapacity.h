#ifndef DISKIT_PRODUCT_VOLUME_CAPACITY_H
#define DISKIT_PRODUCT_VOLUME_CAPACITY_H

#include <gio/gio.h>

#include <cstdint>
#include <optional>

// A volume card's capacity under the shared overview rule: used is
// capacity minus filesystem free, not minus user-available space.
struct DiskitVolumeCapacity {
    std::uint64_t capacity = 0;
    std::uint64_t used = 0;
    std::uint64_t free = 0;
};

// Negative sizes are unknown. Empty when the shared rule finds the sizes
// unknown or inconsistent; the card then shows capacity unavailable.
std::optional<DiskitVolumeCapacity> diskit_volume_capacity(
    std::int64_t total, std::int64_t free, std::int64_t available);

// GIO's filesystem::free is user-available space (statfs f_bavail);
// filesystem free is size minus filesystem::used. A filesystem that reports
// no used size (some GVfs backends) falls back to GIO's free value.
std::optional<DiskitVolumeCapacity> diskit_volume_capacity(GFileInfo *filesystem);

#endif
