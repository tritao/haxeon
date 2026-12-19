#!/usr/bin/env python3
"""Verify caught Haxe exceptions retain HashLink source frames."""

import json
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
HASHLINK_DIR = Path(subprocess.check_output([str(ROOT / "scripts/hashlink-path.sh")], text=True).strip())


def main():
    with tempfile.TemporaryDirectory(prefix="haxeon-exception-stack-") as directory:
        project = Path(directory)
        (project / "src").mkdir()
        (project / "haxeon.toml").write_text(
            'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\noutputDir = "build"\n\n'
            '[package]\nname = "exception-stack-check"\n'
        )
        (project / "src/Main.hx").write_text('''import haxe.CallStack;
class Main {
  static function fail():Void throw "boom";
  static function main():Int {
    try { fail(); return 2; }
    catch (error:Dynamic) {
      var stack = CallStack.toString(CallStack.exceptionStack());
      Sys.println(stack);
      return stack.indexOf("Main.fail") >= 0 && stack.indexOf("Main.hx line ") >= 0 ? 0 : 1;
    }
  }
}
''')
        bytecode = project / "main.hl"
        subprocess.run([str(ROOT / "scripts/haxeon"), "build", "--compiler-only",
                        "--project", str(project / "haxeon.toml"), "--output", str(bytecode)],
                       check=True, capture_output=True, text=True)
        environment = os.environ.copy()
        environment["LD_LIBRARY_PATH"] = os.pathsep.join(
            [str(ROOT / "out"), str(HASHLINK_DIR),
             environment.get("LD_LIBRARY_PATH", "")])
        subprocess.run([str(HASHLINK_DIR / "hl"), str(bytecode)],
                       check=True, timeout=5, env=environment, capture_output=True, text=True)
    print("HashLink exception stacks passed")


if __name__ == "__main__":
    main()
