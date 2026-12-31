#!/usr/bin/env python3
"""LSP benchmark: how fast each language's language server answers an editor, on equivalent programs.

compile-speed's gen.py writes the same synthetic program in every language; this opens its middle unit in each language
server, over the Language Server Protocol on stdio as an editor does, and times what a person waits for. Python's
standard library only.

  ./benchmarks/lsp-speed/run.py                                # 1000 units; every installed server
  ./benchmarks/lsp-speed/run.py --sizes 100 --runs 2 --only haxeon,gopls
  ./benchmarks/lsp-speed/install-servers.sh                    # the other languages' servers into .tools/

Each run is a session: a fresh copy of the project, empty caches and a new server, in a systemd scope of its own (as
compile-speed's builds are) so that memory counts every process the server starts. Milliseconds, from the moment the
editor sends the edit or request until the answer is read:

  cold_tokens        process start -> initialize -> didOpen -> the first semantic tokens
  cold_ready         process start -> indexing done and the open file's diagnostics clean
  body_tokens        an edit of a literal in a function body -> semantic tokens (full or delta, the faster)
  body_diag          a type error typed into a function body -> an error reported there (then reverted -> none)
  error_edit_tokens  the same edit as body_tokens while another function of the file has a type error
  completion         `b.` typed on a local Holder -> its members
  definition         go to a function another package declares
  hover              hover over a local of an inferred type
  signature_diag     a public field added to the shared Holder<T> -> the open file that uses it is free of errors
  peak_mib, resident_mib   resident memory of the server's process tree, over the session and once settled

Every answer is checked (see the README's "What is checked"); a scenario whose answer is wrong, missing or late in any
session has a reason in the results instead of a time.
"""
import argparse, collections, importlib.util, itertools, json, os, platform, re, shlex, shutil, statistics, subprocess, sys
import tempfile, threading, time
from pathlib import Path
from urllib.parse import unquote

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
COMPILE_SPEED = HERE.parent / "compile-speed"
sys.path.insert(0, str(COMPILE_SPEED))
import gen


