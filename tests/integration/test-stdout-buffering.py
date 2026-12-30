#!/usr/bin/env python3
"""Check stdout retention and ordering at VM exit and blocking boundaries."""
import os
import json
from pathlib import Path
import resource
import pty
import select
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HASHLINK_DIR = Path(subprocess.check_output([str(ROOT / "scripts/hashlink-path.sh")], text=True).strip())
LIBRARY_DIR = Path(subprocess.check_output([str(ROOT / "scripts/hashlink-path.sh"), "--lib-dir"], text=True).strip())


def main():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    environment = os.environ.copy()
    environment.pop("HL_STDOUT_FLUSH", None)
    environment["LD_LIBRARY_PATH"] = os.pathsep.join([
        str(ROOT / "out"), str(HASHLINK_DIR),
        environment.get("LD_LIBRARY_PATH", "")])
    with tempfile.TemporaryDirectory(prefix="haxeon-stdout-") as directory:
        project = Path(directory)
        (project / "src").mkdir()
        def compile_body(body, extra=""):
            (project / "src/Main.hx").write_text(
                'import std.bytes.Bytes;\n'
                'import std.io.Stdio;\n'
                'import std.process.Command;\n'
                'import std.process.Environment;\n'
                'import std.time.Clock;\n'
                + extra + '\nclass Main { static function main():Void { ' + body + ' } }\n')
            bytecode = project / "main.hl"
            subprocess.run([str(ROOT / "scripts/haxeon"), "-cp", str(project / "src"),
                "-main", "Main", "--hl", str(bytecode)], check=True, capture_output=True, text=True)
            return [str(HASHLINK_DIR / "hl"), str(bytecode)]

        # A language null access throws and retains the pending stdout tail.
        compile_body('println("before-crash"); var box:Box = cast null; println(box.value);',
            'class Box { public var value:Int; public function new() { value = 1; } }')
        config = project / "haxeon.toml"
        config.write_text(
            'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\noutputDir = "build"\n\n'
            '[package]\nname = "stdout-check"\n'
        )
        subprocess.run([str(ROOT / "scripts/haxeon"), "build", "--compiler-only",
            "--project", str(config), "--output", str(project / "main.hl")], check=True, capture_output=True)
        command = [str(HASHLINK_DIR / "hl"), str(project / "main.hl")]
        result = subprocess.run(command, env=environment, capture_output=True, timeout=5)
        assert result.returncode == 1, result
        assert result.stdout == b"before-crash\n", result

        # Exercise the native fatal-error path, which can trap before exit().
        native = project / "fatal.c"
        native.write_text('#include "hl.h"\n#include <stdio.h>\n'
            'int main(void) { hl_global_init(); hl_register_thread(NULL); '
            'fputs("before-fatal", stdout); hl_fatal("stdout-test"); return 0; }\n')
        subprocess.run([os.environ.get("CC", "cc"), str(native),
            "-I", str(ROOT / "vendor/hashlink/src"), "-L", str(LIBRARY_DIR), "-lhl", "-lm", "-ldl", "-lpthread", "-o", str(project / "fatal")],
            check=True, capture_output=True)
        result = subprocess.run([str(project / "fatal")], env=environment,
            capture_output=True, timeout=5)
        assert result.returncode != 0 and result.stdout.startswith(b"before-fatal"), result
        assert b"FATAL ERROR" in result.stdout, result

        for body, code in [
            ('print("tail");', 0),
            ('print("tail"); Environment.exit(7);', 7),
            ('print("tail"); throw Exception("boom");', 1),
        ]:
            result = subprocess.run(compile_body(body), env=environment,
                capture_output=True, timeout=5)
            assert result.returncode == code and result.stdout == b"tail", result

        result = subprocess.run(compile_body('print("parent\\n"); Command.shell("printf child").status().unwrap();'),
            env=environment, capture_output=True, timeout=5)
        assert result.returncode == 0 and result.stdout == b"parent\nchild", result

        # Each program stays alive at stdin so readiness proves a timely flush.
        for body, override in [
            ('print("prompt"); _ = Stdio.stdin().read(Bytes.alloc(1));', False),
            ('print("prompt"); Stdio.stdout().flush().unwrap(); while (true) {}', False),
            ('print("prompt"); Clock.sleep(30);', False),
            ('print("prompt"); while (true) {}', True),
            ('print("prompt"); var p = new Command("/bin/true").spawn().unwrap(); while (true) {}', False),
        ]:
            env = environment.copy()
            if override:
                env["HL_STDOUT_FLUSH"] = "1"
            process = subprocess.Popen(compile_body(body), env=env,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                assert select.select([process.stdout], [], [], 3)[0], body
                assert os.read(process.stdout.fileno(), 6) == b"prompt", body
            finally:
                process.kill()
                process.communicate(timeout=5)

        # Terminal output remains immediately visible, even without a newline.
        master, slave = pty.openpty()
        process = subprocess.Popen(compile_body('print("terminal"); while (true) {}'),
            env=environment, stdout=slave, stderr=subprocess.PIPE)
        os.close(slave)
        try:
            assert select.select([master], [], [], 3)[0]
            assert os.read(master, 8) == b"terminal"
        finally:
            process.kill()
            process.communicate(timeout=5)
            os.close(master)

        with (project / "stdout.txt").open("wb") as output:
            result = subprocess.run(compile_body('print("file-tail");'), env=environment,
                stdout=output, stderr=subprocess.PIPE, timeout=5)
        assert result.returncode == 0
        assert (project / "stdout.txt").read_bytes() == b"file-tail"

        # No implicit flush for redirected output during ordinary computation.
        process = subprocess.Popen(compile_body('println("buffered"); while (true) {}'),
            env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert not select.select([process.stdout], [], [], 0.3)[0]
        finally:
            process.kill()
            process.communicate(timeout=5)
    print("HashLink stdout buffering passed")


if __name__ == "__main__":
    main()
