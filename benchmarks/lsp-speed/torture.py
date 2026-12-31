#!/usr/bin/env python3
"""Cross-language LSP Torture & Stress Suite.

Reuses benchmarks/lsp-speed/run.py's Server adapters, stdio JSON-RPC harness, compile-speed/gen.py
project generator, and systemd scope RSS tracking to stress-test LSP 3.17 servers across 6 capability-gated
scenarios:

  S1  Tab-Open Pipeline Storm (didOpen + concurrent symbols, folding, tokens, inlay hints, pull/workspace
      diagnostics, hover, completion — enforces 100% response-ID accounting, 0 hangs, 0 -32603, 0 crashes)
  S2  Preemption / Interactive Latency Under Load (wide Holder<T> signature edit + workspace/diagnostic
      with 10 hover/completion probes spaced 150 ms apart while running)
  S3  $/cancelRequest + Broken-Syntax Typing Storm (30 rapid broken-syntax cycles + pipelined requests
      + immediate $/cancelRequest + clean recovery timing)
  S4  200-Edit Non-Stop Soak + RSS Curve (200 back-to-back edits interleaved with hover/completion/
      references/tokens with zero idle pause; systemd RSS sampled every 20 edits)
  S5  Disk Storm (git checkout simulation: mutate/revert shared Holder<T> + closed unit on disk with
      workspace/didChangeWatchedFiles; verify dependent errors appear and clear)
  S6  UTF-16 Emoji + CRLF + Out-of-Range Position Fuzz (astral emoji + CRLF before target + UTF-16
      incremental edit + mid-surrogate/EOF/OOB position fuzzing)

Usage:
  ./benchmarks/lsp-speed/torture.py --list
  ./benchmarks/lsp-speed/torture.py --sizes 100 --only haxeon,tsgo,dart,swift
  ./benchmarks/lsp-speed/run.py --mode torture --sizes 100 --only haxeon
"""
import argparse, collections, copy, json, math, os, platform, re, shutil, statistics, subprocess, sys, tempfile
import threading, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import run as lsp

SCENARIOS = ("s1", "s2", "s3", "s4", "s5", "s6")
SCENARIO_TITLES = {
    "s1": "S1 Storm",
    "s2": "S2 Preempt",
    "s3": "S3 Cancel",
    "s4": "S4 Soak200",
    "s5": "S5 Disk",
    "s6": "S6 UTF16/Fuzz",
}

CANCEL_CODES = {-32800, -32801, -32802}  # RequestCancelled, ContentModified, ServerCancelled
# On OOB/negative fuzz probes: InvalidParams (-32602), ParseError (-32700, e.g. gopls rejecting -1 for uint32),
# explicit bounds-check rejections like Dart's InvalidFileLineCol (-32004), and gopls's non-fatal ErrUnknown (0,
# e.g. "column is beyond end of line" / "no identifier found") are acceptable; InternalError (-32603) and
# UnhandledError (-32001) are forbidden.
FUZZ_ALLOWED_CODES = CANCEL_CODES | {-32602, -32700, -32004, 0}
INTERNAL_ERROR_CODE = -32603

STDERR_CRASH_PATTERNS = [
    re.compile(r"segmentation fault", re.I),
    re.compile(r"\bsegfault\b", re.I),
    re.compile(r"\bsigsegv\b", re.I),
    re.compile(r"\bsigabrt\b", re.I),
    re.compile(r"\bsigbus\b", re.I),
    re.compile(r"\bpanic:", re.I),
    re.compile(r"panicked at", re.I),
    re.compile(r"uncaught exception", re.I),
    re.compile(r"unhandled exception", re.I),
    re.compile(r"stack overflow", re.I),
    re.compile(r"fatal error", re.I),
    re.compile(r"assertion failed", re.I),
    re.compile(r"null access", re.I),
    re.compile(r"invalid field access", re.I),
    re.compile(r"called from ", re.I),
]


# --- UTF-16 helpers and statistics ---

def utf16_len(s):
    return len(s.encode("utf-16-le")) // 2


def utf16_position(text, offset):
    line = text.count("\n", 0, offset)
    line_start = text.rfind("\n", 0, offset) + 1
    return dict(line=line, character=utf16_len(text[line_start:offset]))


def utf16_change(old, new):
    """Incremental LSP content change with UTF-16 positions, never splitting a CRLF pair."""
    start = len(os.path.commonprefix([old, new]))
    if start > 0 and ((start < len(old) and old[start - 1:start + 1] == "\r\n")
                      or (start < len(new) and new[start - 1:start + 1] == "\r\n")):
        start -= 1
    rest = min(len(old), len(new)) - start
    tail = len(os.path.commonprefix([old[len(old) - rest:][::-1], new[len(new) - rest:][::-1]])) if rest > 0 else 0
    end_old = len(old) - tail
    end_new = len(new) - tail
    if tail > 0 and ((end_old > start and old[end_old - 1:end_old + 1] == "\r\n")
                     or (end_new > start and new[end_new - 1:end_new + 1] == "\r\n")):
        end_old += 1
        end_new += 1
    return dict(range=dict(start=utf16_position(old, start), end=utf16_position(old, end_old)), text=new[start:end_new])


def percentile(values, p):
    if not values:
        return None
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, math.ceil((p / 100.0) * len(ordered)) - 1))
    return round(ordered[idx], 2)


def stats_summary(values):
    if not values:
        return None
    return dict(
        count=len(values),
        p50=percentile(values, 50),
        p95=percentile(values, 95),
        max=round(max(values), 2),
    )


def rss_slope_per_100(curve):
    """Ordinary least-squares slope of RSS (MiB) per 100 edits over the sampled curve."""
    if len(curve) < 2:
        return None
    xs = [pt["edit"] for pt in curve]
    ys = [pt["rss_mib"] for pt in curve]
    mx = sum(xs) / len(xs)
    my = sum(ys) / len(ys)
    denom = sum((x - mx) ** 2 for x in xs)
    if denom == 0:
        return 0.0
    slope_per_edit = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / denom
    return round(slope_per_edit * 100.0, 2)


def hover_text(result):
    if not result:
        return ""
    contents = result.get("contents")
    if not contents:
        return ""
    if isinstance(contents, str):
        return contents
    if isinstance(contents, list):
        return "\n".join(c if isinstance(c, str) else str((c or {}).get("value", "")) for c in contents).strip()
    if isinstance(contents, dict):
        return str(contents.get("value", "")).strip()
    return json.dumps(contents)


def completion_names(result):
    items = result.get("items", []) if isinstance(result, dict) else (result or [])
    names = set()
    for item in items:
        if not isinstance(item, dict):
            continue
        for key in ("filterText", "label"):
            val = item.get(key)
            if isinstance(val, str):
                m = re.match(r"\W*(\w*)", val)
                if m and m[1]:
                    names.add(m[1])
    return names


def torture_client_capabilities():
    """Extends lsp-speed's client capabilities with the LSP 3.17 features S1-S6 probe."""
    caps = copy.deepcopy(lsp.client_capabilities())
    caps["workspace"]["inlayHint"] = dict(refreshSupport=True)
    td = caps["textDocument"]
    td["documentSymbol"] = dict(hierarchicalDocumentSymbolSupport=True)
    td["foldingRange"] = dict(lineFoldingOnly=True)
    td["inlayHint"] = dict(dynamicRegistration=True)
    td["references"] = dict(dynamicRegistration=True)
    td["codeAction"] = dict(dynamicRegistration=True)
    return caps


# --- Program extensions for torture scenarios ---

