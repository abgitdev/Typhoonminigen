#!/usr/bin/env python3
"""Exercise production child shutdown and training quit warnings with synthetic state."""
import os
import argparse
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--guard-only', action='store_true', help='Compile child checks but run only quit-state checks inside Xcode’s signal-restricted plugin sandbox')
options = parser.parse_args()

def run(command):
    result = subprocess.run(command, text=True, capture_output=True, timeout=90)
    if result.returncode:
        print((result.stdout + result.stderr).replace(str(ROOT), '<project>').replace(str(Path.home()), '<home>'))
        raise SystemExit(result.returncode)
    if command[0] != 'xcrun':
        print(result.stdout, end='')

source = (ROOT / 'Sources/Typhoonminigen/Services/UpscaleService.swift').read_text()
state = source[source.index('    nonisolated(unsafe) private static var currentProcess:'):source.index('    /// Upscale `input`')]
runner = source[source.index('    private static func run('):source.index('    enum UpscaleError:')].replace('    private static func run(', '    static func run(')
# Pause immediately after the real launch, keeping the production publication lock.
assert runner.count('do { try p.run() }') == 1
runner = runner.replace('do { try p.run() }', '''do {
            try p.run()
            if pausePublication { launched.signal(); _ = allowPublication.wait(timeout: .now() + 5) }
        }''')
fixture = (ROOT / 'Tests/AuditChecks/LifecycleProcessChecks.swift').read_text()
fixture = fixture.replace('    // PRODUCTION_PROCESS_STATE', state).replace('    // PRODUCTION_PROCESS_RUNNER', runner)
# The Gallery window's upscale decision is a pure function of its own click and the shared slot.
item_state = source[source.index('enum UpscaleItemState: Equatable {'):]
item_state = item_state[:item_state.index('\n}\n') + 3]
assert fixture.count('// PRODUCTION_ITEM_STATE') == 1
fixture = fixture.replace('// PRODUCTION_ITEM_STATE', item_state)
activity = source[source.index('    @MainActor @Observable final class Activity {'):source.index('    @MainActor static let activity = Activity()')]
activity = activity.replace('@MainActor @Observable final class', '@MainActor final class').replace('@ObservationIgnored ', '')
assert fixture.count('// PRODUCTION_ACTIVITY') == 1
fixture = fixture.replace('// PRODUCTION_ACTIVITY', activity)
# Every state of the picture area shows the run; the first words before a phase are neutral.
gallery = (ROOT / 'Sources/Typhoonminigen/Views/Gallery/GalleryView.swift').read_text()
assert gallery.count('.overlay(alignment: .bottomTrailing) { upscaleWorking }') == 3
assert 'return status ?? L10n.tr("Upscaling…")' in gallery and 'if let status = upscaleStatus {' in gallery
assert 'UpscaleService.activity.forgetResults(named: imageNames)' in (ROOT / 'Sources/Typhoonminigen/ViewModels/GalleryViewModel.swift').read_text()
gallery = (ROOT / 'Sources/Typhoonminigen/Views/Gallery/GalleryView.swift').read_text()
assert 'return .of(item: gen.imageURL, requestedScale: upscalingID == gen.id ? upscalingScale : nil,' in gallery
assert gallery.count('.disabled(upscalingID != nil || upscaleState != .idle || UpscaleService.isBusy)') == 2
assert 'AccessibilityNotification.Announcement(status).post()' in gallery
assert source.index('defer { Task { @MainActor in activity.end(token) } }') < source.index('defer { releaseGate() }') \
    < source.index('await activity.begin(token, input: input, scale: scale)')
parent = None if os.environ.get('TYPHOON_CHECK_MODULE_CACHE') else ROOT / '.local-work/checks'
if parent is not None:
    parent.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix='process-lifecycle-', dir=parent) as temporary:
    work = Path(temporary)
    swift = work / 'LifecycleChecks.swift'; swift.write_text(fixture)
    cache = os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'cache'))
    compiler = ['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library', '-module-cache-path', cache]
    binary = work / 'lifecycle-checks'
    run(compiler + [str(swift), '-o', str(binary)])
    run([str(binary), 'item-state', str(work)])
    run([str(binary), 'activity', str(work)])
    if not options.guard_only:
        for mode in ['failed-spawn', 'completed', 'timeout', 'ordinary-quit', 'publication-race', 'resistant-quit', 'download-quit']:
            run([str(binary), mode, str(work)])

    app = (ROOT / 'Sources/Typhoonminigen/App/TyphoonminigenApp.swift').read_text()
    begin = app.index('        appDelegate.busyWorkDescription = { [generateVM, modelsVM, trainingVM, loraVM] in')
    body = app[begin:app.index('        appDelegate.prepareForTermination =', begin)].split(' in\n', 1)[1].rsplit('        }', 1)[0]
    training = (ROOT / 'Sources/Typhoonminigen/ViewModels/TrainingViewModel.swift').read_text()
    begin = training.index('    var hasPendingFinalState: Bool {')
    property_source = training[begin:training.index('\n    }', begin) + len('\n    }')]
    fixture = (ROOT / 'Tests/AuditChecks/QuitGuardChecks.swift').read_text()
    fixture = fixture.replace('    // PRODUCTION_PENDING_STATE', property_source).replace('    // PRODUCTION_QUIT_GUARD', body)
    swift.write_text(fixture)
    run(compiler + [str(swift), '-o', str(binary)])
    run([str(binary)])
