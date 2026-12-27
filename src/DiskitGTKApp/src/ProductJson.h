#pragma once

// Reads the JSON the bridge sends. The names and results are those of the
// JSON-GLib calls the client used, which few desktops install by default
// (docs/build.md). A parser owns everything read from it.
#include <glib-object.h>

#include <cstdint>
#include <string>
#include <utility>
#include <variant>
#include <vector>

struct JsonNode;
using JsonArray = std::vector<JsonNode>;
// simplified: a member is found by a linear search. The bridge's objects have a
// few dozen members at most; an object used as a large table would need a map.
struct JsonObject {
    std::vector<std::pair<std::string, JsonNode>> members;
};
struct JsonNode {
    std::variant<std::monostate, bool, std::int64_t, double, std::string, JsonArray, JsonObject> value;
};
struct JsonParser {
    JsonNode root;
};

// False, with the reason in `error`, when `data` is not one JSON value in UTF-8.
bool json_parser_load_from_data(JsonParser *parser, const char *data, std::size_t size, std::string *error = nullptr);
JsonNode *json_parser_get_root(JsonParser *parser);

inline bool JSON_NODE_HOLDS_OBJECT(const JsonNode *node) { return node && std::holds_alternative<JsonObject>(node->value); }
inline bool JSON_NODE_HOLDS_ARRAY(const JsonNode *node) { return node && std::holds_alternative<JsonArray>(node->value); }
inline bool JSON_NODE_HOLDS_NULL(const JsonNode *node) { return node && std::holds_alternative<std::monostate>(node->value); }
inline bool JSON_NODE_HOLDS_VALUE(const JsonNode *node)
{
    return node && !JSON_NODE_HOLDS_OBJECT(node) && !JSON_NODE_HOLDS_ARRAY(node) && !JSON_NODE_HOLDS_NULL(node);
}

// A missing member, or one of another kind, reads as null, 0 or false.
GType json_node_get_value_type(const JsonNode *node); // G_TYPE_INVALID for anything but a value.
JsonObject *json_node_get_object(JsonNode *node);
JsonArray *json_node_get_array(JsonNode *node);
const char *json_node_get_string(const JsonNode *node);
std::int64_t json_node_get_int(const JsonNode *node);
double json_node_get_double(const JsonNode *node);
bool json_node_get_boolean(const JsonNode *node);

JsonNode *json_object_get_member(JsonObject *object, const char *name);
bool json_object_has_member(JsonObject *object, const char *name);
JsonObject *json_object_get_object_member(JsonObject *object, const char *name);
JsonArray *json_object_get_array_member(JsonObject *object, const char *name);
const char *json_object_get_string_member(JsonObject *object, const char *name);
std::int64_t json_object_get_int_member(JsonObject *object, const char *name);
double json_object_get_double_member(JsonObject *object, const char *name);

guint json_array_get_length(const JsonArray *array);
JsonNode *json_array_get_element(JsonArray *array, guint index);
JsonObject *json_array_get_object_element(JsonArray *array, guint index);
std::int64_t json_array_get_int_element(JsonArray *array, guint index);