class TortureProgram:
    """Wraps lsp.Program with extra targets needed by S1-S6 (peer unit, callee anchors, broken syntax, CRLF+emoji)."""

    def __init__(self, source, units, tree):
        self.base_prog = lsp.Program(source, units, tree)
        self.source = source
        self.units = units
        middle = lsp.gen.middle(units)
        files = {p.stem.lower(): p.relative_to(tree) for p in sorted(tree.rglob("*")) if p.is_file()}
        self.unit = self.base_prog.unit
        self.callee = self.base_prog.callee
        self.peer = files[f"unit_{middle + 1}"] if source == "cmake" else files[f"u{middle + 1}"]
        self.holder = self.base_prog.holder
        self.base = self.base_prog.base
        self.callee_base = (tree / self.callee).read_text()
        self.peer_base = (tree / self.peer).read_text()
        self.holder_base = self.base_prog.holder_base
        self.anchor = self.base_prog.anchor
        self.value_field = self.anchor[2]  # "Value" (Go/C#) or "value"
        self.members = self.base_prog.members
        self.indent = self.anchor[1]
        self.semi = ";" if self.anchor[0].rstrip().endswith(";") else ""

    def text(self, k=0, error=None, line=None):
        return self.base_prog.text(k=k, error=error, line=line)

    def holder_with_field(self, n, scratch):
        return self.base_prog.holder_with_field(n, scratch)

    def holder_mutated(self):
        """Valid Holder<T> on disk with its public value/Value field renamed so every dependent unit errors."""
        if self.source == "cmake":
            mutated = re.sub(r"\bHolderMap\b", "HolderMapRenamed", self.holder_base)
            if mutated == self.holder_base:
                raise RuntimeError(f"failed to rename HolderMap in {self.holder}")
            return mutated
        renamed = f"{self.value_field}Renamed"
        mutated = re.sub(rf"\b{re.escape(self.value_field)}\b", renamed, self.holder_base)
        if mutated == self.holder_base:
            raise RuntimeError(f"failed to rename {self.value_field!r} in {self.holder}")
        return mutated

    def peer_with_k(self, delta=1):
        pattern = r"set\(k (\d+)\)" if self.source == "cmake" else r"\bk :?= (\d+)"
        m = re.search(pattern, self.peer_base)
        if not m:
            return self.peer_base + "\n"
        return self.peer_base[:m.start(1)] + str(int(m[1]) + delta) + self.peer_base[m.end(1):]

    def b_position(self, text):
        if self.source == "cmake":
            m = re.search(r"HolderLocal_\d+\(b ", text)
            if not m:
                raise RuntimeError("could not locate `HolderLocal_<n>(b ` anchor in cmake text")
            return utf16_position(text, m.start())
        m = re.search(r"b\.(?=[vV]alue\b)", text)
        if not m:
            raise RuntimeError("could not locate `b.value` anchor in text")
        return utf16_position(text, m.start())

    def value_position(self, text):
        if self.source == "cmake":
            m = re.search(r"\bset\((?=acc\b)", text)
            if not m:
                return self.b_position(text)
            return utf16_position(text, m.start())
        m = re.search(r"(?<=b\.)[vV]alue\b", text)
        if not m:
            raise RuntimeError("could not locate `value` member anchor in text")
        return utf16_position(text, m.start())

    def dot_position(self, text):
        """UTF-16 position immediately after `b.` (or inside `Holder` call for CMake) on an unedited file."""
        if self.source == "cmake":
            m = re.search(r"HolderLocal_\d+\(", text)
            if m:
                return utf16_position(text, m.start() + 6)
        return self.value_position(text)

    def callee_call_position(self, text):
        if self.source == "cmake":
            m = re.search(r"helper_\d+\(acc ", text)
            return utf16_position(text, m.start()) if m else self.b_position(text)
        m = re.search(r"[hH]elper\d*(?=\(acc\))", text)
        if not m:
            return self.b_position(text)
        return utf16_position(text, m.start())

    def inserted_line_end(self, text, line_content):
        needle = "\n" + self.indent + line_content + "\n"
        idx = text.index(needle) + 1 + len(self.indent) + len(line_content)
        return utf16_position(text, idx)

    def broken_lines(self):
        """Rotating broken-syntax lines (with one valid intermediate line); ends on broken syntax for default 30 cycles."""
        if self.source == "cmake":
            return [
                "Holder(",
                "if(TRUE",
                'set(tmp_noop "ok")',
                'set(tmp_bad "unclosed string',
                "endif()",
                'if((("unclosed',
            ]
        v = self.value_field
        return [
            "b.",
            "if (true) {",
            f"acc = acc + 0{self.semi}",
            f'acc = (b.{v} + (1 + "',
            f"acc = b.{v} + * / ???",
            '((({{{{[[["',
        ]

    def crlf_emoji_text(self, k=0):
        """Valid source for self.unit with CRLF line endings and astral emojis + accents BEFORE `b.value` on the same line."""
        src = self.text(k=k)
        if self.source == "cmake":
            src = "# 🚀😀✨ café résumé — UTF-16 CRLF torture\n" + src
            target_re = re.compile(rf"^({re.escape(self.indent)})(HolderLocal_\d+\(b )", re.M)
            m = target_re.search(src)
            if not m:
                raise RuntimeError("failed to inject inline emoji before HolderLocal in cmake")
            src = src[:m.start()] + f"{m[1]}#[[ 🚀😀✨ café ]] {m[2]}" + src[m.end():]
            return src.replace("\r\n", "\n").replace("\n", "\r\n")
        prefix_comment = "# 🚀😀✨ café résumé — UTF-16 CRLF torture\n" if self.source == "nim" else "// 🚀😀✨ café résumé — UTF-16 CRLF torture\n"
        src = prefix_comment + src
        target_re = re.compile(rf"^({re.escape(self.indent)})acc = \((b\.{re.escape(self.value_field)} )", re.M)
        m = target_re.search(src)
        if not m:
            raise RuntimeError(f"failed to inject inline emoji before b.{self.value_field} in {self.source}")
        if self.source == "zig":
            replacement = f'{m[1]}_ = "🚀😀✨ café"; acc = ({m[2]}'
        elif self.source == "nim":
            replacement = f"{m[1]}acc = (#[ 🚀😀✨ café ]# {m[2]}"
        else:
            replacement = f"{m[1]}acc = (/* 🚀😀✨ café */ {m[2]}"
        src = src[:m.start()] + replacement + src[m.end():]
        return src.replace("\r\n", "\n").replace("\n", "\r\n")


# --- Pipelined accounting JSON-RPC client ---

class PendingRequest:
    """Handle for an in-flight JSON-RPC request."""

    def __init__(self, client, req_id, method, sent_at):
        self.client = client
        self.id = req_id
        self.method = method
        self.sent_at = sent_at

    def wait(self, timeout):
        return self.client.wait_response(self.id, timeout)


class TortureClient(lsp.Client):
    """Extends lsp.Client with pipelined async requests, $/cancelRequest, dynamic capability tracking, and 100% ID accounting."""

    def __init__(self, process, settings, log):
        self.sent = {}  # id -> dict(method, sent_at)
        self.accounted = {}  # id -> dict(id, method, elapsed_ms, result, error, late, timed_out)
        self.duplicate_ids = []
        self.unknown_ids = []
        self.timed_out_ids = []
        self.internal_errors = []
        self.dynamic_methods = set()
        self.workspace_diag_dynamic = False
        self.server_requests = 0
        super().__init__(process, settings, log)

    def receive(self, message, at):
        method, params = message.get("method"), message.get("params") or {}
        if method and "id" in message:
            self.server_requests += 1
        super().receive(message, at)
        with self.changed:
            if not method and "id" in message:
                req_id = message.get("id")
                info = self.sent.get(req_id)
                if info is None:
                    self.unknown_ids.append(req_id)
                elif req_id in self.accounted:
                    self.duplicate_ids.append(req_id)
                else:
                    err = message.get("error")
                    rec = dict(
                        id=req_id,
                        method=info["method"],
                        elapsed_ms=round((at - info["sent_at"]) * 1000.0, 2),
                        result=None if err else message.get("result"),
                        error=err,
                        late=req_id in self.timed_out_ids,
                        timed_out=False,
                    )
                    self.accounted[req_id] = rec
                    if err and err.get("code") == INTERNAL_ERROR_CODE:
                        self.internal_errors.append(f"id={req_id} {info['method']}: -32603 {err.get('message', '')}")
            elif method == "client/registerCapability":
                for reg in params.get("registrations") or []:
                    m = reg.get("method")
                    if m:
                        self.dynamic_methods.add(m)
                    if m == "textDocument/diagnostic":
                        opts = reg.get("registerOptions") or {}
                        if opts.get("workspaceDiagnostics"):
                            self.workspace_diag_dynamic = True
            self.changed.notify_all()

    def send_request(self, method, params):
        req_id = next(self.ids)
        sent_at = time.perf_counter()
        with self.changed:
            self.sent[req_id] = dict(method=method, sent_at=sent_at)
        self.send(id=req_id, method=method, params=params)
        return PendingRequest(self, req_id, method, sent_at)

    def cancel(self, req_id):
        self.notify("$/cancelRequest", dict(id=req_id))

    def wait_response(self, req_id, timeout):
        deadline = time.perf_counter() + timeout
        with self.changed:
            while req_id not in self.accounted:
                if self.closed:
                    info = self.sent.get(req_id, {})
                    raise lsp.Died(f"server exited while waiting for {info.get('method', '?')} (id={req_id}): {self.closed}")
                left = deadline - time.perf_counter()
                if left <= 0:
                    if req_id not in self.timed_out_ids:
                        self.timed_out_ids.append(req_id)
                    info = self.sent.get(req_id, {})
                    return dict(
                        id=req_id,
                        method=info.get("method", "?"),
                        elapsed_ms=round((time.perf_counter() - info.get("sent_at", time.perf_counter())) * 1000.0, 2),
                        result=None,
                        error=None,
                        late=False,
                        timed_out=True,
                    )
                self.changed.wait(left)
            self.responses.pop(req_id, None)
            return self.accounted[req_id]

    def drain(self, pending, timeout):
        """Waits for all PendingRequest handles in `pending` within a shared deadline."""
        deadline = time.perf_counter() + timeout
        results = []
        for req in pending:
            left = max(0.001, deadline - time.perf_counter())
            results.append(req.wait(left))
        return results

    def request_retry(self, method, params, timeout, max_retries=12):
        """Synchronous request that retries on ContentModified/ServerCancelled while keeping full ID accounting."""
        deadline = time.perf_counter() + timeout
        last = None
        for _ in range(max_retries):
            left = deadline - time.perf_counter()
            if left <= 0:
                break
            req = self.send_request(method, params)
            rec = req.wait(left)
            last = rec
            if rec["timed_out"]:
                return rec
            err = rec["error"]
            if not err or err.get("code") not in lsp.RETRY_CODES:
                return rec
            time.sleep(0.01)
        return last

    def code_breakdown(self):
        counts = collections.Counter()
        for rec in self.accounted.values():
            err = rec["error"]
            counts["ok" if not err else str(err.get("code"))] += 1
        return dict(sorted(counts.items()))

    def audit(self, allowed_error_codes, stderr_path=None):
        hanging = [rid for rid in self.sent if rid not in self.accounted or rid in self.timed_out_ids]
        unexpected = []
        for rid, rec in self.accounted.items():
            err = rec["error"]
            if err:
                code = err.get("code")
                if code == INTERNAL_ERROR_CODE:
                    continue
                if allowed_error_codes is not None and code not in allowed_error_codes:
                    unexpected.append(f"id={rid} {rec['method']} err({code}): {str(err.get('message', ''))[:120]}")
        stderr_crashes = []
        if stderr_path and Path(stderr_path).exists():
            text = Path(stderr_path).read_text(errors="replace")
            for pat in STDERR_CRASH_PATTERNS:
                m = pat.search(text)
                if m:
                    start = max(0, m.start() - 80)
                    snippet = text[start:m.end() + 120].replace("\n", " ").strip()
                    stderr_crashes.append(f"{pat.pattern}: {snippet}")
                    break
        crashes = (1 if self.closed else 0) + (1 if stderr_crashes and not self.closed else 0)
        issues = []
        if hanging:
            sample = ", ".join(f"id={rid}({self.sent[rid]['method']})" for rid in hanging[:6])
            issues.append(f"hanging IDs ({len(hanging)}): {sample}")
        if self.duplicate_ids:
            issues.append(f"duplicate response IDs ({len(self.duplicate_ids)}): {self.duplicate_ids[:6]}")
        if self.unknown_ids:
            issues.append(f"unknown response IDs ({len(self.unknown_ids)}): {self.unknown_ids[:6]}")
        if self.internal_errors:
            issues.append(f"-32603 internal errors ({len(self.internal_errors)}): {'; '.join(self.internal_errors[:4])}")
        if unexpected:
            issues.append(f"unexpected errors ({len(unexpected)}): {'; '.join(unexpected[:4])}")
        if self.closed:
            issues.append(f"server exited unexpectedly: {self.closed}")
        if stderr_crashes:
            issues.append(f"stderr crash marker: {stderr_crashes[0]}")
        return dict(
            sent=len(self.sent),
            received=len(self.accounted),
            hanging_ids=len(hanging),
            duplicate_ids=len(self.duplicate_ids),
            unknown_ids=len(self.unknown_ids),
            internal_errors_32603=len(self.internal_errors),
            crashes=crashes,
            code_breakdown=self.code_breakdown(),
            issues=issues,
            ok=not issues,
        )


