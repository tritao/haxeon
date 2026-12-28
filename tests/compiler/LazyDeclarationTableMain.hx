import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.ir.inspect.IrInterpreter;
import compiler.query.QueryDatabase;
import compiler.query.QueryStore.StoredQueries;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationReads;
import compiler.semantic.DeclarationTable;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Typer;

class LazyDeclarationTableMain {
	static function parse(file:String, code:String):AstProgram {
		var source = new SourceFile(file, code);
		return new Parser(new Lexer(source).tokenize()).parseProgram();
	}

	static function parseClass(name:String):AstClass
		return parse(name + ".hx", 'class $name { public function new() {} }').classes[0];

	static function main():Void {
		testDeclarationTable();
		testDeclarationIndex();
		testLazySemanticProgramTyping();
		testEndToEndLazyRestartBodyEdit();
		testLintFactsLoadNoModule();
		Sys.println("PASS: demand-loaded DeclarationTable, DeclarationIndex, and SemanticProgram");
	}

	static function testDeclarationTable():Void {
		var facts = new DeclarationFacts(new QueryDatabase());
		var reads = new DeclarationReads(facts, false);
		var table = new DeclarationTable<AstClass>(FactAspect.Members, FactAspect.Shape, DeclarationFacts.KIND_CLASSES);
		table.reads = reads;
		var eagerDecl = parseClass("Eager");
		var lazyADecl = parseClass("LazyA");
		var lazyBDecl = parseClass("LazyB");
		var lazyCDecl = parseClass("LazyC");
		var onlyCopyDecl = parseClass("OnlyInCopy");
		table.set("Eager", eagerDecl);

		var missCalls:Array<String> = [];
		var readAllCalls = 0;
		var backed:Map<String, AstClass> = [
			"LazyA" => lazyADecl,
			"LazyB" => lazyBDecl,
			"LazyC" => lazyCDecl
		];

		table.onMiss = (name:String) -> {
			missCalls.push(name);
			var found = backed.get(name);
			if (found != null)
				table.set(name, found);
		};
		table.onReadAll = () -> {
			readAllCalls++;
			for (k => v in backed)
				if (!table.has(k))
					table.set(k, v);
		};

		// Hits must never invoke onMiss.
		expect(table.get("Eager") == eagerDecl, "hit on get should return eager entry");
		expect(table.exists("Eager"), "hit on exists should return true");
		expect(table.header("Eager") == eagerDecl, "hit on header should return eager entry");
		expect(table.entry("Eager") == eagerDecl, "hit on entry should return eager entry");
		expect(table.has("Eager"), "hit on has should return true");
		expect(missCalls.length == 0, 'hits should not call onMiss, got ${missCalls.length}');

		// Miss materializes once, subsequent lookup hits directly.
		expect(table.get("LazyA") == lazyADecl, "miss on get should materialize LazyA");
		expect(missCalls.length == 1 && missCalls[0] == "LazyA", "onMiss should be called once for LazyA");
		expect(table.get("LazyA") == lazyADecl, "second get should hit without onMiss");
		expect(missCalls.length == 1, "second get should not re-invoke onMiss");

		// exists / header / entry / has on lazy entries.
		expect(table.exists("LazyB"), "exists should materialize LazyB");
		expect(missCalls.length == 2 && missCalls[1] == "LazyB", "exists should invoke onMiss for LazyB");
		expect(table.header("LazyB") == lazyBDecl, "header should hit materialized LazyB");
		expect(missCalls.length == 2, "header hit should not re-invoke onMiss");

		// Missing entry returns null/false and required throws.
		expect(table.get("NoSuch") == null, "missing entry get should return null");
		expect(!table.exists("NoSuch"), "missing entry exists should return false");
		var threw = false;
		try {
			table.required("NoSuch");
		} catch (_:InternalError) {
			threw = true;
		}
		expect(threw, "required should throw InternalError for missing entry");

		// withReads shares entries and propagates onMiss / onReadAll.
		var workerReads = new DeclarationReads(facts, false);
		var view = table.withReads(workerReads);
		expect(view.onMiss != null && view.onReadAll != null, "withReads should propagate materializer hooks");
		expect(view.entry("LazyC") == lazyCDecl, "withReads view should materialize LazyC via propagated onMiss");
		expect(table.has("LazyC"), "withReads materialization should populate shared entries map");

		// readAll and withoutReads invoke onReadAll.
		expect(readAllCalls == 0, "onReadAll should not have been called yet");
		var allMap = table.readAll();
		expect(readAllCalls == 1, "readAll should invoke onReadAll");
		expect(allMap.exists("LazyA") && allMap.exists("LazyB") && allMap.exists("LazyC"),
			"readAll should contain all materialized entries");
		table.withoutReads();
		expect(readAllCalls == 2, "withoutReads should invoke onReadAll");

		// copy materializes via onReadAll, creates independent map, and propagates hooks.
		var copied = table.copy();
		expect(readAllCalls == 3, "copy should invoke onReadAll before copying");
		expect(copied.onMiss != null && copied.onReadAll != null, "copy should propagate materializer hooks");
		copied.set("OnlyInCopy", onlyCopyDecl);
		expect(!table.has("OnlyInCopy"), "mutating copy must not affect original table");
	}

