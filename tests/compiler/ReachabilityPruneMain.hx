using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.core.Symbol.SymbolTable;

/**
 * HashLink drops what nothing reaches. A function nothing calls leaves the module; a class no reachable function mentions loses its
 * methods; a class that is mentioned keeps all of them, so a method that is only ever called by name still works.
 */
class ReachabilityPruneMain {
	static final source =
		"class Live { public function new() {} public function hidden():Int return 42; public function spare():Int return 7; } "
		+ "class Dead { public function new() {} public function never():Int return 1; } "
		+ "function unusedFree():Int return 5; "
		+ "function main():Int { var live = new Live(); var f:Dynamic = Reflect.field(live, \"hidden\"); return f == null ? 1 : f(); }";

	// A method with a value default needs its dispatch entry even when a library is pruned to the units the program reaches.
	static function libraryDispatch():Void {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new compiler.CompileOptions({checkReuse: true, verifyIr: true, inlining: false});
		session.update("Main.hx", "class Main { static function main():Int return new Library().answer(); }");
		for (value in [41, 42]) {
			session.update("Library.hx", "class Library { public function new() {} "
				+ 'public function answer(value:Int = $value):Int return value; }', null, null, true);
			var result = session.compile("Main", null, false);
			expect(GeneratedProgramRunner.exitCode(result) == value,
				"a library method dispatches with its current default");
		}
	}

	/** The runtime prints what nothing catches, so a class that is thrown keeps its `toString` though no code calls it. */
	static function thrownText():Void {
		for (live in [false, true]) {
			var session = new Compiler("stdlib");
			session.livePatching = live;
			session.options = new compiler.CompileOptions({checkReuse: true, verifyIr: true});
			session.update("Main.hx",
				"class Failure extends Exception { override public function toString():String return \"failure\"; } "
				+ "class Quiet { public final v:Int = 1; public function new() {} public function toString():String return \"quiet\"; } "
				+ "function main():Int { if (new Quiet().v == 2) throw new Failure(\"\"); return 0; }");
			var ir = session.compile("Main", null, false).ir,
				kept = [for (fn in ir.functions) if (!ir.stubbedFunctions.exists(SymbolTable.intern(fn.name))) fn.name];
			expect(kept.contains("Failure.toString"), 'a thrown class keeps its toString (live: $live)');
			expect(!kept.contains("Quiet.toString"),
				'a class nothing throws or prints does not keep its toString (live: $live)');
		}
	}

	/**
	 * A static array nothing reads is not made: its allocation leaves with its store. One that is read is made, and so is what an
	 * unread one's initializer calls, or a length that is only known when it runs.
	 */
	static function unreadArrays():Void {
		for (live in [false, true]) {
			var session = new Compiler("stdlib");
			session.livePatching = live;
			session.options = new compiler.CompileOptions({checkReuse: true, verifyIr: true});
			session.update("Main.hx",
				"class Tables { public static final empty:Array<String> = []; public static final cells = new Array<Int>(9); "
				+ "public static final read = new Array<Int>(3); public static final sized = new Array<Int>(Count.next()); } "
				+ "class Count { static var calls = 0; public static function next():Int return ++calls; "
				+ "public static function made():Int return calls; } "
				+ "function main():Int { Tables.read[1] = 38; return Tables.read[1] + Tables.read.length + Count.made(); }");
			var result = session.compile("Main", null, false), dropped = result.ir.uninitializedGlobals;
			for (name in ["empty", "cells"])
				expect(dropped.exists('Tables.$name'), 'the unread array $name is not made (live: $live)');
			for (name in ["read", "sized"])
				expect(!dropped.exists('Tables.$name'), 'the array $name is made (live: $live)');
			expect(GeneratedProgramRunner.exitCode(result) == 42,
				'the program without its unread arrays runs (live: $live)');
		}
	}

