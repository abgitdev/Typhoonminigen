#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-image-workspace.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Services/ImageWorkspaceFrame.swift \
    Tests/ImageEditChecks/WindowFrameChecks.swift -o "$work/frame-checks"
"$work/frame-checks"
# An open workspace window that shows another item comes forward instead of changing behind.
src=Sources/Typhoonminigen/Views/DesignSystem/ImageWorkspaceWindow.swift
python3 - "$src" <<'PY'
import sys
text = open(sys.argv[1]).read()
update = text[text.index("        func update(_ owner: ImageWorkspacePresenter"):text.index("        func close()")]
reuse = update[:update.index("            let window = NSWindow(")]
front = reuse.index("if AnyHashable(item.id) != presentedID {")
assert front < reuse.index("window.makeKeyAndOrderFront(nil)", front) < reuse.index("                return\n", front)
assert "presentedID = AnyHashable(item.id)\n            let window = NSWindow(" in update
print("PASS workspace window: a new item in an open window brings it forward")
# A separate hosting view inherits nothing: every root carries the main window's theme, tint and language.
root = text[text.index("private struct WorkspaceRoot<Content: View>: View {"):text.index("private struct ImageWorkspacePresenter")]
for modifier in [".preferredColorScheme(AppAppearance.shared.theme.colorScheme)", ".tint(Color.fxAccent)",
                 ".environment(\\.locale, L10n.locale)"]:
    assert modifier in root, modifier
assert text.count("WorkspaceRoot(content: owner.content(item))") == 2 and "rootView: owner.content(item)" not in text
print("PASS workspace window: theme, tint and language reach every workspace window")
PY