	static function testDeclarationIndex():Void {
		var mainAst = parse("Main.hx", "function main():Int return 0;");
		var modules:Map<String, AstProgram> = [
			"UsedBase" => parse("UsedBase.hx", "class UsedBase { public function new() {} }"),
			"UsedChild" => parse("UsedChild.hx",
				"class UsedChild extends UsedBase { public function new() { super(); } }"),
			"UsedEnum" => parse("UsedEnum.hx", "enum UsedEnum { A; B(x:Int); }"),
			"UsedEnumAbs" => parse("UsedEnumAbs.hx", "enum abstract UsedEnumAbs(Int) { var One = 1; }"),
			"RecursiveNode" => parse("RecursiveNode.hx",
				"typedef RecursiveNode = { value:Int, next:Null<RecursiveNode> };"),
			"InternalSecret" => parse("InternalSecret.hx",
				"internal class InternalSecret { public function new() {} }"),
			"Unused" => parse("Unused.hx", "class Unused { public function new() {} }")
		];
		var materialized:Map<String, Bool> = [];
		var index = DeclarationIndex.registered(mainAst);

		function materializeModule(name:String):Void {
			if (materialized.exists(name))
				return;
			var ast = modules.get(name);
			if (ast == null)
				return;
			materialized.set(name, true);
			index.registerProgram(ast);
		}
		function materializeAll():Void {
			for (name in modules.keys())
				materializeModule(name);
		}
		index.bindMaterializer(materializeModule, materializeAll);

		// Resolving UsedChild materializes UsedChild, not UsedBase or Unused.
		var childType = index.resolve(AstType.NamedType("UsedChild"));
		expect(materialized.exists("UsedChild"), "resolve should materialize UsedChild");
		expect(!materialized.exists("UsedBase"), "resolve of UsedChild should not eagerly materialize UsedBase");
		expect(!materialized.exists("Unused"), "Unused should remain unmaterialized");

		// Traversing inheritance materializes UsedBase on demand.
		var parents = index.inheritance.parents(childType);
		expect(parents.length == 1, "UsedChild should have 1 parent");
		expect(materialized.exists("UsedBase"), "inheritance.parents should materialize UsedBase");
		expect(!materialized.exists("Unused"), "Unused should still be unmaterialized");

		// Enum and enum abstract qualifiers materialize on demand.
		expect(index.enumQualifierType("UsedEnum") != null, "enumQualifierType should materialize UsedEnum");
		expect(materialized.exists("UsedEnum"), "UsedEnum should be materialized");
		expect(index.enumAbstractQualifier("UsedEnumAbs") == "UsedEnumAbs",
			"enumAbstractQualifier should materialize UsedEnumAbs");
		expect(materialized.exists("UsedEnumAbs"), "UsedEnumAbs should be materialized");

		// Internal visibility check materializes on demand.
		expect(index.isInternalType("InternalSecret"), "isInternalType should materialize InternalSecret");
		expect(materialized.exists("InternalSecret"), "InternalSecret should be materialized");

		// Recursive anonymous-struct typedef detected lazily without materializing Unused.
		var resolvedNode = index.resolve(AstType.NamedType("RecursiveNode"));
		switch resolvedNode {
			case TAnonymous(name, fields):
				expect(fields.length == 2, "RecursiveNode should have 2 fields");
				expect(name.indexOf("RecursiveNode") >= 0, 'RecursiveNode should get recursive name, got $name');
			default:
				throw "Expected TAnonymous for RecursiveNode";
		}
		expect(!materialized.exists("Unused"), "lazy recursive typedef check must not materialize Unused");

		// symbol lookup for member materializes owner.
		expect(index.symbol(DeclarationKind.Class, "UsedChild") != null, "symbol lookup should find UsedChild");
		expect(index.symbol(DeclarationKind.Member, "UsedChild.new") != null,
			"symbol lookup should find UsedChild.new");

		// prewarmForParallel materializes everything remaining so workerClone is thread-safe.
		index.prewarmForParallel();
		expect(materialized.exists("Unused"), "prewarmForParallel should materialize remaining Unused module");
		var clone = index.workerClone(null);
		expect(clone.classes.exists("Unused"), "workerClone should see prewarmed Unused class");
	}

