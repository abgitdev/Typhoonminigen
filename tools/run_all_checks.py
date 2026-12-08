#!/usr/bin/env python3
"""Run the repository's checks against existing build artifacts from a local checkout."""

import argparse
from collections import Counter, deque
from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time
from typing import Optional


ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "tools"
LOCAL = ROOT / ".local-work"
DEFAULT_DERIVED_DATA = ROOT / ".build-xcode"
FAILURES = {"failed", "timeout", "blocked"}
TAIL_LINES = 20


@dataclass(frozen=True)
class Check:
    args: tuple = ()
    model_args: Optional[tuple] = None
    needs_models: str = ""
    coverage: str = ""
    fixed_derived_data: bool = False
    timeout: int = 300


# Review new checks before adding them here. Some opt-in modes launch an app,
# contact a service, or touch data outside a synthetic fixture.
CHECKS = {
    "check_app_architecture.py": Check(("--build-log", "{build_log}"), fixed_derived_data=True, timeout=480),
    "check_architecture.py": Check(),
    "check_audit_inputs.py": Check(),
    "check_build_gates.py": Check(),
    "check_build_preflight.sh": Check(timeout=900),
    "check_card_editor_ui.py": Check(
        ("--compile-only",), ("{evidence}",), coverage="Compile only. Use --with-models for UI snapshots."),
    "check_character_integration.py": Check(),
    "check_character_sheet.sh": Check(),
    "check_checkpoint_lifetime.py": Check(
        ("--build-log", "{build_log}"), fixed_derived_data=True,
        needs_models="The MLX checkpoint fixture evaluates arrays on the default GPU stream."),
    "check_direct_build_gate.py": Check(("--output-dir", "{evidence}")),
    "check_editor_lifecycle_regressions.py": Check(),
    "check_external_engine.py": Check(("--build-log", "{build_log}"), fixed_derived_data=True),
    "check_external_models.sh": Check(),
    "check_generation_receipts.py": Check(("--build-log", "{build_log}"), fixed_derived_data=True, timeout=480),
    "check_hf_credentials.py": Check(),
    "check_image_edit.sh": Check(),
    "check_image_edit_integration.py": Check(),
    "check_image_viewport.sh": Check(),
    "check_image_viewport_lifecycle.py": Check(),
    "check_image_workspace.sh": Check(),
    "check_imported_presets.sh": Check(
        ("{evidence}", "", "--cpu-only"), ("{evidence}",),
        coverage="Catalog, preview files and persistence. Use --with-models for UI snapshots."),
    "check_language_preferences.sh": Check(),
    "check_loader_lifecycle.py": Check(),
    "check_localizations.py": Check(),
    "check_lora_architecture.py": Check(("--build-log", "{build_log}"), fixed_derived_data=True),
    "check_lora_validation.sh": Check(),
    "check_mask_responsiveness.py": Check(),
    "check_migration_volume.py": Check(),
    "check_mistral_fuses.sh": Check(),
    "check_model_profiles.py": Check(
        ("--build-log", "{build_log}"), ("--build-log", "{build_log}", "--render"),
        coverage="Synthetic model profiles. Use --with-models for UI snapshots.", fixed_derived_data=True),
    "check_model_setup.py": Check(
        ("--build-log", "{build_log}", "--output", "{evidence}", "--window-free"),
        ("--build-log", "{build_log}", "--output", "{evidence}"), fixed_derived_data=True,
        coverage="Window-free setup and storage checks. Use --with-models for UI snapshots and MLX preflight."),
    "check_native_preferences.py": Check(coverage="Static checks and native constructor probes."),
    "check_owner_rendered_cards.py": Check(
        ("--build-log", "{build_log}", "--output-dir", "{evidence}"), fixed_derived_data=True, timeout=480),
    "check_presentation.sh": Check(
        ("{evidence}",), needs_models="The presentation fixture requires AppKit/SwiftUI window snapshots."),
    "check_privacy_deletion.py": Check(
        ("--build-log", "{build_log}", "--output-dir", "{evidence}"), fixed_derived_data=True, timeout=480),
    "check_process_lifecycle.py": Check(),
    "check_reference_conditioning.py": Check(("--build-log", "{build_log}"), fixed_derived_data=True),
    "check_release_privacy.py": Check(("--self-test",)),
    "check_render_cancellation.py": Check(),
    "check_sam_lifecycle.py": Check(),
    "check_storage_review.py": Check(),
    "check_telemetry_sampling.py": Check(),
    "check_termination.py": Check(),
    "check_third_party_notices.py": Check(("--derived-data", "{derived_data}")),
    "check_training_dop.py": Check(("--build-log", "{build_log}", "--derived-data", "{derived_data}")),
    "check_training_ownership.py": Check(),
    "check_typed_sizes.py": Check(),
    "check_ui_contrast.py": Check(),
    "check_ux.py": Check(
        ("--build-log", "{build_log}"), ("--build-log", "{build_log}", "--run-cpu-ui"),
        coverage="Compile and prepare the fixture. Use --with-models for runtime UI snapshots.",
        fixed_derived_data=True, timeout=480),
    "check_vision_service.py": Check(),
}


