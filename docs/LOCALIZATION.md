# Interface localization

Application-authored UI copy, errors and dialogs use `L10n.tr` and the SwiftPM
`Localizable.strings` resources. English is the development language. The supported
languages are English (`en`), Spanish (`es`), German (`de`), Italian (`it`), French
(`fr`), Ukrainian (`uk`), Hindi (`hi`), Russian (`ru`), Korean (`ko`), Simplified
Chinese (`zh-Hans`), Japanese (`ja`) and Brazilian Portuguese (`pt-BR`).

System → Interface language, next to Appearance, offers the system language and all
12 native names. The choice is saved in `appearance.language` through the current
runtime's preference store. System mode searches the preferred languages in order,
matches regional variants, maps Chinese to Simplified Chinese and Portuguese to
Brazilian Portuguese, and falls back to English. A missing resource or invalid
translation also falls back to the English development message.

`LanguagePreferences` synchronizes background lookups and exposes Observation to
the existing SwiftUI views. Changing it updates `L10n` lookups and the environment
locale while keeping view models, form values, queues and editor state alive. Do not
recreate the application session or attach a language-dependent `.id` to the root.
Explicit choices use the selected locale for presentation numbers; system mode
keeps the system's regional number/date conventions. Machine-readable persistence,
model arguments and filenames retain their original formatting.

```swift
Text(L10n.tr("Saved to \(url.lastPathComponent)"))
Text(L10n.tr("Strength: \(scale, specifier: "%.2f")"))
```

Pass a literal to `L10n.tr`. Interpolated values become numbered arguments. For
example, `"Saved to {0}"` is the resource key; a translation can move `{0}` but must
preserve every argument. Double braces (`{{` and `}}`) represent literal braces.
An invalid placeholder set falls back to the English message. Arguments are inserted
in one pass, so braces, percent signs and trigger tokens inside user data remain data.
Use the interpolation `specifier` for numbers; do not pass translated text as a
`String(format:)` format.

Stored action results use `ActionMessage.ok(localized: "…")` or
`ActionMessage.error(localized: "…")`. Generation feedback keeps a `L10n.Message`
through `setLocalizedStatus`/`setLocalizedError`, and conditional messages can use
`L10n.message`. These explicit markers are included in extraction. They translate
when the UI reads them, so a previous result also follows the current language.
Composed results use `localizedParts` with explicitly marked `L10n.message` values;
localized message arguments keep nested app-authored labels live as well.
App-owned errors retain their `LocalizedError` getter through `L10n.error`; the
lookup scopes nested getters to its language and locale and restores that context
after returning. Editor phase and error messages use the same deferred approach.
Floating `specifier` arguments retain their values until lookup and adopt its
decimal separator; ordinary arguments, including user text, remain literal data.
Use `ByteFormat.message` for byte sizes inside stored outcomes so their numeric
value also adopts the current locale. `ByteFormat.string` keeps its stable default
for logs, export and other machine-readable output.
Numeric text-entry fields and generated filenames keep stable parseable formats.

Regenerate the English catalogue after changing copy:

```sh
python3 tools/extract_localizations.py
python3 tools/extract_localizations.py --check
python3 tools/check_localizations.py
bash tools/check_language_preferences.sh
```

Add translations under
`Sources/Typhoonminigen/Resources/Localization/<language>.lproj/Localizable.strings`.
Keep the English keys and translate only their values. Prefer complete messages over
translated word fragments or English suffixes. Review count-sensitive messages in
each target language, including zero, singular and plural forms. Count labels use
neutral forms such as “Adapters: {0}” where a single template covers every count.
Do not select a plural form by concatenating English word suffixes.

Application-owned AppKit alert text, buttons and file-panel messages use `L10n`.
System-owned panel controls follow macOS language preferences; changing the app's
picker does not rewrite global `AppleLanguages` or another app's preferences.

The following are not localization inputs:

- User prompts, captions, questions and model responses.
- Preset prompt phrases, scene subjects, validation prompts and caption instructions.
- LoRA triggers, IDs, enum raw values, JSON/PNG keys, paths and filenames.
- User-created names and notes, persisted provenance and diagnostic log syntax.

Bundled catalogue labels and notes have explicit `displayLabel`, `displayTitle` and
`displayNote` projections. Translate those projections for presentation; generation,
persistence and export continue to use the original fields. Custom items bypass
display lookup. Never use translated labels to choose a model or identify a record.

Run `tools/check_presentation.sh` on macOS to check preference persistence in separate
processes, localization substitution, catalogue isolation and presentation rendering.
It uses temporary defaults and synthetic data, with no application startup or model
engine. Its default render directory is temporary; pass a directory under
`.local-work/` to retain local previews.
