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
        bytecode = Path(directory) / "recursive.hl"
        fixture = subprocess.run([str(ROOT / ".tools/haxe/haxe"), "-cp", "src", "-cp", "lib/portable", "-cp", "tests/tooling",
                                  "--run", "RecursiveVirtualFixture", str(bytecode)], cwd=ROOT, capture_output=True, text=True)
        if fixture.returncode != 0:
            raise SystemExit(f"the fixture exited {fixture.returncode}:\n{fixture.stdout}{fixture.stderr}")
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