def load_compile_speed():
    """compile-speed's run.py as a module: its toolchain paths, environments, project preparation and systemd scopes."""
    spec = importlib.util.spec_from_file_location("compile_speed_run", COMPILE_SPEED / "run.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


cs = load_compile_speed()
Skip, TOOLS = cs.Skip, ROOT / ".tools"
LSP_TOOLS = TOOLS / "lsp"

LATENCIES = ["cold_tokens", "cold_ready", "body_tokens", "body_diag", "error_edit_tokens", "completion", "definition",
             "hover", "signature_diag"]
# Measured with the scenarios above, and written beside them in the JSON.
EXTRA = ["body_tokens_full", "body_tokens_delta", "body_diag_clear"]
MEMORY = ["peak_mib", "resident_mib"]
ERROR = 1  # DiagnosticSeverity.Error
RETRY_CODES = {-32801, -32802}  # ContentModified and ServerCancelled: the editor asks again


class Failure(Exception):
    """A scenario's answer was wrong, missing or late."""


class Unsupported(Failure):
    """The server does not offer what the scenario asks for."""


class Died(Failure):
    """The server left, so nothing after this can be measured in its session."""


# --- Synthetic CMake project generator (for cmake-josetr, outside compile-speed/gen.py) ---

def gen_cmake(units, out, edit=None):
    """Generates a synthetic multi-file CMake project: CMakeLists.txt + cmake/common.cmake + N cmake/unit_<i>.cmake."""
    target = out / "cmake"
    if target.exists():
        shutil.rmtree(target)
    cmake_dir = target / "cmake"
    cmake_dir.mkdir(parents=True, exist_ok=True)
    extra_fn = (f"\nfunction(HolderRevision{edit[1]} out_var)\n"
                f"  set(${{out_var}} \"{edit[1]}\" PARENT_SCOPE)\n"
                f"endfunction()\n") if edit and edit[0] == "signature" else ""
    (cmake_dir / "common.cmake").write_text(
        "# Shared Holder module\n"
        "function(HolderWrap out_var val)\n"
        "  set(${out_var} \"${val}\" PARENT_SCOPE)\n"
        "endfunction()\n\n"
        "function(HolderMap out_var val delta)\n"
        "  math(EXPR mapped \"${val} + ${delta}\")\n"
        "  set(${out_var} \"${mapped}\" PARENT_SCOPE)\n"
        "endfunction()\n" + extra_fn
    )
    includes = ["include(cmake/common.cmake)"]
    calls = []
    for i in range(units):
        k_val = gen.k_literal(i, units, edit)
        prev_inc = f"include(unit_{i - 1}.cmake)\n" if i > 0 else ""
        prev_call = f"  helper_{i - 1}(acc \"${{b}}\")\n" if i > 0 else ""
        (cmake_dir / f"unit_{i}.cmake").write_text(
            f"include(common.cmake)\n{prev_inc}\n"
            f"function(HolderLocal_{i} out_var val)\n"
            f"  set(${{out_var}} \"${{val}}\" PARENT_SCOPE)\n"
            f"endfunction()\n\n"
            f"function(helper_{i} out_var x)\n"
            f"  math(EXPR res \"(${{x}} * 7 + {i}) % 1000003\")\n"
            f"  set(${{out_var}} \"${{res}}\" PARENT_SCOPE)\n"
            f"endfunction()\n\n"
            f"function(run_{i} out_var seed)\n"
            f"  set(acc \"${{seed}}\")\n"
            f"  set(k {k_val})\n"
            f"  HolderLocal_{i}(b \"${{acc}}\")\n"
            f"  HolderMap(b \"${{b}}\" \"${{k}}\")\n"
            f"{prev_call}"
            f"  set(${{out_var}} \"${{acc}}\" PARENT_SCOPE)\n"
            f"endfunction()\n"
        )
        includes.append(f"include(cmake/unit_{i}.cmake)")
        calls.append(f"run_{i}(acc \"${{acc}}\")")
    (target / "CMakeLists.txt").write_text(
        "cmake_minimum_required(VERSION 3.20)\n"
        "project(bench LANGUAGES NONE)\n"
        + "\n".join(includes) + "\n\n"
        "set(acc 0)\n"
        + "\n".join(calls) + "\n"
        "message(STATUS \"${acc}\")\n"
    )
    return sum(
        sum(1 for line in p.read_text().splitlines() if line.strip())
        for p in target.rglob("*") if p.is_file()
    )


def generate_projects(units, out, sources):
    """Generates projects for compile-speed languages via gen.py and CMake via gen_cmake."""
    lines = {}
    gen_langs = [s for s in sources if s != "cmake"]
    if gen_langs:
        lines.update(gen.generate(units, out, gen_langs))
    if "cmake" in sources:
        lines["cmake"] = gen_cmake(units, out)
    return lines


# Tiny stdio-to-TCP-client bridge for servers that only speak --socket=<port> (such as CMake.LSP.dll).
_SOCKET_BRIDGE = r"""
import os, socket, subprocess, sys, threading
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.bind(("127.0.0.1", 0))
srv.listen(1)
port = srv.getsockname()[1]
proc = subprocess.Popen(sys.argv[1:] + [f"--socket={port}"], stdout=subprocess.DEVNULL)
srv.settimeout(30.0)
conn, _ = srv.accept()
conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
srv.close()
def pump_in():
    try:
        while True:
            data = os.read(0, 65536)
            if not data:
                break
            conn.sendall(data)
    except OSError:
        pass
    finally:
        try:
            conn.shutdown(socket.SHUT_WR)
        except OSError:
            pass
t = threading.Thread(target=pump_in, daemon=True)
t.start()
try:
    while True:
        data = conn.recv(65536)
        if not data:
            break
        os.write(1, data)
except OSError:
    pass
finally:
    try:
        conn.close()
    except OSError:
        pass
    sys.exit(proc.wait())
"""


# --- The program, as an editor sees it ---

class Program:
    """The files of one generated project the scenarios touch, and the texts they put in them. Every generator writes the same
    statements, so one set of patterns finds them in each language."""

    def __init__(self, source, units, tree):
        self.source, middle = source, gen.middle(units)
        files = {p.stem.lower(): p.relative_to(tree) for p in sorted(tree.rglob("*")) if p.is_file()}
        if source == "cmake":
            self.unit, self.callee = files[f"unit_{middle}"], files[f"unit_{middle - 1}"]
            self.holder = files["common"]
            self.base = (tree / self.unit).read_text()
            self.holder_base = (tree / self.holder).read_text()
            self.k = self.find(r"set\(k (\d+)\)")
            self.helper = self.find(r'math\(EXPR res "\(\$\{x\} \* 7 \+ \d+\) % 1000003"\)')
            self.anchor = self.find(r"^([ \t]*)(HolderLocal_\d+)\(b .*\n", re.M)
            callee = (tree / self.callee).read_text()
            self.callee_line = callee[:re.search(r"function\(helper_\d+\b", callee).start()].count("\n")
            self.helper_line = self.base[:self.helper.start()].count("\n")
            self.members = [f"HolderLocal_{middle}", "HolderWrap"]
            return
        self.unit, self.callee = files[f"u{middle}"], files[f"u{middle - 1}"]
        self.holder = files.get("holder") or files["common"]
        self.base = (tree / self.unit).read_text()
        self.holder_base = (tree / self.holder).read_text()
        self.k = self.find(r"\bk :?= (\d+)")
        self.helper = self.find(r"\(x ?\* ?7 \+ \d+\) (?:%|mod) 1000003")
        self.anchor = self.find(r"^([ \t]*)acc = \(b\.([vV]alue) \+.*\n", re.M)
        callee = (tree / self.callee).read_text()
        self.callee_line = callee[:re.search(r"[hH]elper\d*\*?\((?=[^)]*\bx\b)", callee).start()].count("\n")
        self.helper_line = self.base[:self.helper.start()].count("\n")
        value = self.anchor[2]
        # Go's Map is a function of the package, because its methods take no type parameters.
        self.members = [value] if source == "go" else [value, "Map" if value == "Value" else "map"]

    def find(self, pattern, flags=0):
        found = re.search(pattern, self.base, flags)
        if not found:
            raise RuntimeError(f"gen.py's {self.source} unit has no {pattern!r}")
        return found

    def text(self, k=0, error=None, line=None):
        """The middle unit with its literal `k` raised by `k`, the numbered type `error` in `helper`, and the statement `line`
        after the first use of the local `b`. The places are replaced from the last to the first, so each offset holds."""
        text = self.base
        if line is not None:
            text = text[:self.anchor.end()] + self.anchor[1] + line + "\n" + text[self.anchor.end():]
        text = text[:self.k.start(1)] + str(int(self.k[1]) + k) + text[self.k.end(1):]
        if error is not None:
            err_expr = f"if( # syntax error {error}" if self.source == "cmake" else f'"type error {error}"'
            text = text[:self.helper.start()] + err_expr + text[self.helper.end():]
        return text

    def use(self, field):
        if self.source == "cmake":
            return f'{field}(acc "${{acc}}")'
        end = ";" if self.anchor[0].rstrip().endswith(";") else ""
        return f"acc = acc + b.{field}{end}"

    def holder_with_field(self, n, scratch):
        """The shared Holder<T> after gen.py's n-th signature edit, and the name of the field that adds."""
        if self.source == "cmake":
            gen_cmake(2, scratch, edit=("signature", n))
            text = (scratch / "cmake" / self.holder).read_text()
            return text, re.search(r"HolderRevision\d+", text)[0]
        gen.generate(2, scratch, [self.source], edit=("signature", n))
        text = (scratch / self.source / self.holder).read_text()
        return text, re.search(r"[rR]evision\d+", text)[0]


def position(text, offset):
    return dict(line=text.count("\n", 0, offset), character=offset - (text.rfind("\n", 0, offset) + 1))


def change(old, new):
    """The one range that differs between two texts, as an incremental content change."""
    start = len(os.path.commonprefix([old, new]))
    rest = min(len(old), len(new)) - start
    tail = len(os.path.commonprefix([old[len(old) - rest:][::-1], new[len(new) - rest:][::-1]]))
    return dict(range=dict(start=position(old, start), end=position(old, len(old) - tail)), text=new[start:len(new) - tail])


# --- The protocol ---

def client_capabilities():
    types = ("namespace type class enum interface struct typeParameter parameter variable property enumMember event function "
             "method macro keyword modifier comment string number regexp operator decorator").split()
    modifiers = ("declaration definition readonly static deprecated abstract async modification documentation "
                 "defaultLibrary").split()
    return dict(
        general=dict(positionEncodings=["utf-16"]),
        window=dict(workDoneProgress=True, showMessage={}),
        workspace=dict(configuration=True, workspaceFolders=True, didChangeConfiguration=dict(dynamicRegistration=True),
                       didChangeWatchedFiles=dict(dynamicRegistration=True), diagnostics=dict(refreshSupport=True),
                       # As VS Code offers it: a server may answer with provisional colors and have the editor ask again,
                       # which cold_tokens marks as partial.
                       semanticTokens=dict(refreshSupport=True)),
        textDocument=dict(
            synchronization=dict(didSave=True),
            publishDiagnostics=dict(versionSupport=True, relatedInformation=True),
            diagnostic=dict(dynamicRegistration=True, relatedDocumentSupport=True),
            hover=dict(contentFormat=["markdown", "plaintext"]),
            definition=dict(linkSupport=True),
            completion=dict(contextSupport=True, completionItem=dict(snippetSupport=False, labelDetailsSupport=True,
                                                                     documentationFormat=["markdown", "plaintext"])),
            semanticTokens=dict(requests=dict(range=True, full=dict(delta=True)), tokenTypes=types, tokenModifiers=modifiers,
                                formats=["relative"], overlappingTokenSupport=False, multilineTokenSupport=False,
                                augmentsSyntaxTokens=True)))


class Client:
    """One server process on stdio. A reader thread stamps each message as it arrives, answers the server's own requests, and
    keeps the responses, diagnostics and progress the scenarios wait for."""

    def __init__(self, process, settings, log):
        self.process, self.settings = process, settings
        self.ids = itertools.count(1)
        self.write_lock, self.changed = threading.Lock(), threading.Condition()
        self.responses = {}
        self.published = collections.defaultdict(list)  # path -> [(time, version, diagnostics)]
        self.progress, self.progress_end = set(), None
        self.progress_titles = []
        self.pull_identifiers = []
        self.refreshes = 0
        self.closed = None
        self.log = log
        threading.Thread(target=self.read, daemon=True).start()

    def send(self, **message):
        body = json.dumps(dict(jsonrpc="2.0", **message)).encode()
        try:
            with self.write_lock:
                self.process.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
                self.process.stdin.flush()
        except OSError as e:
            raise Died(f"the server left: {e}")

    def notify(self, method, params):
        self.send(method=method, params=params)

    def read(self):
        stream, reason = self.process.stdout, "it closed its output"
        try:
            while True:
                length = None
                while (line := stream.readline()) not in (b"\r\n", b"\n"):
                    if not line:
                        return
                    name, _, value = line.partition(b":")
                    if name.strip().lower() == b"content-length":
                        length = int(value)
                if length is None:
                    raise ValueError("a message without Content-Length")
                body = stream.read(length)
                at = time.perf_counter()
                if len(body) < length:
                    return
                self.receive(json.loads(body), at)
        except (ValueError, OSError, Died) as e:
            reason = str(e)
        finally:
            with self.changed:
                self.closed = reason
                self.changed.notify_all()

    def receive(self, message, at):
        method, params = message.get("method"), message.get("params") or {}
        if method and "id" in message:
            self.send(id=message["id"], result=self.answer(method, params))
        with self.changed:
            if not method:
                self.responses[message.get("id")] = (message, at)
            elif method == "textDocument/publishDiagnostics":
                self.published[path_of(params["uri"])].append((at, params.get("version"), params["diagnostics"]))
            elif method == "$/progress":
                kind = params["value"].get("kind")
                if kind == "begin":
                    self.progress.add(str(params["token"]))
                    self.progress_titles.append(params["value"].get("title", ""))
                elif kind == "end":
                    self.progress.discard(str(params["token"]))
                    self.progress_end = at
            elif method == "client/registerCapability":
                self.pull_identifiers += [(r.get("registerOptions") or {}).get("identifier") for r in params["registrations"]
                                          if r["method"] == "textDocument/diagnostic"]
            elif method in ("window/logMessage", "window/showMessage"):
                self.log.write(f"{params.get('message')}\n".encode())
            elif method == "workspace/diagnostic/refresh":
                self.refreshes += 1
            self.changed.notify_all()

    def answer(self, method, params):
        if method == "workspace/configuration":
            return [self.settings(item.get("section")) for item in params["items"]]
        if method == "workspace/applyEdit":
            return dict(applied=False)
        return None

    def wait(self, ready, timeout, what):
        """Waits until ready() gives something other than None; returns that."""
        deadline = time.perf_counter() + timeout
        with self.changed:
            while (found := ready()) is None:
                if self.closed:
                    raise Died(f"the server left while waiting for {what}: {self.closed}")
                left = deadline - time.perf_counter()
                if left <= 0:
                    raise Failure(f"no {what} within {timeout:g} s")
                self.changed.wait(left)
            return found

    def request(self, method, params, timeout):
        """The result of a request and when it arrived. One the server gave up because of a newer state is sent again."""
        deadline = time.perf_counter() + timeout
        while True:
            request = next(self.ids)
            self.send(id=request, method=method, params=params)
            message, at = self.wait(lambda: self.responses.pop(request, None), max(0.001, deadline - time.perf_counter()),
                                    f"answer to {method}")
            error = message.get("error")
            if not error:
                return message.get("result"), at
            if error.get("code") not in RETRY_CODES:
                raise Failure(f"{method}: {error.get('message', error)}")
            time.sleep(0.005)


def path_of(uri):
    return os.path.realpath(unquote(uri.removeprefix("file://")))


# --- The servers ---

class Server:
    """One language server: how to start it on the project of the compile-speed entry `project`, and what it is told.
    `quiet` is how many seconds without work mean that it has settled, longer than its debounce of diagnostics."""
    quiet = 0.4
    language_id = None
    initialization_options = None
    configuration = None  # sent in workspace/didChangeConfiguration once initialized, for a server that waits for it
    saves = ()  # the scenarios whose edits are saved, for a server that looks at the files on the disk
    unsupported = {}  # scenarios the server cannot answer although no capability says so, each with why
    hover_expect = "Holder"  # what the torture suite's hover on the local `b` has to contain
    torture_only = False  # omitted from default `--mode bench` runs (still selectable via --only and `--mode torture`)
    notes = ""

    def setup(self, work, state):
        """Untimed, once per session, with the fresh project `work` and an empty directory `state` for caches."""

    def command(self, work):
        raise NotImplementedError

    def env(self, state):
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"))

    def settings(self, section):
        """The answer to workspace/configuration."""
        return None

    def version(self):
        return ""


class Haxeon(Server):
    name, source, language_id = "haxeon", "haxe", "haxeon"
    notes = ("Pulled diagnostics, which skip the 150 ms debounce of its pushed ones. No `haxeon check` server is running, so it "
             "analyses in its own process.")
    AOT = ROOT / "out" / "aot" / "haxeon-aot"

    def setup(self, work, state):
        self.command(work)
        (state / "sessions").mkdir()

    def command(self, work):
        if self.AOT.exists():
            return [str(self.AOT), "lsp", f"--stdlib={ROOT / 'stdlib'}"]  # as `haxeon lsp` runs it
        if not cs.HL.exists():
            raise Skip("run scripts/build-native.sh, and scripts/haxeon dev aot")
        return [str(ROOT / "scripts" / "haxeon"), "lsp"]

    def env(self, state):
        return cs.hl_env(XDG_CACHE_HOME=str(state / "cache"), HAXEON_DIGEST_STORE=str(state / "digests"),
                         HAXEON_COMPILER_SESSION_DIR=str(state / "sessions"))

    def version(self):
        return cs.Haxeon().version() + (" (AOT)" if self.AOT.exists() else " (VM)")


class Tsgo(Server):
    name, source, language_id = "tsgo", "typescript", "typescript"
    notes = "Pulled diagnostics, without a debounce."

    def binary(self):
        # The released TypeScript 7 package calls it tsc; the preview package and its builds call it tsgo.
        for path in (TOOLS / "ts7" / "node_modules" / ".bin" / "tsgo", TOOLS / "ts7" / "tsgo", cs.TS_MODULES / ".bin" / "tsc"):
            if path.exists():
                return str(path)
        return cs.tool(Path("/nonexistent"), "tsgo")

    def command(self, work):
        return [self.binary(), "--lsp", "--stdio"]

    def version(self):
        return "TypeScript " + cs.first_line([self.binary(), "--version"])


class Tsrs(Server):
    name, source, language_id = "tsrs", "typescript", "typescript"
    notes = "tsrs, the Rust port of TypeScript 7, at its defaults. Pulled diagnostics."
    fast = "0"

    def binary(self):
        # The npm package's platform binary is taken before its .bin launcher, whose Node process would count as memory.
        native = sorted((TOOLS / "tsrs" / "node_modules" / "@tsrs").glob("*/tsrs"))
        for path in (cs.TSRS, *native, TOOLS / "tsrs" / "node_modules" / ".bin" / "tsrs"):
            if path.exists():
                return str(path)
        return cs.tool(Path("/nonexistent"), "tsrs")

    def setup(self, work, state):
        self.binary()

    def command(self, work):
        return [self.binary(), "--lsp", "--stdio"]

    def env(self, state):
        return dict(super().env(state), TSRS_FAST=self.fast)  # set either way, so that the caller's own does not decide

    def version(self):
        return "tsrs " + cs.first_line([self.binary(), "--version"])


class TsrsFast(Tsrs):
    name = "tsrs-fast"
    notes = "tsrs with its fast preset (`TSRS_FAST=1`). Pulled diagnostics."
    fast = "1"


class Gopls(Server):
    name, source, language_id = "gopls", "go", "go"
    quiet = 1.3
    notes = "Pushed diagnostics; its `diagnosticsDelay` of 1 s is left as it is. Semantic tokens are turned on."
    initialization_options = dict(semanticTokens=True)

    def binary(self):
        return cs.tool(LSP_TOOLS / "bin" / "gopls", "gopls")

    def setup(self, work, state):
        self.binary()
        go = cs.Go()
        go.setup(work)  # a build cache that holds only the standard packages the program imports
        shutil.copytree(go.seed, state / "gocache")

    def command(self, work):
        return [self.binary(), "serve"]

    def env(self, state):
        go = str(Path(cs.tool(cs.GO, "go")).parent)
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"), GOCACHE=str(state / "gocache"),
                           GOPLSCACHE=str(state / "gopls"), PATH=f"{go}:{os.environ['PATH']}")

    def settings(self, section):
        return self.initialization_options if section == "gopls" else None

    def version(self):
        return "gopls " + cs.first_line([self.binary(), "version"]).split()[-1]


