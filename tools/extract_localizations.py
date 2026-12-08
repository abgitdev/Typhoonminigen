#!/usr/bin/env python3
"""Extract L10n.tr literal keys into the English development-language resource.

Only explicitly marked UI strings are extracted. Model prompts, raw enum values,
JSON keys and user text are deliberately outside this catalogue.
Run with --check in validation; normal execution updates the English resource.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'Sources/Typhoonminigen'
RESOURCE = SOURCE / 'Resources/Localization/en.lproj/Localizable.strings'


def skip_comment(source, index):
    if source.startswith('//', index):
        end = source.find('\n', index)
        return len(source) if end < 0 else end
    if source.startswith('/*', index):
        depth = 1
        index += 2
        while index < len(source) and depth:
            if source.startswith('/*', index):
                depth += 1; index += 2
            elif source.startswith('*/', index):
                depth -= 1; index += 2
            else:
                index += 1
        return index
    return index


def string_at(source, start):
    """Return (end, literal pieces, interpolation source); handle nested Swift strings."""
    index = start
    hashes = ''
    while index < len(source) and source[index] == '#':
        hashes += '#'; index += 1
    if index >= len(source) or source[index] != '"':
        return None
    quote = '"""' if source.startswith('"""', index) else '"'
    ending = quote + hashes
    index += len(quote)
    literal = ''
    pieces, expressions = [], []
    escape = '\\' + hashes
    while index < len(source):
        if source.startswith(ending, index):
            pieces.append(literal)
            return index + len(ending), pieces, expressions
        if source.startswith(escape + '(', index):
            pieces.append(literal); literal = ''
            begin = index + len(escape) + 1
            index = begin; depth = 1
            while depth and index < len(source):
                skipped = skip_comment(source, index)
                if skipped != index:
                    index = skipped; continue
                nested = string_at(source, index) if source[index] in '#"' else None
                if nested:
                    index = nested[0]; continue
                if source[index] == '(':
                    depth += 1
                elif source[index] == ')':
                    depth -= 1
                index += 1
            expressions.append(source[begin:index - 1])
        elif source.startswith(escape, index):
            index += len(escape)
            char = source[index]
            if char == 'u' and source[index + 1:index + 2] == '{':
                end = source.index('}', index + 2)
                literal += chr(int(source[index + 2:end], 16)); index = end + 1
            else:
                literal += {'n': '\n', 'r': '\r', 't': '\t', '0': '\0'}.get(char, char)
                index += 1
        else:
            literal += source[index]; index += 1
    raise ValueError(f'Unterminated string at {start}')


def skip_trivia(source, index):
    while index < len(source):
        if source[index].isspace():
            index += 1
        else:
            skipped = skip_comment(source, index)
            if skipped == index:
                break
            index = skipped
    return index


MARKER = re.compile(r'\bL10n\.(?:tr|message)\s*\(')


def strings(source, path):
    index = depth = 0
    calls = []
    while index < len(source):
        index = skip_trivia(source, index)
        if index == len(source):
            break
        marker = MARKER.match(source, index) if source[index] == 'L' else None
        if marker:
            depth += 1
            index = skip_trivia(source, marker.end())
            calls.append((depth, index))
            continue
        parsed = string_at(source, index) if source[index] in '#"' else None
        if parsed:
            end, pieces, expressions = parsed
            if calls:
                next_token = source[skip_trivia(source, end):][:1]
                if calls[-1] != (depth, index) or next_token not in {')', ','}:
                    line = source.count('\n', 0, index) + 1
                    raise ValueError(f'{path}:{line}: pass the string directly to L10n.tr or L10n.message')
            yield index, pieces, expressions, bool(calls)
            index = end
            continue
        if source[index] == '(':
            depth += 1
        elif source[index] == ')':
            if calls and calls[-1][0] == depth:
                calls.pop()
            depth -= 1
        index += 1


def key_for(pieces, expressions):
    escaped = [p.replace('{', '{{').replace('}', '}}') for p in pieces]
    return ''.join(part + ('{' + str(i) + '}' if i < len(expressions) else '')
                   for i, part in enumerate(escaped))


def collect():
    keys = {}
    for path in sorted(SOURCE.rglob('*.swift')):
        source = path.read_text()
        for start, pieces, expressions, marked in strings(source, path.relative_to(ROOT)):
            if marked or re.search(r'\b(?:ok|error)\(localized:\s*$|\bsetLocalized(?:Status|Error|Phase)\(\s*$', source[max(0, start - 64):start]):
                key = key_for(pieces, expressions)
                keys.setdefault(key, []).append(str(path.relative_to(ROOT)))
            elif path.name in {'PromptPreset.swift', 'PresetLibrary.swift'} and re.search(
                    r'\b(?:label|title|note|trap|who|reframe):\s*$', source[max(0, start - 30):start]):
                if expressions:
                    raise ValueError('Built-in display copy must be a literal: ' + str(path))
                keys.setdefault(key_for(pieces, expressions), []).append(str(path.relative_to(ROOT)))
    # Only display copy from the bundled, immutable Library catalog.
    # Generation prompts, recipe IDs and settings are never translated.
    imported = SOURCE / 'Resources/ImportedPresets/catalog.json'
    if imported.exists():
        document = json.loads(imported.read_text())
        display_strings = [section['title'] for section in document['sections']]
        for card in document['cards']:
            display_strings.extend(card[field] for field in ('title', 'summary'))
        for value in display_strings:
            keys.setdefault(key_for([value], []), []).append(str(imported.relative_to(ROOT)))
    return keys


def render_catalog(keys):
    output = ['/* English development language. Generated by tools/extract_localizations.py.',
              '   Keep numbered {0} placeholders; translations may reorder them.',
              '   Double braces represent literal braces. Do not translate runtime data. */', '']
    for key in sorted(keys):
        encoded = json.dumps(key, ensure_ascii=False)
        output.append(f'{encoded} = {encoded};')
    return '\n'.join(output) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    try:
        keys = collect()
    except ValueError as error:
        raise SystemExit(str(error)) from None
    rendered = render_catalog(keys)
    if args.check:
        if not RESOURCE.exists() or RESOURCE.read_text() != rendered:
            raise SystemExit('Localization catalogue is stale: run tools/extract_localizations.py')
    else:
        RESOURCE.parent.mkdir(parents=True, exist_ok=True)
        RESOURCE.write_text(rendered)
    print(f'Localization catalogue: {len(keys)} keys, ' + ('verified' if args.check else 'updated'))


if __name__ == '__main__':
    main()
