#include "pch.h"
#include "ProductStrings.h"

#include <winrt/Microsoft.Windows.ApplicationModel.Resources.h>

#include <cmath>
#include <mutex>
#include <optional>
#include <unordered_map>

#include "ProductStringsRules.g.h"

using namespace winrt;
using namespace winrt::Microsoft::Windows::ApplicationModel::Resources;

namespace
{
    struct Resolved
    {
        std::wstring value;
        std::wstring language;
    };

    struct State
    {
        ResourceManager manager{ nullptr };
        ResourceMap map{ nullptr };
        ResourceContext context{ nullptr };
        std::wstring language{ L"en-US" };
        std::wstring languageOverride;
        bool rightToLeft{ false };
        std::mutex lock;
        std::unordered_map<std::wstring, std::optional<Resolved>> cache;
    };

    State& Current()
    {
        static State state;
        return state;
    }

    // src/tools/localization-winui.py: `.` becomes `_`; plural forms add `__<category>`.
    // One name per thread, refilled by each lookup, which reads it before the next.
    std::wstring const& ResourceName(std::string_view key, std::wstring_view category = {})
    {
        thread_local std::wstring name;
        name.clear();
        for (char c : key) name.push_back(c == '.' ? L'_' : static_cast<wchar_t>(static_cast<unsigned char>(c)));
        if (!category.empty())
        {
            name += L"__";
            name += category;
        }
        return name;
    }

    std::wstring Widen(std::string_view key)
    {
        std::wstring result;
        for (char c : key) result.push_back(static_cast<wchar_t>(static_cast<unsigned char>(c)));
        return result;
    }

    // The cached entry, or null when the catalog has none. Entries stay put
    // until Initialize, which runs before any text is read, empties the cache.
    Resolved const* Resolve(std::wstring const& name)
    {
        auto& state = Current();
        std::lock_guard guard(state.lock);
        auto found = state.cache.find(name);
        if (found != state.cache.end()) return found->second ? &*found->second : nullptr;
        std::optional<Resolved> result;
        if (state.map)
        {
            if (auto candidate = state.map.TryGetValue(name, state.context))
            {
                Resolved resolved{ std::wstring(candidate.ValueAsString()), L"en-US" };
                if (auto language = candidate.QualifierValues().TryLookup(L"Language"))
                {
                    resolved.language = std::wstring(*language);
                }
                result = std::move(resolved);
            }
        }
        found = state.cache.emplace(name, std::move(result)).first;
        return found->second ? &*found->second : nullptr;
    }

    std::wstring Missing(std::string_view key)
    {
        auto text = L"Missing product string: " + Widen(key) + L"\n";
        OutputDebugStringW(text.c_str());
        return Widen(key);
    }

    bool SameLanguage(std::wstring_view left, std::wstring_view right)
    {
        return left.size() == right.size() &&
            CompareStringOrdinal(left.data(), static_cast<int>(left.size()),
                right.data(), static_cast<int>(right.size()), TRUE) == CSTR_EQUAL;
    }

    // The tag's own rule, then its language's; English for a language without one.
    diskit::strings::generated::PluralRule const& RuleFor(std::wstring_view language)
    {
        using diskit::strings::generated::pluralRules;
        auto find = [](std::wstring_view tag) -> diskit::strings::generated::PluralRule const* {
            for (auto const& rule : pluralRules)
            {
                if (SameLanguage(rule.language, tag)) return &rule;
            }
            return nullptr;
        };
        if (auto rule = find(language)) return *rule;
        if (auto dash = language.find(L'-'); dash != std::wstring_view::npos)
        {
            if (auto rule = find(language.substr(0, dash))) return *rule;
        }
        return *find(L"en");
    }

    std::wstring_view Category(diskit::strings::generated::PluralRule const& rule, uint64_t count)
    {
        auto index = rule.select(count);
        return index < rule.count ? rule.categories[index] : rule.categories[rule.count - 1];
    }

    std::wstring ReplaceCount(std::wstring text, uint64_t count)
    {
        static constexpr std::wstring_view token = L"%llu";
        auto digits = ps::FormatInteger(count);
        for (size_t at = text.find(token); at != std::wstring::npos; at = text.find(token, at + digits.size()))
        {
            text.replace(at, token.size(), digits);
        }
        return text;
    }

