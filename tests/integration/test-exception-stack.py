#!/usr/bin/env python3
"""Verify caught Haxe exceptions and JIT bounds-check failures retain exact HashLink source lines."""

import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
HASHLINK_DIR = Path(subprocess.check_output([str(ROOT / "scripts/hashlink-path.sh")], text=True).strip())

OOB_SOURCE = '''import std.StackTrace;
import runtime.memory.RawPtr;
import runtime.memory.Span;

@:hlNative("std")
private class Blocks {
  public static function alloc_bytes(size:Int):RawPtr<Int32>
    return cast null;
}

class Main {
  static function fail():Void throw "boom";

  static function readIntTwoLines(a:Array<Int>, which:Int, idx:Int):Int {
    var acc = 0;
    if (which == 0) {
      acc += a[idx]; // LINE_INT_READ_1
    } else {
      acc += a[idx]; // LINE_INT_READ_2
    }
    return acc;
  }

  static function readFloatNeg(a:Array<Float>, idx:Int):Float {
    var x = a[idx]; // LINE_FLOAT_READ
    return x + 1.0;
  }

  static function readWriteRef(a:Array<String>, doWrite:Bool, idx:Int):String {
    if (doWrite) {
      a[idx] = "bad"; // LINE_REF_WRITE
      return "ok";
    }
    var s = a[idx]; // LINE_REF_READ
    return s;
  }

  static function writeIntOob(a:Array<Int>, idx:Int, val:Int):Int {
    a[idx] = val; // LINE_INT_WRITE
    return val;
  }

  static function writeFloatOob(a:Array<Float>, idx:Int, val:Float):Float {
    a[idx] = val; // LINE_FLOAT_WRITE
    return val;
  }

  static function readSpanOob(s:Span<Int32>, which:Int, idx:Int):Int {
    if (which == 0) {
      var v = s.get(idx); // LINE_SPAN_READ_1
      return v + 1;
    }
    var v2 = s.get(idx); // LINE_SPAN_READ_2
    return v2 + 2;
  }

  static function spillHelper(x:Int):Int return x + 1;

  static function spilledIndexRead(a:Array<Int>, idx:Int):Int {
    var x0 = spillHelper(idx);
    var x1 = spillHelper(x0);
    var x2 = spillHelper(x1);
    var x3 = spillHelper(x2);
    var x4 = spillHelper(x3);
    var x5 = spillHelper(x4);
    var x6 = spillHelper(x5);
    var x7 = spillHelper(x6);
    var x8 = spillHelper(x7);
    var x9 = spillHelper(x8);
    var v = a[idx]; // LINE_SPILLED_READ
    return v + x0 + x1 + x2 + x3 + x4 + x5 + x6 + x7 + x8 + x9;
  }

  static function topMainFrame(run:() -> Void):String {
    try {
      run();
    } catch (_:Exception) {
      var frames = StackTrace.format(StackTrace.exceptionStack()).trim().split("\\n");
      for (frame in frames)
        if (frame.contains("Main.hx"))
          return frame;
      return frames.join(" | ");
    }
    return "NO_THROW";
  }

  static function main():Int {
    try { fail(); return 2; }
    catch (_:Exception) {
      var stack = StackTrace.format(StackTrace.exceptionStack());
      if (!stack.contains("Main.fail") || !stack.contains("Main.hx line ")) {
        println("FAIL_THROW => " + stack);
        return 1;
      }
    }
    var ints = [10, 20];
    var floats = [1.5, 2.5];
    var strs = ["a", "b"];
    var block = Blocks.alloc_bytes(16);
    var span = unsafe { new Span(block, 2, block.castTo()); };
    var cases:Array<{name:String, fn:() -> Void}> = [
      {name: "INT_READ_1", fn: () -> { readIntTwoLines(ints, 0, 5); }},
      {name: "INT_READ_2", fn: () -> { readIntTwoLines(ints, 1, 5); }},
      {name: "FLOAT_READ", fn: () -> { readFloatNeg(floats, -1); }},
      {name: "REF_WRITE", fn: () -> { readWriteRef(strs, true, 9); }},
      {name: "REF_READ", fn: () -> { readWriteRef(strs, false, -2); }},
      {name: "INT_WRITE", fn: () -> { writeIntOob(ints, 7, 99); }},
      {name: "FLOAT_WRITE", fn: () -> { writeFloatOob(floats, -1, 3.0); }},
      {name: "SPAN_READ_1", fn: () -> { readSpanOob(span, 0, 5); }},
      {name: "SPAN_READ_2", fn: () -> { readSpanOob(span, 1, -1); }},
      {name: "SPILLED_READ", fn: () -> { spilledIndexRead(ints, 4); }},
    ];
    for (c in cases)
      println(c.name + " => " + topMainFrame(c.fn));
    return 0;
  }
}
'''


def main():
    expected_lines = {}
    for lineno, line in enumerate(OOB_SOURCE.splitlines(), 1):
        for tag in (
            "INT_READ_1", "INT_READ_2", "FLOAT_READ", "REF_WRITE", "REF_READ",
            "INT_WRITE", "FLOAT_WRITE", "SPAN_READ_1", "SPAN_READ_2", "SPILLED_READ",
        ):
            if f"LINE_{tag}" in line:
                expected_lines[tag] = lineno

    with tempfile.TemporaryDirectory(prefix="haxeon-exception-stack-") as directory:
        project = Path(directory)
        (project / "src").mkdir()
        (project / "haxeon.toml").write_text(
            'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\noutputDir = "build"\n\n'
            '[package]\nname = "exception-stack-check"\n'
        )
        (project / "src/Main.hx").write_text(OOB_SOURCE)
        bytecode = project / "main.hl"
        subprocess.run([str(ROOT / "scripts/haxeon"), "build", "--compiler-only",
                        "--project", str(project / "haxeon.toml"), "--output", str(bytecode)],
                       check=True, capture_output=True, text=True)
        environment = os.environ.copy()
        environment["LD_LIBRARY_PATH"] = os.pathsep.join(
            [str(ROOT / "out"), str(HASHLINK_DIR),
             environment.get("LD_LIBRARY_PATH", "")])
        result = subprocess.run([str(HASHLINK_DIR / "hl"), str(bytecode)],
                                check=True, timeout=10, env=environment, capture_output=True, text=True)
        seen = {}
        for row in result.stdout.strip().splitlines():
            if " => " in row:
                name, frame = row.split(" => ", 1)
                seen[name] = frame
        for tag, lineno in expected_lines.items():
            frame = seen.get(tag, "<missing>")
            needle = f"Main.hx line {lineno}"
            if needle not in frame:
                raise AssertionError(f"OOB stack trace mismatch for {tag}: expected {needle!r} in {frame!r}")
    print("HashLink exception and OOB line-number stacks passed")


if __name__ == "__main__":
    main()
