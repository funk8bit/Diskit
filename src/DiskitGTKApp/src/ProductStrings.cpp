#include "ProductStrings.h"
#include "ProductStringsData.h"

#include <glib.h>
#include <gtk/gtk.h>
#include "ProductJson.h"
#include <libintl.h>
#include <algorithm>
#include <climits>
#include <clocale>
#include <cstring>
#include <iterator>

namespace {
constexpr const char *domain = "diskit";
const DiskitStringEntry *entry(const char *key)
{
    const auto *result = std::lower_bound(std::begin(diskitStrings), std::end(diskitStrings), key,
        [](const DiskitStringEntry &value, const char *wanted) { return std::strcmp(value.key, wanted) < 0; });
    return result != std::end(diskitStrings) && std::strcmp(result->key, key) == 0 ? result : nullptr;
}
}

void diskit_init_localization()
{
    std::setlocale(LC_ALL, "");
    // Prefer resources beside an installed/relocated executable. Build products
    // use their generated directory, so installed catalogs are never required.
    char *executable = g_file_read_link("/proc/self/exe", nullptr);
    char *directory = executable != nullptr ? g_path_get_dirname(executable) : nullptr;
    char *installed = directory != nullptr
        ? g_build_filename(directory, DISKIT_INSTALL_LOCALE_RELATIVE, nullptr) : nullptr;
    bindtextdomain(domain, installed != nullptr && g_file_test(installed, G_FILE_TEST_IS_DIR)
        ? installed : DISKIT_BUILD_LOCALE_DIRECTORY);
    bind_textdomain_codeset(domain, "UTF-8");
    textdomain(domain);
    g_free(installed);
    g_free(directory);
    g_free(executable);
}

const char *T_(const char *key)
{
    const auto *value = entry(key);
    if (value == nullptr) { g_warning("Unknown localization key: %s", key); return key; }
    return g_dpgettext2(domain, value->key, value->singular);
}

const char *N_(const char *key, std::uint64_t count)
{
    const auto *value = entry(key);
    if (value == nullptr || value->plural[0] == '\0') return T_(key);
    const std::string contextual = std::string(value->key) + '\004' + value->singular;
    const char *result = g_dngettext(domain, contextual.c_str(), value->plural, count);
    // gettext returns its input on fallback; never return our temporary buffer.
    return result == contextual.c_str() ? value->singular : result;
}

std::string F_(const char *key, const DiskitMessageArguments &arguments)
{
    const std::string source = T_(key);
    std::string result;
    for (std::size_t index = 0; index < source.size();) {
        const auto end = source[index] == '{' ? source.find('}', index + 1) : std::string::npos;
        if (end != std::string::npos) {
            const auto name = source.substr(index + 1, end - index - 1);
            const auto found = std::find_if(arguments.begin(), arguments.end(),
                [&](const auto &argument) { return argument.first == name; });
            if (found != arguments.end()) {
                // A size too: its number would otherwise take the direction of
                // right-to-left text around it and read after its unit.
                static const char *const isolated[] = {"name", "path", "root", "type",
                    "bytes", "size", "used", "free", "total", "matching", "accounted", "unfinished", "unaccounted"};
                if (std::find(std::begin(isolated), std::end(isolated), name) != std::end(isolated))
                    result += diskit_isolate(found->second);
                else result += found->second;
                index = end + 1;
                continue;
            }
        }
        result += source[index++];
    }
    return diskit_lead_direction(std::move(result));
}

std::string diskit_lead_direction(std::string result)
{
    // Pango takes a label's direction from its first strong character and does
    // not skip an isolate, so a message that begins with user text, such as a
    // path ahead of right-to-left text, would take that text's direction: the
    // interface's direction mark leads it then. Qt and CoreText
    // skip isolates and need none.
    // simplified: Pango's own first-strong scan, deprecated since Pango 1.44 in
    // favour of FriBidi, which is installed with Pango but not linked here; if
    // Pango drops it, link fribidi and test fribidi_get_bidi_type per character.
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    if (const auto isolate = result.find("\u2068");
        isolate != std::string::npos && pango_find_base_dir(result.data(), static_cast<gint>(isolate)) == PANGO_DIRECTION_NEUTRAL) {
        const bool rtl = gtk_widget_get_default_direction() == GTK_TEXT_DIR_RTL;
        if (pango_find_base_dir(result.data(), -1) != (rtl ? PANGO_DIRECTION_RTL : PANGO_DIRECTION_LTR))
            result.insert(0, rtl ? "\u200F" : "\u200E");
    }
    G_GNUC_END_IGNORE_DEPRECATIONS
    return result;
}