	static function main():Void {
		libraryDispatch();
		unreadArrays();
		thrownText();
		var adapter = new Compiler("stdlib");
		adapter.options = new compiler.CompileOptions({checkReuse: true, verifyIr: true});
		adapter.update("Library.hx",
			"import std.reactive.Derived; class Library { public static function answer():Int { "
			+ "var v = new Derived(() -> 42); return v.value; } }", null, null, true);
		adapter.update("Main.hx", "class Main { static function main():Int return Library.answer(); }");
		expect(GeneratedProgramRunner.exitCode(adapter.compile("Main", null, false)) == 42,
			"a library method keeps its generated function adapter and environment");
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new compiler.CompileOptions({compatHaxe: true});
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main", null, false);
		// Check the pruned IR as well as the emitted module. `Reflect.field` can name any method as far as the IR's prune knows, so it
		// keeps `Dead.never`, which the module leaves out.
		var irNames:Map<String, Bool> = [for (fn in result.ir.functions) fn.name => true];
		expect(!irNames.exists("Main.unusedFree"), "the program of a plain build is pruned");
		var names = result.artifact.hashLink().functionIndices;
		expect(names.exists("Main.main"), "main stays");
		expect(!names.exists("Main.unusedFree") && !names.exists("unusedFree"),
			"a function nothing calls is not in the module");
		expect(!names.exists("Dead.never") && !names.exists("Dead.new"),
			"the methods of a class nothing mentions are not in the module");
		expect(names.exists("Live.hidden"), "a mentioned class keeps its methods");
		expect(names.exists("Live.spare"),
			"a mentioned class keeps the methods nothing calls too: they can be reached by name");
		expect(GeneratedProgramRunner.exitCode(result) == 42,
			"a method reached only by name through Reflect.field runs");
		var once = new Compiler("stdlib");
		once.livePatching = false;
		once.options = new compiler.CompileOptions({keepSession: false, compatHaxe: true});
		once.update("Main.hx", source);
		var artifact = once.compile("Main", null, false).artifact.hashLink(),
			module = artifact.module,
			layout = module.relocations;
		expect(layout != null && layout.lowered == null, "one-shot sections need no per-function request records");
		if (layout != null) {
			var remap = new compiler.backend.hl.incremental.HlSymbolRequest.HlRemap();
			for (position in 0...module.functions.length)
				expect(layout.materialize(position, remap) == module.functions[position],
					"one-shot functions already have their final indices");
		}
		expect(artifact.hashLinkBytes().sameBytes(result.artifact.hashLink().hashLinkBytes()),
			"one-shot and session builds write identical sections");
		var liveCompiler = new Compiler("stdlib");
		liveCompiler.livePatching = true;
		liveCompiler.options = new compiler.CompileOptions({compatHaxe: true});
		liveCompiler.update("Main.hx", source);
		expect(GeneratedProgramRunner.exitCode(liveCompiler.compile("Main", null, false)) == 42,
			"live reflection runs");
		// Isolate declaration stubs from the conservative roots required by reflection.
		liveCompiler.update("Main.hx", "class Dead { public function new() {} public function never():Int return 1; } "
			+ "function unusedFree():Int return 5; function main():Int return 42;");
		var live = liveCompiler.compile("Main", null, false),
			liveNames:Map<String, Bool> = [for (fn in live.ir.functions) fn.name => true];
		// A live build prunes as a one-shot build does, but its layout keeps every declared method, one nothing reaches as a stub.
		expect(!liveNames.exists("Main.unusedFree") && !liveNames.exists("unusedFree"),
			"a live build drops a function nothing calls");
		expect(liveNames.exists("Dead.never")
			&& live.ir.stubbedFunctions.exists(SymbolTable.intern("Dead.never")),
			"a live build keeps the method of a class nothing mentions as a declaration stub");
		expect(GeneratedProgramRunner.exitCode(live) == 42, "the pruned live program runs");
		// A call on a class nothing constructs keeps the method's slot, as a stub that throws; what the body called is gone.
		var stubCompiler = new Compiler("stdlib");
		stubCompiler.livePatching = false;
		// Read through an array so whole-program null folding cannot erase the dispatch.
		stubCompiler.options = new compiler.CompileOptions({inlining: false, verifyIr: true, checkReuse: true});
		stubCompiler.update("Main.hx",
			"class Base { public function new() {} public function update():Int return fromBodyOnly(); } "
			+ "function fromBodyOnly():Int return 9; "
			+ "function viaReceiver(b:Null<Base>):Int return b == null ? 0 : b.update(); "
			+ "function main():Int { var items:Array<Null<Base>> = [null]; return viaReceiver(items[0]) == 0 ? 42 : 1; }");
		var stubbed = stubCompiler.compile("Main", null, false);
		expect(stubbed.artifact.hashLink().functionIndices.exists("Base.update"),
			"the method named by a call on an uncreated class keeps its slot");
		expect(!stubbed.artifact.hashLink().functionIndices.exists("fromBodyOnly")
			&& !stubbed.artifact.hashLink().functionIndices.exists("Main.fromBodyOnly"),
			"what the body of such a method calls is not in the module");
		expect(GeneratedProgramRunner.exitCode(stubbed) == 42, "the program with a declaration-only method runs");
		Sys.println("PASS: unreachable functions and the methods of unmentioned classes are dropped, reflection on a live class still works, live layouts keep method stubs");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