def discover_checks():
    return sorted(path for path in TOOLS.glob("check_*")
                  if path.is_file() and path.suffix in {".sh", ".py"})


def select_checks(paths, names, parser):
    if not names:
        return paths
    requested = set()
    for name in names:
        name = name.removeprefix("tools/")
        matches = [path for path in paths
                   if name in {path.name, path.stem, path.stem.removeprefix("check_")}]
        if not matches:
            parser.error(f"Unknown check: {name}. Use --list to see available checks.")
        if len(matches) > 1:
            parser.error(f"Ambiguous check: {name}. Use the full filename.")
        requested.add(matches[0])
    return [path for path in paths if path in requested]


def newest_build_log():
    logs = [path for path in (LOCAL / "build-logs").glob("*.log") if path.is_file()]
    return max(logs, key=lambda path: (path.stat().st_mtime_ns, path.name), default=None)


def recorded_build_products(build_log):
    if build_log is None or not build_log.is_file():
        return set()
    products = set()
    with build_log.open(encoding="utf-8", errors="replace") as log:
        for line in log:
            if "swiftc" not in line or "-module-name Typhoonminigen " not in line:
                continue
            try:
                tokens = shlex.split(line)
            except ValueError:
                continue
            for option, value in zip(tokens, tokens[1:]):
                path = Path(value)
                if option == "-I" and path.is_absolute() and path.parts[-3:-1] == ("Build", "Products"):
                    products.add(path.resolve())
    return products


def display_path(path):
    if path is None:
        return None
    return str(path.relative_to(ROOT) if path.is_relative_to(ROOT) else path)


def category(check):
    if check is None:
        return "unconfigured"
    return "needs-models" if check.needs_models else "standard"


def print_table(headers, rows):
    widths = [max(len(value) for value in column) for column in zip(headers, *rows)]
    for row in [headers, tuple("-" * width for width in widths), *rows]:
        print("  ".join(value.ljust(width) for value, width in zip(row, widths)).rstrip())


