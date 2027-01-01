import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.IrBody;
import std.Exception;

/**
 * A specialization of a generic function, or of a generic class's method, is null-checked as its declaring module states
 * (ADR 0041), whichever module specializes it: a strict one keeps its non-null declarations and is not marked
 * `IrBody.UNCHECKED`; an `@:nullSafety(Off)` one is marked, and declares nothing non-null.
 */
class GenericNullSafetyBoundaryMain {
	/** `constrained`, `iterated` and `bounded` are typed again for their arguments; the other generics are elaborated. */
	static final SOURCES = [
		"lib/Node.hx" => "package lib; class Node { public function new() {} }",
		"lib/Sized.hx" => "package lib; interface Sized { function size():Int; }",
		"lib/One.hx"
			=> "package lib; class One implements Sized { public function new() {} public function size():Int return 1; }",
		"lib/Strict.hx" => "package lib; "
			+ "class Box<T> { public function new() {} "
			+ "public function method(v:T, n:Node):Node return n; "
			+ "public static function statically<U>(v:U, n:Node):Node return n; "
			+ "public function generic<U>(v:U, n:Node):Node return n; } "
			+ "function free<T>(v:T, n:Node):Node return n; "
			+ "function constrained<T:Sized>(v:T, n:Node):Node return n; "
			+ "function iterated<T>(v:Iterable<T>, n:Node):Node return n;",
		"lib/Legacy.hx" => "package lib; "
			+ "@:nullSafety(Off) class Legacy<T> { public function new() {} "
			+ "public function method(v:T, n:Node):Node return n; "
			+ "public static function statically<U>(v:U, n:Node):Node return n; "
			+ "public function generic<U>(v:U, n:Node):Node return n; } "
			+ "class Partly<T> { public function new() {} "
			+ "@:nullSafety(Off) public function method(v:T, n:Node):Node return n; } "
			+ "@:nullSafety(Off) function unmarked<T>(v:T, n:Node):Node return n; "
			+ "@:nullSafety(Off) function bounded<T:Sized>(v:T, n:Node):Node return n;",
		"Main.hx" => "import lib.Node; import lib.One; import lib.Strict; import lib.Legacy; "
			+ "function main():Int { final n = new Node(), box = new Box<Int>(), legacy = new Legacy<Int>(); "
			+ "box.method(1, n); Box.statically(1, n); box.generic(1, n); Strict.free(1, n); "
			+ "legacy.method(1, n); Legacy.statically(1, n); legacy.generic(1, n); new Partly<Int>().method(1, n); "
			+ "Legacy.unmarked(1, n); Strict.constrained(new One(), n); Strict.iterated([1], n); "
			+ "Legacy.bounded(new One(), n); return 0; }"
	];

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);

	static function main():Void {
		var compiler = new Compiler("stdlib");
		// Every specialization stays a function of its own, to be read.
		compiler.options = new CompileOptions({keepIr: true, inlining: false});
		for (path => text in SOURCES)
			compiler.update(path, text);
		var strict = 0, off = 0;
		for (fn in compiler.compile("Main").ir.functions) {
			var name = fn.name;
			// Both the specializations (`$generic:`) and the methods one shared body of a class serves.
			if (!name.contains("lib.") || name.endsWith(".new") || name.contains(".size"))
				continue;
			var unchecked = (fn.nonNullMask & IrBody.UNCHECKED) != 0,
				declared = (fn.nonNullMask & (IrBody.NON_NULL_RETURN | IrBody.NON_NULL_ARGUMENTS)) != 0;
			if (name.contains("Legacy") || name.contains("Partly") || name.contains("unmarked")
				|| name.contains("bounded")) {
				expect(unchecked && !declared,
					'$name is unchecked and declares nothing non-null, got ${fn.nonNullMask}');
				off++;
			} else {
				expect(!unchecked && (fn.nonNullMask & IrBody.NON_NULL_RETURN) != 0,
					'$name is strict and declares its result non-null, got ${fn.nonNullMask}');
				strict++;
			}
		}
		expect(strict == 6 && off == 6, 'expected 6 strict and 6 unchecked specializations, got $strict and $off');
		println("PASS: a specialization is null-checked as its declaring module states");
	}
}