    std::optional<std::wstring> PluralForm(std::string_view key, uint64_t count)
    {
        auto const& requested = RuleFor(ps::Language());
        if (auto form = Resolve(ResourceName(key, Category(requested, count))))
        {
            // A form found for another language (the English fallback) follows
            // that language's rule instead.
            auto const& resolved = RuleFor(form->language);
            if (&resolved == &requested) return form->value;
            if (auto fallback = Resolve(ResourceName(key, Category(resolved, count)))) return fallback->value;
        }
        auto other = Resolve(ResourceName(key, L"other"));
        if (!other) return std::nullopt;
        auto const& resolved = RuleFor(other->language);
        if (auto form = Resolve(ResourceName(key, Category(resolved, count)))) return form->value;
        return other->value;
    }

    std::wstring FormatNumber(double value, int precision)
    {
        return ps::FormatDecimal(value, precision);
    }

    // `invariant` is "[-]digits[.digits]" (the C locale's form); the result
    // follows the number locale's grouping, separators, negative order
    // and digits: its native ones where its digit
    // substitution is "native", or "context" under a right-to-left interface.
    // XAML substitutes a number's digits by the text before it, part of a
    // number at a time, and DirectWrite labels get none, so the app writes
    // them itself. An unknown locale or a non-finite value keeps the invariant
    // text.
    // simplified: a right-to-left interface over a regional format that
    // substitutes no digits still leaves them to XAML; a Language of that
    // format on the window would stop it.
    std::wstring LocalizedNumber(wchar_t const* invariant, UINT fractionDigits)
    {
        auto const& requested = ps::LanguageOverride();
        LPCWSTR locale = requested.empty() ? LOCALE_NAME_USER_DEFAULT : requested.c_str();
        wchar_t decimal[8]{};
        wchar_t thousand[8]{};
        wchar_t grouping[16]{};
        wchar_t digits[11]{};
        DWORD leadingZero = 1;
        DWORD negativeOrder = 1;
        DWORD substitution = 1;
        constexpr int numberSize = sizeof(DWORD) / sizeof(wchar_t);
        if (!GetLocaleInfoEx(locale, LOCALE_SDECIMAL, decimal, 8) ||
            !GetLocaleInfoEx(locale, LOCALE_STHOUSAND, thousand, 8) ||
            !GetLocaleInfoEx(locale, LOCALE_SGROUPING, grouping, 16) ||
            !GetLocaleInfoEx(locale, LOCALE_SNATIVEDIGITS, digits, 11) ||
            !GetLocaleInfoEx(locale, LOCALE_IDIGITSUBSTITUTION | LOCALE_RETURN_NUMBER,
                reinterpret_cast<LPWSTR>(&substitution), numberSize) ||
            !GetLocaleInfoEx(locale, LOCALE_ILZERO | LOCALE_RETURN_NUMBER,
                reinterpret_cast<LPWSTR>(&leadingZero), numberSize) ||
            !GetLocaleInfoEx(locale, LOCALE_INEGNUMBER | LOCALE_RETURN_NUMBER,
                reinterpret_cast<LPWSTR>(&negativeOrder), numberSize))
        {
            return invariant;
        }
        // LOCALE_SGROUPING "3;0" repeats groups of 3 (NUMBERFMT 3), "3;2;0" is
        // 3 then 2 repeating (32), and "3" groups once (30).
        std::wstring pattern = grouping;
        bool repeats = pattern.size() >= 2 && pattern.ends_with(L";0");
        if (repeats) pattern.resize(pattern.size() - 2);
        UINT group = 0;
        for (wchar_t character : pattern)
        {
            if (character >= L'0' && character <= L'9') group = group * 10 + (character - L'0');
        }
        if (!repeats && group != 0) group *= 10;
        NUMBERFMTW format{ fractionDigits, leadingZero, group, decimal, thousand, negativeOrder };
        wchar_t buffer[128]{};
        if (GetNumberFormatEx(locale, 0, invariant, &format, buffer, 128) == 0) return invariant;
        // 0 is context, 1 none, 2 native.
        if (substitution == 2 || (substitution == 0 && Current().rightToLeft))
        {
            for (wchar_t& character : buffer)
            {
                if (character >= L'0' && character <= L'9') character = digits[character - L'0'];
            }
        }
        return buffer;
    }