class RustAnalyzer(Server):
    name, source, language_id = "rust-analyzer", "rust", "rust"
    notes = ("Its own diagnostics, not those of `cargo check`, which run on save; the ones it marks experimental are turned on, "
             "which an unknown field is among. `cargo check` runs once at the start and counts in cold_ready and memory.")
    initialization_options = dict(diagnostics=dict(experimental=dict(enable=True)))

    def binary(self):
        # rustup installs a proxy of this name that fails while the component is missing.
        found = subprocess.run(["rustup", "which", "rust-analyzer"], capture_output=True, text=True) if shutil.which("rustup") else None
        path = found.stdout.strip() if found and not found.returncode else shutil.which("rust-analyzer")
        if not path or subprocess.run([path, "--version"], capture_output=True).returncode:
            raise Skip("rust-analyzer not installed")
        return path

    def setup(self, work, state):
        self.binary()
        cs.tool(Path("/nonexistent"), "cargo")

    def command(self, work):
        return [self.binary()]

    def settings(self, section):
        return self.initialization_options

    def version(self):
        return cs.first_line([self.binary(), "--version"])


class Dart(Server):
    name, source, language_id = "dart", "dart", "dart"
    notes = "Pushed diagnostics, without a debounce."

    def command(self, work):
        return [cs.tool(cs.DART, "dart"), "language-server", "--protocol=lsp", f"--cache={work.parent / 'state' / 'dart'}"]

    def setup(self, work, state):
        cs.Dart("kernel").setup(work)

    def version(self):
        return cs.Dart("kernel").version()


