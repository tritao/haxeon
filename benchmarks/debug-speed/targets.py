"""The debuggers debug-speed measures: how each one's program is built, how its adapter is started and what it is asked.

Every target debugs the program in programs/<language>/, which has the same functions, locals and statements in each
language. A target whose toolchain or adapter is missing raises Skip from `prepare`."""
import json, os, re, shlex, shutil, socket, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PROGRAMS = HERE / "programs"
sys.path.append(str(HERE.parent / "compile-speed"))  # compile-speed/run.py imports gen; appended, so `run` stays ours
import importlib.util
_spec = importlib.util.spec_from_file_location("compile_speed_run", HERE.parent / "compile-speed" / "run.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)

Skip = cs.Skip
# install-adapters.sh puts dlv, debugpy and netcoredbg here
DEBUG_TOOLS = Path(os.environ.get("DEBUG_SPEED_TOOLS") or cs.TOOLS / "debug")


def run_checked(command, cwd, env=None, what="build"):
    r = subprocess.run(command, cwd=cwd, env=env or cs.base_env(), capture_output=True, text=True)
    if r.returncode:
        lines = (r.stdout + r.stderr).strip().splitlines()
        errors = [line for line in lines if "error" in line.lower()]
        raise RuntimeError(f"{what} failed: {shlex.join(command)}\n" + "\n".join((errors or lines)[-15:]))
    return r.stdout


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def find_program(names, local=()):
    for path in local:
        if path.exists():
            return str(path)
    for name in names:
        if found := shutil.which(name):
            return found
    raise Skip(f"{names[0]} not installed")


def markers(source):
    """The 1-based lines of the breakpoint markers in a workload source."""
    lines = source.read_text().splitlines()
    found = {}
    for name in ("BP_LOOP", "BP_FRAME"):
        at = [i for i, line in enumerate(lines, 1) if line.rstrip().endswith(name)]
        if len(at) != 1:
            raise RuntimeError(f"{source} has {len(at)} lines marked {name}")
        found[name] = at[0]
    return found


def version_of(command, pattern=None, env=None):
    text = cs.first_line(command, env)
    if pattern and (found := re.search(pattern, text)):
        return found.group(0)
    return text


class Target:
    name = None
    language = None
    source_name = None  # under programs/<language>/
    launch_command = "launch"
    struct, array = "snapshot", "window"
    counter_expression = "i"  # weigh's loop index, which proves that each `continue` went one iteration on
    tcp = False
    adapter_process = None  # the adapter's executable, once a session has started
    launch_last = False  # send `launch` after the breakpoints and configurationDone
    notes = ""

    def __init__(self):
        self.work = None
        self.source = None

    def prepare(self, work):
        """Untimed, once per run: checks the tools and builds the program in `work`, which is this target's own."""
        self.work = work
        shutil.copytree(PROGRAMS / self.language, work, dirs_exist_ok=True)
        self.source = work / self.source_name
        self.lines = markers(self.source)
        self.build()

    def build(self):
        pass

    def adapter(self):
        """(argv, environment) of the debug adapter."""
        raise NotImplementedError

    def breakpoint_source(self):
        """The `source` of setBreakpoints."""
        return dict(name=self.source.name, path=str(self.source))

    def launch_arguments(self):
        raise NotImplementedError

    def start_target(self, setup, log):
        """A program the harness starts for the adapter to attach to, or None where the adapter starts it."""
        return None

    def expression(self, variables):
        """What `evaluate` is asked in the BP_FRAME frame, worth 11: `snapshot.id + window[2]`. `variables` are the frame's."""
        return "snapshot.id + window[2]"

    def locate(self, variables):
        """The frame's struct and array variables, by name."""
        named = {v["name"]: v for v in variables}
        return named.get(self.struct), named.get(self.array)

    def debuggee(self):
        """Text of the command line of the program being debugged, for the torture suite to find it."""
        return str(self.binary)

    def version(self):
        return ""


class Gdb(Target):
    """GDB's own DAP server (GDB 14 and later), `gdb -i=dap`. Before GDB 16 `launch` runs the program at once, so the
    breakpoints have to be there first, which DAP allows: its `initialized` event follows `initialize`."""
    launch_last = True

    def gdb(self):
        path = find_program(["gdb"])
        found = re.search(r"(\d+)\.\d+", version_of([path, "--version"]).split(")")[-1])
        if not found or int(found[1]) < 14:
            raise Skip("gdb 14 or later needed for -i=dap")
        return path

    def adapter(self):
        return [self.gdb(), "-q", "-i=dap"], cs.base_env()

    def launch_arguments(self):
        return dict(program=str(self.binary), cwd=str(self.work))

    def version(self):
        return version_of([self.gdb(), "--version"])


class Lldb(Target):
    """LLVM's lldb-dap (lldb-vscode before LLDB 18)."""

    def lldb_dap(self):
        if os.environ.get("LLDB_DAP"):
            return os.environ["LLDB_DAP"]
        names = ["lldb-dap"] + [f"lldb-dap-{n}" for n in range(22, 17, -1)] + ["lldb-vscode"] + \
                [f"lldb-vscode-{n}" for n in range(19, 14, -1)]
        return find_program(names)

    def adapter(self):
        return [self.lldb_dap()], cs.base_env()

    def launch_arguments(self):
        return dict(program=str(self.binary), cwd=str(self.work))

    def version(self):
        lldb = self.lldb_dap().replace("lldb-dap", "lldb").replace("lldb-vscode", "lldb")
        return version_of([lldb if Path(lldb).exists() else self.lldb_dap(), "--version"])


class CProgram:
    language, source_name = "c", "main.c"
    compiler = None

    def build(self):
        cc = find_program([self.compiler])
        self.binary = self.work / "main"
        run_checked([cc, "-g", "-O0", "main.c", "-o", "main"], self.work)
        self.compiler_version = version_of([cc, "--version"])


class CGdb(CProgram, Gdb):
    name, compiler = "c-gdb", "gcc"
    notes = "gcc -g -O0 under gdb's DAP server."

    def version(self):
        return f"{self.compiler_version}; {Gdb.version(self)}"


class CLldb(CProgram, Lldb):
    name, compiler = "c-lldb", "clang"
    notes = "clang -g -O0 under lldb-dap (18 aborts as it exits, after the disconnect)."

    def prepare(self, work):
        self.lldb_dap()
        super().prepare(work)

    def version(self):
        return f"{self.compiler_version}; {Lldb.version(self)}"


class RustProgram:
    language, source_name = "rust", "main.rs"

    def build(self):
        rustc = find_program(["rustc"])
        self.binary = self.work / "main"
        run_checked([rustc, "-g", "-C", "opt-level=0", "main.rs", "-o", "main"], self.work)
        self.compiler_version = version_of([rustc, "--version"])


class RustGdb(RustProgram, Gdb):
    name = "rust-gdb"
    notes = "rustc -g, opt-level 0, under gdb's DAP server with Rust's pretty-printers (rust-gdb)."

    def adapter(self):
        self.gdb()
        return [find_program(["rust-gdb"]), "-q", "-i=dap"], cs.base_env()

    def prepare(self, work):
        self.adapter()
        super().prepare(work)

    def version(self):
        return f"{self.compiler_version}; {Gdb.version(self)}"


class RustLldb(RustProgram, Lldb):
    name = "rust-lldb"
    notes = "rustc -g, opt-level 0, under lldb-dap with Rust's formatters loaded."

    def prepare(self, work):
        self.lldb_dap()
        super().prepare(work)

    def launch_arguments(self):
        etc = Path(run_checked([find_program(["rustc"]), "--print", "sysroot"], self.work).strip()) / "lib" / "rustlib" / "etc"
        commands = [f"command script import {etc / 'lldb_lookup.py'}", f"command source -s 0 {etc / 'lldb_commands'}"]
        return dict(super().launch_arguments(), initCommands=commands if (etc / "lldb_commands").exists() else [])

    def version(self):
        return f"{self.compiler_version}; {Lldb.version(self)}"


class Zig(Gdb):
    name, language, source_name = "zig-gdb", "zig", "main.zig"
    notes = "zig build-exe -O Debug -fllvm under gdb's DAP server; gdb misreads the line table of Zig's own x86 backend."

    def zig(self):
        return cs.tool(cs.ZIG, "zig")

    def build(self):
        self.binary = self.work / "main"
        env = cs.base_env(ZIG_GLOBAL_CACHE_DIR=str(self.work / "cache"), ZIG_LOCAL_CACHE_DIR=str(self.work / "cache"))
        # -fllvm: gdb misreads the line table of the x86 backend Zig uses by default for Debug.
        run_checked([self.zig(), "build-exe", "-O", "Debug", "-fllvm", "main.zig"], self.work, env)

    def version(self):
        return f"Zig {version_of([self.zig(), 'version'])}; {Gdb.version(self)}"


class Go(Target):
    name, language, source_name, tcp = "go", "go", "main.go", True
    notes = "go build -gcflags=all=-N -l, under Delve's DAP server (`dlv dap`, over TCP as it offers no stdio)."

    def go(self):
        return cs.tool(cs.GO, "go")

    def dlv(self):
        return find_program(["dlv"], [DEBUG_TOOLS / "bin" / "dlv"])

    def env(self):
        go = str(Path(self.go()).resolve().parent)
        return cs.base_env(GOCACHE=str(self.work / "gocache"), GOPATH=str(self.work / "gopath"), GOFLAGS="-buildvcs=false",
                           PATH=f"{go}:{os.environ['PATH']}", XDG_CONFIG_HOME=str(self.work / "config"))

    def build(self):
        self.dlv()
        self.binary = self.work / "main"
        run_checked([self.go(), "build", "-gcflags=all=-N -l", "-o", "main", "."], self.work, self.env())

    def adapter(self):
        return [self.dlv(), "dap", "--listen=127.0.0.1:0"], self.env()

    def launch_arguments(self):
        return dict(mode="exec", program=str(self.binary), cwd=str(self.work))

    def version(self):
        dlv = cs.first_line([self.dlv(), "version"], self.env())
        out = subprocess.run([self.dlv(), "version"], capture_output=True, text=True, env=self.env()).stdout
        found = re.search(r"Version: (\S+)", out)
        return f"{version_of([self.go(), 'version'], None, self.env())}; Delve {found[1] if found else dlv}"


class Python(Target):
    name, language, source_name = "python", "python", "main.py"
    notes = "CPython under debugpy's adapter. There is no build: the script is compiled as it starts."

    def env(self):
        local = DEBUG_TOOLS / "debugpy"
        extra = dict(PYTHONPATH=os.pathsep.join(filter(None, [str(local) if local.exists() else None,
                                                              os.environ.get("PYTHONPATH")])),
                     PYDEVD_DISABLE_FILE_VALIDATION="1")
        return cs.base_env(**extra)

    def build(self):
        self.binary = self.source
        r = subprocess.run([sys.executable, "-c", "import debugpy; print(debugpy.__version__)"], capture_output=True, text=True,
                           env=self.env())
        if r.returncode:
            raise Skip("debugpy not installed")
        self.debugpy_version = r.stdout.strip()

    def adapter(self):
        return [sys.executable, "-m", "debugpy.adapter"], self.env()

    def launch_arguments(self):
        return dict(program=str(self.source), cwd=str(self.work), python=sys.executable, console="internalConsole",
                    justMyCode=True)

    def version(self):
        return f"Python {sys.version.split()[0]}; debugpy {self.debugpy_version}"


class CSharp(Target):
    name, language, source_name = "csharp", "csharp", "Program.cs"
    notes = ("A Debug build of .NET, run by `dotnet` under netcoredbg (`--interpreter=vscode`). The runtime JIT-compiles the "
             "program as it starts.")

    def netcoredbg(self):
        return find_program(["netcoredbg"], [DEBUG_TOOLS / "netcoredbg" / "netcoredbg"])

    def dotnet(self):
        return str(Path(cs.tool(cs.DOTNET, "dotnet")).resolve())

    def env(self):
        root = str(Path(self.dotnet()).parent)
        return cs.base_env(DOTNET_ROOT=root, PATH=f"{root}:{os.environ['PATH']}")

    def build(self):
        self.netcoredbg()
        run_checked([self.dotnet(), "build", "-c", "Debug", "--nologo", "-o", "bin-debug"], self.work, self.env())
        self.binary = self.work / "bin-debug" / "debugspeed.dll"

    def adapter(self):
        return [self.netcoredbg(), "--interpreter=vscode"], self.env()

    def launch_arguments(self):
        return dict(program=self.dotnet(), args=[str(self.binary)], cwd=str(self.work), stopAtEntry=False,
                    env={"DOTNET_ROOT": self.env()["DOTNET_ROOT"]})

    def version(self):
        return (f".NET {version_of([self.dotnet(), '--version'], None, self.env())}; "
                f"{version_of([self.netcoredbg(), '--version'], None, self.env())}")


class Haxeon(Target):
    """`haxeon debug-adapter`, HLD3 on the HashLink JIT. The speed run attaches to a program built beforehand and started
    held for the debugger, as the other languages debug an executable built beforehand; `live` launches instead, which
    has the adapter build (here, find up to date) the project first, as pressing F5 does."""
    name, language, source_name = "haxeon", "haxeon", "src/Main.hx"
    launch_command = "attach"
    notes = ("A debug build on the VM, under `haxeon debug-adapter`. The speed run attaches to a program started held for "
             "the debugger, so the build is not in cold_stop_ms; live_launch_ms is the same through `launch`.")

    def __init__(self, live=False):
        super().__init__()
        self.live = live
        if live:
            self.launch_command = "launch"

    def build(self):
        cli = ROOT / "scripts" / "haxeon"
        if not (ROOT / "out" / "sdk" / "bin" / "haxeon").exists():
            raise Skip("run scripts/build-native.sh")
        # The launcher's own ninja step runs once here, so that no timed start pays for it (HAXEON_NATIVE_READY).
        env = dict(os.environ, HAXEON_COMPILER_SESSION_DIR=str(self.work / "sessions"))
        env.pop("HAXEON_NATIVE_READY", None)
        (self.work / "sessions").mkdir(exist_ok=True)
        plan = self.work / "plan.json"
        run_checked([str(cli), "run", "--color=never", "--launch-plan", str(plan), "--debug-port", "6112"], self.work, env)
        self.plan = json.loads(plan.read_text())
        self.binary = Path(self.plan["program"])

    def env(self):
        # HAXEON_COMPILER_SERVER: `launch` builds through the compile server as on a developer's machine, in CI too.
        return cs.base_env(HAXEON_COMPILER_SESSION_DIR=str(self.work / "sessions"), HAXEON_COMPILER_SERVER="1")

    def adapter(self):
        return [str(ROOT / "scripts" / "haxeon"), "debug-adapter"], self.env()

    def launch_arguments(self):
        if self.live:
            return dict(cwd=str(self.work))
        return dict(cwd=str(self.work), port=self.port, program=str(self.binary))

    def start_target(self, setup, log):
        if self.live:
            return None
        self.port = free_port()
        arguments = [str(self.port) if a == "6112" else a for a in self.plan["arguments"]]
        return subprocess.Popen([self.plan["command"], *arguments], cwd=self.plan["cwd"],
                                env=dict(self.env(), **self.plan["environment"]), stdin=subprocess.DEVNULL, stdout=log,
                                stderr=log, preexec_fn=setup)

    def debuggee(self):
        return "--debug-wait"

    def version(self):
        revision = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        ran = f"; the adapter ran as {self.adapter_process}" if self.adapter_process else ""
        return f"haxeon {revision}{ran}"


class HaxeonAot(Gdb):
    """The AOT build, C compiled with full debug information, under gdb. Locals are numbered and fields are f0.. (ADR 0026
    is not implemented), so the struct and array are found by their C types."""
    name, language, source_name = "haxeon-aot-gdb", "haxeon", "src/Main.hx"
    notes = ("`haxeon dev aot --development --no-inline --c-flag=-g` under gdb. The debugger sees C: locals by number and fields as "
             "f0.., so the struct and array are found by their types and `evaluate` is written against those names.")

    counter_expression = "v2"  # weigh's parameter `i`, which the C names by its number

    def breakpoint_source(self):
        # `#line` records the bare file name, so a path into the sources matches nothing.
        return dict(name="Main.hx", path="Main.hx")

    def build(self):
        self.gdb()
        if not (ROOT / "out" / "sdk" / "bin" / "haxeon").exists():
            raise Skip("run scripts/build-native.sh")
        self.binary = self.work / "main"
        env = dict(os.environ, HAXEON_COMPILER_SESSION_DIR=str(self.work / "sessions"))
        env.pop("HAXEON_NATIVE_READY", None)
        run_checked([str(ROOT / "scripts" / "haxeon"), "dev", "aot", "--entry=Main", f"--output={self.binary}",
                     "--development", "--no-inline", f"--root={self.work / 'src'}", str(self.source), "--c-flag=-g"], ROOT, env)

    def locate(self, variables):
        struct = next((v for v in variables if "hlc_obj_Particle *" in v.get("type", "")), None)
        # The array the frame built: window, and samples is a parameter of the same type, in the Arguments scope.
        array = next((v for v in variables if re.fullmatch(r"varray \*|struct varray \*", v.get("type", ""))), None)
        return struct, array

    def expression(self, variables):
        struct, array = self.locate(variables)
        # A varray's elements are behind `data`, past the block's type word (`hl_aptr`).
        return f"{struct['name']}->f0 + ((int *)((char *){array['name']}->data + 8))[2]"

    def version(self):
        return f"{Haxeon.version(self)}; {Gdb.version(self)}"


TARGETS = [Haxeon, HaxeonAot, CGdb, CLldb, RustGdb, RustLldb, Go, Python, CSharp, Zig]
BY_NAME = {t.name: t for t in TARGETS}
