"""Exercise production vision selection/lifecycle with CPU-only, in-memory dependencies."""
import pathlib
import os
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
sources = root / "Sources/Typhoonminigen"


def method(source, declaration):
    """Copy the current production method verbatim, including its complete body."""
    start = source.index(declaration)
    brace = source.index("{", start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


engine = (sources / "Services/FluxEngine.swift").read_text()
methods = "\n".join(method(engine, declaration) for declaration in (
    "func endExternalOperation(_ owner: UUID)",
    "func beginVisionOperation() async -> UUID?",
    "func beginExternalOperation() -> UUID?",
    "func freeMemory() async -> Bool",
    "private func tearDown() async",
))
engine_harness = """
actor EngineHarness {
    var pipeline: PipelineStub?
    var loadedTier: String? = "synthetic"
    var loadedQuant: String? = "synthetic"
    var loadedSelection: String? = "synthetic"
    var appliedLoRAs = ["synthetic"]
    var busy = false
    var describing = false
    var externalOperation: AppOperationGate.Lease?
    var externalOwner: UUID?
    init(pipeline: PipelineStub?) { self.pipeline = pipeline }
    func setBusy(_ value: Bool) { busy = value }
    func snapshot() -> (Bool, Bool, Bool) { (busy, describing, pipeline != nil) }
    func cleared() -> Bool {
        pipeline == nil && loadedTier == nil && loadedQuant == nil
            && loadedSelection == nil && appliedLoRAs.isEmpty
    }
""" + methods + "\n}\n"

# These checks ensure the production entry points use the tested exclusive claim and
# release it after their success/error handlers. The view models themselves are not run.
generate = (sources / "ViewModels/GenerateViewModel.swift").read_text()
training = (sources / "ViewModels/TrainingViewModel.swift").read_text()
for name in ("func describeReferences()", "func askAboutImage(_ question: String)", "func compareToReference()"):
    body = method(generate, name)
    assert "beginVisionOperation()" in body, name
    assert "await self.engine.endExternalOperation(engineOwner)" in body, name
    assert body.index("beginVisionOperation()") < body.index("DescribeService.") < body.rindex("await self.engine.endExternalOperation(engineOwner)"), name
caption = method(training, "private func runCaptioning(id: UUID, refIDs: [UUID], queueItem: TrainingQueueItem? = nil)")
assert "await self.engine.beginVisionOperation()" in caption
assert "try await DescribeService.loadSelectedModel" in caption
assert caption.index("beginVisionOperation()") < caption.index("DescribeService.loadSelectedModel") < caption.rindex("await self.engine.endExternalOperation(engineOwner)")
# Cancel/Quit must stop the running caption inference at its next token, and never save the
# partial caption a stopped inference returns.
inference = caption[caption.index("withTaskCancellationHandler {"):caption.index("guard let text else")]
assert "onToken: { _ in !stop.isSet }" in inference and "} onCancel: { stop.set() }" in inference
assert inference.rstrip().endswith("try Task.checkCancellation()   // a stopped inference returns a partial caption")
assert "downloadQwen35" not in (sources / "Services/DescribeService.swift").read_text()

with tempfile.TemporaryDirectory(prefix="typhoon-vision-cpu-") as folder:
    work = pathlib.Path(folder)
    # The sole removed import is replaced by explicit stubs. No MLX/engine objects,
    # downloader, AppPaths, real UserDefaults, Keychain or user images are linked.
    service = (sources / "Services/DescribeService.swift").read_text()
    assert service.count("import FluxTextEncoders") == 1
    (work / "DescribeService.swift").write_text(service.replace("import FluxTextEncoders\n", ""))
    (work / "EngineHarness.swift").write_text("import Foundation\n" + engine_harness)
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
        "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "module-cache")),
        str(work / "DescribeService.swift"), str(work / "EngineHarness.swift"),
        str(sources / "Models/VisionModelCatalog.swift"),
        str(sources / "Services/AppOperationGate.swift"),
        str(root / "Tests/VisionModelChecks/VisionServiceChecks.swift"),
        "-o", str(work / "checks"),
    ], check=True)
    subprocess.run([str(work / "checks")], check=True, timeout=60)
