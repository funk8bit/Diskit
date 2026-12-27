#pragma once

#include <cstdint>
#include <initializer_list>
#include <map>
#include <string>
#include <utility>

struct JsonNode;

// Only stable catalog keys belong in native code. English fallback data and
// gettext catalogs are generated from the same catalog Xcode compiles.
void diskit_init_localization();
const char *T_(const char *key);
const char *N_(const char *key, std::uint64_t count);
using DiskitMessageArguments = std::map<std::string, std::string>;
// A value of user text, `{name}` (a file, folder or volume name), `{path}`,
// `{root}` (a volume's root path) or `{type}` (a file type, an extension), or of
// a size (`{bytes}`, `{size}`, `{used}`, `{free}`, `{total}`, `{matching}`,
// `{accounted}`, `{unfinished}`, `{unaccounted}`; `{total}` is a count in
// gathered.processing, which isolation leaves as it reads), is isolated, as
// diskit_isolate gives it, from the text the catalog joins it with.
// A result that begins with such a value whose direction differs from the
// interface's is led by the interface's direction mark, so it lays out in the
// interface's direction.
std::string F_(const char *key, const DiskitMessageArguments &arguments);
// `text` led by the interface's direction mark as F_'s result is, for a catalog
// text formatted with printf whose sizes the caller isolated.
std::string diskit_lead_direction(std::string text);
// `name` between Unicode first-strong isolates (U+2068 ... U+2069), so a name
// holding right-to-left text stays one run beside the text it is joined with;
// empty stays empty.
std::string diskit_isolate(const std::string &name);
std::string diskit_count(const char *key, std::uint64_t count);
// A bridge ProductMessage (key, arguments, count, nested messages) in the UI
// language, or `fallback` when `message` is not one.
std::string diskit_message(JsonNode *message, const std::string &fallback = {});
// `value` with the digit grouping of the C library's numeric locale.
std::string diskit_integer(std::uint64_t value);
const char *diskit_item_kind(const std::string &kind);
const char *diskit_item_status(const std::string &status);
std::string diskit_file_type(const std::string &type);
