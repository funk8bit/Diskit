#include "ProductVolumeCapacity.h"

#include "DiskitFrontendBridge.h"

#include "ProductJson.h"

#include <string>

std::optional<DiskitVolumeCapacity> diskit_volume_capacity(
    std::int64_t total, std::int64_t free, std::int64_t available)
{
    std::string json;
    du_frontend_volume_overview(total, free, available, nullptr,
        [](void *context, const std::uint8_t *bytes, std::size_t count) {
            static_cast<std::string *>(context)->assign(reinterpret_cast<const char *>(bytes), count);
        }, &json);
    JsonParser parser;
    std::optional<DiskitVolumeCapacity> result;
    if (json_parser_load_from_data(&parser, json.data(), json.size())) {
        JsonNode *root = json_parser_get_root(&parser);
        JsonObject *object = root && JSON_NODE_HOLDS_OBJECT(root) ? json_node_get_object(root) : nullptr;
        JsonObject *capacity = object && json_object_has_member(object, "capacity")
            ? json_object_get_object_member(object, "capacity") : nullptr;
        if (capacity && json_object_has_member(capacity, "usedBytes")) {
            auto bytes = [capacity](const char *name) {
                return static_cast<std::uint64_t>(json_object_get_int_member(capacity, name));
            };
            result = DiskitVolumeCapacity{bytes("capacityBytes"), bytes("usedBytes"), bytes("freeBytes")};
        }
    }
    return result;
}

std::optional<DiskitVolumeCapacity> diskit_volume_capacity(GFileInfo *filesystem)
{
    if (filesystem == nullptr) return std::nullopt;
    auto attribute = [filesystem](const char *name) -> std::int64_t {
        if (!g_file_info_has_attribute(filesystem, name)) return -1;
        const std::uint64_t value = g_file_info_get_attribute_uint64(filesystem, name);
        return value > static_cast<std::uint64_t>(INT64_MAX) ? -1 : static_cast<std::int64_t>(value);
    };
    const std::int64_t total = attribute(G_FILE_ATTRIBUTE_FILESYSTEM_SIZE);
    const std::int64_t used = attribute(G_FILE_ATTRIBUTE_FILESYSTEM_USED);
    const std::int64_t available = attribute(G_FILE_ATTRIBUTE_FILESYSTEM_FREE);
    const std::int64_t free = used < 0 ? available : total >= used ? total - used : -1;
    return diskit_volume_capacity(total, free, available);
}
