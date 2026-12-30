using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;

/**
 * A warm build after an edit that changes what purity inference finds gives the bytes of a fresh build, with the reuse checks on:
 * a function whose body is not edited keeps what it was found to depend on only while the declarations its walk read are the same
 * (`compiler.semantic.ProgramPurity`), and the answers kept are what inference anew finds. Each edit leaves `Main` alone and changes something its walk asked about elsewhere: a
 * callee's body or its `@:pure`, a field it reads gaining a getter, a method it calls gaining an override, the initializer of a
 * class it constructs. A session of edits then moves answers both ways and back, through a cycle, a string conversion and an
 * abstract operator, which every function that calculates depends on. Another edits an interface's default method, which a class of another module has a
 * copy of.
 */
class PurityWarmEditMain {
	static final boxSource =
		"class Box {
		public var v:Null<Int>;
		public var w:Int = 3;
		public function new() v = 1;
		public function twice():Int return w * 2;
	}";

	static final helperSource =
		"class Helper {
		public static function probe(b:Box):Int return b.w + 1;
		public static function make():Box return new Box();
	}";

	static final mainSource =
		"class Main {
		static function read(b:Box):Int {
			if (b.v != null) {
				Helper.probe(b);
				return b.v + b.twice();
			}
			return 0;
		}

		static function main():Int return read(Helper.make());
	}";

	static function initialSources():Map<String, String>
		return ["Box.hx" => boxSource, "Helper.hx" => helperSource, "Main.hx" => mainSource];

	static final cycleSource =
		"class Cycle {
		public static var log:Array<Int> = [];
		public static function even(n:Int):Bool return n == 0 ? true : odd(n - 1);
		public static function odd(n:Int):Bool return n == 0 ? false : even(n - 1);
		public static function tick():Int return 1;
	}";

	static final shownSource =
		"class Shown {
		public var w:Int = 0;
		public function new() {}
		public function get_w():Int {
			Cycle.log.push(0);
			return 0;
		}
		public function toString():String return \"shown\";
	}";

	static final metersSource =
		"abstract Meters(Int) from Int to Int { @:op(A - B) static function less(a:Meters, b:Meters):Meters return (a:Int) - (b:Int); }";

	static final cycleMainSource =
		"class Main {
		static function read(b:Box):Int {
			if (b.v != null) {
				Cycle.even(3);
				Helper.probe(b);
				var shown = \"\" + new Shown();
				var meters:Meters = 2;
				meters = meters - 1;
				return b.v + shown.byteLength() + meters;
			}
			return 0;
		}

		static function main():Int return read(Helper.make());
	}";

	/** `File` has a copy of the default `read`, whose body the interface's module holds. */
	static final countsSource =
		"class Counts {
		public static var log:Array<Int> = [];
		public static function one():Int return 1;
		public static function two():Int return 2;
	}";

	static final sourceSource =
		"interface Source {
		function size():Int;
		function read():Int return Counts.one();
	}";

	static final betweenSource = "interface Between extends Source {}";

	static final sourceMainSource =
		"class File implements Between {
		public function new() {}
		public function size():Int return 3;
	}
	class Main {
		static function total(file:File):Int return file.read() + file.size();

		static function main():Int return total(new File());
	}";

	static function main():Void {
		var failures:Array<String> = [];
		edit(failures, "a callee's body writes a field", files -> files.set("Helper.hx",
			StringTools.replace(helperSource, "return b.w + 1;", "{ b.v = null; return 0; }")));
		edit(failures, "a callee is declared pure", files -> files.set("Helper.hx",
			StringTools.replace(helperSource, "public static function probe", "@:pure public static function probe")));
		edit(failures, "a field the caller reads gains a getter", files -> files.set("Box.hx",
			StringTools.replace(boxSource, "public var w:Int = 3;",
			"public var w(get, never):Int; function get_w():Int { v = null; return 3; }")));
		edit(failures, "a method the caller calls gains an override", files -> files.set("Helper.hx", helperSource
			+ " class Loud extends Box { public function new() super(); override public function twice():Int { v = null; return 0; } }"));
		edit(failures, "a constructed class's initializer calls out", files -> files.set("Box.hx",
			StringTools.replace(boxSource, "public var w:Int = 3;", "public var w:Int = Sys.time() > 0 ? 3 : 4;")));
		var cycle = initialSources();
		cycle.set("Main.hx", cycleMainSource);
		cycle.set("Cycle.hx", cycleSource);
		cycle.set("Shown.hx", shownSource);
		cycle.set("Meters.hx", metersSource);
		session(failures, cycle, [{
			label: "a cycle's member writes a field",
			change: files -> files.set("Cycle.hx",
				StringTools.replace(cycleSource, "n == 0 ? false : even(n - 1);",
				"{ log.push(n); return n == 0 ? false : even(n - 1); }"))
		},
			{label: "the cycle's member is pure again", change: files -> files.set("Cycle.hx", cycleSource)},
			{
				label: "a cycle's member calls a function with an effect",
				change: files -> files.set("Cycle.hx",
					StringTools.replace(StringTools.replace(cycleSource, "public static function tick():Int return 1;",
					"public static function tick():Int { log.push(1); return 1; }"), "n == 0 ? true : odd(n - 1);",
					"n == 0 ? tick() > 0 : odd(n - 1);"))
			},
			{
				label: "the function the cycle calls loses its effect",
				change: files -> files.set("Cycle.hx",
					StringTools.replace(cycleSource, "n == 0 ? true : odd(n - 1);",
					"n == 0 ? tick() > 0 : odd(n - 1);"))
			},
			{
				label: "a string conversion writes a field",
				change: files -> files.set("Shown.hx",
					StringTools.replace(shownSource, "return \"shown\";", "{ Cycle.log.push(0); return \"shown\"; }"))
			},
			{
				label: "an abstract operator writes a field",
				change: files -> files.set("Meters.hx",
					StringTools.replace(metersSource, "return (a:Int) - (b:Int);",
					"{ Cycle.log.push(0); return (a:Int) - (b:Int); }"))
			},
			{label: "the operator and the conversion are pure again", change: files -> {
				files.set("Shown.hx", shownSource);
				files.set("Meters.hx", metersSource);
			}
		},
			{
				label: "a field another module's callee reads gains a getter",
				change: files -> files.set("Shown.hx",
					StringTools.replace(shownSource, "public var w:Int = 0;", "public var w(get, never):Int;"))
			},
			{
				label: "the field loses it",
				change: files -> files.set("Shown.hx", shownSource)
			},
			{
				label: "a cycle's member goes",
				change: files -> files.set("Cycle.hx",
					StringTools.replace(StringTools.replace(cycleSource,
					"public static function odd(n:Int):Bool return n == 0 ? false : even(n - 1);", ""), "odd(n - 1)",
					"even(n - 2)"))
			},
			{
				label: "the member is back",
				change: files -> files.set("Cycle.hx", cycleSource)
			}]);
		session(failures, [
			"Counts.hx" => countsSource,
			"Source.hx" => sourceSource,
			"Between.hx" => betweenSource,
			"Main.hx" => sourceMainSource
		], [
			{
				label: "an interface's default method calls another function",
				change: files -> files.set("Source.hx",
					StringTools.replace(sourceSource, "return Counts.one();", "return Counts.two();"))
			},
			{
				label: "the default method has an effect",
				change: files -> files.set("Source.hx",
					StringTools.replace(sourceSource, "return Counts.one();",
					"{ Counts.log.push(1); return Counts.one(); }"))
			},
			{label: "the default method is pure again", change: files -> files.set("Source.hx", sourceSource)},
			{
				label: "an interface between redeclares the default",
				change: files -> files.set("Between.hx",
					StringTools.replace(betweenSource, "}", "function read():Int { Counts.log.push(2); return 5; } }"))
			},
			{label: "the interface between has none again", change: files -> files.set("Between.hx", betweenSource)},
			{
				label: "the class declares the default's method",
				change: files -> files.set("Main.hx",
					StringTools.replace(sourceMainSource, "public function size()",
					"public function read():Int { Counts.log.push(3); return 6; } public function size()"))
			},
			{label: "the class has the default again", change: files -> files.set("Main.hx", sourceMainSource)}
		]);
		memo(failures);
		noReturnReentry(failures);
		moduleFunctionBesideStruct(failures);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build after an edit that changes purity equals a fresh one");
	}

	/** A no-return function whose module leaves the program and later returns keeps its no-return fact. */
	static function noReturnReentry(failures:Array<String>):Void {
		var abortSource =
			"class Abort {
		@:noReturn public static function fail(msg:String):Void throw new Exception(msg);
		public static function pick(flag:Bool):Int {
			return switch flag {
				case true: 1;
				case false: fail(\"no\");
			};
		}
	}";
		var mainUsingAbort =
			"class Main {
		static function main():Int return Abort.pick(true);
	}";
		var mainWithoutAbort =
			"class Main {
		static function main():Int return 1;
	}";
		session(failures, ["Abort.hx" => abortSource, "Main.hx" => mainUsingAbort], [
			{
				label: "a module with a no-return function leaves the program",
				change: files -> files.set("Main.hx", mainWithoutAbort)
			},
			{
				label: "the module with a no-return function re-enters the program",
				change: files -> files.set("Main.hx", mainUsingAbort)
			}
		]);
	}

	/** A module function beside its module's own struct has the key of a method of it, but no receiver to answer for. */
	static function moduleFunctionBesideStruct(failures:Array<String>):Void {
		var span =
			"struct Span {
		public var length:Int;
		public function wide():Bool return isWide(length);
	}
	function isWide(size:Int):Bool return size > 2;",
			main =
				"class Main {
		static function main():Int return new Span(3).wide() ? 1 : 0;
	}";
		session(failures, ["Span.hx" => span, "Main.hx" => main], [
			{
				label: "a module function beside a struct changes",
				change: files -> files.set("Span.hx", StringTools.replace(span, "size > 2", "size > 4"))
			}
		]);
	}

	/** Builds the program, applies `change` in the same session and builds again; the warm module must be the fresh one's bytes. */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files, true);
			compiler.compile("Main");
			change(files);
			for (path => text in files)
				compiler.update(path, text);
			var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files,
					false).withClassIdsOf(compiler).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw 'the warm module differs from a fresh one (${warm.length} and ${fresh.length} bytes)';
		} catch (error:Dynamic) {
			failures.push('$label: ${Std.string(error)}');
		}
	}

	/** Builds `files`, then applies each change in turn in the same session; each warm module must be a fresh build's bytes. */
	static function session(failures:Array<String>, files:Map<String, String>,
			changes:Array<{label:String, change:Map<String, String>->Void}>):Void {
		var compiler = newCompiler(files, true);
		try {
			compiler.compile("Main");
		} catch (error:Dynamic) {
			failures.push("the session's first build: " + Std.string(error));
			return;
		}
		for (step in changes) {
			try {
				step.change(files);
				for (path => text in files)
					compiler.update(path, text);
				var warm = compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
					fresh = newCompiler(files,
						false).withClassIdsOf(compiler).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
				if (warm.compare(fresh) != 0)
					throw 'the warm module differs from a fresh one (${warm.length} and ${fresh.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('${step.label}: ${Std.string(error)}');
			}
		}
	}

	static final memoHelperSource =
		"class Helper {
		public static function probe(b:Box):Int return b.w * 2;
		public static function other(b:Box):Int return b.w * 4;
	}";

	static final memoMainSource =
		"class Main {
		static function read(b:Box):Int return Helper.probe(b) * 3;

		static function main():Int return read(new Box()) * Helper.other(new Box());
	}";

	/**
	 * A body edit walks the edited function again and no other: the rest of its module, made again, keeps what each was found to
	 * depend on (the facts their walks read are the same). Where the edit moves the function's answer, its caller in another module
	 * moves with it, both ways; an edit that moves nothing moves no answer.
	 */
	static function memo(failures:Array<String>):Void {
		var files = ["Box.hx" => boxSource, "Helper.hx" => memoHelperSource, "Main.hx" => memoMainSource],
			compiler = newCompiler(files, true);
		function step(label:String, helper:String, pure:Bool):Void {
			try {
				compiler.update("Helper.hx", helper);
				compiler.compile("Main");
				var purity = compiler.state.purity;
				if (purity.walkedNodes != 1)
					throw 'walks ${purity.walkedNodes} functions again, not the edited one alone';
				for (name in ["Helper.probe", "Main.read"])
					if (purity.pure.exists(name) != pure)
						throw '$name is ${pure ? "impure" : "pure"}';
				if (!purity.pure.exists("Helper.other"))
					throw "Helper.other, which the edit does not reach, is impure";
			} catch (error:Dynamic) {
				failures.push('memo, $label: ${Std.string(error)}');
			}
		}
		compiler.compile("Main");
		step("a body edit that keeps the answer", StringTools.replace(memoHelperSource, "b.w * 2", "b.w * 5"), true);
		step("a body edit that makes the callee impure",
			StringTools.replace(memoHelperSource, "return b.w * 2;", "{ b.v = null; return 0; }"), false);
		step("the callee is pure again", memoHelperSource, true);
	}

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({
			checkReuse: check,
			nullSafety: [new NullSafetyRule("", Off)],
			compatHaxe: true
		});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
