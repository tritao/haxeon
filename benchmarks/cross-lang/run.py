#!/usr/bin/env python3
"""Cross-language benchmark runner: Haxeon, stock Haxe, .NET, Dart, Go, Rust, Zig, Nim, Blood, Zena, Node, Bun, TypeScript (Porffor) and LuaJIT, ahead of time and on their JITs.

Targets come in three groups, compared like with like (GROUPS): release native executables, programs a JIT or VM runs, and
Wasm modules under Node: Haxeon's two backends, Dart, Zena, Rust and Zig.

Sources live in <problem>/<variant>.{hx,cs,dart,go,rs,zig,nim,blood,js,zena,lua}; expected outputs in
<problem>/<input>_out. Problems and variants are adapted from
hanabi1224/Programming-Language-Benchmarks (see NOTICE.md).

  ./benchmarks/cross-lang/run.py                      # all problems, all available langs
  ./benchmarks/cross-lang/run.py --langs haxeon-jit,csharp --problems nbody --runs 10
  ./benchmarks/cross-lang/run.py --test-only          # build + verify outputs only

Languages whose toolchain is missing are skipped, not failed; a program that does not build or gives the wrong output
makes the run exit 1, so `--test-only` checks the benchmark programs.
Times are whole-process wall clock (startup included) plus peak RSS. The `hello` problem measures startup and the memory
floor instead, over --startup-runs runs. Every target also records its build time and the size of what it built.

Timed runs are pinned to one core (a P-core on hybrid CPUs) so results do not depend on where the scheduler places
the process; this also makes the multi-threaded C# variants single-threaded, matching the single-threaded Haxe.
Use --no-pin to let the OS schedule freely. The load average is recorded before and after, and a busy machine warns.
"""
import argparse, hashlib, json, math, os, platform, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TOOLS = ROOT / ".tools"


def vm(root):
    directory = subprocess.check_output([root / "scripts/hashlink-path.sh"], text=True).strip()
    return Path(directory) / "hl"


HAXE = TOOLS / "haxe" / "haxe"
DOTNET = TOOLS / "dotnet" / "dotnet"
DART = TOOLS / "dart-sdk" / "bin" / "dart"
GO = TOOLS / "go" / "bin" / "go"
BLOOD = TOOLS / "blood" / "bin" / "blood"
ZIG = TOOLS / "zig" / "zig"
NIM = TOOLS / "nim" / "bin" / "nim"
PORFFOR = TOOLS / "porffor" / "bin" / "porf"
ZENA = TOOLS / "zena" / "zena"
LUAJIT = TOOLS / "luajit" / "bin" / "luajit"
BUN = TOOLS / "bun" / "bin" / "bun"
EXE = ".exe" if os.name == "nt" else ""


def parse_cpu_list(text):
    cpus = []
    for part in text.strip().split(","):
        if "-" in part:
            low, high = part.split("-")
            cpus.extend(range(int(low), int(high) + 1))
        elif part:
            cpus.append(int(part))
    return cpus


def default_cpu():
    """Prefer a performance core within the current affinity mask."""
    allowed = os.sched_getaffinity(0) if hasattr(os, "sched_getaffinity") else {0}
    try:
        for cpu in parse_cpu_list(Path("/sys/devices/cpu_core/cpus").read_text()):
            if cpu in allowed:
                return cpu
    except (OSError, ValueError):
        pass
    return min(allowed)


def find(local, name):
    return str(local) if local.exists() else shutil.which(name)


def tool_env():
    # DOTNET_PROCESSOR_COUNT: C# runs on one core, as `taskset` holds every language to on Linux; macOS and Windows have
    # no `taskset`, and there C#'s spectral-norm would otherwise use every core while the others use one.
    return dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", DOTNET_PROCESSOR_COUNT="1",
                DOTNET_ROOT=str(TOOLS / "dotnet"), NUGET_PACKAGES=str(TOOLS / "nuget"),
                HOME=os.environ.get("HOME", ""))

