#!/usr/bin/env python3
"""Check this host's Diskit build environment.

Detects the platform (macOS, Linux or Windows) and checks the requirements that
build-requirements.json, beside this script, lists for it and for every
platform: tools and their versions, files and directories, pkg-config modules,
CMake packages and command output. It only reads; it installs and configures
nothing. Run from anywhere:

    python3 src/tools/check-build-env.py           # build requirements
    python3 src/tools/check-build-env.py --tests   # and test requirements
    python3 src/tools/check-build-env.py --arm64   # and the Windows ARM64 app's
    python3 src/tools/check-build-env.py --self-test

Exit 0 when every build requirement is met, 1 when one is missing, 2 when the
requirements file cannot be read. Missing test requirements are warnings and
never change the exit status.
"""

import argparse
import glob
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REQUIREMENTS = Path(__file__).resolve().with_name("build-requirements.json")
PLATFORMS = ("macos", "linux", "windows")
KINDS = {"path": "paths", "tool": "names", "command": "run", "pkgconfig": "module", "cmake-package": "package"}
TIMEOUT = 30


class RequirementsError(Exception):
    pass


def host_platform():
    return {"darwin": "macos", "win32": "windows", "cygwin": "windows"}.get(
        sys.platform, "linux" if sys.platform.startswith("linux") else sys.platform)


def run_capture(argv):
    """(exit status, combined output) of argv, or (None, why) when it cannot run."""
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=TIMEOUT, errors="replace")
    except FileNotFoundError:
        return None, f"{argv[0]} not found"
    except PermissionError as exc:
        return None, f"{argv[0]} cannot run: {exc.strerror}"
    except subprocess.TimeoutExpired:
        return None, f"{argv[0]} did not finish within {TIMEOUT} s"
    except OSError as exc:
        return None, f"{argv[0]} cannot run: {exc}"
    return done.returncode, (done.stdout or "") + (done.stderr or "")


def version_tuple(text):
    return tuple(int(part) for part in re.findall(r"\d+", text))


def in_range(found, entry):
    """'' when found is within entry's min (inclusive) and below (exclusive), else why not."""
    version = version_tuple(found)
    if entry.get("min") and version < version_tuple(entry["min"]):
        return f"{found} is older than {entry['min']}"
    if entry.get("below") and version >= version_tuple(entry["below"]):
        return f"{found} is not below {entry['below']}"
    return ""


def expand(text):
    return os.path.expanduser(os.path.expandvars(text))


def check_path(entry, root):
    wanted = entry.get("type")
    found, missing = [], []
    for raw in entry["paths"]:
        path = expand(raw)
        pattern = path if os.path.isabs(path) else str(root / path)
        hits = [hit for hit in sorted(glob.glob(pattern))
                if not wanted or (wanted == "dir" and os.path.isdir(hit)) or (wanted == "file" and os.path.isfile(hit))]
        (found if hits else missing).append(os.path.normpath(hits[0]) if hits else (path if os.path.isabs(path) else raw))
        if hits and not entry.get("all"):
            return True, os.path.normpath(hits[0])
    if entry.get("all") and not missing:
        return True, f"{len(found)} present"
    kind = f"{wanted} " if wanted else ""
    return False, f"no {kind}" + ("at " if entry.get("all") else "at any of ") + ", ".join(missing)


def check_version(argv, spec):
    status, output = run_capture(argv)
    if status is None:
        return False, output
    match = re.search(spec["pattern"], output)
    if not match:
        return False, f"{' '.join(argv)} exited {status} without a match for {spec['pattern']!r}: {output.strip()[:200]!r}"
    problem = in_range(match.group(1), spec)
    return not problem, problem or match.group(1)


def check_tool(entry, root):
    for name in entry["names"]:
        path = shutil.which(expand(name))
        if not path:
            continue
        if "version" not in entry:
            return True, path
        ok, detail = check_version([path] + entry["version"]["args"], entry["version"])
        return ok, f"{path}: {detail}"
    return False, f"none of {', '.join(entry['names'])} on PATH"


def check_command(entry, root):
    argv = [expand(part) for part in entry["run"]]
    return check_version(argv, entry)


