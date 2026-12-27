#!/usr/bin/env python3
"""Compile the shared Xcode catalog for gettext; no third-party build dependency.

Only semantic keys are exported for Linux. A source-text key, which Xcode
extracts from an inline SwiftUI literal, fails the macOS source check. Unknown
structures or unsafe formats fail closed.
"""
import argparse
import bisect
import json
from pathlib import Path
import re
import struct
import shutil
import unicodedata

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "localization/Localizable.xcstrings"
SEMANTIC = re.compile(r"[a-z][a-z0-9-]*(?:\.[A-Za-z0-9-]+)+\Z")
# The one placeholder grammar: what KDE Strings::format and WinUI ps::Printf
# both expand, plus %zu (GTK-only keys; WinUI expands it too). No flags or
# width. Counts stay sequential: WinUI ReplaceCount expands only a literal
# %llu.
PRINTF = re.compile(r"%(?:%|llu|zu|(?:([1-9]\d*)\$)?(s|\.1f))")
NAMED = re.compile(r"\{([a-z][a-zA-Z0-9]*)\}")
# English whose every percent sign precedes whitespace or the end, such as
# "% of Parent", is shown as text by every client and is never a template.
# simplified: derived from the English text, not the native lookups; a client
# that formatted such an entry would go unnoticed. Upgrade: mark text-only
# entries in the catalog.
LITERAL = re.compile(r"(?:[^%]|%(?=\s|\Z))*\Z")
CONTROL = re.compile(r"[\x00-\x09\x0b-\x1f\x7f-\x9f]")


def signature(value, literal=False):
    """Validate printf ABI as well as named parameters, allowing reordering.

    Literal text may hold any percent sign that forms no placeholder."""
    arguments = {}
    position = 1
    cursor = 0
    positional = set()
    while cursor < len(value):
        if value[cursor] != "%":
            cursor += 1
            continue
        match = PRINTF.match(value, cursor)
        if match and literal:
            raise ValueError(f"Placeholder in text-only entry near {value[cursor:]!r}")
        if not match:
            if literal or NAMED.search(value) and (cursor + 1 == len(value) or value[cursor + 1].isspace()):
                cursor += 1
                continue
            raise ValueError(f"Unsupported format near {value[cursor:]!r}; "
                             "use %%, %llu, %zu, %s, %.1f, %n$s or %n$.1f")
        cursor = match.end()
        explicit, kind = match.groups()
        if match.group() == "%%":
            continue
        positional.add(explicit is not None)
        index = int(explicit) if explicit else position
        position += 1
        token = kind or match.group()[1:]
        if index in arguments and arguments[index] != token:
            raise ValueError("Conflicting argument types")
        arguments[index] = token
    if len(positional) > 1:
        raise ValueError("Mixed positional and sequential printf arguments")
    if arguments and sorted(arguments) != list(range(1, max(arguments) + 1)):
        raise ValueError("Noncontiguous printf arguments")
    return arguments, set(NAMED.findall(value))


def forms(localization):
    if set(localization) == {"stringUnit"}:
        return {"other": localization["stringUnit"]["value"]}
    if set(localization) == {"variations"} and set(localization["variations"]) == {"plural"}:
        return {key: item["stringUnit"]["value"]
                for key, item in localization["variations"]["plural"].items()}
    raise ValueError("Unsupported localization structure (use stringUnit or plural variations)")


def reviewed(localization):
    units = ([localization["stringUnit"]] if "stringUnit" in localization else
             [value["stringUnit"] for value in localization["variations"]["plural"].values()])
    return all(unit.get("state") == "translated" for unit in units)


def load_catalog(path=CATALOG):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"Duplicate catalog key: {key}")
            result[key] = value
        return result
    catalog = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    if catalog["sourceLanguage"] != "en":
        raise ValueError("The source language must remain en")
    def checked(key, locale, text, literal):
        if not text:
            raise ValueError(f"Empty product string: {key}/{locale}")
        # Generated Swift, .resw and .ts cannot all encode other controls.
        if control := CONTROL.search(text):
            raise ValueError(f"Control character U+{ord(control.group()):04X} in {key}/{locale}; only newline is allowed")
        try:
            return signature(text, literal)
        except ValueError as error:
            raise ValueError(f"{error}: {key}/{locale}") from None
    entries = {key: value for key, value in catalog["strings"].items() if SEMANTIC.fullmatch(key)}
    for key, entry in entries.items():
        english = forms(entry["localizations"]["en"])
        if "other" not in english:
            raise ValueError(f"Missing English fallback: {key}")
        literal = all("%" in text and LITERAL.match(text) for text in english.values())
        expected = checked(key, "en", english["other"], literal)
        for locale, value in entry["localizations"].items():
            for text in forms(value).values():
                if checked(key, locale, text, literal) != expected:
                    raise ValueError(f"Placeholder mismatch: {key}/{locale}")
    return entries


# The variant that readers elsewhere get, for a language with several and no plain entry.
DEFAULT_VARIANTS = {"pt": "pt-PT", "zh": "zh-CN"}
# Regions that read another variant than the default: Traditional Chinese.
VARIANT_REGIONS = {"zh-TW": ["zh-HK", "zh-MO"]}


def linux_locales(locale, entries):
    """The names gettext, Qt and desktop entries look `locale` up by. They try a reader's
    region, then the plain language, never another region: `de_DE` would leave Austria
    in English, while `de` serves both. So one variant of each language gets the plain name."""
    language = locale.split("-")[0]
    variants = {name for entry in entries.values() for name in entry["localizations"]
                if name.split("-")[0] == language}
    if language not in variants:
        default = locale if len(variants) == 1 else DEFAULT_VARIANTS.get(language)
        if default not in variants:
            raise ValueError(f"Several variants of {language} ({', '.join(sorted(variants))}): "
                             "name the default one in DEFAULT_VARIANTS in localization.py")
        if locale == default:
            return [language]
    # Xcode uses hyphens; Linux names use underscores.
    regions = [region for region in VARIANT_REGIONS.get(locale, []) if region not in variants]
    return [name.replace("-", "_") for name in [locale, *regions]]


