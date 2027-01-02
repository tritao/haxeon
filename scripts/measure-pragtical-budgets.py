#!/usr/bin/env python3
"""Measures Haxeon compile-server memory, latency, worker-count scaling, and assembly determinism
on realistic Pragtical-scale editor workloads (ROADMAP.md §B).

Two workloads are measured across compiler worker counts (`1`, `2`, `4`, and `auto`, where `auto`
leaves `HAXEON_IR_THREADS` and `HAXEON_SECTION_THREADS` unset so `Parallel.defaultThreads()` picks
the machine default):

  1. `pragtical` (generated, deterministic, 201 modules / ~26k LOC, strict null safety):
     Modeled on Pragtical's real architecture:
       - `pragtical.core.*`    (25 modules: Document, TextBuffer, Selection, UndoStack,
                                Tokenizer, Highlighter, CommandRegistry, Keymap, Config, Theme,
                                Workspace, ProjectIndex, SearchEngine, DiagnosticsStore,
                                CompletionStore, EventBus, StatusModel, Plugin host/context,
                                EditorCore)
       - `pragtical.syntax.*`  (25 language syntax grammars implementing `SyntaxGrammar`)
       - `pragtical.ui.*`      (30 UI views/widgets implementing `View`, emitting `DrawList`)
       - `pragtical.plugins.*` (120 modules across 30 plugins x 4 modules each: State, Actions,
                                Panel, Plugin)
       - `pragtical.app.Main`  (wires the full editor, runs a deterministic session, prints a
                                checksum verified on the HashLink VM)

  2. `ui-showcase` (real `packages/ui/examples/ui_showcase`, ~484 Haxe modules + FFI bindings):
     Copied into a temporary directory (leaving `packages/ui/` untouched) while referencing the
     checkout's read-only `packages/*` dependency roots with `--dependency-root=` just as
     `haxeon build` sends them.

For each workload and worker count, the script drives the real compile server (`haxeon-aot serve`
when current, else `hl --gc-full-only compiler-server.hl`) over its TCP protocol:

  - Timed HL session (`--target=hl`, `--build-mode=development`, no heap census):
      * Cold compile wall, allocations, peak RSS, and `.hl` SHA-256
      * Warm no-op rebuild wall, allocations, retyped functions
      * Leaf body edit (2 warm-up + N timed unique edits): p50/p95 wall, allocations, retyped
        functions, regenerated/stage rewrites, peak RSS, and `.hl` SHA-256
      * Idle pause (`HAXEON_COMPILER_PAUSE_SECONDS`): idle VmRSS & file-backed RssFile
      * Post-idle-pause leaf body edit wall & allocations
      * Core API signature edit (high-fanout optional parameter added to `Document.applyEdit` /
        `UiExplorer.keyed`): wall, allocations, retyped functions, peak RSS, and `.hl` SHA-256
  - Heap-census HL session (`HAXEON_PEAK_CENSUS=request-done,pause-done`, pages only):
      * Settled `server_live_bytes`, per-edit live growth, post-signature `late_server_live_bytes`,
        and post-pause `idle_server_live_bytes`
  - Timed AOT/C session (`--target=hlc`, `--build-mode=development`):
      * Cold C emission wall, allocations, peak RSS, C file count, and combined deterministic
        SHA-256 of all generated `.c`/`.h` files
      * Leaf body edit (2 warm-up + M timed edits): p50/p95 wall, allocations, changed C files
      * Core API signature edit: wall, allocations, changed C files

All temporary workspaces and server processes are cleaned up automatically on exit.

Usage:
    scripts/measure-pragtical-budgets.py
    scripts/measure-pragtical-budgets.py --workers 1,2,4,auto --workloads pragtical,ui-showcase
    scripts/measure-pragtical-budgets.py --targets hl,hlc --repeats 9 --json /tmp/budgets.json
"""

import argparse
import atexit
import hashlib
import json
import math
import os
import platform
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import tomllib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACTIVE_SERVERS = []
TEMP_ROOTS = []


def cleanup_all():
    for server in list(ACTIVE_SERVERS):
        try:
            server.stop()
        except Exception:
            pass
    ACTIVE_SERVERS.clear()
    for path in list(TEMP_ROOTS):
        shutil.rmtree(path, ignore_errors=True)
    TEMP_ROOTS.clear()


atexit.register(cleanup_all)


def run_cmd(cmd, cwd=ROOT, env=None):
    return subprocess.run(cmd, cwd=cwd, env=env, check=True, text=True, stdout=subprocess.PIPE).stdout


def hashlink_bin():
    directory = run_cmd([os.path.join(ROOT, "scripts", "hashlink-path.sh")]).strip()
    paths = [os.path.join(ROOT, "out"), directory]
    if os.environ.get("LD_LIBRARY_PATH"):
        paths.append(os.environ["LD_LIBRARY_PATH"])
    os.environ["LD_LIBRARY_PATH"] = ":".join(paths)
    return os.path.join(directory, "hl")


def aot_executable_if_current():
    exe = os.path.join(ROOT, "out", "sdk", "bin", "haxeon-aot")
    if not os.path.exists(exe):
        return None
    report = subprocess.run(
        [os.path.join(ROOT, "scripts", "haxeon"), "doctor"],
        cwd=ROOT,
        env=dict(os.environ, HAXEON_NATIVE_READY="1"),
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    ).stdout
    if any(line.startswith("ok: CLI and compiler built ahead of time") for line in report.splitlines()):
        return exe
    return None


def resolve_server_command(mode, work_dir):
    hl = hashlink_bin()
    if mode in ("auto", "aot"):
        aot = aot_executable_if_current()
        if aot is not None:
            return [aot, "serve"], "haxeon-aot", hl
        if mode == "aot":
            raise SystemExit("haxeon-aot is not built or is stale; run `scripts/haxeon dev aot` first")
    # Build compiler-server.hl once into work_dir using bootstrap/compiler.hl
    server_hl = os.path.join(work_dir, "compiler-server.hl")
    sources_file = os.path.join(work_dir, "compiler-sources.txt")
    with open(sources_file, "w") as out:
        for root in ("src", "stdlib"):
            for directory, _, names in sorted(os.walk(os.path.join(ROOT, root))):
                for name in sorted(names):
                    if name.endswith(".hx"):
                        out.write(os.path.relpath(os.path.join(directory, name), ROOT) + "\n")
    bootstrap = os.path.join(ROOT, "bootstrap", "compiler.hl")
    log_path = os.path.join(work_dir, "build-server.log")
    with open(log_path, "w") as log:
        res = subprocess.run(
            [
                hl,
                "--gc-full-only",
                bootstrap,
                "--build-mode=release",
                "--entry=cli.CompilerServer",
                "--root=src",
                "--root=stdlib",
                f"--sources-file={sources_file}",
                f"--output={server_hl}",
            ],
            cwd=ROOT,
            stdout=log,
            stderr=subprocess.STDOUT,
        )
    if res.returncode != 0:
        raise SystemExit(f"Failed to build compiler-server.hl (exit {res.returncode}); log: {log_path}")
    return [hl, "--gc-full-only", server_hl], "hl-vm", hl


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1 << 16)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def sha256_c_directory(directory):
    """Deterministic SHA-256 over all generated `.c` and `.h` files sorted by relative name."""
    digest = hashlib.sha256()
    files = {}
    for name in sorted(os.listdir(directory)):
        if name.endswith((".c", ".h")):
            path = os.path.join(directory, name)
            h = sha256_file(path)
            files[name] = h
            digest.update(name.encode("utf-8") + b"\0" + h.encode("ascii") + b"\n")
    return digest.hexdigest(), files


def percentile(values, p):
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = (len(ordered) - 1) * (p / 100.0)
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return ordered[lo]
    return ordered[lo] + (ordered[hi] - ordered[lo]) * (idx - lo)


def resident_memory(pid):
    with open(f"/proc/{pid}/status") as status:
        rows = dict(row.split(":", 1) for row in status if ":" in row)
    vm_rss = int(rows["VmRSS"].split()[0]) * 1024
    vm_hwm = int(rows["VmHWM"].split()[0]) * 1024
    rss_file = int(rows["RssFile"].split()[0]) * 1024 if "RssFile" in rows else 0
    return vm_rss, vm_hwm, rss_file


def server_request(state, body):
    payload = json.dumps(dict(body, token=state["token"])).encode("utf-8")
    with socket.create_connection(("127.0.0.1", state["port"]), timeout=600) as client:
        client.sendall(struct.pack("<i", len(payload)) + payload)
        chunks = []
        while True:
            chunk = client.recv(1 << 16)
            if not chunk:
                break
            chunks.append(chunk)
    data = b"".join(chunks).decode("utf-8")
    return [json.loads(line) for line in data.splitlines() if line]


def worker_env(workers):
    env = dict(os.environ)
    env.pop("HAXEON_IR_THREADS", None)
    env.pop("HAXEON_SECTION_THREADS", None)
    env.pop("HL_GC_MARK_SERIAL", None)
    env.pop("HAXEON_PEAK_CENSUS", None)
    env.pop("HAXEON_PEAK_MARKS", None)
    env.pop("HAXEON_EXPLAIN_INVALIDATION", None)
    env.pop("HL_GC_CENSUS_PAGES_ONLY", None)
    if workers != "auto":
        env["HAXEON_IR_THREADS"] = str(workers)
        env["HAXEON_SECTION_THREADS"] = str(workers)
    return env


def expected_auto_threads():
    """Matches compiler.core.Parallel.computeDefaultThreads(os.cpu_count())."""
    cores = os.cpu_count() or 4
    if cores <= 4:
        return cores
    half = cores // 2
    if half < 4:
        return 4
    return min(half, 8)


class CompileServer:
    def __init__(self, command, cwd, arguments, log_path, workers, pause_seconds, census=False):
        self.cwd = cwd
        self.log_path = log_path
        self.census = census
        self.arguments = list(arguments)
        store = os.path.join(cwd, "build", ".haxeon", "queries")
        shutil.rmtree(store, ignore_errors=True)
        self.arguments.append(f"--build-cache={store}")
        self.state_path = os.path.join(cwd, "server.json")
        if os.path.exists(self.state_path):
            os.remove(self.state_path)
        env = worker_env(workers)
        env["HAXEON_COMPILER_IDLE_SECONDS"] = "900"
        env["HAXEON_COMPILER_PAUSE_SECONDS"] = f"{pause_seconds:.2f}"
        env["HAXEON_PEAK_MARKS"] = "1"
        if census:
            env["HAXEON_PEAK_CENSUS"] = "request-done,pause-done"
            env["HL_GC_CENSUS_PAGES_ONLY"] = "1"
            env["HAXEON_EXPLAIN_INVALIDATION"] = "1"
        self.log = open(log_path, "w")
        self.offset = 0
        self.process = subprocess.Popen(
            list(command) + [self.state_path],
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=self.log,
            stderr=subprocess.STDOUT,
        )
        ACTIVE_SERVERS.append(self)
        deadline = time.monotonic() + 60
        while not os.path.exists(self.state_path):
            if self.process.poll() is not None or time.monotonic() > deadline:
                self.stop()
                raise SystemExit(f"Compile server failed to start; log: {log_path}")
            time.sleep(0.02)
        with open(self.state_path) as f:
            self.state = json.load(f)

    def settle(self):
        server_request(self.state, {"ping": True})

    def compile(self, label, settle_before=True):
        if settle_before:
            self.settle()
        with open(f"/proc/{self.process.pid}/clear_refs", "w") as refs:
            refs.write("5")
        started = time.monotonic()
        responses = server_request(self.state, {"arguments": self.arguments})
        wall_ms = (time.monotonic() - started) * 1000.0
        vm_rss, vm_hwm, rss_file = resident_memory(self.process.pid)
        statuses = [r.get("status") for r in responses if "status" in r]
        messages = [r["message"] for r in responses if "message" in r]
        diagnostics = "".join(r["diagnostics"] for r in responses if "diagnostics" in r)
        if statuses != [0]:
            sys.stderr.write(f"\n--- FAILED BUILD ({label}) ---\n")
            sys.stderr.write("\n".join(messages)[-3000:] + "\n")
            sys.stderr.write(diagnostics[-3000:] + "\n")
            with open(self.log_path) as f:
                sys.stderr.write(f.read()[-2000:] + "\n")
            raise SystemExit(f"Build {label!r} failed (status={statuses})")

        result = {
            "label": label,
            "wall_ms": wall_ms,
            "rss_bytes": vm_rss,
            "peak_rss_bytes": vm_hwm,
            "file_rss_bytes": rss_file,
        }
        joined = "\n".join(messages)
        driver_line = next((m for m in messages if m.startswith("driver allocation phases:")), None)
        if driver_line:
            fields = dict(item.split("=", 1) for item in driver_line.split(":", 1)[1].split())
            result["driver_allocated_bytes"] = sum(int(v) for k, v in fields.items() if k.endswith("-bytes"))
            result["collections"] = sum(int(v) for k, v in fields.items() if k.endswith("-gcs"))
            result["collection_ms"] = sum(float(v) for k, v in fields.items() if k.endswith("-gc-ms"))
        else:
            result["driver_allocated_bytes"] = 0
            result["collections"] = 0
            result["collection_ms"] = 0.0

        worker = re.search(r"^worker allocations: bytes=(\d+) count=(\d+) heap=(\d+)", joined, re.MULTILINE)
        result["worker_allocated_bytes"] = int(worker.group(1)) if worker else result["driver_allocated_bytes"]
        result["worker_heap_bytes"] = int(worker.group(3)) if worker else 0

        phases = next((m for m in messages if m.startswith("compiler phases (reused: ")), "")
        result["phases"] = phases
        for key, field in (
            ("retyped functions", "retyped_functions"),
            ("stage rewrites", "stage_rewrites"),
            ("modules parsed", "modules_parsed"),
        ):
            m = re.search(rf", {re.escape(key)}: (\d+)", phases)
            result[field] = int(m.group(1)) if m else 0
        # Capture top-level phase timings from `compiler phases ... (ms): ...`
        if ") (ms): " in phases:
            timing_part = phases.split(") (ms): ", 1)[1]
            phase_ms = {}
            for name in ("frontend", "typing/lowering", "ir-assembly", "incremental-backend", "output-backend"):
                m = re.search(rf"\b{re.escape(name)}=([\d.]+)", timing_part)
                if m:
                    phase_ms[name] = float(m.group(1))
            result["phase_ms"] = phase_ms

        if self.census:
            # Ensure request-done hook has flushed to server log.
            self.settle()
            with open(self.log_path) as f:
                f.seek(self.offset)
                log_chunk = f.read()
                self.offset = f.tell()
            for row in log_chunk.splitlines():
                words = row.split()
                if row.startswith("invalidation: "):
                    result["invalidated_artifacts"] = int(words[1])
                elif row.startswith("  regenerated "):
                    result["regenerated_functions"] = int(words[1].rstrip(":"))
                elif words[:3] == ["census", "request-done", "total"] and "live" in words:
                    result["live_bytes"] = round(float(words[words.index("live") + 1]) * 1048576)
                    if "mapped" in words:
                        result["mapped_bytes"] = round(float(words[words.index("mapped") + 1]) * 1048576)
        return result

    def wait_for_idle_pause(self, timeout=60.0):
        """Waits for the server's idle pause (query store write + compaction + segment eviction)."""
        marker = "census pause-done total " if self.census else "mark pause-done "
        deadline = time.monotonic() + timeout
        live_bytes = None
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise SystemExit(f"Compile server exited while waiting for idle pause; log: {self.log_path}")
            with open(self.log_path) as f:
                f.seek(self.offset)
                chunk = f.read()
            if marker in chunk:
                for row in chunk.splitlines():
                    words = row.split()
                    if words[:3] == ["census", "pause-done", "total"] and "live" in words:
                        live_bytes = round(float(words[words.index("live") + 1]) * 1048576)
                with open(self.log_path) as f:
                    f.seek(0, os.SEEK_END)
                    self.offset = f.tell()
                break
            time.sleep(0.05)
        else:
            raise SystemExit(f"Timed out waiting for idle pause ({marker!r}); log: {self.log_path}")
        # Ping once so QueryStoreFiles.evictMapped() (immediately following pause-done) has completed.
        self.settle()
        vm_rss, vm_hwm, rss_file = resident_memory(self.process.pid)
        return {
            "idle_live_bytes": live_bytes,
            "idle_rss_bytes": vm_rss,
            "idle_file_rss_bytes": rss_file,
            "peak_rss_bytes": vm_hwm,
        }

    def stop(self):
        if self in ACTIVE_SERVERS:
            ACTIVE_SERVERS.remove(self)
        if self.process.poll() is None:
            try:
                server_request(self.state, {"shutdown": True})
                self.process.wait(timeout=30)
            except Exception:
                self.process.kill()
                self.process.wait()
        try:
            self.log.close()
        except Exception:
            pass


