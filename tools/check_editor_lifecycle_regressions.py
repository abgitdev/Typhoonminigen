#!/usr/bin/env python3
"""Run exact historical/current editor entry and lifecycle methods on CPU carriers.

The same behavior assertions run for --source-ref and the working tree. File
reads/classifiers are injectable blocking fakes; no app data or GPU is accessed.
"""
from pathlib import Path
import argparse
import os
import platform
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--source-ref')
args = parser.parse_args()
def read(path):
    return subprocess.check_output(['git', 'show', args.source_ref + ':' + path], cwd=ROOT, text=True) if args.source_ref else (ROOT / path).read_text()
vm = read('Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift')
def method(signature):
    start = vm.index(signature)
    body = vm.index('{', start)
    depth = 1
    end = body + 1
    while depth:
        if vm[end] == '{': depth += 1
        elif vm[end] == '}': depth -= 1
        end += 1
    return vm[start:end]
methods = [method(x) for x in [
    '    func openImageEditor(image:', '    func openImageEditor(from url:',
    '    private func restartArmedQueueIfReady()',
    '    func refreshImageEditRemovalName() async',
]]
for signature in ['    private func loadImageEditor(', '    private func retireImageEditorLoad()',
                  '    private func cancelImageEditNaming()']:
    if signature in vm: methods.append(method(signature))
props = vm[vm.index('    var imageEditor: ImageEditSession?'):vm.index('    var resultImage: CGImage?')]
if 'editorOperationID' not in props:
    props += '    private var editorOperationID: UUID?\n'
fixture = (ROOT / 'Tests/ImageEditChecks/EditorLifecycleRegressionChecks.swift').read_text()
fixture = fixture.replace('// EXACT_EDITOR_PROPERTIES', props).replace('// EXACT_EDITOR_METHODS', '\n'.join(methods))
# The real cancellation carrier is independent of the tested VM version. Old VM
# code never uses it; current VM code uses the exact production TaskLocal token.
naming = (ROOT / 'Sources/Typhoonminigen/Services/ImageEditObjectNaming.swift').read_text()
cancellation = naming[:naming.index('    struct Result:')] + '}\n'
# Process inventory is forbidden by Xcode's nested target sandbox.
# Test sessions opt in on the host; ordinary public builds allow an open app.
if os.environ.get('TYPHOON_PREFLIGHT_CONTEXT') == 'target-plugin':
    print('NOTE: target sandbox leaves optional runtime inventory to the host', flush=True)
elif os.environ.get('TYPHOON_REQUIRE_IDLE_RUNTIME') == '1':
    processes = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True)
    if any(re.search(r'/(?:Typhoonminigen|TyphoonRuntime|typhoon-runtime)(?:\s|$)', line) for line in processes.splitlines()):
        raise SystemExit('Refusing compile: application/isolated runtime is active')
    print('PASS: ps checked before CPU-only compiler; no app/isolated runtime', flush=True)
with tempfile.TemporaryDirectory(prefix='typhoon-editor-lifecycle-') as folder:
    work = Path(folder)
    (work / 'Checks.swift').write_text(fixture)
    (work / 'NamingCancellation.swift').write_text(cancellation)
    command = ['xcrun', 'swiftc', '-O', '-swift-version', '6', '-parse-as-library',
        '-module-cache-path', os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'cache')),
        '-target', f'{platform.machine()}-apple-macos14.0',
        str(ROOT / 'Sources/Typhoonminigen/Services/AppOperationGate.swift'),
        str(work / 'NamingCancellation.swift'), str(work / 'Checks.swift'), '-o', str(work / 'checks')]
    # Current VM properties hold the editor's off-main model check; older ones do not.
    if 'ModelAvailabilityProbe' in props:
        command.insert(-3, str(ROOT / 'Sources/Typhoonminigen/Services/ModelAvailabilityProbe.swift'))
    subprocess.run(command, cwd=ROOT, check=True)
    result = subprocess.run([str(work / 'checks')], cwd=ROOT, timeout=30)
    raise SystemExit(result.returncode)