# --- Torture session (one isolated server process per scenario) ---

class TortureSession:
    """One isolated LSP process in its own systemd scope (or process tree) for running a torture scenario."""

    def __init__(self, server, program, work, state, scoped, timeout, scenario_id):
        self.server = server
        self.program = program
        self.work = work
        self.state = state
        self.timeout = timeout
        self.scenario_id = scenario_id
        self.texts = {}
        self.versions = {}
        self.k = 0
        self.unit = work / program.unit
        self.callee = work / program.callee
        self.peer = work / program.peer
        self.holder = work / program.holder
        self.capabilities = {}
        self.incremental = False
        self.token_methods = []
        self.token_result = None
        self.stderr_path = state / f"{scenario_id}.stderr.log"
        self.log_path = state / f"{scenario_id}.server.log"
        self.stderr_fh = open(self.stderr_path, "wb", buffering=0)
        self.log_fh = open(self.log_path, "wb", buffering=0)

        command = ["bash", "-c", 'read -r; exec "$@"', "server", *server.command(work)]
        unit_name = lsp.cs.scope_unit().replace("compile-bench", f"lsp-torture-{scenario_id}")
        process = subprocess.Popen(
            (lsp.cs.scope_prefix(unit_name) if scoped else []) + command,
            cwd=work,
            env=server.env(state),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.stderr_fh,
        )
        self.tree = lsp.ScopeTree(process, unit_name) if scoped else lsp.ProcessTree(process)
        self.memory = lsp.Memory(self.tree)
        self.client = TortureClient(process, server.settings, self.log_fh)

    def start(self):
        self.tree.process.stdin.write(b"\n")
        self.tree.process.stdin.flush()
        folder = dict(uri=self.work.as_uri(), name="bench")
        options = self.server.initialization_options
        init_req = self.client.send_request(
            "initialize",
            dict(
                processId=os.getpid(),
                clientInfo=dict(name="lsp-torture"),
                rootUri=folder["uri"],
                rootPath=str(self.work),
                workspaceFolders=[folder],
                capabilities=torture_client_capabilities(),
                **({"initializationOptions": options} if options else {}),
            ),
        )
        rec = init_req.wait(self.timeout)
        if rec["timed_out"]:
            raise lsp.Failure(f"initialize timed out after {self.timeout:g} s")
        if rec["error"]:
            raise lsp.Failure(f"initialize failed: {rec['error']}")
        offered = self.capabilities = (rec["result"] or {}).get("capabilities") or {}
        sync = offered.get("textDocumentSync", 0)
        self.incremental = (sync.get("change", 0) if isinstance(sync, dict) else sync) == 2
        semantic = offered.get("semanticTokensProvider") or {}
        full = semantic.get("full") if isinstance(semantic, dict) else False
        self.token_methods = (["full"] if full else []) + (["full/delta"] if isinstance(full, dict) and full.get("delta") else [])
        if not self.token_methods and isinstance(semantic, dict) and semantic.get("range"):
            self.token_methods = ["range"]
        diag = offered.get("diagnosticProvider")
        if diag:
            self.client.pull_identifiers.append(diag.get("identifier") if isinstance(diag, dict) else None)
        self.client.notify("initialized", {})
        if self.server.configuration:
            self.client.notify("workspace/didChangeConfiguration", dict(settings=self.server.configuration))

    def has(self, feature):
        cap = self.capabilities
        dyn = self.client.dynamic_methods
        if feature == "documentSymbol":
            return bool(cap.get("documentSymbolProvider")) or "textDocument/documentSymbol" in dyn
        if feature == "foldingRange":
            return bool(cap.get("foldingRangeProvider")) or "textDocument/foldingRange" in dyn
        if feature == "semanticTokens":
            return bool(self.token_methods) or "textDocument/semanticTokens" in dyn
        if feature == "inlayHint":
            return bool(cap.get("inlayHintProvider")) or "textDocument/inlayHint" in dyn
        if feature == "diagnostic":
            return bool(self.client.pull_identifiers)
        if feature == "workspaceDiagnostic":
            diag = cap.get("diagnosticProvider")
            return (isinstance(diag, dict) and bool(diag.get("workspaceDiagnostics"))) or self.client.workspace_diag_dynamic
        if feature == "hover":
            return bool(cap.get("hoverProvider")) or "textDocument/hover" in dyn
        if feature == "completion":
            return bool(cap.get("completionProvider")) or "textDocument/completion" in dyn
        if feature == "definition":
            return bool(cap.get("definitionProvider")) or "textDocument/definition" in dyn
        if feature == "references":
            return bool(cap.get("referencesProvider")) or "textDocument/references" in dyn
        return False

    def capability_summary(self):
        return dict(
            diagnostics="pull" if self.has("diagnostic") else "push",
            workspace_diagnostics=self.has("workspaceDiagnostic"),
            document_symbol=self.has("documentSymbol"),
            folding_range=self.has("foldingRange"),
            semantic_tokens=list(self.token_methods),
            inlay_hint=self.has("inlayHint"),
            hover=self.has("hover"),
            completion=self.has("completion"),
            definition=self.has("definition"),
            references=self.has("references"),
            position_encoding=self.capabilities.get("positionEncoding", "utf-16"),
        )

    def document(self, path):
        return dict(uri=path.as_uri())

    def open(self, path, text=None):
        content = path.read_text() if text is None else text
        self.texts[path] = content
        self.versions[path] = 1
        self.client.notify(
            "textDocument/didOpen",
            dict(textDocument=dict(self.document(path), languageId=self.server.language_id, version=1, text=content)),
        )

    def close(self, path):
        self.client.notify("textDocument/didClose", dict(textDocument=self.document(path)))
        self.texts.pop(path, None)
        self.versions.pop(path, None)

    def edit(self, path, text, force_full=False):
        self.versions[path] = self.versions.get(path, 1) + 1
        use_inc = self.incremental and not force_full and path in self.texts
        changes = [utf16_change(self.texts[path], text)] if use_inc else [dict(text=text)]
        params = dict(textDocument=dict(self.document(path), version=self.versions[path]), contentChanges=changes)
        self.texts[path] = text
        start = time.perf_counter()
        self.client.notify("textDocument/didChange", params)
        return start

    def edit_range(self, path, start_pos, end_pos, replacement, new_full_text):
        self.versions[path] = self.versions.get(path, 1) + 1
        changes = [dict(range=dict(start=start_pos, end=end_pos), text=replacement)] if self.incremental else [dict(text=new_full_text)]
        params = dict(textDocument=dict(self.document(path), version=self.versions[path]), contentChanges=changes)
        self.texts[path] = new_full_text
        start = time.perf_counter()
        self.client.notify("textDocument/didChange", params)
        return start

    def save(self, path, scenario=None):
        if scenario is None or scenario in self.server.saves:
            path.write_text(self.texts[path])
            self.client.notify("textDocument/didSave", dict(textDocument=self.document(path)))
            self.client.notify("workspace/didChangeWatchedFiles", dict(changes=[dict(self.document(path), type=2)]))

    def next_k(self):
        self.k += 1
        return self.k

    def settle(self, cap=None):
        deadline = time.perf_counter() + (cap or self.timeout)
        step, used, idle = 0.08, self.tree.cpu(), 0.0
        while idle < self.server.quiet:
            if time.perf_counter() > deadline:
                return False
            if self.client.closed:
                raise lsp.Died(f"the server left: {self.client.closed}")
            began = time.perf_counter()
            time.sleep(step)
            now = self.tree.cpu()
            busy = (now - used) / max(0.001, time.perf_counter() - began) > 0.05 or bool(self.client.progress)
            idle, used = (0.0 if busy else idle + step), now
        return True

    def warm_hover(self, path, pos=None):
        """Ensures the server has finished cold loading and returns a valid Holder hover."""
        if not self.has("hover"):
            self.settle(cap=min(self.timeout, 30))
            return None
        target = pos or self.program.b_position(self.texts[path])
        deadline = time.perf_counter() + self.timeout
        while time.perf_counter() < deadline:
            rec = self.client.request_retry(
                "textDocument/hover",
                dict(textDocument=self.document(path), position=target),
                max(1.0, deadline - time.perf_counter()),
            )
            if rec and not rec["timed_out"] and not rec["error"] and self.server.hover_expect in hover_text(rec["result"]):
                return rec
            if rec and rec["timed_out"]:
                raise lsp.Failure(f"warm hover timed out after {self.timeout:g} s")
            if rec and rec["error"] and rec["error"].get("code") not in CANCEL_CODES:
                raise lsp.Failure(f"warm hover failed: {rec['error']}")
            time.sleep(0.05)
        raise lsp.Failure(f"warm hover never returned {self.server.hover_expect} within {self.timeout:g} s")

    def errors_pulled(self, path, timeout):
        identifiers = list(dict.fromkeys(self.client.pull_identifiers))
        items = []
        at = time.perf_counter()
        for identifier in identifiers:
            params = dict(textDocument=self.document(path), **({"identifier": identifier} if identifier else {}))
            rec = self.client.request_retry("textDocument/diagnostic", params, timeout)
            if not rec or rec["timed_out"]:
                raise lsp.Failure(f"textDocument/diagnostic timed out after {timeout:g} s")
            if rec["error"]:
                raise lsp.Failure(f"textDocument/diagnostic error: {rec['error']}")
            items += (rec["result"] or {}).get("items", [])
            at = time.perf_counter()
        return [d for d in items if d.get("severity", lsp.ERROR) == lsp.ERROR], at

    def latest_pushed_errors(self, path):
        """Latest pushed error diagnostics for `path`, or None if nothing has been published yet."""
        key = os.path.realpath(path)
        with self.client.changed:
            pushes = list(self.client.published[key])
        if not pushes:
            return None
        return [d for d in pushes[-1][2] if d.get("severity", lsp.ERROR) == lsp.ERROR]

    def verify_clean_initial(self, path, timeout):
        """Verifies a freshly opened clean file has 0 errors (pull queries directly; push allows silence or empty list)."""
        if self.client.pull_identifiers:
            self.wait_errors(path, 0.0, lambda errs: not errs, "initial clean diagnostics", timeout=timeout)
            return
        errs = self.latest_pushed_errors(path)
        if errs:
            raise lsp.Failure(f"initial clean file reported {len(errs)} error(s): {errs[0].get('message', '')[:120]}")
    def wait_errors(self, path, since, wanted, what, timeout=None):
        limit = timeout or self.timeout
        deadline = time.perf_counter() + limit
        if self.client.pull_identifiers:
            while True:
                left = max(0.5, deadline - time.perf_counter())
                errors, at = self.errors_pulled(path, left)
                if wanted(errors):
                    return at
                if time.perf_counter() > deadline:
                    raise lsp.Failure(f"no {what} within {limit:g} s (last errors: {len(errors)})")
                time.sleep(0.03)
        key = os.path.realpath(path)
        version = self.versions.get(path)

        def pushed():
            for at, of, diagnostics in self.client.published[key]:
                if at > since and (version is None or of in (None, version)):
                    errs = [d for d in diagnostics if d.get("severity", lsp.ERROR) == lsp.ERROR]
                    if wanted(errs):
                        return at
            return None

        return self.client.wait(pushed, limit, what)

    def send_tokens(self, path, prefer_delta=False):
        method = self.token_methods[0]
        params = dict(textDocument=self.document(path))
        if prefer_delta and "full/delta" in self.token_methods and self.token_result:
            method = "full/delta"
            params["previousResultId"] = self.token_result
        elif method == "range":
            text = self.texts[path]
            params["range"] = dict(start=dict(line=0, character=0), end=utf16_position(text, len(text)))
        return method, self.client.send_request(f"textDocument/semanticTokens/{method}", params)

    def close_session(self):
        try:
            if not self.client.closed:
                req = self.client.send_request("shutdown", None)
                req.wait(3.0)
                self.client.notify("exit", None)
                self.tree.process.wait(3.0)
        except (lsp.Failure, subprocess.TimeoutExpired, OSError):
            pass
        self.memory.done.set()
        self.tree.stop()
        self.stderr_fh.close()
        self.log_fh.close()