    // A placeholder value as substituted: user text (an item or volume name, a
    // path or root, a file type, a volume's label or drive) set apart, so
    // right-to-left text in it stays one run in its place and cannot reorder
    // the text around it; a size too, whose
    // number would otherwise take the direction of right-to-left text around
    // it and read after its unit (as on GTK), and the
    // counts beside a size in the status line and a file type row, whose
    // number would otherwise take the direction of the size's marks
    // (`count`); an empty value stays empty. The
    // other clients use first-strong isolates (U+2068 … U+2069),
    // but WinUI text and DirectWrite layouts ignore them, so the value is an
    // embedding in its first strong character's direction (LRE or RLE … PDF,
    // as an isolate takes it) between marks of the direction of the template
    // `text` it goes into (LRM or RLM), which keep the text around it from
    // joining it. The template's direction is its first strong character's
    // outside its placeholders, or the interface's when it has none: English
    // text in a right-to-left interface (he-IL, which the catalog lacks) takes
    // left-to-right marks, or a number after the value would take
    // right-to-left context and leave its words.
    // simplified: the first strong character is the first that
    // GetStringTypeW calls left-to-right or right-to-left, nested values
    // included; a template whose first strong character is not its
    // language's (a Latin acronym opening Arabic text) takes that character's
    // direction, and a value in a paragraph of the other direction still
    // stays one run. Upgrade path: isolates, once WinUI lays them out.
    std::wstring Placed(std::wstring_view placeholder, std::wstring const& value, std::wstring_view text)
    {
        static constexpr std::wstring_view isolated[] = {
            L"name", L"path", L"root", L"type", L"types", L"label", L"drive",
            L"bytes", L"size", L"used", L"free", L"total", L"matching", L"accounted", L"unfinished", L"unaccounted",
            L"items", L"issues", L"count" };
        if (value.empty() || std::find(std::begin(isolated), std::end(isolated), placeholder) == std::end(isolated))
        {
            return value;
        }
        // Whether the first strong character of `source` outside its
        // `{placeholder}` names (when `skip`) is right-to-left, or `fallback`.
        auto firstRightToLeft = [](std::wstring_view source, bool skip, bool fallback) {
            for (size_t at = 0; at < source.size(); ++at)
            {
                if (skip && source[at] == L'{')
                {
                    if (auto close = source.find(L'}', at + 1); close != std::wstring_view::npos)
                    {
                        at = close;
                        continue;
                    }
                }
                WORD type = 0;
                if (!GetStringTypeW(CT_CTYPE2, &source[at], 1, &type)) continue;
                if (type == C2_LEFTTORIGHT || type == C2_RIGHTTOLEFT) return type == C2_RIGHTTOLEFT;
            }
            return fallback;
        };
        bool rightToLeft = firstRightToLeft(value, false, false);
        std::wstring mark(1, firstRightToLeft(text, true, Current().rightToLeft) ? L'\x200F' : L'\x200E');
        return mark + (rightToLeft ? L'\x202B' : L'\x202A') + value + L'\x202C' + mark;
    }

    std::wstring Render(diskit::json::Value const& message, std::wstring_view fallback, int depth)
    {
        if (!message.IsObject() || depth > 8) return std::wstring(fallback);
        auto keyText = message["key"].String();
        std::string key;
        for (wchar_t c : keyText)
        {
            if (c > 0x7F) return std::wstring(fallback);
            key.push_back(static_cast<char>(c));
        }
        std::optional<std::wstring> text;
        bool counted = message["count"].IsNumber();
        // UINT64_MAX is not a double, so it marks a count that is not a whole
        // UInt64 (ProductMessage.count); such a message is not valid.
        uint64_t count = message["count"].Integer<uint64_t>(UINT64_MAX);
        if (counted && count == UINT64_MAX) return std::wstring(fallback);
        text = counted ? PluralForm(key, count) : std::nullopt;
        if (!text)
        {
            if (auto value = Resolve(ResourceName(key))) text = value->value;
        }
        if (!text) return std::wstring(fallback);
        // The count goes into the template only; argument text is inserted
        // once below and never scanned for `%llu` (ProductMessage.swift).
        if (counted) text = ReplaceCount(std::move(*text), count);

        std::vector<std::pair<std::wstring, std::wstring>> values;
        auto arguments = message["arguments"];
        auto nested = message["messages"];
        // Object members are keys and values in order.
        auto members = [](diskit::json::Value const& object, auto&& visit) {
            for (uint32_t index = 0; index < object.Size() && object.IsObject(); ++index)
            {
                visit(object.KeyAt(index).String(), object.ValueAt(index));
            }
        };
        members(arguments, [&](std::wstring name, diskit::json::Value const& value) {
            values.emplace_back(std::move(name), value.String());
        });
        members(nested, [&](std::wstring name, diskit::json::Value const& value) {
            auto rendered = Render(value, {}, depth + 1);
            auto existing = std::find_if(values.begin(), values.end(), [&](auto const& pair) { return pair.first == name; });
            if (existing != values.end()) existing->second = std::move(rendered);
            else values.emplace_back(std::move(name), std::move(rendered));
        });
        std::wstring result;
        std::wstring_view source = *text;
        for (size_t at = 0; at < source.size();)
        {
            if (source[at] == L'{')
            {
                auto close = source.find(L'}', at + 1);
                if (close != std::wstring_view::npos)
                {
                    auto name = source.substr(at + 1, close - at - 1);
                    auto match = std::find_if(values.begin(), values.end(), [&](auto const& pair) { return pair.first == name; });
                    if (match != values.end())
                    {
                        result += Placed(name, match->second, source);
                        at = close + 1;
                        continue;
                    }
                }
            }
            result.push_back(source[at++]);
        }
        return result;
    }
}