def check_pkgconfig(entry, root):
    tool = next((path for path in map(shutil.which, ("pkg-config", "pkgconf")) if path), None)
    if not tool:
        return False, "pkg-config is not on PATH"
    status, output = run_capture([tool, "--modversion", entry["module"]])
    if status is None:
        return False, output
    if status != 0:
        return False, f"pkg-config has no {entry['module']}: {output.strip()[:200]}"
    found = output.strip().splitlines()[0] if output.strip() else ""
    problem = in_range(found, entry)
    return not problem, problem or found


def cmake_prefixes():
    prefixes = [part for part in os.environ.get("CMAKE_PREFIX_PATH", "").split(os.pathsep) if part]
    return prefixes + ["/usr", "/usr/local"]


def check_cmake_package(entry, root):
    name = entry["package"]
    for prefix in cmake_prefixes():
        for folder in ("lib/cmake", "lib64/cmake", "lib/*/cmake", "share/cmake"):
            for directory in sorted(glob.glob(os.path.join(prefix, folder, name))):
                if not any(os.path.isfile(os.path.join(directory, f))
                           for f in (f"{name}Config.cmake", f"{name.lower()}-config.cmake")):
                    continue
                found = ""
                for version_file in sorted(glob.glob(os.path.join(directory, f"{name}ConfigVersion*.cmake")) +
                                           glob.glob(os.path.join(directory, f"{name.lower()}-config-version.cmake"))):
                    try:
                        text = Path(version_file).read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        continue
                    match = re.search(r'PACKAGE_VERSION\s+"([^"]+)"', text)
                    if match:
                        found = match.group(1)
                        break
                if entry.get("min") and not found:
                    return False, f"{directory}: no version recorded, {entry['min']} or newer is required"
                problem = in_range(found, entry) if found else ""
                return not problem, problem or f"{directory}" + (f" ({found})" if found else "")
    return False, f"no {name}Config.cmake under {', '.join(cmake_prefixes())}"


CHECKS = {"path": check_path, "tool": check_tool, "command": check_command,
          "pkgconfig": check_pkgconfig, "cmake-package": check_cmake_package}


def label(entry):
    return entry.get("name") or entry.get("module") or entry.get("package") or entry["kind"]