# The problem that measures startup, the memory floor and program size, reported apart from the others.
STARTUP = "hello"
# variant file per language, unit-test inputs (with expected-output file) and bench inputs.
PROBLEMS = {
    STARTUP: dict(haxe="1.hx", csharp="1.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                  tests=[("", "expected_out")], bench=["", ""]),
    "binarytrees": dict(haxe="1.hx", csharp="1.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                        tests=[("10", "10_out")], bench=["18", "20"]),
    # 2.cs calls x86 AVX intrinsics unconditionally; NativeAOT's default x64 baseline lacks AVX so x64 asks for it,
    # while non-x64 hosts (e.g. ARM64) use the portable scalar 8.cs variant.
    "nbody": dict(haxe="1.hx", csharp="2.cs", csharp_portable="8.cs", dart="3.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua", csharp_aot_isa="avx",
                  tests=[("1000", "1000_out")], bench=["5000000", "20000000"]),
    "spectral-norm": dict(haxe="1.hx", csharp="3.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                          tests=[("100", "100_out")], bench=["2000", "4000"]),
    "fasta": dict(haxe="1.hx", csharp="5.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                  tests=[("1000", "1000_out")], bench=["2500000", "10000000"]),
    "merkletrees": dict(haxe="1.hx", csharp="1.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                        tests=[("10", "10_out")], bench=["16", "18"]),
    "lru": dict(haxe="1.hx", csharp="2.cs", dart="1.dart", go="1.go", rust="1.rs", zig="1.zig", nim="1.nim", blood="1.blood", js="1.js", zena="1.zena", luajit="1.lua",
                tests=[("10 1000", "10_1000_out")], bench=["100 1000000", "1000 3000000"]),
}
# Report groups: targets are compared within their group.
GROUPS = [
    ("AOT vs. AOT (Release)", ["haxeon-aot", "haxe-hlc", "csharp-aot", "dart-aot", "go", "rust", "zig", "nim", "blood", "porffor"]),
    ("JIT / VM vs. JIT / VM", ["haxeon-jit", "haxeon", "haxe-hl", "csharp", "dart-jit", "luajit", "node", "bun"]),
    ("WebAssembly (Node / V8)", ["haxeon-wasm-gc", "haxeon-wasm32", "dart-wasm", "zena-wasm-gc", "rust-wasm32", "zig-wasm32"]),
]
AOT_LANGS = GROUPS[0][1]
WASM_LANGS = GROUPS[2][1]
LANGS = [lang for _, langs in GROUPS for lang in langs]
TITLES = {
    "haxeon-aot": "Haxeon AOT", "haxe-hlc": "Haxe HL/C", "csharp-aot": "C# NativeAOT", "dart-aot": "Dart AOT",
    "haxeon-jit": "Haxeon JIT", "haxeon": "Haxeon JIT (dev)", "haxe-hl": "Haxe/HL JIT", "csharp": "C# JIT",
    "dart-jit": "Dart JIT", "go": "Go", "rust": "Rust", "zig": "Zig", "nim": "Nim", "blood": "Blood",
    "porffor": "TypeScript (Porffor)", "luajit": "LuaJIT", "node": "Node (V8)", "bun": "Bun (JSC)",
    "haxeon-wasm-gc": "Haxeon Wasm GC", "haxeon-wasm32": "Haxeon Wasm32",
    "dart-wasm": "Dart Wasm GC", "zena-wasm-gc": "Zena Wasm GC", "rust-wasm32": "Rust Wasm32", "zig-wasm32": "Zig Wasm32",
}
# Other names --langs accepts; results always carry the canonical one.
ALIASES = {"dart": "dart-aot", "haxeon-dev": "haxeon"}
# The targets that run the JavaScript programs (1.js).
JS_LANGS = ["porffor", "node", "bun"]
# The targets --baseline-root also builds from the other checkout.
BASELINE_LANGS = ["haxeon-aot", "haxeon-jit", "haxeon"]


def canonical(langs):
    return list(dict.fromkeys(ALIASES.get(lang, lang) for lang in langs))


def is_haxeon_target(label):
    """True for Haxeon targets and their baseline counterparts."""
    base = label.removeprefix("base-")
    return base == "haxeon" or base.startswith("haxeon-")


def is_x86_64():
    return platform.machine().lower() in ("x86_64", "amd64")


def source_name(lang, spec):
    if lang.startswith("haxeon"):
        # Haxeon's own API; `spec["haxe"]` beside it is what stock Haxe compiles.
        return spec["haxe"].removesuffix(".hx") + ".haxeon.hx"
    if lang in JS_LANGS:
        return spec["js"]
    key = "haxe" if lang.startswith("haxe") else lang.partition("-")[0]
    if key == "csharp" and "csharp_portable" in spec and not is_x86_64():
        return spec["csharp_portable"]
    return spec[key]


class Skip(Exception):
    pass


class BuildError(RuntimeError):
    def __init__(self, output):
        super().__init__(output[-600:])
        self.output = output


def sh(cmd, cwd, env=None):
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    if r.returncode:
        raise BuildError((r.stdout + r.stderr).strip())


NATIVE_MISSING = "run scripts/bootstrap-tools.sh and scripts/build-native.sh"

# Stock Haxe's C, built with what a Haxeon release executable gets (haxeon_add_c_executable in the SDK's HaxeonApp.cmake):
# the same C compiler, code generation flags and optimization level, and the same static runtime without its JIT.
HLC_CMAKE = """\
cmake_minimum_required(VERSION 3.24)
project(app C)
find_package(Haxeon REQUIRED CONFIG)
add_executable(app gen/app.c)
target_include_directories(app PRIVATE gen "${HASHLINK_SOURCE}")
target_compile_options(app PRIVATE ${HAXEON_C_MODULE_OPTIONS} -O2)
set_target_properties(app PROPERTIES C_STANDARD 11 C_EXTENSIONS ON ENABLE_EXPORTS ON
  RUNTIME_OUTPUT_DIRECTORY bin)
target_link_libraries(app PRIVATE Haxeon::aot)
"""


def port_hlc_arrays(directory):
    """Read array elements the way the pinned HashLink stores them.

    Stock Haxe writes `((T*)(array + 1))[i]`, elements right after the header. The pinned HashLink keeps them behind a
    pointer in the header, which its `hl_aptr` follows (as its JIT does for stock Haxe's bytecode).
    """
    for file in directory.rglob("*.c"):
        code = file.read_text(encoding="utf-8-sig")
        ported = re.sub(r"\(\(([^()]+)\*\)\((\w+) \+ 1\)\)\[", r"hl_aptr(\2,\1)[", code)
        if "+ 1))[" in ported:
            raise RuntimeError(f"unrecognized array access in {file}")
        if ported != code:
            file.write_text(ported, encoding="utf-8")


def build_haxe(lang, src, work, root):
    hl = vm(root)
    if not HAXE.exists() or not hl.exists():
        raise Skip(NATIVE_MISSING)
    shutil.copy(src, work / "App.hx")
    env = dict(os.environ, HAXE_STD_PATH=str(TOOLS / "haxe" / "std"))
    if lang == "haxe-hl":
        sh([str(HAXE), "-m", "App", "--hl", "app.hl"], work, env)
        return [str(hl), str(work / "app.hl")], hl_env(root, hl)
    if not shutil.which("cmake"):
        raise Skip("CMake is required for Haxe HL/C")
    # no-compilation: only write the C, instead of asking for haxelib's hashlink library to build it.
    sh([str(HAXE), "-m", "App", "-D", "no-compilation", "--hl", "gen/app.c"], work, env)
    port_hlc_arrays(work / "gen")
    (work / "CMakeLists.txt").write_text(HLC_CMAKE)
    generator = ["-G", "Ninja"] if shutil.which("ninja") else []
    sh(["cmake", "-S", ".", "-B", "build", *generator, f"-DHaxeon_DIR={root / 'out/sdk/cmake'}",
        f"-DHASHLINK_SOURCE={root / 'vendor/hashlink/src'}"], work)
    sh(["cmake", "--build", "build"], work)
    return [str(work / "build" / "bin" / "app")], None


# Where a Wasm program's arguments come from (wasm-host.js): a Wasm GC program has no process arguments, and every benchmark's
# are numbers.
BENCH_ARGS = """\
import BenchHost;

function args():Array<String>
	return [for (index in 0...BenchHost.count()) '${BenchHost.argument(index)}'];
"""
BENCH_HOST = """\
interface BenchHost @target("portable-abi32") @library("bench_host") {
	extern fn count() -> i32 @symbol("argument_count");
	extern fn argument(index: i32) -> i32 @symbol("argument");
}
"""
# The first Node that runs Wasm GC and the exception instructions Haxeon emits without flags.
NODE_VERSION = 22


def find_node(minimum=NODE_VERSION):
    node = shutil.which("node")
    if not node:
        raise Skip("node not installed")
    version = subprocess.run([node, "--version"], capture_output=True, text=True).stdout.strip()
    if int(version.lstrip("v").partition(".")[0] or 0) < minimum:
        raise Skip(f"Wasm targets need Node {minimum} or newer (found {version})")
    return node


# dart2wasm has no dart:io. What the benchmarks use of it is writing to stdout, which this stands in for.
DART_WASM_STDOUT = """\
import 'dart:js_interop';
import 'dart:typed_data';

@JS('benchWrite')
external void _write(JSUint8Array bytes);

class IOSink {
  void write(String text) => add(Uint8List.fromList(text.codeUnits));
  void add(Uint8List bytes) => _write(bytes.toJS);
}

final stdout = IOSink();
"""
RUST_WASM_TARGET = "wasm32-wasip1"


def build_dart_wasm(src, work):
    dart = find(DART, "dart")
    if not dart:
        raise Skip("dart not installed (.tools/dart-sdk)")
    node = find_node()
    (work / "app.dart").write_text(src.read_text().replace("import 'dart:io';", "import 'stdout.dart';"))
    (work / "stdout.dart").write_text(DART_WASM_STDOUT)
    # -O2 optimizes without omitting the checks the language requires, which -O3 does.
    sh([dart, "compile", "wasm", "-O2", "--no-source-maps", "app.dart", "-o", "app.wasm"], work, tool_env())
    return [node, str(HERE / "dart-wasm-host.js"), str(work / "app.mjs"), str(work / "app.wasm")], None


# Zena's JavaScript targets use the js-string builtins, which the first Node to have without flags is this one.
ZENA_NODE_VERSION = 24


def build_zena_wasm(src, work):
    zena = find(ZENA, "zena")
    if not zena:
        raise Skip("zena not installed (.tools/zena)")
    node = find_node(ZENA_NODE_VERSION)
    shutil.copy(src, work / "app.zena")
    module = work / "app.wasm"
    # --no-cache so a build compiles the program. The cache directory also holds the compiler itself, translated to
    # machine code on first use, which `prime` does once for the run, as it does for Zig's global cache.
    sh([zena, "-O", "2", "build", "app.zena", "--target", "zena-js", "--no-cache", "-o", str(module)], work,
       dict(os.environ, ZENA_CACHE_DIR=str(work.parent / "zena-cache")))
    return [node, str(HERE / "zena-wasm-host.js"), str(module)], None


def build_rust_wasm(src, work):
    rustc = shutil.which("rustc")
    if not rustc:
        raise Skip("rustc not installed")
    node = find_node()
    libdir = subprocess.run([rustc, "--print", "target-libdir", "--target", RUST_WASM_TARGET],
                            capture_output=True, text=True).stdout.strip()
    if not libdir or not Path(libdir).is_dir():
        raise Skip(f"Rust has no {RUST_WASM_TARGET} library (rustup target add {RUST_WASM_TARGET})")
    shutil.copy(src, work / "app.rs")
    module = work / "app.wasm"
    sh([rustc, "--edition", "2021", "--target", RUST_WASM_TARGET, "-O", "-C", "strip=symbols", "-o", str(module),
        "app.rs"], work)
    return [node, "--no-warnings", str(HERE / "wasi-host.js"), str(module)], None


def build_haxeon_wasm(lang, src, work, root):
    if not vm(root).exists():
        raise Skip(NATIVE_MISSING)
    node = find_node()
    target = lang.removeprefix("haxeon-")
    (work / "src").mkdir(exist_ok=True)
    (work / "src" / "App.hx").write_text(src.read_text().replace("Environment.arguments()", "BenchArgs.args()"))
    (work / "src" / "BenchArgs.hx").write_text(BENCH_ARGS)
    (work / "bench.hxi").write_text(BENCH_HOST)
    write_manifest(work, target, ["src/App.hx", "src/BenchArgs.hx"], '\n[ffi]\ninterfaces = ["bench.hxi"]\n')
    sh([str(root / "scripts" / "haxeon"), "build", "--target", target, "--build-mode", "release"], work)
    module = work / "build" / target / "main.wasm"
    if not module.is_file():
        raise RuntimeError(f"{target} build did not produce {module}")
    host = module.parent / "haxeon-host.js"
    if not host.is_file():
        host = root / "stdlib/runtime/wasm/haxeon-host.js"
    return [node, str(HERE / "wasm-host.js"), str(host), str(module)], None


def write_manifest(work, target, sources, tables=""):
    (work / "haxeon.toml").write_text(
        'version = 1\n'
        'entry = "App"\n'
        f'sources = {json.dumps(sources)}\n'
        'sourceRoots = ["src"]\n'
        f'target = "{target}"\n'
        'defines = []\n'
        'nullSafety = "off"\n'
        'outputDir = "build"\n'
        '\n'
        '[package]\n'
        'name = "bench"\n' + tables
    )


def build_haxeon(lang, src, work, root):
    hl = vm(root)
    if not hl.exists():
        raise Skip(NATIVE_MISSING)
    (work / "src").mkdir(exist_ok=True)
    shutil.copy(src, work / "src" / "App.hx")
    write_manifest(work, "host", ["src/App.hx"])
    build_cmd = [str(root / "scripts" / "haxeon"), "build"]
    if lang == "haxeon-aot":
        if not shutil.which("cmake"):
            raise Skip("CMake is required for Haxeon AOT")
        sh([*build_cmd, "--build-mode", "release"], work)
        system = {"darwin": "macos", "win32": "windows"}.get(sys.platform, sys.platform)
        exe = work / "build" / system / "bin" / f"bench{EXE}"
        if not exe.is_file():
            raise RuntimeError(f"release build did not produce {exe}")
        return [str(exe)], None
    if lang == "haxeon-jit":
        # A whole release build goes on to C; the compile step alone writes release bytecode.
        build_cmd += ["--compiler-only", "--build-mode", "release"]
    sh(build_cmd, work)
    return [str(hl), str(work / "build" / "host" / "main.hl")], hl_env(root, hl)


def build_csharp(lang, src, work, spec):
    dotnet = find(DOTNET, "dotnet")
    if not dotnet:
        raise Skip("dotnet not installed (.tools/dotnet)")
    aot = lang == "csharp-aot"
    if aot and os.name != "nt" and not (shutil.which("clang") or shutil.which("gcc")):
        raise Skip("NativeAOT needs clang or gcc to link (on Ubuntu: apt install clang zlib1g-dev)")
    mode = "<TieredPGO>true</TieredPGO>"
    if aot:
        mode = "<PublishAot>true</PublishAot>"
        if "csharp_aot_isa" in spec and is_x86_64():
            mode += f"<IlcInstructionSet>{spec['csharp_aot_isa']}</IlcInstructionSet>"
    (work / "app.csproj").write_text(
        '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
        "<TargetFramework>net9.0</TargetFramework><Nullable>disable</Nullable>"
        "<ImplicitUsings>enable</ImplicitUsings><AllowUnsafeBlocks>true</AllowUnsafeBlocks>"
        f"<InvariantGlobalization>true</InvariantGlobalization>{mode}</PropertyGroup></Project>")
    shutil.copy(src, work / "Program.cs")
    try:
        sh([dotnet, "publish", "-c", "Release", "-o", "pub", "-v", "q", "--nologo"], work, tool_env())
    except BuildError as e:
        # The linker is missing, or NuGet could not supply the NativeAOT compiler (offline, or no package for this host).
        reason = re.search(r"(Platform linker .*|error (?:NU1101|NU1102|NU1301|NETSDK1203)\b.*)", e.output)
        if aot and reason:
            raise Skip(f"NativeAOT unavailable: {reason[1]}")
        raise
    if aot:
        return [str(work / "pub" / f"app{EXE}")], tool_env()
    return [dotnet, str(work / "pub" / "app.dll")], tool_env()


def build_dart(lang, src, work):
    dart = find(DART, "dart")
    if not dart:
        raise Skip("dart not installed (.tools/dart-sdk)")
    shutil.copy(src, work / "app.dart")
    if lang == "dart-jit":
        # A kernel snapshot, so the timed run does not include compiling the source.
        sh([dart, "compile", "kernel", "app.dart", "-o", "app.dill"], work, tool_env())
        return [dart, "run", str(work / "app.dill")], tool_env()
    exe = bin_app(work)
    sh([dart, "compile", "exe", "app.dart", "-o", exe], work, tool_env())
    return [exe], None


def bin_app(work):
    """The executable to build, in a directory of its own so that anything the compiler puts beside it is seen."""
    (work / "bin").mkdir(exist_ok=True)
    return str(work / "bin" / f"app{EXE}")


def build_go(src, work):
    go = find(GO, "go")
    if not go:
        raise Skip("go not installed (.tools/go)")
    shutil.copy(src, work / "app.go")
    exe = bin_app(work)
    sh([go, "build", "-ldflags=-s -w", "-o", exe, "app.go"], work, dict(os.environ, GOTOOLCHAIN="local"))
    return [exe], None


def build_rust(src, work):
    rustc = shutil.which("rustc")
    if not rustc:
        raise Skip("rustc not installed")
    shutil.copy(src, work / "app.rs")
    exe = bin_app(work)
    sh([rustc, "--edition", "2021", "-O", "-C", "strip=symbols", "-o", exe, "app.rs"], work)
    return [exe], None


def build_zig(lang, src, work):
    zig = find(ZIG, "zig")
    if not zig:
        raise Skip("zig not installed (.tools/zig)")
    shutil.copy(src, work / "app.zig")
    # The local cache is the build's own, so a build compiles the program. The global one holds compiler_rt and the like,
    # which `prime` builds once, as Go's build cache holds its standard library.
    cmd = [zig, "build-exe", "-OReleaseFast", "-fstrip", "--cache-dir", str(work / "cache"),
           "--global-cache-dir", str(work.parent / "zig-global-cache")]
    if lang == "zig-wasm32":
        node = find_node()
        module = work / "app.wasm"
        sh([*cmd, "-target", "wasm32-wasi", f"-femit-bin={module}", "app.zig"], work)
        return [node, "--no-warnings", str(HERE / "wasi-host.js"), str(module)], None
    exe = bin_app(work)
    sh([*cmd, f"-femit-bin={exe}", "app.zig"], work)
    return [exe], None


def build_nim(src, work):
    nim = find(NIM, "nim")
    if not nim:
        raise Skip("nim not installed (.tools/nim)")
    if not shutil.which("gcc"):
        raise Skip("Nim compiles through C and needs gcc")
    # A module is named after its file, and `1` is not an identifier.
    shutil.copy(src, work / "app.nim")
    exe = bin_app(work)
    sh([nim, "c", "-d:release", "--mm:orc", "--passC:-O3", "--passL:-s", "--hints:off",
        f"--nimcache:{work / 'nimcache'}", f"--out:{exe}", "app.nim"], work)
    return [exe], None


def build_blood(src, work):
    blood = find(BLOOD, "blood")
    if not blood:
        raise Skip("blood not installed (.tools/blood)")
    if not (shutil.which("llc-18") and shutil.which("clang-18")):
        raise Skip("Blood needs LLVM 18's llc and clang (on Ubuntu 24.04: apt install llvm-18 clang-18)")
    shutil.copy(src, work / "app.blood")
    # Built outside bin, since the compiler leaves the object file beside the executable. The cache is the build's own.
    sh([blood, "build", "--release", "app.blood", "-o", "app"], work, dict(os.environ, BLOOD_CACHE=str(work / "cache")))
    exe = bin_app(work)
    shutil.copy2(work / "app", exe)
    return [exe], None


def build_porffor(src, work):
    porf = find(PORFFOR, "porf")
    if not porf:
        raise Skip("porffor not installed (.tools/porffor)")
    if not (shutil.which("clang") or shutil.which("cc")):
        raise Skip("Porffor compiles through C and needs clang or cc")
    shutil.copy(src, work / "app.js")
    exe = bin_app(work)
    # Isolated HOME keeps Porffor's C-unit cache (~/.cache/porffor/build) inside the work directory.
    sh([porf, "native", "-O3", "-s", "app.js", "-o", exe], work, dict(os.environ, HOME=str(work / "home")))
    return [exe], None


def build_luajit(src, work):
    luajit = find(LUAJIT, "luajit")
    if not luajit:
        raise Skip("luajit not installed (.tools/luajit)")
    # The source is what runs: LuaJIT compiles it to bytecode as it starts, and hot paths to machine code.
    shutil.copy(src, work / "app.lua")
    return [luajit, str(work / "app.lua")], None


def build_node(src, work):
    node = shutil.which("node")
    if not node:
        raise Skip("node not installed")
    shutil.copy(src, work / "app.js")
    return [node, str(work / "app.js")], None


def build_bun(src, work):
    bun = find(BUN, "bun")
    if not bun:
        raise Skip("bun not installed (.tools/bun)")
    shutil.copy(src, work / "app.js")
    return [bun, str(work / "app.js")], None


def build(lang, problem, spec, work, root=ROOT):
    """Build one target in `work`; returns its command and environment."""
    if lang not in LANGS:
        raise ValueError(lang)
    src = HERE / problem / source_name(lang, spec)
    work.mkdir(parents=True, exist_ok=True)
    if lang == "dart-wasm":
        return build_dart_wasm(src, work)
    if lang == "zena-wasm-gc":
        return build_zena_wasm(src, work)
    if lang == "rust-wasm32":
        return build_rust_wasm(src, work)
    if lang.startswith("zig"):
        return build_zig(lang, src, work)
    if lang in WASM_LANGS:
        return build_haxeon_wasm(lang, src, work, root)
    if lang.startswith("haxeon"):
        return build_haxeon(lang, src, work, root)
    if lang.startswith("haxe-"):
        return build_haxe(lang, src, work, root)
    if lang.startswith("csharp"):
        return build_csharp(lang, src, work, spec)
    if lang == "go":
        return build_go(src, work)
    if lang == "rust":
        return build_rust(src, work)
    if lang == "nim":
        return build_nim(src, work)
    if lang == "blood":
        return build_blood(src, work)
    if lang == "porffor":
        return build_porffor(src, work)
    if lang == "luajit":
        return build_luajit(src, work)
    if lang == "node":
        return build_node(src, work)
    if lang == "bun":
        return build_bun(src, work)
    return build_dart(lang, src, work)


def build_targets(langs, baseline=None):
    """What to build and measure: (language, checkout, label)."""
    targets = [(lang, ROOT, lang) for lang in langs]
    if baseline:
        targets.extend((lang, baseline, "base-" + lang) for lang in langs if lang in BASELINE_LANGS)
    return targets


def prime(targets, tmp):
    """Build `hello` once with every target, untimed.

    A toolchain's first build does work later ones reuse: Haxeon's compiler worker, NativeAOT's compiler from NuGet, Go's
    standard library. Without this the first problem's build times would include it.
    """
    families = {}
    for lang, root, label in targets:
        families.setdefault((lang.partition("-")[0], root), []).append((lang, root, label))

    def build_family(family):
        for lang, root, label in family:
            try:
                build(lang, STARTUP, PROBLEMS[STARTUP], tmp / f"prime-{label}", root)
            except (Skip, RuntimeError):
                pass  # the measured build reports it

    # Targets of one toolchain share what is being prepared, so only different toolchains build side by side.
    with ThreadPoolExecutor() as pool:
        list(pool.map(build_family, families.values()))


# Debug information that toolchains write beside the program, which is not shipped with it.
SYMBOLS = {".dbg", ".debug", ".pdb"}


def tree_bytes(directory):
    files = (f for f in directory.rglob("*") if f.is_file() and not f.name.startswith(".") and f.suffix not in SYMBOLS)
    return sum(f.stat().st_size for f in files)


def runtime_bytes(lang, cmd):
    """What a JIT or VM target needs installed to run its program."""
    program = Path(cmd[0]).resolve()
    if lang in WASM_LANGS or lang in ("node", "bun"):
        return program.stat().st_size  # Node or Bun, each one executable
    if lang.startswith("haxe") or lang == "luajit":
        return program.stat().st_size  # the runtime library is linked in
    if lang == "csharp":
        # The dotnet command loads the host resolver, which picks the newest patch of the framework.
        version = lambda d: [int(part) for part in re.findall(r"\d+", d.name)]
        parts = [program.parent / "host/fxr", program.parent / "shared/Microsoft.NETCore.App"]
        newest = [max(part.glob("9.0.*"), key=version, default=None) for part in parts]
        return program.stat().st_size + sum(tree_bytes(directory) for directory in newest if directory)
    # `dart run` goes through the command-line tool's snapshot and then starts the VM.
    parts = [program, program.parent / "dartvm", program.parent / "snapshots/dartdev_aot.dart.snapshot"]
    return sum(part.stat().st_size for part in parts if part.is_file())


def sizes(lang, cmd):
    """Bytes of the program itself, and of everything shipped with it (sidecar libraries and configuration)."""
    if lang in AOT_LANGS:
        program = Path(cmd[0])
        return dict(exe_bytes=program.stat().st_size, shipped_bytes=tree_bytes(program.parent))
    program = Path(cmd[-1])
    size = program.stat().st_size
    if lang in WASM_LANGS:
        # A Wasm program ships with the JavaScript that hosts it: Haxeon's host, dart2wasm's glue, Zena's host, or the WASI loader.
        return dict(exe_bytes=size, shipped_bytes=size + Path(cmd[-2]).stat().st_size,
                    runtime_bytes=runtime_bytes(lang, cmd))
    # A .NET program is a directory. The others are one file, among intermediate files of the build.
    return dict(exe_bytes=size, shipped_bytes=tree_bytes(program.parent) if lang == "csharp" else size,
                runtime_bytes=runtime_bytes(lang, cmd))


def hl_env(root, hl):
    paths = [str(hl.parent), str(root / "out"), os.environ.get("LD_LIBRARY_PATH", "")]
    return dict(os.environ, LD_LIBRARY_PATH=":".join(paths))


PIN = []  # a taskset prefix for timed runs, set from --cpu / --no-pin


# /usr/bin/time reports the child's own peak RSS; wait4's ru_maxrss would inherit ours. GNU time (Linux) prints it in KB
# as asked; BSD time (macOS) has no format option, and -l prints it among its counts, in bytes.
BSD_TIME = sys.platform == "darwin"


def run_once(cmd, args, env, pin=PIN):
    t0 = time.perf_counter()
    timer = ["/usr/bin/time", "-l"] if BSD_TIME else ["/usr/bin/time", "-f", "\n%M KB"]
    r = subprocess.run([*timer, *pin, *cmd, *args.split()], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    dt = time.perf_counter() - t0
    err = r.stderr.decode(errors="replace").rstrip()
    if r.returncode:
        raise RuntimeError(f"exit status {r.returncode}: {err[-300:]}")
    if BSD_TIME:
        rss = next(line for line in err.splitlines() if line.strip().endswith("maximum resident set size"))
        mib = int(rss.split()[0]) / 1048576
    else:
        mib = int(err.rpartition("\n")[2].split()[0]) / 1024
    return r.stdout, dt, mib


def run_startup(cmd, args, env):
    """Time a run started directly, then take the peak RSS from a second one.

    `time` and `taskset` would add their own startup to a program that takes about a millisecond, and `taskset`'s memory is
    above that of the smallest programs. So the runner pins itself, which the program inherits.
    """
    allowed = os.sched_getaffinity(0) if PIN else None
    if PIN:
        os.sched_setaffinity(0, {int(PIN[-1])})
    try:
        t0 = time.perf_counter()
        r = subprocess.run([*cmd, *args.split()], env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        elapsed = time.perf_counter() - t0
        if r.returncode:
            raise RuntimeError(f"exit status {r.returncode}")
        return r.stdout, elapsed, run_once(cmd, args, env, pin=[])[2]
    finally:
        if allowed:
            os.sched_setaffinity(0, allowed)


def revision(directory):
    if not shutil.which("git") or not (directory / ".git").exists():
        return None
    r = subprocess.run(["git", "rev-parse", "HEAD"], cwd=directory, capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def summarize(samples):
    times = [elapsed for elapsed, _ in samples]
    median = statistics.median(times)
    return dict(times=times, median=median, mad=statistics.median(abs(t - median) for t in times),
                p95=sorted(times)[math.ceil(.95 * len(times)) - 1], rss_mib=max(m for _, m in samples))


def check_sdk(root):
    # The CLI resolves compiler sources through the manifest, even in a copied SDK.
    manifest = root / "out/sdk/haxeon-sdk.toml"
    if not manifest.is_file() or f'source = "{root.as_posix()}"' not in manifest.read_text().splitlines():
        raise ValueError(f"build the SDK in {root} before comparing revisions (check {manifest})")


def metadata(root):
    hl = vm(root)
    return dict(revision=revision(root), vm_revision=revision(root / "vendor/hashlink"),
                vm_sha256=hashlib.sha256(hl.read_bytes()).hexdigest() if hl.is_file() else None)


def measure(problem, langs, tmp, size, runs, test_only, baseline=None, startup_runs=30):
    spec = PROBLEMS[problem]
    rows, ready = [], []
    for lang, root, label in build_targets(langs, baseline):
        row = dict(problem=problem, lang=label, source=source_name(lang, spec))
        rows.append(row)
        try:
            t0 = time.perf_counter()
            cmd, env = build(lang, problem, spec, tmp / f"{problem}-{label}", root)
            if not test_only:  # which skips prime()
                row["build_s"] = time.perf_counter() - t0
            row.update(sizes(lang, cmd))
        except Skip as e:
            row.update(status="skip", detail=str(e))
            continue
        except (RuntimeError, OSError) as e:
            row.update(status="build-fail", detail=str(e))
            continue
        try:
            for args, exp in spec["tests"]:
                got, _, _ = run_once(cmd, args, env)
                if got.strip() != (HERE / problem / exp).read_bytes().strip():
                    raise RuntimeError(f"output mismatch for input '{args}'")
        except RuntimeError as e:
            row.update(status="fail", detail=str(e))
            continue
        row["status"] = "ok"
        ready.append((row, cmd, env, []))

    if test_only or not ready:
        return rows
    args = spec["bench"][size]
    hashes = set()
    startup = problem == STARTUP
    execute = run_startup if startup else run_once
    for i in range(-1, startup_runs if startup else runs):
        # One discarded warmup per language, then rotate who runs first.
        offset = max(0, i) % len(ready)
        for row, cmd, env, samples in ready[offset:] + ready[:offset]:
            if row["status"] != "ok":
                continue
            try:
                output, elapsed, rss = execute(cmd, args, env)
            except RuntimeError as e:
                row.update(status="fail", detail=str(e))
                continue
            digest = hashlib.sha256(output.strip()).hexdigest()
            hashes.add(digest)
            row.update(input=args, output_sha256=digest)
            if i >= 0:
                samples.append((elapsed, rss))
    for row, _, _, samples in ready:
        if row["status"] == "ok":
            if len(hashes) != 1:
                row.update(status="fail", detail=f"benchmark outputs disagree for input '{args}'")
            else:
                row.update(summarize(samples))
                if startup:
                    row.update(median_ms=1000 * row["median"], p95_ms=1000 * row["p95"],
                               rss_kib=round(1024 * row["rss_mib"]))
    return rows


def label_title(label):
    return TITLES[label.removeprefix("base-")] + (" (baseline)" if label.startswith("base-") else "")


def footprint_tables(results):
    """Markdown tables of startup, memory floor, size and build time, from whichever results have them."""
    lines = []

    def table(title, header, rows):
        lines.extend(["", f"### {title}", "", "| " + " | ".join(header) + " |", "|---|" + "---:|" * (len(header) - 1)])
        lines.extend("| " + " | ".join(row) + " |" for row in rows)

    kib = lambda size: f"{size / 1024:,.0f}"
    hello = {row["lang"]: row for row in results if row["problem"] == STARTUP and "median_ms" in row}
    for title, group in GROUPS:
        labels = [label for lang in group for label in (lang, "base-" + lang) if label in hello]
        if not labels:
            continue
        aot = group is AOT_LANGS
        header = ["Target", "Startup median ms", "Startup p95 ms", "Peak RSS MiB",
                  *(["Executable KiB", "Shipped KiB"] if aot else ["Program KiB", "Shipped KiB", "Runtime KiB"]), "Build s"]
        table(f"Startup and size (`{STARTUP}`): {title}", header, [
            [label_title(label), f"{row['median_ms']:.2f}", f"{row['p95_ms']:.2f}", f"{row['rss_kib'] / 1024:.1f}",
             kib(row["exe_bytes"]), kib(row["shipped_bytes"]), *([] if aot else [kib(row["runtime_bytes"])]),
             f"{row['build_s']:.2f}"]
            for label in labels for row in [hello[label]]])
    built = {(row["problem"], row["lang"]): row["build_s"] for row in results if "build_s" in row}
    problems = [p for p in PROBLEMS if p != STARTUP and any(p == problem for problem, _ in built)]
    for title, group in GROUPS:
        group = [lang for lang in group if any((p, lang) in built for p in problems)]
        if group:
            table(f"Build time (s): {title}", ["Problem", *(TITLES[lang] for lang in group)],
                  [[p, *(f"{built[p, lang]:.2f}" if (p, lang) in built else "–" for lang in group)] for p in problems])
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--langs", "--only", default=",".join(LANGS), help="comma-separated list (default: %(default)s); dart means dart-aot, haxeon-dev means haxeon")
    ap.add_argument("--problems", default=",".join(PROBLEMS))
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--startup-runs", type=int, default=30,
                    help=f"runs of {STARTUP}, whatever --runs says (default: %(default)s)")
    ap.add_argument("--size", type=int, default=0, help="index into each problem's bench sizes")
    ap.add_argument("--test-only", action="store_true")
    ap.add_argument("--cpu", type=int, default=None, help="core to pin timed runs to (default: first performance core)")
    ap.add_argument("--no-pin", action="store_true", help="do not pin timed runs to a core")
    ap.add_argument("--baseline-root", type=Path, help="also measure Haxeon's targets from another built checkout")
    ap.add_argument("--json", default=str(ROOT / "out" / "cross-lang.json"))
    a = ap.parse_args()

    langs, problems = canonical(a.langs.split(",")), a.problems.split(",")
    if min(a.runs, a.startup_runs) < 1:
        ap.error("--runs and --startup-runs must be positive")
    if not set(langs) <= set(LANGS) or not set(problems) <= set(PROBLEMS):
        ap.error("unknown language or problem")
    if any(not 0 <= a.size < len(PROBLEMS[p]["bench"]) for p in problems):
        ap.error("invalid --size")
    baseline = a.baseline_root.resolve() if a.baseline_root else None
    if baseline and not (baseline / "scripts/hashlink-path.sh").is_file():
        ap.error("invalid --baseline-root")
    if baseline:
        try:
            check_sdk(ROOT)
            check_sdk(baseline)
        except ValueError as e:
            ap.error(str(e))
    # Build times are of compiling, not of finding an earlier run's objects.
    os.environ.update(CCACHE_DISABLE="1", HAXEON_CCACHE="0")
    PIN.clear()
    if not a.no_pin and shutil.which("taskset"):
        cpu = a.cpu if a.cpu is not None else default_cpu()
        PIN.extend(["taskset", "-c", str(cpu)])
    cores = os.cpu_count() or 1
    load_before = os.getloadavg()[0]
    if load_before > cores / 4:
        print(f"warning: load average {load_before:.1f} on {cores} cpus; other work may skew timings", file=sys.stderr)
    print(f"pinned to: {PIN[-1] if PIN else 'none'}   load: {load_before:.2f}")
    results = []
    print(f"{'problem':14}{'lang':18}{'status':12}{'median s':>10}{'MAD s':>9}{'p95 s':>9}{'rss MiB':>9}")
    with tempfile.TemporaryDirectory(prefix="xlang-") as tmp:
        if not a.test_only:
            prime(build_targets(langs, baseline), Path(tmp))
        for problem in problems:
            for row in measure(problem, langs, Path(tmp), a.size, a.runs, a.test_only, baseline, a.startup_runs):
                results.append(row)
                values = (f"{row['median']:10.3f}{row['mad']:9.3f}{row['p95']:9.3f}{row['rss_mib']:9.0f}"
                          if "median" in row else row.get("detail", "")[:80].partition("\n")[0])
                print(f"{problem:14}{row['lang']:18}{row['status']:12}{values}")
    load_after = os.getloadavg()[0]
    print(f"load: {load_after:.2f} (before {load_before:.2f})")
    print(footprint_tables(results))
    Path(a.json).parent.mkdir(parents=True, exist_ok=True)
    Path(a.json).write_text(json.dumps(dict(runs=a.runs, startup_runs=a.startup_runs, problems=problems, size=a.size,
                                            test_only=a.test_only,
                                            order="rotating", langs=langs, system=platform.platform(), cpus=cores,
                                            **metadata(ROOT), baseline=metadata(baseline) if baseline else None,
                                            pinned_cpu=int(PIN[-1]) if PIN else None, load_before=load_before,
                                            load_after=load_after, results=results), indent=2))
    # A missing toolchain is a skip; a program that does not build or gives the wrong output fails the run.
    failed = [f"{row['problem']}/{row['lang']}" for row in results if row["status"] in ("build-fail", "fail")]
    if failed:
        print(f"FAIL: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
