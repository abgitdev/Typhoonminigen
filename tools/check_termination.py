#!/usr/bin/env python3
"""Check quit integration and exercise actual production shutdown code on the CPU."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = "Sources/Typhoonminigen/App/TyphoonminigenApp.swift"
COORDINATOR = "Sources/Typhoonminigen/Services/AppTerminationCoordinator.swift"
GATE = "Sources/Typhoonminigen/Services/AppOperationGate.swift"
PATCH = "patches/0020-generation-termination-cancellation.patch"


def source(path, revision):
    if revision:
        result = subprocess.run(["git", "show", f"{revision}:{path}"], cwd=ROOT,
                                text=True, capture_output=True)
        if result.returncode:
            raise ValueError(f"{path} is absent at {revision}")
        return result.stdout
    return (ROOT / path).read_text()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def integration(revision):
    app = source(APP, revision)
    delegate = app[app.index("    func applicationShouldTerminate("):]
    delegate = delegate[:delegate.index("    /// Re-route")]
    require("return .terminateLater" in delegate and
            "sender.reply(toApplicationShouldTerminate: true)" in delegate and
            "termination.start(cleanup: prepareForTermination" in delegate,
            "quit must defer AppKit termination until coordinator cleanup replies")
    require("_exit(EXIT_SUCCESS)" in delegate,
            "deadline must avoid C++ atexit teardown while a native worker is still alive")
    setup = app[app.index("appDelegate.prepareForTermination ="):]
    setup = setup[:setup.index("appDelegate.installCloseGuard()")]
    ordered = ["AppOperationGate.shared.beginShutdown()", "session.generateVM.cancelForTermination()",
               "session.trainingVM.cancelForTermination()", "while !AppOperationGate.shared.isDrained",
               "await session.releaseModelsForTermination()"]
    offsets = [setup.index(item) for item in ordered]
    require(offsets == sorted(offsets), "quit must close admission, cancel, drain, then release models")
    # Every download/transfer owner reachable at quit is cancelled before the drain loop.
    for owner in ["session.modelsVM.setup.cancelForTermination()", "session.loraVM.cancelURLImport()",
                  "UpscaleService.terminateCurrent()"]:
        require(owner in setup and setup.index("AppOperationGate.shared.beginShutdown()") < setup.index(owner)
                < setup.index("while !AppOperationGate.shared.isDrained"),
                "quit must cancel every download owner before waiting for leases: " + owner)
    controller = source("Sources/Typhoonminigen/ViewModels/ModelSetupController.swift", revision)
    require("func cancelForTermination()" in controller, "model setup has no quit cancellation")
    cancel = controller.split("func cancelForTermination()", 1)[1].split("\n    }", 1)[0]
    for worker in ["enqueueWorker?.cancel()", "worker?.cancel()", "scanWorker?.cancel()",
                   "importWorker?.cancel()", "connectionWorker?.cancel()", "refreshWorker?.cancel()",
                   "cancelSourceWork?()"]:
        require(worker in cancel, "model setup quit leaves a worker running: " + worker)
    lora = source("Sources/Typhoonminigen/ViewModels/LoRAViewModel.swift", revision)
    require("urlTask?.cancel()" in lora.split("func cancelURLImport()", 1)[1].split("\n    }", 1)[0],
            "adapter URL import is not cancellable")
    upscale = source("Sources/Typhoonminigen/Services/UpscaleService.swift", revision)
    terminate = upscale.split("static func terminateCurrent()", 1)[1].split("\n    }", 1)[0]
    require("download?.invalidateAndCancel()" in terminate, "quit leaves the upscaler download running")
    release = app.split("func releaseModelsForTermination() async {", 1)[1].split("private static func startupAlert", 1)[0]
    require("while !(await engine.freeMemory())" in release and
            release.index("while !(await engine.freeMemory())") < release.index("ImagePromptedSegmentation.shared.unload()"),
            "shutdown must join an already-running idle unload before declaring model cleanup complete")
    generate = source("Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift", revision)
    cancellation = generate.split("func cancelForTermination()", 1)[1].split("\n    }", 1)[0]
    require("genTask?.cancel()" in cancellation and "onGenerationIdle = nil" in cancellation,
            "quit must cancel generation and prevent queued restart")
    training = source("Sources/Typhoonminigen/ViewModels/TrainingViewModel.swift", revision)
    require("self.persistFinal(continuing: workLease)" in training and
            "store.updateRuntime(r, continuing: parent)" in training,
            "training final persistence must continue its still-active work lease during shutdown")
    training_store = source("Sources/Typhoonminigen/Services/TrainingStore.swift", revision)
    require("try mutateRun(run.id, continuing: parent)" in training_store and
            "try transaction(continuing: parent)" in training_store and
            "AppOperationGate.shared.beginOperation(continuing: parent)" in training_store,
            "training terminal updates must propagate their active lease through the storage transaction")
    system = source("Sources/Typhoonminigen/ViewModels/SystemViewModel.swift", revision)
    removal_quit = system.split("DispatchQueue.main.asyncAfter(deadline: .now() + delay)", 1)[1]
    removal_order = ["AppOperationGate.shared.beginShutdown()", "self?.maintenanceLease?.finish()",
                     "self?.maintenanceLease = nil", "self?.bypassQuitGuard?()", "NSApplication.shared.terminate(nil)"]
    positions = [removal_quit.index(item) for item in removal_order]
    require(positions == sorted(positions),
            "Remove all data must close admission before releasing maintenance and requesting quit")
    patch = source(PATCH, revision)
    added = "\n".join(line[1:] for line in patch.splitlines()
                      if line.startswith("+") and not line.startswith("+++"))
    require(added.count("try Task.checkCancellation()") >= 3 and
            "+            guard regionConfiguration != nil else { return }" in patch,
            "general-mode generation cancellation must precede the Region-only guard and cover I2I loops")
    # Verify the dependency being compiled, as well as the distributable patch.
    if not revision:
        pipeline = (ROOT.parent / "flux-2-swift-mlx-patched/Sources/Flux2Core/Pipeline/Flux2Pipeline.swift").read_text()
        checkpoint = pipeline.split("let checkRegion: @Sendable () throws -> Void = {", 1)[1].split("\n        }", 1)[0]
        require(checkpoint.index("try Task.checkCancellation()") < checkpoint.index("guard regionConfiguration"),
                "materialized dependency skips cancellation outside Region mode")
        loops = re.findall(r"for stepIdx in (?:1|0)\.\.<\(scheduler\.sigmas\.count - 1\) \{\s*try Task\.checkCancellation\(\)", pipeline)
        require(len(loops) >= 3, "materialized I2I denoising loops lack cancellation checkpoints")
    print("PASS termination integration: terminateLater, cancellation, admission/drain ordering, training final writes, removal handoff and general-mode checkpoints")
    print("PASS termination download owners: model setup workers, adapter URL import and upscaler download cancelled before the drain")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", help="Inspect tracked source at this git revision for FAIL-before evidence")
    parser.add_argument("--structural-only", action="store_true", help="Skip the CPU Swift runtime harness")
    options = parser.parse_args()
    try:
        integration(options.revision)
        if options.structural_only:
            return
        with tempfile.TemporaryDirectory(prefix="typhoon-termination-") as temporary:
            folder = Path(temporary)
            files = []
            for path in (COORDINATOR, GATE):
                target = folder / Path(path).name
                target.write_text(source(path, options.revision))
                files.append(str(target))
            binary = folder / "termination-checks"
            command = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                       "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(folder / "module-cache")),
                       *files, str(ROOT / "Tests/AuditChecks/TerminationChecks.swift"), "-o", str(binary)]
            subprocess.run(command, check=True, timeout=90)
            subprocess.run([str(binary)], check=True, timeout=10)
    except (ValueError, IndexError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Termination check failed: {error}") from error


if __name__ == "__main__":
    main()