def write_mo(path, messages):
    """GNU MO revision 0, UTF-8. Also consumed by Python gettext in tests."""
    pairs = sorted((key.encode(), value.encode()) for key, value in messages.items())
    count = len(pairs)
    offset = 28 + 16 * count
    originals = b""
    translations = b""
    original_table = []
    translation_table = []
    for key, _ in pairs:
        original_table.append((len(key), offset + len(originals)))
        originals += key + b"\0"
    offset += len(originals)
    for _, value in pairs:
        translation_table.append((len(value), offset + len(translations)))
        translations += value + b"\0"
    result = struct.pack("<7I", 0x950412DE, 0, count, 28, 28 + count * 8, 0, 0)
    result += b"".join(struct.pack("<2I", *row) for row in original_table + translation_table)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(result + originals + translations)


def compile_catalog(catalog_path, output, rules_path):
    entries = load_catalog(catalog_path)
    rules = json.loads(rules_path.read_text(encoding="utf-8"))
    output.mkdir(parents=True, exist_ok=True)
    # Only generated products live here; removed languages must not survive a
    # later build/install through stale MO files.
    if (output / "locale").exists():
        shutil.rmtree(output / "locale")
    rows = []
    pot = ['msgid ""\nmsgstr ""\n"Content-Type: text/plain; charset=UTF-8\\n"\n']
    quote = lambda value: json.dumps(value, ensure_ascii=False)
    for key, entry in sorted(entries.items()):
        english = forms(entry["localizations"]["en"])
        singular = english.get("one", english["other"])
        plural = english["other"] if "one" in english else ""
        rows.append("    {" + ", ".join(map(quote, [key, singular, plural])) + "},")
        comment = entry.get("comment", key).replace("\n", "\n#. ")
        stanza = f"#. {comment}\nmsgctxt {quote(key)}\nmsgid {quote(singular)}\n"
        stanza += (f"msgid_plural {quote(plural)}\nmsgstr[0] \"\"\nmsgstr[1] \"\"\n" if plural else 'msgstr ""\n')
        pot.append(stanza)
    (output / "ProductStringsData.h").write_text(
        "// Generated from src/localization/Localizable.xcstrings. Do not edit.\n"
        "struct DiskitStringEntry { const char *key; const char *singular; const char *plural; };\n"
        "static constexpr DiskitStringEntry diskitStrings[] = {\n" + "\n".join(rows) + "\n};\n",
        encoding="utf-8")
    (output / "diskit.pot").write_text("\n".join(pot), encoding="utf-8")
    locales = sorted({locale for entry in entries.values() for locale in entry["localizations"]} - {"en"})
    for locale in locales:
        if not re.fullmatch(r"[A-Za-z0-9_-]+", locale):
            raise ValueError(f"Invalid locale identifier: {locale}")
        rule = rules.get(locale, rules.get(locale.split("-")[0]))
        # New languages must supply their gettext/CLDR category ordering.
        if rule is None:
            raise ValueError(f"Add plural rules for {locale} to {rules_path}")
        messages = {"": f"Content-Type: text/plain; charset=UTF-8\nLanguage: {locale}\nPlural-Forms: {rule['gettext']}\n"}
        for key, entry in entries.items():
            translated = entry["localizations"].get(locale)
            if entry.get("shouldTranslate") is False or translated is None or not reviewed(translated):
                continue
            english = forms(entry["localizations"]["en"])
            values = forms(translated)
            singular = english.get("one", english["other"])
            original = key + "\x04" + singular
            if "one" in english:
                if not set(rule["categories"]).issubset(values) or set(values) - set(rule["categories"]) - {"other"}:
                    raise ValueError(f"Incomplete plural categories: {key}/{locale}")
                original += "\0" + english["other"]
                translation = "\0".join(values[category] for category in rule["categories"])
            else:
                if set(values) != {"other"}:
                    raise ValueError(f"Unexpected plural translation: {key}/{locale}")
                translation = values["other"]
            messages[original] = translation
        for name in linux_locales(locale, entries):
            write_mo(output / "locale" / name / "LC_MESSAGES/diskit.mo", messages)
    desktop = (ROOT / "DiskitGTKApp/data/io.github.funk8bit.Diskit.desktop.in").read_text(encoding="utf-8")
    for field, key in [("Name", "desktop.name"), ("GenericName", "desktop.generic-name"), ("Comment", "desktop.comment")]:
        lines = []
        for locale, unit in entries[key]["localizations"].items():
            if locale != "en" and (entries[key].get("shouldTranslate") is False or not reviewed(unit)):
                continue
            value = forms(unit)["other"].replace("\\", "\\\\").replace("\n", "\\n")
            for name in linux_locales(locale, entries):
                lines.append(f"{field}{'' if locale == 'en' else '[' + name + ']'}={value}")
        desktop = desktop.replace("@" + key + "@", "\n".join(lines))
    (output / "io.github.funk8bit.Diskit.desktop").write_text(desktop, encoding="utf-8")


GTK_SOURCES = ROOT / "DiskitGTKApp/src"
# GTK, GMenu and Pango calls whose text arguments people read.
GTK_SINK = re.compile(
    r'\b(?:gtk_label_new|gtk_\w*button_new_with_(?:label|mnemonic)|gtk_frame_new|gtk_expander_new\w*|'
    r'gtk_alert_dialog_new|gtk_column_view_column_new|gtk_string_list_(?:new|append|splice)|'
    r'gtk_drop_down_new_from_strings|gtk_accessible_update_(?:property|state|relation)\w*|'
    r'gtk_text_buffer_set_text|gtk_editable_set_text|'
    r'g_menu_(?:append|prepend|insert)\w*|g_menu_item_new\w*|g_menu_item_set_label|pango_layout_set_(?:text|markup)|'
    r'gtk_\w+_set_(?:label|title|text|markup|tooltip_text|tooltip_markup|message|detail|description|'
    r'subtitle|placeholder_text|accept_label|heading|body|buttons))\(')