class CSharp(Server):
    name, source, language_id = "csharp", "csharp", "csharp"
    notes = "csharp-ls, which serves Roslyn's analyses. The project is restored beforehand."

    def binary(self):
        return cs.tool(LSP_TOOLS / "csharp-ls" / "csharp-ls", "csharp-ls")

    def setup(self, work, state):
        self.binary()
        cs.CSharp().setup(work)

    def command(self, work):
        return [self.binary()]

    def env(self, state):
        dotnet = Path(cs.tool(cs.DOTNET, "dotnet")).resolve().parent
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"), DOTNET_ROOT=str(dotnet), PATH=f"{dotnet}:{os.environ['PATH']}")

    def version(self):
        first = cs.first_line([self.binary(), "--version"], self.env(Path(tempfile.gettempdir())))
        return first.replace("csharp-ls, ", "csharp-ls ")


class Swift(Server):
    name, source, language_id = "swift", "swift", "swift"
    quiet = 1.3
    saves = ("signature_diag",)
    notes = ("SourceKit-LSP on a SwiftPM package made of the generated sources, with its background indexing. It reads the "
             "program's other files from the disk, so signature_diag saves the edited one.")

    def binary(self):
        return cs.tool(cs.SWIFTC.parent / "sourcekit-lsp", "sourcekit-lsp")

    def setup(self, work, state):
        self.binary()
        (work / "Package.swift").write_text('// swift-tools-version:5.9\nimport PackageDescription\n\nlet package = Package(\n'
                                            '    name: "app",\n    targets: [.executableTarget(name: "app", path: "src")]\n)\n')

    def command(self, work):
        return [self.binary()]

    def env(self, state):
        path = Path(self.binary()).resolve().parent
        return dict(cs.Swift("build").env(None), XDG_CACHE_HOME=str(state / "cache"), PATH=f"{path}:{os.environ['PATH']}")

    def version(self):
        return cs.Swift("build").version()


class Tsc6(Server):
    name, source, language_id = "tsc6", "typescript", "typescript"
    notes = "typescript-language-server over TypeScript 6's tsserver. Pushed diagnostics, with that server's debounce."
    MODULES = LSP_TOOLS / "typescript-language-server" / "node_modules"

    def binary(self):
        return cs.tool(self.MODULES / ".bin" / "typescript-language-server", "typescript-language-server")

    def setup(self, work, state):
        self.binary()
        library = next((p for p in (self.MODULES / "typescript" / "lib", cs.TS_MODULES / "typescript6" / "lib")
                        if (p / "tsserver.js").exists()), None)
        if not library:
            raise Skip("TypeScript 6 not installed")
        self.library = library
        self.initialization_options = dict(tsserver=dict(path=str(library / "tsserver.js")), disableAutomaticTypingAcquisition=True)

    def command(self, work):
        return [self.binary(), "--stdio"]

    def version(self):
        package = json.loads((self.library.parent / "package.json").read_text())
        return f"typescript-language-server {cs.first_line([self.binary(), '--version'])}, TypeScript {package['version']}"


class Haxe(Server):
    name, source, language_id = "haxe", "haxe", "haxe"
    quiet = 1.3
    notes = ("haxe-language-server, from the VS Code extension vshaxe, over stock Haxe's compiler server. It diagnoses "
             "a file when it is saved, so the edits of the diagnostics scenarios are.")
    SERVER = LSP_TOOLS / "vshaxe" / "extension" / "bin" / "server.js"
    configuration = dict(haxe=dict(enableDiagnostics=True))
    saves = ("body_diag", "signature_diag")

    def setup(self, work, state):
        if not self.SERVER.exists():
            raise Skip("haxe-language-server not installed")
        haxe = cs.tool(cs.HAXE, "haxe")
        self.initialization_options = dict(
            displayServerConfig=dict(path=haxe, env={}, arguments=[], print=dict(completion=False, reusing=False), useSocket=True),
            displayArguments=["-cp", "src", "-m", "Main", "--js", "out.js"],
            haxelibConfig=dict(executable="haxelib"), sendMethodResults=False)

    def command(self, work):
        return ["node", str(self.SERVER), "--stdio"]

    def env(self, state):
        return cs.hl_env(XDG_CACHE_HOME=str(state / "cache"))

    def version(self):
        package = json.loads((self.SERVER.parent.parent / "package.json").read_text())
        return f"vshaxe {package['version']}, " + cs.Haxe("js", "build").version()


class Zls(Server):
    name, source, language_id = "zls", "zig", "zig"
    quiet = 1.3
    saves = ("body_diag", "error_edit_tokens", "signature_diag")
    notes = ("ZLS itself reports syntax errors; type errors come from its build-on-save, which runs the project's `check` step "
             "in the Zig compiler, so the edits of the diagnostics scenarios are saved.")

    def binary(self):
        installed = sorted(LSP_TOOLS.glob("zls-*/zls"))
        return str(installed[-1]) if installed else cs.tool(Path("/nonexistent"), "zls")

    def setup(self, work, state):
        self.binary()
        self.zig = cs.tool(cs.ZIG, "zig")

    def command(self, work):
        return [self.binary()]

    def env(self, state):
        path = Path(cs.tool(cs.ZIG, "zig")).resolve().parent
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"), ZIG_GLOBAL_CACHE_DIR=str(state / "zig-cache"),
                           PATH=f"{path}:{os.environ['PATH']}")

    def settings(self, section):
        options = dict(zig_exe_path=self.zig, enable_build_on_save=True)
        return options.get(section.removeprefix("zls.")) if section else None

    def version(self):
        return "ZLS " + cs.first_line([self.binary(), "--version"])


class NimLangServer(Server):
    name, source, language_id = "nimlangserver", "nim", "nim"
    quiet = 1.3
    saves = ("body_diag", "signature_diag")
    unsupported = dict(signature_diag="it checks only the saved file, so the open one keeps its error until it is saved again")
    notes = ("Over nimsuggest, with the project's main module mapped. Pushed diagnostics, from checking a file when it is "
             "opened, changed or saved; its check of the whole project on save cancels that one, and is turned off.")

    def binary(self):
        installed = sorted(LSP_TOOLS.glob("nimlangserver-*/nimlangserver"))
        return str(installed[-1]) if installed else cs.tool(Path("/nonexistent"), "nimlangserver")

    def setup(self, work, state):
        self.binary()
        self.nim = Path(cs.tool(cs.NIM, "nim")).resolve().parent

    def command(self, work):
        return [self.binary(), "--stdio"]

    def env(self, state):
        path = Path(cs.tool(cs.NIM, "nim")).resolve().parent
        (state / "tmp").mkdir(exist_ok=True)  # where it keeps the unsaved texts nimsuggest reads
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"), TMPDIR=str(state / "tmp"), HOME=str(state / "home"),  # nimble's cache
                           PATH=f"{path}:{os.environ['PATH']}")

    def settings(self, section):
        return dict(nimsuggestPath=str(self.nim / "nimsuggest"), autoCheckFile=True, autoCheckProject=False,
                    projectMapping=[dict(projectFile="src/main.nim", fileRegex=r".*\.nim")]) if section == "nim" else None

    def version(self):
        nim = cs.Nim("build").version()
        return f"nimlangserver {cs.first_line([self.binary(), '--version'])}, {nim}"


