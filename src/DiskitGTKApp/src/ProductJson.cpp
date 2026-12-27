#include "ProductJson.h"

#include <charconv>
#include <cstring>
#include <string_view>

namespace {
class Reader {
public:
    Reader(const char *data, std::size_t size) : at_(data), end_(data + size) {}

    bool document(JsonNode &root)
    {
        if (!value(root, 0)) return false;
        space();
        return at_ == end_ || fail("text after the JSON value");
    }

    const char *error() const { return reason_; }

private:
    bool fail(const char *reason)
    {
        reason_ = reason;
        return false;
    }

    void space()
    {
        while (at_ != end_ && (*at_ == ' ' || *at_ == '\t' || *at_ == '\n' || *at_ == '\r')) ++at_;
    }

    // Skips white space, then takes `character` if it is next.
    bool take(char character)
    {
        space();
        if (at_ == end_ || *at_ != character) return false;
        ++at_;
        return true;
    }

    bool word(std::string_view text)
    {
        if (std::string_view(at_, static_cast<std::size_t>(end_ - at_)).substr(0, text.size()) != text) return false;
        at_ += text.size();
        return true;
    }

    bool value(JsonNode &node, unsigned depth)
    {
        if (depth > 256) return fail("values nested too deeply");
        space();
        if (at_ == end_) return fail("a value is missing");
        if (*at_ == '{') return object(node.value.emplace<JsonObject>(), depth);
        if (*at_ == '[') return array(node.value.emplace<JsonArray>(), depth);
        if (*at_ == '"') return string(node.value.emplace<std::string>());
        if (word("true")) return node.value = true, true;
        if (word("false")) return node.value = false, true;
        if (word("null")) return node.value = std::monostate(), true;
        return number(node);
    }

    bool object(JsonObject &object, unsigned depth)
    {
        ++at_;
        if (take('}')) return true;
        do {
            space();
            if (at_ == end_ || *at_ != '"') return fail("a member name is missing");
            auto &member = object.members.emplace_back();
            if (!string(member.first)) return false;
            if (!take(':')) return fail("':' is missing");
            if (!value(member.second, depth + 1)) return false;
        } while (take(','));
        return take('}') || fail("'}' is missing");
    }

    bool array(JsonArray &array, unsigned depth)
    {
        ++at_;
        if (take(']')) return true;
        do {
            if (!value(array.emplace_back(), depth + 1)) return false;
        } while (take(','));
        return take(']') || fail("']' is missing");
    }

    bool number(JsonNode &node)
    {
        std::int64_t integer = 0;
        const auto whole = std::from_chars(at_, end_, integer);
        const bool fraction = whole.ptr != end_ && (*whole.ptr == '.' || *whole.ptr == 'e' || *whole.ptr == 'E');
        if (whole.ec == std::errc() && !fraction) {
            node.value = integer;
            at_ = whole.ptr;
            return true;
        }
        // A byte count above INT64_MAX keeps its bits: its reader casts it back.
        std::uint64_t large = 0;
        const auto positive = std::from_chars(at_, end_, large);
        if (positive.ec == std::errc() && !fraction) {
            node.value = static_cast<std::int64_t>(large);
            at_ = positive.ptr;
            return true;
        }
        double real = 0;
        const auto result = std::from_chars(at_, end_, real);
        if (result.ec != std::errc()) return fail("not a JSON value");
        node.value = real;
        at_ = result.ptr;
        return true;
    }

    bool hex(gunichar &unit)
    {
        if (end_ - at_ < 4) return fail("an escape is cut short");
        const auto result = std::from_chars(at_, at_ + 4, unit, 16);
        if (result.ec != std::errc() || result.ptr != at_ + 4) return fail("not a \\u escape");
        at_ += 4;
        return true;
    }

    bool string(std::string &text)
    {
        ++at_;
        while (at_ != end_ && *at_ != '"') {
            const char *run = at_;
            while (at_ != end_ && *at_ != '"' && *at_ != '\\') ++at_;
            text.append(run, at_);
            if (at_ == end_ || *at_ == '"') break;
            if (++at_ == end_) break;
            const char escape = *at_++;
            static constexpr char names[] = "\"\\/bfnrt", meanings[] = "\"\\/\b\f\n\r\t";
            if (const char *found = escape ? std::strchr(names, escape) : nullptr) {
                text += meanings[found - names];
                continue;
            }
            if (escape != 'u') return fail("not a string escape");
            gunichar unit = 0;
            if (!hex(unit)) return false;
            if (unit >= 0xD800 && unit < 0xDC00) {
                gunichar low = 0;
                if (!word("\\u") || !hex(low) || low < 0xDC00 || low > 0xDFFF) return fail("half of a surrogate pair");
                unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
            } else if (unit >= 0xDC00 && unit < 0xE000) {
                return fail("half of a surrogate pair");
            }
            char utf8[6];
            text.append(utf8, static_cast<std::size_t>(g_unichar_to_utf8(unit, utf8)));
        }
        if (at_ == end_) return fail("a string is not closed");
        ++at_;
        return true;
    }

