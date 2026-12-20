#!/usr/bin/env python3
"""Verify that the compiled Condition API reaches HashLink's native waits."""

import json
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
HASHLINK_DIR = Path(subprocess.check_output([str(ROOT / "scripts/hashlink-path.sh")], text=True).strip())


def main():
    with tempfile.TemporaryDirectory(prefix="haxeon-condition-") as directory:
        project = Path(directory)
        (project / "src").mkdir()
        (project / "haxeon.toml").write_text(
            'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\noutputDir = "build"\n\n'
            '[package]\nname = "condition-check"\n'
        )
        (project / "src/Main.hx").write_text('''import std.thread.Condition;
import std.thread.Thread;
import std.time.Instant;
class Main {
  static function main():Int {
    var condition = new Condition();
    condition.acquire();
    var started = Instant.now();
    _ = condition.wait(0.05);
    var elapsed = started.elapsed();
    condition.release();
    if (elapsed < 0.04) throw "Timed wait returned early";
    var done = false;
    Thread.spawn("test.condition", function() {
      condition.acquire();
      done = true;
      condition.broadcast();
      condition.release();
    });
    condition.acquire();
    while (!done) _ = condition.wait();
    condition.release();
    return 0;
  }
}
''')
        bytecode = project / "main.hl"
        subprocess.run([str(ROOT / "scripts/haxeon"), "build", "--compiler-only",
                        "--project", str(project / "haxeon.toml"), "--output", str(bytecode)],
                       check=True, capture_output=True, text=True)
        environment = os.environ.copy()
        environment["LD_LIBRARY_PATH"] = os.pathsep.join(
            [str(ROOT / "out"), str(HASHLINK_DIR), environment.get("LD_LIBRARY_PATH", "")])
        subprocess.run([str(HASHLINK_DIR / "hl"), str(bytecode)],
                       check=True, timeout=5, env=environment, capture_output=True, text=True)
    print("HashLink condition waits passed")


if __name__ == "__main__":
    main()