# --- The 6 Torture Scenarios ---

def run_s1_tab_open_storm(sess, cfg):
    """S1: didOpen + concurrent tab-open pipeline storm (cold + warm second tab)."""
    skipped = []
    per_method = collections.defaultdict(list)
    hover_times = []

    def fire_storm(path, label):
        text = sess.texts[path]
        line_count = text.count("\n") + 1
        b_pos = sess.program.b_position(text)
        callee_pos = sess.program.callee_call_position(text)
        dot_pos = sess.program.dot_position(text)
        storm = []

        if sess.has("documentSymbol"):
            storm.append(("documentSymbol", sess.client.send_request("textDocument/documentSymbol", dict(textDocument=sess.document(path)))))
        else:
            skipped.append("documentSymbol")

        if sess.has("foldingRange"):
            storm.append(("foldingRange", sess.client.send_request("textDocument/foldingRange", dict(textDocument=sess.document(path)))))
        else:
            skipped.append("foldingRange")

        if sess.has("semanticTokens"):
            _, req = sess.send_tokens(path, prefer_delta=False)
            storm.append(("semanticTokens", req))
        else:
            skipped.append("semanticTokens")

        if sess.has("inlayHint"):
            storm.append(("inlayHint", sess.client.send_request(
                "textDocument/inlayHint",
                dict(textDocument=sess.document(path), range=dict(start=dict(line=0, character=0), end=utf16_position(text, len(text)))),
            )))
        else:
            skipped.append("inlayHint")

        if sess.has("diagnostic"):
            for identifier in dict.fromkeys(sess.client.pull_identifiers):
                params = dict(textDocument=sess.document(path), **({"identifier": identifier} if identifier else {}))
                storm.append(("diagnostic", sess.client.send_request("textDocument/diagnostic", params)))
        else:
            skipped.append("diagnostic(pull)")

        if sess.has("workspaceDiagnostic"):
            storm.append(("workspace/diagnostic", sess.client.send_request("workspace/diagnostic", dict(previousResultIds=[]))))
        else:
            skipped.append("workspace/diagnostic")

        if sess.has("hover"):
            storm.append(("hover#1", sess.client.send_request("textDocument/hover", dict(textDocument=sess.document(path), position=b_pos))))
            storm.append(("hover#2", sess.client.send_request("textDocument/hover", dict(textDocument=sess.document(path), position=callee_pos))))
        else:
            skipped.append("hover")

        if sess.has("completion"):
            storm.append(("completion", sess.client.send_request(
                "textDocument/completion",
                dict(textDocument=sess.document(path), position=dot_pos, context=dict(triggerKind=1)),
            )))
        else:
            skipped.append("completion")

        t0 = time.perf_counter()
        records = sess.client.drain([req for _, req in storm], sess.timeout)
        elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        for (name, _), rec in zip(storm, records):
            per_method[f"{label}:{name}"].append(rec["elapsed_ms"])
            if name.startswith("hover") and not rec["timed_out"]:
                hover_times.append(rec["elapsed_ms"])
        return elapsed_ms, len(storm)

    # Wave 1: cold tab open on middle unit.
    sess.open(sess.unit)
    cold_ms, cold_count = fire_storm(sess.unit, "cold")

    # Settle, then Wave 2: warm second tab open on callee unit.
    sess.settle(cap=min(sess.timeout, 30))
    sess.open(sess.callee)
    warm_ms, warm_count = fire_storm(sess.callee, "warm")

    # Post-storm sanity: confirm server still gives valid Holder hover.
    errors = []
    if sess.has("hover"):
        sanity = sess.warm_hover(sess.unit)
        if not sanity or sess.server.hover_expect not in hover_text(sanity["result"]):
            errors.append(f"post-storm hover did not return {sess.server.hover_expect}")

    hover_stats = stats_summary(hover_times)
    metrics = dict(
        cold_storm_ms=cold_ms,
        warm_storm_ms=warm_ms,
        pipelined_requests=cold_count + warm_count,
        storm_hover_ms=hover_stats,
        storm_hover_p95_ms=hover_stats["p95"] if hover_stats else None,
        per_method_ms={k: v[0] for k, v in per_method.items()},
        skipped_capabilities=sorted(set(skipped)),
    )
    return metrics, errors, CANCEL_CODES


def run_s2_preemption(sess, cfg):
    """S2: Preemption / interactive hover & completion latency under wide signature edit + workspace/diagnostic."""
    sess.open(sess.unit)
    sess.open(sess.holder)
    sess.settle(cap=min(sess.timeout, 30))
    sess.warm_hover(sess.unit)

    scratch = sess.work.parent / "scratch-s2"
    unit_text = sess.texts[sess.unit]
    b_pos = sess.program.b_position(unit_text)
    dot_pos = sess.program.dot_position(unit_text)

    ws_reqs = []
    load_trigger = "holder_edit"

    def trigger_load(n):
        nonlocal load_trigger
        holder_text, _ = sess.program.holder_with_field(n, scratch)
        sess.edit(sess.holder, holder_text)
        sess.save(sess.holder, "signature_diag")
        if sess.has("workspaceDiagnostic"):
            load_trigger = "workspace/diagnostic+holder_edit"
            ws_reqs.append(sess.client.send_request("workspace/diagnostic", dict(previousResultIds=[])))

    trigger_load(sess.next_k())

    hover_pending = []
    comp_pending = []
    interval_s = cfg.preempt_interval_ms / 1000.0
    midpoint = cfg.preempt_probes // 2

    for i in range(cfg.preempt_probes):
        if i > 0:
            time.sleep(interval_s)
        if i == midpoint:
            # Fire a second wide signature invalidation mid-stream so fast servers stay under load.
            trigger_load(sess.next_k())
        if sess.has("hover"):
            hover_pending.append(sess.client.send_request("textDocument/hover", dict(textDocument=sess.document(sess.unit), position=b_pos)))
        if sess.has("completion") and i % 2 == 1:
            comp_pending.append(sess.client.send_request(
                "textDocument/completion",
                dict(textDocument=sess.document(sess.unit), position=dot_pos, context=dict(triggerKind=1)),
            ))

    hover_recs = sess.client.drain(hover_pending, sess.timeout)
    comp_recs = sess.client.drain(comp_pending, sess.timeout)
    ws_recs = sess.client.drain(ws_reqs, sess.timeout)

    hover_times = [r["elapsed_ms"] for r in hover_recs if not r["timed_out"]]
    comp_times = [r["elapsed_ms"] for r in comp_recs if not r["timed_out"]]
    valid_hovers = sum(1 for r in hover_recs if not r["timed_out"] and not r["error"] and sess.server.hover_expect in hover_text(r["result"]))
    cancelled_probes = sum(1 for r in hover_recs + comp_recs if r["error"] and r["error"].get("code") in CANCEL_CODES)

    ws_outcomes = []
    for r in ws_recs:
        if r["timed_out"]:
            ws_outcomes.append("timeout")
        elif r["error"]:
            code = r["error"].get("code")
            retrigger = (r["error"].get("data") or {}).get("retriggerRequest") if isinstance(r["error"].get("data"), dict) else None
            ws_outcomes.append(f"err({code},retrigger={retrigger})@{r['elapsed_ms']}ms")
        else:
            ws_outcomes.append(f"ok@{r['elapsed_ms']}ms")

    # Restore clean Holder and verify post-load hover responsiveness.
    sess.edit(sess.holder, sess.program.holder_base)
    sess.save(sess.holder, "signature_diag")
    errors = []
    if sess.has("hover"):
        sanity = sess.warm_hover(sess.unit)
        if not sanity or sess.server.hover_expect not in hover_text(sanity["result"]):
            errors.append(f"post-preemption hover did not return {sess.server.hover_expect}")

    hover_stats = stats_summary(hover_times)
    comp_stats = stats_summary(comp_times)
    metrics = dict(
        load_trigger=load_trigger,
        probes_sent=len(hover_pending) + len(comp_pending),
        valid_hovers=valid_hovers,
        cancelled_probes=cancelled_probes,
        preempted_hover_ms=hover_stats,
        preempted_hover_p95_ms=hover_stats["p95"] if hover_stats else None,
        preempted_hover_max_ms=hover_stats["max"] if hover_stats else None,
        preempted_comp_ms=comp_stats,
        workspace_diag_outcomes=ws_outcomes,
    )
    return metrics, errors, CANCEL_CODES