namespace ps
{
    void Initialize(std::wstring const& languageOverride)
    {
        auto& state = Current();
        std::lock_guard guard(state.lock);
        state.cache.clear();
        state.languageOverride = languageOverride;
        try
        {
            state.manager = ResourceManager();
            state.map = state.manager.MainResourceMap().GetSubtree(L"Resources");
            state.context = state.manager.CreateResourceContext();
            if (!languageOverride.empty())
            {
                state.context.QualifierValues().Insert(L"Language", languageOverride);
            }
            std::wstring languages;
            if (auto value = state.context.QualifierValues().TryLookup(L"Language")) languages = std::wstring(*value);
            auto first = languages.substr(0, languages.find(L';'));
            if (!first.empty()) state.language = first;
        }
        catch (hresult_error const& error)
        {
            auto text = L"Product strings unavailable: " + std::wstring(error.message()) + L"\n";
            OutputDebugStringW(text.c_str());
            state.map = nullptr;
        }
        DWORD layout = 0;
        state.rightToLeft = GetLocaleInfoEx(state.language.c_str(), LOCALE_IREADINGLAYOUT | LOCALE_RETURN_NUMBER,
            reinterpret_cast<LPWSTR>(&layout), sizeof(layout) / sizeof(wchar_t)) != 0 && layout == 1;
    }

    std::wstring const& Language()
    {
        return Current().language;
    }

    bool RightToLeft()
    {
        return Current().rightToLeft;
    }

    std::wstring const& LanguageOverride()
    {
        return Current().languageOverride;
    }

    std::wstring FormatInteger(uint64_t value)
    {
        // The invariant digits stay on the stack; only the result is allocated.
        wchar_t invariant[24]{};
        swprintf_s(invariant, L"%llu", static_cast<unsigned long long>(value));
        return LocalizedNumber(invariant, 0);
    }

    std::wstring FormatDecimal(double value, int precision)
    {
        if (!std::isfinite(value)) return std::to_wstring(value);
        wchar_t invariant[64]{};
        swprintf_s(invariant, L"%.*f", precision, value);
        return LocalizedNumber(invariant, static_cast<UINT>(precision < 0 ? 0 : precision));
    }

    std::wstring Text(std::string_view key)
    {
        if (auto value = Resolve(ResourceName(key))) return value->value;
        return Missing(key);
    }

    std::wstring Action(std::string_view key)
    {
        auto text = Text(key);
        std::wstring result;
        result.reserve(text.size());
        for (size_t at = 0; at < text.size(); ++at)
        {
            if (text[at] == L'_' && at + 1 < text.size())
            {
                ++at;
            }
            result.push_back(text[at]);
        }
        return result;
    }

    std::wstring Substitute(std::wstring_view text, Named arguments)
    {
        std::wstring result;
        result.reserve(text.size());
        for (size_t at = 0; at < text.size();)
        {
            if (text[at] == L'{')
            {
                auto close = text.find(L'}', at + 1);
                if (close != std::wstring_view::npos)
                {
                    auto name = text.substr(at + 1, close - at - 1);
                    auto match = std::find_if(arguments.begin(), arguments.end(),
                        [&](auto const& pair) { return pair.first == name; });
                    if (match != arguments.end())
                    {
                        result += Placed(name, match->second, text);
                        at = close + 1;
                        continue;
                    }
                }
            }
            result.push_back(text[at++]);
        }
        return result;
    }

    std::wstring Format(std::string_view key, Named arguments)
    {
        return Substitute(Text(key), arguments);
    }

