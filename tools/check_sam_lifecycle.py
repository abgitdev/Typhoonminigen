#!/usr/bin/env python3
"""CPU-only SAM lifecycle regression; substitutes model work, preserves lifecycle methods.

No Core ML model compilation/prediction, payloads, user data or GPU work. With
--revision af95870 the old production lookup/warmup ordering is exercised and
must fail the delayed-lookup/unload regression.
"""
import argparse
import os
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--revision')
args = parser.parse_args()
name = 'Sources/Typhoonminigen/Services/ImagePromptedSegmentation.swift'
source = (subprocess.check_output(['git', 'show', f'{args.revision}:{name}'], cwd=ROOT, text=True)
          if args.revision else (ROOT / name).read_text())
source = source[:source.index('    /// `wholeObject`')]
start = source.index('    private final class Models {')
brace = source.index('{', start)
level = 1
end = brace + 1
while level:
    if source[end] == '{': level += 1
    elif source[end] == '}': level -= 1
    end += 1
source = source[:start] + '''    private final class Models {
        let directory: URL
        let image = Predictor()
        init(directory: URL) throws { self.directory = directory; Probe.shared.load() }
        deinit { Probe.shared.release() }
    }
''' + source[end:]
source += '''    private static func input(_ image: CGImage) throws -> MLMultiArray {
        try MLMultiArray(shape: [1], dataType: .float32)
    }
    private static func predict(models: Models, imageFeatures: MLFeatureProvider, point: CGPoint,
                                box: CGRect? = nil, additionalPoint: CGPoint? = nil) throws {}
}
'''
modern = 'func prepare(resolveDirectory:' in source
start_function = ('''return model.prepare(resolveDirectory: lookup, completion: completion)!'''
                  if modern else '''return Task.detached {
        defer { completion() }
        guard let directory = try? lookup() else { return }
        try? model.warmUp(directory: directory)
    }''')