def run_s3_cancel_broken_storm(sess, cfg):
    """S3: 30 rapid cycles of broken syntax + pipelined requests + immediate $/cancelRequest + clean recovery."""
    sess.open(sess.unit)
    sess.settle(cap=min(sess.timeout, 30))
    sess.warm_hover(sess.unit)

    broken_lines = sess.program.broken_lines()
    inflight = []
    cancelled_sent = 0

    for i in range(cfg.cycles):
        line_str = broken_lines[i % len(broken_lines)]
        text = sess.program.text(sess.next_k(), line=line_str)
        sess.edit(sess.unit, text)

        b_pos = sess.program.b_position(text)
        end_pos = sess.program.inserted_line_end(text, line_str)
        line_count = text.count("\n") + 1
        cycle_reqs = []

        if sess.has("hover"):
            cycle_reqs.append(("hover", sess.client.send_request("textDocument/hover", dict(textDocument=sess.document(sess.unit), position=b_pos))))
        if sess.has("completion"):
            ctx = dict(triggerKind=2, triggerCharacter=".") if line_str.endswith(".") else dict(triggerKind=1)
            cycle_reqs.append(("completion", sess.client.send_request(
                "textDocument/completion",
                dict(textDocument=sess.document(sess.unit), position=end_pos, context=ctx),
            )))
        if sess.has("semanticTokens"):
            _, req = sess.send_tokens(sess.unit, prefer_delta=False)
            cycle_reqs.append(("tokens", req))
        if sess.has("inlayHint"):
            cycle_reqs.append(("inlayHint", sess.client.send_request(
                "textDocument/inlayHint",
                dict(textDocument=sess.document(sess.unit), range=dict(start=dict(line=0, character=0), end=utf16_position(text, len(text)))),
            )))
        if sess.has("diagnostic"):
            identifier = sess.client.pull_identifiers[0]
            params = dict(textDocument=sess.document(sess.unit), **({"identifier": identifier} if identifier else {}))
            cycle_reqs.append(("diagnostic", sess.client.send_request("textDocument/diagnostic", params)))

        for idx, (_, req) in enumerate(cycle_reqs):
            inflight.append(req)
            if (idx + i) % 2 == 0:
                sess.client.cancel(req.id)
                cancelled_sent += 1

    # Drain every single pipelined storm request!
    sess.client.drain(inflight, sess.timeout)

    # For push-only servers, snapshot whether the storm left published errors before reverting so we know
    # whether to expect a fresh clean publishDiagnostics or merely confirm silence after settling.
    had_pushed_errors = False
    if not sess.client.pull_identifiers:
        had_pushed_errors = bool(sess.latest_pushed_errors(sess.unit))

    # Clean recovery timing: restore clean code, verify hover + clean diagnostics + tokens.
    errors = []
    clean_text = sess.program.text(sess.next_k())
    t_recover = sess.edit(sess.unit, clean_text)
    sess.save(sess.unit, "body_diag")

    if sess.has("hover"):
        h_rec = sess.warm_hover(sess.unit, sess.program.b_position(clean_text))
        if not h_rec or sess.server.hover_expect not in hover_text(h_rec["result"]):
            errors.append(f"recovery hover did not return {sess.server.hover_expect}")

    try:
        if sess.client.pull_identifiers or had_pushed_errors:
            sess.wait_errors(sess.unit, t_recover, lambda errs: not errs, "clean diagnostics after broken-syntax storm",
                             timeout=min(sess.timeout, 45))
        else:
            sess.settle(cap=min(sess.timeout, 15))
            leftover = sess.latest_pushed_errors(sess.unit)
            if leftover:
                sess.wait_errors(sess.unit, t_recover, lambda errs: not errs, "clean diagnostics after broken-syntax storm",
                                 timeout=min(sess.timeout, 30))
    except lsp.Failure as e:
        errors.append(str(e))

    if sess.has("semanticTokens"):
        _, tok_req = sess.send_tokens(sess.unit, prefer_delta=False)
        tok_rec = tok_req.wait(sess.timeout)
        if tok_rec["timed_out"]:
            errors.append("recovery semanticTokens timed out")
        elif tok_rec["error"] and tok_rec["error"].get("code") not in CANCEL_CODES:
            errors.append(f"recovery semanticTokens error: {tok_rec['error']}")
        else:
            data = (tok_rec["result"] or {}).get("data") or []
            if not data:
                errors.append("recovery semanticTokens returned empty data")

    recovery_ms = None if errors else round((time.perf_counter() - t_recover) * 1000.0, 2)
    metrics = dict(
        cycles=cfg.cycles,
        storm_requests=len(inflight),
        cancelled_sent=cancelled_sent,
        recovery_ms=recovery_ms,
    )
    return metrics, errors, CANCEL_CODES


def run_s4_soak_200(sess, cfg):
    """S4: 200 back-to-back edits interleaved with hover/completion/references/tokens with zero idle pause + RSS curve."""
    sess.open(sess.unit)
    sess.open(sess.callee)
    sess.settle(cap=min(sess.timeout, 30))
    sess.warm_hover(sess.unit)

    hover_times, comp_times, ref_times, tok_times = [], [], [], []
    rss_curve = []
    errors = []

    for edit_num in range(1, cfg.soak_edits + 1):
        is_dot = (edit_num % 4 == 2)
        dot_line = "Holder(" if sess.program.source == "cmake" else "b."
        text = sess.program.text(sess.next_k(), line=dot_line) if is_dot else sess.program.text(sess.next_k())
        sess.edit(sess.unit, text)

        b_pos = sess.program.b_position(text)
        if sess.has("hover"):
            rec = sess.client.request_retry("textDocument/hover", dict(textDocument=sess.document(sess.unit), position=b_pos), sess.timeout)
            if rec and not rec["timed_out"]:
                hover_times.append(rec["elapsed_ms"])
            elif rec and rec["timed_out"]:
                errors.append(f"hover timed out at soak edit {edit_num}")
                break

        slot = edit_num % 4
        if slot == 0 and sess.has("completion"):
            rec = sess.client.request_retry(
                "textDocument/completion",
                dict(textDocument=sess.document(sess.unit), position=sess.program.dot_position(text), context=dict(triggerKind=1)),
                sess.timeout,
            )
            if rec and not rec["timed_out"]:
                comp_times.append(rec["elapsed_ms"])
        elif slot == 1 and sess.has("references"):
            rec = sess.client.request_retry(
                "textDocument/references",
                dict(textDocument=sess.document(sess.unit), position=sess.program.callee_call_position(text), context=dict(includeDeclaration=True)),
                sess.timeout,
            )
            if rec and not rec["timed_out"]:
                ref_times.append(rec["elapsed_ms"])
        elif slot == 2 and sess.has("completion"):
            trig = "(" if sess.program.source == "cmake" else "."
            rec = sess.client.request_retry(
                "textDocument/completion",
                dict(textDocument=sess.document(sess.unit), position=sess.program.inserted_line_end(text, dot_line),
                     context=dict(triggerKind=2, triggerCharacter=trig)),
                sess.timeout,
            )
            if rec and not rec["timed_out"]:
                comp_times.append(rec["elapsed_ms"])
        elif slot == 3 and sess.has("semanticTokens"):
            method, req = sess.send_tokens(sess.unit, prefer_delta=True)
            rec = req.wait(sess.timeout)
            if rec and not rec["timed_out"]:
                tok_times.append(rec["elapsed_ms"])
                if not rec["error"] and isinstance(rec["result"], dict) and rec["result"].get("resultId"):
                    sess.token_result = rec["result"]["resultId"]

        if edit_num % 20 == 0:
            rss_curve.append(dict(edit=edit_num, rss_mib=round(sess.memory.resident(), 1)))

    # Clean end check.
    clean_text = sess.program.text(sess.next_k())
    sess.edit(sess.unit, clean_text)
    if sess.has("hover") and not errors:
        sanity = sess.warm_hover(sess.unit, sess.program.b_position(clean_text))
        if not sanity or sess.server.hover_expect not in hover_text(sanity["result"]):
            errors.append(f"post-soak hover did not return {sess.server.hover_expect}")

    rss_20 = next((pt["rss_mib"] for pt in rss_curve if pt["edit"] == 20), rss_curve[0]["rss_mib"] if rss_curve else None)
    rss_end = rss_curve[-1]["rss_mib"] if rss_curve else round(sess.memory.resident(), 1)
    rss_growth = round(rss_end - rss_20, 1) if (rss_20 is not None and rss_end is not None) else None
    rss_peak = round(max(sess.memory.peak, sess.memory.resident()), 1)
    hover_stats = stats_summary(hover_times)

    metrics = dict(
        edits=cfg.soak_edits,
        hover_ms=hover_stats,
        completion_ms=stats_summary(comp_times),
        references_ms=stats_summary(ref_times),
        tokens_ms=stats_summary(tok_times),
        rss_curve=rss_curve,
        rss_20_mib=rss_20,
        rss_200_mib=rss_end,
        rss_growth_mib=rss_growth,
        rss_slope_mib_per_100=rss_slope_per_100(rss_curve),
        rss_peak_mib=rss_peak,
    )
    return metrics, errors, CANCEL_CODES