# Logs and test output never reach people.
GTK_DIAGNOSTIC = re.compile(r'\b(?:g_(?:warning|message|debug|info|critical|error|print|printerr|log|'
                            r'assert\w*)|fprintf|printf|static_assert)\(')
GTK_FORMAT = re.compile(r'\b(?:g_strdup_printf|g_snprintf|g_string_(?:append_)?printf|std::snprintf|snprintf)\(\s*$')
# Calls that join their text arguments.
GTK_JOIN = re.compile(r'\b(?:g_strconcat|g_strjoin|g_string_(?:append|prepend|insert)\w*)\(')
# Not words: identifiers, keys, CSS names, paths, option syntax and escapes (`tree.row.`, `diskit-`, `/`, `,`).
GTK_NOT_TEXT = re.compile(r"[A-Za-z0-9_.:/=#,-]*[_.:/=#,-][A-Za-z0-9_.:/=#,-]*|.*\\.*", re.DOTALL)
# The bridge's English fields (diagnostics only); people read the matching message.
GTK_BRIDGE_TEXT = re.compile(r'\b(?:textMember|text|json_object_get_string_member)\(\s*[^,;()]*(?:\([^;()]*\))?[^,;()]*,'
                             r'\s*"(error|message|fileTypeError)"\s*\)')


def cpp_literals(source):
    """`(skeleton, literals)`: C++ `source` with comments blanked and string and
    character literals masked, keeping offsets, and `(start, end, text)` for each
    string literal, `text` being its decoded contents."""
    skeleton, literals, at = list(source), [], 0
    raw = re.compile(r'(?<![\w])(?:u8|[uUL])?R"([^()\\\s]{0,16})\(')
    quoted = {quote: re.compile(r'%s(?:[^%s\\\n]|\\.)*%s' % ((re.escape(quote),) * 3)) for quote in "\"'"}

    def decode(text):
        """Narrow literal contents as the UTF-8 text they encode (`\\xE2\\x81\\xA8` is U+2068)."""
        result, index = bytearray(), 0
        for escape in re.finditer(r"\\(x[0-9A-Fa-f]+|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|[0-7]{1,3}|.)", text):
            result += text[index:escape.start()].encode("utf-8")
            value, index = escape.group(1), escape.end()
            if value[0] in "uU" and len(value) > 1:
                result += chr(int(value[1:], 16)).encode("utf-8")
            elif value[0] == "x" and len(value) > 1 or value[0] in "01234567":
                result.append(int(value[1:], 16) & 0xFF if value[0] == "x" else int(value, 8) & 0xFF)
            else:
                result += {"n": "\n", "r": "\r", "t": "\t"}.get(value, value).encode("utf-8")
        return (result + text[index:].encode("utf-8")).decode("utf-8", "replace")

    while at < len(source):
        end = at + 1
        if source.startswith("//", at):
            end = source.find("\n", at)
            end = len(source) if end < 0 else end
            skeleton[at:end] = " " * (end - at)
        elif source.startswith("/*", at):
            end = source.find("*/", at + 2)
            end = len(source) if end < 0 else end + 2
            skeleton[at:end] = [character if character == "\n" else " " for character in source[at:end]]
        elif match := raw.match(source, at):
            close = source.find(")" + match.group(1) + '"', match.end())
            if close < 0:
                raise ValueError(f"Unterminated raw string literal at offset {at}")
            end = close + len(match.group(1)) + 2
            literals.append((at, end, source[match.end():close]))
            skeleton[match.end():close] = [character if character == "\n" else "x" for character in source[match.end():close]]
        elif source[at] == "'" and at and source[at - 1].isdigit() and source[at + 1:at + 2].isalnum():
            pass  # A digit separator (1'000).
        elif source[at] in "\"'":
            match = quoted[source[at]].match(source, at)
            if not match:
                raise ValueError(f"Unterminated literal at offset {at}")
            end = match.end()
            if source[at] == '"':
                literals.append((at, end, decode(source[at + 1:end - 1])))
            skeleton[at + 1:end - 1] = "x" * (end - at - 2)
        at = end
    return "".join(skeleton), literals


def cpp_unchecked_lines(source, skeleton, macros=frozenset()):
    """Line indexes compiled only when one of `macros` is defined, or marked as never presented."""
    unchecked, stack, marked = set(), [], False
    for index, (line, original) in enumerate(zip(skeleton.split("\n"), source.split("\n"))):
        if UNCHECKED_BEGIN in original or UNCHECKED_END in original:
            marked = UNCHECKED_BEGIN in original
        directive = re.match(r"\s*#\s*(ifdef|ifndef|if|elif|else|endif)\b(.*)", line)
        if directive:
            kind, condition = directive.groups()
            names = set(re.findall(r"[A-Za-z_]\w*", condition)) - {"defined"}
            diagnostic = (kind == "ifdef" or kind in ("if", "elif") and not re.search(r"&&|!|[<>=]", condition)) \
                and bool(names) and names <= macros
            if kind in ("ifdef", "ifndef", "if"):
                stack.append(diagnostic)
            elif kind in ("elif", "else") and stack:
                stack[-1] = diagnostic
            elif kind == "endif" and stack:
                stack.pop()
            unchecked.add(index)
        elif any(stack) or marked:
            unchecked.add(index)
    return unchecked