	static function testLazySemanticProgramTyping():Void {
		var mainAst = parse("Main.hx", "function main():Int { var c = new Used(); return c.value(); }");
		var modules:Map<String, AstProgram> = [
			"Used" => parse("Used.hx",
				"class Used { public function new() {} public function value():Int return 42; }"),
			"Unused" => parse("Unused.hx",
				"class Unused { public function new() {} public function big():Int return 999; }")
		];
		var materialized:Map<String, Int> = [];
		var semantic:Null<SemanticProgram> = null;

		function onMiss(name:String):Void {
			if (materialized.exists(name))
				return;
			var ast = modules.get(name), target = semantic;
			if (ast == null || target == null)
				return;
			materialized.set(name, (materialized.get(name) ?? 0) + 1);
			target.registerModule(ast);
		}
		function onAll():Void {
			for (name in modules.keys())
				onMiss(name);
		}

		// With onMiss bound (and onAll null), typing `main` materializes only `Used`, never `Unused`.
		semantic = SemanticProgram.forLazy(mainAst, onMiss, null);
		var typed = Typer.type(semantic, {selected: ["main" => true]}).program;
		expect(typed.functions.length >= 1, "Typer should type main against lazily materialized Used");
		expect(materialized.get("Used") == 1,
			'Used should be materialized exactly once, got ${materialized.get("Used")}');
		expect(!materialized.exists("Unused"), "Unused should never be materialized by onMiss when typing main");

		// With onAll bound as well, whole-table scans during typing (e.g. enumAbstractsInOrder) invoke onAll cleanly.
		var allCalls = 0;
		var materializedAll:Map<String, Int> = [];
		var semanticAll:Null<SemanticProgram> = null;
		function onMissAll(name:String):Void {
			if (materializedAll.exists(name))
				return;
			var ast = modules.get(name), target = semanticAll;
			if (ast == null || target == null)
				return;
			materializedAll.set(name, (materializedAll.get(name) ?? 0) + 1);
			target.registerModule(ast);
		}
		semanticAll = SemanticProgram.forLazy(mainAst, onMissAll, () -> {
			allCalls++;
			for (name in modules.keys())
				onMissAll(name);
		});
		var typedAll = Typer.type(semanticAll, {selected: ["main" => true]}).program;
		expect(typedAll.functions.length >= 1, "Typer with onAll should type main cleanly");
		expect(allCalls > 0, "whole-table scans in Typer should invoke onAll when bound");
	}

