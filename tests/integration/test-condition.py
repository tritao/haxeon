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
import std.thread.Monitor;
import std.thread.Thread;
import std.time.Instant;
class MonitorState {
  public var ready:Bool = false;
  public var count:Int = 0;
  public function new() {}
}
class Main {
  static function main():Int {
    var condition = new Condition();
    var elapsed = condition.with(() -> {
      var started = Instant.now();
      _ = condition.wait(0.05);
      started.elapsed();
    });
    if (elapsed < 0.04) throw "Timed wait returned early";
    var done = false;
    Thread.spawn("test.condition", () -> {
      condition.withVoid(() -> {
        done = true;
        condition.broadcast();
      });
    });
    condition.withVoid(() -> {
      while (!done) _ = condition.wait();
    });
    var monitor = new Monitor(new MonitorState());
    var threw = false;
    try {
      monitor.withVoid((s, _) -> {
        s.count = 1;
        throw new Exception("boom");
      });
    } catch (_:Exception) {
      threw = true;
    }
    if (!threw) throw "Monitor.withVoid did not propagate exception";
    Thread.spawn("test.monitor", () -> {
      monitor.withVoid((s, c) -> {
        s.count += 41;
        s.ready = true;
        c.broadcast();
      });
    });
    var total = monitor.with((s, c) -> {
      while (!s.ready) _ = c.wait();
      s.count;
    });
    if (total != 42) throw 'Unexpected monitor total $total';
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