    std::wstring Printf(std::string_view key, std::initializer_list<Argument> arguments)
    {
        auto text = Text(key);
        std::wstring result;
        size_t sequential = 0;
        for (size_t at = 0; at < text.size();)
        {
            if (text[at] != L'%')
            {
                result.push_back(text[at++]);
                continue;
            }
            if (at + 1 < text.size() && text[at + 1] == L'%')
            {
                result.push_back(L'%');
                at += 2;
                continue;
            }
            // %[n$][.p](llu|lld|zu|s|f|d|u); anything else stays literal text.
            size_t cursor = at + 1;
            size_t position = 0;
            size_t digits = cursor;
            while (digits < text.size() && iswdigit(text[digits])) ++digits;
            if (digits > cursor && digits < text.size() && text[digits] == L'$')
            {
                position = std::stoul(text.substr(cursor, digits - cursor));
                cursor = digits + 1;
            }
            int precision = -1;
            if (cursor < text.size() && text[cursor] == L'.')
            {
                size_t end = cursor + 1;
                while (end < text.size() && iswdigit(text[end])) ++end;
                if (end == cursor + 1) { result.push_back(text[at++]); continue; }
                precision = std::stoi(text.substr(cursor + 1, end - cursor - 1));
                cursor = end;
            }
            static constexpr std::wstring_view kinds[] = { L"llu", L"lld", L"zu", L"s", L"f", L"d", L"u" };
            std::wstring_view kind;
            for (auto candidate : kinds)
            {
                if (std::wstring_view(text).substr(cursor, candidate.size()) == candidate) { kind = candidate; break; }
            }
            if (kind.empty()) { result.push_back(text[at++]); continue; }
            size_t index = position ? position - 1 : sequential++;
            if (index < arguments.size())
            {
                auto const& argument = *(arguments.begin() + index);
                if (auto value = std::get_if<std::wstring>(&argument)) result += *value;
                else if (auto number = std::get_if<uint64_t>(&argument)) result += FormatInteger(*number);
                else result += FormatNumber(std::get<double>(argument), precision < 0 ? 6 : precision);
            }
            at = cursor + kind.size();
        }
        return result;
    }

    std::wstring Count(std::string_view key, uint64_t count)
    {
        if (auto form = PluralForm(key, count)) return ReplaceCount(std::move(*form), count);
        return Missing(key);
    }

    std::wstring CountFormat(std::string_view key, uint64_t count, Named arguments)
    {
        if (auto form = PluralForm(key, count)) return Substitute(ReplaceCount(std::move(*form), count), arguments);
        return Missing(key);
    }

    std::wstring Kind(std::wstring_view kind)
    {
        static constexpr std::pair<std::wstring_view, std::string_view> kinds[] = {
            { L"aggregate", "item.kind.aggregate" }, { L"directory", "item.kind.directory" },
            { L"file", "item.kind.file" }, { L"fileTypeGroup", "item.kind.fileTypeGroup" },
            { L"link", "item.kind.link" }, { L"other", "item.kind.other" },
            { L"package", "item.kind.package" },
        };
        for (auto const& [name, key] : kinds)
        {
            if (name == kind) return Text(key);
        }
        return std::wstring(kind);
    }

    std::wstring FileType(std::wstring_view type)
    {
        return type.empty() || type == L"no type" ? Text("file-type.no-extension") : std::wstring(type);
    }

    std::wstring IssueCategory(std::wstring_view category)
    {
        static constexpr std::pair<std::wstring_view, std::string_view> categories[] = {
            { L"permissionDenied", "issue.permission-denied" },
            { L"vanishedOrReplaced", "issue.changed" },
            { L"unsupportedMetadata", "issue.metadata" },
            { L"mountBoundary", "issue.mount-boundary" },
            { L"externalSymbolicLink", "issue.external-link" },
            { L"cycleOrReference", "issue.repeated-reference" },
            { L"providerSizeOmitted", "issue.provider-size" },
            { L"materializationRequired", "issue.not-materialized" },
            { L"arithmeticOverflow", "issue.size-overflow" },
            { L"unexpectedTraversalFailure", "issue.traversal" },
            { L"recoverableIO", "issue.filesystem-operation" },
            { L"connectionLost", "issue.connection-lost" },
        };
        for (auto const& [name, key] : categories)
        {
            if (name == category) return Text(key);
        }
        return Text("issue.other");
    }

    std::wstring Message(diskit::json::Value const& message, std::wstring_view fallback)
    {
        return Render(message, fallback, 0);
    }

    std::wstring Message(winrt::Windows::Data::Json::IJsonValue const& message, std::wstring_view fallback)
    {
        if (!message || message.ValueType() != winrt::Windows::Data::Json::JsonValueType::Object)
        {
            return std::wstring(fallback);
        }
        auto text = to_string(message.Stringify());
        auto document = diskit::json::Document::Parse(std::move(text));
        return document ? Render(document->Root(), fallback, 0) : std::wstring(fallback);
    }
}
