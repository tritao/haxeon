#!/usr/bin/env bash
# Two compile servers that share one query store (HAXEON_BUILD_CACHE) build what each is asked, however their writes fall:
# - both build at once, round after round, each edit taken by both;
# - the store is started again under a running server, as another process's eviction or discard does: what that server writes next
#   must not follow the other's segment of the same number, and a server that starts from the store builds from it.
set -euo pipefail
repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
python3 - "$repo_dir" <<'PY'
import fcntl, json, os, pathlib, shutil, socket, struct, subprocess, sys, tempfile, time

repo = pathlib.Path(sys.argv[1])
hashlink = pathlib.Path(subprocess.check_output([str(repo / 'scripts/hashlink-path.sh')], text=True).strip())
# How long a server waits without a request before it writes its store (CompilerServer.PAUSE_SECONDS), and as long again for a busy host.
PAUSE = 60

with tempfile.TemporaryDirectory(prefix='haxeon-shared-store-') as directory:
    root = pathlib.Path(directory)
    (root / 'src').mkdir()
    manifest = root / 'haxeon.toml'
    manifest.write_text('version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "fixture"\n')
    stores = root / 'stores'

    def edit(name, value, helpers=1):
        """Writes the program that exits with what this returns: `helpers` functions called after `name`."""
        # Other functions, and another number of them, than the program before: a segment put after another's reads as functions
        # that one does not hold.
        (root / 'src/Main.hx').write_text(
            'class Main {\n'
            + ''.join(f'  static function {name}{index}(by:Int):Int {{ var sum = 0; for (i in 0...by) sum += i * {index}; return sum; }}\n'
                      for index in range(helpers))
            + f'  public static function main():Int return {value}'
            + ''.join(f' + {name}{index}(3)' for index in range(helpers)) + ';\n'
            '}\n')
        return value + sum(3 * index for index in range(helpers))

    class Server:
        """The compile server of one session directory, which its first build starts."""

        def __init__(self, name):
            self.sessions, self.output = root / f'sessions-{name}', root / f'build-{name}'
            self.env = dict(os.environ, HAXEON_COMPILER_SERVER='1', HAXEON_COMPILER_SESSION_DIR=str(self.sessions),
                            HAXEON_BUILD_CACHE=str(stores), HAXEON_UNIT_CACHE='off', HAXEON_COMPILER_IDLE_SECONDS='300')

        def start(self):
            self.process = subprocess.Popen(
                [str(repo / 'scripts/haxeon'), 'build', '--verbosity=normal', '--project', str(manifest), '--build-dir', str(self.output)],
                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

        def finish(self, expected):
            log, _ = self.process.communicate(timeout=120)
            assert self.process.returncode == 0, f'{self.output.name} failed:\n{log}'
            assert 'query store discarded' not in log, log
            module = next(self.output.rglob('main.hl'))
            result = subprocess.run([str(hashlink / 'hl'), str(module)], env=self.env, timeout=20).returncode
            assert result == expected, f'{self.output.name} built a program that exits with {result}, not {expected}:\n{log}'

        def build(self, expected):
            self.start()
            self.finish(expected)

        def stop(self):
            """Shuts the server down, which writes the store it owes first."""
            for state in self.sessions.glob('*.json'):
                try:
                    value = json.loads(state.read_text())
                    with socket.create_connection(('127.0.0.1', value['port']), timeout=5) as client:
                        body = json.dumps({'token': value['token'], 'shutdown': True}).encode()
                        client.sendall(struct.pack('<i', len(body)) + body)
                        client.recv(1024)
                except (OSError, ValueError, KeyError):
                    continue
                deadline = time.monotonic() + 30
                while pathlib.Path(f'/proc/{value["pid"]}').exists() and time.monotonic() < deadline:
                    time.sleep(0.05)

    def segments():
        return sorted(stores.glob('*/*.segment'))

    def wait_for(condition, what):
        deadline = time.monotonic() + PAUSE
        while not condition():
            assert time.monotonic() < deadline, f'timed out waiting for {what}: {segments()}'
            time.sleep(0.05)

    first, second, third = Server('first'), Server('second'), Server('third')
    try:
        # The first server writes the store, and goes on running.
        first.build(edit('early', 1, helpers=6))
        # The others run the worker the first built.
        for server in (second, third):
            shutil.copytree(first.sessions, server.sessions, ignore=shutil.ignore_patterns('*.json', '*.lock', '*.tmp*'))
        wait_for(segments, 'the first server to write the store')
        assert len(list(stores.iterdir())) == 1, list(stores.iterdir())
        store = next(stores.iterdir())
        # The store goes, as `QueryStoreFiles.evict` removes one, and the second server starts it again.
        with open(store / 'store.lock', 'r+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            for segment in store.glob('*.segment'):
                segment.unlink()
        second.build(edit('late', 2))
        second.stop()
        assert segments(), 'the second server wrote no store'
        # The first server writes what it changed since a segment that is gone.
        first.build(edit('early', 3, helpers=7))
        first.stop()
        assert len(segments()) == 1, f'a segment follows one it was not made from: {segments()}'
        third.build(edit('early', 4, helpers=7))
        third.build(edit('late', 5, helpers=2))

        # All of them at once, each edit built by every server; one starts anew each round from what the others wrote.
        servers = [first, second, third]
        for number in range(6):
            expected = edit('early' if number % 2 else 'late', 10 + number, helpers=1 + number % 4)
            for server in servers:
                server.start()
            for server in servers:
                server.finish(expected)
            servers[number % 3].stop()
    finally:
        for server in (first, second, third):
            server.stop()
    print('PASS: compile servers that share a query store build what each is asked')
PY