class CMakeJosetr(Server):
    name, source, language_id = "cmake-josetr", "cmake", "cmake"
    torture_only = True
    DLL = TOOLS / "cmake-josetr" / "extension" / "LSP" / "CMake.LSP.dll"
    PKG = TOOLS / "cmake-josetr" / "extension" / "package.json"
    unsupported = dict(signature_diag="emits syntax/structure diagnostics only, not undefined-command errors")
    notes = ("josetr.cmake-language-support-vscode (CMake.LSP.dll on .NET with DOTNET_ROLL_FORWARD=Major, "
             "bridged from --socket=<port> to stdio). Pushed syntax diagnostics; range semantic tokens.")

    def binary(self):
        if not self.DLL.exists():
            raise Skip("cmake-josetr not installed")
        return cs.tool(cs.DOTNET, "dotnet")

    def setup(self, work, state):
        self.binary()

    def command(self, work):
        return [sys.executable, "-u", "-c", _SOCKET_BRIDGE, self.binary(), str(self.DLL)]

    def env(self, state):
        dotnet = Path(cs.tool(cs.DOTNET, "dotnet")).resolve().parent
        return cs.base_env(
            XDG_CACHE_HOME=str(state / "cache"),
            DOTNET_ROOT=str(dotnet),
            DOTNET_ROLL_FORWARD="Major",
            PATH=f"{dotnet}:{os.environ['PATH']}",
        )

    def version(self):
        pkg = json.loads(self.PKG.read_text()) if self.PKG.exists() else {}
        return f"josetr.cmake-language-support {pkg.get('version', '?')}"


class Zena(Server):
    name, source, language_id = "zena", "zena", "zena"
    notes = ("Zena's built-in `zena lsp`: pushed diagnostics and no semantic tokens. The compiler's once-per-install "
             "precompile is done beforehand.")
    unsupported = dict(
        completion="it gives no items for a `b.` that the next line continues (`b.acc = ...`), only once the statement is ended",
        hover="over the `b` that begins `b.value + ...` it gives that expression's type, `i32`, not `Holder`",
        signature_diag="it does not check an open file again when a file it imports changes, only once that file is edited")
    hover_expect = "i32"  # see `unsupported["hover"]`: the torture suite still needs an answer to verify
    SEED = ROOT / "out" / "zena-lsp-cache"

    def binary(self):
        found = next((p for p in (TOOLS / "zena" / "zena", TOOLS / "zena" / "bin" / "zena") if p.is_file()), None)
        return str(found) if found else cs.tool(Path("/nonexistent"), "zena")

    def setup(self, work, state):
        # An empty cache makes zena precompile its own compiler (many seconds and gigabytes) before it reads a message,
        # as installing it would. The seed holds only that and the standard library; each session gets a copy.
        subprocess.run([self.binary(), "lsp"], cwd=state, env=cs.base_env(ZENA_CACHE_DIR=str(self.SEED)),
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=True)
        shutil.copytree(self.SEED, state / "zena-cache")

    def command(self, work):
        return [self.binary(), "lsp"]

    def env(self, state):
        return cs.base_env(XDG_CACHE_HOME=str(state / "cache"), ZENA_CACHE_DIR=str(state / "zena-cache"))

    def version(self):
        return cs.first_line([self.binary(), "--version"])


SERVERS = [Haxeon(), Tsgo(), Tsrs(), TsrsFast(), Gopls(), RustAnalyzer(), Dart(), CSharp(), Swift(), Tsc6(), Haxe(),
           Zls(), NimLangServer(), CMakeJosetr(), Zena()]


# --- Processes and memory ---

class ProcessTree:
    """What compile-speed's Cgroup gives, where there is no systemd user session: the server's descendants, from /proc."""

    def __init__(self, process):
        self.process = process

    def pids(self):
        children = collections.defaultdict(list)
        for stat in Path("/proc").glob("[0-9]*/stat"):
            try:
                children[int(stat.read_text().rpartition(")")[2].split()[1])].append(int(stat.parent.name))
            except (OSError, IndexError, ValueError):
                pass
        found = [self.process.pid]
        for pid in found:
            found += children[pid]
        return found

    def cpu(self):
        total = 0
        for pid in self.pids():
            try:
                fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
                total += int(fields[11]) + int(fields[12])
            except (OSError, IndexError):
                pass
        return total / os.sysconf("SC_CLK_TCK")

    def stop(self):
        for pid in reversed(self.pids()):
            try:
                os.kill(pid, 9)
            except OSError:
                pass
        self.process.wait()


class ScopeTree(ProcessTree):
    """The server's systemd scope, which also holds the processes it detached."""

    def __init__(self, process, unit):
        super().__init__(process)
        self.scope = cs.Cgroup(unit, process)

    def pids(self):
        try:
            return [int(pid) for pid in (self.scope.cgroup / "cgroup.procs").read_text().split()]
        except OSError:
            return []

    def cpu(self):
        return cs.read_kv(self.scope.cgroup / "cpu.stat").get("usage_usec", 0) / 1e6

    def stop(self):
        self.scope.stop()


def has_scopes():
    return bool(shutil.which("systemd-run")) and not subprocess.run(
        ["systemd-run", "--user", "--scope", "--quiet", "--", "true"], capture_output=True).returncode


class Memory(threading.Thread):
    """Polls the resident memory (VmRSS) of a tree's processes together, every 20 ms, for its peak."""

    def __init__(self, tree):
        super().__init__(daemon=True)
        self.tree, self.peak, self.done = tree, 0, threading.Event()
        self.start()

    def resident(self):
        pages = 0
        for pid in self.tree.pids():
            try:
                pages += int(Path(f"/proc/{pid}/statm").read_text().split()[1])
            except (OSError, IndexError):
                pass
        return pages * os.sysconf("SC_PAGE_SIZE") / 2**20

    def run(self):
        while not self.done.wait(0.02):
            self.peak = max(self.peak, self.resident())


# --- A session ---