std::string diskit_isolate(const std::string &name)
{
    return name.empty() ? name : "\u2068" + name + "\u2069";
}

std::string diskit_count(const char *key, std::uint64_t count)
{
    char *value = g_strdup_printf(N_(key, count), static_cast<unsigned long long>(count));
    std::string result = value;
    g_free(value);
    return result;
}

namespace {
JsonNode *member(JsonObject *object, const char *name)
{
    return object != nullptr && json_object_has_member(object, name) ? json_object_get_member(object, name) : nullptr;
}

std::string text(JsonObject *object, const char *name)
{
    JsonNode *node = member(object, name);
    return node != nullptr && json_node_get_value_type(node) == G_TYPE_STRING ? json_node_get_string(node) : "";
}

std::string message(JsonNode *node, const std::string &fallback, unsigned depth)
{
    JsonObject *value = depth <= 8 && node != nullptr && JSON_NODE_HOLDS_OBJECT(node) ? json_node_get_object(node) : nullptr;
    const auto key = text(value, "key");
    if (key.empty()) return fallback;
    JsonNode *count = member(value, "count");
    if (count != nullptr && !JSON_NODE_HOLDS_NULL(count)) {
        return diskit_count(key.c_str(), static_cast<std::uint64_t>(json_node_get_int(count)));
    }
    DiskitMessageArguments arguments;
    for (const bool nested : {false, true}) {
        JsonNode *values = member(value, nested ? "messages" : "arguments");
        if (values == nullptr || !JSON_NODE_HOLDS_OBJECT(values)) continue;
        JsonObject *members = json_node_get_object(values);
        for (auto &[name, argument] : members->members) {
            // A nested message replaces the argument of the same name.
            arguments[name] = nested ? message(&argument, "", depth + 1) : text(members, name.c_str());
        }
    }
    return F_(key.c_str(), arguments);
}
}

std::string diskit_message(JsonNode *node, const std::string &fallback)
{
    return message(node, fallback, 0);
}

std::string diskit_integer(std::uint64_t value)
{
    // std::to_string never groups; g_format_size's long format groups by the
    // same LC_NUMERIC conventions.
    const std::string digits = std::to_string(value);
    const std::lconv *conventions = std::localeconv();
    const std::string separator = conventions->thousands_sep;
    std::string grouped;
    std::size_t end = digits.size();
    std::size_t size = 0;
    for (const char *rule = conventions->grouping; !separator.empty();) {
        if (*rule != '\0') {
            if (*rule == CHAR_MAX) break; // No further grouping.
            size = static_cast<unsigned char>(*rule++);
        } // The end of the rules repeats the last size.
        if (size == 0 || end <= size) break;
        end -= size;
        grouped = separator + digits.substr(end, size) + grouped;
    }
    return digits.substr(0, end) + grouped;
}

const char *diskit_item_kind(const std::string &kind)
{
    for (const char *value : {"file", "directory", "package", "link", "other", "aggregate", "fileTypeGroup"}) {
        if (kind == value) return T_(("item.kind." + kind).c_str());
    }
    return T_("item.kind.other");
}

const char *diskit_item_status(const std::string &status)
{
    for (const char *value : {"succeeded", "failed", "partial", "skipped", "cancelled"}) {
        if (status == value) return T_(("item.status." + status).c_str());
    }
    return "";
}

std::string diskit_file_type(const std::string &type)
{
    // Canonical extensions are identifiers; translate only the sentinel labels.
    if (type == "no type") return T_("file-type.no-extension");
    return type;
}
