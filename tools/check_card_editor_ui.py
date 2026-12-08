"""Render the actual card editor with isolated synthetic stores and paths.

No app startup, real gallery, defaults suite, model engine or Keychain is linked.
An optional output directory retains PNGs; all other files are temporary.
Use --compile-only to validate the view without launching any UI executable.
"""
import argparse
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
src = root / "Sources/Typhoonminigen"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output", nargs="?", help="Directory for rendered PNGs")
parser.add_argument("--compile-only", action="store_true", help="Compile the fixture without launching it")
args = parser.parse_args()

def declaration(text, marker):
    start = text.index(marker)
    brace = text.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return text[start:end]

with tempfile.TemporaryDirectory(prefix="typhoon-card-editor-") as temp:
    folder = pathlib.Path(temp)
    output = pathlib.Path(args.output).resolve() if args.output else folder / "renders"
    if not args.compile_only:
        output.mkdir(parents=True, exist_ok=True)
    presets = (src / "Models/PresetLibrary.swift").read_text()
    (folder / "Recipe.swift").write_text("import Foundation\n" + "\n\n".join(
        declaration(presets, marker) for marker in ["struct SceneRecipe:", "struct LibraryStudio:", "enum StudioPriority:"]))
    subprocess.run(["xcrun", "swiftc", "-target", "arm64-apple-macos14.0", "-swift-version", "6", "-parse-as-library",
        str(src / "Models/PromptPreset.swift"), str(src / "Models/CharacterSheet.swift"), str(src / "Models/RegionComposition.swift"),
        str(src / "Services/CharacterSheetPrompt.swift"), str(src / "Models/AppAppearance.swift"),
        str(src / "Views/DesignSystem/Theme.swift"), str(src / "Views/DesignSystem/Atoms.swift"),
        str(src / "Services/ReferenceSize.swift"),
        str(src / "Services/ImageWorkspaceFrame.swift"),
        str(src / "Views/DesignSystem/ImageWorkspaceWindow.swift"),
        str(src / "Views/Shared/ImageViewportTransform.swift"),
        str(src / "Views/Shared/ImageViewportInput.swift"),
        str(src / "Views/Shared/ZoomableImageViewport.swift"),
        str(src / "Views/Generate/CharacterSheetPanel.swift"), str(src / "Views/Library/CardEditorView.swift"),
        str(folder / "Recipe.swift"), str(root / "Tests/CharacterSheetChecks/CardEditorUIChecks.swift"),
        "-o", str(folder / "checks")], check=True)
    if args.compile_only:
        print("PASS CardEditor: actual view and shared image workspace compiled; no UI executable launched")
    else:
        subprocess.run([str(folder / "checks"), str(output), str(folder)], check=True, timeout=60)
