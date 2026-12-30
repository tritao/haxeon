#!/usr/bin/env bash
# The first edit of a watch patches the app when the module it starts was published by a build that failed: the native library's
# build failed beside a compile that succeeded, and the compile server that holds the module's history ended before it recorded it
# (cli.CompilerServer writes it once idle). Taking the module as up to date started the app on it, and the new server numbered
# another one, so the first edit reloaded the app ("module identity changed").
set -euo pipefail
repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
python3 - "$repo_dir" <<'PY'
import json, os, pathlib, shutil, signal, subprocess, sys, tempfile, time

repo = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix='haxeon-live-unrecorded-') as directory:
    root = pathlib.Path(directory)
    app, tiny, sessions = root / 'app', root / 'tiny', root / 'sessions'
    for path in (app / 'src', tiny / 'native', tiny / 'ffi', tiny / 'src', sessions):
        path.mkdir(parents=True)
    (tiny / 'haxeon.toml').write_text(
        'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "tiny"\n\n[ffi]\ninterfaces = ["ffi/tiny.hxi"]\n\n'
        '[native.cmake]\nsource = "native"\ntarget = "tiny_core"\nlibrary = "tiny_core"\n'
        'inputs = ["native/CMakeLists.txt", "native/tiny.c"]\n')
    (tiny / 'native/CMakeLists.txt').write_text(
        'cmake_minimum_required(VERSION 3.21)\nproject(tiny_core LANGUAGES C)\n'
        # The environment breaks the build, as a bad compiler launcher does, so that no source differs in the next one.
        'if(DEFINED ENV{TINY_BROKEN})\n  message(FATAL_ERROR "broken environment")\nendif()\nadd_library(tiny_core SHARED tiny.c)\n')
    (tiny / 'native/tiny.c').write_text('int tiny_answer(void) { return 1; }\n')
    (tiny / 'ffi/tiny.hxi').write_text(
        'interface Tiny @target("portable-abi64") @library("tiny_core") {\n  extern fn tiny_answer() -> i32;\n}\n')
    (app / 'haxeon.toml').write_text(
        'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "tiny-app"\n\n'
        '[dependencies]\ntiny = { path = "../tiny" }\n')

    def edit(value):
        (app / 'src/Main.hx').write_text(f'''import std.time.Clock;

class Main {{
	static function value():Int return {value};
	public static function start(arguments:String):Void {{}}
	public static function tick():Int {{ Clock.sleep(0.05); println("value " + value()); return Tiny.tiny_answer(); }}
	public static function close():Int return 0;
	public static function saveState():String return "";
	public static function restoreState(state:String):Void {{}}
	public static function main():Void {{}}
}}
''')

    env = dict(os.environ, HAXEON_COMPILER_SERVER='1', HAXEON_COMPILER_SESSION_DIR=str(sessions),
               HAXEON_COMPILER_IDLE_SECONDS='120')
    log = root / 'watch.log'

    def watch(**extra):
        with open(log, 'w') as output:
            return subprocess.Popen([str(repo / 'scripts/haxeon'), 'run', '--watch', '-v', 'normal', '--project',
                                     str(app / 'haxeon.toml')], env=dict(env, **extra), stdout=output, stderr=subprocess.STDOUT,
                                    start_new_session=True)

    def end_workers():
        for state in sessions.glob('*.json'):
            try:
                os.kill(json.loads(state.read_text())['pid'], signal.SIGKILL)
            except (OSError, ValueError):
                pass
            state.unlink(missing_ok=True)

    def expect(condition, message):
        if not condition:
            raise SystemExit(f'FAIL: {message}\n{log.read_text()[-4000:]}')

    def wait_for(process, text):
        deadline = time.monotonic() + 240
        while text not in log.read_text():
            expect(process.poll() is None and time.monotonic() < deadline, f'the watch never printed "{text}"')
            time.sleep(0.05)

    def stop(process):
        if process is not None and process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            process.wait(timeout=60)

    process = None
    try:
        # The live host first: a watch that has to build it gives the new server time to number its module before the app loads one.
        edit(1)
        process = watch()
        wait_for(process, 'value 1')
        stop(process)
        end_workers()
        shutil.rmtree(app / 'build')

        process = watch(TINY_BROKEN='1')
        expect(process.wait(timeout=240) != 0, 'the broken environment must fail the native build')
        published = app / 'build/host/main.hl.live.full'
        expect(published.exists(), 'the compile beside the failed native build must publish its module')
        end_workers()
        expect(not (app / 'build/host/main.hl.live.state').exists(), 'the server must end before it records the history')
        process = watch()
        wait_for(process, 'value 1')
        edit(2)
        wait_for(process, 'value 2')
        output = log.read_text()
        expect('patched live module' in output and 'reload' not in output,
               'the first edit must patch the running app, not reload it')
        print('PASS: the first edit patches an app whose module a failed build published')
    finally:
        stop(process)
        end_workers()
PY
