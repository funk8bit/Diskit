#!/usr/bin/env python3
"""Generate native Qt catalogs from the shared semantic catalog, without a second table."""
import argparse
import importlib.util
import json
from pathlib import Path
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location("catalog", Path(__file__).with_name("localization.py"))
catalog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(catalog)


def generate(output, catalog_path=catalog.CATALOG):
    entries = catalog.load_catalog(catalog_path)
    rules = json.loads((catalog.ROOT / "localization/plural-rules.json").read_text(encoding="utf-8"))
    locales = sorted({locale for entry in entries.values() for locale in entry["localizations"]})
    output.mkdir(parents=True, exist_ok=True)
    # CMake globs this directory: a removed locale's TS must not stay embedded.
    # Only the generator's own catalogs go; QM files and other inputs stay.
    for stale in output.glob("diskit_*.ts"):
        stale.unlink()
    # QTranslator::load(locale, "diskit", "_", ...) requests underscore names.
    for locale, name in [(locale, name) for locale in locales for name in catalog.linux_locales(locale, entries)]:
        root = ET.Element("TS", version="2.1", language=name, sourcelanguage="en")
        context = ET.SubElement(root, "context")
        ET.SubElement(context, "name").text = "Diskit"
        for key, entry in sorted(entries.items()):
            english = catalog.forms(entry["localizations"]["en"])
            unit = entry["localizations"].get(locale)
            if locale != "en" and (unit is None or not catalog.reviewed(unit) or entry.get("shouldTranslate") is False):
                continue  # Runtime falls back through the embedded English translator.
            values = catalog.forms(unit)
            plural = "one" in english
            message = ET.SubElement(context, "message", **({"numerus": "yes"} if plural else {}))
            ET.SubElement(message, "source").text = key
            translated = ET.SubElement(message, "translation")
            if plural:
                rule = rules.get(locale, rules.get(locale.split("-")[0]))
                if rule is None or not set(rule["categories"]).issubset(values):
                    raise ValueError(f"Missing plural categories for {key}/{locale}")
                for category in rule["categories"]:
                    ET.SubElement(translated, "numerusform").text = values[category]
            else:
                translated.text = values["other"]
        ET.indent(root)
        ET.ElementTree(root).write(output / f"diskit_{name}.ts", encoding="utf-8", xml_declaration=True)
    desktop = (catalog.ROOT / "DiskitKDEApp/data/diskit-kde.desktop.in").read_text(encoding="utf-8")
    for field, key in [("Name", "desktop.name-kde"), ("GenericName", "desktop.generic-name"),
                       ("Comment", "desktop.comment")]:
        lines = []
        for locale, unit in entries[key]["localizations"].items():
            if locale != "en" and (entries[key].get("shouldTranslate") is False or not catalog.reviewed(unit)):
                continue
            value = catalog.forms(unit)["other"].replace("\\", "\\\\").replace("\n", "\\n")
            for name in catalog.linux_locales(locale, entries):
                suffix = "" if locale == "en" else "[" + name + "]"
                lines.append(f"{field}{suffix}={value}")
        desktop = desktop.replace("@" + key + "@", "\n".join(lines))
    (output / "diskit-kde.desktop").write_text(desktop, encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--catalog", type=Path, default=catalog.CATALOG)
    args = parser.parse_args()
    generate(args.output, args.catalog)