    const char *at_;
    const char *end_;
    const char *reason_ = "";
};

template <typename Value>
auto *held(JsonNode *node) { return node ? std::get_if<Value>(&node->value) : nullptr; }
}

bool json_parser_load_from_data(JsonParser *parser, const char *data, std::size_t size, std::string *error)
{
    parser->root = {};
    if (!g_utf8_validate_len(data, size, nullptr)) {
        if (error) *error = "not UTF-8";
        return false;
    }
    Reader reader(data, size);
    if (reader.document(parser->root)) return true;
    if (error) *error = reader.error();
    return false;
}

JsonNode *json_parser_get_root(JsonParser *parser) { return &parser->root; }

GType json_node_get_value_type(const JsonNode *node)
{
    if (!JSON_NODE_HOLDS_VALUE(node)) return G_TYPE_INVALID;
    if (std::holds_alternative<bool>(node->value)) return G_TYPE_BOOLEAN;
    if (std::holds_alternative<std::int64_t>(node->value)) return G_TYPE_INT64;
    return std::holds_alternative<double>(node->value) ? G_TYPE_DOUBLE : G_TYPE_STRING;
}

JsonObject *json_node_get_object(JsonNode *node) { return held<JsonObject>(node); }
JsonArray *json_node_get_array(JsonNode *node) { return held<JsonArray>(node); }

const char *json_node_get_string(const JsonNode *node)
{
    const auto *text = node ? std::get_if<std::string>(&node->value) : nullptr;
    return text ? text->c_str() : nullptr;
}

std::int64_t json_node_get_int(const JsonNode *node)
{
    if (!node) return 0;
    if (const auto *integer = std::get_if<std::int64_t>(&node->value)) return *integer;
    const auto *real = std::get_if<double>(&node->value);
    // A double outside the range has no integer to give.
    return real && *real >= -0x1p63 && *real < 0x1p63 ? static_cast<std::int64_t>(*real) : 0;
}

double json_node_get_double(const JsonNode *node)
{
    if (!node) return 0;
    if (const auto *real = std::get_if<double>(&node->value)) return *real;
    const auto *integer = std::get_if<std::int64_t>(&node->value);
    return integer ? static_cast<double>(*integer) : 0;
}

bool json_node_get_boolean(const JsonNode *node)
{
    const auto *boolean = node ? std::get_if<bool>(&node->value) : nullptr;
    return boolean && *boolean;
}

JsonNode *json_object_get_member(JsonObject *object, const char *name)
{
    if (!object) return nullptr;
    for (auto &[key, node] : object->members) {
        if (key == name) return &node;
    }
    return nullptr;
}

bool json_object_has_member(JsonObject *object, const char *name) { return json_object_get_member(object, name) != nullptr; }
JsonObject *json_object_get_object_member(JsonObject *object, const char *name) { return json_node_get_object(json_object_get_member(object, name)); }
JsonArray *json_object_get_array_member(JsonObject *object, const char *name) { return json_node_get_array(json_object_get_member(object, name)); }
const char *json_object_get_string_member(JsonObject *object, const char *name) { return json_node_get_string(json_object_get_member(object, name)); }
std::int64_t json_object_get_int_member(JsonObject *object, const char *name) { return json_node_get_int(json_object_get_member(object, name)); }
double json_object_get_double_member(JsonObject *object, const char *name) { return json_node_get_double(json_object_get_member(object, name)); }

guint json_array_get_length(const JsonArray *array) { return array ? static_cast<guint>(array->size()) : 0; }
JsonNode *json_array_get_element(JsonArray *array, guint index) { return array && index < array->size() ? &(*array)[index] : nullptr; }
JsonObject *json_array_get_object_element(JsonArray *array, guint index) { return json_node_get_object(json_array_get_element(array, index)); }
std::int64_t json_array_get_int_element(JsonArray *array, guint index) { return json_node_get_int(json_array_get_element(array, index)); }
