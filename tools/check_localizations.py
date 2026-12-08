#!/usr/bin/env python3
"""Validate all shipped interface catalogs without opening the app or user data."""
from collections import Counter
from pathlib import Path
import argparse
import json
import re
import subprocess
import sys

from extract_localizations import key_for, strings

ROOT = Path(__file__).resolve().parents[1]
CATALOGS = ROOT / "Sources/Typhoonminigen/Resources/Localization"
LANGUAGES = ("en", "es", "de", "it", "fr", "uk", "hi", "ru", "ko", "zh-Hans", "ja", "pt-BR")
ENTRY = re.compile(r'^("(?:\\.|[^"\\])*")\s*=\s*("(?:\\.|[^"\\])*");$')
SLOT = re.compile(r"\{\{|\}\}|\{([0-9]+)\}|[{}]")


def read_catalog(path):
    result = {}
    in_comment = False
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if in_comment:
            if "*/" in line:
                in_comment = False
            continue
        if line.lstrip().startswith("/*"):
            in_comment = "*/" not in line
            continue
        if not line.strip() or line.lstrip().startswith("//"):
            continue
        match = ENTRY.fullmatch(line)
        if not match:
            raise ValueError(f"{path.parent.name}:{number}: invalid catalog entry")
        key, value = map(json.loads, match.groups())
        if key in result:
            raise ValueError(f"{path.parent.name}:{number}: duplicate key")
        if key and not value.strip():
            raise ValueError(f"{path.parent.name}:{number}: empty translation")
        if any(ord(character) < 32 and character not in "\n\r\t" for character in value):
            raise ValueError(f"{path.parent.name}:{number}: invalid control character")
        result[key] = value
    if in_comment:
        raise ValueError(f"{path.parent.name}: unterminated comment")
    return result


def slots(text):
    result = Counter()
    for match in SLOT.finditer(text):
        if match.group(1) is not None:
            result[int(match.group(1))] += 1
        elif match.group() in ("{{", "}}"):
            result[match.group()] += 1
        elif match.group() in ("{", "}"):
            raise ValueError("unescaped brace")
    return result


def validate_markers():
    old = 'L10n.tr(isCollapsed ? "Expand region window" : "Minimize region window")'
    buried = 'L10n.message(makeMessage("Unmarked text"))'
    concatenated = 'L10n.tr("First part" + suffix)'
    for expression in (old, buried, concatenated):
        try:
            list(strings(expression, "marker fixture"))
        except ValueError as error:
            if "pass the string directly" in str(error):
                continue
            raise
        raise ValueError(f"buried localization literal passed: {expression}")
    direct = r'''isCollapsed ? L10n.tr("Expand region window") : L10n.message( /* comment */ "Zoom \(value, specifier: "%.1f")")
    // L10n.tr(condition ? "ignored" : "ignored")
    L10n.tr(existingMessage)'''
    found = [key_for(pieces, expressions)
             for _, pieces, expressions, marked in strings(direct, "marker fixture") if marked]
    if found != ["Expand region window", "Zoom {0}"]:
        raise ValueError("direct localization literals or formatted interpolation were missed")


def validate():
    validate_markers()
    present = {path.stem for path in CATALOGS.glob("*.lproj") if path.is_dir()}
    if present != set(LANGUAGES):
        raise ValueError(f"language inventory differs: missing {sorted(set(LANGUAGES) - present)}, unexpected {sorted(present - set(LANGUAGES))}")
    catalogs = {language: read_catalog(CATALOGS / (language + ".lproj") / "Localizable.strings")
                for language in LANGUAGES}
    english = catalogs["en"]
    if any(key != value for key, value in english.items()):
        raise ValueError("English development values must match their keys")
    for language, catalog in catalogs.items():
        missing, extra = set(english) - set(catalog), set(catalog) - set(english)
        if missing or extra:
            raise ValueError(f"{language}: {len(missing)} missing and {len(extra)} unexpected keys")
        copied_sentences = []
        for key, value in catalog.items():
            try:
                if slots(key) != slots(value):
                    raise ValueError("placeholder positions or repetitions differ")
            except ValueError as error:
                raise ValueError(f"{language}: {error}: {key!r}") from error
            # Proper names, file extensions and universal technical labels may be
            # identical. Full English sentences must receive a real translation.
            if language != "en" and value == key and len(key.split()) >= 5 and re.search(
                    r"\b(the|your|with|from|this|that|will|can|should|does|before|after|into|without|and|for)\b", key, re.I):
                copied_sentences.append(key)
        if copied_sentences:
            raise ValueError(f"{language}: {len(copied_sentences)} untranslated English sentences; first: {copied_sentences[0]!r}")
        subprocess.run(["plutil", "-lint", "--", str(CATALOGS / (language + ".lproj") / "Localizable.strings")],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"PASS: {len(LANGUAGES)} complete catalogs, {len(english)} keys each; syntax, duplicates, placeholders and untranslated sentences checked")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    try:
        validate()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"Localization check failed: {error}", file=sys.stderr)
        raise SystemExit(1)