class Session:
    """One editor session with one server; `times` and `reasons` are what its scenarios gave, by name."""

    def __init__(self, server, program, work, state, scoped, a):
        self.server, self.program, self.work, self.a = server, program, work, a
        self.times, self.reasons, self.how = collections.defaultdict(list), {}, {}
        self.texts, self.versions = {}, {}
        self.k = 0  # the last literal used: no two edits of a session leave the same text
        self.unit, self.holder = work / program.unit, work / program.holder
        self.log = open(state / "server.log", "wb", buffering=0)  # what it writes to stderr or tells the editor
        # The shell waits in its scope for a line, so that the clock starts at the server's own start.
        command = ["bash", "-c", 'read -r; exec "$@"', "server", *server.command(work)]
        unit = cs.scope_unit().replace("compile-bench", "lsp-bench")
        process = subprocess.Popen((cs.scope_prefix(unit) if scoped else []) + command, cwd=work, env=server.env(state),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log)
        self.tree = ScopeTree(process, unit) if scoped else ProcessTree(process)
        self.memory = Memory(self.tree)
        self.client = Client(process, server.settings, self.log)

    # The editor's side

    def document(self, path):
        return dict(uri=path.as_uri())

    def open(self, path):
        self.texts[path], self.versions[path] = path.read_text(), 1
        self.client.notify("textDocument/didOpen", dict(textDocument=dict(
            self.document(path), languageId=self.server.language_id, version=1, text=self.texts[path])))

    def edit(self, path, text):
        """Gives the open document another text; returns when the edit was sent."""
        self.versions[path] += 1
        changes = [change(self.texts[path], text) if self.incremental else dict(text=text)]
        params = dict(textDocument=dict(self.document(path), version=self.versions[path]), contentChanges=changes)
        self.texts[path] = text
        start = time.perf_counter()
        self.client.notify("textDocument/didChange", params)
        return start

    def save(self, path, scenario):
        """Saves a document, as the editor does and its file watcher then reports, for a server that needs it in `scenario`."""
        if scenario in self.server.saves:
            path.write_text(self.texts[path])
            self.client.notify("textDocument/didSave", dict(textDocument=self.document(path)))
            self.client.notify("workspace/didChangeWatchedFiles", dict(changes=[dict(self.document(path), type=2)]))

    def next_k(self):
        self.k += 1
        return self.k

    def settle(self, cap=None):
        """Waits until the server has done nothing for its `quiet` time; returns whether it did within `cap` seconds."""
        deadline = time.perf_counter() + (cap or self.a.timeout)
        step, used, idle = 0.1, self.tree.cpu(), 0.0
        while idle < self.server.quiet:
            if time.perf_counter() > deadline:
                return False
            if self.client.closed:
                raise Died(f"the server left: {self.client.closed}")
            began = time.perf_counter()
            time.sleep(step)
            now = self.tree.cpu()
            busy = (now - used) / (time.perf_counter() - began) > 0.05 or self.client.progress
            idle, used = 0.0 if busy else idle + step, now
        return True

    def errors_pulled(self, path):
        identifiers, items, at = list(dict.fromkeys(self.client.pull_identifiers)), [], None
        for identifier in identifiers:
            params = dict(textDocument=self.document(path), **({"identifier": identifier} if identifier else {}))
            result, at = self.client.request("textDocument/diagnostic", params, self.a.timeout)
            items += (result or {}).get("items", [])
        return [d for d in items if d.get("severity", ERROR) == ERROR], at

    def wait_errors(self, path, since, wanted, what):
        """When the errors reported for the document after `since` first satisfied `wanted`. A server that offers pulled
        diagnostics is asked for them, and asked again while its answer is not that; another one's pushes are awaited."""
        client, deadline = self.client, time.perf_counter() + self.a.timeout
        if client.pull_identifiers:
            while True:
                errors, at = self.errors_pulled(path)
                if wanted(errors):
                    return at
                if time.perf_counter() > deadline:
                    raise Failure(f"no {what} within {self.a.timeout:g} s")
                time.sleep(0.01)
        key, version = os.path.realpath(path), self.versions[path]

        def pushed():
            for at, of, diagnostics in client.published[key]:
                if at > since and of in (None, version) and wanted([d for d in diagnostics if d.get("severity", ERROR) == ERROR]):
                    return at
        return client.wait(pushed, self.a.timeout, what)

    def in_helper(self, errors):
        return any(d["range"]["start"]["line"] == self.program.helper_line for d in errors)

    def tokens(self, method):
        """The number of semantic tokens a request by `method` gives, and when they arrived."""
        params = dict(textDocument=self.document(self.unit))
        if method == "range":
            params["range"] = dict(start=dict(line=0, character=0), end=position(self.texts[self.unit], len(self.texts[self.unit])))
        elif method == "full/delta":
            params["previousResultId"] = self.token_result
        result, at = self.client.request(f"textDocument/semanticTokens/{method}", params, self.a.timeout)
        result = result or {}
        if "edits" in result:
            data = list(self.token_data)
            for e in sorted(result["edits"], key=lambda e: -e["start"]):
                data[e["start"]:e["start"] + e["deleteCount"]] = e.get("data", [])
        else:
            data = result.get("data", [])
        self.token_result, self.token_data = result.get("resultId"), data
        return len(data) // 5, at

    # The scenarios

    def initialize(self):
        folder = dict(uri=self.work.as_uri(), name="bench")
        options = self.server.initialization_options
        result, _ = self.client.request("initialize", dict(
            processId=os.getpid(), clientInfo=dict(name="lsp-speed"), rootUri=folder["uri"], rootPath=str(self.work),
            workspaceFolders=[folder], capabilities=client_capabilities(),
            **({"initializationOptions": options} if options else {})), self.a.timeout)
        offered = self.capabilities = result["capabilities"]
        sync = offered.get("textDocumentSync", 0)
        self.incremental = (sync.get("change", 0) if isinstance(sync, dict) else sync) == 2
        semantic = offered.get("semanticTokensProvider") or {}
        full = semantic.get("full")
        self.token_methods = (["full"] if full else []) + (["full/delta"] if isinstance(full, dict) and full.get("delta") else [])
        if not self.token_methods and semantic.get("range"):
            self.token_methods = ["range"]
        if offered.get("diagnosticProvider"):
            self.client.pull_identifiers.append(offered["diagnosticProvider"].get("identifier"))
        self.client.notify("initialized", {})
        if self.server.configuration:
            self.client.notify("workspace/didChangeConfiguration", dict(settings=self.server.configuration))

    def cold(self):
        self.tree.process.stdin.write(b"\n")
        self.tree.process.stdin.flush()
        start = time.perf_counter()
        self.initialize()
        self.open(self.unit)
        first = None
        if self.token_methods:
            method, deadline = self.token_methods[0], start + self.a.timeout
            while first is None:
                count, at = self.tokens(method)
                if count:
                    first = count
                    self.times["cold_tokens"].append(at - start)
                    self.how["cold_tokens"] = method
                elif time.perf_counter() > deadline:
                    self.reasons["cold_tokens"] = f"no semantic tokens within {self.a.timeout:g} s"
                    break
                else:
                    time.sleep(0.02)
        else:
            self.reasons["cold_tokens"] = "unsupported: the server has no semantic tokens"
        clean = self.wait_errors(self.unit, start, lambda errors: not errors, "clean diagnostics") \
            if self.client.pull_identifiers else None
        self.ready(start, clean)
        if self.token_methods:
            self.baseline, _ = self.tokens(self.token_methods[0])
            if not self.baseline:
                raise Failure("no semantic tokens once the project was loaded")
            if first is not None and first < 0.98 * self.baseline:
                self.how["cold_partial"] = f"{first} of the {self.baseline} tokens it gives once loaded"

    def ready(self, start, clean):
        """cold_ready: the later of the last progress report's end and the open file's first clean diagnostics, pulled
        (`clean`) or pushed. A server that says neither (it reports nothing for a file without errors) is ready when it
        stops working."""
        client, key = self.client, os.path.realpath(self.unit)
        if not self.settle():
            self.reasons["cold_ready"] = f"still working after {self.a.timeout:g} s"
            return
        idle_at = time.perf_counter() - self.server.quiet
        signs = [("progress", client.progress_end)] if client.progress_end else []
        with client.changed:
            pushes = list(client.published[key])
        if client.pull_identifiers:
            errors, _ = self.errors_pulled(self.unit)
        else:
            errors = [d for d in pushes[-1][2] if d.get("severity", ERROR) == ERROR] if pushes else []
        if errors:
            self.reasons["cold_ready"] = f"errors in a program without any: {errors[0]['message'][:200]}"
            return
        for at, _, diagnostics in reversed(pushes if clean is None else []):
            if any(d.get("severity", ERROR) == ERROR for d in diagnostics):
                break
            clean = at
        if clean:
            signs.append(("diagnostics", clean))
        by, at = max(signs, key=lambda sign: sign[1]) if clean or client.progress_end else ("idle", idle_at)
        self.how["cold_ready"] = by
        self.times["cold_ready"].append(at - start)

    def repeat(self, once):
        """Runs once(measured) for the warm-up and each measured edit, settled before each."""
        for n in range(self.a.warmup + self.a.edits):
            self.settle()
            once(n >= self.a.warmup)

    def record(self, name, seconds, measured):
        if measured:
            self.times[name].append(seconds)

    def check_tokens(self, count):
        # The edits keep the program's structure, so the tokens are those of the settled program, less a few in a function
        # whose expression is replaced by a string.
        if count < 0.9 * self.baseline:
            raise Failure(f"{count} semantic tokens, where the settled program has {self.baseline}")

    def check_fresh(self):
        """Fails for a server that answers with the tokens of an older text: a line put before the first moves them all."""
        method, before = self.token_methods[0], self.token_data[0]
        self.edit(self.unit, "\n" + self.program.text(self.next_k()))
        self.tokens(method)
        if not self.token_data or self.token_data[0] != before + 1:
            raise Failure("semantic tokens of the text before the edit")
        self.edit(self.unit, self.program.text(self.next_k()))
        self.tokens(method)

    def body_tokens(self):
        if not self.token_methods:
            raise Unsupported("unsupported: the server has no semantic tokens")
        self.check_fresh()
        for method in self.token_methods:
            def once(measured):
                start = self.edit(self.unit, self.program.text(self.next_k()))
                count, at = self.tokens(method)
                self.check_tokens(count)
                self.record("body_tokens_" + ("delta" if method == "full/delta" else method), at - start, measured)
            if method == "full/delta" and not self.token_result:
                continue
            self.repeat(once)

    def body_diag(self):
        def once(measured):
            k = self.next_k()
            start = self.edit(self.unit, self.program.text(k, error=k))
            self.save(self.unit, "body_diag")
            at = self.wait_errors(self.unit, start, self.in_helper, "error for the type error")
            self.record("body_diag", at - start, measured)
            self.settle()
            start = self.edit(self.unit, self.program.text(k))
            self.save(self.unit, "body_diag")
            at = self.wait_errors(self.unit, start, lambda errors: not errors, "clean diagnostics after the revert")
            self.record("body_diag_clear", at - start, measured)
        self.repeat(once)

    def error_edit_tokens(self):
        if not self.token_methods:
            raise Unsupported("unsupported: the server has no semantic tokens")
        start = self.edit(self.unit, self.program.text(self.next_k(), error=0))
        self.save(self.unit, "error_edit_tokens")
        self.wait_errors(self.unit, start, self.in_helper, "error for the type error")

        def once(measured):
            start = self.edit(self.unit, self.program.text(self.next_k(), error=0))
            count, at = self.tokens(self.token_methods[0])
            self.check_tokens(count)
            self.record("error_edit_tokens", at - start, measured)
        self.repeat(once)
        # The error is still there: the tokens were not those of a program the server took for a correct one.
        self.wait_errors(self.unit, 0 if self.client.pull_identifiers else start, self.in_helper, "error after the edits")

    def completion(self):
        def once(measured):
            k = self.next_k()
            self.edit(self.unit, self.program.text(k))
            self.settle()
            is_cmake = self.program.source == "cmake"
            line = "Holder" if is_cmake else "b."
            context = dict(triggerKind=1) if is_cmake else dict(triggerKind=2, triggerCharacter=".")
            text = self.program.text(k, line=line)
            start = self.edit(self.unit, text)
            caret = text.index("\n", self.program.anchor.end())
            result, at = self.client.request("textDocument/completion", dict(
                textDocument=self.document(self.unit), position=position(text, self.shifted(text, line + "\n")),
                context=context), self.a.timeout)
            items = result.get("items", []) if isinstance(result, dict) else result or []
            names = {re.match(r"\W*(\w*)", i.get("filterText") or i["label"])[1] for i in items} | {
                re.match(r"\W*(\w*)", i["label"])[1] for i in items}
            missing = [m for m in self.program.members if m not in names]
            if missing:
                raise Failure(f"completion of {len(items)} items without {', '.join(missing)}")
            self.record("completion", at - start, measured)
            self.edit(self.unit, self.program.text(k))
        self.repeat(once)

    def shifted(self, text, line):
        """The offset of the end of the inserted statement `line` (which ends in a newline) in the middle unit's `text`."""
        return text.index("\n" + self.program.anchor[1] + line) + 1 + len(self.program.anchor[1]) + len(line) - 1

    def at(self, method, pattern):
        """Asks `method` about the name `pattern` finds in the settled text; returns the result and its time. The edit before
        it, untimed, keeps the answer from being the one given before."""
        text = self.program.text(self.next_k())
        self.edit(self.unit, text)
        self.settle()
        match = re.search(pattern, text)
        if not match:
            raise Failure(f"{method} target pattern {pattern!r} not found in {self.unit}")
        start = time.perf_counter()
        result, at = self.client.request(method, dict(textDocument=self.document(self.unit),
                                                      position=position(text, match.start())), self.a.timeout)
        return result, at - start

    def definition(self):
        want = os.path.realpath(self.work / self.program.callee)
        pattern = r"helper_\d+(?=\(acc\b)" if self.program.source == "cmake" else r"[hH]elper\d*(?=\(acc\))"

        def once(measured):
            result, seconds = self.at("textDocument/definition", pattern)
            places = [(path_of(p.get("targetUri") or p["uri"]), (p.get("targetSelectionRange") or p["range"])["start"]["line"])
                      for p in (result if isinstance(result, list) else [result] if result else [])]
            if (want, self.program.callee_line) not in places:
                raise Failure(f"definition gave {places or 'nothing'}, not {self.program.callee}:{self.program.callee_line + 1}")
            self.record("definition", seconds, measured)
        self.repeat(once)

    def hover(self):
        pattern = r"HolderLocal_\d+(?=\(b\b)" if self.program.source == "cmake" else r"(?<=acc = \()b\."

        def once(measured):
            result, seconds = self.at("textDocument/hover", pattern)
            contents = json.dumps((result or {}).get("contents") or "")
            if "Holder" not in contents:
                raise Failure(f"hover over a Holder gave {contents[:120]}")
            self.record("hover", seconds, measured)
        self.repeat(once)

    def signature_diag(self):
        scratch = self.work.parent / "scratch"
        self.open(self.holder)

        def once(measured):
            k = self.next_k()
            holder, field = self.program.holder_with_field(k, scratch)
            start = self.edit(self.unit, self.program.text(k, line=self.program.use(field)))
            self.save(self.unit, "signature_diag")
            self.wait_errors(self.unit, start, bool, "error for a field that is not declared yet")
            self.settle()
            start = self.edit(self.holder, holder)
            self.save(self.holder, "signature_diag")
            at = self.wait_errors(self.unit, start, lambda errors: not errors, "clean diagnostics once the field is declared")
            self.record("signature_diag", at - start, measured)
        self.repeat(once)

    def run(self):
        """Runs every scenario. One that fails leaves its reason, and the next starts from the unedited program."""
        try:
            self.cold()
            for name in LATENCIES[2:]:
                try:
                    if name in self.server.unsupported:
                        raise Unsupported("unsupported: " + self.server.unsupported[name])
                    getattr(self, name)()
                except Died:
                    raise
                except Failure as e:
                    self.reasons[name] = str(e)
                self.edit(self.unit, self.program.text(self.next_k()))
                self.save(self.unit, name)
                if name == "signature_diag" and self.holder in self.texts:
                    self.edit(self.holder, self.program.holder_base)
                    self.save(self.holder, "signature_diag")
                self.settle()
            self.times["resident_mib"].append(self.memory.resident())
            self.times["peak_mib"].append(max(self.memory.peak, self.memory.resident()))
        except Failure as e:
            for name in LATENCIES + MEMORY:
                if not self.times[name]:
                    self.reasons.setdefault(name, str(e))
        self.how["diagnostics"] = "pull" if self.client.pull_identifiers else "push"

    def close(self):
        try:
            if not self.client.closed:
                self.client.request("shutdown", None, 5)
                self.client.notify("exit", None)
                self.tree.process.wait(5)
        except (Failure, subprocess.TimeoutExpired):
            pass
        self.memory.done.set()
        self.tree.stop()
        self.log.close()