def gtk_problems(source):
    """(offset, kind) for each place in GTK frontend code that would show people text
    supplied by code. simplified: lexical; text held in a variable or array before it
    reaches a sink goes unnoticed. Upgrade: a C++ parser such as libclang."""
    skeleton, literals = cpp_literals(source)
    unchecked = cpp_unchecked_lines(source, skeleton)
    lines = [0] + [match.end() for match in re.finditer("\n", skeleton)]
    diagnostics = [(match.end(), swift_closing(skeleton, match.end() - 1)) for match in GTK_DIAGNOSTIC.finditer(skeleton)]

    def presented(offset):
        return bisect.bisect_right(lines, offset) - 1 not in unchecked and skeleton[offset] != " " \
            and not any(start <= offset < end for start, end in diagnostics)

    def arguments(pattern):
        offsets = set()
        for match in pattern.finditer(skeleton):
            offsets |= swift_top_level(skeleton, match.end(), swift_closing(skeleton, match.end() - 1))
        return offsets

    sinks, joins = arguments(GTK_SINK), arguments(GTK_JOIN)
    problems = []
    for start, end, text in literals:
        if not presented(start):
            continue
        before, after = skeleton[max(0, start - 300):start].rstrip(), skeleton[end:end + 300].lstrip()
        if re.search(r"\bstd::string\(\s*$", before) and after.startswith(")"):
            before, after = re.sub(r"\bstd::string\(\s*$", "", before).rstrip(), after[1:].lstrip()
        # Wording, spacing or a separator; line breaks and isolation marks are layout.
        visible = "".join(character for character in text
                          if character not in "\n\r\t" and unicodedata.category(character) != "Cf")
        words = bool(visible) and not GTK_NOT_TEXT.fullmatch(visible)
        compared = before.endswith(("==", "!=")) or after.startswith(("==", "!="))
        if start in sinks and words and visible.strip() and not compared:
            problems.append((start, "inline text at a presentation sink"))
        elif GTK_FORMAT.search(before) and re.sub(r"%[-+ #0']*\d*(?:\.\d+)?(?:hh|h|ll|l|z|j|t)?[a-zA-Z%]", "", visible):
            problems.append((start, "a fixed format pattern (use a catalog template)"))
        elif words and (start in joins or re.search(r"(?:(?<!\+)\+=?|<<)$", before)
                        or re.match(r"(?:\+(?![+=])|<<)", after)):
            problems.append((start, "text joined in code"))
    for match in re.finditer(r"\bF_\(", skeleton):
        for number in re.finditer(r"\bstd::to_string\(", skeleton[match.end():swift_closing(skeleton, match.end() - 1)]):
            if presented(match.end() + number.start()):
                problems.append((match.end() + number.start(), "a number formatted without the locale (use diskit_integer)"))
    for match in GTK_BRIDGE_TEXT.finditer(source):
        if presented(match.start()):
            problems.append((match.start(), "the bridge's English text (render its message)"))
    return problems


def check_sources(entries, sources=None):
    """Every key the GTK frontend looks up exists, and no text supplied by its code
    reaches people: no literal at a presentation sink, text joined in code, fixed
    format pattern, unlocalized number or English bridge text."""
    sources = sources or GTK_SOURCES
    for path in sorted([*sources.glob("*.cpp"), *sources.glob("*.h")]):
        source = path.read_text(encoding="utf-8")
        for key in re.findall(r'\b(?:T_|F_|N_|diskit_count)\(\s*"([^"]+)"', source):
            if key not in entries:
                raise ValueError(f"Unknown string key {key} in {path}")
        if re.search(r'\bC_\(', source):
            raise ValueError(f"Inline gettext source text remains in {path}")
        problems = gtk_problems(source)
        if problems:
            offset, kind = min(problems)
            line = source.count("\n", 0, offset) + 1
            raise ValueError(f"Inline text ({kind}) at {path.name}:{line}; read it from the catalog")


MACOS_SOURCES = ROOT / "DiskitApp"
INFOPLIST = MACOS_SOURCES / "InfoPlist.xcstrings"
# SwiftUI views and modifiers, and AppKit calls, whose unlabeled or text-labeled arguments people read.
SWIFT_SINK = re.compile(
    r'(?:(?<![\w.])(?:Text|Button|Label|Toggle|Menu|Picker|Section|TableColumn|ContentUnavailableView|Link|'
    r'LabeledContent|GroupBox|DisclosureGroup|TextField|SecureField|Stepper|Window|WindowGroup|CommandMenu|'
    r'NSMenuItem)|\.(?:help|navigationTitle|navigationSubtitle|accessibilityLabel|accessibilityValue|'
    r'accessibilityHint|accessibilityCustomContent|alert|confirmationDialog|badge|addButton|addItem|'
    r'setAccessibility(?:Label|Value|Help|Title|RoleDescription)))\(')
SWIFT_TEXT_LABELS = {None, "verbatim", "title", "withTitle", "message"}
SWIFT_PROPERTY = re.compile(r'\.(?:stringValue|title|toolTip|placeholderString|messageText|informativeText|'
                            r'prompt|message|nameFieldLabel)\s*=(?!=)')
# Diagnostics never reach people: logs, assertions and crash messages.
SWIFT_DIAGNOSTIC = re.compile(r'(?:(?<![\w.])(?:fatalError|preconditionFailure|assertionFailure|precondition|'
                              r'assert|print|debugPrint|NSLog)|\.(?:log|trace|debug|info|notice|warning|error|'
                              r'fault|critical))\(')
# A line that continues the statement above it.
SWIFT_CONTINUATION = re.compile(r"\s*[?:.+\-*/&|]")
# Builds that never ship: Release product builds compile none of these blocks.
SWIFT_DIAGNOSTIC_FLAGS = {"DEBUG"}
# Lines from the first comment to the second hold text that is never presented.
UNCHECKED_BEGIN, UNCHECKED_END = "strings-check: not presented", "strings-check: end"


