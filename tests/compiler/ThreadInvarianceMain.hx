using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import haxe.io.Bytes;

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

	static function main():Void {
		var before = Sys.getEnv("HAXEON_IR_THREADS");
		try {
			check();
		} catch (error:haxe.Exception) {
			Sys.putEnv("HAXEON_IR_THREADS", before ?? "");
			throw error;
		}
		Sys.putEnv("HAXEON_IR_THREADS", before ?? "");
		Sys.println("PASS: builds on one thread and on several give the same bytes");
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

	static function threads(count:Int):Void
		Sys.putEnv("HAXEON_IR_THREADS", Std.string(count));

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

	/**
	 * Units whose functions store and read fields, may pass null, and call through an interface: what the phases read on threads
	 * (`IrNonNullFields`, `IrEdges`). Each also starts a chain of calls through `CALL_DEPTH` units, so that every wave of the inliner is
	 * wide enough for threads. `step` is in a recursive function's body, a field store and the end of the chains.
	 */
	static function sources(step:Int):Map<String, String> {
		var files = ["Shape.hx" => "interface Shape { function area(n:Int):Int; }"], calls = new StringBuf();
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
	public function area(n:Int):Int return n > 0 ? area(n - 1) + $step : size + label.length;
	public static function read(unit:Unit$unit, n:Int):Int return n > 0 ? read(unit, n - 1) : unit.label.length + (unit.note == null ? 0 : 1);
	public static function other(n:Int):Int return n > 0 ? other(n - 1) : Unit$next.read(new Unit$next(n), $step);
$chain
}');
			calls.add('\t\tshapes.push(new Unit$unit($unit)); total += Unit$unit.other(2) + Unit$unit.level0(total);\n');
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