def run_s5_disk_storm(sess, cfg):
    """S5: git checkout simulation — mutate/revert closed Holder<T> & peer unit on disk + didChangeWatchedFiles."""
    sess.open(sess.unit)
    # Keep sess.holder and sess.peer CLOSED on disk!
    sess.settle(cap=min(sess.timeout, 30))
    sess.warm_hover(sess.unit)

    disk_timeout = min(sess.timeout, 30.0)
    errors = []
    rechecks = "signature_diag" not in sess.server.unsupported

    # Confirm initial clean state.
    try:
        sess.verify_clean_initial(sess.unit, timeout=disk_timeout)
    except lsp.Failure as e:
        errors.append(f"initial state not clean: {e}")

    mutated_holder = sess.program.holder_mutated()
    mutated_peer = sess.program.peer_with_k(1)

    # Wave 1: Mutate Holder<T> + closed peer unit on disk and notify workspace/didChangeWatchedFiles.
    sess.holder.write_text(mutated_holder)
    sess.peer.write_text(mutated_peer)
    t_mut = time.perf_counter()
    sess.client.notify(
        "workspace/didChangeWatchedFiles",
        dict(changes=[
            dict(uri=sess.holder.as_uri(), type=2),
            dict(uri=sess.peer.as_uri(), type=2),
        ]),
    )
    # Pipeline an interactive hover during the disk invalidation storm.
    if sess.has("hover"):
        mid_req = sess.client.send_request(
            "textDocument/hover",
            dict(textDocument=sess.document(sess.unit), position=sess.program.b_position(sess.texts[sess.unit])),
        )
        mid_req.wait(sess.timeout)

    open_detect_ms = None
    closed_detect_ms = None
    if not rechecks:
        # Nothing to wait for. Revert, and hold the server to answering, without hangs, crashes or internal errors.
        sess.holder.write_text(sess.program.holder_base)
        sess.peer.write_text(sess.program.peer_base)
        sess.client.notify("workspace/didChangeWatchedFiles", dict(changes=[
            dict(uri=sess.holder.as_uri(), type=2), dict(uri=sess.peer.as_uri(), type=2)]))
        if sess.has("hover"):
            sess.warm_hover(sess.unit)
        metrics = dict(open_detect_ms=None, closed_detect_ms=None, open_clear_ms=None, closed_clear_ms=None)
        return metrics, errors, CANCEL_CODES
    try:
        at = sess.wait_errors(sess.unit, t_mut, bool, "error on open unit after disk Holder mutation", timeout=disk_timeout)
        open_detect_ms = round((at - t_mut) * 1000.0, 2)
    except lsp.Failure as e:
        errors.append(str(e))

    # Open the previously closed peer unit and verify it ALSO reports the Holder breakage.
    t_peer = time.perf_counter()
    sess.open(sess.peer, text=mutated_peer)
    try:
        at = sess.wait_errors(sess.peer, t_peer, bool, "error on closed peer unit after disk Holder mutation", timeout=disk_timeout)
        closed_detect_ms = round((at - t_peer) * 1000.0, 2)
    except lsp.Failure as e:
        errors.append(str(e))
    sess.close(sess.peer)

    # Wave 2: Revert Holder<T> + closed peer unit on disk and notify workspace/didChangeWatchedFiles.
    sess.holder.write_text(sess.program.holder_base)
    sess.peer.write_text(sess.program.peer_base)
    t_rev = time.perf_counter()
    sess.client.notify(
        "workspace/didChangeWatchedFiles",
        dict(changes=[
            dict(uri=sess.holder.as_uri(), type=2),
            dict(uri=sess.peer.as_uri(), type=2),
        ]),
    )

    open_clear_ms = None
    closed_clear_ms = None
    if open_detect_ms is not None or sess.client.pull_identifiers:
        try:
            at = sess.wait_errors(sess.unit, t_rev, lambda errs: not errs, "clean open unit after disk Holder revert", timeout=disk_timeout)
            open_clear_ms = round((at - t_rev) * 1000.0, 2)
        except lsp.Failure as e:
            errors.append(str(e))

    t_peer_rev = time.perf_counter()
    sess.open(sess.peer, text=sess.program.peer_base)
    if closed_detect_ms is not None or sess.client.pull_identifiers:
        try:
            at = sess.wait_errors(sess.peer, t_peer_rev, lambda errs: not errs, "clean peer unit after disk Holder revert", timeout=disk_timeout)
            closed_clear_ms = round((at - t_peer_rev) * 1000.0, 2)
        except lsp.Failure as e:
            errors.append(str(e))

    if sess.has("hover") and not errors:
        sanity = sess.warm_hover(sess.unit)
        if not sanity or sess.server.hover_expect not in hover_text(sanity["result"]):
            errors.append(f"post-disk-storm hover did not return {sess.server.hover_expect}")

    metrics = dict(
        open_detect_ms=open_detect_ms,
        closed_detect_ms=closed_detect_ms,
        open_clear_ms=open_clear_ms,
        closed_clear_ms=closed_clear_ms,
    )
    return metrics, errors, CANCEL_CODES


def run_s6_utf16_crlf_fuzz(sess, cfg):
    """S6: UTF-16 emoji + CRLF before target + incremental UTF-16 edit + clamped/OOB/mid-surrogate position fuzz."""
    sess.open(sess.unit)
    sess.settle(cap=min(sess.timeout, 30))
    sess.warm_hover(sess.unit)

    errors = []
    crlf_text = sess.program.crlf_emoji_text(k=sess.next_k())
    sess.edit(sess.unit, crlf_text, force_full=True)

    b_pos = sess.program.b_position(crlf_text)
    val_pos = sess.program.value_position(crlf_text)

    # 1. Verify exact UTF-16 post-emoji hover on CRLF file.
    post_emoji_hover_ms = None
    if sess.has("hover"):
        h1 = sess.client.request_retry(
            "textDocument/hover",
            dict(textDocument=sess.document(sess.unit), position=b_pos),
            sess.timeout,
        )
        if not h1 or h1["timed_out"]:
            errors.append("post-emoji UTF-16 hover timed out")
        elif h1["error"]:
            errors.append(f"post-emoji UTF-16 hover errored: {h1['error']}")
        else:
            post_emoji_hover_ms = h1["elapsed_ms"]
            if sess.server.hover_expect not in hover_text(h1["result"]):
                errors.append(f"post-emoji UTF-16 hover missed {sess.server.hover_expect} (off-by-UTF16?): {hover_text(h1['result'])[:120]!r}")

        # Hover on `value`/`Value` right after `b.` as well.
        h_val = sess.client.request_retry(
            "textDocument/hover",
            dict(textDocument=sess.document(sess.unit), position=val_pos),
            sess.timeout,
        )
        if h_val and h_val["timed_out"]:
            errors.append("post-emoji member hover timed out")

    # 2. Incremental UTF-16 edit on the CRLF+emoji line (bump k on preceding line + add space after emoji).
    crlf_text_v2 = sess.program.crlf_emoji_text(k=sess.next_k())
    # Also insert one extra astral emoji before `b.` via incremental UTF-16 range edit!
    rocket_idx = crlf_text_v2.index("🚀", crlf_text_v2.index("\r\n") + 2)
    rocket_pos = utf16_position(crlf_text_v2, rocket_idx)
    crlf_text_v3 = crlf_text_v2[:rocket_idx] + "🔥" + crlf_text_v2[rocket_idx:]
    sess.edit(sess.unit, crlf_text_v2)
    sess.edit_range(sess.unit, rocket_pos, rocket_pos, "🔥", crlf_text_v3)

    b_pos_v3 = sess.program.b_position(crlf_text_v3)
    inc_utf16_hover_ms = None
    if sess.has("hover"):
        h2 = sess.client.request_retry(
            "textDocument/hover",
            dict(textDocument=sess.document(sess.unit), position=b_pos_v3),
            sess.timeout,
        )
        if not h2 or h2["timed_out"]:
            errors.append("incremental UTF-16 hover timed out")
        elif h2["error"]:
            errors.append(f"incremental UTF-16 hover errored: {h2['error']}")
        else:
            inc_utf16_hover_ms = h2["elapsed_ms"]
            if sess.server.hover_expect not in hover_text(h2["result"]):
                errors.append(f"incremental UTF-16 hover missed {sess.server.hover_expect} after emoji insert: {hover_text(h2['result'])[:120]!r}")

    # Exercise documentSymbol + semanticTokens on CRLF+emoji document.
    if sess.has("documentSymbol"):
        sym_rec = sess.client.request_retry("textDocument/documentSymbol", dict(textDocument=sess.document(sess.unit)), sess.timeout)
        if sym_rec and sym_rec["timed_out"]:
            errors.append("UTF-16 documentSymbol timed out")
    if sess.has("semanticTokens"):
        _, tok_req = sess.send_tokens(sess.unit, prefer_delta=False)
        tok_rec = tok_req.wait(sess.timeout)
        if tok_rec["timed_out"]:
            errors.append("UTF-16 semanticTokens timed out")

    # 3. Position fuzzing: mid-surrogate, CRLF boundary, past EOL, exact EOF, past EOF, negative coords.
    lines = crlf_text_v3.split("\r\n")
    target_line = b_pos_v3["line"]
    target_line_u16 = utf16_len(lines[target_line])
    fuzz_positions = [
        dict(line=target_line, character=rocket_pos["character"] + 1),  # mid-surrogate inside 🔥!
        dict(line=target_line, character=target_line_u16),  # right at \r of CRLF
        dict(line=target_line, character=target_line_u16 + 1),  # past \r
        dict(line=target_line, character=99999),  # huge column past EOL
        dict(line=len(lines), character=0),  # exact EOF
        dict(line=999999, character=0),  # huge line past EOF
        dict(line=999999, character=999999),  # huge line & column
        dict(line=-1, character=-1),  # negative coords (InvalidParams -32602 or null ok; -32603/crash forbidden!)
    ]

    fuzz_reqs = []
    for pos in fuzz_positions:
        if sess.has("hover"):
            fuzz_reqs.append(sess.client.send_request("textDocument/hover", dict(textDocument=sess.document(sess.unit), position=pos)))
        if sess.has("completion"):
            fuzz_reqs.append(sess.client.send_request(
                "textDocument/completion",
                dict(textDocument=sess.document(sess.unit), position=pos, context=dict(triggerKind=1)),
            ))
        if sess.has("definition"):
            fuzz_reqs.append(sess.client.send_request("textDocument/definition", dict(textDocument=sess.document(sess.unit), position=pos)))
        if sess.has("references"):
            fuzz_reqs.append(sess.client.send_request(
                "textDocument/references",
                dict(textDocument=sess.document(sess.unit), position=pos, context=dict(includeDeclaration=True)),
            ))

    fuzz_recs = sess.client.drain(fuzz_reqs, sess.timeout)
    fuzz_ok = sum(1 for r in fuzz_recs if not r["timed_out"] and not r["error"])
    fuzz_oob_rejected = sum(1 for r in fuzz_recs if r["error"] and r["error"].get("code") in (-32602, -32004))

    # 4. Post-fuzz sanity: valid post-emoji hover must STILL work!
    if sess.has("hover") and not errors:
        h3 = sess.client.request_retry(
            "textDocument/hover",
            dict(textDocument=sess.document(sess.unit), position=b_pos_v3),
            sess.timeout,
        )
        if not h3 or h3["timed_out"] or h3["error"] or sess.server.hover_expect not in hover_text(h3["result"]):
            errors.append(f"post-fuzz hover failed: {h3}")

    metrics = dict(
        position_encoding=sess.capabilities.get("positionEncoding", "utf-16"),
        post_emoji_hover_ms=post_emoji_hover_ms,
        incremental_utf16_hover_ms=inc_utf16_hover_ms,
        fuzz_probes_sent=len(fuzz_reqs),
        fuzz_ok_clamped=fuzz_ok,
        fuzz_oob_rejected=fuzz_oob_rejected,
    )
    return metrics, errors, FUZZ_ALLOWED_CODES


