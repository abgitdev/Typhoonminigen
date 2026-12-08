#!/usr/bin/env python3
"""CPU-only regressions for failed prompt persistence, damaged staging and FIFO inspection.

--source-ref extracts the selected git source without touching the working tree. The LoRA
file-reading entry point is extracted verbatim; tensor classification is a harmless stub.
The ordinary model inspector and downloader run in full, with synthetic URLProtocol bytes.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--source-ref')
options = parser.parse_args()
root = Path(__file__).resolve().parents[1]
def source(path):
    if options.source_ref:
        return subprocess.check_output(['git', 'show', options.source_ref + ':' + path], cwd=root, text=True)
    return (root / path).read_text()
def function(text, signature):
    start = text.index(signature)
    opening = text.index('{', start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]

# Test sessions can require an idle inference/training runtime before compilation.
# Process inventory is forbidden by Xcode's nested target sandbox.
# Test sessions opt in on the host; ordinary public builds allow an open app.
if os.environ.get('TYPHOON_PREFLIGHT_CONTEXT') == 'target-plugin':
    print('NOTE: target sandbox leaves optional runtime inventory to the host', flush=True)
elif os.environ.get('TYPHOON_REQUIRE_IDLE_RUNTIME') == '1':
    # Matching the executable's basename leaves out shells and this script itself.
    processes = subprocess.check_output(['ps', '-axo', 'comm='], text=True)
    active = [line for line in processes.splitlines()
              if Path(line.strip()).name in {'Typhoonminigen', 'TyphoonRuntime', 'typhoon-runtime'}]
    if active:
        raise SystemExit('Refusing compile: an application/runtime process is active')
    print('PASS: ps checked before CPU-only compiler; no app/isolated runtime', flush=True)
with tempfile.TemporaryDirectory(prefix='typhoon-storage-review-') as directory:
    work = Path(directory)
    entries = [
        'Models/Training/ValidationPromptSets.swift',
        'Services/SingleFileMaterializer.swift',
        'Services/ExternalModelValidation.swift',
        'Services/StoredPath.swift',
        'Services/FileDigest.swift',
    ]
    files = []
    for name in entries:
        path = work / Path(name).name
        path.write_text(source('Sources/Typhoonminigen/' + name))
        files.append(path)
    downloader = source('Sources/Typhoonminigen/Services/ResumableDownloader.swift')
    needle = 'let cfg = URLSessionConfiguration.default'
    assert downloader.count(needle) == 1
    downloader = downloader.replace(needle, 'let cfg = URLSessionConfiguration.ephemeral; cfg.protocolClasses = [SyntheticTransferProtocol.self]')
    path = work / 'Downloader.swift'
    path.write_text(downloader + '\n' + (root / 'Tests/ModelSetupChecks/DownloadChecks.swift').read_text())
    files.append(path)
    lora = function(source('Sources/Typhoonminigen/Services/SafetensorsInspector.swift'), '    static func inspect(at url: URL)')
    path = work / 'LoRAFileInspector.swift'
    path.write_text('import Foundation\nenum SafetensorsInspector {\n' + lora + '''
    static func inspect(headerData: Data, dataLength: UInt64? = nil) -> LoRAInspection {
        LoRAInspection(tier: .klein4B, note: "regular header reached classifier", trigger: nil)
    }
}
''')
    files.append(path)
    files += [root / 'Tests/StorageReviewChecks/StorageReviewChecks.swift']
    binary = work / 'checks'
    command = ['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library', '-module-cache-path', os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'cache'))]
    build = subprocess.run(command + list(map(str, files)) + ['-o', str(binary)], capture_output=True, text=True, timeout=120)
    if build.returncode:
        print(build.stdout + build.stderr)
        raise SystemExit(build.returncode)
    failures = []
    for case in ['prompt-save', 'prompt-delete', 'prompt-read', 'prompt-quarantine', 'prompt-success',
                 'download', 'lora-regular', 'model-regular', 'lora-fifo', 'model-fifo', 'json-fifo']:
        # 5 s catches a read blocked on a FIFO; 'download' runs the whole downloader suite
        # (several 64 MiB fixture transfers), so machine load must not fail it.
        limit = 120 if case == 'download' else 5
        try:
            result = subprocess.run([str(binary), case, str(work / case)], capture_output=True, text=True, timeout=limit)
            print(result.stdout.strip(), flush=True)
            if result.returncode:
                failures.append(case)
                print(result.stderr.strip(), flush=True)
        except subprocess.TimeoutExpired:
            # subprocess.run kills AND reaps the fixture child before returning here.
            failures.append(case)
            print('FAIL: ' + case + ' blocked >' + str(limit) + ' s; fixture child killed and reaped', flush=True)
    if failures:
        raise SystemExit('FAILED: ' + ', '.join(failures))
print('PASS: all 11 storage review regression cases')
