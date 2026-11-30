import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.runtime.CompilerIntrinsics;

/**
 * W1004: writing a struct local bound to a copy, and never reading it afterwards, loses the change. Each case below either
 * must warn (the change cannot reach anything) or must not (the local is read, the value is fresh, or the write reaches
 * shared storage).
 */
class LostStructChangeMain {
	static final declarations = "struct Inner { public var depth:Int; public function new() depth = 0; } "
		+ "struct Style { public var width:Int; public var inner:Inner; public var items:Array<Int>; "
		+ "public function new() { width = 0; inner = new Inner(); items = []; } "
		+ "public function area():Int return width; } "
		+ "class Node { public var style:Style; public var styles:Array<Style>; "
		+ "public function new() { style = new Style(); styles = [new Style()]; } } "
		+ "function take(style:Style):Int return style.width; ";

	static function main():Void {
		// Must warn: the copy is written and never read.
		for (body in [
			"var s = node.style; s.width = 10;",
			"var s = node.styles[0]; s.width = 10;",
			"var s = node.style; s.width += 1;",
			"var s = node.style; s.width++;",
			"var s = node.style; s.inner.depth = 3;",
			"var s = node.style; if (node.styles.length > 0) s.width = 1; else s.width = 2;",
		])
			expect(body, 1);
		// Must not warn.
		for (body in [
			// Read afterwards.
				"var s = node.style; s.width = 10; node.style = s;",
				"var s = node.style; s.width = 10; take(s);",
				"var s = node.style; s.width = 10; node.styles.push(s);",
				"var s = node.style; s.width = 10; if (s.width > 0) return s.width;",
				"var s = node.style; s.width = 10; var f = () -> s.width; f();",
				"var s = node.style; s.width = 10; s.area();",
				// A write through a reference field changes what others reach.
				"var s = node.style; s.items.push(1);",
				// A fresh value is no one else's.
				"var s = new Style(); s.width = 10;",
				// Never written.
				"var s = node.style; var w = s.width;",
				// In place, on the original.
				"node.style.width = 10;",
			])
			expect(body, 0);
		Sys.println("PASS: changes to a struct copy that is never read warn (W1004), and reads, fresh values and shared writes do not");
	}

	static function expect(body:String, count:Int):Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", declarations + 'function run(node:Node):Int { $body return 0; } '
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
