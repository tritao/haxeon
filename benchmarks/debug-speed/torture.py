#!/usr/bin/env python3
"""Debug adapter torture: the same debuggers, program and client as run.py, under what editors and accidents do to them.

  ./benchmarks/debug-speed/torture.py --only haxeon,c-gdb      # also run.py --mode torture
  ./benchmarks/debug-speed/torture.py --scenarios s2,s4

Each scenario is a session of its own, started with `launch` (so the adapter owns the debuggee, haxeon's too):

  s1  pipelined bursts of stackTrace + scopes + variables + evaluate at several stops, without waiting for answers
  s2  invalid and hostile evaluate, frame and reference: what cannot be evaluated has to be answered with success: false;
      then an unknown command, whose outcome is only noted
  s3  the editor goes away: the adapter's input closes at a stop, without disconnect
  s4  the debuggee is killed with SIGKILL at a stop: the adapter has to go on answering and clean up at disconnect; what
      it tells the editor is noted
  s5  disconnect at a stop

Every request is accounted for by `seq`: one left unanswered, answered twice or answered unasked fails the scenario. So does
a process left behind, a zombie the living adapter does not reap, or an adapter that does not end."""
import json, os, signal, sys, time
from pathlib import Path

import dap
import run as R
import targets as T
from dap import Died, Failure

ROOT, Skip = T.ROOT, T.Skip
SCENARIOS = ["s1", "s2", "s3", "s4", "s5"]
BURSTS, STOPS = 25, 4
# What has to be refused: success: true with the error as the result is a wrong answer to a watch or a condition.
MUST_FAIL = ["definitely_not_a_variable_zz", "+ * )", "snapshot.no_such_field_zz"]
# What only has to be answered, with either.
HOSTILE = ["", "snapshot.", "window[1000000000]", "(" * 200 + "1", "a" * 65536, "snapshot.id + \N{SNOWMAN}", "\0"]


def at_frame(session, target):
    """Launches, stops in weigh and returns what an inspection there needs."""
    session.start([target.lines["BP_FRAME"]])
    return references(session, target)


def references(session, target):
    frames = session.stack()
    frame = frames[0]["id"]
    scopes = session.client.request("scopes", dict(frameId=frame), session.a.timeout)["scopes"]
    scope = next(s for s in scopes if s["name"].lower().startswith("local"))
    variables = session.variables(scope["variablesReference"])
    expression = target.expression(variables)
    return dict(frame=frame, reference=scope["variablesReference"], expression=expression,
                value=str(session.evaluate(frame, expression)["result"]), names=sorted(v["name"] for v in variables))


def s1(session, target, result):
    """Pipelined bursts."""
    at = at_frame(session, target)
    c, answered = session.client, 0
    for stop in range(STOPS):
        if stop:
            session.resume("continue")
            at = references(session, target)
        pending = []
        for _ in range(BURSTS):
            pending += [
                ("stackTrace", c.start("stackTrace", dict(threadId=session.thread, startFrame=0, levels=20))),
                ("scopes", c.start("scopes", dict(frameId=at["frame"]))),
                ("variables", c.start("variables", dict(variablesReference=at["reference"]))),
                ("evaluate", c.start("evaluate", dict(expression=at["expression"], frameId=at["frame"], context="watch")))]
        for command, seq in pending:
            message, _ = c.response(seq, session.a.timeout)
            answered += 1
            body = message.get("body") or {}
            if command == "evaluate" and str(body.get("result")) != at["value"]:
                raise Failure(f"a pipelined evaluate answered {body.get('result')!r}, not {at['value']!r} as alone")
            if command == "variables" and sorted(v["name"] for v in body["variables"]) != at["names"]:
                raise Failure("a pipelined variables listed other names than alone")
    result["pipelined_requests"] = answered
    session.close_checked(result)


