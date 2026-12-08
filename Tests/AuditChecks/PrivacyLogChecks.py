"""Static privacy gate for production AppLog calls (including multiline interpolation)."""
from pathlib import Path
import re

CALL = re.compile(r"\bAppLog\s*\.\s*(?:info|warn|error)\s*\(")


def calls(source, include_end=False):
    # Balance the entire invocation, including interpolation calls. Quoted literal
    # parentheses do not affect its extent. Raw and multiline strings are covered.
    for match in CALL.finditer(source):
        i, depth, quote, hashes, interpolation = match.end(), 1, None, 0, []
        expressions, code = [], []
        while i < len(source) and depth:
            if quote:
                end_quote = quote + "#" * hashes
                intro = "\\" + "#" * hashes + "("
                if source.startswith(intro, i):
                    interpolation.append((depth, quote, hashes, i + len(intro)))
                    depth += 1; quote = None; i += len(intro); continue
                if source.startswith(end_quote, i):
                    i += len(end_quote); quote = None; continue
                if not hashes and source[i] == "\\": i += 2; continue
                i += 1; continue
            if source.startswith("//", i):
                end = source.find("\n", i); i = len(source) if end < 0 else end + 1; continue
            if source.startswith("/*", i):
                end = source.find("*/", i + 2); i = len(source) if end < 0 else end + 2; continue
            quoted = re.match(r'(#+)?("""|")', source[i:])
            if quoted:
                hashes, quote = len(quoted[1] or ""), quoted[2]
                i += len(quoted[0]); continue
            if source[i] == "(": depth += 1
            elif source[i] == ")":
                depth -= 1
                if interpolation and depth == interpolation[-1][0]:
                    _, quote, hashes, start = interpolation.pop()
                    expressions.append(source[start:i])
            code.append(source[i])
            i += 1
        expressions.append("".join(code))
        yield (match.start(), expressions, i) if include_end else (match.start(), expressions)


def violations(source):
    # Only one fixed literal is allowed. StaticString also enforces this at compile
    # time; the gate catches interpolated aliases, raw errors and future call sites
    # before a Release build. No field-name denylist can cover arbitrary user text.
    return [offset for offset, expressions in calls(source)
            if expressions[:-1] or re.sub(r"[\s)]", "", expressions[-1])]


def check_card_covers(root):
    # LibraryView keeps decoded card covers in a static NSCache; a deleted card's cover
    # (possibly a copy of a deleted Gallery image) must not outlive the card in memory.
    library = root / "Sources/Typhoonminigen/Views/Library/LibraryView.swift"
    if not library.exists():
        return
    source = library.read_text()
    removals = len(re.findall(r"\bcustoms\.remove(?:Many)?\(", source))
    purges = source.count("Self.previewCache.removeAllObjects()")
    assert removals and purges >= removals, "Deleting a card must purge decoded card covers from memory"
    print("PASS: card deletion purges decoded card covers")


def check(root):
    positives = [r'AppLog.info("seed \(seed)")', r'AppLog.warn("\(String(gen.seed))")',
                 'AppLog.error(\n "bad \\(gen.imageFileName)"\n)',
                 r'AppLog.info(#"bad \#(gen.id)"#)', r'AppLog.info("bad \(url.lastPathComponent)")',
                 'AppLog.info("""\nbad \\(enhancedPrompt)\n""")',
                 'AppLog.info("seed " + String(gen.seed))', 'AppLog.error(prompt)',
                 r'AppLog.info("LoRA \(item.fileName)")', r'AppLog.info("\(lora.use.name)")',
                 r'AppLog.info("\(recipe.id)")', r'AppLog.info("\(error.localizedDescription)")',
                 r'AppLog.info("\(alias)")', 'AppLog.info(privateText)',
                 r'AppLog.info("" + item.request.loras.map(\.name).joined())']
    assert all(violations(item) for item in positives), "Privacy gate missed a sensitive interpolation"
    assert not violations(r'AppLog.info("literal seed (redacted)"); AppLog.info("Fixed event")')
    logger = root / "Sources/Typhoonminigen/Services/AppLog.swift"
    if logger.exists():
        for level in ("info", "warn", "error"):
            assert re.search(r"static func " + level + r"\(_ m: StaticString\)", logger.read_text()), "AppLog must enforce fixed events at compile time"
    failures = []
    for path in sorted((root / "Sources").rglob("*.swift")):
        source = path.read_text()
        for offset in violations(source):
            failures.append(f"{path.relative_to(root)}:{source[:offset].count(chr(10)) + 1}")
    if failures:
        raise AssertionError("Sensitive AppLog interpolation at " + ", ".join(failures))
    print("PASS: production AppLog interpolation privacy gate + multiline/nested/raw-string self-checks")
    check_card_covers(root)


if __name__ == "__main__":
    check(Path(__file__).resolve().parents[2])