def swift_literals(source):
    """`(skeleton, literals)`: `source` with comments blanked and string literals
    masked, keeping offsets, and `(start, end, segments, interpolations)` for each
    literal outside another, `segments` being its decoded text between interpolations."""
    skeleton, literals, at = list(source), [], 0

    def blank(start, end):
        skeleton[start:end] = [character if character == "\n" else " " for character in source[start:end]]

    def literal(start):
        """End of the literal opening at `start`, its segments and interpolated expressions."""
        raw = source.startswith('#"', start)
        quote = '"""' if source.startswith('"""', start) else '"'
        index = start + len(quote) + raw
        segments, interpolations, text = [], [], []
        while index < len(source):
            if source.startswith(quote + "#" * raw, index):
                segments.append("".join(text))
                return index + len(quote) + raw, segments, interpolations
            if source[index] == "\n" and quote == '"':
                break
            if source[index] == "\\" and not raw:
                if source.startswith("\\(", index):
                    segments.append("".join(text))
                    text, depth, inner = [], 1, index + 2
                    while inner < len(source) and depth:
                        if source[inner] == '"':
                            inner = literal(inner)[0]
                            continue
                        depth += {"(": 1, ")": -1}.get(source[inner], 0)
                        inner += 1
                    interpolations.append(source[index + 2:inner - 1])
                    index = inner
                    continue
                escape = re.match(r"\\(u\{([0-9A-Fa-f]+)\}|.)", source[index:], re.DOTALL)
                text.append(chr(int(escape.group(2), 16)) if escape.group(2) else
                            {"n": "\n", "r": "\r", "t": "\t", "0": "\0"}.get(escape.group(1), escape.group(1)))
                index += escape.end()
                continue
            text.append(source[index])
            index += 1
        raise ValueError(f"Unterminated string literal at offset {start}")

    while at < len(source):
        if source.startswith("//", at):
            end = source.find("\n", at)
            end = len(source) if end < 0 else end
            blank(at, end)
        elif source.startswith("/*", at):
            depth, end = 1, at + 2
            while end < len(source) and depth:
                depth += 1 if source.startswith("/*", end) else -1 if source.startswith("*/", end) else 0
                end += 2 if source.startswith(("/*", "*/"), end) else 1
            blank(at, end)
        elif source[at] == '"' or source.startswith('#"', at):
            end, segments, interpolations = literal(at)
            literals.append((at, end, segments, interpolations))
            skeleton[at + 1:end - 1] = [character if character == "\n" else "x" for character in source[at + 1:end - 1]]
        else:
            end = at + 1
        at = end
    return "".join(skeleton), literals


def swift_text(text):
    """Whether literal text is wording, spacing or a separator: not layout (line breaks,
    isolation marks), identifier, key, option or path syntax (`tree.row.`, `--size=`, `/`)."""
    text = "".join(character for character in text
                   if character not in "\n\r\t" and unicodedata.category(character) != "Cf")
    return bool(text) and not re.fullmatch(r"[-_./]+|(?=.*[A-Za-z0-9])(?=.*[-_.:/#=])[A-Za-z0-9_.:/#=-]+", text)


def swift_closing(skeleton, opening):
    """Offset of the bracket closing the one at `opening`."""
    depth = 0
    for at in range(opening, len(skeleton)):
        depth += {"(": 1, "[": 1, "{": 1, ")": -1, "]": -1, "}": -1}.get(skeleton[at], 0)
        if depth == 0:
            return at
    return len(skeleton)


def swift_top_level(skeleton, start, end, labels=None):
    """Offsets inside `skeleton[start:end]` at bracket depth 0, limited to the
    arguments whose label is in `labels` when it is given."""
    offsets, depth, label = set(), 0, None
    for at in range(start, end):
        character = skeleton[at]
        if depth == 0 and (at == start or character == ","):
            match = re.match(r"[\s,]*([A-Za-z_]\w*)\s*:(?!:)", skeleton[at:end])
            label = match.group(1) if match else None
        depth += {"(": 1, "[": 1, "{": 1, ")": -1, "]": -1, "}": -1}.get(character, 0)
        if depth == 0 and (labels is None or label in labels):
            offsets.add(at)
    return offsets


def swift_unchecked_lines(source, skeleton):
    """Line indexes compiled only into diagnostic builds or marked as never presented."""
    unchecked, stack, marked = set(), [], False
    for index, (line, original) in enumerate(zip(skeleton.split("\n"), source.split("\n"))):
        if UNCHECKED_BEGIN in original or UNCHECKED_END in original:
            marked = UNCHECKED_BEGIN in original
        directive = re.match(r"\s*#(if|elseif|else|endif)\b(.*)", line)
        if directive:
            kind, condition = directive.groups()
            names = set(re.findall(r"[A-Za-z_]\w*", condition))
            diagnostic = kind in ("if", "elseif") and bool(names) and names <= SWIFT_DIAGNOSTIC_FLAGS \
                and not re.search(r"[!&|<>=]", condition)
            if kind == "if":
                stack.append(diagnostic)
            elif kind in ("elseif", "else") and stack:
                stack[-1] = diagnostic
            elif kind == "endif" and stack:
                stack.pop()
            unchecked.add(index)
        elif any(stack) or marked:
            unchecked.add(index)
    return unchecked


def swift_problems(source, entries):
    """(offset, kind) for each place that would show people text supplied by code."""
    skeleton, literals = swift_literals(source)
    unchecked = swift_unchecked_lines(source, skeleton)
    lines = [0] + [match.end() for match in re.finditer("\n", skeleton)]
    diagnostics = [(match.end(), swift_closing(skeleton, match.end() - 1)) for match in SWIFT_DIAGNOSTIC.finditer(skeleton)]

    def presented(offset):
        return bisect.bisect_right(lines, offset) - 1 not in unchecked \
            and not any(start <= offset < end for start, end in diagnostics)

    sinks = set()
    for match in SWIFT_SINK.finditer(skeleton):
        sinks |= swift_top_level(skeleton, match.end(), swift_closing(skeleton, match.end() - 1), SWIFT_TEXT_LABELS)
    for match in SWIFT_PROPERTY.finditer(skeleton):
        end = match.end()
        # The value runs to the end of its statement, across operator-led continuation lines.
        while end < len(skeleton):
            if skeleton[end] in "([{":
                end = swift_closing(skeleton, end) + 1
            elif skeleton[end] == "\n" and not SWIFT_CONTINUATION.match(skeleton, end + 1) or skeleton[end] in ";}":
                break
            else:
                end += 1
        sinks |= swift_top_level(skeleton, match.end(), end)
    problems = []
    for start, end, segments, interpolations in literals:
        if not presented(start):
            continue
        before, after = skeleton[max(0, start - 200):start].rstrip(), skeleton[end:end + 200].lstrip()
        compared = before.endswith(("==", "!=")) or after.startswith(("==", "!="))
        text = any(swift_text(segment) for segment in segments)
        if start in sinks and text and not compared:
            problems.append((start, "inline text at a presentation sink"))
        elif re.search(r"\bString\(\s*format:\s*$", before):
            problems.append((start, "a fixed format pattern (format numbers with the locale)"))
        elif text and (interpolations or re.search(r"(?<!\+)\+=?$", before) or re.match(r"\+(?!\+)", after)
                       or re.search(r"\.joined\(\s*separator:\s*$", before)):
            problems.append((start, "text joined in code"))
        elif any(re.fullmatch(r"\s*\w*[eE]rror\s*", expression) for expression in interpolations):
            problems.append((start, "an error's Swift description (use ProductMessage(error:))"))
        elif re.search(r"\bworkspaceText\(\s*$", before) and not interpolations \
                and "".join(segments) not in entries:
            problems.append((start, f"unknown string key {''.join(segments)}"))
    for match in re.finditer(r"\bString\(\s*describing:\s*\w*[eE]rror\b", skeleton):
        if presented(match.start()):
            problems.append((match.start(), "an error's Swift description (use ProductMessage(error:))"))
    return problems


