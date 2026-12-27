# Translating Diskit

All four clients take their text from one file,
[src/localization/Localizable.xcstrings](../src/localization/Localizable.xcstrings).
Translate a text there once and macOS, Windows, GTK and KDE all show it. You need
Python 3 and a text editor; you need the [build tools](build.md) only to see the
result in a client.

## Correct a translation

1. Search the file for the wrong text.
2. Change its `value`, for your language only.
3. [Check the file](#check-the-file) and open a pull request.

## Add a language

The examples add Dutch, `nl`. Run the commands from the top of the source tree.
On Windows, type `python` instead of `python3`.

1. **Choose the code.** Use the plain language code, such as `nl`, which serves
   every country where the language is spoken. Add a country only for a variant
   that differs from one Diskit already has, as `pt-BR` does from `pt-PT`. If the
   check below then asks which variant is the default, name the one for readers
   from any other country in `DEFAULT_VARIANTS` in
   [src/tools/localization.py](../src/tools/localization.py).

2. **Add its plural rule** to
   [src/localization/plural-rules.json](../src/localization/plural-rules.json),
   unless the language is there already:

   ```json
   "nl": {"categories": ["one", "other"], "gettext": "nplurals=2; plural=(n != 1);"},
   ```

   `gettext` is the language's usual gettext `Plural-Forms` line. `categories`
   names each of its forms in the same order, using the
   [Unicode names](https://www.unicode.org/cldr/charts/latest/supplemental/language_plural_rules.html):
   `zero`, `one`, `two`, `few`, `many` and `other`. Diskit counts whole things,
   so leave out a form that only fractions use.

3. **Add the entries.** Save this as `add-language.py` outside the source tree,
   and run it with your code: `python3 ../add-language.py nl`. It copies each
   English text into your language, marked `new`.

   ```python
   import json, sys

   language, path = sys.argv[1], "src/localization/Localizable.xcstrings"
   rules = json.load(open("src/localization/plural-rules.json", encoding="utf-8"))
   rule = rules.get(language) or rules.get(language.split("-")[0])
   if rule is None:
       sys.exit(f"Add a plural rule for {language} first")
   catalog = json.load(open(path, encoding="utf-8"))

   def unit(text):
       return {"stringUnit": {"state": "new", "value": text}}

   for entry in catalog["strings"].values():
       texts = entry["localizations"]
       if entry.get("shouldTranslate") is False or language in texts:
           continue
       if "variations" in texts["en"]:
           english = texts["en"]["variations"]["plural"]
           texts[language] = {"variations": {"plural": {
               form: unit(english.get(form, english["other"])["stringUnit"]["value"])
               for form in rule["categories"]}}}
       else:
           texts[language] = unit(texts["en"]["stringUnit"]["value"])
   with open(path, "w", encoding="utf-8", newline="\n") as file:
       file.write(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")
   ```

4. **Translate.** In each entry for your language, replace the `value` and change
   `new` to `translated`:

   ```json
   "nl": {
     "stringUnit": {
       "state": "translated",
       "value": "Alleen lezen"
     }
   }
   ```

   There are about 600. You can stop part way, and the rest stays in English. Mark
   each one you finish, or Windows, GTK and KDE go on showing the English.

5. [Check the file](#check-the-file), [try it](#try-it), and open a pull request
   with the changed files. Nothing else needs a change: each client's build
   finds the new language by itself, and turns the window round for a language
   written from right to left. Say in the pull request whether someone who speaks
   the language has read the translation.

## What to keep in a text

- **Placeholders**, exactly as they are in English: `{name}`, `%s`, `%llu`,
  `%zu`, `%.1f`. Each plural form needs its placeholders too, even where the
  number is always one.
- **Their order**, for those that start with `%`. To change it, number every one
  in the text: `%2$s … %1$s`. Named ones such as `{name}` can go anywhere.
- **`%%`**, which shows as one percent sign.
- **The underscore** in the few texts that have one, such as `_Scan Folder…`. It
  goes before the letter that works with Alt. Languages without Latin letters can
  add one at the end, as Japanese does: `フォルダーをスキャン(_S)…`.
- **`diskit`**, the program's name.

An entry's key and `comment` say where its text is used. Where that isn't
enough, compare the other languages. Buttons and column headings have little
room, so prefer a short word there.

Edit the file as text. Xcode can open it too, but saving there rewrites the
layout of the whole file and hides your change among the rest.

## Check the file

```sh
python3 -B src/tools/localization.py --check-swift --output build/strings
python3 -B src/tools/localization-winui.py --output build/strings-windows
```

Each one ends by saying how many texts it accepted, or names the entry that is
wrong: a missing placeholder, an empty text or a missing plural form.

## Try it

[Build](build.md) the client for your system, then start it in your language:

| Client | Command |
|---|---|
| macOS | `build/macos/Build/Products/Release/diskit.app/Contents/MacOS/diskit -AppleLanguages "(nl)"` |
| GTK | `LANGUAGE=nl ~/.local/bin/diskit` |
| KDE | `LANGUAGE=nl ~/.local/bin/diskit-kde` |
| Windows | `DiskitWinApp.exe --language nl` |

On Linux this needs a system language other than `C` or `POSIX`; `locale` shows
yours. Look for text that is cut off, at the window's smallest size too.
