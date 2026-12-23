import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * In a command-line build (no semantic index), a caller of an instance method is regenerated when that method's
 * signature changes, however the receiver is held: a local, a field, a parameter, a local inside a lambda. Before
 * typing, `gate.worst()` only names the local `gate`, so the dependency on `Gate.worst` has to come from what
 * typing resolved the call to; otherwise the caller keeps the code it was lowered to for the old signature, and
 * the build fails IR verification when the method merely gains an optional parameter.
 */
class MethodCallInvalidationMain {
	static function check(label:String, main:String, callerName:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Gate.hx", "class Gate { public function new() {} public function worst():Float return 1.0; }");
		compiler.update("Main.hx", main);
		compiler.compile("Main", null, false);
		// The method gains an optional parameter: every caller still type-checks, but must be lowered again.
		compiler.update("Gate.hx",
			"class Gate { public function new() {} public function worst(scale:Float = 1.0):Float return 1.0 * scale; }");
		var changed = compiler.compile("Main", null, false);
		// A function typed again to the IR it already had keeps it, so only the function holding the call is regenerated: for a
		// lambda, the lambda (named after the function it is written in), not that function.
		for (name in changed.regenerated)
			if (StringTools.startsWith(name, callerName))
				return;
		throw '$label: $callerName was not regenerated when Gate.worst gained a parameter: ${changed.regenerated}';
	}

	static function checkMemberReads():Void {
		var compiler = new Compiler("stdlib");
		function box(extra:String, value:String, answer:String):Void
			compiler.update("Box.hx", "class Box { public function new() {} public var value:" + value
				+ "; public function answer():" + answer + "; " + extra + " }");
		box("", "Int = 21", "Int return 21");
		compiler.update("Reads.hx", "function read(box:Box):Int return box.value;");
		compiler.update("Calls.hx", "function call(box:Box):Int return box.answer();");
		compiler.update("Main.hx", "function main():Int return Reads.read(new Box()) + Calls.call(new Box());");
		compiler.compile("Main", null, false);
		for (extra in ["public var unused:Int = 0;", "public function unused():Int return 0;"]) {
			box(extra, "Int = 21", "Int return 21");
			var edit = compiler.compile("Main", null, false);
			for (name in ["Main.main", "Reads.read", "Calls.call"])
				if (edit.retyped.contains(name))
					throw 'unrelated member edit retyped $name: ${edit.retyped}';
		}
		for (field in [true, false]) {
			box("", field ? 'String = "x"' : "Int = 21", field ? "Int return 21" : 'String return "x"');
			try {
				compiler.compile("Main", null, false);
				throw "a member changed type without rechecking its caller";
			} catch (error:CompileError) {
				if (error.diagnostic.code != "E1003")
					throw error;
			}
		}
	}

	static function checkGenericFields():Void {
		var compiler = new Compiler("stdlib");
		function holder(field:String):Void
			compiler.update("Holder.hx", "class Holder<T> { public var value:T; public var " + field
				+ "; public function new(v:T) { value = v; } public function map<U>(f:T->U):Holder<U> return new Holder(f(value)); }");
		holder("first:Int = 0");
		compiler.update("Main.hx", "function main():Int return new Holder(21).map(v -> v * 2).value;");
		compiler.compile("Main", null, false);
		holder("other:Int = 0");
		var rename = compiler.compile("Main", null, false);
		if (rename.retyped.contains("Main.main"))
			throw 'unrelated generic field rename retyped main: ${rename.retyped}';
		holder("other:Null<T>");
		if (!compiler.compile("Main", null, false).retyped.contains("Main.main"))
			throw "generic parameter usage changed without rechecking main";
	}