# ======================================================================================
# Workload 1: Realistic 201-module Pragtical editor generator (~26k LOC, strict null safety)
# ======================================================================================

SYNTAX_LANGS = [
    ("Haxe", ".hx", ["class", "interface", "enum", "function", "var", "final", "return", "switch", "case", "import", "package", "public", "static", "override"]),
    ("Lua", ".lua", ["local", "function", "end", "if", "then", "elseif", "else", "for", "while", "repeat", "until", "return", "break", "require"]),
    ("C", ".c", ["int", "char", "void", "struct", "typedef", "static", "const", "return", "switch", "case", "sizeof", "extern", "inline", "volatile"]),
    ("Cpp", ".cpp", ["namespace", "class", "template", "typename", "constexpr", "nullptr", "virtual", "override", "using", "auto", "public", "private", "protected", "noexcept"]),
    ("Rust", ".rs", ["fn", "let", "mut", "struct", "enum", "impl", "trait", "match", "pub", "mod", "use", "where", "async", "await"]),
    ("Python", ".py", ["def", "class", "import", "from", "return", "yield", "with", "as", "try", "except", "finally", "lambda", "async", "await"]),
    ("Js", ".js", ["function", "const", "let", "var", "class", "extends", "import", "export", "return", "async", "await", "switch", "case", "default"]),
    ("Ts", ".ts", ["interface", "type", "readonly", "enum", "namespace", "implements", "abstract", "private", "protected", "public", "keyof", "infer", "unknown", "never"]),
    ("Json", ".json", ["true", "false", "null", "version", "name", "dependencies", "scripts", "exports", "imports", "config", "schema", "paths", "targets", "options"]),
    ("Toml", ".toml", ["package", "dependencies", "features", "native", "workspace", "defaults", "lint", "publish", "boundaries", "true", "false", "entry", "target", "version"]),
    ("Markdown", ".md", ["title", "section", "code", "quote", "table", "link", "image", "note", "tip", "important", "warning", "caution", "summary", "details"]),
    ("Html", ".html", ["html", "head", "body", "div", "span", "section", "article", "header", "footer", "script", "style", "button", "input", "canvas"]),
    ("Css", ".css", ["display", "flex", "grid", "position", "color", "background", "border", "margin", "padding", "font", "width", "height", "opacity", "transform"]),
    ("Sql", ".sql", ["select", "from", "where", "join", "inner", "left", "group", "order", "having", "insert", "update", "delete", "create", "index"]),
    ("Shell", ".sh", ["if", "then", "elif", "else", "fi", "for", "while", "do", "done", "case", "esac", "function", "export", "local"]),
    ("Yaml", ".yaml", ["jobs", "steps", "runs", "uses", "with", "env", "name", "on", "push", "pull", "matrix", "strategy", "needs", "outputs"]),
    ("Xml", ".xml", ["project", "target", "property", "item", "group", "import", "include", "exclude", "version", "encoding", "xmlns", "schema", "node", "value"]),
    ("Go", ".go", ["package", "import", "func", "struct", "interface", "defer", "go", "chan", "select", "range", "type", "map", "var", "const"]),
    ("Zig", ".zig", ["const", "var", "fn", "pub", "struct", "enum", "union", "error", "try", "catch", "defer", "comptime", "inline", "switch"]),
    ("Java", ".java", ["package", "import", "public", "private", "protected", "class", "interface", "extends", "implements", "final", "static", "synchronized", "throws", "record"]),
    ("Kotlin", ".kt", ["fun", "val", "var", "class", "object", "interface", "sealed", "data", "override", "suspend", "inline", "when", "companion", "internal"]),
    ("Swift", ".swift", ["func", "let", "var", "struct", "class", "enum", "protocol", "extension", "guard", "defer", "async", "throws", "actor", "some"]),
    ("Glsl", ".glsl", ["uniform", "layout", "location", "in", "out", "vec2", "vec3", "vec4", "mat4", "sampler2D", "void", "float", "int", "discard"]),
    ("Wgsl", ".wgsl", ["fn", "struct", "var", "let", "uniform", "storage", "vertex", "fragment", "compute", "workgroup", "vec2f", "vec4f", "mat4x4f", "return"]),
    ("Diff", ".diff", ["diff", "index", "file", "hunk", "added", "removed", "context", "rename", "copy", "binary", "mode", "old", "new", "patch"]),
]

UI_VIEWS = [
    ("NodeSplitView", "split"),
    ("CommandView", "command"),
    ("TreeView", "tree"),
    ("StatusView", "status"),
    ("LogView", "log"),
    ("NagView", "nag"),
    ("TabBarView", "tabs"),
    ("ScrollBarView", "scrollbar"),
    ("MinimapView", "minimap"),
    ("GutterView", "gutter"),
    ("ContextMenuView", "menu"),
    ("TooltipView", "tooltip"),
    ("FindBarView", "find"),
    ("SymbolPickerView", "symbols"),
    ("BreadcrumbView", "breadcrumb"),
    ("DiffView", "diff"),
    ("TerminalView", "terminal"),
    ("PanelDockView", "dock"),
    ("NotificationView", "notify"),
    ("ModalDialogView", "modal"),
    ("ProgressStripView", "progress"),
    ("TitleBarView", "titlebar"),
    ("HoverCardView", "hover"),
    ("QuickFixView", "quickfix"),
]

PLUGIN_SPECS = [
    ("p00_search", "Search", "project-search"),
    ("p01_autocomplete", "Autocomplete", "autocomplete"),
    ("p02_lsp", "Lsp", "language-server"),
    ("p03_git", "Git", "git-status"),
    ("p04_treeview", "Treeview", "file-tree"),
    ("p05_minimap", "Minimap", "minimap"),
    ("p06_snippets", "Snippets", "snippets"),
    ("p07_bracketmatch", "Bracketmatch", "bracket-match"),
    ("p08_indentguide", "Indentguide", "indent-guide"),
    ("p09_format", "Format", "code-format"),
    ("p10_linter", "Linter", "diagnostics-lint"),
    ("p11_outline", "Outline", "symbol-outline"),
    ("p12_bookmarks", "Bookmarks", "bookmarks"),
    ("p13_macros", "Macros", "keyboard-macros"),
    ("p14_terminal", "Terminal", "integrated-terminal"),
    ("p15_tasks", "Tasks", "task-runner"),
    ("p16_debugger", "Debugger", "dap-debugger"),
    ("p17_diff", "Diff", "inline-diff"),
    ("p18_blame", "Blame", "git-blame"),
    ("p19_workspaces", "Workspaces", "workspace-switcher"),
    ("p20_sessions", "Sessions", "session-restore"),
    ("p21_keyhints", "Keyhints", "keymap-hints"),
    ("p22_colorpreview", "Colorpreview", "color-swatch"),
    ("p23_todo", "Todo", "todo-highlights"),
    ("p24_wordcount", "Wordcount", "word-count"),
    ("p25_sortlines", "Sortlines", "sort-lines"),
    ("p26_multicursor", "Multicursor", "multi-cursor"),
    ("p27_folding", "Folding", "code-folding"),
    ("p28_spellcheck", "Spellcheck", "spell-check"),
    ("p29_themeeditor", "Themeeditor", "theme-editor"),
]


def write_text(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.lstrip("\n"))


