using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import driver.NamedMains;
import runtime.ValueText;
import std.bytes.Bytes;
import std.process.Environment;

/**
 * A build gives the same bytes on one thread as on several (`HAXEON_IR_THREADS`, docs/design/PARALLEL_FRONTEND.md), one-shot, in a
 * session, and in a session after an edit that touches enough modules for the phases to use threads again. The program has more
 * functions than every threshold below which a phase stays on one thread (`IrFunctionStages.PARALLEL_MIN_FUNCTIONS`).
 */
class ThreadInvarianceMain {
	static inline final UNITS = 100;
	static inline final RUNS = 3;

	/** How deep the calls between units go: the inliner takes one wave for each level (`IrInliner.wavesByDepth`). */
	static inline final CALL_DEPTH = 12;

	/** Enough for each round of specializations to be typed on threads (`OwnerBatch.LEAST`). */
	static inline final FAILING_UNITS = 30;

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_IR_THREADS"]);
		try {
			check();
			checkFailure();
		} catch (error:Exception) {
			restore();
			throw error;
		}
		restore();
		println("PASS: builds on one thread and on several give the same bytes");
	}

	static function check():Void {
		var first = sources(1), edited = sources(2);
		for (session in [false, true]) {
			var what = session ? "session" : "one-shot";
			threads(1);
			var cold = bytes(newCompiler(first, session), session),
				coldEdited = bytes(newCompiler(edited, session), session);
			if (cold.compare(coldEdited) == 0)
				throw 'the edit changes nothing ($what)';
			for (count in [2, 4, 8])
				for (_ in 0...RUNS) {
					threads(count);
					var compiler = newCompiler(first, session);
					same(bytes(compiler, session), cold, '$what build on $count threads');
					if (session) {
						for (path => text in edited)
							compiler.update(path, text);
						same(bytes(compiler, session), coldEdited, 'edited session on $count threads');
					}
				}
		}
	}

	/** A specialization that fails to type gives the error one thread meets first, whichever a thread typed first. */
	static function checkFailure():Void {
		var files = failingSources();
		threads(1);
		var expected = failure(files);
		if (!expected.contains("Grow0"))
			throw 'the program fails for another reason: $expected';
		for (count in [4, 8]) {
			threads(count);
			var actual = failure(files);
			if (actual != expected)
				throw 'on $count threads the program fails with "$actual", on one with "$expected"';
		}
	}

	static function failure(files:Map<String, String>):String {
		try
			bytes(newCompiler(files, false), false)
		catch (error:compiler.core.Diagnostic.CompileError)
			return error.formatAll();
		throw "a program that does not type compiled";
	}

	static function threads(count:Int):Void
		Environment.setVariable("HAXEON_IR_THREADS", ValueText.of(count));

	static function same(actual:Bytes, expected:Bytes, what:String):Void
		if (actual.compare(expected) != 0)
			throw 'a $what differs from a build on one thread (${actual.length} and ${expected.length} bytes)';

	static function bytes(compiler:Compiler, session:Bool):Bytes
		return compiler.compile("Main", null, session).artifact.hashLink().hashLinkBytes().toBytes();

	static function newCompiler(files:Map<String, String>, session:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({keepSession: session});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	/** Classes that each instantiate themselves without end, which only typing one specialization after another finds. */
	static function failingSources():Map<String, String> {
		var files:Map<String, String> = [], calls = new std.text.StringBuilder();
		for (unit in 0...FAILING_UNITS) {
			files.set('Grow$unit.hx',
				'class Grow$unit<T> {
	final items:Array<T> = [];
	public function new() {}
	public function grow(more:Bool):Int { if (more) new Grow$unit<Triple<T, T, T>>().grow(false); return items.length; }
}');
			files.set('Cell$unit.hx', 'struct Cell$unit { public var a:Int; }');
			calls.append('\t\ttotal += new Grow$unit<Cell$unit>().grow(true);\n');
		}
		files.set("Triple.hx", "struct Triple<A, B, C> { public var a:A; public var b:B; public var c:C; }");
		files.set("Main.hx",
			'class Main { static function main():Int {\n\t\tvar total = 0;\n${calls.toString()}\t\treturn total;\n} }');
		return files;
	}

	/**
	 * Units whose functions store and read fields, may pass null, and call through an interface: what the phases read on threads
	 * (`IrNonNullFields`, `IrEdges`). Each also starts a chain of calls through `CALL_DEPTH` units, so that every wave of the inliner is
	 * wide enough for threads. `step` is in a recursive function's body, a field store and the end of the chains. Each has a
	 * struct, whose `Holder` is a specialization of its own that makes closures, structures and another owner (`OwnerBatch`).
	 */
	static function sources(step:Int):Map<String, String> {
		var files = [
			"Shape.hx" => "interface Shape { function area(n:Int):Int; }",
			"Holder.hx"
				=> "class Holder<T> {
	final items:Array<T> = [];
	final byName:Map<String, T> = [];
	public function new() {}
	public function put(name:String, item:T):Pair<T> {
		items.push(item);
		byName.set(name, item);
		return new Pair(item, items[0]);
	}
	public function count(offset:Int):Int {
		var named = items.map(item -> {item: item, at: offset});
		return named.length + [for (name in byName.keys()) name.byteLength() + offset].length;
	}
}",
			"Pair.hx"
				=> "class Pair<T> {
	public final left:T;
	public final right:T;
	public function new(left:T, right:T) { this.left = left; this.right = right; }
	public function swap():Pair<T> return new Pair(right, left);
}"
		],
			calls = new std.text.StringBuilder();
		for (unit in 0...UNITS) {
			var next = (unit + 1) % UNITS,
				chain = [for (level in 0...CALL_DEPTH) '	public static function level$level(n:Int):Int return '
					+ (level + 1 < CALL_DEPTH
					? 'Unit$next.level${level + 1}(n + $unit) ^ $level;' : 'n * $step + $unit;')].join("\n");
			files.set('Unit$unit.hx',
				'class Unit$unit implements Shape {
	public var label:String;
	public var note:Null<String>;
	public var size:Int;
	public function new(size:Int) { label = "u$unit"; this.size = size; ${unit % 3 == step ? 'note = "n$unit";' : ""} }
	public function area(n:Int):Int return n > 0 ? area(n - 1) + $step : size + label.byteLength();
	public static function read(unit:Unit$unit, n:Int):Int return n > 0 ? read(unit, n - 1) : unit.label.byteLength() + (unit.note == null ? 0 : 1);
	public static function other(n:Int):Int return n > 0 ? other(n - 1) : Unit$next.read(new Unit$next(n), $step);
$chain
}');
			files.set('Cell$unit.hx', 'struct Cell$unit { public var a:Int; public var b$unit:Int; }');
			calls.append('\t\tvar held$unit = new Holder<Cell$unit>(); total += held$unit.put("c", new Cell$unit($unit, 1)).swap().left.a + held$unit.count($step);\n');
			calls.append('\t\tshapes.push(new Unit$unit($unit)); total += Unit$unit.other(2) + Unit$unit.level0(total);\n');
		}
		files.set("Main.hx",
			'class Main {
	static function main():Int {
		var shapes:Array<Shape> = [], total = 0;
${calls.toString()}		for (shape in shapes)
			total += shape.area(3);
		return total;
	}
}');
		return files;
	}
}
