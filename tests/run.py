#!/usr/bin/env python3
"""Small, offline-first entry point for the existing Zig build graph."""
import argparse
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
GROUPS = {
    "focus": "test-focus", "render": "test-render", "interaction": "test-interaction",
    "communication": "test-communication", "streaming": "test-streaming", "app": "test-app",
    "unit": "test-unit", "unit-full": "test-unit-full", "unit-sharded": "test-unit-sharded", "fast": "test-fast",
    **{f"unit-{group}": f"test-unit-{group}" for group in ("ui", "app", "core", "integration", "daemon")},
    "full": "test", "diagnose-stream": "diagnose-stream", "subscription": "test-subscription",
}
MAINTENANCE = ("cache-status", "clean", "clean-all")
COUNTED_GROUPS = {"focus", "render", "unit", "unit-full", "unit-sharded", "fast", "unit-ui", "unit-app", "unit-core", "unit-integration", "unit-daemon"}
STACK_BYTES = 32 * 1024 * 1024
CAP_DROP = "--drop=cap_dac_override,cap_dac_read_search"


def source_hash(root):
    digest = hashlib.sha256()
    paths = [root / "build.zig"]
    for directory in ("src", "tests"):
        base = root / directory
        if base.exists():
            paths.extend(p for p in base.rglob("*") if p.is_file() and "__pycache__" not in p.parts and not p.is_symlink())
    for path in sorted(paths, key=lambda p: p.relative_to(root).as_posix()):
        name = path.relative_to(root).as_posix().encode()
        data = path.read_bytes()
        digest.update(len(name).to_bytes(8, "big") + name + len(data).to_bytes(8, "big") + data)
    return digest.hexdigest()


def parser():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("group", choices=["preflight", *GROUPS, *MAINTENANCE])
    p.add_argument("--dry-run", action="store_true", help="preview clean or clean-all without deleting files")
    p.add_argument("--filter", help="required nonempty substring for focus only")
    p.add_argument("--unit-group", choices=["fast", "ui", "app", "core", "integration", "daemon"], help="optional unit group for focus only")
    p.add_argument("--optimize", choices=["Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"], default="Debug")
    p.add_argument("-j", "--jobs", type=int, default=1)
    return p


def parse_args(argv):
    p = parser()
    args = p.parse_args(argv)
    if args.dry_run and args.group not in ("clean", "clean-all"):
        p.error("--dry-run requires clean or clean-all")
    if args.jobs < 1:
        p.error("jobs must be positive")
    if args.group == "focus":
        if args.filter is None or not args.filter.strip():
            p.error("focus requires a nonempty --filter")
    elif args.filter is not None:
        p.error("--filter is only valid for focus")
    if args.unit_group is not None and args.group != "focus":
        p.error("--unit-group is only valid for focus")
    return args


def command_for(args):
    command = ["zig", "build", GROUPS[args.group], f"-j{args.jobs}", "-Doptimize=" + args.optimize, "--summary", "all"]
    if args.group == "focus":
        command.append("-Dtest-filter=" + args.filter)
        if args.unit_group:
            command.append("-Dtest-group=" + args.unit_group)
    return command


def normalized_command(command, euid=None, which=shutil.which, limits=None):
    """Prepare only test children; preflight never calls this function."""
    if limits is None:
        limits = resource.getrlimit(resource.RLIMIT_STACK)
    _, hard = limits
    if hard != resource.RLIM_INFINITY and hard < STACK_BYTES:
        raise RuntimeError("stack hard limit is below required 32 MiB")
    if euid is None:
        euid = os.geteuid()
    if euid == 0:
        capsh = which("capsh")
        if not capsh:
            raise RuntimeError("capsh is required for root-run permission fixtures")
        # The command and each argument are positional parameters, never shell text.
        return [capsh, CAP_DROP, "--", "-c", 'exec "$@"', "thin-test", *command]
    return command


def set_child_stack():
    _, hard = resource.getrlimit(resource.RLIMIT_STACK)
    resource.setrlimit(resource.RLIMIT_STACK, (STACK_BYTES, hard))


def classify(code, text, focus=False, counted=False, required_runs=0):
    text = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", text)
    if code != 0:
        if re.search(r"\berror\.NoMatchingProductTests\b", text):
            return "no_matching_tests"
        if re.search(r"^FAIL application acceptance:", text, re.MULTILINE):
            return "fixture_failure"
        if re.search(r"(?i)(TestExpectedEqual|test .* failed|assertion.*failed|test failure|\b\d+ tests? failed\b|run test [^\n]*\b[1-9]\d* fail\b)", text):
            return "assertion_failure"
        return "build_or_infrastructure_or_unknown"
    # Progress/diagnostic trees may precede the final build summary. Only
    # that final summary is authoritative evidence for a successful command.
    evidence = text.rsplit("Build Summary:", 1)[-1]
    # A cached test result is not evidence that cases actually ran now.
    nodes = re.findall(r"(?m)^[ \t│|├└─+`\\-]*run test\b([^\n]*)", evidence)
    if any(re.search(r"\bcached\b", node) for node in nodes):
        return "no_positive_test_evidence"
    if focus or counted or required_runs:
        if any(re.match(r"\s+(?:\[[^]\n]+\]\s+)?0 pass\b", node) for node in nodes):
            return "no_positive_test_evidence"
    if required_runs:
        expected = {"fast", "ui", "app", "core", "integration", "daemon"}
        executed = set()
        for node in nodes:
            result = re.match(r"\s+\[([^]\n]+)\]\s+([1-9]\d*) pass\b", node)
            if not result or result[1] not in expected or result[1] in executed or re.search(r"\b[1-9]\d* fail\b", node):
                return "no_positive_test_evidence"
            executed.add(result[1])
        if executed != expected or len(executed) != required_runs:
            return "no_positive_test_evidence"
    if focus or counted:
        counts = re.findall(r"\b(\d+)/(\d+) tests? passed\b", evidence)
        if not any(int(passed) > 0 and (int(passed) == int(total) if focus else int(passed) <= int(total)) for passed, total in counts):
            return "no_positive_test_evidence"
    return "passed"


