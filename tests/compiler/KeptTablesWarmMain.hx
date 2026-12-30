using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import runtime.ValueText;

/**
 * A session of plain builds whose declarations come, go and change one after another. Each build goes on from the last one's tables
 * (`HlLoweredTables`), which then hold what earlier builds had, and must still write a fresh compiler's bytes. None may give a kept
 * function other indices than it was lowered with, which is what starting the tables afresh does.
 */
class KeptTablesWarmMain {
	static final BASE =
		"class Base { public var first = 1; public function new() {} public function speak():Int return first; }";
	static final CHILD =
		"class Child extends Base { public var second = 2; public function new() super(); override public function speak():Int return second; }";
	static final KIND = "enum Kind { None; Some(value:Int); Other; }";
	static final LIB =
		"class Lib { public static var count = 3; public static function kept(x:Int):Int return x + count; "
		+ "public static function kind(x:Int):Kind return x > 0 ? Some(x) : None; }";
	static final MAIN =
		"class Main { static function all():Int { var base:Base = new Child(); return Lib.kept(base.speak()) + size(Lib.kind(2)); } "
		+ "static function size(kind:Kind):Int return switch kind { case None: 0; case Some(v): v; case Other: 1; } "
		+ "static function main():Void println(runtime.ValueText.of(all())); }";

	/** Each step's name and the files it writes; what it leaves out stays as the step before left it, and null removes a file. */
	static function steps():Array<{name:String, files:Map<String, Null<String>>}> {
		var extra =
			"class Extra { static var made = 0; var text:String; public function new(text:String) { this.text = text; made++; } "
			+ "public function length():Int return text.byteLength() + made; }";
		function calls(expression:String):String
			return swap(MAIN, "return Lib.kept", 'return $expression + Lib.kept');
		return [
			{
				name: "a class with a static field",
				files: ["Extra.hx" => extra, "Main.hx" => calls("new Extra('a').length()")]
			},
			{name: "the class gone", files: ["Extra.hx" => null, "Main.hx" => MAIN]},
			{
				name: "a class of that name with other fields",
				files: [
					"Extra.hx" => swap(swap(extra, "var text:String", "var more = 2.5; var text:String"), "made = 0",
						"made = 'none'").split("made++").join("made = text").split("+ made")
						.join("+ made.byteLength() + Math.trunc(more)"),
					"Main.hx" => calls("new Extra('a').length()")
				]
			},
			{
				name: "a field before those of a base",
				files: ["Base.hx" => swap(BASE, "public var first", "public var zeroth = 'z'; public var first")]
			},
			{
				name: "a method before those of a base",
				files: ["Base.hx" => swap(BASE, "public function speak",
					"public function call():Int return 4; public function speak")]
			},
			{
				name: "the class overrides it",
				files: [
					"Child.hx" => swap(CHILD, "override", "override public function call():Int return 5; override"),
					"Main.hx" => calls("new Extra('a').length() + new Child().call()")
				]
			},
			{
				name: "a closure",
				files: ["Lib.hx" => swap(LIB, "return x + count;", "{ var add = () -> x + count; return add(); }")]
			},
			{name: "the closure gone", files: ["Lib.hx" => LIB]},
			{
				name: "a static field of another type",
				files: ["Lib.hx" => swap(swap(LIB, "count = 3", "count = 3.5"), "x + count", "x + Math.trunc(count)")]
			},
			{name: "the static field of its first type", files: ["Lib.hx" => LIB]},
			{name: "a parameter", files: ["Lib.hx" => swap(LIB, "kept(x:Int)", "kept(x:Int, ?more:Int)")]},
			{
				name: "the method gone",
				files: [
					"Lib.hx" => swap(LIB, "public static function kept(x:Int):Int return x + count; ", ""),
					"Main.hx" => swap(MAIN, "Lib.kept(base.speak())", "base.speak()")
				]
			},
			{
				name: "a method of that name with another type",
				files: [
					"Lib.hx" => swap(LIB, "kept(x:Int):Int return x + count",
						"kept(x:Float):Int return Math.trunc(x) + count"),
					"Main.hx" => MAIN
				]
			},
			{
				name: "the last use of an enum constant gone",
				files: ["Lib.hx" => swap(LIB, "Some(x) : None", "Some(x) : Some(0)")]
			},
			{name: "another enum constant", files: ["Lib.hx" => swap(LIB, "Some(x) : None", "Some(x) : Other")]},
			{
				name: "another native",
				files: ["Lib.hx" => swap(LIB, "return x + count", "return x + count + Math.trunc(Math.sqrt(x))")]
			},
			{name: "the native gone", files: ["Lib.hx" => LIB]},
			{
				name: "a structure",
				files: ["Lib.hx" => swap(LIB, "return x + count;",
					"{ var pair = {left: x, right: count}; return sum(pair); } static function sum(pair:{left:Int, right:Int}):Int return pair.left + pair.right;")]
			},
			{name: "the structure gone", files: ["Lib.hx" => LIB]},
			{
				name: "a class moved to another module",
				files: ["Child.hx" => null, "Base.hx" => BASE + " " + CHILD, "Main.hx" => "import Base.Child; " + MAIN]
			},
			{name: "the class back", files: ["Child.hx" => CHILD, "Base.hx" => BASE, "Main.hx" => MAIN]},
			{
				name: "a class before every other",
				files: [
					"Aaa.hx" => "class Aaa { public function new() {} public function one():Int return 1; }",
					"Main.hx" => calls("new Aaa().one()")
				]
			},
			{
				name: "the functions in another order",
				files: ["Lib.hx"
					=> "class Lib { public static function kind(x:Int):Kind return x > 0 ? Some(x) : None; public static function kept(x:Int):Int return x + count; public static var count = 3; }"]
			},
			{
				name: "everything as it was",
				files: ["Aaa.hx" => null, "Extra.hx" => null, "Lib.hx" => LIB, "Main.hx" => MAIN]
			}
		];
	}