def check_macos_sources(entries, sources=None, catalog_path=CATALOG):
    """No text supplied by macOS frontend code reaches people: no literal at a SwiftUI
    or AppKit presentation sink, text joined in code, fixed format pattern, error
    description or unknown `workspaceText` key, and no source-text key in the catalog."""
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    for key in catalog["strings"]:
        if not SEMANTIC.fullmatch(key):
            raise ValueError(f"Source-text key {key!r} in {catalog_path.name}; Xcode extracted it from an "
                             "inline literal in src/DiskitApp: read the text from a semantic key instead")
    for path in sorted((sources or MACOS_SOURCES).glob("*.swift")):
        source = path.read_text(encoding="utf-8")
        problems = swift_problems(source, entries)
        if problems:
            offset, kind = min(problems)
            line = source.count("\n", 0, offset) + 1
            raise ValueError(f"Inline text ({kind}) at {path.name}:{line}; read it from the catalog")


KDE_ROOT = ROOT / "DiskitKDEApp"
# Qt and KDE calls whose text arguments people read.
KDE_SINK = re.compile(
    r'\b(?:set(?:ApplicationDisplayName|WindowTitle|WindowIconText|Text|ToolTip|StatusTip|WhatsThis|'
    r'PlaceholderText|AccessibleName|AccessibleDescription|Title|Label|LabelText|IconText|InformativeText|'
    r'DetailedText)|(?:QMessageBox|KMessageBox|QInputDialog)::\w+|QFileDialog::get\w+|addAction|addMenu|'
    r'addSection|QAction|QMenu|QLabel|Q\w*Button)\(')
# Logs and assertions never reach people.
KDE_DIAGNOSTIC = re.compile(r'\b(?:q(?:C?(?:Debug|Info|Warning|Critical)|Fatal)|Q_ASSERT\w*|fprintf|printf|'
                            r'static_assert)\(')
# Qt wrappers whose text is the literal they hold.
KDE_WRAPPER = re.compile(r'\b(?:QStringLiteral|QLatin1String(?:View)?|QStringView|QByteArrayLiteral|'
                         r'QString(?:::from(?:Utf8|Latin1|Local8Bit))?)\(\s*$')
# The bridge's English fields (diagnostics only); people read the matching message.
KDE_BRIDGE_FIELDS = "error|message|fileTypeError|stateText|metricLabel"
KDE_BRIDGE_TEXT = re.compile(r'\.value\(\s*(?:QStringLiteral\(\s*|QLatin1String\(\s*)?"(?:%s)"' % KDE_BRIDGE_FIELDS)
# QML properties and JavaScript members whose values people read.
KDE_QML_SINK = re.compile(
    r'(?:^|[{;,])[ \t]*(?:(?:[A-Z]\w*\.)*(?:ToolTip\.text|FormData\.label)|Accessible\.(?:name|description)|'
    r'text|title|subtitle|tooltip|placeholderText|label|explanation|heading|plainText|displayText)\s*:(?![:=])',
    re.MULTILINE)
KDE_QML_DIAGNOSTIC = re.compile(r'(?<![\w.])(?:console\.\w+|print)\(')
KDE_QML_BRIDGE_TEXT = re.compile(r'(?<![\w$.])(?!strings\.)(?:[A-Za-z_$][\w$]*\.)+(?:%s)\b(?!\s*\()'
                                 % KDE_BRIDGE_FIELDS)
# Desktop entry fields people read; each comes from an @key@ placeholder.
KDE_DESKTOP_TEXT = re.compile(r"^(?:Name|GenericName|Comment|Keywords)(?:\[[^\]]*\])?=", re.MULTILINE)


def kde_visible(text):
    """Literal text without layout (line breaks, isolation marks)."""
    return "".join(character for character in text
                   if character not in "\n\r\t" and unicodedata.category(character) != "Cf")


def kde_cpp_problems(source):
    """(offset, kind) for each place in KDE frontend C++ that would show people text
    supplied by code. simplified: lexical, as gtk_problems; character literals and text
    reaching a sink through a variable go unnoticed. Upgrade: a C++ parser such as libclang."""
    skeleton, literals = cpp_literals(source)
    unchecked = cpp_unchecked_lines(source, skeleton)
    lines = [0] + [match.end() for match in re.finditer("\n", skeleton)]
    diagnostics = [(match.end(), swift_closing(skeleton, match.end() - 1)) for match in KDE_DIAGNOSTIC.finditer(skeleton)]

    def presented(offset):
        return bisect.bisect_right(lines, offset) - 1 not in unchecked and skeleton[offset] != " " \
            and not any(start <= offset < end for start, end in diagnostics)

    sinks = set()
    for match in KDE_SINK.finditer(skeleton):
        sinks |= swift_top_level(skeleton, match.end(), swift_closing(skeleton, match.end() - 1))
    problems = []
    for start, end, text in literals:
        if not presented(start):
            continue
        origin = max(0, start - 300)
        before, after, at = skeleton[origin:start].rstrip(), skeleton[end:end + 300].lstrip(), start
        if (wrapper := KDE_WRAPPER.search(before)) and after.startswith(")"):
            before, after, at = before[:wrapper.start()].rstrip(), after[1:].lstrip(), origin + wrapper.start()
        visible = kde_visible(text)
        words = bool(visible) and not GTK_NOT_TEXT.fullmatch(visible)
        pattern = re.sub(r"%\d+", "", visible)
        compared = before.endswith(("==", "!=")) or after.startswith(("==", "!="))
        if at in sinks and words and visible.strip() and not compared:
            problems.append((start, "inline text at a presentation sink"))
        elif after.startswith(".arg(") and pattern and not GTK_NOT_TEXT.fullmatch(pattern):
            problems.append((start, "a fixed format pattern (use a catalog template)"))
        elif words and (re.search(r"(?:(?<!\+)\+=?|<<)$", before) or re.match(r"(?:\+(?![+=])|<<)", after)):
            problems.append((start, "text joined in code"))
    for match in KDE_BRIDGE_TEXT.finditer(source):
        if presented(match.start()):
            problems.append((match.start(), "the bridge's English text (render its message)"))
    return problems


