"""Compare two compiler revisions building the baseline's compiler sources on Linux."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import socket
from statistics import median
import subprocess as sp
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "out/sdk/bin"
VM = BIN / "hl"
PROF = BIN / "hlprof-live"
BOOT = ROOT / "bootstrap/compiler.hl"
ARMS = ("before", "after")


def compiler_args(source):
    # The driver moved from compiler.tools to compiler.driver. Bootstrap each
    # revision at its own entry point, then measure both on the baseline tree.
    for package in ("driver", "tools"):
        entry = f"src/compiler/{package}/CompilerMain.hx"
        if (source / entry).is_file():
            # A revision from before 2026-12-28 has a second class path.
            portable = ["--root=lib/portable"] if (source / "lib/portable").is_dir() else []
            return ["--target=hl", f"--entry=compiler.{package}.CompilerMain",
                    "--root=src", *portable, "--root=stdlib", entry]
    raise FileNotFoundError(f"No Haxeon compiler entry point under {source}")


def pauses(path):
    lines = path.read_text().splitlines()
    frequency = int(lines[0].split("frequency=")[1])
    start = None
    durations = []
    for line in lines[1:]:
        if line.startswith("S ") and start is None:
            start = int(line.split()[1])
        elif line.startswith("s ") and start is not None:
            durations.append((int(line.split()[1]) - start) * 1000 / frequency)
            start = None
        elif line.startswith(("S ", "s ")):
            raise ValueError(f"Unpaired GC event in {path}")
    if start is not None:
        raise ValueError(f"Incomplete GC timeline in {path}")
    return durations


def read_run(prefix):
    wall, user, kernel, rss = map(float, prefix.with_suffix(".time").read_text().split())
    log = prefix.with_suffix(".log").read_text()
    stats = re.search(r"^bytes=(\d+) allocations=(\d+) heap=\d+ majors=(\d+) mark_us=(\d+)$", log, re.M)
    allocated, count, majors, mark = map(int, stats.groups())
    phases = re.search(r"^compiler phases .*", log, re.M)[0]
    times = dict(re.findall(r"([\w-]+)=([\d.]+)", phases))
    typing = float(re.search(r"^frontend .*? typing=(\d+)ms", log, re.M)[1])
    stops = pauses(prefix.with_suffix(".gc"))
    if majors and not stops:
        raise ValueError(f"Missing GC pauses in {prefix}")
    return {
        "wall_s": wall, "cpu_s": user + kernel, "peak_rss_mib": rss / 1024,
        "allocations": count, "allocated_mib": allocated / 2**20, "major_gc": majors,
        "pause_total_ms": sum(stops), "pause_max_ms": max(stops, default=0),
        "mark_ms": mark / 1000, "typing_ms": typing,
        **{key + "_ms": float(times[key]) for key in
           ("parse", "ir-generation", "ir-assembly", "backend-lowering", "patch")}
    }


def summarize(out, metadata):
    runs = metadata["runs"]
    rows = {arm: [read_run(out / f"{arm}-{i}") for i in range(runs)] for arm in ARMS}
    lines = [f"## Self-build medians ({runs} runs per compiler)",
             f'`{metadata["before"]}` → `{metadata["after"]}`', "",
             "|Metric|Before|After|Change|", "|---|---:|---:|---:|"]
    summary = {}
    for key in rows["before"][0]:
        a, b = [median(row[key] for row in rows[arm]) for arm in ARMS]
        delta = b / a - 1 if a else None
        summary[key] = dict(before=a, after=b, change=delta)
        change = f"{delta:+.2%}" if delta is not None else "—"
        lines.append(f"|{key}|{a:,.2f}|{b:,.2f}|{change}|")
    for arm in ARMS:
        report = (out / f"{arm}.txt").read_text()
        lines.extend(["", f"### {arm.capitalize()} CPU samples", "~~~", *report.splitlines()[:14], "~~~"])
    result = dict(metadata=metadata, samples=rows, medians=summary)
    (out / "results.json").write_text(json.dumps(result, indent=2) + "\n")
    (out / "summary.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def profile(base, out, arm, pinned, command):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    capture = out / f"{arm}.hlpc"
    args = [*pinned, VM, "--diagnostics", port, "--diagnostics-wait", *command]
    with (out / f"profile-{arm}.log").open("w") as log:
        proc = sp.Popen(args, cwd=base, stdout=log, stderr=sp.STDOUT)
        try:
            sp.run([PROF, "--connect-timeout", "20", "--sources", "sampling", "--rate", "250",
                    "--output", capture, port], check=True, timeout=600)
            if proc.wait(timeout=60):
                raise sp.CalledProcessError(proc.returncode, args)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    report = sp.check_output([PROF, "report", "--top", "30", capture], text=True)
    (out / f"{arm}.txt").write_text(report)
    if not re.search(r"on_cpu=[1-9]", report):
        raise ValueError(f"No CPU samples for {arm}")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compare(base, runs, temp, out):
    cpu = min(os.sched_getaffinity(0))
    pinned = ["taskset", "-c", str(cpu)]
    probe = temp / "stats.so"
    sp.run(["cc", "-O2", "-fPIC", "-shared", Path(__file__).with_name("self-build-stats.c"),
            "-o", probe], check=True)
    meta = dict(cpu=cpu, runs=runs, vm=digest(VM), bootstrap=digest(BOOT), outputs={})
    meta["cpu_model"] = re.search(r"^model name\s+: (.*)", Path("/proc/cpuinfo").read_text(), re.M)[1]
    smoke = temp / "Smoke.hx"
    smoke.write_text('class Smoke { static function main() { Sys.println([for (i in 0...4) i * i].join(",")); } }')
    commands = {}
    product = temp / "product.hl"
    workload = compiler_args(base)
    for arm, source in zip(ARMS, (base, ROOT)):
        meta[arm] = sp.check_output(["git", "rev-parse", "HEAD"], cwd=source, text=True).strip()
        compiler = temp / f"{arm}.hl"
        print("Bootstrapping", arm, meta[arm])
        sp.run([VM, BOOT, f"--output={compiler}", *compiler_args(source)], cwd=source, check=True)
        commands[arm] = [compiler, "--verbosity=detailed", f"--output={product}", *workload]

    for i in range(-1, runs):
        for arm in (ARMS if i <= 0 or i % 2 == 0 else reversed(ARMS)):
            prefix = out / (f"{arm}-{i}" if i >= 0 else f"warmup-{arm}")
            print(prefix.name)
            product.unlink(missing_ok=True)
            args = ["/usr/bin/time", "-f", "%e %U %S %M", "-o", prefix.with_suffix(".time"),
                    *pinned, "env", f"LD_PRELOAD={probe}", f"HL_GC_TIMELINE={prefix}.gc",
                    VM, *commands[arm]]
            with prefix.with_suffix(".log").open("w") as log:
                sp.run(args, cwd=base, stdout=log, stderr=sp.STDOUT, check=True)
            read_run(prefix)
            if i == -1:
                meta["outputs"][arm] = digest(product)
                test = temp / "smoke.hl"
                test.unlink(missing_ok=True)
                sp.run([VM, product, "--target=hl", "--entry=Smoke", f"--root={temp}",
                        "--root=stdlib", f"--output={test}", smoke], cwd=base, check=True)
                if sp.check_output([VM, test], cwd=base, text=True).strip() != "0,1,4,9":
                    raise ValueError(f"Smoke test failed for {arm}")
            elif digest(product) != meta["outputs"][arm]:
                raise ValueError(f"Unstable output for {arm}")
    for arm in ARMS:
        profile(base, out, arm, pinned, commands[arm])
    summarize(out, meta)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-root", type=Path, required=True)
    parser.add_argument("--runs", type=int, choices=range(1, 16), default=3)
    options = parser.parse_args()
    output = ROOT / "out/self-build-comparison"
    output.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory() as work:
        compare(options.baseline_root.resolve(), options.runs, Path(work), output)