	/** A method added to a generic class, changed or removed leaves the class's users as they are until it can decide its layout. */
	static function checkGenericMethods():Void {
		for (generic in ["", "@:generic "]) {
			var compiler = new Compiler("stdlib"),
				main = "function main():Int return new Holder(21).map(v -> v * 2).value;";
			function holder(extra:String):String
				return "import Opt; " + generic
					+ "class Holder<T> { public var value:T; public function new(v:T) { value = v; } "
					+ "public function map<U>(f:T->U):Holder<U> return new Holder(f(value)); " + extra + " }";
			var types = "enum Opt<T> { None; Some(v:T); } typedef Pair<T> = {left:T, right:T};";
			compiler.update("Opt.hx", types);
			compiler.update("Main.hx", main);
			function edit(label:String, extra:String, retypes:Bool):Void {
				compiler.update("Holder.hx", holder(extra));
				var warm = compiler.compile("Main", null, false),
					found = warm.retyped.contains("Main.main");
				if (found != retypes)
					throw '$generic$label ${found ? "retyped" : "did not retype"} main: ${warm.retyped}';
				var fresh = new Compiler("stdlib");
				fresh.update("Opt.hx", types);
				fresh.update("Holder.hx", holder(extra));
				fresh.update("Main.hx", main);
				if (warm.artifact.hashLink().hashLinkBytes().flatten()
					.compare(fresh.compile("Main", null, false).artifact.hashLink().hashLinkBytes().flatten()) != 0)
					throw '$generic$label: the warm module differs from a fresh one';
			}
			var start = "public function same(other:T):T return other;";
			edit("the first build", "", true);
			edit("a method", "public function count():Int return 3;", false);
			edit("its result changed", "public function count():Float return 3.5;", false);
			edit("one that takes and gives the parameter", start, false);
			edit("its body changed", "public function same(other:T):T return value;", false);
			edit("it holds the parameter in an enum",
				"public function same(other:T):T { var kept:Opt<T> = Some(other); return other; }", true);
			edit("the enum gone", start, true);
			edit("a method with a generic enum", start + " public function opt():Opt<T> return Some(value);", true);
			edit("it gives a structure", start + " public function opt():Pair<T> return {left: value, right: value};",
				true);
			edit("it gives a map", start + " public function opt():Map<String, T> return [\"a\" => value];", true);
			edit("an inferred structure", start + " public function opt() return {left: value};", true);
			edit("they are gone", "", true);
		}
	}

