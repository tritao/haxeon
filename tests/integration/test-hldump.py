#!/usr/bin/env python3
"""The bytecode dumper must terminate on recursive virtual types."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def main():
    preset = os.environ.get("HAXEON_CMAKE_PRESET", "release")
    tool = Path(os.environ.get("HLDUMP", ROOT / "out/cmake" / preset / "hashlink/bin/hldump"))
    with tempfile.TemporaryDirectory(prefix="haxeon-hldump-") as directory:
        project = Path(directory)
        # An interface is a HashLink virtual, and one that names itself is a recursive type.
        (project / "Main.hx").write_text('''interface Node {
  var next:Node;
  function visit(node:Node):Int;
}
class Impl implements Node {
  public var next:Node;
  public function new() {}
  public function visit(node:Node):Int return node == null ? 0 : 42;
}
class Main {
  static function main():Void {
    var node:Node = new Impl();
    Sys.println(node.visit(node));
  }
}
''')
        bytecode = project / "recursive.hl"
        subprocess.run([str(ROOT / "scripts/haxeon"), "-cp", str(project),
                        "-main", "Main", "--hl", str(bytecode)], check=True,
                       capture_output=True, text=True)
        for options in [[], ["--raw"], ["--debug"], ["--hashes"]]:
            command = [str(tool), *options, str(bytecode)]
            first = subprocess.run(command, check=True, capture_output=True, text=True, timeout=10)
            second = subprocess.run(command, check=True, capture_output=True, text=True, timeout=10)
            assert first.stdout == second.stdout, options
            if "--hashes" not in options:
                assert "recursive^" in first.stdout, options
    print("PASS: hldump prints recursive virtual types deterministically")


if __name__ == "__main__":
    main()