def s2(session, target, result):
    """Errors."""
    at = at_frame(session, target)
    c, timeout = session.client, session.a.timeout

    def ask(command, arguments):
        return c.request(command, arguments, timeout, check=False)

    wrong = []
    try:
        for expression in MUST_FAIL + HOSTILE:
            answer = ask("evaluate", dict(expression=expression, frameId=at["frame"], context="watch"))
            if answer.get("success") and expression in MUST_FAIL:
                wrong.append(f"evaluate {expression!r} answered success with {(answer.get('body') or {}).get('result')!r}")
        for command, arguments in [
                ("evaluate", dict(expression="1", frameId=987654321)),
                ("scopes", dict(frameId=987654321)),
                ("variables", dict(variablesReference=987654321)),
                ("setBreakpoints", dict(source=dict(path="/nonexistent/x"), breakpoints=[dict(line=10**9)]))]:
            ask(command, arguments)
        after = str(session.evaluate(at["frame"], at["expression"])["result"])
        if after != at["value"]:
            wrong.append(f"after the errors, evaluate answered {after!r}, not {at['value']!r}")
        session.resume("next")
    except Failure as e:
        hostile = next((c for c in reversed(c.sent.values())), "")
        wrong.append(f"{e} (expression {expression[:20]!r})" if hostile == "evaluate" else str(e))
    if wrong:
        raise Failure("; ".join(wrong))
    # lldb-dap 18 leaves on a command it does not know, so this is noted rather than required, and asked last.
    try:
        answer = ask("debugSpeedNoSuchCommand", {})
        result["notes"] = [f"unknown command: answered success: {str(bool(answer.get('success'))).lower()}"]
    except Died:
        result["notes"] = ["unknown command: the adapter left"]
        c.sent.pop(max(c.sent))  # asked for nothing an editor sends, so its answer is not accounted for
        return
    session.close_checked(result)


def adapter_ends(session, seconds=10):
    try:
        session.adapter.wait(seconds)
    except Exception:
        raise Failure(f"the adapter was still running {seconds} s later")


def s3(session, target, result):
    """The editor goes away."""
    at_frame(session, target)
    session.client.close_input()
    adapter_ends(session)
    left = session.reap()
    if left:
        raise Failure(f"left behind: {list(left.values())}")


def debuggee_of(session, target):
    """The process of the program being debugged, the deepest below the adapter that runs it."""
    binary = os.path.realpath(target.binary)
    found = None
    for pid in dap.descendants(session.adapter.pid):
        try:
            exe = os.path.realpath(f"/proc/{pid}/exe")
        except OSError:
            continue
        if exe == binary or target.debuggee() in dap.command_line(pid):
            found = pid
    if found is None:
        raise Failure("no debuggee process below the adapter")
    return found


def s4(session, target, result):
    """The debuggee is killed."""
    at_frame(session, target)
    c = session.client
    pid = debuggee_of(session, target)
    mark = c.mark()
    os.kill(pid, signal.SIGKILL)
    # A debugger may notice only when it next touches the program, as an editor's continue does.
    c.response(c.start("continue", dict(threadId=session.thread)), session.a.timeout, check=False)
    told = None
    try:
        message, _ = c.event(("terminated", "exited", "stopped"), 5, mark)
        told = message["event"]
    except Failure:
        pass
    state = dap.stat_of(pid)
    result["notes"] = [f"told the editor: {told or 'nothing within 5 s'}" +
                       ("; the debuggee stays a zombie until disconnect" if state and state[0] == "Z" else "")]
    # An editor told that the program ended asks for nothing but the disconnect.
    if told not in ("terminated", "exited"):
        c.request("stackTrace", dict(threadId=session.thread), session.a.timeout, check=False)
        c.request("threads", None, session.a.timeout, check=False)
    session.close_checked(result)


def s5(session, target, result):
    """Disconnect."""
    at_frame(session, target)
    session.client.request("disconnect", dict(terminateDebuggee=True), 20)
    session.client.close_input()
    adapter_ends(session)
    left = session.reap()
    if left:
        raise Failure(f"left behind: {list(left.values())}")


class Session(R.Session):
    def close_checked(self, result):
        """Disconnects as an editor does and requires the adapter and every process below it to be gone."""
        self.client.request("disconnect", dict(terminateDebuggee=True), 20, check=False)
        self.client.close_input()
        adapter_ends(self)
        if left := self.reap():
            raise Failure(f"left behind: {list(left.values())}")


def scenario(name, target, a, log):
    result = dict(status="pass", errors=[])
    session = Session(target, a, log)
    try:
        globals()[name](session, target, result)
    except (Failure, Died, OSError, KeyError, StopIteration, ValueError) as e:
        result.update(status="fail", errors=[str(e) or type(e).__name__])
    finally:
        client = session.client
        if session.adapter:
            session.abandon()
        if client:
            client.thread.join(2)
            result.update(sent=len(client.sent), received=len(client.answered),
                          hanging=sorted(client.unanswered().values()), unexpected=len(client.unexpected))
            if result["hanging"] or result["unexpected"]:
                result["status"] = "fail"
                result["errors"].append(f"unanswered {result['hanging']}, unexpected responses {result['unexpected']}")
            # A crash while it was needed has already failed the scenario as a lost answer; one as it exits is noted.
            code = session.adapter.returncode
            result["aborted_on_exit"] = bool(code and code < 0 and -code != signal.SIGKILL)
            if result["aborted_on_exit"]:
                result.setdefault("notes", []).append(f"the adapter ended with signal {-code}")
    return result