	/**
	 * The lint facts of a body typed after a restart (`UnclosedDisposables`, `MutexDeferReleases`) load the declarations of
	 * `Disposable` and `Mutex` only for a body that uses such a value, though the program has both.
	 */
	static function testLintFactsLoadNoModule():Void {
		var identity = "lint facts restart",
			used = "class Used { public static function compute(x:Int):Int return x + 1; }",
			sources = [
				"Used.hx" => used,
				"Resource.hx"
					=> "class Resource implements Disposable { public function new() {} public function dispose():Void {} "
					+ "public function locked():Int { var m = new std.thread.Mutex(); m.acquire(); m.release(); return 1; } }",
				"Main.hx"
					=> "function main():Int { var r = new Resource(); defer r.dispose(); return Used.compute(3) + r.locked(); }"
			];
		var first = new Compiler("stdlib");
		first.livePatching = false;
		for (path => text in sources)
			first.update(path, text);
		first.compile("Main", null, false);
		first.state.storedModules.capture(first.state);
		var restarted = new Compiler("stdlib", null, null,
			new StoredQueries(identity, [first.state.queries.save(identity, true).bytes()], true));
		restarted.livePatching = false;
		sources.set("Used.hx", StringTools.replace(used, "x + 1", "x + 2"));
		for (path => text in sources)
			restarted.update(path, text);
		var rebuilt = restarted.compile("Main", null, false);
		expect(rebuilt.metrics.retypedFunctions == 1,
			'a body edit beside a Disposable and a Mutex should retype 1 function, got ${rebuilt.metrics.retypedFunctions}');
		expect(rebuilt.metrics.modulesParsed == 1,
			'a body edit beside a Disposable and a Mutex should parse 1 module, got ${rebuilt.metrics.modulesParsed}');
	}