# --- The results ---

def combine(sessions):
    """One row's numbers from its sessions: the median of each metric's samples in all of them, or why it has none."""
    metrics, reasons, how = {}, {}, {}
    for s in sessions:
        reasons.update({name: reason for name, reason in s.reasons.items() if name not in reasons})
        how.update(s.how)
    # A cold time rests on answers that only the warm scenarios put to the test.
    for cold, warm in (("cold_tokens", "body_tokens"), ("cold_ready", "body_diag")):
        if warm in reasons:
            reasons.setdefault(cold, f"{warm} failed: {reasons[warm]}")
    for name in LATENCIES + EXTRA + MEMORY:
        samples = [value for s in sessions for value in s.times[name]]
        if name in MEMORY:
            metrics[name] = round(statistics.median(samples), 1) if samples else None
        elif samples and name not in reasons:
            metrics[name] = round(statistics.median(samples) * 1000, 2)
    ways = {way: metrics[key] for way in ("full", "delta", "range") if (key := f"body_tokens_{way}") in metrics}
    if ways and "body_tokens" not in reasons:
        how["body_tokens"] = min(ways, key=ways.get)
        metrics["body_tokens"] = ways[how["body_tokens"]]
    for name in LATENCIES + MEMORY:
        if metrics.get(name) is None:
            metrics[name] = None
            reasons.setdefault(name, "not measured")
    samples = {name: [round(v if name in MEMORY else v * 1000, 2) for s in sessions for v in s.times[name]]
               for name in LATENCIES + EXTRA + ["body_tokens_range"] + MEMORY}
    return dict(metrics=metrics, reasons=reasons, how=how, samples={k: v for k, v in samples.items() if v})


