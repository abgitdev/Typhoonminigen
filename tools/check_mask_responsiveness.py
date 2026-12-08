#!/usr/bin/env python3
"""Behavioral mask scheduling and Vision-image handoff checks on production sources.

--source-ref extracts immutable production source without editing the worktree. The native
harness uses ordinary ImageEditSession selection/property setters. Instrumentation only
records entry to the existing mask/recolor work; the complete algorithms still run. At the
Vision request boundary a fixture observes the actual input image, then supplies a fixed
classification: the unsafe baseline image is never submitted to Vision itself.
"""
import argparse
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--source-ref')
args = parser.parse_args()
def read(name):
    path = 'Sources/Typhoonminigen/' + name
    if args.source_ref:
        return subprocess.check_output(['git', 'show', args.source_ref + ':' + path], cwd=ROOT, text=True)
    return (ROOT / path).read_text()
def record_entry(source, signature, label):
    assert source.count(signature) == 1
    opening = source.index('{', source.index(signature)) + 1
    return source[:opening] + '\n        MaskWorkProbe.shared.record("' + label + '")\n        defer { MaskWorkProbe.shared.record("' + label + '-done") }\n' + source[opening:]

# Process inventory is forbidden by Xcode's nested target sandbox.
# Test sessions opt in on the host; ordinary public builds allow an open app.
if os.environ.get('TYPHOON_PREFLIGHT_CONTEXT') == 'target-plugin':
    print('NOTE: target sandbox leaves optional runtime inventory to the host', flush=True)
elif os.environ.get('TYPHOON_REQUIRE_IDLE_RUNTIME') == '1':
    processes = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True)
    active = [line for line in processes.splitlines()
              if re.search(r'/(?:Typhoonminigen|TyphoonRuntime|typhoon-runtime)(?:\s|$)', line)]
    if active:
        raise SystemExit('Refusing compile: application/isolated runtime is active')
    print('PASS: ps checked before CPU-only compiler; no app/isolated runtime', flush=True)
with tempfile.TemporaryDirectory(prefix='typhoon-mask-responsiveness-') as directory:
    work = Path(directory)
    lab_profile = 'Services/ImageEditLabProfile.swift'
    if args.source_ref and subprocess.run(['git', 'cat-file', '-e',
        args.source_ref + ':Sources/Typhoonminigen/' + lab_profile], cwd=ROOT, capture_output=True).returncode:
        lab_profile = 'Services/ImageEditRecolor.swift'
    names = ['Services/ImageEditRaster.swift', 'Services/ImageEditPreparation.swift',
             'Services/ImageEditInstructionComposite.swift',
             'Services/ImageEditInstructionVerification.swift', lab_profile,
             'Services/ImageEditVariantPolicy.swift', 'Services/ImageEditEdgeAwareMask.swift', 'Services/ImageEditPersonMatte.swift',
             'Services/ReferenceSize.swift', 'ViewModels/ImageEditSession.swift',
             'Services/ImageEditObjectNaming.swift']
    files = []
    for name in names:
        source = read(name)
        if name.endswith('ImageEditSession.swift'):
            source = source.replace('import Observation\n', '').replace('@MainActor @Observable final class', '@MainActor final class')
        if name.endswith('ImageEditInstructionComposite.swift'):
            source = record_entry(source, '    func instructionBlend(protection:', 'support')
        if name.endswith('ImageEditPersonMatte.swift'):
            source = record_entry(source, '    static func generate(source:', 'person-inference')
            boundary = '        let request = VNGeneratePersonSegmentationRequest()'
            assert source.count(boundary) == 1
            source = source.replace(boundary, '        return PersonMatteProbe.inspect(source)\n' + boundary)
        if name.endswith('ImageEditObjectNaming.swift'):
            assert source.count('VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])') == 1
            boundary = '        let request = VNClassifyImageRequest()'
            assert source.count(boundary) == 1
            source = source.replace(boundary, '        return try NamingHandoffProbe.inspect(image)\n' + boundary)
        path = work / Path(name).name
        path.write_text(source)
        files.append(path)
    files.append(ROOT / 'Tests/ImageEditChecks/MaskResponsivenessChecks.swift')
    binary = work / 'checks'
    command = ['xcrun', 'swiftc', '-O', '-swift-version', '6', '-parse-as-library',
               '-target', platform.machine() + '-apple-macos14.0', '-module-cache-path',
               os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'cache'))]
    build = subprocess.run(command + list(map(str, files)) + ['-o', str(binary)], capture_output=True, text=True, timeout=120)
    if build.returncode:
        print(build.stdout + build.stderr)
        raise SystemExit(build.returncode)
    failures = []
    for case in ['selection', 'recolor-prompt', 'recolor-picker', 'person-cache', 'naming-bottom', 'naming-right', 'naming-corner']:
        result = subprocess.run([str(binary), case], capture_output=True, text=True, timeout=15)
        print(result.stdout.strip(), flush=True)
        if result.returncode:
            failures.append(case)
            if result.stderr.strip(): print(result.stderr.strip(), flush=True)
    if failures:
        raise SystemExit('FAILED behavioral regressions: ' + ', '.join(failures))
print('PASS: all 7 mask scheduling/Vision handoff/cache behavior cases')