def unsupported_reason(server, sid):
    """Why the server cannot be judged on a scenario at all, or None."""
    if sid == "s5":
        return server.unsupported.get("signature_diag")
    return None


def unchecked_features(server):
    """What a server's passes do not vouch for, as sentences for the report."""
    out = []
    if server.hover_expect != "Holder":
        out.append(f"hover is only checked to contain `{server.hover_expect}`, not the type of the local")
    return out


def summarize(scenarios):
    """Pass and fail counts over the applicable scenarios; an n/a one is neither."""
    statuses = [r["status"] for r in scenarios.values()]
    na = statuses.count("n/a")
    passed = statuses.count("pass")
    return dict(passed=passed, failed=len(statuses) - passed - na, total=len(statuses) - na, not_applicable=na)


SCENARIO_RUNNERS = {
    "s1": run_s1_tab_open_storm,
    "s2": run_s2_preemption,
    "s3": run_s3_cancel_broken_storm,
    "s4": run_s4_soak_200,
    "s5": run_s5_disk_storm,
    "s6": run_s6_utf16_crlf_fuzz,
}


# --- Execution driver ---

def run_server_torture(server, size, tree, lines, work_root, scoped, cfg):
    row = dict(
        entry=server.name,
        units=size,
        lines=lines,
        load=round(os.getloadavg()[0], 2),
        notes=server.notes,
        scenarios={},
    )
    program = TortureProgram(server.source, size, tree)

    # Quick availability probe before creating per-scenario workspaces.
    try:
        with tempfile.TemporaryDirectory(prefix="lsp-torture-probe-") as probe_dir:
            probe_work = Path(probe_dir) / "project"
            probe_state = Path(probe_dir) / "state"
            probe_work.mkdir()
            probe_state.mkdir()
            getattr(server, "binary", lambda: server.command(probe_work))()
            if server.name == "haxe" and not server.SERVER.exists():
                raise lsp.Skip("haxe-language-server not installed")
    except lsp.Skip as e:
        row.update(status="skip", detail=str(e))
        return row

    capabilities = None
    peak_mib_all = 0.0

    for sid in cfg.scenarios:
        home = work_root / f"torture-{size}" / f"{server.name}-{sid}"
        work, state = home / "project", home / "state"
        state.mkdir(parents=True, exist_ok=True)
        shutil.copytree(tree, work)
        t0 = time.perf_counter()
        sess = None
        try:
            server.setup(work, state)
            sess = TortureSession(server, program, work, state, scoped, cfg.timeout, sid)
            sess.start()
            if capabilities is None:
                capabilities = sess.capability_summary()
            metrics, scenario_errors, allowed_codes = SCENARIO_RUNNERS[sid](sess, cfg)
            peak_mib = round(max(sess.memory.peak, sess.memory.resident()), 1)
            peak_mib_all = max(peak_mib_all, peak_mib)
            accounting = sess.client.audit(allowed_codes, stderr_path=sess.stderr_path)
            all_errors = list(scenario_errors) + list(accounting["issues"])
            reason = unsupported_reason(server, sid)
            status = "fail" if all_errors else "n/a" if reason else "pass"
            row["scenarios"][sid] = dict(
                status=status,
                **(dict(reason=f"unsupported: {reason}") if status == "n/a" else {}),
                elapsed_ms=round((time.perf_counter() - t0) * 1000.0, 1),
                peak_mib=peak_mib,
                accounting=accounting,
                metrics=metrics,
                errors=all_errors,
            )
            if cfg.verbose:
                print(f"    [{server.name}] {sid} {status.upper()} ({row['scenarios'][sid]['elapsed_ms'] / 1000:.1f}s, "
                      f"reqs={accounting['received']}/{accounting['sent']})", flush=True)
        except lsp.Skip as e:
            row.update(status="skip", detail=str(e))
            if not cfg.keep_work:
                shutil.rmtree(home, ignore_errors=True)
            return row
        except (lsp.Failure, RuntimeError, subprocess.CalledProcessError, OSError) as e:
            accounting = sess.client.audit(CANCEL_CODES, stderr_path=sess.stderr_path) if sess else dict(
                sent=0, received=0, hanging_ids=0, duplicate_ids=0, unknown_ids=0,
                internal_errors_32603=0, crashes=1, code_breakdown={}, issues=[str(e)], ok=False,
            )
            if isinstance(e, lsp.Died) and accounting["crashes"] == 0:
                accounting["crashes"] = 1
            peak_mib = round(max(sess.memory.peak, sess.memory.resident()), 1) if sess else 0.0
            peak_mib_all = max(peak_mib_all, peak_mib)
            all_errors = [str(e)] + [i for i in accounting["issues"] if i != str(e)]
            row["scenarios"][sid] = dict(
                status="fail",
                elapsed_ms=round((time.perf_counter() - t0) * 1000.0, 1),
                peak_mib=peak_mib,
                accounting=accounting,
                metrics={},
                errors=all_errors,
            )
        finally:
            if sess is not None:
                sess.close_session()
            if not cfg.keep_work:
                shutil.rmtree(home, ignore_errors=True)

    # Aggregate scorecard summary for this server.
    sc = row["scenarios"]
    counts = summarize(sc)
    passed, failed = counts["passed"], counts["failed"]
    sent_total = sum(r["accounting"]["sent"] for r in sc.values())
    recv_total = sum(r["accounting"]["received"] for r in sc.values())
    hangs_total = sum(r["accounting"]["hanging_ids"] for r in sc.values())
    err_32603_total = sum(r["accounting"]["internal_errors_32603"] for r in sc.values())
    crashes_total = sum(r["accounting"]["crashes"] for r in sc.values())

    s1m = sc.get("s1", {}).get("metrics", {})
    s2m = sc.get("s2", {}).get("metrics", {})
    s3m = sc.get("s3", {}).get("metrics", {})
    s4m = sc.get("s4", {}).get("metrics", {})
    s4h = s4m.get("hover_ms") or {}

    row["capabilities"] = capabilities or {}
    row["unchecked"] = unchecked_features(server)
    row["summary"] = dict(
        **counts,
        sent_requests=sent_total,
        received_responses=recv_total,
        hanging_ids=hangs_total,
        internal_errors_32603=err_32603_total,
        crashes=crashes_total,
        storm_hover_p95_ms=s1m.get("storm_hover_p95_ms"),
        preempted_hover_p95_ms=s2m.get("preempted_hover_p95_ms"),
        preempted_hover_max_ms=s2m.get("preempted_hover_max_ms"),
        recovery_ms=s3m.get("recovery_ms"),
        soak_hover_p50_ms=s4h.get("p50"),
        soak_hover_p95_ms=s4h.get("p95"),
        soak_hover_max_ms=s4h.get("max"),
        rss_20_mib=s4m.get("rss_20_mib"),
        rss_200_mib=s4m.get("rss_200_mib"),
        rss_growth_mib=s4m.get("rss_growth_mib"),
        rss_slope_mib_per_100=s4m.get("rss_slope_mib_per_100"),
        rss_peak_mib=round(max(peak_mib_all, s4m.get("rss_peak_mib") or 0.0), 1),
    )
    row["status"] = "ok" if failed == 0 else ("partial" if passed > 0 else "fail")
    return row


# --- Markdown scorecard rendering ---

def fmt_ms(v):
    if v is None:
        return "—"
    return f"{v:.0f}" if v >= 100 else f"{v:.1f}"


def fmt_rss_growth(summary):
    g = summary.get("rss_growth_mib")
    slope = summary.get("rss_slope_mib_per_100")
    if g is None:
        return "—"
    sign = "+" if g >= 0 else ""
    if slope is None:
        return f"{sign}{g:.1f}"
    ssign = "+" if slope >= 0 else ""
    return f"{sign}{g:.1f} ({ssign}{slope:.1f}/100)"


def fmt_soak_hover(summary):
    p50, p95, mx = summary.get("soak_hover_p50_ms"), summary.get("soak_hover_p95_ms"), summary.get("soak_hover_max_ms")
    if p50 is None:
        return "—"
    return f"{fmt_ms(p50)}/{fmt_ms(p95)}/{fmt_ms(mx)}"


