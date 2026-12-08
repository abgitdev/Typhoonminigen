#!/usr/bin/env python3
"""Compile the full production Generate form and verify the seven pinned cards without model inference.

Use a successful Release compiler log from tools/build_app.sh. Runtime state is
confined to an isolated fixture, with per-process OS scratch for atomic writes;
network and the user's data are denied.
The optional manifest allows comparison directly with the supplied card spec.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--build-log', type=Path, required=True)
parser.add_argument('--manifest', type=Path, default=ROOT / 'Tests/PresetImportChecks/OwnerRenderedCards.json')
parser.add_argument('--output-dir', type=Path, required=True)
args = parser.parse_args()
output = args.output_dir.resolve()
if not output.is_relative_to(ROOT / '.local-work'):
    parser.error('Evidence must be inside the ignored .local-work directory')
output.mkdir(parents=True, exist_ok=True)
lines = [line for line in args.build_log.read_text().splitlines()
         if 'swiftc' in line and '-module-name Typhoonminigen ' in line]
if not lines:
    raise SystemExit('Missing Release compiler configuration')
tokens = shlex.split(lines[-1]); flags = []; i = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i < len(tokens):
    if tokens[i] in ['-I', '-F', '-sdk', '-target', '-Xcc'] and i + 1 < len(tokens):
        flags += tokens[i:i + 2]; i += 2
    else:
        i += 1
products = ROOT / '.build-xcode/Build/Products/Release'
with tempfile.TemporaryDirectory(prefix='owner-cards-', dir=output) as folder:
    work = Path(folder)
    source = ROOT / 'Sources/Typhoonminigen'
    files = sorted(p for p in source.rglob('*.swift') if p.relative_to(source).as_posix() != 'App/TyphoonminigenApp.swift')
    harness = ROOT / 'Tests/PresetImportChecks/OwnerRenderedCardChecks.swift'
    (output / 'tested-source-hashes.json').write_text(json.dumps({
        str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in files + [harness]}, indent=2) + '\n')
    bundle = work / 'Bundle.swift'
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: ProcessInfo.processInfo.environment["TYPHOON_FIXTURE_BUNDLE"]!)! }\n')
    executable = work / ('TyphoonOwnerCards' + uuid.uuid4().hex)
    command = ['xcrun', 'swiftc', '-module-cache-path', str(work / 'cache'),
               '-swift-version', '6', '-parse-as-library'] + flags
    command += list(map(str, files + [bundle, harness]))
    command += [str(p) for p in products.glob('*.o') if p.name != 'Typhoonminigen.o']
    command += ['-lc++', '-lsqlite3', '-framework', 'Metal', '-framework', 'Accelerate',
                '-framework', 'MetalPerformanceShaders', '-o', str(executable)]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (output / 'compile.log').write_text(result.stdout)
    if result.returncode:
        print(result.stdout[-12000:]); raise SystemExit(result.returncode)
    fixture = work / 'fixture'; fixture.mkdir()
    (fixture / '.isolation-id').write_text(str(uuid.uuid4()))
    (fixture / 'Temporary').mkdir()
    manifest = fixture / 'cards.json'
    shutil.copy2(args.manifest, manifest)
    (output / 'manifest-sha256.txt').write_text(hashlib.sha256(manifest.read_bytes()).hexdigest() + '\n')
    library = Path.home() / 'Library'
    denied = [library / category / name for category in ['Application Support', 'Caches', 'Logs', 'HTTPStorages']
              for name in ['Typhoonminigen', 'Typhoonminigen3', 'com.personal.typhoonminigen', 'com.personal.typhoonminigen.storage3']]
    denied += [library / 'Keychains', library / 'Preferences', Path.home() / '.cache/huggingface']
    # Foundation atomic writes may use a per-executable NSIRD temporary directory.
    # Allow only this run's unpredictable prefix, matching the privacy-suite boundary.
    native_temp = Path(subprocess.check_output(['getconf', 'DARWIN_USER_TEMP_DIR'], text=True).strip()).resolve() / 'TemporaryItems'
    native_temp.mkdir(exist_ok=True)
    native_pattern = '^' + re.escape(str(native_temp / ('NSIRD_' + executable.name + '_'))) + '[^/]+(/|$)'
    profile = work / 'fixture.sb'
    profile.write_text('(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n'
        + '(allow file-write* (subpath ' + json.dumps(str(fixture)) + ') (literal "/dev/null"))\n'
        + '(allow file-write* (regex ' + json.dumps(native_pattern) + '))\n'
        + ''.join('(deny file-read-data (subpath ' + json.dumps(str(p)) + '))\n' for p in denied))
    env = {k: v for k, v in os.environ.items() if not any(s in k.upper() for s in ['TOKEN', 'SECRET', 'PASSWORD', 'API_KEY'])}
    env.update(TYPHOON_ISOLATED='1', TYPHOON_TEST_ROOT=str(fixture),
               TYPHOON_FIXTURE_BUNDLE=str(next(products.glob('Typhoonminigen_Typhoonminigen.bundle'))),
               CI_DISABLE_NETWORK_MONITOR='1', TMPDIR=str(fixture / 'Temporary') + '/')
    (work / 'mlx.metallib').symlink_to(next(products.glob('mlx-swift_Cmlx.bundle/**/default.metallib')))
    result = subprocess.run(['/usr/bin/sandbox-exec', '-f', str(profile), str(executable), str(manifest)],
                            cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=90)
    (output / 'results.log').write_text(result.stdout)
    print(result.stdout)
    if result.returncode:
        raise SystemExit(result.returncode)
print('PASS: seven pinned cards through unchanged production loadScene and Generate request assembly, from both tiers')