def markdown(report):
    names = report["config"]["scenarios"]
    lines = [f"## Debugger torture ({report['machine']['cpu']})", "",
             "| debugger | passed | " + " | ".join(names) + " | requests | answered | hanging |",
             "|" + "---|" * (len(names) + 5)]
    for r in report["results"]:
        if r["status"] != "skip":
            s = r["summary"]
            marks = " | ".join("pass" if r["scenarios"][n]["status"] == "pass" else "**FAIL**" for n in names)
            lines.append(f"| `{r['entry']}` | {s['passed']}/{s['total']} | {marks} | {s['sent_requests']} | "
                         f"{s['received_responses']} | {s['hanging_ids']} |")
    failures = [f"- `{r['entry']}` {n}: {error}" for r in report["results"] if r["status"] != "skip"
                for n, s in r["scenarios"].items() for error in s["errors"]]
    if failures:
        lines += ["", "### Failures", ""] + failures
    notes = {}
    for r in report["results"]:
        for n, s in r.get("scenarios", {}).items():
            for note in s.get("notes", []):
                notes.setdefault((r["entry"], note), []).append(n)
    if notes:
        lines += ["", "### Notes", ""] + [f"- `{entry}` {', '.join(found)}: {note}" for (entry, note), found in notes.items()]
    skipped = [f"- `{r['entry']}`: {r['detail'].splitlines()[0]}" for r in report["results"] if r["status"] == "skip"]
    if skipped:
        lines += ["", "### Skipped", ""] + skipped
    return "\n".join(lines) + "\n"


def run(a, chosen):
    import shutil, tempfile
    names = [n for n in a.scenarios.split(",") if n] if a.scenarios else SCENARIOS
    if unknown := [n for n in names if n not in SCENARIOS]:
        sys.exit(f"unknown scenario {', '.join(unknown)}; one of {', '.join(SCENARIOS)}")
    a.out = a.out or str(ROOT / "out" / "debug-torture.json")
    dap.adopt_orphans()
    R.pin(a)
    report = dict(mode="torture", machine=R.machine(), date=time.strftime("%Y-%m-%d"), load_start=os.getloadavg()[0],
                  config=dict(scenarios=names, bursts=BURSTS, stops=STOPS), versions={}, results=[])
    work_root = Path(tempfile.mkdtemp(prefix="debug-torture-"))
    try:
        for cls in chosen:
            target = cls(live=True) if cls is T.Haxeon else cls()
            row = dict(entry=cls.name, language=cls.language)
            report["results"].append(row)
            work = work_root / cls.name
            work.mkdir()
            with open(work / "adapter.log", "ab", buffering=0) as log:
                try:
                    target.prepare(work / "program")
                    report["versions"][cls.name] = target.version()
                    scenarios = {n: scenario(n, target, a, log) for n in names}
                except Skip as e:
                    row.update(status="skip", detail=str(e))
                    print(f"{cls.name:16}skipped: {e}", flush=True)
                    continue
                except Exception as e:
                    scenarios = {n: dict(status="fail", errors=[f"{type(e).__name__}: {e}"]) for n in names}
            passed = sum(s["status"] == "pass" for s in scenarios.values())
            summary = dict(passed=passed, total=len(names),
                           sent_requests=sum(s.get("sent", 0) for s in scenarios.values()),
                           received_responses=sum(s.get("received", 0) for s in scenarios.values()),
                           hanging_ids=sum(len(s.get("hanging", [])) for s in scenarios.values()),
                           aborted_on_exit=sum(s.get("aborted_on_exit", False) for s in scenarios.values()))
            row.update(status="ok" if passed == len(names) else "fail", scenarios=scenarios, summary=summary)
            print(f"{cls.name:16}{passed}/{len(names)} " + "; ".join(
                f"{n}: {s['errors'][0]}" for n, s in scenarios.items() if s["errors"]), flush=True)
            if a.verbose and passed != len(names):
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
    text = markdown(report)
    print("\n" + text)
    if a.markdown:
        Path(a.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(a.markdown).write_text(text)
    print(f"wrote {a.out}")
    return 1 if any(r["status"] == "fail" for r in report["results"]) else 0


if __name__ == "__main__":
    sys.exit(R.main(["--mode", "torture", *sys.argv[1:]]))
