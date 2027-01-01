#!/usr/bin/env python3
"""Debugger speed benchmark: how fast each language's debugger answers an editor, on the same program, over the Debug
Adapter Protocol on stdio (Delve over TCP), as an editor speaks it. Python's standard library only.

  ./benchmarks/debug-speed/run.py                                  # every installed debugger, 5 sessions each
  ./benchmarks/debug-speed/run.py --only haxeon,c-gdb --runs 3
  ./benchmarks/debug-speed/run.py --mode torture                   # torture.py: reliability under pressure
  ./benchmarks/debug-speed/install-adapters.sh                     # dlv, debugpy and netcoredbg into .tools/debug

A run is a session: a new adapter and a new debuggee, pinned to one core, the harness on another. Milliseconds, from the
moment the editor sends the request until what it waits for is read:

  cold_stop_ms     the adapter's process starts -> initialize -> launch (attach for haxeon) -> setBreakpoints ->
                   configurationDone -> the stopped event at the breakpoint
  step_over_ms     `next` -> the stopped event, 50 in a row in main's loop
  bp_hit_ms        `continue` -> the stopped event at a breakpoint 4 calls below main, 30 times
  inspect_ms       at each of those stops: stackTrace, scopes, variables of the locals, of the struct and of the array, and
                   evaluate, one after another
  peak_rss_mib     the most resident memory the adapter, debugger and debuggee held together, polled every 10 ms
  live_launch_ms   haxeon only: cold_stop_ms through `launch`, which has the adapter run the project's up-to-date build

Every answer is checked (see the README's "What is checked"); a target whose answer is wrong, missing or late has a reason
in the results instead of times."""
import argparse, json, os, platform, re, shutil, socket, statistics, subprocess, sys, tempfile, time
from pathlib import Path

import dap
import targets as T
from dap import Died, Failure

ROOT, cs, Skip = T.ROOT, T.cs, T.Skip
METRICS = ["cold_stop_ms", "step_over_ms", "inspect_ms", "bp_hit_ms", "peak_rss_mib"]
P95 = ["step_over_p95_ms", "inspect_p95_ms", "bp_hit_p95_ms"]
STEPS, BP_HITS = 50, 30
# What `evaluate` answers at BP_FRAME: snapshot.id (7) + window[2] (4).
EVALUATED = 11