def markdown(report):
    rss_kind = "systemd scope RSS" if report.get("scoped_rss") else "/proc descendant RSS"
    out = [
        f"# LSP Torture & Stress Scorecard\n",
        f"Machine: {report['machine']['cpu']} ({report['machine']['cores']} CPUs, {report['machine']['mem_gib']} GiB), "
        f"date {report['date']}, memory via {rss_kind}. Times in ms, memory in MiB.\n",
    ]
    scenarios = report["config"]["scenarios"]
    for size in report["sizes"]:
        rows = [r for r in report["results"] if r["units"] == size]
        tested = [r for r in rows if r["status"] != "skip" and "summary" in r]
        out.append(f"## {size} units\n")
        if tested:
            out.append("### Reliability & Stress Scorecard\n")
            head = [
                "server", "pass", "reqs", "hangs", "-32603", "crashes",
                "storm hover p95", "preempt hover max", "recovery ms",
                "soak hover p50/p95/max", "RSS 20->200 (slope)", "peak MiB",
            ]
            out.append("| " + " | ".join(head) + " |")
            out.append("|---|" + "---:|" * (len(head) - 1))
            order = sorted(
                tested,
                key=lambda r: (
                    -r["summary"]["passed"],
                    r["summary"]["crashes"] + r["summary"]["hanging_ids"] + r["summary"]["internal_errors_32603"],
                    r["summary"]["soak_hover_p95_ms"] if r["summary"]["soak_hover_p95_ms"] is not None else 1e9,
                ),
            )
            for r in order:
                s = r["summary"]
                peak = f"{s['rss_peak_mib']:.0f}" if s["rss_peak_mib"] is not None else "—"
                cells = [
                    r["entry"],
                    f"{s['passed']}/{s['total']}",
                    f"{s['received_responses']}/{s['sent_requests']}",
                    str(s["hanging_ids"]),
                    str(s["internal_errors_32603"]),
                    str(s["crashes"]),
                    fmt_ms(s["storm_hover_p95_ms"]),
                    fmt_ms(s["preempted_hover_max_ms"]),
                    fmt_ms(s["recovery_ms"]),
                    fmt_soak_hover(s),
                    fmt_rss_growth(s),
                    peak,
                ]
                out.append("| " + " | ".join(cells) + " |")
            out.append("")

            out.append("### Scenario Matrix\n")
            shead = ["server", "diag"] + [SCENARIO_TITLES[sid] for sid in scenarios]
            out.append("| " + " | ".join(shead) + " |")
            out.append("|---|---|" + ":---:|" * len(scenarios))
            for r in order:
                diag = r.get("capabilities", {}).get("diagnostics", "?")
                if r.get("capabilities", {}).get("workspace_diagnostics"):
                    diag += "+ws"
                scells = [r["entry"], diag]
                for sid in scenarios:
                    sr = r["scenarios"].get(sid)
                    if not sr:
                        scells.append("—")
                    elif sr["status"] == "n/a":
                        scells.append("n/a")
                    elif sr["status"] == "pass":
                        scells.append(f"PASS ({sr['elapsed_ms'] / 1000:.1f}s)")
                    else:
                        scells.append("FAIL")
                out.append("| " + " | ".join(scells) + " |")
            out.append("")

        for r in rows:
            if r["status"] == "skip":
                out.append(f"- **{r['entry']}**: skipped ({r['detail']})")
            else:
                ver = report["versions"].get(r["entry"], "")
                if ver:
                    out.append(f"- **{r['entry']}** ({ver})")
                for note in r.get("unchecked", []):
                    out.append(f"  - {note}")
                for sid in scenarios:
                    sr = r["scenarios"].get(sid, {})
                    if sr.get("status") == "n/a":
                        out.append(f"  - `{sid}` n/a: {sr['reason']}")
                    elif sr.get("errors"):
                        out.append(f"  - `{sid}` FAIL: {'; '.join(sr['errors'][:3])}")
                    elif sid == "s1" and sr.get("metrics", {}).get("skipped_capabilities"):
                        out.append(f"  - `{sid}` skipped unsupported capabilities: {', '.join(sr['metrics']['skipped_capabilities'])}")
        out.append("")
    return "\n".join(out)


def print_live_row(row):
    if row["status"] == "skip":
        print(f"  {row['entry']:15}skip: {row['detail']}", flush=True)
        return
    s = row["summary"]
    print(
        f"  {row['entry']:15}{s['passed']}/{s['total']:<4}"
        f"reqs={s['received_responses']}/{s['sent_requests']:<7}"
        f"hangs={s['hanging_ids']:<3}-32603={s['internal_errors_32603']:<3}crash={s['crashes']:<3}"
        f"storm95={fmt_ms(s['storm_hover_p95_ms']):>6}ms "
        f"preemptMax={fmt_ms(s['preempted_hover_max_ms']):>6}ms "
        f"recov={fmt_ms(s['recovery_ms']):>6}ms "
        f"soak95={fmt_ms(s['soak_hover_p95_ms']):>6}ms "
        f"rss={fmt_rss_growth(s)} peak={s['rss_peak_mib']:.0f}MiB",
        flush=True,
    )
    for sid, sr in row["scenarios"].items():
        if sr["errors"]:
            print(f"    {sid} FAIL: {'; '.join(sr['errors'][:3])}", flush=True)


def build_parser():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sizes", default="100", help="comma list of unit counts (>50, default 100)")
    ap.add_argument("--only", help="comma list of server names; default every installed one")
    ap.add_argument("--scenarios", default=",".join(SCENARIOS), help="comma list of scenarios from s1..s6")
    ap.add_argument("--cycles", type=int, default=30, help="S3 broken-syntax + cancelRequest cycles (default 30)")
    ap.add_argument("--soak-edits", type=int, default=200, help="S4 back-to-back soak edit count (default 200)")
    ap.add_argument("--preempt-probes", type=int, default=10, help="S2 interactive probes under load (default 10)")
    ap.add_argument("--preempt-interval-ms", type=float, default=150.0, help="S2 ms between probes (default 150)")
    ap.add_argument("--timeout", type=float, default=60.0, help="seconds to wait per scenario operation (default 60)")
    ap.add_argument("--out", default=str(ROOT / "out" / "lsp-torture.json"), help="JSON scorecard path")
    ap.add_argument("--markdown", help="also write Markdown scorecard to this path")
    ap.add_argument("--keep-work", action="store_true", help="keep generated projects and server logs")
    ap.add_argument("--verbose", "-v", action="store_true", help="print per-scenario progress as each finishes")
    ap.add_argument("--list", action="store_true", help="list server names and installation status")
    return ap


def run_cli(argv=None):
    ap = build_parser()
    a = ap.parse_args(argv)
    if a.list:
        for server in lsp.SERVERS:
            with tempfile.TemporaryDirectory(prefix="lsp-torture-") as scratch:
                try:
                    getattr(server, "binary", lambda: server.command(Path(scratch)))()
                    if server.name == "haxe" and not server.SERVER.exists():
                        raise lsp.Skip("haxe-language-server not installed")
                    print(f"{server.name:16}{server.notes}")
                except lsp.Skip as e:
                    print(f"{server.name:16}({e})")
        return 0

    scenarios = [s.strip().lower() for s in a.scenarios.split(",") if s.strip()]
    unknown_sc = set(scenarios) - set(SCENARIOS)
    if unknown_sc:
        ap.error(f"unknown scenarios: {', '.join(sorted(unknown_sc))} (choose from {', '.join(SCENARIOS)})")
    a.scenarios = scenarios

    if a.cycles < 1 or a.soak_edits < 20 or a.preempt_probes < 1:
        ap.error("--cycles >= 1, --soak-edits >= 20, --preempt-probes >= 1")

    servers = lsp.SERVERS
    if a.only:
        names = [name.strip() for name in a.only.split(",") if name.strip()]
        unknown = set(names) - {s.name for s in lsp.SERVERS}
        if unknown:
            sys.exit(f"unknown servers: {', '.join(sorted(unknown))} (see --list)")
        servers = [s for s in lsp.SERVERS if s.name in names]

    sizes = [int(size) for size in a.sizes.split(",") if size.strip()]
    if min(sizes) <= lsp.gen.GROUP:
        ap.error(f"each size must be above {lsp.gen.GROUP} so the middle unit calls across packages")

    cores, load, scoped = os.cpu_count() or 1, os.getloadavg()[0], lsp.has_scopes()
    if not scoped:
        print("warning: no systemd user session; RSS falls back to /proc descendants", file=sys.stderr)

    work_root = Path(tempfile.mkdtemp(prefix="lsp-torture-"))
    report = dict(
        mode="torture",
        machine=dict(
            cpu=lsp.cs.cpu_model(),
            cores=cores,
            mem_gib=round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30, 1),
            kernel=platform.release(),
        ),
        date=time.strftime("%Y-%m-%d"),
        load_start=round(load, 2),
        scoped_rss=scoped,
        sizes=sizes,
        config=dict(
            scenarios=scenarios,
            cycles=a.cycles,
            soak_edits=a.soak_edits,
            preempt_probes=a.preempt_probes,
            preempt_interval_ms=a.preempt_interval_ms,
            timeout_s=a.timeout,
        ),
        versions={},
        results=[],
    )

    try:
        for size in sizes:
            tree = work_root / f"gen-{size}"
            lines = lsp.generate_projects(size, tree, sorted({s.source for s in servers}))
            print(f"\nLSP Torture Suite — {size} units ({', '.join(scenarios)}), load {os.getloadavg()[0]:.1f}", flush=True)
            for server in servers:
                row = run_server_torture(server, size, tree / server.source, lines[server.source], work_root, scoped, a)
                report["results"].append(row)
                if row["status"] != "skip":
                    try:
                        report["versions"][server.name] = server.version()
                    except Exception:
                        pass
                print_live_row(row)
    finally:
        report["load_end"] = round(os.getloadavg()[0], 2)
        Path(a.out).parent.mkdir(parents=True, exist_ok=True)
        Path(a.out).write_text(json.dumps(report, indent=2) + "\n")
        if a.keep_work:
            print(f"kept {work_root}")
        else:
            shutil.rmtree(work_root, ignore_errors=True)

    md = markdown(report)
    print("\n" + md)
    if a.markdown:
        Path(a.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(a.markdown).write_text(md)
    print(f"wrote {a.out}")
    return 1 if any(r["status"] in ("fail", "partial") for r in report["results"]) else 0


def main():
    sys.exit(run_cli())


if __name__ == "__main__":
    main()
