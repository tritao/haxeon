import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;

/**
 * A loop body runs again after itself, so a fact proved before the loop only holds inside it, and after it, when
 * nothing in the body can undo it.
 */
class LoopFlowMain {
	// Facts are observed through nullable references: reading `.n` needs the null check to still hold. (A nullable Int
	// would read as 0 without one, as in Haxe.)
	static final prelude =
		"class Box { public final n:Int; public function new(n:Int) this.n = n; } class Holder { public var value:Null<Box> = new Box(5); public function new() {} } function reset(h:Holder):Void { h.value = null; } function drop(h:Holder):Int { h.value = null; return 1; } class Sink { public static var kept:Null<Map<String, Box>>; } class Pair { public var value:Null<Box> = new Box(5); public var count:Int = 0; public function new() {} } class Outer { public var inner:Holder = new Holder(); public function new() {} } class Watched { public var value:Null<Box> = new Box(5); public var other(default, set):Int = 0; public function new() {} function set_other(v:Int):Int { value = null; return other = v; } } function keep(m:Map<String, Box>):Void { Sink.kept = m; } ";

	static function main():Void {
		expectCompiles("a read-only loop keeps a field fact",
			"var h = new Holder(); var total = 0; if (h.value != null) { for (i in 0...3) { total += h.value.n; } var z:Int = h.value.n; return z + total; } return 0;");
		expectCompiles("assigning an unrelated local keeps it too",
			"var h = new Holder(); var i = 0; if (h.value != null) { while (i < 2) { var z:Int = h.value.n; i++; } } return 0;");
		expectError("an impure call later in the body clears the fact for the next iteration",
			"var h = new Holder(); var i = 0; if (h.value != null) { while (i < 2) { var z:Int = h.value.n; reset(h); i++; } } return 0;");
		expectError("and after the loop",
			"var h = new Holder(); var i = 0; if (h.value != null) { while (i < 2) { reset(h); i++; } var z:Int = h.value.n; } return 0;");
		expectError("in a for loop",
			"var h = new Holder(); if (h.value != null) { for (i in 0...2) { var z:Int = h.value.n; reset(h); } } return 0;");
		expectError("in a do-while loop",
			"var h = new Holder(); var i = 0; if (h.value != null) { do { var z:Int = h.value.n; reset(h); i++; } while (i < 2); } return 0;");
		expectError("in a comprehension",
			"var h = new Holder(); if (h.value != null) { var xs = [for (i in 0...2) h.value.n + drop(h)]; } return 0;");

		expectError("a local narrowed before the loop and cleared in it",
			"var x:Null<Box> = new Box(1); var i = 0; if (x != null) { while (i < 2) { var z:Int = x.n; x = null; i++; } } return 0;");
		expectError("a local cleared in the loop is not narrowed after it",
			"var x:Null<Box> = new Box(1); var i = 0; if (x != null) { while (i < 2) { x = null; i++; } var z:Int = x.n; } return 0;");
		expectCompiles("a local only read in the loop stays narrowed",
			"var x:Null<Box> = new Box(1); var i = 0; if (x != null) { while (i < 2) { var z:Int = x.n; i++; } var w:Int = x.n; } return 0;");

		expectCompiles("filling a private map in a loop is not a change to anything else",
			"var h = new Holder(); var m:Map<String, Box> = new Map(); if (h.value != null) { for (k in [\"a\", \"b\"]) { m.set(k, new Box(1)); } var z:Int = h.value.n; } return 0;");
		expectCompiles("nor is reading its entries with the loop's own variable",
			"var h = new Holder(); var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); if (h.value != null) { for (k in [\"a\"]) { var v = m.get(k); m[k] = new Box(2); var z:Int = h.value.n; } } return 0;");
		expectError("a real effect next to the private map operation still clears the fact",
			"var h = new Holder(); var m:Map<String, Box> = new Map(); if (h.value != null) { for (k in [\"a\"]) { m.set(k, new Box(1)); reset(h); } var z:Int = h.value.n; } return 0;");
		expectError("a map a callee could reach is not private, so filling it counts",
			"var h = new Holder(); var m:Map<String, Box> = new Map(); keep(m); if (h.value != null) { for (k in [\"a\"]) { m.set(k, new Box(1)); } var z:Int = h.value.n; } return 0;");
		expectCompiles("a same-named variable declared inside the loop does not disturb the narrowed one",
			"var x:Null<Box> = new Box(1); if (x != null) { for (i in 0...2) { var x = 5; x = 6; } var z:Int = x.n; } return 0;");
		expectCompiles("keys of a private map keep their entries across calls",
			"var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); var h = new Holder(); for (k in m.keys()) { reset(h); var v:Int = m.get(k).n; } return 0;");
		expectCompiles("removing only the visited key leaves the rest",
			"var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); for (k in m.keys()) { var v:Int = m.get(k).n; m.remove(k); } return 0;");
		expectError("removing another key may take out one still to be visited",
			"var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); for (k in m.keys()) { m.remove(\"b\"); var v:Int = m.get(k).n; } return 0;");
		expectError("clearing the map may too",
			"var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); for (k in m.keys()) { m.clear(); var v:Int = m.get(k).n; } return 0;");
		expectError("an entry proved before a loop that removes it",
			"var m:Map<String, Box> = new Map(); m.set(\"a\", new Box(1)); var i = 0; if (m.exists(\"a\")) { while (i < 2) { var v:Int = m.get(\"a\").n; m.remove(\"a\"); i++; } } return 0;");
		expectCompiles("an array element store keeps a field fact, in and after the loop",
			"var h = new Holder(); var out = [0, 0]; if (h.value != null) { for (i in 0...2) { out[i] = h.value.n; } var z:Int = h.value.n; } return 0;");
		expectCompiles("so does a store to a differently named field",
			"var p = new Pair(); if (p.value != null) { for (i in 0...2) { var z:Int = p.value.n; p.count = i; } var w:Int = p.value.n; } return 0;");
		expectError("storing null to the narrowed field clears it for the next iteration",
			"var h = new Holder(); if (h.value != null) { for (i in 0...2) { var z:Int = h.value.n; h.value = null; } } return 0;");
		expectError("and after the loop",
			"var h = new Holder(); if (h.value != null) { for (i in 0...2) { h.value = null; } var z:Int = h.value.n; } return 0;");
		expectError("even through another name for the same object",
			"var h = new Holder(); var g = h; if (h.value != null) { for (i in 0...2) { var z:Int = h.value.n; g.value = null; } } return 0;");
		expectError("a store to a field with a setter runs code, so it counts as a call",
			"var w = new Watched(); if (w.value != null) { for (i in 0...2) { var z:Int = w.value.n; w.other = i; } } return 0;");
		expectCompiles("incrementing another field keeps it",
			"var p = new Pair(); if (p.value != null) { for (i in 0...2) { var z:Int = p.value.n; p.count++; } } return 0;");
		expectError("replacing an object on the path clears facts read through it",
			"var o = new Outer(); var other = new Holder(); other.value = null; if (o.inner.value != null) { for (i in 0...2) { var z:Int = o.inner.value.n; o.inner = other; } } return 0;");
		var cursor =
			"class Cursor { var h:Holder; public function new(h:Holder) this.h = h; public function hasNext():Bool { h.value = null; return false; } public function next():Int return 0; } ";
		expectError("implicit hasNext/next calls clear field facts",
			"var h = new Holder(); var cursor = new Cursor(h); if (h.value != null) { for (x in cursor) {} var z:Int = h.value.n; return z; } return 0;",
			cursor);
		expectError("implicit iterator calls clear field facts",
			"var h = new Holder(); var cursor = {iterator: function() { h.value = null; return new Cursor(h); }}; if (h.value != null) { for (x in cursor) {} var z:Int = h.value.n; return z; } return 0;",
			cursor);
		expectError("structural comprehensions clear field facts",
			"var h = new Holder(); var cursor = new Cursor(h); if (h.value != null) { var xs = [for (x in cursor) h.value.n + 1]; } return 0;",
			cursor);
		expectError("implicit callable fields clear captured local facts",
			"var value:Null<Box> = new Box(1); var cursor = {hasNext: function() { value = null; return false; }, next: function() return 0}; if (value != null) { for (x in cursor) {} var z:Int = value.n; return z; } return 0;");
		Sys.println("PASS: loops and flow facts");
	}

	static function wrap(body:String):String
		return prelude + "function main():Int { " + body + " }";

	static function expectCompiles(label:String, body:String):Void {
		try {
			Frontend.compile(wrap(body));
		} catch (error:CompileError) {
			throw '$label failed to compile: ${error.diagnostic.format()}';
		}
	}

	static function expectError(label:String, body:String, extra:String = ""):Void {
		try {
			Frontend.compile(extra + wrap(body));
		} catch (_:CompileError) {
			return;
		}
		throw '$label unexpectedly compiled';
	}
}