def python_syntax(root):
    for p in sorted((root / "tests").rglob("*.py")):
        if "__pycache__" not in p.parts:
            ast.parse(p.read_bytes(), filename=str(p.relative_to(root)))


def run(argv=None, root=ROOT, executor=subprocess.run, *, cache_dir=None):
    args = parse_args(argv)
    root = Path(root)
    log_root = root / ".zig-cache" / "workflow"
    log_root.mkdir(parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix=args.group + "-", dir=log_root))
    log_path = run_dir / "stage.log"
    summary_path = run_dir / "summary.json"
    before = source_hash(root)
    stages = []
    outputs = []

    def stage(name, command, action):
        print("stage:", name, "command:", subprocess.list2cmdline(command), flush=True)
        start = time.monotonic()
        try:
            code, output = action()
        except (OSError, SyntaxError, UnicodeError, RuntimeError, subprocess.SubprocessError) as exc:
            code, output = 127, str(exc) + "\n"
        stages.append({"stage": name, "command": command, "duration_seconds": time.monotonic() - start, "exit_code": code})
        outputs.append("== " + name + " ==\n" + output)
        return code, output

    def execute(command, **kwargs):
        result = executor(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", check=False, **kwargs)
        return result.returncode, result.stdout or ""

    if args.group == "preflight":
        def check_python():
            python_syntax(root)
            return 0, "Python AST syntax check passed\n"
        code, output = stage("python-syntax", ["python-ast.parse", "tests/**/*.py"], check_python)
        if code == 0:
            cmd = ["zig", "fmt", "--check", "build.zig", "src", "tests"]
            code, output = stage("zig-format", cmd, lambda: execute(cmd))
        if code == 0:
            for path in sorted((root / "tests").rglob("*.mjs")):
                cmd = ["node", "--check", path.relative_to(root).as_posix()]
                code, output = stage("node-syntax", cmd, lambda: execute(cmd))
                if code != 0:
                    break
        status = "passed" if code == 0 else "build_or_infrastructure_or_unknown"
    else:
        command = command_for(args)
        if cache_dir is not None:
            command.extend(['--cache-dir', str(cache_dir)])
        if args.group == "diagnose-stream":
            command.extend(["--", str(run_dir / "report.json")])
        try:
            command = normalized_command(command)
        except RuntimeError as exc:
            def failed_normalization():
                raise RuntimeError(str(exc))
            # Execute inside the exception scope so its message remains available.
            code, output = stage("normalization", command, failed_normalization)
        else:
            code, output = stage(args.group, command, lambda: execute(command, preexec_fn=set_child_stack))
        status = classify(code, output, args.group == "focus", args.group in COUNTED_GROUPS, required_runs=6 if args.group == "unit-sharded" else 0)
        if args.group == "diagnose-stream" and status == "passed":
            if (run_dir / "report.json").is_file():
                print("report:", run_dir / "report.json", flush=True)
            else:
                status = "missing_report"

    # Surface the advisory timing result without changing the fixture exit code
    # (including any functional failure after the measurement).
    for output in outputs:
        for line in output.splitlines():
            if line.startswith('STREAM_LATENCY '):
                print(line, flush=True)
    log_path.write_text("\n".join(outputs), encoding="utf-8")
    try:
        after = source_hash(root)
        if before != after:
            status = "source_changed"
    except OSError as exc:
        after = None
        status = "source_hash_error"
        with log_path.open("a", encoding="utf-8") as f:
            f.write("\nsource hashing failed: " + str(exc) + "\n")
    summary = {"stage": args.group, "stages": stages, "status": status, "source_hash_before": before, "source_hash_after": after, "log": str(log_path.relative_to(root))}
    summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("status:", status, "log:", log_path, "summary:", summary_path, flush=True)
    return 0 if status == "passed" else 1


def main(argv):
    args = parse_args(argv)
    sys.dont_write_bytecode = True
    from tools import artifacts, build_cache
    if args.group in MAINTENANCE:
        try:
            if args.group != "cache-status":
                build_cache.clean_builds(ROOT, args.group, args.dry_run)
                artifacts.prune(ROOT, clear=args.group == "clean-all", dry_run=args.dry_run)
            artifacts.status(ROOT)
            return 0
        except build_cache.ERRORS as exc:
            build_cache.cleanup_error(exc)
            return 1
    artifacts.maintain(ROOT)
    try:
        if args.group == 'preflight':
            return run(argv)
        with build_cache.managed(ROOT) as cache_dir:
            return run(argv, cache_dir=cache_dir)
    finally:
        artifacts.maintain(ROOT)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