	static function main():Void {
		for (checkReuse in [false, true])
			session(checkReuse);
		println("PASS: builds that go on from the last tables write a fresh build's bytes as declarations come, go and change");
	}

	static function session(checkReuse:Bool):Void {
		var files = ["Base.hx" => BASE, "Child.hx" => CHILD, "Kind.hx" => KIND, "Lib.hx" => LIB, "Main.hx" => MAIN],
			compiler = newCompiler(files, checkReuse),
			failures:Array<String> = [];
		compiler.compile("Main");
		for (step in steps()) {
			for (path => text in step.files)
				if (text == null) {
					files.remove(path);
					compiler.remove(path);
				} else {
					files.set(path, text);
					compiler.update(path, text);
				}
			compiler.addSourceRoot("stdlib");
			try {
				var warm = compiler.compile("Main"),
					fresh = newCompiler(files, false).withClassIdsOf(compiler).compile("Main");
				if (warm.artifact.hashLink()
					.hashLinkBytes()
					.toBytes()
					.compare(fresh.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
					failures.push('${step.name}: the warm module differs from a fresh one');
				if (warm.metrics.movedFunctions != 0)
					failures.push('${step.name}: ${warm.metrics.movedFunctions} kept functions have other indices');
			} catch (error:Dynamic)
				failures.push('${step.name}: ${ValueText.of(error)}');
		}
		if (failures.length > 0)
			throw (checkReuse ? "with --check-reuse:\n" : "") + failures.join("\n");
	}

	static function newCompiler(files:Map<String, String>, checkReuse:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: checkReuse});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	static function swap(text:String, from:String, to:String):String {
		if (!text.contains(from))
			throw 'the steps edit "$from", which the program does not contain';
		return text.replace(from, to);
	}
}
