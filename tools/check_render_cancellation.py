#!/usr/bin/env python3
"""Exercise exact production queue/Stop methods with a CPU-only safe-step carrier."""
from pathlib import Path
import os
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
vm = (ROOT / "Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift").read_text()
queue = vm[vm.index("    private func startQueue() {"):vm.index("    /// Run ONE queue item")]
stop = vm[vm.index("    var isRenderingRegion: Bool {"):vm.index("    /// Quit cancels")]
catch_start = vm.index("        } catch is CancellationError {", vm.index("    private func runOne("))
catch_end = vm.index("        } catch {", catch_start)
cancel_catch = vm[catch_start + len("        } catch is CancellationError {\n"):catch_end]
error_catch = vm[catch_end + len("        } catch {\n"):vm.index("        }\n    }\n", catch_end)]
preflight = vm.index("        catch {\n", vm.index("try ExternalModels.requireGenerationSources(item.request)"))
source_catch = vm[preflight + len("        catch {\n"):vm.index("        }\n        generationEpoch += 1", preflight)]
fixture = (ROOT / "Tests/ImageEditChecks/RenderCancellationChecks.swift").read_text()
fixture = fixture.replace("// PRODUCTION_QUEUE_METHODS", queue + stop)
fixture = fixture.replace("// PRODUCTION_CANCEL_CATCH", cancel_catch)
fixture = fixture.replace("// PRODUCTION_ERROR_CATCH", error_catch)
fixture = fixture.replace("// PRODUCTION_SOURCE_CATCH", source_catch)
completion_guard = "if request.regionComposition != nil { try Task.checkCancellation() }"
assert vm.count(completion_guard) == 1
fixture = fixture.replace("// PRODUCTION_COMPLETION_GUARD", completion_guard)
with tempfile.TemporaryDirectory(prefix="typhoon-render-cancel-") as folder:
    work = Path(folder)
    source = work / "RenderCancellationChecks.swift"
    source.write_text(fixture)
    subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library",
                    "-target", f"{platform.machine()}-apple-macos14.0", "-module-cache-path",
                    os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "cache")),
                    str(ROOT / "Sources/Typhoonminigen/Services/AppOperationGate.swift"),
                    str(source), "-o", str(work / "checks")], check=True, cwd=ROOT)
    subprocess.run([str(work / "checks")], check=True, cwd=ROOT)