def cell(row, name):
    value = row["metrics"][name]
    if value is None:
        return "n/a" if row["reasons"][name].startswith("unsupported") else "failed"
    return f"{value:.0f}" if name in MEMORY or value >= 100 else f"{value:.1f}"


def markdown(report):
    out = [f"Medians of {report['runs']} sessions with {report['edits']} edits of each kind in each, on {report['machine']['cpu']} "
           f"({report['machine']['cores']} CPUs). Times in ms, resident memory in MiB.\n"]
    for size in report["sizes"]:
        rows = [r for r in report["results"] if r["units"] == size]
        measured = [r for r in rows if r["status"] != "skip" and "metrics" in r]
        out.append(f"### {size} units\n")
        if measured:
            head = ["server"] + LATENCIES + MEMORY
            out.append("| " + " | ".join(head) + " |\n|---|" + "---:|" * (len(head) - 1))
            order = sorted(measured, key=lambda r: (r["metrics"]["body_tokens"] is None, r["metrics"]["body_tokens"] or 0))
            out += ["| " + " | ".join([r["entry"]] + [cell(r, name) for name in head[1:]]) + " |" for r in order]
            out.append("")
        for r in rows:
            if r["status"] == "skip":
                out.append(f"- {r['entry']}: skipped, {r['detail']}")
            elif "metrics" not in r:
                out.append(f"- {r['entry']}: failed, {r['detail']}")
            else:
                out += [f"- {r['entry']} {name}: {reason}" for name, reason in r["reasons"].items()]
                if "cold_partial" in r["how"]:
                    out.append(f"- {r['entry']} cold_tokens: the first answer had {r['how']['cold_partial']}")
        out.append("")
    return "\n".join(out)


def measure(server, size, tree, lines, work_root, scoped, a):
    row = dict(entry=server.name, units=size, lines=lines, load=os.getloadavg()[0], notes=server.notes)
    program, sessions = Program(server.source, size, tree), []
    try:
        for n in range(a.runs):
            home = work_root / f"run-{size}" / f"{server.name}-{n}"
            work, state = home / "project", home / "state"
            state.mkdir(parents=True)
            shutil.copytree(tree, work)
            server.setup(work, state)
            session = Session(server, program, work, state, scoped, a)
            try:
                session.run()
            finally:
                session.close()
            sessions.append(session)
            if not a.keep_work:
                shutil.rmtree(home, ignore_errors=True)
        row.update(combine(sessions))
        row["status"] = "ok" if all(r.startswith("unsupported") for r in row["reasons"].values()) else "partial"
    except Skip as e:
        row.update(status="skip", detail=str(e))
    except (RuntimeError, subprocess.CalledProcessError, OSError, Failure) as e:
        row.update(status="fail", detail=str(e))
    return row


def main():
    # Delegate `--mode torture` directly to torture.py so both `run.py --mode torture ...`
    # and `torture.py ...` share one CLI and one set of Server adapters.
    raw_argv = sys.argv[1:]
    for idx, arg in enumerate(raw_argv):
        if arg == "--mode" and idx + 1 < len(raw_argv) and raw_argv[idx + 1] == "torture":
            sys.modules.setdefault("run", sys.modules[__name__])
            import torture
            sys.exit(torture.run_cli(raw_argv[:idx] + raw_argv[idx + 2:]))
        if arg == "--mode=torture":
            sys.modules.setdefault("run", sys.modules[__name__])
            import torture
            sys.exit(torture.run_cli(raw_argv[:idx] + raw_argv[idx + 1:]))

    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mode", choices=("bench", "torture"), default="bench",
                    help="bench (default latency/memory benchmark) or torture (6-scenario stress suite via torture.py)")
    ap.add_argument("--sizes", default="1000", help="comma list of unit counts (about 80 lines per unit), such as 100,1000")
    ap.add_argument("--only", help="comma list of server names; default every installed one")
    ap.add_argument("--runs", type=int, default=3, help="sessions per server, each with a new process and empty caches")
    ap.add_argument("--edits", type=int, default=5, help="measured edits or requests of each kind in a session")
    ap.add_argument("--warmup", type=int, default=1, help="discarded edits of each kind before them")
    ap.add_argument("--timeout", type=float, default=120, help="seconds to wait for one answer")
    ap.add_argument("--out", default=str(ROOT / "out" / "lsp-speed.json"), help="the JSON results")
    ap.add_argument("--markdown", help="also write the Markdown tables printed at the end to this file")
    ap.add_argument("--keep-work", action="store_true", help="keep the generated projects and the servers' logs, and say where")
    ap.add_argument("--list", action="store_true", help="list server names, and whether each is installed")
    a = ap.parse_args()
    if a.runs < 1 or a.edits < 1 or a.warmup < 0:
        ap.error("--runs and --edits are at least 1 and --warmup at least 0")
    if a.list:
        for server in SERVERS:
            with tempfile.TemporaryDirectory(prefix="lsp-speed-") as scratch:
                try:
                    getattr(server, "binary", lambda: server.command(Path(scratch)))()
                    if server.name == "haxe" and not server.SERVER.exists():
                        raise Skip("haxe-language-server not installed")
                    print(f"{server.name:16}{server.notes}")
                except Skip as e:
                    print(f"{server.name:16}({e})")
        return
    servers = [s for s in SERVERS if not s.torture_only]
    if a.only:
        names = [name for name in a.only.split(",") if name]
        unknown = set(names) - {s.name for s in SERVERS}
        if unknown:
            sys.exit(f"unknown servers: {', '.join(sorted(unknown))} (see --list)")
        servers = [s for s in SERVERS if s.name in names]
    sizes = [int(size) for size in a.sizes.split(",")]
    if min(sizes) <= gen.GROUP:
        ap.error(f"a size is above {gen.GROUP}, so that the middle unit calls into another package")
    cores, load, scoped = os.cpu_count() or 1, os.getloadavg()[0], has_scopes()
    if load > cores / 4:
        print(f"warning: load average {load:.1f} on {cores} cpus; other work will skew these numbers", file=sys.stderr)
    if not scoped:
        print("warning: no systemd user session; memory leaves out processes a server detaches", file=sys.stderr)
    work_root = Path(tempfile.mkdtemp(prefix="lsp-speed-"))
    report = dict(machine=dict(cpu=cs.cpu_model(), cores=cores,
                               mem_gib=round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30, 1),
                               kernel=platform.release()),
                  date=time.strftime("%Y-%m-%d"), load_start=load, runs=a.runs, edits=a.edits, sizes=sizes, versions={}, results=[])
    try:
        for size in sizes:
            tree = work_root / f"gen-{size}"
            lines = generate_projects(size, tree, sorted({s.source for s in servers}))
            print(f"\n{size} units, load {os.getloadavg()[0]:.1f}\n{'server':15}" + "".join(
                f"{name.replace('_tokens', '_tok').replace('signature', 'sig'):>14}" for name in LATENCIES + MEMORY), flush=True)
            for server in servers:
                row = measure(server, size, tree / server.source, lines[server.source], work_root, scoped, a)
                report["results"].append(row)
                if row["status"] in ("ok", "partial"):
                    report["versions"][server.name] = server.version()
                    print(f"{server.name:15}" + "".join(f"{cell(row, name):>14}" for name in LATENCIES + MEMORY), flush=True)
                    for name, reason in row["reasons"].items():
                        print(f"    {name}: {reason}", flush=True)
                else:
                    print(f"{server.name:15}{row['status']}: {row['detail']}", flush=True)
    finally:
        report["load_end"] = os.getloadavg()[0]
        Path(a.out).parent.mkdir(parents=True, exist_ok=True)
        Path(a.out).write_text(json.dumps(report, indent=2) + "\n")
        if a.keep_work:
            print(f"kept {work_root}")
        else:
            shutil.rmtree(work_root, ignore_errors=True)
    tables = markdown(report)
    print("\n" + tables)
    if a.markdown:
        Path(a.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(a.markdown).write_text(tables)
    print(f"wrote {a.out}")
    sys.exit(1 if any(r["status"] in ("fail", "partial") for r in report["results"]) else 0)


if __name__ == "__main__":
    main()