def load(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except OSError as exc:
        raise RequirementsError(f"cannot read {path}: {exc.strerror or exc}") from exc
    except ValueError as exc:
        raise RequirementsError(f"{path} is not valid JSON: {exc}") from exc
    platforms = data.get("platforms") if isinstance(data, dict) else None
    if not isinstance(platforms, dict):
        raise RequirementsError(f"{path}: no \"platforms\" object")
    problems = []
    for name, groups in platforms.items():
        if name not in PLATFORMS + ("all",):
            problems.append(f"unknown platform {name!r}")
            continue
        for group in ("build", "arm64", "tests"):
            for index, entry in enumerate(groups.get(group, [])):
                where = f"{name}.{group}[{index}]"
                kind = entry.get("kind") if isinstance(entry, dict) else None
                if kind not in KINDS:
                    problems.append(f"{where}: unknown kind {kind!r}")
                elif not entry.get(KINDS[kind]):
                    problems.append(f"{where} ({kind}): needs {KINDS[kind]!r}")
                elif kind in ("command",) and "pattern" not in entry:
                    problems.append(f"{where} (command): needs 'pattern'")
                elif kind == "tool" and "version" in entry and not {"args", "pattern"} <= set(entry["version"]):
                    problems.append(f"{where} (tool): version needs 'args' and 'pattern'")
    if problems:
        raise RequirementsError(f"{path}: " + "; ".join(problems))
    return platforms


def evaluate(platforms, host, tests, root=ROOT, out=print, arm64=False):
    """Print each requirement's result; return (missing build, missing tests)."""
    missing = {"build": 0, "tests": 0}
    for group in ["build"] + ["arm64"] * arm64 + ["tests"] * tests:
        out({"build": "Build", "arm64": "ARM64 build", "tests": "Test"}[group] + " requirements:")
        for source in ("all", host):
            for entry in platforms.get(source, {}).get(group, []):
                ok, detail = CHECKS[entry["kind"]](entry, root)
                state = "ok" if ok else ("warning" if group == "tests" else "MISSING")
                out(f"  {state:8} {label(entry)}: {detail}")
                if not ok:
                    missing["tests" if group == "tests" else "build"] += 1
                    if entry.get("note"):
                        out(f"           {entry['note']}")
    return missing["build"], missing["tests"]


def summary(missing_build, missing_tests, tests):
    lines = ["Build requirements met." if not missing_build else
             f"{missing_build} build requirement(s) missing: the build will not succeed on this host until they are met."]
    if tests:
        lines.append("Test requirements met." if not missing_tests else
                     f"{missing_tests} test requirement(s) missing (not fatal; the build does not need them).")
    return " ".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check this host's Diskit build environment.")
    parser.add_argument("--tests", action="store_true", help="also check test requirements (gaps are warnings)")
    parser.add_argument("--arm64", action="store_true", help="also check what the Windows ARM64 app needs")
    parser.add_argument("--self-test", action="store_true", help="check this tool against planted requirements")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    host = host_platform()
    if host not in PLATFORMS:
        print(f"check-build-env: unsupported platform {sys.platform!r}; Diskit builds on macOS, Linux and Windows.",
              file=sys.stderr)
        return 2
    if args.arm64 and host != "windows":
        parser.error("--arm64 is for a Windows host")
    try:
        platforms = load(REQUIREMENTS)
    except RequirementsError as exc:
        print(f"check-build-env: {exc}", file=sys.stderr)
        return 2
    print(f"Diskit build environment on {host} ({platform.platform()}), project {ROOT}")
    missing_build, missing_tests = evaluate(platforms, host, args.tests, arm64=args.arm64)
    print(summary(missing_build, missing_tests, args.tests))
    return 1 if missing_build else 0


def self_test():
    failures = []

    def expect(label, actual, wanted):
        if actual != wanted:
            failures.append(f"{label}: expected {wanted!r}, got {actual!r}")

    with tempfile.TemporaryDirectory(prefix="check-build-env-") as folder:
        root = Path(folder)
        (root / "present.txt").write_text("x", encoding="utf-8")
        (root / "tool-6.3.3+Asserts").mkdir()
        os.environ["DISKIT_CHECK_SELF_TEST"] = str(root)
        prefix = root / "prefix" / "lib" / "cmake" / "Fake6"
        prefix.mkdir(parents=True)
        (prefix / "Fake6Config.cmake").write_text("", encoding="utf-8")
        (prefix / "Fake6ConfigVersion.cmake").write_text('set(PACKAGE_VERSION "6.8.2")\n', encoding="utf-8")
        os.environ["CMAKE_PREFIX_PATH"] = str(root / "prefix") + os.pathsep + os.environ.get("CMAKE_PREFIX_PATH", "")
        python = {"args": ["--version"], "pattern": r"Python (\d+(?:\.\d+)*)"}
        major = f"{sys.version_info[0]}.{sys.version_info[1]}"
        cases = [
            ("path present", {"kind": "path", "paths": ["present.txt"], "type": "file"}, True),
            ("path wrong type", {"kind": "path", "paths": ["present.txt"], "type": "dir"}, False),
            ("path alternative", {"kind": "path", "paths": ["absent.txt", "present.txt"]}, True),
            ("path all with one absent", {"kind": "path", "paths": ["absent.txt", "present.txt"], "all": True}, False),
            ("path glob and variable", {"kind": "path", "paths": ["$DISKIT_CHECK_SELF_TEST/tool-6.3.3*"], "type": "dir"}, True),
            ("tool present", {"kind": "tool", "names": ["diskit-no-such-tool", sys.executable]}, True),
            ("tool absent", {"kind": "tool", "names": ["diskit-no-such-tool"]}, False),
            ("tool version in range", {"kind": "tool", "names": [sys.executable], "version": dict(python, min=major)}, True),
            ("tool version too old", {"kind": "tool", "names": [sys.executable], "version": dict(python, min="99")}, False),
            ("tool version not below", {"kind": "tool", "names": [sys.executable], "version": dict(python, below=major)}, False),
            ("command match in range", {"kind": "command", "run": [sys.executable, "-c", "print('Swift version 6.4.2')"],
                                        "pattern": r"Swift version (\d+(?:\.\d+)*)", "min": "6.4", "below": "6.5"}, True),
            ("command out of range", {"kind": "command", "run": [sys.executable, "-c", "print('6.5.0')"],
                                      "pattern": r"(\d+(?:\.\d+)*)", "below": "6.5"}, False),
            ("command no match", {"kind": "command", "run": [sys.executable, "-c", "print('nothing')"],
                                  "pattern": r"(\.app/Contents/Developer)"}, False),
            ("command absent", {"kind": "command", "run": ["diskit-no-such-tool"], "pattern": "(x)"}, False),
            ("cmake package in range", {"kind": "cmake-package", "package": "Fake6", "min": "6.8"}, True),
            ("cmake package too old", {"kind": "cmake-package", "package": "Fake6", "min": "6.9"}, False),
            ("cmake package absent", {"kind": "cmake-package", "package": "Absent6"}, False),
        ]
        for name, entry, wanted in cases:
            expect(name, CHECKS[entry["kind"]](entry, root)[0], wanted)

        # pkg-config through a stand-in, so the check runs on any host.
        global run_capture
        real_run, real_which = run_capture, shutil.which
        versions = {"gtk4": "4.14.2"}
        run_capture = lambda argv: (0, versions[argv[-1]] + "\n") if argv[-1] in versions else (1, f"Package {argv[-1]} was not found")  # noqa: E731
        shutil.which = lambda name, *rest: f"/stand-in/{name}" if name == "pkg-config" else real_which(name, *rest)
        try:
            expect("pkg-config in range", check_pkgconfig({"module": "gtk4", "min": "4.10"}, root)[0], True)
            expect("pkg-config too old", check_pkgconfig({"module": "gtk4", "min": "4.16"}, root)[0], False)
            expect("pkg-config absent module", check_pkgconfig({"module": "atspi-2"}, root)[0], False)
        finally:
            run_capture, shutil.which = real_run, real_which

        # Exit rules: a build gap fails, a test gap only warns, a bad file is an error.
        planted = {"all": {"build": [{"kind": "path", "paths": ["present.txt"]}],
                           "tests": [{"kind": "tool", "names": ["diskit-no-such-tool"]}]},
                   "linux": {"build": [{"kind": "tool", "names": ["diskit-no-such-tool"], "note": "planted"}]}}
        lines = []
        expect("test gap only", evaluate(planted, "macos", True, root, lines.append), (0, 1))
        expect("test gap is a warning", any(line.lstrip().startswith("warning") for line in lines), True)
        lines.clear()
        expect("build gap", evaluate(planted, "linux", False, root, lines.append), (1, 0))
        expect("build gap names it and its note", [any("MISSING" in line and "diskit-no-such-tool" in line for line in lines),
                                                  any("planted" in line for line in lines)], [True, True])
        for name, text in (("malformed JSON", "{"), ("unknown kind", '{"platforms": {"all": {"build": [{"kind": "x"}]}}}'),
                           ("missing field", '{"platforms": {"linux": {"build": [{"kind": "tool"}]}}}'),
                           ("unknown platform", '{"platforms": {"beos": {}}}')):
            (root / "bad.json").write_text(text, encoding="utf-8")
            try:
                load(root / "bad.json")
                failures.append(f"{name}: loaded without an error")
            except RequirementsError:
                pass
        try:
            load(root / "absent.json")
            failures.append("absent file: loaded without an error")
        except RequirementsError:
            pass
        del os.environ["DISKIT_CHECK_SELF_TEST"]

    # The project's own requirements load, for every platform.
    try:
        platforms = load(REQUIREMENTS)
        expect("every platform listed", sorted(set(platforms) - {"all"}), sorted(PLATFORMS))
    except RequirementsError as exc:
        failures.append(f"project requirements: {exc}")

    for failure in failures:
        print(f"FAIL {failure}")
    print(f"check-build-env self-test: {'failed' if failures else 'passed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
