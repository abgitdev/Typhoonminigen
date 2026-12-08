#!/usr/bin/env python3
"""Verify training ownership and final checkpoint scheduling without loading models."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT.parent / 'flux-2-swift-mlx-patched'

def function(source, signature):
    begin = source.index(signature)
    opening = source.index(' {\n', begin) + 1
    depth = 1; end = opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[begin:end]

helper = (ENGINE / 'Sources/Flux2Core/Training/LoRATrainingHelper.swift').read_text()
session = (ENGINE / 'Sources/Flux2Core/Training/Control/TrainingSession.swift').read_text()
app = (ROOT / 'Sources/Typhoonminigen/Services/TrainingService.swift').read_text()
trainer = (ENGINE / 'Sources/Flux2Core/Training/Loop/SimpleLoRATrainer.swift').read_text()
fixture = (ROOT / 'Tests/LoRAChecks/TrainingOwnershipChecks.swift').read_text()
replacements = {
    '// PRODUCTION_PREPARATION': function(helper, '    public func prepareTrainingDataMemoryOptimized(').replace('public func', 'func', 1),
    '// PRODUCTION_LAZY_FACTORY': function(helper, '    public func createLazyTextEncoderClosure(').replace('public func', 'func', 1),
    '// PRODUCTION_LAZY_CACHE': helper[helper.index('private final class LazyTextEncoderCache:'):],
    '// PRODUCTION_RUN_SEGMENT': function(session, '    private func runSegment(').replace('private func', 'func', 1),
    '// PRODUCTION_APP_LOADER': '@MainActor\n' + function(app, '    private static func loadTextEncoder(').replace('private static', 'static', 1),
}
for marker, body in replacements.items():
    assert fixture.count(marker) == 1
    fixture = fixture.replace(marker, body)
checkpoint = (ROOT / 'Tests/LoRAChecks/TrainingCheckpointChecks.swift').read_text()
begin = trainer.index('            let isScheduledCheckpoint =')
end = trainer.index('            let previewRequest =', begin)
predicates = trainer[begin:end]
predicates += re.search(r'^            let shouldCheckpoint = .*$', trainer, re.M)[0]
checkpoint = checkpoint.replace('// PRODUCTION_CHECKPOINT_PREDICATES', predicates)
forge = (ROOT / 'Sources/Typhoonminigen/Views/Training/ForgeSessionView.swift').read_text()
estimate = function(forge, '    private var estimatedCheckpoints: Int')
estimate = estimate[estimate.index('{') + 1:-1]
checkpoint = checkpoint.replace('// PRODUCTION_CHECKPOINT_ESTIMATE', estimate)

preview = (ROOT / 'Tests/LoRAChecks/TrainingPreviewRequestChecks.swift').read_text()
production = '\n'.join(function(app, signature) for signature in
                       ['    static func supersedeStalePreviewRequest(', '    static func previewRequestDigest('])
assert preview.count('// PRODUCTION_PREVIEW_REQUEST') == 1
preview = preview.replace('// PRODUCTION_PREVIEW_REQUEST', production)
preview += '\n' + (ENGINE / 'Sources/Flux2Core/Training/Control/TrainingPreviewRequest.swift').read_text()

parent = None if os.environ.get('TYPHOON_CHECK_MODULE_CACHE') else ROOT / '.local-work/checks'
if parent is not None:
    parent.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix='training-ownership-', dir=parent) as temporary:
    work = Path(temporary)
    for name, contents in [('ownership', fixture), ('checkpoint', checkpoint), ('preview', preview)]:
        swift = work / (name + '.swift'); swift.write_text(contents)
        binary = work / name
        command = ['xcrun', 'swiftc', '-swift-version', '6', '-O', '-parse-as-library', '-module-cache-path',
                   os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'cache')), str(swift), '-o', str(binary)]
        for args in [command, [str(binary)]]:
            result = subprocess.run(args, capture_output=True, text=True, timeout=90)
            if result.returncode:
                print((result.stdout + result.stderr).replace(str(ROOT), '<project>').replace(str(Path.home()), '<home>'))
                raise SystemExit(result.returncode)
            if args[0] == str(binary):
                print(result.stdout, end='')