class Session:
    """One adapter, and the debuggee it starts or attaches to."""

    def __init__(self, target, a, log):
        self.target, self.a, self.log = target, a, log
        self.adapter = self.program = None
        self.client = None
        self.thread = None
        self.terminated = False

    def spawn(self):
        cpus = self.a.cpus
        self.program = self.target.start_target(dap.child_setup(cpus, traceable=True), self.log)
        argv, env = self.target.adapter()
        if self.target.tcp:
            self.adapter = subprocess.Popen(argv, cwd=self.target.work, env=env, stdin=subprocess.DEVNULL,
                                            stdout=subprocess.PIPE, stderr=self.log, preexec_fn=dap.child_setup(cpus))
            deadline = time.monotonic() + self.a.timeout
            while not (found := re.search(rb"listening at:? (\S+):(\d+)", line := self.adapter.stdout.readline())):
                self.log.write(line)
                if not line or time.monotonic() > deadline:
                    raise Died("the adapter said no address to connect to")
            connection = socket.create_connection((found[1].decode(), int(found[2])), timeout=self.a.timeout)
            connection.settimeout(None)
            connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            self.client = dap.Client(self.adapter, connection.makefile("rb"), connection.makefile("wb"), self.log, connection)
        else:
            self.adapter = subprocess.Popen(argv, cwd=self.target.work, env=env, stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=self.log, preexec_fn=dap.child_setup(cpus))
            self.client = dap.Client(self.adapter, self.adapter.stdout, self.adapter.stdin, self.log)

    def start(self, lines):
        """Spawns, launches with breakpoints at `lines` and waits for the first stop; returns the stop and its time."""
        t, timeout = time.perf_counter(), self.a.timeout
        self.spawn()
        c = self.client
        c.request("initialize", dict(adapterID=self.target.name, clientID="debug-speed", linesStartAt1=True,
                                     columnsStartAt1=True, pathFormat="path", supportsVariableType=True), timeout)
        last = self.target.launch_last
        launch = None if last else c.start(self.target.launch_command, self.target.launch_arguments())
        c.wait(lambda: self.initialized(launch), timeout, "initialized event")
        self.set_breakpoints(lines)
        configured = c.start("configurationDone")
        if last:
            launch = c.start(self.target.launch_command, self.target.launch_arguments())
        stop, at = self.stopped(0)
        c.response(configured, timeout)
        c.response(launch, timeout)
        # What the command turned out to be: `haxeon` runs the adapter built ahead of time only while that is current.
        # `haxeon debug-adapter` starts the adapter as a process of its own, built ahead of time only while that is current.
        ran = [pid for pid in [self.adapter.pid, *dap.descendants(self.adapter.pid)]
               if "debug-adapter" in dap.command_line(pid)] or [self.adapter.pid]
        self.target.adapter_process = os.path.basename(os.path.realpath(f"/proc/{ran[-1]}/exe"))
        return stop, (at - t) * 1000

    def initialized(self, launch):
        # A launch that failed says so instead of announcing that it is ready.
        answer = launch and self.client.responses.get(launch)
        if answer and not answer[0].get("success"):
            raise Failure(f"{self.target.launch_command}: {answer[0].get('message') or answer[0].get('body')}")
        return next((True for m, _ in self.client.events if m.get("event") == "initialized"), None)

    def set_breakpoints(self, lines):
        body = self.client.request("setBreakpoints", dict(source=self.target.breakpoint_source(),
                                   breakpoints=[dict(line=line) for line in lines]), self.a.timeout)
        # Unverified ones are legitimate before a debuggee is loaded; that the stop comes at the line is what is checked.
        if len(body.get("breakpoints", [])) != len(lines):
            raise Failure(f"setBreakpoints answered {body}")

    def stopped(self, since):
        message, at = self.client.event(("stopped", "terminated", "exited"), self.a.timeout, since)
        if message["event"] != "stopped":
            raise Failure(f"the program ended instead of stopping")
        self.thread = message["body"].get("threadId", self.thread)
        return message["body"], at

    def resume(self, command):
        """`next` or `continue` -> the stopped event; returns it and the milliseconds."""
        c = self.client
        mark = c.mark()
        t = time.perf_counter()
        seq = c.start(command, dict(threadId=self.thread))
        stop, at = self.stopped(mark)
        c.response(seq, self.a.timeout)
        return stop, (at - t) * 1000

    def stack(self):
        frames = self.client.request("stackTrace", dict(threadId=self.thread, startFrame=0, levels=20), self.a.timeout)
        if not frames.get("stackFrames"):
            raise Failure("an empty stack")
        return frames["stackFrames"]

    def locals(self, frame):
        scopes = self.client.request("scopes", dict(frameId=frame), self.a.timeout)["scopes"]
        scope = next((s for s in scopes if s["name"].lower().startswith("local")), None)
        if scope is None:
            raise Failure(f"no Locals scope among {[s['name'] for s in scopes]}")
        return self.variables(scope["variablesReference"])

    def variables(self, reference):
        return self.client.request("variables", dict(variablesReference=reference), self.a.timeout)["variables"]

    def evaluate(self, frame, expression):
        return self.client.request("evaluate", dict(expression=expression, frameId=frame, context="watch"),
                                   self.a.timeout)

    def inspect(self):
        """What an editor asks at a stop: the stack, the top frame's locals, the struct and array expanded, and a watch.
        Returns the milliseconds and what was read."""
        t = time.perf_counter()
        frames = self.stack()
        frame = frames[0]["id"]
        variables = self.locals(frame)
        struct, array = self.target.locate(variables)
        if not struct or not array:
            raise Failure(f"no struct and array among the locals {[v['name'] for v in variables]}")
        fields = self.variables(struct["variablesReference"]) if struct.get("variablesReference") else []
        # A pointer to a struct (haxeon-aot) shows the struct as its one child, which an editor opens too.
        if len(fields) == 1 and fields[0].get("variablesReference"):
            fields = self.variables(fields[0]["variablesReference"])
        elements = self.variables(array["variablesReference"]) if array.get("variablesReference") else []
        value = self.evaluate(frame, self.target.expression(variables))
        spent = (time.perf_counter() - t) * 1000
        return spent, dict(frames=frames, variables=variables, fields=fields, elements=elements, evaluate=value)

    def check_inspect(self, read):
        frames = read["frames"]
        if len(frames) < 4:
            raise Failure(f"stack of {len(frames)} frames at a breakpoint in weigh, three calls below main")
        if len(read["fields"]) < 4:
            raise Failure(f"the struct shows {len(read['fields'])} fields of 4")
        if not read["elements"]:
            raise Failure("the array shows no elements")
        if int(str(read["evaluate"]["result"]).split()[0]) != EVALUATED:
            raise Failure(f"evaluate answered {read['evaluate']['result']!r}, not {EVALUATED}")

    def close(self):
        """Disconnects and waits for every process; returns those left over."""
        try:
            if self.client and not self.client.closed:
                self.client.request("disconnect", dict(terminateDebuggee=True), 20)
                self.client.close_input()
        finally:
            return self.reap()

    def reap(self):
        for process in (self.adapter, self.program):
            if process is None:
                continue
            try:
                process.wait(10 if process is self.adapter else 2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        left = dap.leftovers(3.0)
        dap.kill_all(left)
        return left

    def abandon(self):
        self.client and self.client.close_input()
        for process in (self.adapter, self.program):
            if process is not None and process.poll() is None:
                process.kill()
        self.reap()


def percentile(values, p):
    ordered = sorted(values)
    position = (len(ordered) - 1) * p / 100
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def speed_session(target, a, log):
    """One session's samples: cold_stop, then the steps, then breakpoint hits with an inspection at each. Also returns why
    a metric has no number: an answer was wrong."""
    session = Session(target, a, log)
    memory = dap.Memory()
    samples = {m: [] for m in METRICS}
    reasons = {}
    try:
        _, cold = session.start([target.lines["BP_LOOP"]])
        samples["cold_stop_ms"].append(cold)
        top = session.stack()[0]
        if top["line"] != target.lines["BP_LOOP"] or "main" not in top["name"].lower():
            raise Failure(f"first stop in {top['name']} line {top['line']}, not main line {target.lines['BP_LOOP']}")
        session.set_breakpoints([])
        seen = set()
        for _ in range(a.steps):
            _, ms = session.resume("next")
            samples["step_over_ms"].append(ms)
            top = session.stack()[0]
            seen.add(top["line"])
            if "main" not in top["name"].lower() or abs(top["line"] - target.lines["BP_LOOP"]) > 12:
                reasons["step_over_ms"] = f"next left main's loop: {top['name']} line {top['line']}"
                break
        if len(seen) < 4:
            reasons.setdefault("step_over_ms", f"next did not advance: lines {sorted(seen)}")
        session.set_breakpoints([target.lines["BP_FRAME"]])
        previous = None
        for _ in range(a.bp_hits):
            stop, ms = session.resume("continue")
            samples["bp_hit_ms"].append(ms)
            try:
                spent, read = session.inspect()
                samples["inspect_ms"].append(spent)
                session.check_inspect(read)
            except Died:
                raise
            except (Failure, KeyError, ValueError) as e:
                reasons.setdefault("inspect_ms", str(e))
            frame = session.stack()[0]
            if frame["line"] != target.lines["BP_FRAME"]:
                reasons.setdefault("bp_hit_ms", f"stopped on line {frame['line']}, not {target.lines['BP_FRAME']}")
            answer = str(session.evaluate(frame["id"], target.counter_expression)["result"])
            turn = int(answer.split()[0]) if answer.split()[0].lstrip("-").isdigit() else None
            if turn is None or (previous is not None and turn != previous + 1):
                reasons.setdefault("bp_hit_ms", f"continue skipped or `i` unreadable: {previous} then {answer!r}")
            previous = turn
    except BaseException:
        memory.close()
        session.abandon()
        raise
    left = session.close()
    samples["peak_rss_mib"].append(memory.close())
    if session.client.unanswered():
        raise Failure(f"unanswered requests: {session.client.unanswered()}")
    if left:
        raise Failure(f"left processes behind: {list(left.values())}")
    return samples, reasons


def cold_session(target, a, log):
    session = Session(target, a, log)
    try:
        _, cold = session.start([target.lines["BP_LOOP"]])
        session.close()
    except BaseException:
        session.abandon()
        raise
    return cold


def measure(target, a, work, log):
    live = T.Haxeon(live=True) if target.name == "haxeon" else None
    if live:
        live.prepare(work / "live")
    pooled = {m: [] for m in METRICS}
    reasons, live_samples = {}, []
    for n in range(a.warmup + a.runs):
        samples, wrong = speed_session(target, a, log)
        cold = cold_session(live, a, log) if live else None
        reasons.update(wrong)
        if n < a.warmup:
            continue
        for metric, values in samples.items():
            pooled[metric] += values
        if live:
            live_samples.append(cold)
    result = {}
    for metric in METRICS:
        valid = metric not in reasons and pooled[metric]
        result[metric] = round(statistics.median(pooled[metric]), 1 if metric == "peak_rss_mib" else 3) if valid else None
    for metric in P95:
        base = metric.replace("_p95", "")
        result[metric] = round(percentile(pooled[base], 95), 3) if result[base] is not None else None
    if live:
        result["live_launch_ms"] = round(statistics.median(live_samples), 3)
        pooled["live_launch_ms"] = live_samples
    return result, reasons, {m: [round(v, 3) for v in values] for m, values in pooled.items()}


def fast_cores():
    """One CPU of each physical core, the fastest first and CPU 0's last, which takes most of the interrupts."""
    cores = {}
    for cpu in sorted(os.sched_getaffinity(0)):
        base = Path(f"/sys/devices/system/cpu/cpu{cpu}")
        try:
            siblings = (base / "topology/thread_siblings_list").read_text().strip()
            speed = int((base / "cpufreq/cpuinfo_max_freq").read_text())
        except (OSError, ValueError):
            siblings, speed = str(cpu), 0
        cores.setdefault(siblings, (cpu == 0, -speed, cpu))
    return [cpu for _, _, cpu in sorted(cores.values())]


def pin(a):
    """Sets a.cpus, where the debugger and debuggee run, and moves this process to another core."""
    cores = fast_cores()
    a.cpus = {a.cpu if a.cpu is not None else cores[0]} if not a.no_pin else None
    if a.cpus and len(os.sched_getaffinity(0)) > 1:
        os.sched_setaffinity(0, {next((c for c in cores if c not in a.cpus), cores[0])})


def selected(a, ap):
    names = [n for n in a.only.split(",") if n] if a.only else [t.name for t in T.TARGETS]
    if unknown := [n for n in names if n not in T.BY_NAME]:
        ap.error(f"unknown target {', '.join(unknown)}; one of {', '.join(T.BY_NAME)}")
    return [T.BY_NAME[n] for n in names]


def machine():
    return dict(cpu=cs.cpu_model(), cores=os.cpu_count(),
                mem_gib=round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30, 1), kernel=platform.release())


