#!/usr/bin/env python3
"""Which suites run on a phone, and whether a phone run ran them [IMPL].

    python3 -I tools/mobile.py check --list tests/mobile.list --tests tests
    python3 -I tools/mobile.py paths [--root .]
    python3 -I tools/mobile.py plan --list FILE --platform P --variants V... [--pattern TEXT]
    python3 -I tools/mobile.py report --list FILE --platform P --variants V... [--pattern TEXT] --logs DIR
                                      --built DIR [--replaced SUITE]...
    python3 -I tools/mobile.py --self-test

**The list** (`tests/mobile.list`) has one verdict for each suite (`tests/test_*.nim`) and each
platform, `android` and `ios`. A line is

    <platforms> <suite> run
    <platforms> <suite> skip <reason>

with one platform or `android,ios`. Every suite is built for every platform, whatever its verdict. A
`run` suite also runs, and its cases that need a program of the host's are skipped inside it, each by
its name (`logos_sdk_common/testing/hosttools`). `check` fails for a suite without a verdict for a
platform, a second verdict, a line for no suite, and a `skip` without a reason.

`paths` fails for a `currentSourcePath` in any Nim file under a directory named `tests` or `testing`,
logos_sdk_common/testing/repopaths.nim excepted: a path the compiler saw names nothing on a phone.

**A run** (`nix/test-android.sh`, `nix/test-ios.sh`) runs what `plan` prints, `<suite>-<variant>` one a
line, each with unittest2's verbose output in `<logs>/<suite>-<variant>.log`. The log's last line is
`LCN_EXIT=<status>`, written once the suite has ended, so a log without it is of a suite the run lost.
`report` reads the logs and prints the summary: the suites that ran, the cases each one skipped, the
suites the list skips with their reasons, and each device the run replaced, with the suite it was lost
in (`--replaced`). It fails, and names the suite, for each planned suite that did not run to its end,
that failed, or that ran no case, and for each suite the run built (the files in `--built`, named
`<suite>-<variant>`) that the list has no line for: a run cannot leave a new suite out unseen.
"""

import argparse
import os
import pathlib
import re
import sys
import tempfile

PLATFORMS = ("android", "ios")
HELPER = "logos_sdk_common/testing/repopaths.nim"
ANSI = re.compile(r"\x1b\[[0-9;]*m")
CASE = re.compile(r"\[(OK|FAILED|SKIPPED)\s*\] \(\s*[0-9.]+s\) (.*)")
SUMMARY = re.compile(r"\[Summary\] \d+ tests run .*: (\d+) OK, (\d+) FAILED, (\d+) SKIPPED")
EXIT = re.compile(r"LCN_EXIT=(\d+)")