	static function testEndToEndLazyRestartBodyEdit():Void {
		var identity = "lazy restart f53c test";
		var usedSource = "enum Kind { Small(n:Int); Large(n:Int); }\n"
			+ "class Used {\n"
			+ "  public static function helper(x:Int):Int return x * 2;\n"
			+ "  public static function compute(x:Int):Int {\n"
			+ "    var k = Kind.Small(x);\n"
			+ "    return switch k { case Small(n): helper(n) + 1; case Large(n): n; };\n"
			+ "  }\n"
			+ "}\n";
		var sources:Map<String, String> = [
			"Used.hx" => usedSource,
			"UnrelatedPayload.hx"
				=> "class UnrelatedPayload { public var x:Int; public function new(x:Int) { this.x = x; } }",
			"UnrelatedGeneric.hx"
				=> "class UnrelatedGeneric<T> { public var item:T; public function new(item:T) { this.item = item; } public function get():T return item; }",
			"UnrelatedEnum.hx" => "enum UnrelatedEnum<T> { Empty; Full(v:T); }",
			"Unrelated1.hx"
				=> "class Unrelated1 { public static function v():Int { var b = new UnrelatedGeneric<UnrelatedPayload>(new UnrelatedPayload(10)); var e:UnrelatedEnum<UnrelatedPayload> = UnrelatedEnum.Full(b.get()); return switch e { case Empty: 0; case Full(p): p.x; }; } }",
			"Unrelated2.hx" => "class Unrelated2 { public static function v():Int return 20; }",
			"Unrelated3.hx" => "class Unrelated3 { public static function v():Int return 30; }",
			"Unrelated4.hx" => "class Unrelated4 { public static function v():Int return 40; }",
			"Unrelated5.hx" => "class Unrelated5 { public static function v():Int return 50; }",
			"Main.hx"
				=> "function main():Int return Used.compute(3) + Unrelated1.v() + Unrelated2.v() + Unrelated3.v() + Unrelated4.v() + Unrelated5.v();"
		];
		function buildFresh(files:Map<String, String>):compiler.Compiler.CompileResult {
			var c = new Compiler("stdlib");
			c.livePatching = false;
			for (path => text in files)
				c.update(path, text);
			return c.compile("Main", null, false);
		}
		function sameBytes(a:compiler.Compiler.CompileResult, b:compiler.Compiler.CompileResult):Bool
			return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(a.artifact))
				.sameBytes(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(b.artifact)));

		var first = new Compiler("stdlib");
		first.livePatching = false;
		for (path => text in sources)
			first.update(path, text);
		var built = first.compile("Main", null, false);
		expect(new IrInterpreter(built.ir).run("Main.main") == 157,
			'initial build should return 157, got ${new IrInterpreter(built.ir).run("Main.main")}');
		first.state.storedModules.capture(first.state);
		var storeBytes = first.state.queries.save(identity, true).bytes();

		// Restart and edit only Used.compute's body (no signature change).
		var editedUsed = StringTools.replace(usedSource, "helper(n) + 1", "helper(n) + 5");
		var editedSources = [for (k => v in sources) k => v];
		editedSources.set("Used.hx", editedUsed);

		var restarted = new Compiler("stdlib", null, null, new StoredQueries(identity, [storeBytes], true));
		restarted.livePatching = false;
		expect(restarted.storeLoaded, "restarted compiler should load query store");
		for (path => text in editedSources)
			restarted.update(path, text);
		var rebuilt = restarted.compile("Main", null, false);
		expect(new IrInterpreter(rebuilt.ir).run("Main.main") == 161,
			'restarted 1-file body edit should return 161, got ${new IrInterpreter(rebuilt.ir).run("Main.main")}');
		expect(rebuilt.metrics.retypedFunctions == 1,
			'restarted 1-file body edit should retype 1 function, got ${rebuilt.metrics.retypedFunctions}');
		expect(rebuilt.metrics.modulesParsed == 1,
			'restarted 1-file body edit should parse only the edited module (1), got ${rebuilt.metrics.modulesParsed}');
		for (name in [
			"Main",
			"UnrelatedPayload",
			"UnrelatedGeneric",
			"UnrelatedEnum",
			"Unrelated1",
			"Unrelated2",
			"Unrelated3",
			"Unrelated4",
			"Unrelated5"
		]) {
			var state = restarted.state.modules.get(name);
			expect(state != null && state.ast == null,
				'unreferenced module $name should remain unparsed on restarted 1-file body edit');
		}
		var expected = buildFresh(editedSources);
		expect(sameBytes(expected, rebuilt),
			"restarted 1-file body edit must produce byte-identical output to a fresh cold build");

		// Restart and change a signature in Used.hx: must load only the modules that read the function and match
		// cold output (both plain and under --check-reuse with shifted store IDs).
		var sigSources = [for (k => v in sources) k => v];
		sigSources.set("Used.hx", StringTools.replace(usedSource, "compute(x:Int):Int", "compute(x:Int, y:Int = 2):Int")
			.split("helper(n) + 1").join("helper(n) + y"));
		var sigRestart = new Compiler("stdlib", null, null, new StoredQueries(identity, [storeBytes], true));
		sigRestart.livePatching = false;
		for (path => text in sigSources)
			sigRestart.update(path, text);
		var sigRebuilt = sigRestart.compile("Main", null, false);
		expect(new IrInterpreter(sigRebuilt.ir).run("Main.main") == 158,
			'signature edit after restart should return 158, got ${new IrInterpreter(sigRebuilt.ir).run("Main.main")}');
		for (name in ["UnrelatedPayload", "UnrelatedGeneric", "UnrelatedEnum"]) {
			var state = sigRestart.state.modules.get(name);
			expect(state != null && state.ast == null,
				'neither the edited module nor its reader names $name: a signature edit leaves it unparsed');
		}
		var expectedSig = buildFresh(sigSources);
		expect(sameBytes(expectedSig, sigRebuilt),
			"signature edit after restart must produce byte-identical output to a fresh cold build");

		// Same restarted signature edit with --check-reuse + shifted store IDs.
		var sigChecked = new Compiler("stdlib", null, null, new StoredQueries(identity, [storeBytes], true));
		sigChecked.livePatching = false;
		sigChecked.options = new compiler.CompileOptions({checkReuse: true, shiftStoreIds: true});
		for (path => text in sigSources)
			sigChecked.update(path, text);
		var sigCheckedRebuilt = sigChecked.compile("Main", null, false);
		expect(sigChecked.state.purity.reusedNodes > 0,
			'checked restarted signature edit should reuse persisted purity nodes, got ${sigChecked.state.purity.reusedNodes}');
		expect(sameBytes(expectedSig, sigCheckedRebuilt),
			"checked restarted signature edit must produce byte-identical output to a fresh cold build");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
