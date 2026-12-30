#!/usr/bin/env python3
"""Run pure models concurrently, then native suites serially in fresh test processes."""
import argparse
from contextlib import nullcontext
import json
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess
import sys
import tempfile
import time

# These suites share NSApplication/responders, native windows, or desktop services.
NATIVE_SUITES = {
    "ArrangementWorkflowTests", "ExportWorkflowTests", "FolderDropTests", "FolderRefreshTests",
    "FolderSidebarAppearanceTests", "InspectorHistogramTests", "InspectorLayoutTests", "JobLogTests",
    "MarkNavigationTests", "MetadataTabNavigationTests", "NativeFolderDropTests", "PreviewNeighborReplayTests",
    "PreviewWindowFramePlacementTests", "RenameWorkflowTests", "ReviewSplitHostTests", "ReviewWindowTests",
    "ShortcutLibraryTests", "TransferLogWorkflowTests",
}


def run(command, path, timeout):
    with path.open("w") as log:
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            log.write("\nQualification runner: bounded process timeout\n")
            return 124


def main(stage):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--serial-models", action="store_true",
                        help="Run model tests serially, including tests of worker deadlines.")
    parser.add_argument("--require-cameras", action="store_true",
                        help="Fail qualification unless each required real-camera test passed.")
    parser.add_argument("--after-ui-log", type=Path)
    arguments = parser.parse_args()
    for source in Path("Tests/FrameReviewAppTests").glob("*.swift"):
        text = source.read_text()
        if re.search(r"\b(NSApplication|NSApp|NSWindow|NSHostingView|NSEvent|NSTextView|NSOpenPanel|NSMenu)\b", text):
            NATIVE_SUITES.update(re.findall(r"(?:struct|class)\s+(\w+Tests)\b", text))
    arguments.output.mkdir(parents=True, exist_ok=True)
    scratch = [] if arguments.skip_build else ["--scratch-path", str(stage / "Build")]
    base = ["swift", "test", "--disable-sandbox", *scratch]
    discovery = arguments.output / "discovery.txt"
    discovery_command = ["swift", "test", "list", "--disable-sandbox", *scratch] + (["--skip-build"] if arguments.skip_build else [])
    # Start the build timeout after waiting. The remaining commands use --skip-build.
    build_lock = runpy.run_path(str(Path(__file__).resolve().parents[1] / "with-build-lock"))["build_lock"]
    with nullcontext() if arguments.skip_build else build_lock():
        if run(discovery_command, discovery, 600):
            sys.exit("Test discovery/build failed; see " + str(discovery))
    suites = sorted(set(re.findall(r"^(FrameReviewAppTests\.\w+)/", discovery.read_text(), re.M)))
    value_suites = {
        "CaptionTemplateInterchangeTests", "CaptionTemplateLibraryValueTests", "CopyPhotoOptionsTests",
        "FilenameFindQueryTests", "OriginalAspectLayoutTests", "PreviewGeometryTests", "ReviewArrangementTests",
        "ReviewCustomSortTests", "ReviewProjectionTests", "ShortcutCatalogTests", "ReviewKeyRouterTests",
    }
    pure = [suite for suite in suites if suite.split(".")[-1] in value_suites and suite.split(".")[-1] not in NATIVE_SUITES]
    native = [suite for suite in suites if suite not in pure]
    results = []
    groups = [("pure-models", "^(FrameReviewCoreTests\\.|(" + "|".join(map(re.escape, pure)) + ")/)", False)]
    groups.insert(0, ("metadata", r"^FrameReviewMetadataTests\.", False))
    groups.insert(1, ("slug-worker", r"^SlugWorkerTests\.", False))
    groups += [(suite.split(".")[-1], "^" + re.escape(suite) + "/", True) for suite in native]
    discovered = re.findall(r"^([A-Za-z0-9_]+Tests\.[^\s/]+/.*)$", discovery.read_text(), re.M)
    unmatched = [test for test in discovered if sum(bool(re.search(pattern, test)) for _, pattern, _ in groups) != 1]
    empty = [group for group, pattern, _ in groups if not any(re.search(pattern, test) for test in discovered)]
    if arguments.require_cameras and "FrameReviewAppTests.ServerSessionTests" not in native:
        sys.exit("Camera qualification requires the server comparison suite.")
    if unmatched or empty or not suites:
        sys.exit(f"Qualification coverage incomplete. Unmatched or duplicated tests {unmatched}, empty groups {empty}.")
    for name, pattern, serial in groups:
        if serial and arguments.after_ui_log:
            deadline = time.monotonic() + 600
            while True:
                text = arguments.after_ui_log.read_text(errors="replace") if arguments.after_ui_log.exists() else ""
                if "** TEST SUCCEEDED **" in text or "** TEST FAILED **" in text:
                    break
                if time.monotonic() >= deadline:
                    sys.exit("UI runner did not finish; native suites were not started")
                time.sleep(1)
        serial = serial or arguments.serial_models
        command = base + ["--skip-build", "--filter", pattern] + (["--no-parallel"] if serial else [])
        path = arguments.output / (name + ".log")
        code = run(command, path, 180)
        if name == "ServerSessionTests" and arguments.require_cameras and code == 0:
            check = Path(__file__).with_name("check-camera-tests.py")
            code = subprocess.run([sys.executable, check, arguments.output / "pure-models.log", path]).returncode
        if code == 0 and not re.search(r"(?:Executed [1-9]\d* tests?|Test run with [1-9]\d* tests?)", path.read_text(errors="replace")):
            print(f"No executed tests for {name}", file=sys.stderr)
            code = 1
        result = {"group": name, "exitCode": code, "log": str(path), "serial": serial}
        results.append(result)
        (arguments.output / "results.json").write_text(json.dumps(results, indent=2) + "\n")
        print(json.dumps(result), flush=True)
    sys.exit(0 if all(result["exitCode"] == 0 for result in results) else 1)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Slug-Models.", dir="/private/tmp") as stage:
        os.environ["TMPDIR"] = stage + "/"
        os.environ["SLUG_TEST_ROOT"] = stage
        main(Path(stage))
