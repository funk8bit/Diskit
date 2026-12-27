#pragma once

#include <cstdint>
#include <initializer_list>
#include <string>
#include <string_view>
#include <utility>
#include <variant>

#include "SnapshotJson.h"

// Product text from the shared catalog (src/localization/Localizable.xcstrings),
// compiled into the app's PRI by src/tools/localization-winui.py. Keys are the
// catalog's stable semantic IDs; only the values are translated. File names,
// paths, extensions and operating-system error text are never looked up.
namespace ps
{
    // Selects the UI language before any text is read: an explicit BCP-47 tag,
    // or the user's preferred Windows display languages when empty.
    void Initialize(std::wstring const& languageOverride);
    // The first requested UI language, and whether it reads right to left.
    std::wstring const& Language();
    bool RightToLeft();
    // The explicit `--language` tag, or empty.
    std::wstring const& LanguageOverride();

    // Numbers as the person's regional format writes them: digit
    // grouping, the decimal separator and the digits of the `--language` tag
    // when given, otherwise of the user's Windows regional format.
    std::wstring FormatInteger(uint64_t value);
    std::wstring FormatDecimal(double value, int precision);

    // A plain catalog value.
    std::wstring Text(std::string_view key);
    // A command label: GTK mnemonic underscores are removed (`__` keeps one).
    std::wstring Action(std::string_view key);

    using Named = std::initializer_list<std::pair<std::wstring_view, std::wstring>>;
    // `{name}` placeholders, substituted once; translators may reorder them.
    // Values of the user-text placeholders `{name}`, `{path}`, `{root}`,
    // `{type}`, `{types}`, `{label}` and `{drive}`, and of the size
    // placeholders `{bytes}`, `{size}`, `{used}`, `{free}`, `{total}`,
    // `{matching}`, `{accounted}`, `{unfinished}` and `{unaccounted}` and the
    // counts `{items}`, `{issues}` and `{count}`, are set apart as an
    // embedding between direction marks of the template's direction (an
    // isolate's effect, which WinUI does not lay out), here, in CountFormat,
    // in Message and in Substitute.
    std::wstring Format(std::string_view key, Named arguments);

    using Argument = std::variant<std::wstring, uint64_t, double>;
    // printf-style values (`%s`, `%llu`, `%zu`, `%.1f`, positional `%n$s`).
    std::wstring Printf(std::string_view key, std::initializer_list<Argument> arguments);

    // A plural entry: the form follows the plural rule of the language whose
    // text was resolved; `%llu` is the count.
    std::wstring Count(std::string_view key, uint64_t count);
    std::wstring CountFormat(std::string_view key, uint64_t count, Named arguments);

    // A bridge ProductMessage {key, arguments, count?, messages?}; an absent or
    // unknown message returns the fallback.
    std::wstring Message(diskit::json::Value const& message, std::wstring_view fallback = {});
    // The same, for bridge replies parsed with Windows.Data.Json.
    std::wstring Message(winrt::Windows::Data::Json::IJsonValue const& message, std::wstring_view fallback = {});

    // The label of a bridge item kind (`file`, `directory`, `aggregate`, …);
    // an unknown kind is shown as given.
    std::wstring Kind(std::wstring_view kind);
    // The label of a canonical file type key: the key itself, except the
    // shared key for files without an extension.
    std::wstring FileType(std::wstring_view type);
    // The label of a bridge issue category (`permissionDenied`, …).
    std::wstring IssueCategory(std::wstring_view category);

    // Substitutes `{name}` values in already resolved text (one pass).
    std::wstring Substitute(std::wstring_view text, Named arguments);
}