def read_list(text):
    """The verdicts, {platform: {suite: None to run, or the reason to skip}}, and the problems."""
    verdicts = {p: {} for p in PLATFORMS}
    problems = []
    for number, line in enumerate(text.splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        words = line.split(None, 3)
        where = f"line {number}"
        if len(words) < 3 or words[2] not in ("run", "skip") or (words[2] == "run" and len(words) > 3):
            problems.append(f"{where}: not `<platforms> <suite> run` or `<platforms> <suite> skip <reason>`")
            continue
        if words[2] == "skip" and len(words) < 4:
            problems.append(f"{where}: {words[1]} is skipped without a reason")
            continue
        for platform in words[0].split(","):
            if platform not in PLATFORMS:
                problems.append(f"{where}: no platform {platform}")
            elif words[1] in verdicts[platform]:
                problems.append(f"{where}: a second verdict for {words[1]} on {platform}")
            else:
                verdicts[platform][words[1]] = words[3] if words[2] == "skip" else None
    return verdicts, problems


def check(text, suites):
    """What is wrong with a list, for the suites there are."""
    verdicts, problems = read_list(text)
    for platform in PLATFORMS:
        for suite in sorted(suites - set(verdicts[platform])):
            problems.append(f"{suite} has no line for {platform}")
        for suite in sorted(set(verdicts[platform]) - suites):
            problems.append(f"{suite} ({platform}) is no suite")
    return problems


def suites_in(directory):
    return {f.stem for f in pathlib.Path(directory).glob("test_*.nim")}


def paths(root):
    """Each `currentSourcePath` under `tests/` and `testing/`, the helper's aside."""
    found = []
    for directory, below, files in os.walk(root):
        below[:] = sorted(d for d in below if d not in (".git", "build", "nimbledeps", "nimcache"))
        for name in sorted(files):
            path = pathlib.Path(directory, name).relative_to(root)
            if path.suffix not in (".nim", ".nims") or not {"tests", "testing"} & set(path.parts[:-1]):
                continue
            if path.as_posix().endswith(HELPER):
                continue
            text = (root / path).read_text(errors="replace")
            for number, line in enumerate(text.splitlines(), 1):
                if re.search(r"current_?source_?path", line.split("#")[0], re.IGNORECASE):
                    found.append(f"{path.as_posix()}:{number}: {line.strip()}")
    return found


def plan(verdicts, platform, variants, pattern):
    return [
        f"{suite}-{variant}"
        for suite, reason in sorted(verdicts[platform].items())
        for variant in variants
        if reason is None and pattern in f"{suite}-{variant}"
    ]


def outcome(log):
    """What a suite's log says: (None or why it counts as a failure, whether it ran to its end,
    the names of its skipped cases)."""
    lines = [ANSI.sub("", line) for line in log.read_text(errors="replace").splitlines()] if log.exists() else []
    ended = [m for m in map(EXIT.fullmatch, (line.strip() for line in lines[-2:])) if m]
    if not ended:
        return ("did not run", False, []) if not lines else ("did not run to its end", False, [])
    cases = [m.groups() for m in map(CASE.search, lines) if m]
    skipped = list(dict.fromkeys(name for status, name in cases if status == "SKIPPED"))
    if ended[-1][1] != "0":
        return f"failed, exit status {ended[-1][1]}", True, skipped
    counts = [m.groups() for m in map(SUMMARY.search, lines) if m]
    if not counts or int(counts[-1][0]) + int(counts[-1][1]) == 0:
        return "ran no case", True, skipped
    return None, True, skipped


def suite_of(name, variants):
    """`<suite>-<variant>`'s suite; a name with no variant of the run is a suite's name."""
    return next((name.removesuffix("-" + v) for v in sorted(variants, key=len, reverse=True) if name.endswith("-" + v)), name)


def report(verdicts, platform, variants, pattern, logs, built, replaced=()):
    """The summary's lines, and whether the run passed. `built`: the names of the suites the run
    built, `replaced`: the suite each replaced device was lost in."""
    planned = plan(verdicts, platform, variants, pattern)
    bad, skipped, ran = [], {}, 0
    for name in planned:
        why, ended, cases = outcome(logs / f"{name}.log")
        ran += ended
        if why:
            bad.append(f"{name}: {why}")
        suite = suite_of(name, variants)
        if cases:
            skipped.setdefault((suite, tuple(cases)), []).append(name.removeprefix(suite + "-"))
    out = []
    for (suite, cases), where in sorted(skipped.items()):
        out.append(f"  {suite} ({', '.join(where)}) skipped {len(cases)} of its cases:")
        out += [f"    {case}" for case in cases]
    for suite, reason in sorted(verdicts[platform].items()):
        if reason is not None and pattern in suite:
            out.append(f"  {suite} does not run on {platform}: {reason}")
    out += [f"  a new device replaced the one lost while {name} ran" for name in replaced]
    out.append(f"{ran} of {len(planned)} planned suites ran, {len(planned) - len(bad)} passed")
    for name in sorted(built):
        if suite_of(name, variants) not in verdicts[platform]:
            bad.append(f"{name}: built, and the list has no line for {suite_of(name, variants)} on {platform}")
    out += [f"  FAILED {line}" for line in bad]
    if not planned:
        out.append("  FAILED: no suite to run")
    return out, bool(planned) and not bad


def self_test():
    good = "# a comment\nandroid,ios test_a run\nandroid test_b skip starts nim\nios test_b run\n"
    both = {"test_a", "test_b"}
    assert check(good, both) == []
    assert check(good, both | {"test_new"}) == [
        "test_new has no line for android",
        "test_new has no line for ios",
    ]
    assert check(good, {"test_a"}) == ["test_b (android) is no suite", "test_b (ios) is no suite"]
    for line, words in [
        ("android test_a run", "a second verdict for test_a on android"),
        ("android test_c skip", "test_c is skipped without a reason"),
        ("windows test_c run", "no platform windows"),
        ("android test_c maybe", "not `<platforms> <suite> run`"),
        ("android test_c run twice", "not `<platforms> <suite> run`"),
    ]:
        assert any(words in p for p in check(good + line + "\n", both)), line

    verdicts = read_list(good)[0]
    variants = ["orc", "orc-release"]
    assert plan(verdicts, "android", variants, "") == ["test_a-orc", "test_a-orc-release"]
    assert plan(verdicts, "ios", ["orc"], "_b") == ["test_b-orc"]

    case = "  [{}] (  0.00s) {}\x1b[0m\n"
    ok, skip = case.format("OK     ", "adds"), case.format("SKIPPED", "compiles")
    total = "[Summary] 2 tests run (0.01s): {} OK, {} FAILED, {} SKIPPED\n"
    passed = ok + skip + total.format(1, 0, 1) + "\nLCN_EXIT=0\n"
    with tempfile.TemporaryDirectory() as d:
        logs = pathlib.Path(d)

        def run(**texts):
            for f in logs.iterdir():
                f.unlink()
            for name, text in texts.items():
                (logs / (name.replace("__", "-") + ".log")).write_text(text)
            lines, passes = report(verdicts, "android", variants, "", logs, built, replaced)
            return "\n".join(lines), passes

        built = [f"{s}-{v}" for s in ("test_a", "test_b") for v in variants]
        replaced = ()

        text, passes = run(test_a__orc=passed, test_a__orc__release=passed)
        assert passes, text
        assert "test_a (orc, orc-release) skipped 1 of its cases:\n    compiles\n" in text
        assert "test_b does not run on android: starts nim" in text
        assert "2 of 2 planned suites ran, 2 passed" in text
        # A planned suite that the run lost, before it started or in its middle.
        text, passes = run(test_a__orc=passed)
        assert not passes and "FAILED test_a-orc-release: did not run" in text
        assert "1 of 2 planned suites ran, 1 passed" in text
        text, passes = run(test_a__orc=passed, test_a__orc__release=ok)
        assert not passes and "test_a-orc-release: did not run to its end" in text
        # Every case skipped, or a suite compiled away: exit status 0, and nothing was tested.
        for empty in (skip + total.format(0, 0, 1) + "\nLCN_EXIT=0\n", "\nLCN_EXIT=0\n"):
            text, passes = run(test_a__orc=passed, test_a__orc__release=empty)
            assert not passes and "FAILED test_a-orc-release: ran no case" in text, text
        text, passes = run(test_a__orc=passed, test_a__orc__release=passed.replace("EXIT=0", "EXIT=1"))
        assert not passes and "test_a-orc-release: failed, exit status 1" in text
        assert not report(verdicts, "android", variants, "no such suite", logs, built)[1]
        # A replaced device is in the summary, and the run still passes.
        replaced = ("test_a-orc",)
        text, passes = run(test_a__orc=passed, test_a__orc__release=passed)
        assert passes and "a new device replaced the one lost while test_a-orc ran" in text, text
        replaced = ()
        # A suite the run built that the list does not know: it never runs, and the run fails.
        built.append("test_new-orc-release")
        text, passes = run(test_a__orc=passed, test_a__orc__release=passed)
        assert not passes and "2 of 2 planned suites ran, 2 passed" in text, text
        assert "FAILED test_new-orc-release: built, and the list has no line for test_new on android" in text

    with tempfile.TemporaryDirectory() as d:
        root = pathlib.Path(d)
        for name, text in {
            "tests/test_a.nim": "let r = 1 # currentSourcePath() in a comment\n",
            "tests/support/b.nim": "const here = currentSourcePath().parentDir\n",
            "src/x/testing/c.nim": "let h = currentSourcePath\n",
            "src/x/d.nim": "let h = currentSourcePath()\n",
            HELPER: "## currentSourcePath\nlet h = currentSourcePath()\n",
        }.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)
        assert [p.split(":")[0] for p in paths(root)] == ["src/x/testing/c.nim", "tests/support/b.nim"]
    print("mobile.py: self-test passed")


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    p = argparse.ArgumentParser()
    commands = p.add_subparsers(dest="command", required=True)
    for name in ("check", "plan", "report"):
        c = commands.add_parser(name)
        c.add_argument("--list", required=True, type=pathlib.Path)
        if name == "check":
            c.add_argument("--tests", required=True)
            continue
        c.add_argument("--platform", required=True, choices=PLATFORMS)
        c.add_argument("--variants", required=True, nargs="+")
        c.add_argument("--pattern", default="")
        if name == "report":
            c.add_argument("--logs", required=True, type=pathlib.Path)
            c.add_argument("--built", required=True, type=pathlib.Path)
            c.add_argument("--replaced", action="append", default=[])
    commands.add_parser("paths").add_argument("--root", default=".", type=pathlib.Path)
    a = p.parse_args()
    if a.command == "paths":
        problems = [f"{f}: the suite's path on the compiling host" for f in paths(a.root)]
        hint = f"use {HELPER}"
    else:
        verdicts, problems = read_list(a.list.read_text())
        hint = "see tools/mobile.py of logos-sdk-common for the list's form"
        if a.command == "check":
            problems = check(a.list.read_text(), suites_in(a.tests))
    if problems:
        print("\n".join(f"mobile.py: {x}" for x in problems + [hint]), file=sys.stderr)
        sys.exit(1)
    if a.command == "plan":
        print("\n".join(plan(verdicts, a.platform, a.variants, a.pattern)))
    elif a.command == "report":
        built = [f.name for f in a.built.iterdir() if f.is_file()]
        lines, passes = report(verdicts, a.platform, a.variants, a.pattern, a.logs, built, a.replaced)
        print("\n".join(lines))
        sys.exit(0 if passes else 1)


if __name__ == "__main__":
    main()