harness = r'''
enum ImageEditError: Error { case format }
final class Predictor {
    func prediction(from features: MLFeatureProvider) throws -> MLFeatureProvider { features }
}
final class Probe: @unchecked Sendable {
    static let shared = Probe()
    private let lock = NSLock()
    private var loads = 0, live = 0
    private var blocked: (DispatchSemaphore, DispatchSemaphore)?
    var counts: (Int, Int) { lock.withLock { (loads, live) } }
    func blockLoad() -> (DispatchSemaphore, DispatchSemaphore) {
        let pair = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        lock.withLock { blocked = pair }; return pair
    }
    func load() {
        let pair = lock.withLock { loads += 1; live += 1; let pair = blocked; blocked = nil; return pair }
        pair?.0.signal(); pair?.1.wait()
    }
    func release() { lock.withLock { live -= 1 } }
}
func start(_ model: ImagePromptedSegmentation, lookup: @escaping @Sendable () throws -> URL,
           completion: @escaping @Sendable () -> Void = {}) -> Task<Void, Never> {
    START_FUNCTION
}
func wait(_ semaphore: DispatchSemaphore, until: DispatchTime) -> Bool {
    semaphore.wait(timeout: until) == .success
}
@main struct Checks {
    static func main() async {
        var failures = [String]()
        func check(_ condition: Bool, _ message: String) {
            if condition { print("PASS: " + message) } else { failures.append(message); print("FAIL: " + message) }
        }
        let model = ImagePromptedSegmentation()
        let directory = URL(fileURLWithPath: "/synthetic-sam-no-payload")
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let worker = start(model, lookup: { entered.signal(); resume.wait(); return directory })
        guard wait(entered, until: .now() + 3) else { fatalError("lookup fixture timed out") }
        let unloaded = DispatchSemaphore(value: 0)
        let unload = Task.detached { model.unload(); unloaded.signal() }
        try? await Task.sleep(for: .milliseconds(100))
        let earlyUnload = wait(unloaded, until: .now())
        resume.signal()
        await worker.value
        await unload.value
        check(!model.isReady(directory: directory) && Probe.shared.counts.0 == 0,
              "delayed pre-lock lookup cannot reload after unload")
        check(!earlyUnload, "unload joins preparation lookup settlement before reporting completion")
        model.unload()

        let nextEntered = DispatchSemaphore(value: 0), nextResume = DispatchSemaphore(value: 0)
        let beforeCancel = Probe.shared.counts.0
        let cancel = start(model, lookup: { nextEntered.signal(); nextResume.wait(); return directory })
        guard wait(nextEntered, until: .now() + 3) else { fatalError("cancel fixture timed out") }
        cancel.cancel(); nextResume.signal(); await cancel.value
        check(Probe.shared.counts.0 == beforeCancel && !model.isReady(directory: directory),
              "retiring an editor during lookup cancels before model loading")

        let compile = Probe.shared.blockLoad()
        let cancelledCompile = start(model, lookup: { directory })
        guard wait(compile.0, until: .now() + 3) else { fatalError("compile fixture timed out") }
        cancelledCompile.cancel(); compile.1.signal(); await cancelledCompile.value
        check(!model.isReady(directory: directory) && Probe.shared.counts.1 == 0,
              "cancel during compilation discards new model state before publication")
        model.unload()

        let compiling = Probe.shared.blockLoad()
        let active = start(model, lookup: { directory })
        guard wait(compiling.0, until: .now() + 3) else { fatalError("unload compile fixture timed out") }
        let settled = DispatchSemaphore(value: 0)
        let concurrentUnload = Task.detached { model.unload(); settled.signal() }
        try? await Task.sleep(for: .milliseconds(100))
        let returnedWhileCompiling = wait(settled, until: .now())
        compiling.1.signal(); await active.value; await concurrentUnload.value
        check(!returnedWhileCompiling && !model.isReady(directory: directory) && Probe.shared.counts.1 == 0,
              "unload joins active compilation and releases every synthetic model")

        await start(model, lookup: { directory }).value
        check(model.isReady(directory: directory) && Probe.shared.counts.1 == 1,
              "a new session after unload can prepare normally")
        let loads = Probe.shared.counts.0
        await start(model, lookup: { directory }).value
        check(Probe.shared.counts.0 == loads, "settled preparation reuses the current model")
        model.unload()
        check(!model.isReady(directory: directory) && Probe.shared.counts.1 == 0, "settled unload clears resident state")
        if !failures.isEmpty { print("FAILED \(failures.count) lifecycle checks"); exit(1) }
    }
}
'''.replace('START_FUNCTION', start_function)
# Opt-in test sessions refuse compilation alongside an app/GPU runtime. System ML
# daemons and other CPU-only compiler/check processes are outside that scope.
# Process inventory is forbidden by Xcode's nested target sandbox.
# Test sessions opt in on the host; ordinary public builds allow an open app.
if os.environ.get('TYPHOON_PREFLIGHT_CONTEXT') == 'target-plugin':
    print('NOTE: target sandbox leaves optional runtime inventory to the host', flush=True)
elif os.environ.get('TYPHOON_REQUIRE_IDLE_RUNTIME') == '1':
    processes = subprocess.check_output(['ps', '-axo', 'pid=,comm='], text=True)
    for line in processes.splitlines():
        command = line.split(maxsplit=1)[-1]
        if pathlib.Path(command).name in {'Typhoonminigen', 'TyphoonRuntime', 'typhoon-runtime'} or '/isolated-runtime/' in command:
            raise SystemExit('STOPPED: isolated application runtime is running; wait before compiling')
with tempfile.TemporaryDirectory(prefix='typhoon-sam-lifecycle-') as folder:
    work = pathlib.Path(folder)
    swift = work / 'Checks.swift'
    swift.write_text(source + harness)
    binary = work / 'checks'
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library',
                    '-module-cache-path', os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(work / 'module-cache')), str(swift), '-o', str(binary)], check=True)
    result = subprocess.run([str(binary)], timeout=15)
    raise SystemExit(result.returncode)