def generate_pragtical_project(project_dir):
    """Generates a deterministic 201-module Pragtical-scale Haxeon editor codebase (~26k LOC)."""
    src = os.path.join(project_dir, "src")
    shutil.rmtree(project_dir, ignore_errors=True)
    os.makedirs(src, exist_ok=True)

    # --- pragtical.core (25 modules) ---
    write_text(os.path.join(src, "pragtical/core/Position.hx"), """
package pragtical.core;

enum EditOp {
	Insert(offset:Int, text:String);
	Delete(offset:Int, count:Int);
	Replace(offset:Int, removed:Int, text:String);
}

class Position {
	public final line:Int;
	public final col:Int;

	public function new(line:Int, col:Int) {
		this.line = line < 0 ? 0 : line;
		this.col = col < 0 ? 0 : col;
	}

	public function compare(other:Position):Int {
		if (line != other.line)
			return line - other.line;
		return col - other.col;
	}

	public function shift(deltaLine:Int, deltaCol:Int):Position
		return new Position(line + deltaLine, col + deltaCol);

	public function hash():Int
		return (line * 131 + col * 17) & 0x3fffffff;

	public function describe():String
		return '${line + 1}:${col + 1}';
}

class TextRange {
	public final start:Position;
	public final end:Position;

	public function new(start:Position, end:Position) {
		if (start.compare(end) <= 0) {
			this.start = start;
			this.end = end;
		} else {
			this.start = end;
			this.end = start;
		}
	}

	public function isEmpty():Bool
		return start.line == end.line && start.col == end.col;

	public function lineSpan():Int
		return end.line - start.line + 1;

	public function contains(pos:Position):Bool
		return start.compare(pos) <= 0 && pos.compare(end) <= 0;

	public function score():Int
		return (start.hash() * 7 + end.hash() * 13) & 0x3fffffff;
}
""")

    write_text(os.path.join(src, "pragtical/core/TextBuffer.hx"), """
package pragtical.core;

import std.text.StringBuilder;

class TextBuffer {
	public var lines:Array<String>;
	public var totalBytes:Int;

	public function new(initialText:String) {
		this.lines = initialText.split("\\n");
		if (this.lines.length == 0)
			this.lines.push("");
		this.totalBytes = initialText.byteLength();
	}

	public function lineCount():Int
		return lines.length;

	public function lineAt(index:Int):String {
		if (index < 0 || index >= lines.length)
			return "";
		return lines[index];
	}

	public function setLine(index:Int, value:String):Int {
		if (index < 0 || index >= lines.length)
			return totalBytes;
		var oldLen = lines[index].byteLength();
		lines[index] = value;
		totalBytes = totalBytes - oldLen + value.byteLength();
		if (totalBytes < 0)
			totalBytes = 0;
		return totalBytes;
	}

	public function appendLine(value:String):Int {
		lines.push(value);
		totalBytes += value.byteLength() + 1;
		return lines.length;
	}

	public function applyOffsetEdit(offset:Int, removed:Int, inserted:String):Int {
		var lineIndex = lines.length == 0 ? 0 : (offset < 0 ? 0 : offset % lines.length);
		var current = lines[lineIndex];
		var keep = current.byteLength() > removed ? current : "";
		var updated = keep + inserted;
		setLine(lineIndex, updated);
		return totalBytes;
	}

	public function joinSample(maxLines:Int):String {
		var sb = new StringBuilder();
		var limit = maxLines < lines.length ? maxLines : lines.length;
		for (i in 0...limit) {
			if (i > 0)
				sb.append("\\n");
			sb.append(lines[i]);
		}
		return sb.toString();
	}

	public function checksum():Int {
		var acc = totalBytes;
		for (i in 0...lines.length)
			acc = (acc * 31 + lines[i].byteLength() + i) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/Selection.hx"), """
package pragtical.core;

import pragtical.core.Position.TextRange;

class Selection {
	public var ranges:Array<TextRange>;
	public var primaryIndex:Int;

	public function new(?initial:TextRange) {
		this.ranges = [initial ?? new TextRange(new Position(0, 0), new Position(0, 0))];
		this.primaryIndex = 0;
	}

	public function primary():TextRange
		return ranges.length > 0 ? ranges[primaryIndex < ranges.length ? primaryIndex : 0] : new TextRange(new Position(0, 0), new Position(0, 0));

	public function addCursor(pos:Position):Int {
		ranges.push(new TextRange(pos, pos));
		primaryIndex = ranges.length - 1;
		return ranges.length;
	}

	public function moveAll(deltaLine:Int, deltaCol:Int):Int {
		var moved = 0;
		for (i in 0...ranges.length) {
			var r = ranges[i];
			ranges[i] = new TextRange(r.start.shift(deltaLine, deltaCol), r.end.shift(deltaLine, deltaCol));
			moved += ranges[i].lineSpan();
		}
		return moved;
	}

	public function clearSecondary():Void {
		var keep = primary();
		ranges = [keep];
		primaryIndex = 0;
	}

	public function digest():Int {
		var acc = ranges.length * 19 + primaryIndex;
		for (r in ranges)
			acc = (acc * 31 + r.score()) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/UndoStack.hx"), """
package pragtical.core;

import pragtical.core.Position.EditOp;

class UndoEntry {
	public final revision:Int;
	public final op:EditOp;
	public final timestamp:Int;

	public function new(revision:Int, op:EditOp, timestamp:Int) {
		this.revision = revision;
		this.op = op;
		this.timestamp = timestamp;
	}

	public function weight():Int {
		return switch op {
			case Insert(offset, text): offset + text.byteLength();
			case Delete(offset, count): offset + count * 3;
			case Replace(offset, removed, text): offset + removed + text.byteLength();
		};
	}
}

class UndoStack {
	final undoItems:Array<UndoEntry>;
	final redoItems:Array<UndoEntry>;
	final maxDepth:Int;

	public function new(maxDepth:Int = 256) {
		this.undoItems = [];
		this.redoItems = [];
		this.maxDepth = maxDepth;
	}

	public function push(revision:Int, op:EditOp, timestamp:Int):Void {
		undoItems.push(new UndoEntry(revision, op, timestamp));
		if (undoItems.length > maxDepth)
			undoItems.shift();
		if (redoItems.length > 0)
			redoItems.truncate(0);
	}

	public function popUndo():Null<UndoEntry> {
		var item = undoItems.pop();
		if (item != null)
			redoItems.push(item);
		return item;
	}

	public function popRedo():Null<UndoEntry> {
		var item = redoItems.pop();
		if (item != null)
			undoItems.push(item);
		return item;
	}

	public function depth():Int
		return undoItems.length;

	public function checksum():Int {
		var acc = undoItems.length * 13 + redoItems.length * 7;
		for (entry in undoItems)
			acc = (acc * 17 + entry.revision + entry.weight()) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/Document.hx"), """
package pragtical.core;

import pragtical.core.Position.EditOp;

class Document {
	public final id:Int;
	public final path:String;
	public final languageId:String;
	public final buffer:TextBuffer;
	public final selection:Selection;
	public final undo:UndoStack;
	public var revision:Int;
	public var dirty:Bool;
	public final metadata:Map<String, String>;

	public function new(id:Int, path:String, languageId:String, text:String) {
		this.id = id;
		this.path = path;
		this.languageId = languageId;
		this.buffer = new TextBuffer(text);
		this.selection = new Selection();
		this.undo = new UndoStack();
		this.revision = 1;
		this.dirty = false;
		this.metadata = new Map<String, String>();
	}

	public function applyEdit(offset:Int, removed:Int, inserted:String):Int {
		var bytes = buffer.applyOffsetEdit(offset, removed, inserted);
		revision += 1;
		dirty = true;
		var op = removed > 0 ? Replace(offset, removed, inserted) : Insert(offset, inserted);
		undo.push(revision, op, revision * 10);
		return bytes + revision;
	}

	public function lineCount():Int
		return buffer.lineCount();

	public function lineAt(line:Int):String
		return buffer.lineAt(line);

	public function findLiteral(needle:String):Int {
		if (needle.isEmpty())
			return -1;
		for (i in 0...buffer.lines.length)
			if (buffer.lines[i].contains(needle))
				return i;
		return -1;
	}

	public function setMeta(key:String, value:String):Void
		metadata.set(key, value);

	public function getMeta(key:String, fallback:String):String {
		var found = metadata.get(key);
		return found != null ? found : fallback;
	}

	public function digest():Int {
		var acc = (id * 37 + revision * 13 + path.byteLength() + languageId.byteLength()) % 1000003;
		acc = (acc + buffer.checksum() + selection.digest() + undo.checksum()) % 1000003;
		return dirty ? (acc + 1) % 1000003 : acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/SyntaxToken.hx"), """
package pragtical.core;

enum TokenKind {
	Normal;
	Keyword;
	TypeName;
	StringLit;
	NumberLit;
	Comment;
	Operator;
	FunctionName;
	Preprocessor;
	Invalid;
}

class SyntaxToken {
	public final kind:TokenKind;
	public final start:Int;
	public final length:Int;

	public function new(kind:TokenKind, start:Int, length:Int) {
		this.kind = kind;
		this.start = start;
		this.length = length;
	}

	public function tagCode():Int {
		return switch kind {
			case Normal: 1;
			case Keyword: 2;
			case TypeName: 3;
			case StringLit: 4;
			case NumberLit: 5;
			case Comment: 6;
			case Operator: 7;
			case FunctionName: 8;
			case Preprocessor: 9;
			case Invalid: 10;
		};
	}
}

class TokenLine {
	public final lineNumber:Int;
	public final tokens:Array<SyntaxToken>;
	public final endState:Int;

	public function new(lineNumber:Int, tokens:Array<SyntaxToken>, endState:Int) {
		this.lineNumber = lineNumber;
		this.tokens = tokens;
		this.endState = endState;
	}

	public function score():Int {
		var acc = lineNumber * 7 + endState;
		for (t in tokens)
			acc = (acc * 13 + t.tagCode() + t.length) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/SyntaxGrammar.hx"), """
package pragtical.core;

import pragtical.core.SyntaxToken.TokenKind;
import pragtical.core.SyntaxToken.TokenLine;

interface SyntaxGrammar {
	function languageId():String;
	function fileExtension():String;
	function classifyWord(word:String):TokenKind;
	function tokenizeLine(lineNumber:Int, line:String, startState:Int):TokenLine;
	function foldDelta(line:String):Int;
}
""")

    write_text(os.path.join(src, "pragtical/core/Tokenizer.hx"), """
package pragtical.core;

import pragtical.core.SyntaxToken.TokenKind;
import pragtical.core.SyntaxToken.TokenLine;

class Tokenizer {
	public static function scanWords(grammar:SyntaxGrammar, lineNumber:Int, line:String, startState:Int):TokenLine {
		var tokens:Array<SyntaxToken> = [];
		var trimmed = line.trim();
		if (trimmed.isEmpty())
			return new TokenLine(lineNumber, tokens, startState);
		if (trimmed.startsWith("//") || trimmed.startsWith("#") || trimmed.startsWith("--")) {
			tokens.push(new SyntaxToken(Comment, 0, line.byteLength()));
			return new TokenLine(lineNumber, tokens, startState);
		}
		var words = trimmed.split(" ");
		var cursor = 0;
		var state = startState;
		for (word in words) {
			var len = word.byteLength();
			if (len == 0)
				continue;
			var kind = if (word.startsWith('"') || word.startsWith("'")) {
				StringLit;
			} else if (word.startsWith("0") || word.startsWith("1") || word.startsWith("2")) {
				NumberLit;
			} else {
				grammar.classifyWord(word);
			};
			tokens.push(new SyntaxToken(kind, cursor, len));
			cursor += len + 1;
			state = (state + grammar.foldDelta(word)) & 0xff;
		}
		return new TokenLine(lineNumber, tokens, state);
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/Highlighter.hx"), """
package pragtical.core;

import pragtical.core.SyntaxToken.TokenLine;

class Highlighter {
	final grammars:Map<String, SyntaxGrammar>;
	final cache:Map<Int, Array<TokenLine>>;

	public function new() {
		this.grammars = new Map<String, SyntaxGrammar>();
		this.cache = new Map<Int, Array<TokenLine>>();
	}

	public function registerGrammar(grammar:SyntaxGrammar):Void
		grammars.set(grammar.languageId(), grammar);

	public function grammarCount():Int {
		var n = 0;
		for (_ in grammars.keys())
			n++;
		return n;
	}

	public function highlightDocument(doc:Document):Int {
		var grammar = grammars.get(doc.languageId);
		if (grammar == null)
			return doc.lineCount();
		var lines:Array<TokenLine> = [];
		var state = 0;
		var score = 0;
		for (i in 0...doc.lineCount()) {
			var tok = grammar.tokenizeLine(i, doc.lineAt(i), state);
			lines.push(tok);
			state = tok.endState;
			score = (score * 17 + tok.score()) % 1000003;
		}
		cache.set(doc.id, lines);
		return score;
	}

	public function invalidate(docId:Int):Void
		cache.remove(docId);
}
""")

    write_text(os.path.join(src, "pragtical/core/Command.hx"), """
package pragtical.core;

enum CommandResult {
	Executed(score:Int);
	Skipped(reason:String);
	Failed(code:Int, message:String);
}

class CommandSpec {
	public final name:String;
	public final category:String;
	public final handler:(Document) -> CommandResult;

	public function new(name:String, category:String, @:escaping handler:(Document) -> CommandResult) {
		this.name = name;
		this.category = category;
		this.handler = handler;
	}

	public function run(doc:Document):CommandResult
		return handler(doc);
}
""")

    write_text(os.path.join(src, "pragtical/core/CommandRegistry.hx"), """
package pragtical.core;

import pragtical.core.Command.CommandResult;
import pragtical.core.Command.CommandSpec;

class CommandRegistry {
	final commands:Map<String, CommandSpec>;
	final order:Array<String>;

	public function new() {
		this.commands = new Map<String, CommandSpec>();
		this.order = [];
	}

	public function register(name:String, category:String, @:escaping handler:(Document) -> CommandResult):Void {
		if (!commands.exists(name))
			order.push(name);
		commands.set(name, new CommandSpec(name, category, handler));
	}

	public function unregister(name:String):Void
		commands.remove(name);

	public function execute(name:String, doc:Document):Int {
		var spec = commands.get(name);
		if (spec == null)
			return -1;
		return switch spec.run(doc) {
			case Executed(score): score;
			case Skipped(_): 0;
			case Failed(code, _): -code;
		};
	}

	public function matchingPrefix(prefix:String):Array<String> {
		var out:Array<String> = [];
		for (name in order)
			if (commands.exists(name) && name.startsWith(prefix))
				out.push(name);
		return out;
	}

	public function count():Int
		return order.length;
}
""")

    write_text(os.path.join(src, "pragtical/core/Keymap.hx"), """
package pragtical.core;

class Keymap {
	final bindings:Map<String, Array<String>>;

	public function new() {
		this.bindings = new Map<String, Array<String>>();
	}

	public function bind(chord:String, command:String):Void {
		var existing = bindings.get(chord);
		if (existing == null) {
			bindings.set(chord, [command]);
		} else {
			existing.push(command);
		}
	}

	public function resolve(chord:String):Array<String> {
		var found = bindings.get(chord);
		return found != null ? found : [];
	}

	public function bindingCount():Int {
		var total = 0;
		for (list in bindings)
			total += list.length;
		return total;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/Config.hx"), """
package pragtical.core;

class Config {
	public var tabSize:Int = 2;
	public var lineLimit:Int = 100;
	public var fontSize:Int = 14;
	public var fps:Int = 60;
	public var highlightCurrentLine:Bool = true;
	public var showLineNumbers:Bool = true;
	public final pluginOptions:Map<String, String>;

	public function new() {
		this.pluginOptions = new Map<String, String>();
	}

	public function setOption(key:String, value:String):Void
		pluginOptions.set(key, value);

	public function getOption(key:String, fallback:String):String {
		var found = pluginOptions.get(key);
		return found != null ? found : fallback;
	}

	public function digest():Int {
		var acc = tabSize * 11 + lineLimit * 13 + fontSize * 17 + fps;
		for (k in pluginOptions.keys()) {
			var v = pluginOptions.get(k);
			acc = (acc * 31 + k.byteLength() + (v != null ? v.byteLength() : 0)) % 1000003;
		}
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/Theme.hx"), """
package pragtical.core;

import pragtical.core.SyntaxToken.TokenKind;

class Theme {
	public final name:String;
	public final background:Int;
	public final foreground:Int;
	public final accent:Int;
	public final selection:Int;
	public final gutter:Int;
	final tokenColors:Map<Int, Int>;

	public function new(name:String) {
		this.name = name;
		this.background = 0x1e1e2e;
		this.foreground = 0xcdd6f4;
		this.accent = 0x89b4fa;
		this.selection = 0x45475a;
		this.gutter = 0x585b70;
		this.tokenColors = new Map<Int, Int>();
		tokenColors.set(1, 0xcdd6f4);
		tokenColors.set(2, 0xcba6f7);
		tokenColors.set(3, 0xf9e2af);
		tokenColors.set(4, 0xa6e3a1);
		tokenColors.set(5, 0xfab387);
		tokenColors.set(6, 0x6c7086);
		tokenColors.set(7, 0x89dceb);
		tokenColors.set(8, 0x89b4fa);
		tokenColors.set(9, 0xf38ba8);
		tokenColors.set(10, 0xeba0ac);
	}

	public function colorFor(kind:TokenKind):Int {
		var code = switch kind {
			case Normal: 1;
			case Keyword: 2;
			case TypeName: 3;
			case StringLit: 4;
			case NumberLit: 5;
			case Comment: 6;
			case Operator: 7;
			case FunctionName: 8;
			case Preprocessor: 9;
			case Invalid: 10;
		};
		var found = tokenColors.get(code);
		return found != null ? found : foreground;
	}

	public function digest():Int
		return (name.byteLength() * 17 + background + accent) % 1000003;
}
""")

    write_text(os.path.join(src, "pragtical/core/Workspace.hx"), """
package pragtical.core;

class WorkspaceFile {
	public final path:String;
	public final sizeBytes:Int;
	public final languageId:String;

	public function new(path:String, sizeBytes:Int, languageId:String) {
		this.path = path;
		this.sizeBytes = sizeBytes;
		this.languageId = languageId;
	}
}

class Workspace {
	public final rootPath:String;
	public final files:Array<WorkspaceFile>;
	final ignoredPrefixes:Array<String>;

	public function new(rootPath:String) {
		this.rootPath = rootPath;
		this.files = [];
		this.ignoredPrefixes = [".git", "out", "build", "node_modules"];
	}

	public function isIgnored(path:String):Bool {
		for (prefix in ignoredPrefixes)
			if (path.startsWith(prefix))
				return true;
		return false;
	}

	public function addFile(path:String, sizeBytes:Int, languageId:String):Bool {
		if (isIgnored(path))
			return false;
		files.push(new WorkspaceFile(path, sizeBytes, languageId));
		return true;
	}

	public function filesForLanguage(lang:String):Array<WorkspaceFile> {
		var out:Array<WorkspaceFile> = [];
		for (f in files)
			if (f.languageId == lang)
				out.push(f);
		return out;
	}

	public function digest():Int {
		var acc = rootPath.byteLength();
		for (f in files)
			acc = (acc * 31 + f.path.byteLength() + f.sizeBytes) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/ProjectIndex.hx"), """
package pragtical.core;

class IndexedSymbol {
	public final name:String;
	public final docId:Int;
	public final line:Int;
	public final kind:Int;

	public function new(name:String, docId:Int, line:Int, kind:Int) {
		this.name = name;
		this.docId = docId;
		this.line = line;
		this.kind = kind;
	}
}

class ProjectIndex {
	final symbols:Array<IndexedSymbol>;
	final byName:Map<String, Array<IndexedSymbol>>;

	public function new() {
		this.symbols = [];
		this.byName = new Map<String, Array<IndexedSymbol>>();
	}

	public function add(name:String, docId:Int, line:Int, kind:Int):Void {
		var entry = new IndexedSymbol(name, docId, line, kind);
		symbols.push(entry);
		var bucket = byName.get(name);
		if (bucket == null)
			byName.set(name, [entry]);
		else
			bucket.push(entry);
	}

	public function lookup(name:String):Array<IndexedSymbol> {
		var found = byName.get(name);
		return found != null ? found : [];
	}

	public function indexDocument(doc:Document):Int {
		var added = 0;
		for (i in 0...doc.lineCount()) {
			var line = doc.lineAt(i).trim();
			if (line.startsWith("class ") || line.startsWith("function ") || line.startsWith("enum ")) {
				var parts = line.split(" ");
				if (parts.length > 1) {
					add(parts[1], doc.id, i, line.startsWith("class ") ? 1 : 2);
					added++;
				}
			}
		}
		return added;
	}

	public function count():Int
		return symbols.length;
}
""")

    write_text(os.path.join(src, "pragtical/core/SearchEngine.hx"), """
package pragtical.core;

class SearchHit {
	public final docId:Int;
	public final line:Int;
	public final score:Int;

	public function new(docId:Int, line:Int, score:Int) {
		this.docId = docId;
		this.line = line;
		this.score = score;
	}
}

class SearchEngine {
	public var lastQuery:String;
	public var lastHits:Array<SearchHit>;

	public function new() {
		this.lastQuery = "";
		this.lastHits = [];
	}

	public function search(documents:Array<Document>, query:String):Array<SearchHit> {
		lastQuery = query;
		var hits:Array<SearchHit> = [];
		if (query.isEmpty()) {
			lastHits = hits;
			return hits;
		}
		for (doc in documents) {
			for (i in 0...doc.lineCount()) {
				var line = doc.lineAt(i);
				if (line.contains(query))
					hits.push(new SearchHit(doc.id, i, line.byteLength() + query.byteLength()));
			}
		}
		lastHits = hits;
		return hits;
	}

	public function digest():Int {
		var acc = lastQuery.byteLength() * 13;
		for (h in lastHits)
			acc = (acc * 17 + h.docId + h.line + h.score) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/DiagnosticsStore.hx"), """
package pragtical.core;

enum DiagSeverity {
	Error;
	Warning;
	Info;
	Hint;
}

class EditorDiag {
	public final docId:Int;
	public final line:Int;
	public final severity:DiagSeverity;
	public final code:String;
	public final message:String;

	public function new(docId:Int, line:Int, severity:DiagSeverity, code:String, message:String) {
		this.docId = docId;
		this.line = line;
		this.severity = severity;
		this.code = code;
		this.message = message;
	}

	public function weight():Int {
		return switch severity {
			case Error: 100;
			case Warning: 40;
			case Info: 10;
			case Hint: 3;
		};
	}
}

class DiagnosticsStore {
	final items:Map<Int, Array<EditorDiag>>;

	public function new() {
		this.items = new Map<Int, Array<EditorDiag>>();
	}

	public function publish(docId:Int, diags:Array<EditorDiag>):Void
		items.set(docId, diags);

	public function add(diag:EditorDiag):Void {
		var bucket = items.get(diag.docId);
		if (bucket == null)
			items.set(diag.docId, [diag]);
		else
			bucket.push(diag);
	}

	public function forDocument(docId:Int):Array<EditorDiag> {
		var found = items.get(docId);
		return found != null ? found : [];
	}

	public function totalWeight():Int {
		var acc = 0;
		for (bucket in items)
			for (d in bucket)
				acc = (acc + d.weight() + d.line + d.code.byteLength()) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/CompletionStore.hx"), """
package pragtical.core;

class CompletionItem {
	public final label:String;
	public final detail:String;
	public final priority:Int;

	public function new(label:String, detail:String, priority:Int) {
		this.label = label;
		this.detail = detail;
		this.priority = priority;
	}
}

class CompletionStore {
	final entries:Array<CompletionItem>;

	public function new() {
		this.entries = [];
	}

	public function add(label:String, detail:String, priority:Int):Void
		entries.push(new CompletionItem(label, detail, priority));

	public function filterPrefix(prefix:String):Array<CompletionItem> {
		var out:Array<CompletionItem> = [];
		for (item in entries)
			if (prefix.isEmpty() || item.label.startsWith(prefix))
				out.push(item);
		return out;
	}

	public function digest():Int {
		var acc = entries.length * 7;
		for (e in entries)
			acc = (acc * 19 + e.label.byteLength() + e.priority) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/EventBus.hx"), """
package pragtical.core;

enum EditorEvent {
	DocumentOpened(docId:Int);
	DocumentEdited(docId:Int, revision:Int);
	CommandInvoked(name:String, result:Int);
	PluginLoaded(id:String);
	FrameRendered(drawCount:Int);
}

class EventBus {
	final listeners:Array<(EditorEvent) -> Int>;
	public var eventCount:Int;

	public function new() {
		this.listeners = [];
		this.eventCount = 0;
	}

	public function subscribe(@:escaping listener:(EditorEvent) -> Int):Void
		listeners.push(listener);

	public function emit(event:EditorEvent):Int {
		eventCount++;
		var acc = eventCount;
		for (listener in listeners)
			acc = (acc + listener(event)) % 1000003;
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/core/StatusModel.hx"), """
package pragtical.core;

import std.text.StringBuilder;

class StatusSegment {
	public final key:String;
	public final text:String;
	public final priority:Int;

	public function new(key:String, text:String, priority:Int) {
		this.key = key;
		this.text = text;
		this.priority = priority;
	}
}

class StatusModel {
	final segments:Map<String, StatusSegment>;
	final keys:Array<String>;

	public function new() {
		this.segments = new Map<String, StatusSegment>();
		this.keys = [];
	}

	public function setSegment(key:String, text:String, priority:Int):Void {
		if (!segments.exists(key))
			keys.push(key);
		segments.set(key, new StatusSegment(key, text, priority));
	}

	public function formatLine():String {
		var sb = new StringBuilder();
		for (k in keys) {
			var seg = segments.get(k);
			if (seg != null) {
				sb.append(seg.text);
				sb.append(" | ");
			}
		}
		return sb.toString();
	}

	public function digest():Int
		return formatLine().byteLength() * 13 + keys.length;
}
""")

    write_text(os.path.join(src, "pragtical/core/PluginDescriptor.hx"), """
package pragtical.core;

class PluginDescriptor {
	public final id:String;
	public final title:String;
	public final version:String;
	public final priority:Int;

	public function new(id:String, title:String, version:String, priority:Int) {
		this.id = id;
		this.title = title;
		this.version = version;
		this.priority = priority;
	}

	public function key():String
		return id + "@" + version;
}
""")

    write_text(os.path.join(src, "pragtical/core/PluginContext.hx"), """
package pragtical.core;

import pragtical.core.Command.CommandResult;
import pragtical.core.EventBus.EditorEvent;

class PluginContext {
	public final core:EditorCore;
	public final descriptor:PluginDescriptor;

	public function new(core:EditorCore, descriptor:PluginDescriptor) {
		this.core = core;
		this.descriptor = descriptor;
	}

	public function registerCommand(suffix:String, @:escaping handler:(Document) -> CommandResult):Void
		core.commands.register(descriptor.id + ":" + suffix, descriptor.title, handler);

	public function bindKey(chord:String, suffix:String):Void
		core.keymap.bind(chord, descriptor.id + ":" + suffix);

	public function publishStatus(text:String):Void
		core.status.setSegment(descriptor.id, text, descriptor.priority);

	public function notify(event:EditorEvent):Int
		return core.events.emit(event);
}
""")

    write_text(os.path.join(src, "pragtical/core/Plugin.hx"), """
package pragtical.core;

interface Plugin {
	function descriptor():PluginDescriptor;
	function activate(ctx:PluginContext):Void;
	function deactivate(ctx:PluginContext):Void;
	function onDocumentChanged(doc:Document):Int;
	function renderSummary(doc:Document):String;
}
""")

    write_text(os.path.join(src, "pragtical/core/EditorCore.hx"), """
package pragtical.core;

import pragtical.core.EventBus.EditorEvent;

class EditorCore {
	public final config:Config;
	public final theme:Theme;
	public final workspace:Workspace;
	public final index:ProjectIndex;
	public final search:SearchEngine;
	public final diagnostics:DiagnosticsStore;
	public final completions:CompletionStore;
	public final highlighter:Highlighter;
	public final commands:CommandRegistry;
	public final keymap:Keymap;
	public final events:EventBus;
	public final status:StatusModel;
	public final documents:Array<Document>;
	public final plugins:Array<Plugin>;
	var nextDocId:Int;

	public function new(workspaceRoot:String) {
		this.config = new Config();
		this.theme = new Theme("pragtical-dark");
		this.workspace = new Workspace(workspaceRoot);
		this.index = new ProjectIndex();
		this.search = new SearchEngine();
		this.diagnostics = new DiagnosticsStore();
		this.completions = new CompletionStore();
		this.highlighter = new Highlighter();
		this.commands = new CommandRegistry();
		this.keymap = new Keymap();
		this.events = new EventBus();
		this.status = new StatusModel();
		this.documents = [];
		this.plugins = [];
		this.nextDocId = 1;
	}

	public function openDocument(path:String, languageId:String, text:String):Document {
		var doc = new Document(nextDocId++, path, languageId, text);
		documents.push(doc);
		workspace.addFile(path, text.byteLength(), languageId);
		index.indexDocument(doc);
		highlighter.highlightDocument(doc);
		events.emit(DocumentOpened(doc.id));
		return doc;
	}

	public function activeDocument():Null<Document>
		return documents.length > 0 ? documents[0] : null;

	public function registerPlugin(plugin:Plugin):Int {
		plugins.push(plugin);
		var ctx = new PluginContext(this, plugin.descriptor());
		plugin.activate(ctx);
		return events.emit(PluginLoaded(plugin.descriptor().id));
	}

	public function editDocument(doc:Document, offset:Int, removed:Int, inserted:String):Int {
		var bytes = doc.applyEdit(offset, removed, inserted);
		highlighter.invalidate(doc.id);
		var hlScore = highlighter.highlightDocument(doc);
		var acc = (bytes + hlScore) % 1000003;
		for (plugin in plugins)
			acc = (acc + plugin.onDocumentChanged(doc)) % 1000003;
		acc = (acc + events.emit(DocumentEdited(doc.id, doc.revision))) % 1000003;
		return acc;
	}

	public function digest():Int {
		var acc = (config.digest() + theme.digest() + workspace.digest() + index.count() * 11) % 1000003;
		acc = (acc + search.digest() + diagnostics.totalWeight() + completions.digest() + status.digest()) % 1000003;
		acc = (acc + commands.count() * 7 + keymap.bindingCount() * 5 + highlighter.grammarCount() * 3) % 1000003;
		for (doc in documents)
			acc = (acc * 13 + doc.digest()) % 1000003;
		return acc;
	}
}
""")

    # --- pragtical.syntax (25 modules) ---
    for idx, (lang_name, ext, keywords) in enumerate(SYNTAX_LANGS):
        cls = f"Lang{idx:02d}{lang_name}"
        kw_inits = "\n".join(f'\t\tkeywords.set("{kw}", Keyword);' for kw in keywords)
        write_text(os.path.join(src, f"pragtical/syntax/{cls}.hx"), f"""
package pragtical.syntax;

import pragtical.core.Document;
import pragtical.core.SyntaxGrammar;
import pragtical.core.SyntaxToken.TokenKind;
import pragtical.core.SyntaxToken.TokenLine;
import pragtical.core.Tokenizer;

class {cls} implements SyntaxGrammar {{
	final keywords:Map<String, TokenKind>;
	final builtins:Map<String, TokenKind>;
	final priority:Int;

	public function new() {{
		this.keywords = new Map<String, TokenKind>();
		this.builtins = new Map<String, TokenKind>();
		this.priority = {idx + 1};
{kw_inits}
		builtins.set("Int", TypeName);
		builtins.set("Float", TypeName);
		builtins.set("String", TypeName);
		builtins.set("Bool", TypeName);
		builtins.set("Array", TypeName);
		builtins.set("Map", TypeName);
		builtins.set("Document", TypeName);
		builtins.set("EditorCore", TypeName);
	}}

	public function languageId():String
		return "{lang_name.lower()}";

	public function fileExtension():String
		return "{ext}";

	public function classifyWord(word:String):TokenKind {{
		var kw = keywords.get(word);
		if (kw != null)
			return kw;
		var builtin = builtins.get(word);
		if (builtin != null)
			return builtin;
		if (word.startsWith("@"))
			return Preprocessor;
		if (word.contains("("))
			return FunctionName;
		if (word == "+" || word == "-" || word == "=" || word == "==" || word == "->")
			return Operator;
		return Normal;
	}}

	public function tokenizeLine(lineNumber:Int, line:String, startState:Int):TokenLine {{
		return Tokenizer.scanWords(this, lineNumber, line, startState);
	}}

	public function foldDelta(line:String):Int {{
		var delta = 0;
		if (line.contains("{{"))
			delta += 1;
		if (line.contains("}}"))
			delta -= 1;
		return delta;
	}}

	public function scoreDocument(doc:Document):Int {{
		var acc = priority * 17 + doc.lineCount();
		var state = 0;
		for (i in 0...doc.lineCount()) {{
			var tl = tokenizeLine(i, doc.lineAt(i), state);
			state = tl.endState;
			acc = (acc * 13 + tl.score()) % 1000003;
		}}
		return acc;
	}}

	public function indentAfter(line:String, tabSize:Int):Int {{
		var trimmed = line.trim();
		if (trimmed.isEmpty())
			return 0;
		var delta = foldDelta(trimmed);
		if (delta > 0)
			return tabSize;
		if (delta < 0)
			return -tabSize;
		return trimmed.endsWith(":") ? tabSize : 0;
	}}

	public function extractIdentifiers(doc:Document):Array<String> {{
		var found:Array<String> = [];
		for (i in 0...doc.lineCount()) {{
			var words = doc.lineAt(i).trim().split(" ");
			for (w in words) {{
				if (w.byteLength() >= 3 && classifyWord(w) == Normal) {{
					found.push(w);
					if (found.length >= 24)
						return found;
				}}
			}}
		}}
		return found;
	}}

	public function matchExtension(path:String):Bool {{
		if (path.endsWith("{ext}"))
			return true;
		return path.contains("{lang_name.lower()}");
	}}

	public function keywordSummary():Int {{
		var count = 0;
		for (k in keywords.keys())
			count += k.byteLength();
		for (b in builtins.keys())
			count += b.byteLength();
		return (count * priority) % 1000003;
	}}
}}
""")

    # --- pragtical.ui (6 base modules + 24 view modules = 30 modules) ---
    write_text(os.path.join(src, "pragtical/ui/Rect.hx"), """
package pragtical.ui;

class Rect {
	public final x:Int;
	public final y:Int;
	public final w:Int;
	public final h:Int;

	public function new(x:Int, y:Int, w:Int, h:Int) {
		this.x = x;
		this.y = y;
		this.w = w < 0 ? 0 : w;
		this.h = h < 0 ? 0 : h;
	}

	public function inset(pad:Int):Rect
		return new Rect(x + pad, y + pad, w - pad * 2, h - pad * 2);

	public function splitHorizontal(ratioPct:Int):Array<Rect> {
		var leftW = Math.trunc((w * ratioPct) / 100);
		return [new Rect(x, y, leftW, h), new Rect(x + leftW, y, w - leftW, h)];
	}

	public function splitVertical(ratioPct:Int):Array<Rect> {
		var topH = Math.trunc((h * ratioPct) / 100);
		return [new Rect(x, y, w, topH), new Rect(x, y + topH, w, h - topH)];
	}

	public function contains(px:Int, py:Int):Bool
		return px >= x && py >= y && px < x + w && py < y + h;

	public function area():Int
		return w * h;
}
""")

    write_text(os.path.join(src, "pragtical/ui/Color.hx"), """
package pragtical.ui;

class Color {
	public final rgba:Int;

	public function new(rgba:Int) {
		this.rgba = rgba;
	}

	public static function fromRgb(r:Int, g:Int, b:Int):Color
		return new Color(((r & 0xff) << 24) | ((g & 0xff) << 16) | ((b & 0xff) << 8) | 0xff);

	public function withAlpha(a:Int):Color
		return new Color((rgba & 0xffffff00) | (a & 0xff));

	public function luma():Int {
		var r = (rgba >> 24) & 0xff;
		var g = (rgba >> 16) & 0xff;
		var b = (rgba >> 8) & 0xff;
		return Math.trunc((r * 299 + g * 587 + b * 114) / 1000);
	}
}
""")

    write_text(os.path.join(src, "pragtical/ui/DrawList.hx"), """
package pragtical.ui;

enum DrawCmd {
	FillRect(rect:Rect, color:Color);
	DrawText(x:Int, y:Int, text:String, color:Color);
	SetClip(rect:Rect);
	DrawBorder(rect:Rect, thickness:Int, color:Color);
}

class DrawList {
	public final commands:Array<DrawCmd>;

	public function new() {
		this.commands = [];
	}

	public function rect(bounds:Rect, color:Color):Void
		commands.push(FillRect(bounds, color));

	public function text(x:Int, y:Int, value:String, color:Color):Void
		commands.push(DrawText(x, y, value, color));

	public function clip(bounds:Rect):Void
		commands.push(SetClip(bounds));

	public function border(bounds:Rect, thickness:Int, color:Color):Void
		commands.push(DrawBorder(bounds, thickness, color));

	public function count():Int
		return commands.length;

	public function checksum():Int {
		var acc = commands.length * 19;
		for (cmd in commands) {
			var piece = switch cmd {
				case FillRect(r, c): r.area() + c.luma();
				case DrawText(x, y, t, c): x + y + t.byteLength() * 7 + c.luma();
				case SetClip(r): r.w + r.h;
				case DrawBorder(r, th, c): r.w + th * 11 + c.luma();
			};
			acc = (acc * 31 + piece) % 1000003;
		}
		return acc;
	}
}
""")

    write_text(os.path.join(src, "pragtical/ui/View.hx"), """
package pragtical.ui;

import pragtical.core.EditorCore;

interface View {
	function viewId():String;
	function layout(bounds:Rect):Void;
	function update(core:EditorCore, dtMs:Int):Int;
	function render(core:EditorCore, out:DrawList):Int;
	function onMouse(px:Int, py:Int, button:Int):Bool;
}
""")

    write_text(os.path.join(src, "pragtical/ui/DocView.hx"), """
package pragtical.ui;

import pragtical.core.Document;
import pragtical.core.EditorCore;

class DocView implements View {
	public var bounds:Rect;
	public var scrollY:Int;
	public var scrollX:Int;
	public var activeDoc:Null<Document>;

	public function new(?doc:Document) {
		this.bounds = new Rect(0, 0, 1280, 720);
		this.scrollY = 0;
		this.scrollX = 0;
		this.activeDoc = doc;
	}

	public function viewId():String
		return "doc-view";

	public function layout(next:Rect):Void
		this.bounds = next;

	public function update(core:EditorCore, dtMs:Int):Int {
		if (activeDoc == null)
			activeDoc = core.activeDocument();
		var doc = activeDoc;
		if (doc == null)
			return dtMs;
		return (doc.digest() + scrollY + dtMs) % 1000003;
	}

	public function render(core:EditorCore, out:DrawList):Int {
		out.clip(bounds);
		out.rect(bounds, new Color(core.theme.background));
		var doc = activeDoc ?? core.activeDocument();
		if (doc == null)
			return out.count();
		var fg = new Color(core.theme.foreground);
		var lineHeight = core.config.fontSize + 4;
		var visible = doc.lineCount() < 24 ? doc.lineCount() : 24;
		for (i in 0...visible)
			out.text(bounds.x + 48, bounds.y + i * lineHeight, doc.lineAt(i), fg);
		return out.count();
	}

	public function onMouse(px:Int, py:Int, button:Int):Bool {
		if (!bounds.contains(px, py))
			return false;
		scrollY = (scrollY + button * 16) % 4096;
		return true;
	}
}
""")

    write_text(os.path.join(src, "pragtical/ui/RootView.hx"), """
package pragtical.ui;

import pragtical.core.EditorCore;
import pragtical.core.EventBus.EditorEvent;

class RootView {
	public final children:Array<View>;
	public var bounds:Rect;
	public var frameCount:Int;

	public function new(width:Int, height:Int) {
		this.children = [];
		this.bounds = new Rect(0, 0, width, height);
		this.frameCount = 0;
	}

	public function addView(view:View):Void
		children.push(view);

	public function relayout():Void {
		var split = bounds.splitHorizontal(22);
		var left = split[0];
		var right = split[1].splitVertical(78);
		for (i in 0...children.length) {
			var target = i % 3 == 0 ? left : (i % 3 == 1 ? right[0] : right[1]);
			children[i].layout(target.inset(2));
		}
	}

	public function renderFrame(core:EditorCore, dtMs:Int):Int {
		frameCount++;
		relayout();
		var list = new DrawList();
		var acc = frameCount;
		for (child in children) {
			acc = (acc + child.update(core, dtMs)) % 1000003;
			acc = (acc + child.render(core, list)) % 1000003;
		}
		core.events.emit(FrameRendered(list.count()));
		return (acc + list.checksum()) % 1000003;
	}

	public function dispatchMouse(px:Int, py:Int, button:Int):Int {
		var hits = 0;
		for (child in children)
			if (child.onMouse(px, py, button))
				hits++;
		return hits;
	}
}
""")

    for idx, (view_cls, tag) in enumerate(UI_VIEWS):
        write_text(os.path.join(src, f"pragtical/ui/{view_cls}.hx"), f"""
package pragtical.ui;

import pragtical.core.Document;
import pragtical.core.EditorCore;
import std.text.StringBuilder;

class {view_cls} implements View {{
	public var bounds:Rect;
	public var visible:Bool;
	public var scrollOffset:Int;
	public var selectedRow:Int;
	final badge:String;
	final cachedLabels:Array<String>;

	public function new() {{
		this.bounds = new Rect(0, 0, 320, 240);
		this.visible = true;
		this.scrollOffset = 0;
		this.selectedRow = 0;
		this.badge = "{tag}-{idx:02d}";
		this.cachedLabels = [];
	}}

	public function viewId():String
		return "{tag}";

	public function layout(next:Rect):Void
		this.bounds = next;

	public function update(core:EditorCore, dtMs:Int):Int {{
		var doc = core.activeDocument();
		var lines = doc != null ? doc.lineCount() : 0;
		var sb = new StringBuilder();
		sb.append(badge);
		sb.append(":");
		sb.append("" + lines);
		sb.append(":");
		sb.append("" + core.commands.count());
		var label = sb.toString();
		if (cachedLabels.length >= 8)
			cachedLabels.shift();
		cachedLabels.push(label);
		return (label.byteLength() * 13 + dtMs + selectedRow + core.config.tabSize) % 1000003;
	}}

	public function render(core:EditorCore, out:DrawList):Int {{
		if (!visible)
			return out.count();
		var inner = bounds.inset(4);
		out.clip(inner);
		out.rect(inner, new Color(core.theme.background));
		out.border(inner, 1, new Color(core.theme.gutter));
		var fg = new Color(core.theme.foreground);
		var accent = new Color(core.theme.accent);
		out.text(inner.x + 6, inner.y + 4, badge, accent);
		var doc = core.activeDocument();
		var rows = doc != null ? (doc.lineCount() < 6 ? doc.lineCount() : 6) : 0;
		for (r in 0...rows) {{
			var text = doc != null ? doc.lineAt(r) : "";
			out.text(inner.x + 6, inner.y + 24 + r * 18, text, r == selectedRow ? accent : fg);
		}}
		return out.count();
	}}

	public function onMouse(px:Int, py:Int, button:Int):Bool {{
		if (!visible || !bounds.contains(px, py))
			return false;
		selectedRow = (selectedRow + button + 1) % 6;
		scrollOffset = (scrollOffset + 8) % 512;
		return true;
	}}

	public function formatStatus(doc:Document):String {{
		return badge + ":" + doc.path + ":" + doc.revision + ":" + selectedRow;
	}}

	public function scrollBy(deltaRows:Int, doc:Document):Int {{
		var maxScroll = doc.lineCount() * 18;
		scrollOffset += deltaRows * 18;
		if (scrollOffset < 0)
			scrollOffset = 0;
		if (scrollOffset > maxScroll)
			scrollOffset = maxScroll;
		return scrollOffset;
	}}

	public function selectNext(maxRows:Int):Int {{
		if (maxRows <= 0)
			return 0;
		selectedRow = (selectedRow + 1) % maxRows;
		return selectedRow;
	}}

	public function selectPrevious(maxRows:Int):Int {{
		if (maxRows <= 0)
			return 0;
		selectedRow = selectedRow > 0 ? selectedRow - 1 : maxRows - 1;
		return selectedRow;
	}}

	public function hitTestRow(py:Int, rowHeight:Int):Int {{
		if (py < bounds.y || rowHeight <= 0)
			return -1;
		var rel = py - bounds.y + scrollOffset;
		return Math.trunc(rel / rowHeight);
	}}

	public function renderOverlay(core:EditorCore, out:DrawList, title:String):Int {{
		if (!visible || bounds.w < 40 || bounds.h < 24)
			return out.count();
		var header = new Rect(bounds.x, bounds.y, bounds.w, 22);
		out.rect(header, new Color(core.theme.selection));
		out.text(header.x + 6, header.y + 4, title + " (" + badge + ")", new Color(core.theme.foreground));
		var footer = new Rect(bounds.x, bounds.y + bounds.h - 20, bounds.w, 20);
		out.rect(footer, new Color(core.theme.gutter));
		return out.count();
	}}
}}
""")

    # --- pragtical.plugins (30 plugins x 4 modules = 120 modules) ---
    for p_idx, (pkg_name, title, slug) in enumerate(PLUGIN_SPECS):
        pkg_dir = os.path.join(src, "pragtical", "plugins", pkg_name)
        pkg_decl = f"pragtical.plugins.{pkg_name}"

        # 1. State module
        write_text(os.path.join(pkg_dir, f"{title}State.hx"), f"""
package {pkg_decl};

import pragtical.core.Document;
import std.text.StringBuilder;

enum {title}Mode {{
	Idle;
	Scanning(depth:Int);
	Active(tag:String, count:Int);
}}

class {title}State {{
	public var enabled:Bool;
	public var mode:{title}Mode;
	public var invocations:Int;
	public var lastScore:Int;
	public final history:Array<Int>;
	public final cache:Map<String, Int>;

	public function new() {{
		this.enabled = true;
		this.mode = Idle;
		this.invocations = 0;
		this.lastScore = {p_idx * 17 + 3};
		this.history = [];
		this.cache = new Map<String, Int>();
	}}

	public function record(doc:Document, score:Int):Int {{
		invocations++;
		lastScore = score;
		history.push(score);
		if (history.length > 16)
			history.shift();
		cache.set(doc.path, score);
		mode = Active(doc.path, invocations);
		return score;
	}}

	public function modeScore():Int {{
		return switch mode {{
			case Idle: 1;
			case Scanning(depth): depth * 7 + 2;
			case Active(tag, count): tag.byteLength() + count * 11;
		}};
	}}

	public function serialize():String {{
		var sb = new StringBuilder();
		sb.append("{slug}:");
		sb.append(enabled ? "1:" : "0:");
		sb.append("" + invocations);
		sb.append(":");
		sb.append("" + lastScore);
		return sb.toString();
	}}

	public function restore(payload:String):Void {{
		if (payload.startsWith("{slug}:"))
			enabled = true;
	}}

	public function digest():Int {{
		var acc = (invocations * 23 + lastScore * 13 + modeScore()) % 1000003;
		for (v in history)
			acc = (acc * 7 + v) % 1000003;
		return acc;
	}}

	public function averageScore():Int {{
		if (history.length == 0)
			return lastScore;
		var sum = 0;
		for (v in history)
			sum += v;
		return Math.trunc(sum / history.length);
	}}

	public function cachedFor(path:String):Int {{
		var value = cache.get(path);
		return value != null ? value : -1;
	}}

	public function pruneCache(maxEntries:Int):Int {{
		var keys:Array<String> = [];
		for (k in cache.keys())
			keys.push(k);
		var removed = 0;
		while (keys.length - removed > maxEntries) {{
			var key = keys[removed];
			cache.remove(key);
			removed++;
		}}
		return removed;
	}}

	public function reset(doc:Document):Int {{
		invocations = 0;
		lastScore = {p_idx * 17 + 3};
		history.truncate(0);
		mode = Idle;
		cache.remove(doc.path);
		return doc.revision;
	}}
}}
""")

        # 2. Actions module (p15_tasks/TasksActions.hx is the leaf body edit target!)
        write_text(os.path.join(pkg_dir, f"{title}Actions.hx"), f"""
package {pkg_decl};

import pragtical.core.Command.CommandResult;
import pragtical.core.DiagnosticsStore.DiagSeverity;
import pragtical.core.DiagnosticsStore.EditorDiag;
import pragtical.core.Document;
import pragtical.core.EditorCore;
import pragtical.core.Position;
import std.text.StringBuilder;

class {title}Actions {{
	final core:EditorCore;
	final state:{title}State;

	public function new(core:EditorCore, state:{title}State) {{
		this.core = core;
		this.state = state;
	}}

	public function analyzeDocument(doc:Document):Int {{
		var scoreBias = {p_idx};
		var acc = (doc.digest() + scoreBias * 31) % 1000003;
		var hits = core.search.search([doc], "function");
		for (hit in hits)
			acc = (acc * 13 + hit.line + hit.score) % 1000003;
		var lineZero = doc.lineAt(0);
		if (lineZero.byteLength() > 0) {{
			core.completions.add("{slug}_" + doc.id, lineZero, (acc % 50) + 1);
		}}
		if (doc.revision % 3 == 0) {{
			core.diagnostics.add(new EditorDiag(doc.id, 0, Info, "P{p_idx:02d}", "{slug} checked"));
		}}
		return state.record(doc, acc);
	}}

	public function runPrimary(doc:Document):CommandResult {{
		if (!state.enabled)
			return Skipped("{slug} disabled");
		var base = analyzeDocument(doc);
		var snippet = buildAnnotation(doc, base);
		var updated = doc.applyEdit(base % 5, 0, snippet);
		var pos = new Position(doc.lineCount() - 1, snippet.byteLength());
		doc.selection.addCursor(pos);
		doc.selection.clearSecondary();
		return Executed((base + updated + pos.hash()) % 1000003);
	}}

	public function runSecondary(doc:Document):CommandResult {{
		var total = 0;
		for (i in 0...doc.lineCount()) {{
			var text = doc.lineAt(i);
			if (text.contains("class") || text.contains("return"))
				total += text.byteLength() + i;
		}}
		state.mode = Scanning(total % 16);
		return Executed(state.record(doc, total + state.modeScore()));
	}}

	public function buildAnnotation(doc:Document, seed:Int):String {{
		var sb = new StringBuilder();
		sb.append(" /* ");
		sb.append("{slug}:");
		sb.append("" + (seed % 997));
		sb.append(":r");
		sb.append("" + doc.revision);
		sb.append(" */");
		return sb.toString();
	}}

	public function validateLines(doc:Document, maxLineLen:Int):Array<EditorDiag> {{
		var found:Array<EditorDiag> = [];
		for (i in 0...doc.lineCount()) {{
			var text = doc.lineAt(i);
			if (text.byteLength() > maxLineLen) {{
				found.push(new EditorDiag(doc.id, i, Warning, "P{p_idx:02d}L", "{slug}: line exceeds limit"));
			}} else if (text.contains("TODO")) {{
				found.push(new EditorDiag(doc.id, i, Hint, "P{p_idx:02d}T", "{slug}: todo marker"));
			}}
		}}
		return found;
	}}

	public function computeMetrics(doc:Document):Map<String, Int> {{
		var out = new Map<String, Int>();
		var nonEmpty = 0;
		var bytes = 0;
		for (i in 0...doc.lineCount()) {{
			var line = doc.lineAt(i).trim();
			if (!line.isEmpty())
				nonEmpty++;
			bytes += line.byteLength();
		}}
		out.set("lines", doc.lineCount());
		out.set("nonEmpty", nonEmpty);
		out.set("bytes", bytes);
		out.set("revision", doc.revision);
		out.set("avg", state.averageScore());
		return out;
	}}

	public function formatReport(doc:Document):String {{
		var metrics = computeMetrics(doc);
		var sb = new StringBuilder();
		sb.append("{title}[");
		sb.append(doc.path);
		sb.append("] lines=");
		sb.append("" + (metrics.get("lines") ?? 0));
		sb.append(" nonEmpty=");
		sb.append("" + (metrics.get("nonEmpty") ?? 0));
		sb.append(" bytes=");
		sb.append("" + (metrics.get("bytes") ?? 0));
		sb.append(" score=");
		sb.append("" + state.lastScore);
		return sb.toString();
	}}

	public function batchTransform(docs:Array<Document>, marker:String):Int {{
		var total = 0;
		for (doc in docs) {{
			var matchLine = doc.findLiteral(marker);
			var base = matchLine >= 0 ? matchLine * 19 + doc.revision : doc.lineCount();
			var avg = state.averageScore();
			var weighted = (base * 7 + avg + {p_idx + 1}) % 1000003;
			total = (total + state.record(doc, weighted)) % 1000003;
		}}
		return total;
	}}

	public function summarizeSymbols(doc:Document):String {{
		var sb = new StringBuilder();
		sb.append("{slug}:");
		var matches = core.index.lookup("App");
		sb.append("" + matches.length);
		sb.append(":");
		sb.append(doc.getMeta("{slug}", "none"));
		doc.setMeta("{slug}", "r" + doc.revision);
		return sb.toString();
	}}
}}
""")

        # 3. Panel module
        write_text(os.path.join(pkg_dir, f"{title}Panel.hx"), f"""
package {pkg_decl};

import pragtical.core.Document;
import pragtical.core.EditorCore;
import pragtical.ui.Color;
import pragtical.ui.DrawList;
import pragtical.ui.Rect;
import pragtical.ui.View;

class {title}Panel implements View {{
	final state:{title}State;
	public var bounds:Rect;
	public var expanded:Bool;

	public function new(state:{title}State) {{
		this.state = state;
		this.bounds = new Rect(0, 0, 260, 180);
		this.expanded = true;
	}}

	public function viewId():String
		return "plugin-panel-{slug}";

	public function layout(next:Rect):Void
		this.bounds = next;

	public function update(core:EditorCore, dtMs:Int):Int {{
		var doc = core.activeDocument();
		var docPart = doc != null ? doc.revision * 7 : 0;
		return (state.digest() + docPart + dtMs) % 1000003;
	}}

	public function render(core:EditorCore, out:DrawList):Int {{
		if (!expanded)
			return out.count();
		var inner = bounds.inset(3);
		out.clip(inner);
		out.rect(inner, new Color(core.theme.background));
		out.border(inner, 1, new Color(core.theme.accent));
		out.text(inner.x + 4, inner.y + 4, state.serialize(), new Color(core.theme.foreground));
		var doc = core.activeDocument();
		if (doc != null)
			out.text(inner.x + 4, inner.y + 22, formatHeader(doc), new Color(core.theme.accent));
		return out.count();
	}}

	public function onMouse(px:Int, py:Int, button:Int):Bool {{
		if (!bounds.contains(px, py))
			return false;
		if (button == 2)
			expanded = !expanded;
		return true;
	}}

	public function formatHeader(doc:Document):String
		return "{title}[" + doc.path + "]#" + state.invocations;

	public function renderMetricsRow(core:EditorCore, out:DrawList, y:Int, label:String, value:Int):Int {{
		var rowRect = new Rect(bounds.x + 4, y, bounds.w - 8, 18);
		out.rect(rowRect, new Color(core.theme.selection));
		out.text(rowRect.x + 4, rowRect.y + 2, label + ": " + value, new Color(core.theme.foreground));
		return out.count();
	}}

	public function renderHistorySparkline(core:EditorCore, out:DrawList):Int {{
		if (!expanded || state.history.length == 0)
			return out.count();
		var accent = new Color(core.theme.accent);
		var baseX = bounds.x + 8;
		var baseY = bounds.y + bounds.h - 28;
		for (i in 0...state.history.length) {{
			var h = (state.history[i] % 18) + 2;
			out.rect(new Rect(baseX + i * 10, baseY + (20 - h), 6, h), accent);
		}}
		return out.count();
	}}

	public function preferredHeight():Int
		return expanded ? (140 + state.history.length * 4) : 26;
}}
""")

        # 4. Plugin module
        write_text(os.path.join(pkg_dir, f"{title}Plugin.hx"), f"""
package {pkg_decl};

import pragtical.core.Document;
import pragtical.core.EditorCore;
import pragtical.core.EventBus.EditorEvent;
import pragtical.core.Plugin;
import pragtical.core.PluginContext;
import pragtical.core.PluginDescriptor;

class {title}Plugin implements Plugin {{
	final desc:PluginDescriptor;
	public final state:{title}State;
	public final actions:{title}Actions;
	public final panel:{title}Panel;

	public function new(core:EditorCore) {{
		this.desc = new PluginDescriptor("{slug}", "{title}", "1.0.{p_idx}", {p_idx + 1});
		this.state = new {title}State();
		this.actions = new {title}Actions(core, state);
		this.panel = new {title}Panel(state);
	}}

	public function descriptor():PluginDescriptor
		return desc;

	public function activate(ctx:PluginContext):Void {{
		ctx.registerCommand("run", doc -> actions.runPrimary(doc));
		ctx.registerCommand("scan", doc -> actions.runSecondary(doc));
		ctx.bindKey("ctrl+alt+p{p_idx:02d}", "run");
		ctx.publishStatus("{slug}:ready");
		ctx.core.events.subscribe(event -> handleEvent(event));
	}}

	public function deactivate(ctx:PluginContext):Void {{
		state.enabled = false;
		ctx.core.commands.unregister(desc.id + ":run");
		ctx.core.commands.unregister(desc.id + ":scan");
	}}

	function handleEvent(event:EditorEvent):Int {{
		return switch event {{
			case DocumentOpened(docId): docId + {p_idx + 1};
			case DocumentEdited(docId, rev): (docId * 3 + rev) % 997;
			case CommandInvoked(name, result): name.byteLength() + result;
			case PluginLoaded(id): id.byteLength();
			case FrameRendered(drawCount): drawCount % 97;
		}};
	}}

	public function onDocumentChanged(doc:Document):Int {{
		return actions.analyzeDocument(doc);
	}}

	public function renderSummary(doc:Document):String {{
		return panel.formatHeader(doc) + "=" + state.lastScore;
	}}

	public function runDiagnostics(doc:Document, core:EditorCore):Int {{
		var diags = actions.validateLines(doc, core.config.lineLimit);
		var count = 0;
		for (d in diags) {{
			core.diagnostics.add(d);
			count += d.weight();
		}}
		return count;
	}}

	public function snapshotStatus(doc:Document):String {{
		return actions.formatReport(doc) + " | " + state.serialize();
	}}

	public function healthScore(doc:Document):Int {{
		var cached = state.cachedFor(doc.path);
		var base = cached >= 0 ? cached : state.lastScore;
		var symLen = actions.summarizeSymbols(doc).byteLength();
		return (base + panel.preferredHeight() + desc.priority * 11 + symLen) % 1000003;
	}}

	public function runBatch(docs:Array<Document>):Int {{
		return actions.batchTransform(docs, "function");
	}}
}}
""")

    # --- pragtical.app.Main (1 module) ---
    syntax_imports = "\n".join(
        f"import pragtical.syntax.Lang{idx:02d}{name};"
        for idx, (name, _, _) in enumerate(SYNTAX_LANGS)
    )
    ui_imports = "\n".join(f"import pragtical.ui.{cls};" for cls, _ in UI_VIEWS)
    plugin_imports = "\n".join(
        f"import pragtical.plugins.{pkg}.{title}Plugin;"
        for pkg, title, _ in PLUGIN_SPECS
    )
    register_grammars = "\n".join(
        f"\t\tvar gr{idx:02d} = new Lang{idx:02d}{name}();\n"
        f"\t\tcore.highlighter.registerGrammar(gr{idx:02d});"
        for idx, (name, _, _) in enumerate(SYNTAX_LANGS)
    )
    score_grammars = "\n".join(
        f"\t\tacc = (acc + gr{idx:02d}.scoreDocument(doc0) + gr{idx:02d}.indentAfter(doc0.lineAt(0), 2) + gr{idx:02d}.extractIdentifiers(doc0).length + gr{idx:02d}.keywordSummary()) % 1000003;"
        for idx, _ in enumerate(SYNTAX_LANGS)
    )
    register_views = "\n".join(
        f"\t\tvar vw{idx:02d} = new {cls}();\n\t\troot.addView(vw{idx:02d});\n"
        f"\t\tvw{idx:02d}.selectNext(6);\n\t\tvw{idx:02d}.scrollBy(1, doc0);"
        for idx, (cls, _) in enumerate(UI_VIEWS)
    )
    register_plugins = "\n".join(
        f"\t\tvar pl{i:02d} = new {title}Plugin(core);\n\t\tcore.registerPlugin(pl{i:02d});\n\t\troot.addView(pl{i:02d}.panel);"
        for i, (_, title, _) in enumerate(PLUGIN_SPECS)
    )
    run_commands = "\n".join(
        f'\t\tacc = (acc + core.commands.execute("{slug}:run", doc0)) % 1000003;\n'
        f'\t\tacc = (acc + core.commands.execute("{slug}:scan", doc1)) % 1000003;\n'
        f'\t\tacc = (acc + pl{i:02d}.runDiagnostics(doc0, core) + pl{i:02d}.healthScore(doc0) + pl{i:02d}.runBatch(core.documents) + pl{i:02d}.snapshotStatus(doc0).byteLength()) % 1000003;'
        for i, (_, _, slug) in enumerate(PLUGIN_SPECS)
    )

    write_text(os.path.join(src, "pragtical/app/Main.hx"), f"""
package pragtical.app;

import pragtical.core.EditorCore;
import pragtical.ui.DocView;
import pragtical.ui.RootView;
{syntax_imports}
{ui_imports}
{plugin_imports}

class Main {{
	static function main():Void {{
		var core = new EditorCore("/workspace/pragtical");
		var root = new RootView(1440, 900);
{register_grammars}
		var doc0 = core.openDocument("src/Main.hx", "haxe",
			"class App {{\\n  public function run():Int {{\\n    // TODO: optimize\\n    return 42;\\n  }}\\n}}");
		var doc1 = core.openDocument("plugins/init.lua", "lua",
			"local core = require('core')\\nfunction init()\\n  return core\\nend");
		var doc2 = core.openDocument("native/render.c", "c",
			"int render_frame(int width, int height) {{\\n  return width * height;\\n}}");
		root.addView(new DocView(doc0));
{register_views}
{register_plugins}
		var acc = 0;
{score_grammars}
		acc = (acc + core.editDocument(doc0, 1, 0, " // edited")) % 1000003;
		acc = (acc + core.editDocument(doc1, 0, 0, " -- ok")) % 1000003;
		acc = (acc + core.editDocument(doc2, 2, 0, " /* ok */")) % 1000003;
{run_commands}
		acc = (acc + root.renderFrame(core, 16)) % 1000003;
		acc = (acc + root.dispatchMouse(120, 80, 1)) % 1000003;
		acc = (acc + core.digest()) % 1000003;
		println(acc);
	}}
}}
""")

    # Count modules and LOC
    sources = sorted(
        os.path.join(d, name)
        for d, _, names in os.walk(src)
        for name in names
        if name.endswith(".hx")
    )
    loc = 0
    for path in sources:
        with open(path, encoding="utf-8") as f:
            loc += sum(1 for _ in f)

    return {
        "name": "pragtical",
        "description": "Synthetic 201-module Pragtical editor (core + 25 grammars + 30 views + 30 plugins, strict null safety)",
        "project_dir": project_dir,
        "modules": len(sources),
        "loc": loc,
        "leaf_edit_file": os.path.join(src, "pragtical/plugins/p15_tasks/TasksActions.hx"),
        "leaf_anchor_template": "var scoreBias = {val};",
        "leaf_initial_val": "15",
        "signature_edit_file": os.path.join(src, "pragtical/core/Document.hx"),
        "signature_old": "public function applyEdit(offset:Int, removed:Int, inserted:String):Int {",
        "signature_new": "public function applyEdit(offset:Int, removed:Int, inserted:String, ?originTag:Int):Int {",
    }


def pragtical_request(workload, target, stdlib_dir):
    project_dir = workload["project_dir"]
    src = os.path.join(project_dir, "src")
    output = os.path.join(project_dir, "build", "host", "main.hl")
    os.makedirs(os.path.dirname(output), exist_ok=True)
    sources = sorted(
        os.path.join(d, name)
        for d, _, names in os.walk(src)
        for name in names
        if name.endswith(".hx")
    )
    sources_txt = output + ".sources.txt"
    with open(sources_txt, "w", encoding="utf-8") as f:
        for path in sources:
            f.write(path + "\n")
    args = [
        f"--target={target}",
        "--build-mode=development",
        f"--output={output}",
        "--entry=pragtical.app.Main",
        f"--inputs-output={output}.inputs.tsv",
        f"--source-package=pragtical={project_dir}",
        f"--root={src}",
        f"--sources-file={sources_txt}",
        f"--stdlib={stdlib_dir}",
        "--null-safety=strict:pragtical",
        "--verbosity=detailed",
        "--diagnostic-format=full",
        "--color=never",
        f"--diagnostic-directory={project_dir}",
    ]
    return args, output


# ======================================================================================
# Workload 2: Real packages/ui/examples/ui_showcase (copied to temp dir; repo untouched)
# ======================================================================================

def collect_hx_files(root_dir):
    out = []
    for directory, dirnames, filenames in os.walk(root_dir):
        dirnames[:] = sorted(
            d for d in dirnames
            if d not in ("build", "out", "tests", "examples", "bench", "tools", "native", "web", "docs")
            and not d.startswith(".")
        )
        for name in sorted(filenames):
            if name.endswith(".hx"):
                out.append(os.path.join(directory, name))
    return out


def prepare_ui_showcase_workload(project_dir):
    """Copies packages/ui/examples/ui_showcase to a temporary directory and collects its
    read-only dependency graph from packages/* without modifying any tracked file."""
    src_showcase = os.path.join(ROOT, "packages", "ui", "examples", "ui_showcase")
    shutil.rmtree(project_dir, ignore_errors=True)
    shutil.copytree(
        src_showcase,
        project_dir,
        ignore=shutil.ignore_patterns("build", ".haxeon", "native"),
    )

    # Resolve transitive path dependencies starting from packages/ui
    dep_order = []
    visited = set()

    def visit_pkg(pkg_dir):
        pkg_dir = os.path.realpath(pkg_dir)
        if pkg_dir in visited:
            return
        visited.add(pkg_dir)
        toml_path = os.path.join(pkg_dir, "haxeon.toml")
        with open(toml_path, "rb") as f:
            manifest = tomllib.load(f)
        for dep in manifest.get("dependencies", {}).values():
            if isinstance(dep, dict) and "path" in dep:
                visit_pkg(os.path.join(pkg_dir, dep["path"]))
        dep_order.append((pkg_dir, manifest))

    visit_pkg(os.path.join(ROOT, "packages", "ui"))

    showcase_sources = collect_hx_files(project_dir)
    dep_sources = []
    for pkg_dir, manifest in dep_order:
        pkg_name = manifest.get("package", {}).get("name") or manifest.get("name")
        if pkg_name == "haxeon-nativekit":
            continue
        roots = manifest.get("sourceRoots", ["src"])
        for rel in roots:
            r = os.path.normpath(os.path.join(pkg_dir, rel))
            if os.path.isdir(r):
                dep_sources.extend(collect_hx_files(r))

    all_sources = sorted(set(showcase_sources + dep_sources))
    loc = 0
    for path in all_sources:
        with open(path, encoding="utf-8") as f:
            loc += sum(1 for _ in f)

    return {
        "name": "ui-showcase",
        "description": f"Real packages/ui/examples/ui_showcase + {len(dep_order) - 1} first-party UI/platform packages",
        "project_dir": project_dir,
        "dep_order": dep_order,
        "modules": len(all_sources),
        "app_modules": len(showcase_sources),
        "dep_modules": len(dep_sources),
        "loc": loc,
        "leaf_edit_file": os.path.join(project_dir, "pages", "OverviewPage.hx"),
        "leaf_anchor_template": '"Frame metrics become available after the {val}."',
        "leaf_initial_val": "first presentation",
        "signature_edit_file": os.path.join(project_dir, "UiExplorer.hx"),
        "signature_old": "\tfunction keyed(key:String, view:View):Keyed",
        "signature_new": "\tfunction keyed(key:String, view:View, ?budgetTag:Int):Keyed",
    }


def ui_showcase_request(workload, target, stdlib_dir):
    project_dir = workload["project_dir"]
    output = os.path.join(project_dir, "build", "host", "main.hl")
    os.makedirs(os.path.dirname(output), exist_ok=True)

    with open(os.path.join(project_dir, "haxeon.toml"), "rb") as f:
        root_manifest = tomllib.load(f)

    args = [
        f"--target={target}",
        "--build-mode=development",
        f"--output={output}",
        "--entry=Main",
        f"--inputs-output={output}.inputs.tsv",
    ]

    # Source packages & friends
    root_pkg_name = root_manifest.get("package", {}).get("name") or root_manifest.get("name", "haxeon-ui-showcase")
    args.append(f"--source-package={root_pkg_name}={project_dir}")
    for friend in root_manifest.get("package", {}).get("friends", []):
        args.append(f"--package-friend={root_pkg_name}={friend}")

    all_sources = list(collect_hx_files(project_dir))
    roots = [project_dir]
    package_roots = []
    dependency_roots = []
    ffi_interfaces = []
    ffi_projections = []
    ffi_owners = []

    def add_ffi(pkg_name, pkg_dir, manifest):
        ffi = manifest.get("ffi", {})
        for entry in ffi.get("interfaces", []):
            if isinstance(entry, dict):
                platforms = entry.get("platforms")
                if platforms and "linux" not in platforms:
                    continue
                rel = entry["path"]
            else:
                rel = entry
            full = os.path.normpath(os.path.join(pkg_dir, rel))
            ffi_interfaces.append(full)
            ffi_owners.append(f"{pkg_name}={full}")
        for rel in ffi.get("projections", []):
            full = os.path.normpath(os.path.join(pkg_dir, rel))
            ffi_projections.append(full)
            ffi_owners.append(f"{pkg_name}={full}")

    add_ffi(root_pkg_name, project_dir, root_manifest)

    for pkg_dir, manifest in workload["dep_order"]:
        pkg_name = manifest.get("package", {}).get("name") or manifest.get("name")
        if pkg_name == "haxeon-nativekit":
            continue
        args.append(f"--source-package={pkg_name}={pkg_dir}")
        for friend in manifest.get("package", {}).get("friends", []):
            args.append(f"--package-friend={pkg_name}={friend}")
        root_pkg = manifest.get("rootPackage")
        src_roots = manifest.get("sourceRoots", ["src"])
        scope = manifest.get("scopeSourceRoots", True)
        for rel in src_roots:
            full_root = os.path.normpath(os.path.join(pkg_dir, rel))
            if not os.path.isdir(full_root):
                continue
            roots.append(full_root)
            dependency_roots.append(full_root)
            if root_pkg:
                package_roots.append(f"{root_pkg}={full_root}")
            elif scope:
                package_roots.append(f"{pkg_name}={full_root}")
            all_sources.extend(collect_hx_files(full_root))
        add_ffi(pkg_name, pkg_dir, manifest)

    for r in roots:
        args.append(f"--root={r}")
    for pr in package_roots:
        args.append(f"--package-root={pr}")
    for dr in dependency_roots:
        args.append(f"--dependency-root={dr}")
    for fp in ffi_projections:
        args.append(f"--ffi-projection={fp}")
    for fi in ffi_interfaces:
        args.append(f"--ffi-interface={fi}")
    for fo in ffi_owners:
        args.append(f"--ffi-owner={fo}")

    sources_txt = output + ".sources.txt"
    with open(sources_txt, "w", encoding="utf-8") as f:
        for path in sorted(set(all_sources)):
            f.write(path + "\n")
    args.extend([
        f"--sources-file={sources_txt}",
        f"--stdlib={stdlib_dir}",
        "--verbosity=detailed",
        "--diagnostic-format=full",
        "--color=never",
        f"--diagnostic-directory={project_dir}",
    ])
    return args, output


# ======================================================================================
# Source editing helpers
# ======================================================================================

def replace_exact(path, old, new):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"Expected anchor {old!r} exactly once in {path}, found {count}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(old, new, 1))


def leaf_text(workload, value):
    return workload["leaf_anchor_template"].format(val=value)


def make_leaf_val(workload, step):
    if workload["name"] == "pragtical":
        return str(1000 + step)
    return f"budget edit {step}"


# ======================================================================================
# Measurement runners
# ======================================================================================

def measure_hl_worker(server_cmd, workload, make_request, stdlib_dir, workers, repeats, pause_seconds, logs_dir, hl_bin):
    """Runs timed + idle + post-idle + signature + heap-census HL sessions for one worker count."""
    # Fresh copy of editable files so every worker count sees identical initial sources
    project_dir = workload["project_dir"]
    leaf_file = workload["leaf_edit_file"]
    sig_file = workload["signature_edit_file"]
    with open(leaf_file, encoding="utf-8") as f:
        orig_leaf = f.read()
    with open(sig_file, encoding="utf-8") as f:
        orig_sig = f.read()

    def restore_sources():
        with open(leaf_file, "w", encoding="utf-8") as f:
            f.write(orig_leaf)
        with open(sig_file, "w", encoding="utf-8") as f:
            f.write(orig_sig)

    args, output_hl = make_request(workload, "hl", stdlib_dir)

    # --- Session 1: Timed latency, RSS, idle pause, post-idle edit, determinism hashes ---
    restore_sources()
    shutil.rmtree(os.path.join(project_dir, "build"), ignore_errors=True)
    os.makedirs(os.path.dirname(output_hl), exist_ok=True)
    args, output_hl = make_request(workload, "hl", stdlib_dir)

    timed_log = os.path.join(logs_dir, f"{workload['name']}-hl-w{workers}-timed.log")
    session = CompileServer(server_cmd, project_dir, args, timed_log, workers, pause_seconds, census=False)
    try:
        cold = session.compile(f"{workload['name']} hl w={workers} cold")
        cold_sha = sha256_file(output_hl)

        # Verify generated pragtical binary executes cleanly on HL VM across every worker count
        runtime_checksum = None
        if workload["name"] == "pragtical":
            runtime_checksum = run_cmd([hl_bin, output_hl], cwd=project_dir).strip()

        session.compile(f"{workload['name']} hl w={workers} noop-1")
        noop = session.compile(f"{workload['name']} hl w={workers} noop-2")

        # 2 warm-up + `repeats` timed unique leaf body edits
        cur_val = workload["leaf_initial_val"]
        warm_edits = 2
        leaf_builds = []
        for idx in range(1, warm_edits + repeats + 1):
            nxt_val = make_leaf_val(workload, idx)
            replace_exact(leaf_file, leaf_text(workload, cur_val), leaf_text(workload, nxt_val))
            cur_val = nxt_val
            build = session.compile(f"{workload['name']} hl w={workers} leaf-{idx}")
            if idx > warm_edits:
                leaf_builds.append(build)
        leaf_sha = sha256_file(output_hl)

        # Wait for idle pause (writes query store, evicts packed bodies, compacts heap, MADV_DONTNEED)
        idle = session.wait_for_idle_pause()

        # Post-idle-pause leaf body edit
        nxt_val = make_leaf_val(workload, warm_edits + repeats + 1)
        replace_exact(leaf_file, leaf_text(workload, cur_val), leaf_text(workload, nxt_val))
        cur_val = nxt_val
        post_idle = session.compile(f"{workload['name']} hl w={workers} post-idle-leaf", settle_before=False)

        # Core API signature edit (high fanout)
        replace_exact(sig_file, workload["signature_old"], workload["signature_new"])
        sig = session.compile(f"{workload['name']} hl w={workers} signature")
        sig_sha = sha256_file(output_hl)

        session_peak_rss = max(
            cold["peak_rss_bytes"],
            noop["peak_rss_bytes"],
            max(b["peak_rss_bytes"] for b in leaf_builds),
            post_idle["peak_rss_bytes"],
            sig["peak_rss_bytes"],
        )
    finally:
        session.stop()
        restore_sources()

    # --- Session 2: Deterministic heap census (settled live heap + idle live heap) ---
    shutil.rmtree(os.path.join(project_dir, "build"), ignore_errors=True)
    os.makedirs(os.path.dirname(output_hl), exist_ok=True)
    args, output_hl = make_request(workload, "hl", stdlib_dir)

    census_log = os.path.join(logs_dir, f"{workload['name']}-hl-w{workers}-census.log")
    census = CompileServer(server_cmd, project_dir, args, census_log, workers, pause_seconds, census=True)
    try:
        c_cold = census.compile(f"{workload['name']} census w={workers} cold")
        cur_val = workload["leaf_initial_val"]
        c_leaves = []
        for idx in range(1, 5):
            nxt_val = make_leaf_val(workload, 500 + idx)
            replace_exact(leaf_file, leaf_text(workload, cur_val), leaf_text(workload, nxt_val))
            cur_val = nxt_val
            c_leaves.append(census.compile(f"{workload['name']} census w={workers} leaf-{idx}"))
        replace_exact(sig_file, workload["signature_old"], workload["signature_new"])
        c_sig = census.compile(f"{workload['name']} census w={workers} signature")
        nxt_val = make_leaf_val(workload, 505)
        replace_exact(leaf_file, leaf_text(workload, cur_val), leaf_text(workload, nxt_val))
        c_late = census.compile(f"{workload['name']} census w={workers} late-leaf")
        c_idle = census.wait_for_idle_pause()
    finally:
        census.stop()
        restore_sources()

    leaf_walls = [b["wall_ms"] for b in leaf_builds]
    leaf_allocs = [b["worker_allocated_bytes"] for b in leaf_builds]
    return {
        "workers": workers,
        "effective_threads": expected_auto_threads() if workers == "auto" else int(workers),
        "cold_wall_ms": round(cold["wall_ms"], 1),
        "cold_allocated_bytes": cold["worker_allocated_bytes"],
        "cold_peak_rss_bytes": cold["peak_rss_bytes"],
        "cold_retyped_functions": cold["retyped_functions"],
        "cold_phase_ms": cold.get("phase_ms", {}),
        "noop_wall_ms": round(noop["wall_ms"], 1),
        "noop_allocated_bytes": noop["worker_allocated_bytes"],
        "noop_retyped_functions": noop["retyped_functions"],
        "leaf_p50_ms": round(percentile(leaf_walls, 50), 1),
        "leaf_p95_ms": round(percentile(leaf_walls, 95), 1),
        "leaf_min_ms": round(min(leaf_walls), 1),
        "leaf_max_ms": round(max(leaf_walls), 1),
        "leaf_allocated_bytes": round(percentile(leaf_allocs, 50)),
        "leaf_retyped_functions": leaf_builds[-1]["retyped_functions"],
        "leaf_regenerated_functions": c_leaves[-1].get("regenerated_functions", 0),
        "leaf_stage_rewrites": leaf_builds[-1]["stage_rewrites"],
        "leaf_phase_ms": leaf_builds[-1].get("phase_ms", {}),
        "post_idle_leaf_wall_ms": round(post_idle["wall_ms"], 1),
        "post_idle_leaf_allocated_bytes": post_idle["worker_allocated_bytes"],
        "post_idle_leaf_retyped_functions": post_idle["retyped_functions"],
        "signature_wall_ms": round(sig["wall_ms"], 1),
        "signature_allocated_bytes": sig["worker_allocated_bytes"],
        "signature_retyped_functions": sig["retyped_functions"],
        "signature_regenerated_functions": c_sig.get("regenerated_functions", 0),
        "signature_stage_rewrites": sig["stage_rewrites"],
        "signature_phase_ms": sig.get("phase_ms", {}),
        "session_peak_rss_bytes": session_peak_rss,
        "idle_rss_bytes": idle["idle_rss_bytes"],
        "idle_file_rss_bytes": idle["idle_file_rss_bytes"],
        "cold_live_bytes": c_cold.get("live_bytes", 0),
        "server_live_bytes": c_leaves[-1].get("live_bytes", 0),
        "server_live_growth_bytes": c_leaves[-1].get("live_bytes", 0) - c_leaves[1].get("live_bytes", 0),
        "late_server_live_bytes": c_late.get("live_bytes", 0),
        "idle_server_live_bytes": c_idle["idle_live_bytes"] or 0,
        "sha256_cold": cold_sha,
        "sha256_leaf": leaf_sha,
        "sha256_signature": sig_sha,
        "runtime_checksum": runtime_checksum,
    }


def measure_hlc_worker(server_cmd, workload, make_request, stdlib_dir, workers, hlc_repeats, pause_seconds, logs_dir):
    """Runs timed AOT/C (`--target=hlc`) C-codegen session for one worker count."""
    project_dir = workload["project_dir"]
    leaf_file = workload["leaf_edit_file"]
    sig_file = workload["signature_edit_file"]
    with open(leaf_file, encoding="utf-8") as f:
        orig_leaf = f.read()
    with open(sig_file, encoding="utf-8") as f:
        orig_sig = f.read()

    def restore_sources():
        with open(leaf_file, "w", encoding="utf-8") as f:
            f.write(orig_leaf)
        with open(sig_file, "w", encoding="utf-8") as f:
            f.write(orig_sig)

    restore_sources()
    shutil.rmtree(os.path.join(project_dir, "build"), ignore_errors=True)
    args, output_base = make_request(workload, "hlc", stdlib_dir)
    c_dir = output_base + ".c"

    log_path = os.path.join(logs_dir, f"{workload['name']}-hlc-w{workers}.log")
    session = CompileServer(server_cmd, project_dir, args, log_path, workers, pause_seconds, census=False)
    try:
        cold = session.compile(f"{workload['name']} hlc w={workers} cold")
        cold_c_sha, c_before = sha256_c_directory(c_dir)
        total_c_files = len(c_before)

        cur_val = workload["leaf_initial_val"]
        warm_edits = 1
        leaf_builds = []
        leaf_changed_counts = []
        for idx in range(1, warm_edits + hlc_repeats + 1):
            _, before_map = sha256_c_directory(c_dir)
            nxt_val = make_leaf_val(workload, 900 + idx)
            replace_exact(leaf_file, leaf_text(workload, cur_val), leaf_text(workload, nxt_val))
            cur_val = nxt_val
            build = session.compile(f"{workload['name']} hlc w={workers} leaf-{idx}")
            _, after_map = sha256_c_directory(c_dir)
            changed = sum(1 for k in before_map.keys() | after_map.keys() if before_map.get(k) != after_map.get(k))
            if idx > warm_edits:
                leaf_builds.append(build)
                leaf_changed_counts.append(changed)

        _, before_sig = sha256_c_directory(c_dir)
        replace_exact(sig_file, workload["signature_old"], workload["signature_new"])
        sig = session.compile(f"{workload['name']} hlc w={workers} signature")
        sig_c_sha, after_sig = sha256_c_directory(c_dir)
        sig_changed = sum(1 for k in before_sig.keys() | after_sig.keys() if before_sig.get(k) != after_sig.get(k))
    finally:
        session.stop()
        restore_sources()

    leaf_walls = [b["wall_ms"] for b in leaf_builds]
    leaf_allocs = [b["worker_allocated_bytes"] for b in leaf_builds]
    return {
        "workers": workers,
        "effective_threads": expected_auto_threads() if workers == "auto" else int(workers),
        "cold_wall_ms": round(cold["wall_ms"], 1),
        "cold_allocated_bytes": cold["worker_allocated_bytes"],
        "cold_peak_rss_bytes": cold["peak_rss_bytes"],
        "total_c_files": total_c_files,
        "leaf_p50_ms": round(percentile(leaf_walls, 50), 1),
        "leaf_p95_ms": round(percentile(leaf_walls, 95), 1),
        "leaf_allocated_bytes": round(percentile(leaf_allocs, 50)),
        "leaf_changed_c_files": leaf_changed_counts[-1] if leaf_changed_counts else 0,
        "leaf_retyped_functions": leaf_builds[-1]["retyped_functions"],
        "signature_wall_ms": round(sig["wall_ms"], 1),
        "signature_allocated_bytes": sig["worker_allocated_bytes"],
        "signature_changed_c_files": sig_changed,
        "signature_retyped_functions": sig["retyped_functions"],
        "sha256_cold_c": cold_c_sha,
        "sha256_signature_c": sig_c_sha,
    }


def mb(num_bytes):
    return num_bytes / 1048576.0


def verify_determinism(rows, fields):
    checks = {}
    for field in fields:
        hashes = {str(row["workers"]): row[field] for row in rows}
        unique = set(hashes.values())
        checks[field] = {
            "identical": len(unique) == 1,
            "sha256": next(iter(unique)) if len(unique) == 1 else None,
            "by_worker": hashes,
        }
    return checks


def print_hl_table(workload_name, rows, det):
    print(f"\n=== {workload_name} — HL target (--target=hl, development) ===")
    header = (
        f"{'workers':>7} {'thr':>3} | {'cold ms':>8} {'noop ms':>7} {'leaf p50':>8} {'leaf p95':>8} "
        f"{'post-idle':>9} {'sig ms':>8} | {'cold MB':>7} {'leaf MB':>7} {'sig MB':>7} | "
        f"{'live MB':>7} {'idle live':>9} {'peak RSS':>8} {'idle RSS':>8}"
    )
    print(header)
    print("-" * len(header))
    for r in rows:
        print(
            f"{str(r['workers']):>7} {r['effective_threads']:>3} | "
            f"{r['cold_wall_ms']:>8.1f} {r['noop_wall_ms']:>7.1f} {r['leaf_p50_ms']:>8.1f} {r['leaf_p95_ms']:>8.1f} "
            f"{r['post_idle_leaf_wall_ms']:>9.1f} {r['signature_wall_ms']:>8.1f} | "
            f"{mb(r['cold_allocated_bytes']):>7.1f} {mb(r['leaf_allocated_bytes']):>7.1f} {mb(r['signature_allocated_bytes']):>7.1f} | "
            f"{mb(r['server_live_bytes']):>7.1f} {mb(r['idle_server_live_bytes']):>9.1f} "
            f"{mb(r['session_peak_rss_bytes']):>8.1f} {mb(r['idle_rss_bytes']):>8.1f}"
        )
    for field, info in det.items():
        status = "PASS (byte-identical)" if info["identical"] else "FAIL (MISMATCH)"
        digest = info["sha256"][:16] if info["sha256"] else "DIFFERS"
        print(f"  determinism {field:16}: {status} [{digest}]")


def print_hlc_table(workload_name, rows, det):
    print(f"\n=== {workload_name} — AOT/C target (--target=hlc, development C codegen) ===")
    header = (
        f"{'workers':>7} {'thr':>3} | {'cold ms':>8} {'leaf p50':>8} {'leaf p95':>8} {'sig ms':>8} | "
        f"{'cold MB':>7} {'leaf MB':>7} {'sig MB':>7} | {'C files':>7} {'leaf dC':>7} {'sig dC':>6} | {'peak RSS':>8}"
    )
    print(header)
    print("-" * len(header))
    for r in rows:
        print(
            f"{str(r['workers']):>7} {r['effective_threads']:>3} | "
            f"{r['cold_wall_ms']:>8.1f} {r['leaf_p50_ms']:>8.1f} {r['leaf_p95_ms']:>8.1f} {r['signature_wall_ms']:>8.1f} | "
            f"{mb(r['cold_allocated_bytes']):>7.1f} {mb(r['leaf_allocated_bytes']):>7.1f} {mb(r['signature_allocated_bytes']):>7.1f} | "
            f"{r['total_c_files']:>7} {r['leaf_changed_c_files']:>7} {r['signature_changed_c_files']:>6} | "
            f"{mb(r['cold_peak_rss_bytes']):>8.1f}"
        )
    for field, info in det.items():
        status = "PASS (byte-identical)" if info["identical"] else "FAIL (MISMATCH)"
        digest = info["sha256"][:16] if info["sha256"] else "DIFFERS"
        print(f"  determinism {field:16}: {status} [{digest}]")


def machine_info():
    cpu_model = platform.processor() or "unknown"
    try:
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    cpu_model = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    mem_total_bytes = 0
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    mem_total_bytes = int(line.split()[1]) * 1024
                    break
    except OSError:
        pass
    commit = run_cmd(["git", "rev-parse", "HEAD"]).strip()
    return {
        "commit": commit,
        "hostname": platform.node(),
        "os": platform.platform(),
        "arch": platform.machine(),
        "cpu_model": cpu_model,
        "logical_cpus": os.cpu_count(),
        "auto_default_threads": expected_auto_threads(),
        "mem_total_bytes": mem_total_bytes,
    }


def main():
    parser = argparse.ArgumentParser(description="Measure Haxeon Pragtical-scale memory, latency, and worker scaling budgets.")
    parser.add_argument("--workers", default="1,2,4,auto", help="Comma-separated worker counts (default: 1,2,4,auto)")
    parser.add_argument("--workloads", default="pragtical,ui-showcase", help="Comma-separated workloads (default: pragtical,ui-showcase)")
    parser.add_argument("--targets", default="hl,hlc", help="Comma-separated targets (default: hl,hlc)")
    parser.add_argument("--repeats", type=int, default=9, help="Timed leaf-edit repeats for HL p50/p95 (default: 9)")
    parser.add_argument("--hlc-repeats", type=int, default=5, help="Timed leaf-edit repeats for HLC p50/p95 (default: 5)")
    parser.add_argument("--pause-seconds", type=float, default=1.5, help="Idle pause timeout in seconds (default: 1.5)")
    parser.add_argument("--server", choices=("auto", "aot", "vm"), default="auto", help="Server executable mode (default: auto)")
    parser.add_argument("--json", dest="json_out", default=None, help="Optional path to write full JSON results")
    args = parser.parse_args()

    workers_list = [w.strip() for w in args.workers.split(",") if w.strip()]
    workload_names = [w.strip() for w in args.workloads.split(",") if w.strip()]
    targets = [t.strip() for t in args.targets.split(",") if t.strip()]

    work_dir = tempfile.mkdtemp(prefix="haxeon-pragtical-budget-")
    TEMP_ROOTS.append(work_dir)
    logs_dir = os.path.join(work_dir, "logs")
    os.makedirs(logs_dir, exist_ok=True)

    # Copy stdlib to work_dir so path lengths are constant and checkout is read-only.
    stdlib_dir = os.path.join(work_dir, "stdlib")
    shutil.copytree(os.path.join(ROOT, "stdlib"), stdlib_dir)

    server_cmd, server_kind, hl_bin = resolve_server_command(args.server, work_dir)
    info = machine_info()
    info["server_kind"] = server_kind
    info["measured_at"] = time.strftime("%Y-%m-%d %H:%M:%S %Z")
    print(
        f"measure-pragtical-budgets: server={server_kind}, commit={info['commit'][:12]}, "
        f"cpu={info['cpu_model']} ({info['logical_cpus']} vCPU, auto={info['auto_default_threads']} threads)"
    )

    workloads = {}
    if "pragtical" in workload_names:
        w = generate_pragtical_project(os.path.join(work_dir, "pragtical-200"))
        workloads["pragtical"] = (w, pragtical_request)
        print(f"  prepared pragtical:   {w['modules']} modules, {w['loc']} LOC")
    if "ui-showcase" in workload_names:
        w = prepare_ui_showcase_workload(os.path.join(work_dir, "ui-showcase"))
        workloads["ui-showcase"] = (w, ui_showcase_request)
        print(
            f"  prepared ui-showcase: {w['modules']} modules ({w['app_modules']} app + {w['dep_modules']} deps), {w['loc']} LOC"
        )

    results = {"machine": info, "workloads": {}}
    determinism_ok = True

    for name in workload_names:
        w, req_fn = workloads[name]
        w_summary = {
            "description": w["description"],
            "modules": w["modules"],
            "loc": w["loc"],
        }
        if "app_modules" in w:
            w_summary["app_modules"] = w["app_modules"]
            w_summary["dep_modules"] = w["dep_modules"]

        if "hl" in targets:
            hl_rows = []
            for workers in workers_list:
                print(f"  running {name} [hl] workers={workers} ...", flush=True)
                row = measure_hl_worker(
                    server_cmd, w, req_fn, stdlib_dir, workers, args.repeats, args.pause_seconds, logs_dir, hl_bin
                )
                hl_rows.append(row)
            det = verify_determinism(hl_rows, ("sha256_cold", "sha256_leaf", "sha256_signature"))
            if not all(item["identical"] for item in det.values()):
                determinism_ok = False
            w_summary["hl"] = {"rows": hl_rows, "determinism": det}
            print_hl_table(name, hl_rows, det)

        if "hlc" in targets:
            hlc_rows = []
            for workers in workers_list:
                print(f"  running {name} [hlc] workers={workers} ...", flush=True)
                row = measure_hlc_worker(
                    server_cmd, w, req_fn, stdlib_dir, workers, args.hlc_repeats, args.pause_seconds, logs_dir
                )
                hlc_rows.append(row)
            det = verify_determinism(hlc_rows, ("sha256_cold_c", "sha256_signature_c"))
            if not all(item["identical"] for item in det.values()):
                determinism_ok = False
            w_summary["hlc"] = {"rows": hlc_rows, "determinism": det}
            print_hlc_table(name, hlc_rows, det)

        results["workloads"][name] = w_summary

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(results, f, indent=2)
        print(f"\nWrote JSON report to {args.json_out}")

    if not determinism_ok:
        raise SystemExit("ERROR: cross-worker determinism check failed!")


if __name__ == "__main__":
    try:
        main()
    finally:
        cleanup_all()