	/**
	 * A unit that keeps an instance in a variable copies it if it is a value (`ValueCopy`), so it reads whether the class is one;
	 * what the members are it reads of a value alone.
	 */
	static function checkHeldInstances():Void {
		var compiler = new Compiler("stdlib"),
			main = "class Main { static function keep(p:Pair):Int { var held = p; return held.a; }"
				+ " static function main():Int return keep(new Pair(2)); }";
		compiler.update("Main.hx", main);
		function edit(label:String, kind:String, extra:String, retypes:Bool):Void {
			var pair = kind + " Pair { public final a:Int; " + extra + " public function new(a:Int) { this.a = a; } }";
			compiler.update("Pair.hx", pair);
			var warm = compiler.compile("Main", null, false),
				found = warm.retyped.contains("Main.keep");
			if (found != retypes)
				throw '$label ${found ? "retyped" : "did not retype"} the unit that holds the instance: ${warm.retyped}';
			var fresh = new Compiler("stdlib");
			fresh.update("Pair.hx", pair);
			fresh.update("Main.hx", main);
			if (warm.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.compile("Main", null, false).artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw '$label: the warm module differs from a fresh one';
		}
		edit("the first build", "class", "", true);
		edit("a method of a class", "class", "public function two():Int return 2;", false);
		edit("a field of a class", "class", "public var b:Int = 1;", false);
		edit("a class made a struct", "struct", "public final b:Int = 1;", true);
		edit("a field of a struct", "struct", "public final b:Int = 1; public final c:Int = 2;", true);
		edit("a struct made a class", "class", "", true);
	}

	/** What names a class, or one member of it, is typed again for that alone, not for another member the class gains. */
	static function checkNarrowUses():Void {
		var uses = [
			{label: "a type test", body: "static function use(v:Dynamic):Int return v is Pair ? 1 : 0;"},
			{
				label: "an identity test",
				body: "static function use(v:Dynamic):Int { var p = new Pair(1), q = p; return p == q ? 1 : 0; }"
			},
			{label: "a static field", body: "static function use(v:Dynamic):Int return Pair.count;"},
			{
				label: "a static field's write",
				body: "static function use(v:Dynamic):Int { var old = Pair.count; Pair.count = old + 1; return old; }"
			},
			{label: "an inline constant", body: "static function use(v:Dynamic):Int return Pair.LIMIT;"},
			{label: "a final field", body: "static function use(v:Dynamic):Int { var p = new Pair(1); return p.a; }"},
			{
				label: "a field's write",
				body: "static function use(v:Dynamic):Int { var p = new Pair(1); p.b = 3; return p.b; }"
			}
		];
		for (use in uses) {
			var compiler = new Compiler("stdlib"),
				main = "class Main { " + use.body + " static function main():Int return use(null); }";
			compiler.update("Main.hx", main);
			function edit(label:String, limit:String, extra:String, retypes:Bool):Void {
				var pair = "class Pair { public static var count:Int = 1; " + limit
					+ " public final a:Int; public var b:Int = 1; " + extra
					+ " public function new(a:Int) { this.a = a; } }";
				compiler.update("Pair.hx", pair);
				var warm = compiler.compile("Main", null, false),
					found = warm.retyped.contains("Main.use");
				if (found != retypes)
					throw '${use.label}, $label: ${found ? "retyped" : "did not retype"} the use: ${warm.retyped}';
				var fresh = new Compiler("stdlib");
				fresh.update("Pair.hx", pair);
				fresh.update("Main.hx", main);
				if (warm.artifact.hashLink().hashLinkBytes().flatten()
					.compare(fresh.compile("Main", null, false).artifact.hashLink().hashLinkBytes().flatten()) != 0)
					throw '${use.label}, $label: the warm module differs from a fresh one';
			}
			var limit = "public static inline var LIMIT:Int = 4;";
			edit("the first build", limit, "", true);
			edit("another method", limit, "public function two():Int return 2;", false);
			edit("another static", limit, "public static var other:Int = 2;", false);
			edit("the constant's value", "public static inline var LIMIT:Int = 5;", "",
				use.label == "an inline constant");
		}
		var compiler = new Compiler("stdlib"),
			own = "static function helper(v:Int):Int return v + 1; public static function use():Int return helper(1);";
		compiler.update("Main.hx", "function main():Int return Own.use();");
		compiler.update("Own.hx", "class Own { " + own + " }");
		compiler.compile("Main", null, false);
		compiler.update("Own.hx", "class Own { " + own + " static function more():Int return 3; }");
		var warm = compiler.compile("Main", null, false).retyped;
		if (warm.contains("Own.use"))
			throw 'a method added to a class retyped one that calls another by its bare name: $warm';
	}

	static function checkMovedGenericMethod():Void {
		var compiler = new Compiler("stdlib");
		function update(extra:String, expression:String):Void
			compiler.update("Box.hx", "class Box<T> { public var value:T; " + extra
				+ "public function new(v:T) { value = v; } public function map<U>(f:T->U):Box<U> return new Box("
				+ expression + "); }");
		update("", "f(value)");
		var callers = ["First", "Second", "Third"];
		for (name in callers)
			compiler.update(name + ".hx", "function run():Int return new Box(21).map(v -> v * 2).value;");
		compiler.update("Main.hx", "function main():Int return First.run() + Second.run() + Third.run();");
		compiler.compile("Main", null, false);
		for (extra in ["public var unused:Int = 0;\n", ""]) {
			update(extra, "f(value)");
			var edit = compiler.compile("Main", null, false);
			var typed = [for (name in callers) if (edit.retyped.contains(name + ".run")) name];
			if (typed.length != 0)
				throw 'moving a shared method retyped unchanged callers: ${edit.retyped}';
		}
		update("\n", "f(this.value)");
		var changed = compiler.compile("Main", null, false);
		for (name in callers)
			if (changed.retyped.contains(name + ".run"))
				throw 'a compatible method body retyped $name: ${changed.retyped}';
		for (name in changed.retyped)
			if (StringTools.startsWith(name, "$generic:Box.map["))
				return;
		throw 'changed method was not rebuilt: ${changed.retyped}';
	}

	static function main():Void {
		checkMovedGenericMethod();
		checkGenericFields();
		checkGenericMethods();
		checkHeldInstances();
		checkNarrowUses();
		checkMemberReads();
		check("local",
			"class Main { static function main():Int { var gate = new Gate(); return gate.worst() > 0.5 ? 0 : 1; } }",
			"Main.main");
		check("field",
			"class Main { static final gate = new Gate(); static function main():Int return gate.worst() > 0.5 ? 0 : 1; }",
			"Main.main");
		check("parameter",
			"class Main { static function main():Int return use(new Gate()); static function use(gate:Gate):Int return gate.worst() > 0.5 ? 0 : 1; }",
			"Main.use");
		check("lambda",
			"class Main { static function main():Int { var gate = new Gate(); var probe = function() return gate.worst() > 0.5 ? 0 : 1; return probe(); } }",
			"$lambda:Main.main:");
		Sys.println("PASS: a change to an instance method's signature regenerates its callers through any receiver");
	}
}