def run_command(command, log_path, timeout, environment):
    with log_path.open("wb") as log:
        try:
            process = subprocess.Popen(command, cwd=ROOT, env=environment,
                                       stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        except OSError as error:
            log.write(f"Could not start check: {error}\n".encode())
            return "blocked", None, str(error)
        try:
            code = process.wait(timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
            # Swift compiler invocations spawn children. Stop the whole check.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            code = process.wait()
            if isinstance(error, KeyboardInterrupt):
                raise
            return "timeout", code, f"Exceeded the {timeout}s timeout"
    return ("passed" if code == 0 else "failed"), code, ""


def run_check(path, check, options, values, log_dir, environment, stopped):
    result = {
        "name": path.name,
        "category": category(check),
        "status": "not-run",
        "exit_code": None,
        "duration_seconds": 0,
        "command": None,
        "output_log": None,
        "output_tail": [],
    }
    if stopped:
        return dict(result, reason="Stopped after an earlier failure (--no-keep-going)")
    if check is None:
        return dict(result, status="blocked", reason="Review and configure this new check in CHECKS")
    if check.needs_models and not options.with_models:
        return dict(result, status="skipped", reason=check.needs_models)

    args = check.args
    if options.with_models and check.model_args is not None:
        args = check.model_args
    elif check.coverage:
        result["coverage"] = check.coverage
    if "{build_log}" in args and (values["build_log"] is None or not values["build_log"].is_file()):
        reason = "No build log found in .local-work/build-logs" if values["build_log"] is None else "Build log does not exist"
        return dict(result, status="blocked", reason=reason)
    if check.fixed_derived_data and values["derived_data"] != DEFAULT_DERIVED_DATA.resolve():
        return dict(result, status="blocked", reason="This script hardcodes .build-xcode. Select that directory and its matching log.")
    if "{build_log}" in args and values["recorded_products"]:
        expected = (values["derived_data"] / "Build/Products/Release").resolve()
        if values["recorded_products"] != {expected}:
            return dict(result, status="blocked", reason=f"The build log does not match the selected Release products at {display_path(expected)}")

    check_values = dict(values, evidence=values["evidence"] / path.stem)
    parameters = [argument.format_map(check_values) for argument in args]
    if path.name in {"check_release_privacy.py", "check_third_party_notices.py"}:
        bundle = values["derived_data"] / "Build/Products/Release/Typhoonminigen.app"
        if bundle.is_dir():
            parameters += ["--bundle", str(bundle)]
        elif path.name == "check_release_privacy.py":
            result["coverage"] = "Fixture and logging checks. The package scan requires an app bundle in the Release products."
    interpreter = "/bin/bash" if path.suffix == ".sh" else sys.executable
    command = [interpreter, str(path.relative_to(ROOT)), *parameters]
    log_path = log_dir / (path.name + ".log")
    start = time.monotonic()
    status, code, reason = run_command(command, log_path, check.timeout, environment)
    duration = round(time.monotonic() - start, 3)
    with log_path.open(encoding="utf-8", errors="replace") as log:
        tail = [line.rstrip("\n") for line in deque(log, maxlen=TAIL_LINES)]
    result.update(status=status, exit_code=code, duration_seconds=duration, command=command,
                  output_log=display_path(log_path), output_tail=tail, timeout_seconds=check.timeout)
    if reason:
        result["reason"] = reason
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="List discovered checks without running them")
    parser.add_argument("--only", nargs="+", metavar="NAME", help="Run just these filenames, stems, or short names")
    parser.add_argument("--derived-data", type=Path, default=DEFAULT_DERIVED_DATA, help="Release derived data (default: .build-xcode)")
    parser.add_argument("--build-log", type=Path, help="Release build log (default: newest .log in .local-work/build-logs)")
    parser.add_argument("--output-dir", type=Path, help="Results directory (default: .local-work/check-runs/<timestamp>)")
    parser.add_argument("--keep-going", action=argparse.BooleanOptionalAction, default=True, help="Continue after a failure")
    parser.add_argument("--with-models", action="store_true", help="Include GPU and graphics-dependent fixtures")
    options = parser.parse_args()
    paths = select_checks(discover_checks(), options.only, parser)
    if not paths:
        parser.error("No check_*.sh or check_*.py scripts found")
    if options.list:
        rows = []
        for path in paths:
            check = CHECKS.get(path.name)
            detail = (check.needs_models or check.coverage) if check else "Invocation needs review"
            rows.append((path.name, category(check), detail))
        print_table(("Check", "Category", "Default coverage"), rows)
        return 0

    timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    run_root = LOCAL / "check-runs"
    output = (options.output_dir or run_root / timestamp).resolve()
    output.mkdir(parents=True, exist_ok=True)
    log_dir = output / ("logs-" + timestamp)
    log_dir.mkdir()
    # Privacy and rendered-card checks require ignored evidence under this checkout.
    evidence = output if output.is_relative_to(LOCAL.resolve()) else run_root.resolve() / timestamp
    build_log = options.build_log.resolve() if options.build_log else newest_build_log()
    values = {
        "build_log": build_log,
        "derived_data": options.derived_data.resolve(),
        "evidence": evidence / ("evidence-" + timestamp),
        "recorded_products": recorded_build_products(build_log),
    }
    results = []
    stopped = False
    environment = os.environ.copy()
    environment.pop("TYPHOON_PREFLIGHT_CONTEXT", None)
    environment.pop("TYPHOON_SEGMENTATION_FIXTURE", None)
    environment["PYTHONDONTWRITEBYTECODE"] = "1"
    with tempfile.TemporaryDirectory(prefix="typhoon-check-module-cache-") as cache:
        environment["TYPHOON_CHECK_MODULE_CACHE"] = cache
        for index, path in enumerate(paths, 1):
            print(f"[{index}/{len(paths)}] {path.name}", file=sys.stderr, flush=True)
            result = run_check(path, CHECKS.get(path.name), options, values, log_dir, environment, stopped)
            results.append(result)
            stopped = stopped or (not options.keep_going and result["status"] in FAILURES)

    summary = dict(Counter(result["status"] for result in results))
    report = {
        "schema_version": 1,
        "started_at_utc": timestamp,
        "derived_data": display_path(values["derived_data"]),
        "build_log": display_path(values["build_log"]),
        "with_models": options.with_models,
        "keep_going": options.keep_going,
        "summary": summary,
        "checks": results,
    }
    pending = log_dir / "results.json"
    pending.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    destination = output / "results.json"
    pending.replace(destination)
    rows = [(r["name"], r["status"], str(r["exit_code"]) if r["exit_code"] is not None else "-",
             f'{r["duration_seconds"]:.2f}', r.get("reason", "")) for r in results]
    print_table(("Check", "Status", "Exit", "Seconds", "Detail"), rows)
    print("\n" + ", ".join(f"{count} {status}" for status, count in sorted(summary.items())))
    print(f"JSON results: {display_path(destination)}")
    return int(any(summary.get(status) for status in FAILURES))


if __name__ == "__main__":
    sys.exit(main())