def qml_literals(source):
    """`(skeleton, literals)`: QML and JavaScript `source` with comments blanked and string
    and template literals masked, keeping offsets, and `(start, end, segments, interpolated)`
    for each literal, `segments` being its decoded text between `${…}` substitutions.
    simplified: regular expression literals are not recognised, so one holding a quote or
    `//` fails or masks the wrong text. Upgrade: a JavaScript tokenizer."""
    skeleton, literals, at = list(source), [], 0

    def blank(start, end):
        skeleton[start:end] = [character if character == "\n" else " " for character in source[start:end]]

    while at < len(source):
        end = at + 1
        if source.startswith("//", at):
            end = source.find("\n", at)
            end = len(source) if end < 0 else end
            blank(at, end)
        elif source.startswith("/*", at):
            end = source.find("*/", at + 2)
            end = len(source) if end < 0 else end + 2
            blank(at, end)
        elif source[at] in "\"'`":
            quote, index, segments, text, interpolated = source[at], at + 1, [], [], False
            while True:
                if index >= len(source) or source[index] == "\n" and quote != "`":
                    raise ValueError(f"Unterminated string literal at offset {at}")
                if source[index] == quote:
                    break
                if source[index] == "\\":
                    escape = re.match(r"\\(u\{([0-9A-Fa-f]+)\}|u([0-9A-Fa-f]{4})|x([0-9A-Fa-f]{2})|.)",
                                      source[index:index + 12], re.DOTALL)
                    code = escape.group(2) or escape.group(3) or escape.group(4)
                    text.append(chr(int(code, 16)) if code else
                                {"n": "\n", "r": "\r", "t": "\t", "0": "\0"}.get(escape.group(1), escape.group(1)))
                    index += escape.end()
                elif quote == "`" and source.startswith("${", index):
                    segments.append("".join(text))
                    text, interpolated = [], True
                    index = swift_closing(source, index + 1) + 1
                else:
                    text.append(source[index])
                    index += 1
            segments.append("".join(text))
            end = index + 1
            literals.append((at, end, segments, interpolated))
            skeleton[at + 1:end - 1] = [character if character == "\n" else "x" for character in source[at + 1:end - 1]]
        at = end
    return "".join(skeleton), literals


def qml_value_end(skeleton, start):
    """End of the QML binding or JavaScript member value that starts at `start`: its
    statement, across lines that an operator continues."""
    end = start
    while end < len(skeleton):
        character = skeleton[end]
        if character in "([{":
            end = swift_closing(skeleton, end) + 1
            continue
        if character in ";,)]}":
            break
        head = skeleton[start:end].rstrip()
        if character == "\n" and head.strip() and not re.search(r"[-+*/%?:&|!=<>]$", head) \
                and not re.match(r"[ \t]*[-+*/%?:.&|]", skeleton[end + 1:end + 200]):
            break
        end += 1
    return end


def kde_qml_problems(source, entries):
    """(offset, kind) for each place in KDE QML that would show people text supplied by
    code: a literal in a text property, text joined in code (`+`, `.join`, template
    substitution), a fixed `.arg` pattern, an unknown catalog key or the bridge's English
    text. simplified: lexical; text held in a property or variable before it reaches a text
    property goes unnoticed. Upgrade: the QML compiler's AST (qmllint plugins)."""
    skeleton, literals = qml_literals(source)
    unchecked, marked = set(), False
    for index, original in enumerate(source.split("\n")):
        if UNCHECKED_BEGIN in original or UNCHECKED_END in original:
            marked = UNCHECKED_BEGIN in original
        if marked or UNCHECKED_END in original:
            unchecked.add(index)
    lines = [0] + [match.end() for match in re.finditer("\n", skeleton)]
    diagnostics = [(match.end(), swift_closing(skeleton, match.end() - 1))
                   for match in KDE_QML_DIAGNOSTIC.finditer(skeleton)]

    def presented(offset):
        return bisect.bisect_right(lines, offset) - 1 not in unchecked \
            and not any(start <= offset < end for start, end in diagnostics)

    sinks, keys = set(), []
    for match in KDE_QML_SINK.finditer(skeleton):
        sinks |= swift_top_level(skeleton, match.end(), qml_value_end(skeleton, match.end()))
    # Literals that name a catalog entry: the first argument of a lookup and a message's key.
    for match in re.finditer(r"\bstrings\.(?:text|actionText|format)\(", skeleton):
        close = swift_closing(skeleton, match.end() - 1)
        keys.append((match.end(), min([at for at in swift_top_level(skeleton, match.end(), close)
                                       if skeleton[at] == ","] + [close])))
    for match in re.finditer(r"(?<![\w.])key\s*:(?![:=])", skeleton):
        keys.append((match.end(), qml_value_end(skeleton, match.end())))
    problems = []
    for start, end, segments, interpolated in literals:
        if not presented(start):
            continue
        before, after = skeleton[max(0, start - 300):start].rstrip(), skeleton[end:end + 300].lstrip()
        visible = [kde_visible(segment) for segment in segments]
        words = any(text and not GTK_NOT_TEXT.fullmatch(text) for text in visible)
        pattern = re.sub(r"%\d+", "", "".join(visible))
        compared = before.endswith(("==", "!=")) or after.startswith(("==", "!="))
        joined = re.search(r"(?<!\+)\+=?$", before) or re.match(r"\+(?![+=])", after)
        if start in sinks and words and any(text.strip() for text in visible) and not compared:
            problems.append((start, "inline text at a presentation sink"))
        elif after.startswith(".arg(") and pattern and not GTK_NOT_TEXT.fullmatch(pattern):
            problems.append((start, "a fixed format pattern (use a catalog template)"))
        elif words and (interpolated or joined or re.search(r"\.join\(\s*$", before)):
            problems.append((start, "text joined in code"))
        elif SEMANTIC.fullmatch(segments[0]) and not interpolated and not joined and segments[0] not in entries \
                and any(first <= start < last for first, last in keys):
            problems.append((start, f"unknown string key {segments[0]}"))
    for match in KDE_QML_BRIDGE_TEXT.finditer(skeleton):
        if presented(match.start()):
            problems.append((match.start(), "the bridge's English text (render its message)"))
    return problems