def number(value):
    return "—" if value is None else f"{value:.1f}" if value >= 10 else f"{value:.2f}"


def table(report):
    columns = ["cold_stop_ms", "step_over_ms", "step_over_p95_ms", "inspect_ms", "inspect_p95_ms", "bp_hit_ms",
               "bp_hit_p95_ms", "peak_rss_mib"]
    head = ["debugger", "cold stop", "step p50", "step p95", "inspect p50", "inspect p95", "bp hit p50", "bp hit p95",
            "peak MiB"]
    lines = [f"## Debugger speed ({report['machine']['cpu']}, load {report['load_start']:.1f})", "",
             f"Milliseconds, medians of {report['runs']} sessions ({report['steps']} steps and {report['bp_hits']} breakpoint "
             "hits each).", "", "| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    measured = [r for r in report["results"] if "metrics" in r]
    for r in sorted(measured, key=lambda r: (r["metrics"]["step_over_ms"] is None, r["metrics"]["step_over_ms"] or 0)):
        lines.append(f"| `{r['entry']}` | " + " | ".join(number(r["metrics"][c]) for c in columns) + " |")
    wrong = [f"- `{r['entry']}` {m}: {reason}" for r in measured for m, reason in r.get("reasons", {}).items()]
    if wrong:
        lines += ["", "### Wrong answers", ""] + wrong
    live = next((r for r in measured if "live_launch_ms" in r["metrics"]), None)
    if live:
        lines += ["", f"haxeon `launch` (with the adapter's build check), cold stop: {live['metrics']['live_launch_ms']:.1f} ms."]
    for status, title in (("fail", "Failed"), ("skip", "Skipped")):
        found = [r for r in report["results"] if r["status"] == status]
        if found:
            lines += ["", f"### {title}", ""] + [f"- `{r['entry']}`: {r['detail'].splitlines()[0]}" for r in found]
    return "\n".join(lines) + "\n"


def parser():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mode", choices=["bench", "torture"], default="bench")
    ap.add_argument("--only", help="comma list of targets (see --list)")
    ap.add_argument("--list", action="store_true", help="the targets, and which are installed")
    ap.add_argument("--runs", type=int, default=5, help="measured sessions per target")
    ap.add_argument("--warmup", type=int, default=1, help="discarded sessions first")
    ap.add_argument("--steps", type=int, default=STEPS)
    ap.add_argument("--bp-hits", type=int, default=BP_HITS)
    ap.add_argument("--timeout", type=float, default=60.0, help="seconds an answer has")
    ap.add_argument("--cpu", type=int, help="the CPU the debugger and debuggee share (default: a fast core, not CPU 0's)")
    ap.add_argument("--no-pin", action="store_true")
    ap.add_argument("--out", help="default out/debug-speed.json, or out/debug-torture.json with --mode torture")
    ap.add_argument("--scenarios", help="comma list of torture scenarios (default: all)")
    ap.add_argument("--markdown", help="also write the tables here")
    ap.add_argument("--keep-work", action="store_true", help="keep the built programs and the adapters' logs")
    ap.add_argument("--verbose", action="store_true")
    return ap


def main(argv=None):
    ap = parser()
    a = ap.parse_args(argv)
    chosen = selected(a, ap)
    if a.list:
        with tempfile.TemporaryDirectory(prefix="debug-speed-") as tmp:
            for cls in chosen:
                try:
                    cls().prepare(Path(tmp) / cls.name)
                    print(f"{cls.name:16} installed")
                except (Skip, RuntimeError) as e:
                    print(f"{cls.name:16} {str(e).splitlines()[0]}")
        return 0
    if a.mode == "torture":
        import torture
        return torture.run(a, chosen)
    a.out = a.out or str(ROOT / "out" / "debug-speed.json")
    dap.adopt_orphans()
    pin(a)
    load = os.getloadavg()[0]
    if load > (os.cpu_count() or 1) / 4:
        print(f"warning: load average {load:.1f}; other work will skew these numbers", file=sys.stderr)
    report = dict(mode="bench", machine=machine(), date=time.strftime("%Y-%m-%d"), load_start=load, runs=a.runs,
                  steps=a.steps, bp_hits=a.bp_hits, pinned_cpu=sorted(a.cpus) if a.cpus else None, versions={}, results=[])
    work_root = Path(tempfile.mkdtemp(prefix="debug-speed-"))
    try:
        print(f"{'debugger':16}" + "".join(f"{m:>15}" for m in METRICS), flush=True)
        for cls in chosen:
            target, row = cls(), dict(entry=cls.name, language=cls.language, notes=cls.notes)
            report["results"].append(row)
            work = work_root / cls.name
            work.mkdir()
            with open(work / "adapter.log", "ab", buffering=0) as log:
                try:
                    target.prepare(work / "program")
                    report["versions"][cls.name] = target.version()
                    metrics, reasons, samples = measure(target, a, work, log)
                    report["versions"][cls.name] = target.version()
                    row.update(adapter_process=target.adapter_process, status="partial" if reasons else "ok", metrics=metrics, reasons=reasons, samples=samples)
                    print(f"{cls.name:16}" + "".join(f"{number(metrics[m]):>15}" for m in METRICS), flush=True)
                    for metric, reason in reasons.items():
                        print(f"    {metric}: {reason}")
                except Skip as e:
                    row.update(status="skip", detail=str(e))
                    print(f"{cls.name:16}skipped: {e}", flush=True)
                except Exception as e:
                    row.update(status="fail", detail=f"{type(e).__name__}: {e}" if not isinstance(e, Failure) else str(e))
                    print(f"{cls.name:16}FAILED: {row['detail']}", flush=True)
                    if a.verbose:
                        print((work / "adapter.log").read_text(errors="replace")[-3000:])
    finally:
        dap.kill_all(dap.descendants())  # the compile servers the builds started
        report["load_end"] = os.getloadavg()[0]
        Path(a.out).parent.mkdir(parents=True, exist_ok=True)
        Path(a.out).write_text(json.dumps(report, indent=2) + "\n")
        if a.keep_work:
            print(f"kept {work_root}")
        else:
            shutil.rmtree(work_root, ignore_errors=True)
    text = table(report)
    print("\n" + text)
    if a.markdown:
        Path(a.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(a.markdown).write_text(text)
    print(f"wrote {a.out}")
    return 1 if any(r["status"] in ("fail", "partial") for r in report["results"]) else 0


if __name__ == "__main__":
    sys.exit(main())
