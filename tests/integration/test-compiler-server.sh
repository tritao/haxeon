#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
python3 - "$repo_dir" <<'PY'
import hashlib, json, os, pathlib, re, socket, struct, subprocess, sys, tempfile, time

repo = pathlib.Path(sys.argv[1])
env = os.environ.copy()
env['HAXEON_COMPILER_SERVER'] = '1'
env['LD_LIBRARY_PATH'] = str(repo / 'out') + ':' + str(pathlib.Path(subprocess.check_output([str(repo / 'scripts/hashlink-path.sh')], text=True).strip())) + ':' + env.get('LD_LIBRARY_PATH', '')

def stop(state):
    try:
        value = json.loads(state.read_text())
        with socket.create_connection(('127.0.0.1', value['port']), timeout=5) as client:
            body = json.dumps({'token': value['token'], 'shutdown': True}).encode()
            client.sendall(struct.pack('<i', len(body)) + body)
            client.recv(1024)
    except (OSError, ValueError):
        pass

with tempfile.TemporaryDirectory(prefix='haxeon-compiler-server-') as directory:
    root = pathlib.Path(directory)
    (root / 'src').mkdir()
    manifest = root / 'haxeon.toml'
    manifest.write_text('version = 1\nentry = "Main"\nsourceRoots = ["src"]\noutputDir = "build"\n\n[package]\nname = "fixture"\n')
    main = root / 'src/Main.hx'
    states = root / 'sessions'
    env['HAXEON_COMPILER_SESSION_DIR'] = str(states)
    units = root / 'units'
    env['HAXEON_UNIT_CACHE'] = str(units)
    # The build id is a function of the module's bytes: the same bytes give the same id, other bytes another.
    ids_by_content, contents_by_id = {}, {}
    def source(value):
        main.write_text('class Main { public static function main():Int { return ' + value + '; } }\n')
    def build(success=True, extra=(), environment=env, own_group=False):
        process = subprocess.Popen([str(repo / 'scripts/haxeon'), 'build', '--verbosity=normal', '--project', str(manifest), *extra],
                                   env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                   process_group=0 if own_group else None)
        output, _ = process.communicate(timeout=120)
        p = subprocess.CompletedProcess(process.args, process.returncode, output)
        if own_group:
            # As a tool that runs the build in a group of its own stops that group when the build ends: the worker the build
            # started has left it, so it keeps running.
            try:
                os.killpg(process.pid, 9)
            except ProcessLookupError:
                pass
        assert (p.returncode == 0) == success, p.stdout
        if success:
            binary = root / 'build/host/main.hl'
            if binary.exists():
                content = hashlib.sha256(binary.read_bytes()).hexdigest()
                build_id = binary.with_name(binary.name + '.build-id').read_text()
                assert re.fullmatch('[0-9a-f]{64}', build_id), build_id
                assert ids_by_content.setdefault(content, build_id) == build_id, (content, build_id)
                assert contents_by_id.setdefault(build_id, content) == content, (content, build_id)
        return p.stdout
    hashlink = pathlib.Path(subprocess.check_output([str(repo / 'scripts/hashlink-path.sh')], text=True).strip())
    def worker(state, extra_args=()):
        # The worker program: the compiler built ahead of time when it is current (build.AotCompiler), which needs no bytecode
        # in the session directory, else the VM with the worker bytecode built there.
        programs = list(states.glob('*.hl'))
        command = [str(programs[0])] if programs else [str(hashlink / 'haxeon-aot'), 'serve']
        return subprocess.Popen(([str(hashlink / 'hl')] if programs else []) + command + list(extra_args) + [str(state)], env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    def run(expected, output='host/main.hl'):
        p = subprocess.run([str(hashlink / 'hl'), str(root / 'build' / output)], env=env, timeout=20)
        assert p.returncode == expected, (output, p.returncode, expected)
    try:
        # A session directory that already exists, readable by others, is made private again (chmod 700).
        states.mkdir(mode=0o755)
        states.chmod(0o755)
        source('7')
        build(own_group=True)
        run(7)
        # The server saves the compilation units once it has answered, at once rather than at its next pause.
        deadline = time.monotonic() + 5
        while not list(units.glob('stdlib/*.hxcu')) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert list(units.glob('stdlib/*.hxcu')), 'the server saved no compilation unit after its answer'
        assert states.stat().st_mode & 0o777 == 0o700, oct(states.stat().st_mode)
        assert len(list(states.glob('*.json'))) == 1
        # A worker of another compiler version for this same project can never be reused.
        current = next(states.glob('*.json')).stem
        obsolete_state = states / ('0' * 64 + current[64:] + '.json')
        unrelated_state = states / ('1' * 64 + '-' + 'f' * 16 + '.json')
        aot = not list(states.glob('*.hl'))
        obsolete = worker(obsolete_state)
        unrelated = worker(unrelated_state)
        # A worker publishes its state once the VM has loaded the compiler, which takes seconds, not milliseconds.
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if obsolete_state.exists() and unrelated_state.exists():
                break
            time.sleep(0.05)
        assert obsolete_state.exists() and unrelated_state.exists(), 'extra workers did not start'
        time.sleep(1)
        source('9')
        assert 'reusing compiler session' in build()
        run(9)
        # Editing a module with inline conditional compilation must compare its active
        # declarations rather than feeding directives to the ordinary lexer.
        main.write_text('class Main { public static function main():Int { return #if hl 10 #else 11 #end; } }\n')
        assert 'reusing compiler session' in build()
        run(10)
        main.write_text('class Main { public static function main():Int { return #if hl 12 #else 11 #end; } }\n')
        assert 'reusing compiler session' in build()
        run(12)
        obsolete.wait(timeout=5)
        assert not obsolete_state.exists(), 'obsolete worker was not shut down'
        assert unrelated_state.exists() and unrelated.poll() is None, 'another project\'s worker was retired under the limit'
        # Beyond the global limit, the least recently used worker of any project is retired.
        source('10')
        assert 'reusing compiler session' in build(environment=dict(env, HAXEON_COMPILER_WORKERS='1'))
        run(10)
        unrelated.wait(timeout=5)
        assert not unrelated_state.exists(), 'least recently used worker was not retired'
        # Whether a worker's process is alive and how much memory it holds are read from /proc, so only Linux retires a dead
        # worker's state file or a worker beyond the memory budget (CompilerClient.workerMemory).
        linux = sys.platform.startswith('linux')
        # A state file whose process is gone is dropped.
        dead_state = states / ('2' * 64 + '-' + 'e' * 16 + '.json')
        dead_state.write_text(json.dumps({'port': 1, 'token': '0' * 64, 'pid': 2 ** 22 + 1}))
        source('9')
        build()
        assert not linux or not dead_state.exists(), 'dead worker state was not removed'
        if not linux:
            dead_state.unlink()
        # Beyond the memory budget, other workers are retired even under the count limit.
        heavy_state = states / ('3' * 64 + '-' + 'd' * 16 + '.json')
        heavy = worker(heavy_state)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if heavy_state.exists():
                break
            time.sleep(0.05)
        assert heavy_state.exists(), 'the heavy worker did not start'
        time.sleep(1)
        source('12')
        build(environment=dict(env, HAXEON_COMPILER_MEMORY_MB='1'))
        run(12)
        if linux:
            heavy.wait(timeout=5)
            assert not heavy_state.exists(), 'worker beyond the memory budget was not retired'
        else:
            stop(heavy_state)
            heavy.wait(timeout=5)
        # A compile that does not fit beside one under way (a reservation whose lock its client holds) waits until that ends.
        if linux:
            import fcntl, threading
            other = states / ('compile-' + 'c' * 16 + '-4000-0a.running')
            holder = os.fdopen(os.open(other, os.O_RDWR | os.O_CREAT, 0o600), 'r+')
            fcntl.flock(holder, fcntl.LOCK_EX)
            abandoned = states / ('compile-' + 'b' * 16 + '-4000-0b.running')
            os.close(os.open(abandoned, os.O_RDWR | os.O_CREAT, 0o600))
            for peak in states.glob('*.peak'):
                assert int(peak.read_text()) > 0, 'a worker without a peak was recorded'
                peak.write_text('4000')
            source('13')
            ended = []
            def end():
                ended.append(time.monotonic())
                holder.close()
            timer = threading.Timer(4, end)
            timer.start()
            output = build(environment=dict(env, HAXEON_COMPILER_MEMORY_MB='4200'))
            assert ended and 'Waiting for memory' in output, 'a compile did not wait for memory:\n' + output
            run(13)
            assert not other.exists() and not abandoned.exists(), 'reservations of ended clients were not removed'
            assert not list(states.glob('*.running')), 'the build left its reservation'
            # With nothing else running a compile starts, however little memory it may use.
            source('14')
            output = build(environment=dict(env, HAXEON_COMPILER_MEMORY_MB='1'))
            assert 'Waiting for memory' not in output, output
            run(14)
        source('unknown_value')
        build(success=False)
        source('11')
        build()
        run(11)
        # A missing sidecar is a missing build output, even with unchanged source.
        for suffix in ('.functions', '.descriptors', '.descriptors.json'):
            sidecar = root / ('build/host/main.hl' + suffix)
            expected = sidecar.read_bytes()
            sidecar.unlink()
            assert 'reusing compiler session' in build()
            assert sidecar.read_bytes() == expected, 'rebuild changed an unchanged sidecar: ' + suffix
        state = next(states.glob('*.json'))
        # Closing a requester cancels its transaction and leaves the worker reusable.
        descriptor = json.loads(state.read_text())
        cancelled_output = root / 'build/cancelled.hl'
        cancelled_output.write_bytes(b'previous successful publication')
        cancelled_sidecars = [pathlib.Path(str(cancelled_output) + suffix)
                              for suffix in ('.descriptors', '.descriptors.json')]
        for sidecar in cancelled_sidecars:
            sidecar.write_bytes(b'previous successful descriptor publication')
        with socket.create_connection(('127.0.0.1', descriptor['port']), timeout=5) as client:
            arguments = ['--target=hl', '--entry=Main', '--root=' + str(root / 'src'),
                         '--output=' + str(cancelled_output), str(main)]
            body = json.dumps({'token': descriptor['token'], 'arguments': arguments}).encode()
            client.sendall(struct.pack('<i', len(body)) + body)
            # The first progress message precedes request preparation and compilation.
            assert client.recv(4096), 'worker did not begin cancellation fixture'
        source('14')
        build()
        run(14)
        assert cancelled_output.read_bytes() == b'previous successful publication', 'cancellation damaged previous bytecode'
        for sidecar in cancelled_sidecars:
            assert sidecar.read_bytes() == b'previous successful descriptor publication', 'cancellation damaged previous descriptors'
        assert not list((root / 'build').glob('cancelled.hl.request-*')), 'cancelled staging artifacts leaked'
        assert json.loads(state.read_text())['token'] == descriptor['token'], 'cancellation killed the shared worker'
        old_token = json.loads(state.read_text())['token']
        stop(state)
        source('13')
        build()
        run(13)
        assert json.loads(next(states.glob('*.json')).read_text())['token'] != old_token
        # The failed request searches a source outside the entry's dependency closure.
        candidate = root / 'src/elsewhere/Controls.hx'
        candidate.parent.mkdir()
        candidate.write_text('package elsewhere; class Controls {} class SuggestionWidget {}\n')
        binary = root / 'build/suggestion-isolation.hl'

        def fixed_build(label, after_failure):
            state = states / (label + '.json')
            process = worker(state)
            try:
                deadline = time.monotonic() + 30
                while not state.exists() and process.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.05)
                assert state.exists(), 'suggestion isolation worker did not start'
                descriptor = json.loads(state.read_text())

                def request():
                    arguments = ['--target=hl', '--entry=Main', '--root=' + str(root / 'src'),
                                 '--output=' + str(binary), '--verbosity=diagnostic', str(main)]
                    with socket.create_connection(('127.0.0.1', descriptor['port']), timeout=120) as client:
                        body = json.dumps({'token': descriptor['token'], 'arguments': arguments}).encode()
                        client.sendall(struct.pack('<i', len(body)) + body)
                        with client.makefile() as responses:
                            return [json.loads(line) for line in responses]

                if after_failure:
                    main.write_text('class Main { public static function main():Int { var widget:SuggestionWidget; return 19; } }\n')
                    failure = request()
                    assert failure[-1]['status'] == 1, failure
                    assert any('help: import elsewhere.Controls.SuggestionWidget;' in response.get('diagnostics', '')
                               for response in failure), failure
                source('19')
                output = request()
                assert output[-1]['status'] == 0, output
                messages = '\n'.join(response['message'] for response in output if 'message' in response)
                stats = re.search(r'compiler phases \(reused: ([^\n]+?)\) \(ms\)', messages)
                retyped = re.search(r'compiler: \d+ ms, (\d+) functions retyped', messages)
                assert stats and retyped, messages
                run(19, 'suggestion-isolation.hl')
                normalized = re.sub(r', facts moved: \d+', '', stats[1])
                return binary.read_bytes(), (normalized, retyped[1])
            finally:
                stop(state)
                process.wait(timeout=10)

        recovered_binary, recovered_stats = fixed_build('after-failure', True)
        clean_binary, clean_stats = fixed_build('fixed-alone', False)
        assert recovered_binary == clean_binary, 'suggestion search changed the recovered build output'
        assert recovered_stats == clean_stats, (recovered_stats, clean_stats)
        # One-shot server mode (`serve --once STATE`, ADR 0025 Slice D2.2): answers one compile request, flushes its
        # query store off the client's wait path, removes its state file, and exits cleanly with no resident worker left.
        source('17')
        once_state = states / 'once-direct.json'
        once_output = root / 'build/once-direct.hl'
        once_store = root / 'build/once-store'
        once_worker = worker(once_state, ['--once'])
        try:
            deadline = time.monotonic() + 30
            while not once_state.exists() and once_worker.poll() is None and time.monotonic() < deadline:
                time.sleep(0.05)
            assert once_state.exists(), 'one-shot server did not publish its state'
            once_descriptor = json.loads(once_state.read_text())
            assert not once_descriptor.get('canRetire'), once_descriptor
            assert once_descriptor.get('idleSeconds') == 0, once_descriptor
            with socket.create_connection(('127.0.0.1', once_descriptor['port']), timeout=120) as client:
                arguments = ['--target=hl', '--entry=Main', '--root=' + str(root / 'src'),
                             '--output=' + str(once_output), '--build-cache=' + str(once_store), str(main)]
                body = json.dumps({'token': once_descriptor['token'], 'arguments': arguments}).encode()
                client.sendall(struct.pack('<i', len(body)) + body)
                with client.makefile() as responses:
                    once_responses = [json.loads(line) for line in responses]
            assert once_responses[-1]['status'] == 0, once_responses
            run(17, 'once-direct.hl')
            assert once_worker.wait(timeout=30) == 0, 'one-shot server did not exit cleanly after one request'
            assert not once_state.exists(), 'one-shot server did not remove its state file'
            assert any(once_store.rglob('*')), 'one-shot server did not flush its query store'
        finally:
            if once_worker.poll() is None:
                stop(once_state)
                once_worker.wait(timeout=10)
        # CLI opt-in via HAXEON_COMPILER_SERVER=once runs through the one-shot server without leaving a resident worker.
        resident_before = set(p.name for p in states.glob('*.json') if not p.name.startswith('once-'))
        once_cli_output = build(extra=('--output=build/once-cli.hl',), environment=dict(env, HAXEON_COMPILER_SERVER='once'))
        assert 'reusing compiler session' not in once_cli_output and 'interpreting the compiler' not in once_cli_output, once_cli_output
        run(17, 'once-cli.hl')
        resident_after = set(p.name for p in states.glob('*.json') if not p.name.startswith('once-'))
        assert resident_after == resident_before, (resident_before, resident_after)
        deadline = time.monotonic() + 30
        while list(states.glob('once-*.json')) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert not list(states.glob('once-*.json')), 'one-shot CLI server left its state file behind'
        source('13')
        fallback = dict(env, HAXEON_COMPILER_SERVER='0')
        workers = set(states.glob('*.hl'))
        output = build(extra=('--output=build/fallback.hl',), environment=fallback)
        assert 'reusing compiler session' not in output and 'interpreting the compiler' not in output, output
        run(13, 'fallback.hl')
        # A compiled compiler: the one built ahead of time, or bytecode built for the one-shot run.
        assert len(set(states.glob('*.hl')) - workers) == (0 if aot else 1), 'one-shot build did not use a compiled compiler'
        source('unknown_value')
        build(success=False, extra=('--output=build/fallback.hl',), environment=fallback)
        # A continuous integration job has no worker unless it asks for one.
        source('19')
        job = {name: value for name, value in env.items() if name != 'HAXEON_COMPILER_SERVER'}
        started = set(p.name for p in states.glob('*.json'))
        build(extra=('--output=build/job.hl',), environment=dict(job, CI='true'))
        run(19, 'job.hl')
        left = set(p.name for p in states.glob('*.json')) - started
        assert not left, f'a build with CI set left a worker: {left}'
        # Modules added and deleted under names of their own, as in a long session of an editor or a watch. What names them stays
        # numbered in the worker, so once most of what it names is gone it ends at a pause, and the next one starts from its store as
        # if they had never been: the live heap after a build is the same however many modules went before.
        churned = root / 'churn'
        churned.mkdir()
        entry = churned / 'Main.hx'
        store = root / 'churn-store'
        def program(module=None, value=1):
            entry.write_text('class Main { public static function main():Int return ' + str(value)
                             + (f' + {module}.run(3)' if module else '') + '; }\n')
        def module(name):
            types = ''.join(f'class {name}Part{part} {{ var held:Int; public function new(held:Int) this.held = held; '
                            f'public function sum(depth:Int):Int return depth <= 0 ? {part} : held + sum(depth - 1); '
                            f'public function twice(by:Int):Int return sum(by) + sum(by + {part}); }}\n' for part in range(12))
            (churned / f'{name}.hx').write_text(types + f'class {name} {{ public static function run(by:Int):Int return '
                + ' + '.join(f'new {name}Part{part}(by).twice(by)' for part in range(12)) + '; }\n')

        class Churn:
            """A worker with a short pause, its log, and the live heap its census reports after each build."""
            def __init__(self, label, live=False):
                self.label, self.live, self.state, self.log = label, live, root / (label + '.json'), root / (label + '.log')
                # The one-shot build above left its compiler beside the worker's program.
                programs = sorted(workers)
                command = [str(hashlink / 'hl'), str(programs[0])] if programs else [str(hashlink / 'haxeon-aot'), 'serve']
                settings = dict(env, HAXEON_COMPILER_PAUSE_SECONDS='2', HAXEON_COMPILER_DEAD_NAMES='300',
                                HAXEON_PEAK_CENSUS='request-done', HL_GC_CENSUS_PAGES_ONLY='1', HAXEON_IR_THREADS='4',
                                HAXEON_SECTION_THREADS='4')
                with self.log.open('w') as log:
                    self.process = subprocess.Popen(command + [str(self.state)], env=settings, stdin=subprocess.DEVNULL,
                                                    stdout=log, stderr=subprocess.STDOUT)
                deadline = time.monotonic() + 30
                while not self.state.exists() and self.process.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.05)
                assert self.state.exists(), f'{label}: the worker did not start: {self.log.read_text()}'
                self.descriptor = json.loads(self.state.read_text())
            def build(self):
                arguments = ['--target=hl', '--entry=Main', '--root=' + str(churned), '--output=' + str(churned / 'main.hl'),
                             '--build-cache=' + str(store), '--verbosity=detailed'] + (['--live'] if self.live else [])
                arguments += [str(path) for path in sorted(churned.glob('*.hx'))]
                with socket.create_connection(('127.0.0.1', self.descriptor['port']), timeout=120) as client:
                    body = json.dumps({'token': self.descriptor['token'], 'arguments': arguments}).encode()
                    client.sendall(struct.pack('<i', len(body)) + body)
                    with client.makefile() as responses:
                        output = [json.loads(line) for line in responses]
                assert output[-1]['status'] == 0, output
                return int(re.search(r'compiler: \d+ ms, (\d+) functions retyped',
                                     '\n'.join(response.get('message', '') for response in output))[1])
            def heaps(self):
                found = re.findall(r'^census request-done total .* live ([\d.]+) MB .* live blocks (\d+)$', self.log.read_text(), re.M)
                return [(int(blocks), float(size)) for size, blocks in found]
            def churn(self, first, count):
                for number in range(first, first + count):
                    module(f'Churned{number}')
                    program(f'Churned{number}')
                    self.build()
                    (churned / f'Churned{number}.hx').unlink()
                    program()
                    self.build()
            def retired(self, seconds):
                try:
                    return self.process.wait(timeout=seconds) == 0
                except subprocess.TimeoutExpired:
                    return False

        cycles, settled, retyped = 8, [], []
        for generation in range(4):
            program()
            session = Churn(f'churn-{generation}')
            try:
                retyped.append(session.build())
                # The first pause: a worker just started has nothing to end for.
                assert not session.retired(3), f'a worker ended before anything was deleted: {session.log.read_text()}'
                session.churn(generation * cycles, cycles)
                assert session.retired(30), f'the worker kept the names of {cycles} deleted modules: {session.log.read_text()}'
                assert not session.state.exists(), 'a worker that ended left its rendezvous'
                settled.append(session.heaps()[0])
            finally:
                stop(session.state)
                session.process.wait(timeout=30)
        # The first worker had no store. Every other starts from one, after 8, 16 and 24 deleted modules.
        assert retyped[0] > 0 and retyped[1:] == [0, 0, 0], f'a worker that replaced another typed functions again: {retyped}'
        blocks, sizes = [heap[0] for heap in settled[1:]], [heap[1] for heap in settled[1:]]
        assert max(blocks) - min(blocks) <= 2 * cycles, f'deleted modules left live blocks behind: {settled}'
        assert max(sizes) - min(sizes) <= 0.2, f'deleted modules left live memory behind: {settled}'
        assert not any(b'Churned1Part' in segment.read_bytes() for segment in store.rglob('*.segment')), \
            'the store names a module deleted long before'
        print(f'live heap of a worker (blocks, MB) after {cycles}, {2 * cycles} and {3 * cycles} deleted modules: {settled[1:]}')
        # The identities a live worker published are a running program's: however much is deleted, it stays.
        program()
        session = Churn('churn-live', live=True)
        try:
            session.build()
            session.churn(100, cycles)
            assert not session.retired(6), f'a live worker ended: {session.log.read_text()}'
        finally:
            stop(session.state)
            session.process.wait(timeout=30)
        print('PASS: compiler worker reuse, retirement limits, module churn, error recovery, suggestion isolation, sidecars, disconnect cancellation, restart, one-shot server, and compiled one-shot fallback')
    finally:
        for state in states.glob('*.json'):
            stop(state)
PY
