/**
 * A nullable comparison is lowered into several jumps (the same box, then both null tests, then the values). The one
 * that leaves at once when both sides are the same box must still run the moves on the edge it takes: once small Ints
 * shared their boxes, that jump was taken, landed past the moves into the next loop, and the loop read a stale index.
 * `ModulePath.declaredPackage` skipping `//` comments hung on a file of two comment lines that way. Compiled by Haxe,
 * not by Haxeon, so it runs that function's own bytecode. A hang is the failure, so a watchdog ends the run.
 */
class JitNullableJumpEdgeMain {
	static function fail(code:Int, message:String):Void {
		Sys.println("FAIL: " + message);
		Sys.exit(code);
	}

	/** Calls `declaredPackage` from `depth` frames down, so each call finds other stale values on the stack. */
	static function nested(depth:Int, text:String):String
		return depth == 0 ? compiler.modules.ModulePath.declaredPackage(text) : nested(depth - 1, text);

	static function main():Void {
		var done = new sys.thread.Lock();
		sys.thread.Thread.create(() -> {
			if (!done.wait(30))
				fail(9, "declaredPackage did not return: a jump skipped the moves on its edge");
		});
		var cases = [
			{text: "//\n//\n", expected: ""},
			{text: "// a\n// b\n", expected: ""},
			{text: "// one\n// two\npackage a.b;\n", expected: "a.b"},
			{text: "/* x */\n// y\n//\npackage c;", expected: "c"}
		];
		for (round in 0...400)
			for (entry in cases) {
				var answer = nested(round % 17, entry.text);
				if (answer != entry.expected)
					fail(1, 'declaredPackage(${haxe.Json.stringify(entry.text)}) answered "$answer"');
			}
		done.release();
		Sys.println("PASS: a nullable comparison's jumps take the moves on their edges");
	}
}
