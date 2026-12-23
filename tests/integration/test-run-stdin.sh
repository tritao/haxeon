#!/usr/bin/env bash
# haxeon run gives the program its standard streams: input reaches it as it is written, and standard output is the program's
# alone, with the build's progress on standard error, so a client can speak a protocol to it through pipes.
set -euo pipefail
repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
python3 - "$repo_dir" <<'PY'
import json, os, pathlib, selectors, signal, subprocess, sys, tempfile, time
repo = pathlib.Path(sys.argv[1])
haxeon = str(repo/'scripts/haxeon')
MAIN = '''package demo.server;

import std.io.BufferedReader;
import std.io.Stdio;
import std.json.Json;
import std.process.Environment;

@:wire struct Call {
	public final id:Int;
	public final method:String;
}

@:wire struct Reply {
	public final id:Int;
	public final result:String;
}

function main():Int {
	final input = BufferedReader(Stdio.stdin());
	while (true) {
		final line = input.readLine().unwrap();
		if (line == null)
			break;
		final call = Json.decode<Call>(line).unwrap();
		println(Json.encode(Reply(call.id, 'called ${call.method}')));
		Stdio.stdout().flush().unwrap();
	}
	return Environment.arguments().length;
}
'''

def call(id):
    return json.dumps({'id': id, 'method': 'tools/list'}) + '\n'

def reply(id):
    return json.dumps({'id': id, 'result': 'called tools/list'}, separators=(',', ':')) + '\n'

def run(arguments, text, status=0):
    ended = subprocess.run([haxeon] + arguments, input=text, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                           timeout=180, cwd=temporary)
    assert ended.returncode == status, (arguments, ended)
    return ended

with tempfile.TemporaryDirectory(prefix='haxeon-run-stdin-') as temporary:
    project = pathlib.Path(temporary)/'server'
    (project/'src/demo/server').mkdir(parents=True)
    (project/'haxeon.toml').write_text('version = 1\nentry = "demo.server.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "demo-server"\n')
    (project/'src/demo/server/Main.hx').write_text(MAIN)

    # The first run builds: none of the input goes to the build, and none of the build's progress to standard output.
    ended = run(['run', '--project', str(project)], call(1) + call(2))
    assert ended.stdout == reply(1) + reply(2), ended
    assert 'Building demo-server' in ended.stderr, ended
    # Up to date, with every action and the launch reported; the program's exit status is the command's.
    ended = run(['run', '--project', str(project), '-v', 'normal', '--', 'a', 'b', 'c'], call(3), 3)
    assert ended.stdout == reply(3), ended
    assert 'Launching' in ended.stderr, ended
    ended = run(['run', '--quiet', '--project', str(project)], '')
    assert ended.stdout == '' and ended.stderr == '', ended
    # A script too.
    script = pathlib.Path(temporary)/'echo.hx'
    script.write_text('import std.io.Stdio;\n\nfunction main():Void println("read " + Stdio.stdin().readText().unwrap().trim());\n')
    os.environ['HAXEON_SCRIPT_CACHE'] = str(pathlib.Path(temporary)/'scripts')
    assert run([str(script)], 'a line\n').stdout == 'read a line\n'

    # A conversation: each reply arrives while the input is still open, and its end ends the program.
    process = subprocess.Popen([haxeon, 'run', '--project', str(project)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            for id in (4, 5):
                process.stdin.write(call(id).encode())
                process.stdin.flush()
                expected, output, deadline = reply(id).encode(), b'', time.monotonic() + 90
                while len(output) < len(expected) and time.monotonic() < deadline and process.poll() is None:
                    for event, _ in selector.select(0.1):
                        output += os.read(event.fileobj.fileno(), 65536)
                assert output == expected, (output, process.poll())
        rest, _ = process.communicate(timeout=30)
        assert rest == b'' and process.returncode == 0, (rest, process.returncode)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=10)
print('PASS: run connects the program to its standard input and keeps standard output its own')
PY