def check_kde_sources(entries, root=None):
    """No text supplied by KDE frontend code reaches people: no literal at a Qt or QML
    presentation sink, text joined in code, fixed format pattern, English bridge text,
    unknown catalog key or literal desktop entry field."""
    root = root or KDE_ROOT
    for path in sorted([*(root / "src").glob("*.cpp"), *(root / "src").glob("*.h"), *(root / "qml").glob("*.qml")]):
        source = path.read_text(encoding="utf-8")
        if path.suffix == ".qml":
            problems = kde_qml_problems(source, entries)
        else:
            problems = kde_cpp_problems(source)
            for match in re.finditer(r'(?:\b(?:text|actionText|format)\(|\{\s*"key"\s*,)\s*'
                                     r'(?:QStringLiteral\(\s*)?"([^"\n]+)"', source):
                if SEMANTIC.fullmatch(match.group(1)) and match.group(1) not in entries:
                    problems.append((match.start(1), f"unknown string key {match.group(1)}"))
        if problems:
            offset, kind = min(problems)
            line = source.count("\n", 0, offset) + 1
            if kind.startswith("unknown string key"):
                raise ValueError(f"U{kind[1:]} at {path.name}:{line}; add it to the catalog or correct it")
            raise ValueError(f"Inline text ({kind}) at {path.name}:{line}; read it from the catalog")
    desktop = root / "data/diskit-kde.desktop.in"
    template = desktop.read_text(encoding="utf-8")
    if match := KDE_DESKTOP_TEXT.search(template):
        line = template.count("\n", 0, match.start()) + 1
        raise ValueError(f"Inline text (a literal desktop entry field) at {desktop.name}:{line}; "
                         "use an @key@ placeholder that localization-qt.py fills from the catalog")
    for key in re.findall(r"@([^@\s]+)@", template):
        if key not in entries:
            raise ValueError(f"Unknown string key {key} in {desktop.name}")


def infoplist_source(entries):
    """InfoPlist.xcstrings: the bundle name macOS shows in menus and About, from
    `desktop.name` in each locale it has."""
    entry = entries["desktop.name"]
    names = {locale: {"stringUnit": {"state": "translated", "value": forms(unit)["other"]}}
             for locale, unit in entry["localizations"].items()
             if locale == "en" or entry.get("shouldTranslate") is not False and reviewed(unit)}
    name = {"comment": "Generated from desktop.name by src/tools/localization.py --write-swift. Do not edit.",
            "extractionState": "manual", "localizations": names}
    if entry.get("shouldTranslate") is False:
        name["shouldTranslate"] = False
    return json.dumps({"sourceLanguage": "en", "strings": {"CFBundleName": name}, "version": "1.0"},
                      ensure_ascii=False, indent=2, sort_keys=True, separators=(",", " : ")) + "\n"


def swift_source(entries):
    result = ["// Generated by src/tools/localization.py --write-swift. Do not edit.",
              "public enum ProductMessageKey: String, Codable, Sendable {" ]
    names = {}
    for key in sorted(entries):
        name = re.sub(r"[^A-Za-z0-9]", "_", key)
        if name in names:
            raise ValueError(f"Swift identifier collision: {key}")
        names[name] = key
        result.append(f'    case {name} = "{key}"')
    result += ["", "    public var english: String {", "        switch self {"]
    for name, key in names.items():
        text = forms(entries[key]["localizations"]["en"])["other"]
        # JSON escapes used by this catalog are also valid Swift string escapes.
        result.append(f"        case .{name}: {json.dumps(text, ensure_ascii=False)}")
    result += ["        }", "    }", "", "    public var englishSingular: String {", "        switch self {"]
    for name, key in names.items():
        english = forms(entries[key]["localizations"]["en"])
        if "one" in english:
            result.append(f"        case .{name}: {json.dumps(english['one'], ensure_ascii=False)}")
    result += ["        default: english", "        }", "    }", "}", ""]
    return "\n".join(result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, default=CATALOG)
    parser.add_argument("--rules", type=Path, default=ROOT / "localization/plural-rules.json")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--write-swift", action="store_true")
    parser.add_argument("--check-swift", action="store_true")
    args = parser.parse_args()
    entries = load_catalog(args.catalog)
    check_sources(entries)
    check_macos_sources(entries, catalog_path=args.catalog)
    check_kde_sources(entries)
    swift_path = ROOT / "Packages/DiskitKit/Sources/DiskitLocalization/ProductMessageKey.generated.swift"
    generated = {swift_path: swift_source(entries), INFOPLIST: infoplist_source(entries)}
    for path, text in generated.items():
        if args.write_swift:
            path.write_bytes(text.encode("utf-8"))
        # Bytes, not newline-translated text: every host builds the same file.
        if args.check_swift and path.read_bytes() != text.encode("utf-8"):
            raise ValueError(f"Regenerate {path.name} with python3 src/tools/localization.py --write-swift")
    if args.output:
        compile_catalog(args.catalog, args.output, args.rules)
    print(f"Validated {len(entries)} shared semantic strings")


if __name__ == "__main__":
    main()
