import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.runtime.CompilerIntrinsics;

/**
 * W1004: a write into a struct local's own storage that no later read of the local can see is lost. Each case below either
 * must warn, with the number of such writes, or must not (a read follows on some path, or the write reaches shared storage).
 */
class LostStructChangeMain {
	static final declarations = "struct Inner { public var depth:Int; public function new() depth = 0; } "
		+ "struct Style { public var width:Int; public var inner:Inner; public var items:Array<Int>; "
		+ "public function new() { width = 0; inner = new Inner(); items = []; } "
		+ "public var label(default, set):String = \"\"; function set_label(value:String):String return label = value; "
		+ "public function area():Int return width; } "
		+ "class Node { public var style:Style; public var styles:Array<Style>; "
		+ "public function new() { style = new Style(); styles = [new Style()]; } } "
		+ "function take(style:Style):Int return style.width; ";

	static function main():Void {
		final warns = [
			// A copy written and never read.
			"var s = node.style; s.width = 10;",
			"var s = node.styles[0]; s.width = 10;",
			"var s = node.style; s.width += 1;",
			"var s = node.style; s.width++;",
			"var s = node.style; s.inner.depth = 3;",
			// Written after the last read: handed to the node, then changed.
			"var s = new Style(); s.width = 1; node.style = s; s.width = 2;",
			"var s = new Style(); take(s); s.inner.depth = 4;",
			// A fresh value never read: dead code.
			"var s = new Style(); s.width = 10;",
			// Read on no path after the write.
			"var s = new Style(); if (take(s) > 0) { s.width = 1; return 1; } node.style = s;",
			// Rebound before any read.
			"var s = node.style; s.width = 1; s = node.styles[0]; node.style = s;",
		];
		for (body in warns)
			expect(body, 1);
		expect("var s = new Style(); s.width = 1; node.style = s; s.width = 2; s.inner.depth = 3;", 2);
		// One lost write in each branch.
		expect("var s = node.style; if (node.styles.length > 0) s.width = 1; else s.width = 2;", 2);
		// A property written through its setter is a write like any other.
		expect("var s = node.style; s.label = \"x\";", 1);
		expect("var s = node.style; s.label = \"x\"; node.style = s;", 0);
		// A parameter is the caller's copy.
		expect("widenParameter(node.style);", 1, "function widenParameter(style:Style):Void { style.width = 99; } ");
		final quiet = [
			// Read afterwards.
			"var s = node.style; s.width = 10; node.style = s;",
			"var s = node.style; s.width = 10; take(s);",
			"var s = node.style; s.width = 10; node.styles.push(s);",
			"var s = node.style; s.width = 10; if (s.width > 0) return s.width;",
			"var s = node.style; s.width = 10; s.area();",
			// Read on a later path: after a branch, in the next iteration of a loop, in a catch.
			"var s = new Style(); if (node.styles.length > 0) s.width = 1; node.style = s;",
			"var s = new Style(); for (i in 0...3) { node.styles.push(s); s.width = i; }",
			"var s = new Style(); var i = 0; while (i < 3) { if (i == 2) break; s.width = i; i++; } node.style = s;",
			"var s = new Style(); try { s.width = 1; take(s); throw 1; } catch (e:Dynamic) { node.style = s; }",
			"var s = new Style(); do { s.width++; } while (s.width < 3);",
			// Captured by a lambda, which may read it later.
			"var s = node.style; s.width = 10; var f = () -> s.width; f();",
			// A write through a reference field changes what others reach.
			"var s = node.style; s.items.push(1);",
			// Never written.
			"var s = node.style; var w = s.width;",
			// In place, on the original.
			"node.style.width = 10;",
		];
		for (body in quiet)
			expect(body, 0);
		Sys.println("PASS: writes to a struct local that no later read sees warn (W1004) along every path; reads on any path, captures and shared writes do not");
	}

	static function expect(body:String, count:Int, extra = ""):Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", declarations + extra + 'function run(node:Node):Int { $body return 0; } '
			+ "function main():Int { run(new Node()); return 42; }");
		var warnings = [
			for (diagnostic in compiler.warnings(compiler.compile("Main").moduleNames))
				if (diagnostic.code == "W1004") diagnostic
		];
		if (warnings.length != count)
			throw 'expected $count W1004 warning(s) for `$body`, got ['
				+ [for (warning in warnings) warning.format()].join("; ") + "]";
		for (warning in warnings)
			if (!warning.severity.match(Warning))
				throw 'W1004 is not a warning for `$body`';
	}
}
