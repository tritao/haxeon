import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlStaticLink;
import compiler.compilation.BackendArtifacts;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.ir.inspect.IrInterpreter;
import compiler.query.QueryStore.StoredQueries;
import compiler.semantic.ProgramNames.ModuleNames;
import compiler.semantic.StaticExtensionTable;
import compiler.types.typing.enums.EnumConformanceMethods;
import platform.HostFiles;
import runtime.NumberText;
import runtime.ValueText;

/**
 * A session restarted from its query store keeps what typing made of each module (`StoredModules`, ADR 0025 F3 c): a restart of an
 * unchanged program types no function, and builds the bytes and warnings the session it restarted from built, for programs that
 * make the generated declarations retention keeps (key path caches, enum interface adapters, generic and enum specializations) and
 * closures; and it leaves the store's modules and facts as they are. An edit after a restart types what the edit reaches, as the live session
 * would, and builds what a fresh compiler builds from the edited sources; so does a restart from a store of two segments.
 */
class StoredModulesRestartMain {
	static inline final IDENTITY = "stored modules test";

	static final PROGRAMS = [
		"key-paths.hx",
		"key-path-observable.hx",
		"enum-interface-conformance.hx",
		"closure-signature-adapters.hx",
		"enum-generic-owner.hx",
		"bounded-generic.hx"
	];

	static final LIB = "class Lib { public static function value() return 1; "
		+ "public static function twice(x:Int):Int return x * 2; }";

	static final MAIN = "class Box<T> { public var item:T; public function new(item:T) this.item = item; } "
		+ "class Node { public var size:Int; public function new(size:Int) this.size = size; } "
		+ "function main():Int { var unused = 0; "
		+ "var box = new Box<Int>(Lib.twice(Lib.value())); var path:KeyPath<Node, Int> = \\Node.size; "
		+ "var add = (x:Int) -> x + box.item; return add(path.get(new Node(3))); }";

	static function nativeOrder():Void {
		function make(name:String):compiler.types.TypedAst.TypedNative
			return {name: name, library: "test", symbol: name, arguments: [], result: TVoid,
				convention: HashLinkNative};
		var entries = [make("A.one"), make("Other.skip"), make("pkg.B.two"), make("A.three")];
		var declarations = new compiler.types.TypedDeclarations([], [], [], entries, []);
		for (owners in [["A" => true, "pkg.B" => true], ["pkg.B" => true, "A" => true]]) {
			var selected = declarations.nativesOf(owners);
			expect([for (entry in selected) entry.name].join(",") == "A.one,pkg.B.two,A.three",
				"native projection must preserve interleaved declarations in program order");
		}
	}

	static function main():Void {
		nativeOrder();
		storedCheck();
		restartedCheckBodies();
		resolversAfterRestart();
		staticInitializerAfterRestart();
		genericCallAfterOriginEdit();
		var inferredVoid = 'function main() { println("before"); }';
		checkGeneratedTarget(["Main.hx" => inferredVoid], "Main.hx",
			inferredVoid.replace("before", "after"), 1, "Main.main", 12);
		genericOwnerAfterRestart();
		genericEnumAfterRestart();
		sharedHelperAfterEntryEdit();
		specializationHelpersAfterModuleEdit();
		enumMethodAfterRestart();
		enumCustomConformanceAfterRestart();
		for (program in PROGRAMS)
			restartsAsBuilt(program, HostFiles.readText("tests/programs/" + program));
		editsAfterRestart();
		lifetimeGroupDroppedAfterRestart();
		outlinesMatchParsesAndTrackNewModules();
		sourceDeclarationsPersistAndMatchTyping();
		bodyOnlyEditAfterRestartReusesUnchangedDeclarations();
		checkThenBuildAfterRestart();
		mixedStaticInitializerChunkEditAfterRestart();
		structureFlipWithStrippedStaticInitAfterRestart();
		reachedDefaultArgumentMethodAfterRestart();
		inferredAbstractMemberKeepsReadsAfterRestart();
		unkeptFlatStructEmbeddingKeptFlatStructAfterRestart();
		packageCodeStaticClosureEditAfterRestart();
		manifestDirtySharedPreservesAndAddsLazyGlobals();
		manifestTracksEnumConstantUses();
		movedInlinedDeclarationAfterRestart();
		movedDeclarationsStayLazyAfterRestart();
		editedPurityAfterRestart();
		plainOverrideMovesPurity();
		warningsStandAfterRestart();
		bodyEditReadsInferredResultAfterRestart();
		editedFunctionsStayLazyAfterRestart();
		checkedRestartKeepsOpenedStructures();
		bodyEditAfterRestartKeepsStaticExtensions();
		bodyEditKeepsReflectedEnum();
		recursiveInterfaceContractPersists();
		restartKeepsKeptHelperOpenings();
		restartedBuildHeaderOnly();
		println("PASS: a restarted session keeps the modules its store holds, and builds what a fresh compiler builds");
	}

	static function storedCheck():Void {
		var root = HostFiles.fullPath(".") + "/out/check-result-" + runtime.SystemRandom.next(0x3fffffff),
			path = root + "/Main.hx",
			ffi = root + "/Test.hxi",
			manifest = root + "/haxeon.toml",
			source = "function main():Int { var unused = 0; return 1; }",
			binding = 'interface Test @target("portable") @library("test") { const NUMBER = 1; }',
			mapped = runtime.StoreNatives.mappedBytes();
		HostFiles.createDirectory(root);
		defer std.fs.Files.removeTree(root).unwrap();
		HostFiles.writeText(path, source);
		HostFiles.writeText(ffi, binding);
		HostFiles.writeText(manifest, 'entry = "Main"');
		var arguments = [
			"--target=hl",
			"--entry=Main",
			"--no-output",
			"--root=" + root,
			"--build-cache=" + root + "/store",
			"--ffi-interface=" + ffi,
			"--verbosity=detailed",
			"--diagnostic-format=full",
			path
		];
		function check(hit:Bool, ?flags:Array<String>, ?version:String):String {
			var request = CompilerArguments.parse(arguments.concat(flags ?? [])),
				session = new CompilerSession(version ?? "compiler"),
				messages:Array<String> = [],
				warnings:Array<String> = [];
			defer session.reset();
			var result = CompilerDriver.check(request, text -> messages.push(text), session, null,
				text -> warnings.push(text));
			expect(messages.join(" ").contains("(stored result)") == hit, messages.join(" "));
			expect(result.moduleNames.indexOf("Main") >= 0, "check preserves module names");
			session.saveQueryStore(request);
			return warnings.join(" ");
		}
		var warnings = check(false);
		expect(warnings.contains(path) && check(true) == warnings, "check replays warnings with physical paths");
		coldEditor(arguments, path);
		// A manifest may spell a file otherwise than the module's physical path does, as Windows separators do.
		var spelled = root + "/./Main.hx",
			respelled = arguments.slice(0, arguments.length - 1).concat([spelled]),
			checking = new CompilerSession("compiler"),
			spelledRequest = CompilerArguments.parse(respelled);
		CompilerDriver.check(spelledRequest, _ -> {}, checking, null, _ -> {});
		checking.saveQueryStore(spelledRequest);
		checking.reset();
		coldEditor(respelled, spelled);
		check(false, ["--define=extra"]);
		check(false, ["--no-inline"]);
		check(false, [], "next");
		HostFiles.writeText(manifest, 'entry = "Main"\n');
		check(false);
		HostFiles.writeText(ffi, binding.replace("1", "2"));
		check(false);
		HostFiles.writeText(path, source.replace("return 1", "return 2"));
		check(false);
		check(true);
		HostFiles.writeText(path, source.replace("return 1", 'return "wrong"'));
		var failed = false;
		try check(false) catch (_:compiler.core.Diagnostic.CompileError) failed = true;
		expect(failed, "a new type error cannot reuse a stored success");
		HostFiles.writeText(path, source);
		check(false);
		check(true);
		// Windows does not remove a mapped file, so each session above let go of its store before the tree goes.
		expect(runtime.StoreNatives.mappedBytes() <= mapped, "a reset session leaves no segment of its store mapped");
	}

	/** An editor's first diagnostics of an unchanged checked file replay its warnings without running the frontend. */
	static function coldEditor(arguments:Array<String>, path:String):Void {
		var editor = new CompilerSession("compiler"),
			request = CompilerArguments.parse(new compiler.protocol.CompilerServerProtocol.CompilerInvocation(arguments,
				{files: [path], overlays: []}));
		defer editor.reset();
		editor.prepare(request, _ -> {});
		editor.withOverlays([], active -> {
			var result = active.analyze("Main", null, {requireEntry: true, indexSemantics: false, fastCheck: true}),
				module = active.modules.get("Main");
			expect(active.state.semanticProgram == null && result.retyped.length == 0,
				"cold editor diagnostics should not run the frontend");
			expect(module != null && module.diagnostics.length > 0, "cold editor replays warnings");
		});
	}

	static function restartedCheckBodies():Void {
		var lib = "class Lib { public static function twice(x:Int):Int { return x * 2; } }",
			bridge = "class Bridge { public static function apply(x:Int):Int { return Lib.twice(x); } }",
			main = "function main():Int { return Bridge.apply(1); }",
			first = compiler(["Main.hx" => main, "Lib.hx" => lib, "Bridge.hx" => bridge]);
		first.analyze("Main", null, {requireEntry: true, indexSemantics: false, fastCheck: true});
		var next = loaded([save(first, true)]);
		update(next, ["Main.hx" => main.replace("1", "2"), "Lib.hx" => lib, "Bridge.hx" => bridge]);
		var result = next.analyze("Main", null, {requireEntry: true, indexSemantics: false, fastCheck: true});
		expect(result.retyped.indexOf("Lib.twice") < 0, "unchanged body should be reused");
		var state = next.modules.get("Lib");
		expect(state != null && (state.ast == null || state.headerOnly), "restart parsed a restored body");
		next.analyze("Main", null, {readsBodies: true});
		state = next.modules.get("Lib");
		expect(state != null && !state.headerOnly && state.ast != null, "body query upgrades restored syntax");
	}

	static function restartsAsBuilt(name:String, text:String):Void {
		var first = new Compiler("stdlib");
		first.update("Main.hx", text);
		var built = first.compile("Main");
		var restarted = loaded([save(first, true)]);
		restarted.update("Main.hx", text);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0,
			'$name: the restarted build typed ${rebuilt.metrics.retypedFunctions} functions again');
		expect(restoredModules(rebuilt) > 0, '$name: the restarted build restored no module');
		expect(sameBytes(built, rebuilt), '$name: the restarted build wrote other bytes');
		expect(warnings(first, built) == warnings(restarted, rebuilt), '$name: the restarted build warned otherwise');
		// The modules, declarations and facts the restarted build restored and verified are what the store holds: the next segment
		// writes none of them again. A helper unit's record names the unit that first asked for it, which the order a restart
		// requests owners in can change, so a program with a generic owner's alias writes its module again.
		restarted.state.storedModules.capture(restarted.state);
		var changed = restarted.state.queries.changedKinds(),
			kept = name == "enum-generic-owner.hx" ? ["fact"] : ["module-units", "fact"];
		for (kind in kept)
			expect(!changed.contains(kind), '$name: the restarted build left $kind to write again');
	}

	/** Resolving classes, interfaces and enums by name must not load syntax on an unchanged restart. */
	static function resolversAfterRestart():Void {
		var source = HostFiles.readText("tests/programs/type-resolve.hx");
		var first = new Compiler("stdlib");
		first.livePatching = false;
		first.update("Main.hx", source);
		var built = first.compile("Main", null, false);
		var restarted = loaded([save(first, true)]);
		restarted.livePatching = false;
		restarted.update("Main.hx", source);
		var rebuilt = restarted.compile("Main", null, false);
		expect(restoredModules(rebuilt) > 0 && rebuilt.metrics.modulesParsed == 0,
			'type resolution parsed ${rebuilt.metrics.modulesParsed} modules on restart');
		expect(sameBytes(built, rebuilt), "restored type resolvers must match a fresh build");
	}

	static function staticInitializerAfterRestart():Void {
		var source = "@:nullSafety(Strict) class Data { public static final values:Array<Int> = [2, 3]; } "
			+ "function main():Int return Data.values.length;";
		function build(target:Compiler):compiler.Compiler.CompileResult {
			target.livePatching = false;
			target.update("Main.hx", source);
			var result = target.compile("Main", null, false);
			for (field in result.ir.staticFields)
				if (field.name == "Data.values" && field.nonNull == true)
					return result;
			throw "expected a non-null static array in the IR";
		}
		var first = new Compiler("stdlib");
		var built = build(first);
		var rebuilt = build(loaded([save(first, true)]));
		expect(restoredModules(rebuilt) > 0 && rebuilt.metrics.modulesParsed == 0 && sameBytes(built, rebuilt),
			"restored static initializers must preserve the cold build without parsing");
	}

	/** A specialization requested only by a restored lambda survives an unrelated edit in its module. */
	static function genericCallAfterOriginEdit():Void {
		var lib = "class Lib { public static function invoke<T>(f:() -> T):T return f(); "
			+ "public static function other():Int { var n = 1; for (i in 0...3) n += i; return n; } }";
		var main = "function reader():() -> Int return () -> Lib.invoke(() -> 7); "
			+ "function main():Int return reader()() + Lib.other();";
		checkGeneratedTarget(["Lib.hx" => lib, "Main.hx" => main], "Lib.hx",
			lib.replace("n = 1", "n = 2"), 1, "Lib.other", 9);
		var pick = "class Lib { public static function pick<T>(a:T,b:T):T return a; }";
		checkGeneratedTarget(["Lib.hx" => pick, "Main.hx" => "function main():Int return Lib.pick(1,2);"], "Lib.hx",
			pick.replace("return a", "return b"));
	}

	/** An edited generic owner invalidates its specialization without discarding unrelated modules. */
	static function genericOwnerAfterRestart():Void {
		var box = "class Box<T> { public var item:T; public function new(item:T) this.item = item; "
			+ "public function offset():Int return 1; }";
		var sources = [
			"Box.hx" => box,
			"Other.hx" => "class Other { public static function answer():Int return 40; }",
			"Payload.hx" => "struct Payload { public var n:Int; public function new(n:Int) this.n = n; }",
			"Main.hx" => "function main():Int return Other.answer() + new Box<Payload>(new Payload(3)).offset();"
		];
		var first = compiler(sources);
		first.compile("Main");
		var whole = save(first, true);
		sources.set("Box.hx", box.replace("return 1", "return 2"));
		for (check in [false, true]) {
			var restarted = loaded([whole], check);
			update(restarted, sources);
			var result = restarted.compile("Main");
			expect(restoredModules(result) > 0, "an edited generic owner discarded all stored modules");
			expect(!result.retyped.contains("Other.answer"), "an edited generic owner retyped an unrelated function");
			expect(run(result) == 42, "a restarted specialization must use the changed body");
			matchesFresh(restarted, result, sources, "generic owner edit after restart");
			var again = loaded([whole, save(restarted, false)], check);
			update(again, sources);
			var unchanged = again.compile("Main");
			expect(unchanged.metrics.retypedFunctions == 0 && sameBytes(result, unchanged),
				"the next restart must retain the updated specialization");
		}
	}

	/** Reordering a generic enum changes the tag of the case used by an unchanged caller. */
	static function genericEnumAfterRestart():Void {
		var sources = [
			"Choice.hx" => "enum Choice<T> { Stop; Take(value:T); }",
			"Main.hx" => "function main():Int { var c:Choice<Int> = Take(42); "
				+ "return switch c { case Take(n): n; case Stop: 0; }; }"
		];
		checkGeneratedTarget(sources, "Choice.hx", "enum Choice<T> { Take(value:T); Stop; }");
	}

	/** The entry module holds the hash helper used by a different module's specialized map. */
	static function sharedHelperAfterEntryEdit():Void {
		var other = "class Other { public static function lookup():Int { var m:Map<Int,Bool> = []; "
			+ "for (i in 0...12) m.set(i,true); return m.exists(8) ? 42 : 1; } }";
		var main = "function main():Int return Other.lookup();";
		checkGeneratedTarget(["Other.hx" => other, "Main.hx" => main], "Main.hx", main + "\n// edit", 0);
		// The source-bound enum method follows the generated helper in the store. Its stale span
		// must not discard the helper. The map methods in the other module must stay cached.
		var mixed = "enum Op { Add; public function run():Int return Other.lookup() + 1; } "
			+ "function main():Int return Op.Add.run();";
		checkGeneratedTarget(["Other.hx" => other, "Main.hx" => mixed], "Main.hx",
			mixed.replace("+ 1;", "+ 2;"), 2);
	}

	/**
	 * A specialization kept from an edited module comes back with the functions typing it made (function adapters, lambdas) and
	 * the environment objects they own, which its IR constructs.
	 */
	static function specializationHelpersAfterModuleEdit():Void {
		var kind =
			"class Kind<V> { final value:V; final compare:(V, V) -> Bool; public var erased:Null<(V, V) -> Dynamic>; "
			+ "function new(value:V, @:escaping compare:(V, V) -> Bool) { this.value = value; this.compare = compare; } "
			+ "public function check():Bool return compare(value, value); "
			+ "public static function input<T>(value:T, @:escaping compare:(T, T) -> Bool):Kind<T> { "
			+ "var twice = (left:T, right:T) -> compare(left, right) && compare(right, left); "
			+ "var made = new Kind<T>(value, twice); made.erased = compare; return made; } "
			+ "public static function other():Int return 1; }";
		checkGeneratedTarget([
			"Kind.hx" => kind,
			"Main.hx" => "function main():Int return Kind.input(\"a\", (a:String, b:String) -> a == b).check() "
				+ "? 40 + Kind.other() : 0;"
		], "Kind.hx", kind.replace("return 1;", "return 2;"));
	}

	/** A kept method can be the only requester of another method. An edit must reach both. */
	static function enumMethodAfterRestart():Void {
		var operation = "enum Operation { Add; public function offset():Int return 1; "
			+ "public function apply(n:Int):Int return n + this.offset(); }";
		var sources = ["Operation.hx" => operation, "Main.hx" => "function main():Int return Operation.Add.apply(40);"];
		var first = compiler(sources), built = first.compile("Main"), whole = save(first, true);
		for (check in [false, true]) {
			var restarted = loaded([whole], check);
			update(restarted, sources);
			var unchanged = restarted.compile("Main");
			expect(unchanged.metrics.retypedFunctions == 0 && sameBytes(built, unchanged),
				"an unchanged restart must retain the enum method and its dependency");
			var edited = sources.copy();
			edited.set("Operation.hx", operation.replace("return 1", "return 2"));
			update(restarted, edited);
			var changed = restarted.compile("Main");
			expect(run(changed) == 42, "a changed enum method must invalidate its cached caller");
			matchesFresh(restarted, changed, edited, "enum method edit after restart");
		}
	}

	/**
	 * An enum implementing `Equatable`/`Hashable`/`Comparable` with custom methods — including a non-standalone `equals`
	 * using a generic owner (`Map<String, Val>`) and a reflected field holding the enum — must reuse its `$enum-equals:`,
	 * `$hash$value$equality:`, `$compare$value:` and `$enum-custom:` helpers with zero retyping on unchanged restarts,
	 * re-request the generic owner when the sole caller is edited, and invalidate cleanly on custom method edits.
	 */
	static function enumCustomConformanceAfterRestart():Void {
		var val = "enum Val implements Equatable implements Hashable implements Comparable {\n"
			+ "\tEmpty;\n"
			+ "\tRecord(fields:Map<String, Val>);\n"
			+ "\tpublic function equals(other:Val):Bool {\n"
			+ "\t\treturn switch [this, other] {\n"
			+ "\t\t\tcase [Empty, Empty]: true;\n"
			+ "\t\t\tcase [Record(a), Record(b)]: a.size() == b.size();\n"
			+ "\t\t\tdefault: false;\n"
			+ "\t\t};\n"
			+ "\t}\n"
			+ "\tpublic function hash():Int return switch this { case Empty: 7; case Record(m): m.size(); };\n"
			+ "\tpublic function compare(other:Val):Int return this.hash() - other.hash();\n"
			+ "}";
		var holder = "class Holder { public var val:Val; public function new(v:Val) val = v; }";
		var main = "function main():Int {\n"
			+ "\tvar h = new Holder(Val.Empty);\n"
			+ "\tvar same = h.val == Val.Empty;\n"
			+ "\tvar hval = std.Hashing.hash(h.val);\n"
			+ "\tvar ord = std.Comparison.compare(h.val, Val.Empty);\n"
			+ "\treturn same && ord == 0 ? hval + 34 : 0;\n"
			+ "}";
		var sources = ["Val.hx" => val, "Holder.hx" => holder, "Main.hx" => main];
		var first = compiler(sources), built = first.compile("Main"), whole = save(first, true);
		expect(run(built) == 41, "initial custom enum conformance build must return 41");
		for (check in [false, true]) {
			var restarted = loaded([whole], check);
			update(restarted, sources);
			var unchanged = restarted.compile("Main");
			expect(unchanged.metrics.retypedFunctions == 0 && sameBytes(built, unchanged),
				'unchanged restart (check=$check) retyped ${unchanged.metrics.retypedFunctions} functions (${unchanged.retyped.join(", ")}) for custom enum conformance');

			// Editing the sole caller while keeping `==` / `hash` / `compare` must retain/re-request `Map<String, Val>`.
			var callerEdited = sources.copy();
			callerEdited.set("Main.hx", main.replace("hval + 34", "hval + 35"));
			update(restarted, callerEdited);
			var afterCallerEdit = restarted.compile("Main");
			expect(run(afterCallerEdit) == 42, 'sole-caller edit (check=$check) must return 42');
			matchesFresh(restarted, afterCallerEdit, callerEdited,
				'custom enum conformance sole-caller edit (check=$check)');

			// Editing the custom `hash` / `equals` body must invalidate the generated conformance helpers.
			var methodEdited = callerEdited.copy();
			methodEdited.set("Val.hx", val.replace("case Empty: 7", "case Empty: 10"));
			update(restarted, methodEdited);
			var afterMethodEdit = restarted.compile("Main");
			expect(run(afterMethodEdit) == 45, 'custom enum method edit (check=$check) must return 45');
			matchesFresh(restarted, afterMethodEdit, methodEdited,
				'custom enum conformance method edit (check=$check)');

			// Removing the custom `equals` switches back to synthesized equality; removing calls drops the helpers.
			var removedCalls = methodEdited.copy();
			removedCalls.set("Main.hx", "function main():Int return 42;");
			update(restarted, removedCalls);
			var afterRemovedCalls = restarted.compile("Main");
			expect(run(afterRemovedCalls) == 42, 'removed calls (check=$check) must return 42');
			matchesFresh(restarted, afterRemovedCalls, removedCalls,
				'custom enum conformance removed calls (check=$check)');
		}
	}

	static function checkGeneratedTarget(sources:Map<String, String>, path:String, editedSource:String,
			?maxRetyped:Int, editedFunction:String = "Main.main", ?maxParsed:Int):Void {
		var first = compiler(sources);
		first.livePatching = false;
		first.compile("Main", null, false);
		var whole = save(first, true);
		sources.set(path, editedSource);
		var fresh = compiler(sources);
		fresh.livePatching = false;
		var expected = fresh.compile("Main", null, false);
		for (check in [true, false]) {
			var restarted = loaded([whole], check);
			restarted.livePatching = false;
			update(restarted, sources);
			var edited = restarted.compile("Main", null, false);
			if (!check && maxParsed != null)
				expect(edited.metrics.modulesParsed <= maxParsed,
					'editing $editedFunction loaded ${edited.metrics.modulesParsed} modules');
			if (maxRetyped != null) {
				expect(edited.retyped.length <= maxRetyped,
					'editing $editedFunction retyped unrelated functions: ${edited.retyped.join(",")}');
				for (name in edited.retyped)
					expect(name == editedFunction
						|| (editedFunction == "Main.main"
						&& name.startsWith(EnumConformanceMethods.PREFIX)),
						'editing $editedFunction unexpectedly retyped $name');
			}
			expect(restoredModules(edited) > 0 && sameBytes(expected, edited),
				'an unchanged caller must keep its generated target after editing $path (checkReuse=$check)');
		}
	}

	static function editsAfterRestart():Void {
		var sources = ["Lib.hx" => LIB, "Main.hx" => MAIN];
		var first = compiler(sources);
		var built = first.compile("Main");
		expect(run(built) == 5, "the first build runs");
		expect(!warnings(first, built).isEmpty(), "the first build warns");
		var whole = save(first, true);

		// The body of a function whose result is inferred: its callers are typed again, as in the live session.
		var restarted = loaded([whole]);
		update(restarted, sources);
		sources.set("Lib.hx", LIB.replace("return 1", "return 2"));
		update(restarted, sources);
		var edited = restarted.compile("Main");
		expect(run(edited) == 7, "the edit after a restart runs");
		expect(restoredModules(edited) > 0, "the edited build after a restart restored no module");
		expect(edited.metrics.retypedFunctions > 0, "the edit after a restart typed nothing again");
		matchesFresh(restarted, edited, sources, "the body edit after a restart");

		// A signature edit in the same session, then a restart from the whole store and the segment the edits wrote.
		sources.set("Lib.hx",
			(sources.get("Lib.hx") ?? "").replace("twice(x:Int):Int return x * 2", "twice(x:Int):Int return x * 3"));
		update(restarted, sources);
		var again = restarted.compile("Main");
		expect(run(again) == 9, "the second edit runs");
		matchesFresh(restarted, again, sources, "the second edit");
		var segment = save(restarted, false);
		var twice = loaded([whole, segment]);
		update(twice, sources);
		var rebuilt = twice.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0,
			'the restart from two segments typed ${rebuilt.metrics.retypedFunctions} functions again');
		matchesFresh(twice, rebuilt, sources, "the restart from two segments");
	}

	/**
	 * An edit after a restart that drops a declaration's lifetime group: the group the store kept for it is gone with it, though the
	 * edited module declares the type still.
	 */
	static function lifetimeGroupDroppedAfterRestart():Void {
		var sources = [
			"Shape.hx" => "@:lifetime(tree) enum Shape { Dot; Line(n:Int); }",
			"Main.hx" => "function main():Int return switch Shape.Line(2) { case Dot: 0; case Line(n): n; }"
		];
		var first = compiler(sources);
		first.compile("Main");
		var restarted = loaded([save(first, true)]);
		update(restarted, sources);
		sources.set("Shape.hx", "enum Shape { Dot; Line(n:Int); }");
		update(restarted, sources);
		var edited = restarted.compile("Main");
		expect(run(edited) == 2, "the build dropping a lifetime group after a restart runs");
		expect(restoredModules(edited) > 0, "the build dropping a lifetime group after a restart restored no module");
		matchesFresh(restarted, edited, sources, "the build dropping a lifetime group after a restart");
	}

	/**
	 * Persisted `ModuleOutline`s match fresh parses (verified by `--check-reuse`), produce identical `ModuleNames` and `offeredKey`
	 * digests without an AST, and fall back to parsing when a new module enters the program under a recorded resolution read.
	 */
	static function outlinesMatchParsesAndTrackNewModules():Void {
		var sources = ["Lib.hx" => LIB, "Main.hx" => MAIN];
		var first = compiler(sources);
		first.compile("Main");
		var whole = save(first, true);

		// `--check-reuse` compares every restored `ModuleOutline` against a fresh parse in `ensureParsedForAssembly`.
		var checked = loaded([whole], true);
		update(checked, sources);
		var mainState = checked.state.modules.get("Main");
		if (mainState == null)
			throw "Main module loaded";
		var outline = checked.state.storedModules.restoreOutline(mainState);
		if (outline == null)
			throw "Main outline persisted in query store";
		var rebuilt = checked.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0, "checked restart typed nothing again");
		var parsedMain = checked.state.modules.get("Main");
		if (parsedMain == null || parsedMain.ast == null)
			throw "Main parsed for assembly";
		var fromAst = new ModuleNames("Main", parsedMain.parsedAst()),
			fromOutline = ModuleNames.fromOutline("Main", outline);
		expect(ModuleNames.same(fromAst, fromOutline), "ModuleNames.fromOutline matches AST");
		expect(ModuleNames.sameOffered(fromAst, fromOutline), "ModuleNames.fromOutline offeredKey matches AST");

		// Adding a new module after restart whose name appears in a stored module's `resolutionReads` invalidates its outline.
		var util = "package a; class Util {} class Extra { public static function answer():Int return 10; }";
		var caller = "import a.Util; function main():Int return Extra.answer();";
		var baseSources = ["a/Util.hx" => util, "Main.hx" => caller];
		var session1 = compiler(baseSources);
		var built1 = session1.compile("Main");
		expect(run(built1) == 10, "before adding Extra, a.Util.Extra is used");
		expect(!built1.moduleNames.contains("Extra"), "Extra is not in the first build");
		var store1 = save(session1, true);

		var session2 = loaded([store1]);
		var withExtra = [
			"a/Util.hx" => util,
			"Extra.hx" => "class Extra { public static function answer():Int return 42; }",
			"Main.hx" => caller
		];
		update(session2, withExtra);
		var built2 = session2.compile("Main");
		expect(built2.moduleNames.contains("Extra"), "after adding Extra on restart, Main's outline re-resolves Extra");
		matchesFresh(session2, built2, withExtra, "adding a module on restart");

		// Outline-backed `SessionState.executableEntryPoint` and `StaticExtensionTable.build` match fresh parses without ASTs.
		var extSources = [
			"Ext.hx"
				=> "class Ext { public static function bump(x:Int):Int return x + 1; } function addTwo(x:Int):Int return x + 2;",
			"Box.hx" => "@:using(Ext) class Box { public var v:Int; public function new(v:Int) this.v = v; }",
			"Main.hx"
				=> "using Ext; class Main { public static function main():Int { var b = new Box(4); return b.v.bump().addTwo(); } }"
		];
		var extSession1 = compiler(extSources);
		var extBuilt1 = extSession1.compile("Main");
		expect(new IrInterpreter(extBuilt1.ir).run("Main.main") == 7, "using and @:using program runs");
		var extStore = save(extSession1, true);

		var extSession2 = loaded([extStore], true);
		update(extSession2, extSources);
		var extNames = ["Ext", "Box", "Main"];
		for (name in extNames) {
			var mod = extSession2.state.modules.get(name);
			if (mod == null)
				throw '$name missing on restart';
			expect(mod.ast == null, '$name starts unparsed on restart');
			mod.outline = extSession2.state.storedModules.restoreOutline(mod);
			expect(mod.outline != null, '$name outline restored');
		}
		expect(extSession2.state.executableEntryPoint("Main") == "Main.main",
			"executableEntryPoint reads outline without AST");
		var outlineTable = StaticExtensionTable.build(extSession2.state.modules, extNames);
		var astTable = StaticExtensionTable.build(extSession1.state.modules, extNames);
		expect(outlineTable.digest(extNames) == astTable.digest(extNames),
			"StaticExtensionTable.build from outlines matches ASTs");
		for (name in extNames) {
			var mod = extSession2.state.modules.get(name);
			if (mod != null)
				mod.outline = null;
		}
		var extBuilt2 = extSession2.compile("Main");
		expect(extBuilt2.metrics.retypedFunctions == 0, "checked using restart typed nothing again");
		expect(sameBytes(extBuilt1, extBuilt2), "checked using restart wrote identical bytes");
	}

	/**
	 * Per-module source `ModuleTypedDeclarations` (ADR 0025, F5.1) persist classes, enums and interfaces across restarts,
	 * match fresh typing under `--check-reuse` and shifted ids, leave `module-units` unchanged on a no-op restart, and
	 * update cleanly when declarations change across segments.
	 */
	static function sourceDeclarationsPersistAndMatchTyping():Void {
		var model = "interface Named { public function label():String; } "
			+ "interface Described extends Named { public function weight():Int; } "
			+ "enum Shape { Circle(r:Int); Rect(w:Int, h:Int); } "
			+ "class Counter { public var n:Int = 1; public function new() {} } "
			+ "class Item implements Described { public var count:Int = 1; public function new() {} "
			+ "public function label():String return \"item\"; "
			+ "public function weight():Int return count * 2; }";
		var mainSource =
			"import Model; function main():Int { var item = new Item(); var c = new Counter(); var shape = Circle(3); "
			+ "var area = switch shape { case Circle(r): r * r; case Rect(w, h): w * h; }; return item.weight() + c.n + area; }";
		var sources = ["Model.hx" => model, "Main.hx" => mainSource];
		var first = compiler(sources);
		var built = first.compile("Main");
		expect(run(built) == 12, "source declarations first build runs");
		var whole = save(first, true);

		var restarted = loaded([whole], true);
		update(restarted, sources);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0, "source declarations restart typed nothing again");
		expect(sameBytes(built, rebuilt), "source declarations restart wrote identical bytes");
		var modelState = restarted.state.modules.get("Model");
		if (modelState == null)
			throw "Model missing on restart";
		var decls = modelState.typedDeclarations;
		if (decls == null)
			throw "Model typedDeclarations not restored";
		expect(decls.classes.length == 2 && decls.classes[0].name == "Counter" && decls.classes[1].name == "Item",
			"Model restored Counter and Item class headers");
		expect(decls.classes[1].fields.length == 1 && decls.classes[1].fields[0].name == "count",
			"Item restored count field header");
		expect(decls.classes[1].interfaces.contains("Described"), "Item restored Described interface");
		expect(decls.enums.length == 1 && decls.enums[0].name == "Shape" && decls.enums[0].cases.length == 2,
			"Model restored Shape enum header");
		expect(decls.interfaces.length == 2, "Model restored Named and Described interface headers");
		restarted.state.storedModules.capture(restarted.state);
		expect(!restarted.state.queries.changedKinds().contains("module-units"),
			"source declarations restart left module-units unchanged");

		// Edit a declaration after restart, save an incremental segment, and restart from two segments under `--check-reuse`.
		var editedModel = model.replace("public function new() {}",
			"public var bonus:Int; public function new() { bonus = 4; }");
		var editedMain = mainSource.replace("item.weight() + c.n + area", "item.weight() + item.bonus + c.n + area");
		var editedSources = ["Model.hx" => editedModel, "Main.hx" => editedMain];
		var editing = loaded([whole]);
		update(editing, editedSources);
		var edited = editing.compile("Main");
		expect(run(edited) == 16, "edited declaration build runs");
		matchesFresh(editing, edited, editedSources, "edited declaration after restart");
		var segment = save(editing, false);

		var twice = loaded([whole, segment], true);
		update(twice, editedSources);
		var rebuiltEdited = twice.compile("Main");
		expect(rebuiltEdited.metrics.retypedFunctions == 0, "two-segment declaration restart typed nothing again");
		var updatedModel = twice.state.modules.get("Model");
		expect(updatedModel != null && updatedModel.typedDeclarations != null
			&& updatedModel.typedDeclarations.classes.length == 2
			&& updatedModel.typedDeclarations.classes[1].fields.length == 2,
			"two-segment restart restored updated Item fields");
		matchesFresh(twice, rebuiltEdited, editedSources, "two-segment declaration restart");
	}

	/**
	 * A restarted 1-file body-only edit (ADR 0025, F5.3) skips `DeclarationPrints.update` for unchanged restored modules and
	 * passes restored `ModuleTypedDeclarations` as partial `keptTyped` to `ProgramTyper`, matching a fresh build both with and
	 * without `--check-reuse`.
	 */
	static function bodyOnlyEditAfterRestartReusesUnchangedDeclarations():Void {
		var model = "interface Described { function weight():Int; }\n"
			+ "enum Shape { Circle(r:Int); Square(s:Int); }\n"
			+ "struct Vec { public var x:Int; public var y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } }\n"
			+ "class Config {\n"
			+ "  public static var BASE:Int = 10 + 5;\n"
			+ "  public var factor:Int;\n"
			+ "  public function new(f:Int) { factor = f; }\n"
			+ "}\n"
			+ "class Item implements Described {\n"
			+ "  public var count:Int;\n"
			+ "  public function new(c:Int) { count = c; }\n"
			+ "  public function weight():Int return count * 2;\n"
			+ "}\n";
		var mainSource = "import Model;\n"
			+ "function compute(item:Described, v:Vec, s:Shape):Int {\n"
			+ "  var area = switch s { case Circle(r): r * r; case Square(n): n; };\n"
			+ "  return Config.BASE + item.weight() + v.x + v.y + area;\n"
			+ "}\n"
			+ "function main():Int {\n"
			+ "  var cfg = new Config(2);\n"
			+ "  return compute(new Item(cfg.factor), new Vec(1, 2), Shape.Circle(3));\n"
			+ "}\n";
		var sources = ["Model.hx" => model, "Main.hx" => mainSource];
		var first = compiler(sources);
		var built = first.compile("Main");
		expect(run(built) == 16, "body-only restart test initial build runs");
		var whole = save(first, true);

		var editedMain = mainSource.replace("return Config.BASE", "var delta = 4;\n  return delta + Config.BASE");
		var editedSources = ["Model.hx" => model, "Main.hx" => editedMain];

		// Plain restart (exercises skipped DeclarationPrints.update + partial keptTyped).
		var plain = loaded([whole], false);
		update(plain, editedSources);
		var plainResult = plain.compile("Main");
		expect(run(plainResult) == 20, "plain restarted body-only edit runs");
		expect(restoredModules(plainResult) > 0, "plain restarted body-only edit restored unchanged modules");
		matchesFresh(plain, plainResult, editedSources, "plain restarted body-only edit");

		// Checked restart (exercises partial keptTyped verified under --check-reuse + --shift-store-ids).
		var checked = loaded([whole], true);
		update(checked, editedSources);
		var checkedResult = checked.compile("Main");
		expect(run(checkedResult) == 20, "checked restarted body-only edit runs");
		matchesFresh(checked, checkedResult, editedSources, "checked restarted body-only edit");
	}

	/**
	 * A store written by `analyze` (`haxeon check --no-output`) records `irPending` units and stripped static initializers
	 * with empty `irGeneration`. Reloading that store for a lowering `compile` must neither crash on stripped static
	 * initializers (`Null access .expression`), nor drop demanded bodies, nor fail when `typeReachedBodies` promotes an
	 * inferred function whose signature is already `Known(...)`.
	 */
	static function checkThenBuildAfterRestart():Void {
		var libSource = "class Lib { public var x:Int; public function new(x) { this.x = x; } }";
		var mainSource = "class Config { public static var BASE:Int = Math.trunc(Math.floor(40.5)); } "
			+ "function main():Int { var l = new Lib(2); return Config.BASE + l.x; }";
		var first = new Compiler("stdlib");
		first.update("Lib.hx", libSource);
		first.update("Main.hx", mainSource);
		first.analyze("Main");
		var whole = save(first, true);

		var rebuilt = loaded([whole], false);
		rebuilt.update("Lib.hx", libSource);
		rebuilt.update("Main.hx", mainSource);
		var result = rebuilt.compile("Main");
		expect(run(result) == 2, "check -> restart -> build runs with inferred constructor");
		matchesFresh(rebuilt, result, ["Lib.hx" => libSource, "Main.hx" => mainSource], "check -> restart -> build");
		// A second restart after lowering must settle cleanly with zero retyped functions (`irPending` cleared).
		var wholeAfterBuild = save(rebuilt, true);
		var settled = loaded([wholeAfterBuild], false);
		settled.update("Lib.hx", libSource);
		settled.update("Main.hx", mainSource);
		var settledResult = settled.compile("Main");
		expect(settledResult.metrics.retypedFunctions == 0,
			'check -> build -> build retyped ${settledResult.metrics.retypedFunctions} functions');

		var editedMain = "class Config { public static var BASE:Int = Math.trunc(Math.floor(40.5)); } "
			+ "function main():Int { var l = new Lib(8); return Config.BASE + l.x; }";
		var rebuiltEdited = loaded([whole], false);
		rebuiltEdited.update("Lib.hx", libSource);
		rebuiltEdited.update("Main.hx", editedMain);
		var editedResult = rebuiltEdited.compile("Main");
		expect(run(editedResult) == 8, "check -> restart -> edit -> build runs with inferred constructor");
		matchesFresh(rebuiltEdited, editedResult, ["Lib.hx" => libSource, "Main.hx" => editedMain],
			"check -> restart -> edit -> build");
	}

	/**
	 * When an edited module shares an `__init$partN` chunk with an unchanged restored class that has a stripped static
	 * initializer, restarting and editing the static initializer must regenerate the chunk with the new value (neither
	 * returning stale IR nor crashing with `Null access .expression`).
	 */
	static function mixedStaticInitializerChunkEditAfterRestart():Void {
		var aSource = "class A { public static var A1:Int = Math.trunc(Math.floor(10.5)); }";
		var editedV1 = "class Edited { public static var VAL:Int = Math.trunc(Math.floor(1.5)); }";
		var editedV2 = "class Edited { public static var VAL:Int = Math.trunc(Math.floor(9.5)); }";
		var mainSource = "function main():Int return A.A1 + Edited.VAL;";
		var sourcesV1 = ["A.hx" => aSource, "Edited.hx" => editedV1, "Main.hx" => mainSource];
		var sourcesV2 = ["A.hx" => aSource, "Edited.hx" => editedV2, "Main.hx" => mainSource];

		var first = compiler(sourcesV1);
		var built1 = first.compile("Main");
		var whole = save(first, true);

		var restarted = loaded([whole], false);
		update(restarted, sourcesV2);
		var built2 = restarted.compile("Main");
		expect(!sameBytes(built1, built2), "mixed static-init chunk edit after restart must not return stale bytes");
		matchesFresh(restarted, built2, sourcesV2, "mixed static-init chunk edit after restart");

		// Removing a static initializer from an edited module sharing a chunk must also regenerate the chunk cleanly.
		var editedRemoved = "class Edited { public static function val():Int return 7; }";
		var mainRemoved = "function main():Int return A.A1 + Edited.val();";
		var sourcesRemoved = ["A.hx" => aSource, "Edited.hx" => editedRemoved, "Main.hx" => mainRemoved];
		var restartedRemoved = loaded([whole], false);
		update(restartedRemoved, sourcesRemoved);
		var builtRemoved = restartedRemoved.compile("Main");
		matchesFresh(restartedRemoved, builtRemoved, sourcesRemoved, "removed static initializer after restart");
	}

	/**
	 * On a lazy restart, a body-only edit can flip an anonymous structure's openness (ADR 0040) after typing a kept
	 * module whose static initializer was restored stripped (`hasStoredInitializer: true, initializer: null`). The
	 * fallback retype must materialize the full canonical program and evict stripped static initializers so boot IR
	 * regenerates cleanly with the open structure layout.
	 */
	static function structureFlipWithStrippedStaticInitAfterRestart():Void {
		var cfgSource = "class Cfg { public static var P:{x:Int} = {x: 10}; }";
		var mainV1 = "function main():Int return Cfg.P.x;";
		var mainV2 = "function main():Int { var d:Dynamic = Cfg.P; return runtime.DynamicAccess.field(d, \"x\"); }";
		var sourcesV1 = ["Cfg.hx" => cfgSource, "Main.hx" => mainV1];
		var sourcesV2 = ["Cfg.hx" => cfgSource, "Main.hx" => mainV2];

		var first = compiler(sourcesV1);
		first.compile("Main");
		var whole = save(first, true);

		var restarted = loaded([whole], false);
		update(restarted, sourcesV2);
		var built2 = restarted.compile("Main");
		matchesFresh(restarted, built2, sourcesV2, "structure flip with stripped static init after lazy restart");
	}

	/**
	 * A library method with a value-type default has a dispatch entry (`DefaultArguments`), made only when the method is typed. A
	 * build that creates the class and never calls the method stores the entry's header alone; when an edit after a restart reaches
	 * it, the method is typed again for it, so the entry is neither missing from the class's methods nor from the program.
	 */
	static function reachedDefaultArgumentMethodAfterRestart():Void {
		var text = "class Text { var length = 0; public function new() {} "
			+ "public function add(count:Int, times:Int = 1):Text { length += count * times; return this; } "
			+ "public function size():Int return length; }";
		function build(target:Compiler, main:String):compiler.Compiler.CompileResult {
			target.update("Text.hx", text, null, null, true);
			target.update("Main.hx", main);
			return target.compile("Main");
		}
		for (after in [
			"function main():Int return new Text().add(3).add(2, 2).size();",
			"function main():Int { var add = new Text().add; return add(7, 1).size(); }",
			"function main():Int { var text:Dynamic = new Text(); return runtime.DynamicAccess.field(text, 'length'); }"
		]) {
			var fresh = build(compiler([]), after);
			// The interpreter has no reflection.
			if (!after.contains("DynamicAccess"))
				expect(run(fresh) == 7, "a method with a default argument runs");
			for (checkReuse in [false, true]) {
				var first = compiler([]);
				build(first, "function main():Int return new Text().size();");
				var whole = save(first, true),
					restarted = loaded([whole], checkReuse),
					built = build(restarted, after);
				expect(sameBytes(fresh, built),
					'reaching a default-argument method after a restart wrote other bytes than a fresh build: $after');
				var again = build(loaded([whole, save(restarted, false)], checkReuse), after);
				expect(sameBytes(fresh, again), 'a second restart wrote other bytes than a fresh build: $after');
				expect(again.metrics.retypedFunctions == 0 && again.metrics.factsMoved == 0,
					'a second restart typed ${again.metrics.retypedFunctions} functions and moved ${again.metrics.factsMoved} facts: $after');
			}
		}
	}

	/**
	 * A parameter whose type an abstract's member leaves to its body or default is inferred when a caller first asks, or known from
	 * the store after a restart. What the caller read is the same either way, so a restart with no edit moves no fact.
	 */
	static function inferredAbstractMemberKeepsReadsAfterRestart():Void {
		for (parameter in ["n:Int = 7", "n = 7", "n"])
			for (owner in ["class Holder", "@:generic class Holder<T>"]) {
				var argument = parameter == "n" ? "7" : "",
					created = owner.endsWith("<T>") ? "Holder<Int>" : "Holder",
					sources = [
						"Column.hx"
							=> "class Store { public var n = 0; public function new() {} public function add(v:Int):Void n += v; }\n"
							+ "abstract Column(Store) { public inline function new() this = new Store(); "
							+ 'public inline function grow($parameter):Void this.add(n); public function size():Int return this.n; }',
						"Holder.hx" => '$owner { var column = new Column(); public function new() {} '
							+ 'public function go():Int { column.grow($argument); return column.size(); } }',
						"Main.hx" => 'function main():Int return new $created().go();'
					],
					first = compiler(sources),
					built = first.compile("Main"),
					whole = save(first, true);
				expect(run(built) == 7, "an abstract member with an inferred parameter runs");
				for (checkReuse in [false, true]) {
					var restarted = loaded([whole], checkReuse);
					update(restarted, sources);
					var result = restarted.compile("Main");
					expect(result.metrics.factsMoved == 0,
						'a restart with no edit moved ${result.metrics.factsMoved} facts: grow($parameter) called from $owner');
					expect(sameBytes(built, result),
						'a restart with no edit wrote other bytes: grow($parameter) called from $owner');
				}
			}
	}

	/**
	 * On a partial-kept warm restart, an unkept flat value struct that embeds a kept flat value struct must resolve
	 * the kept struct's native layout during `prepareNativeLayouts` instead of failing with
	 * `Missing flat or native value record`.
	 */
	static function unkeptFlatStructEmbeddingKeptFlatStructAfterRestart():Void {
		var innerSource = "struct Inner { public final x:Int; public function new(x:Int) this.x = x; }";
		var outerV1 =
			"struct Outer { public final a:Inner; public final b:Int; public function new(a:Inner, b:Int) { this.a = a; this.b = b; } }";
		var outerV2 =
			"struct Outer { public final a:Inner; public final b:Int; public function new(a:Inner, b:Int) { this.a = a; this.b = b + 1; } }";
		var mainSource = "function main():Int { var o = new Outer(new Inner(10), 5); return o.a.x + o.b; }";
		var sourcesV1 = ["Inner.hx" => innerSource, "Outer.hx" => outerV1, "Main.hx" => mainSource];
		var sourcesV2 = ["Inner.hx" => innerSource, "Outer.hx" => outerV2, "Main.hx" => mainSource];

		var first = compiler(sourcesV1);
		first.compile("Main");
		var whole = save(first, true);

		var restarted = loaded([whole], false);
		update(restarted, sourcesV2);
		var built2 = restarted.compile("Main");
		expect(run(built2) == 16, "unkept flat struct embedding kept flat struct returns 16");
		matchesFresh(restarted, built2, sourcesV2, "unkept flat struct embedding kept flat struct after restart");
	}

	/**
	 * When a `packageCode` caller keeps its restored IR referencing a `packageCode` static-only callee as a closure target,
	 * editing the callee before a warm restart (so `StoredModules.restore` skips it) must still select and retype the callee
	 * instead of failing IR verification with `Unknown IR closure target`.
	 */
	static function packageCodeStaticClosureEditAfterRestart():Void {
		var protoV1 = "class Proto { public static function decode(x:Int):Int return x + 1; }";
		var protoV2 = "class Proto { public static function decode(x:Int):Int return x + 2; }";
		var clientSrc = "class Client { public static function apply(fn:Int->Int, x:Int):Int return fn(x); "
			+ "public static function run(x:Int):Int return apply(Proto.decode, x); }";
		var mainSrc = "function main():Int return Client.run(40);";

		var first = new Compiler("stdlib");
		first.update("Proto.hx", protoV1, null, null, true);
		first.update("Client.hx", clientSrc, null, null, true);
		first.update("Main.hx", mainSrc);
		var built1 = first.compile("Main");
		expect(run(built1) == 41, "packageCode static closure initial build returns 41");
		var whole = save(first, true);

		var restarted = loaded([whole], false);
		restarted.update("Proto.hx", protoV2, null, null, true);
		restarted.update("Client.hx", clientSrc, null, null, true);
		restarted.update("Main.hx", mainSrc);
		var built2 = restarted.compile("Main");
		expect(run(built2) == 42, "packageCode static closure warm-restart edit returns 42");
		expect(built2.metrics.retypedFunctions == 1,
			'packageCode static closure warm-restart expected 1 retyped function, got ${built2.metrics.retypedFunctions}');
		var checked = loaded([whole], true);
		checked.update("Proto.hx", protoV2, null, null, true);
		checked.update("Client.hx", clientSrc, null, null, true);
		checked.update("Main.hx", mainSrc);
		var checkedBuilt = checked.compile("Main");
		expect(run(checkedBuilt) == 42, "packageCode static closure --check-reuse warm-restart returns 42");
	}

	static function manifestTracksEnumConstantUses():Void {
		// A runtime choice stored in an array keeps the enum boxed and its constant global observable.
		var choice = "enum Choice { First; Second; Other(value:String, flag:Bool); Nested(next:Choice); } "
			+ "class Owner { @:noInline public static function value():Int return 1; }";
		var main =
			"import std.process.Environment; import Choice.Owner; function main():Int return Owner.value() + Caller.read(Caller.pick(Environment.arguments().length)[0]);";
		function sources(owner:String, value:String):Map<String, String>
			return [
				"Choice.hx" => owner,
				"Main.hx" => main,
				"Caller.hx"
					=> "class Caller { @:noInline public static function pick(n:Int):Array<Choice> return [n > 0 ? Choice.Other(\"arg\", true) : Choice."
					+ value + "]; "
					+ "@:noInline public static function read(c:Choice):Int return switch c { case First: 1; case Second: 2; case Other(_, _): 3; case Nested(_): 4; }; }"
			];
		var first = compiler(sources(choice, "First"));
		first.compile("Main");
		var store = save(first, true);
		function check(owner:String, value:String, label:String):Void {
			var restarted = loaded([store], true), next = sources(owner, value);
			update(restarted, next);
			var built = restarted.compile("Main");
			matchesFresh(restarted, built, next, label);
		}
		check("// moved\n" + choice, "First", "a clean caller still needs the enum constant");
		check(choice, "Second", "changing the only use replaces the exported enum constant");
		check(choice, 'Other("x", true)', "removing the last use drops the exported enum constant");
	}

	/**
	 * `HlSectionManifest` warm builds with lazy `$shared` globals (`__array_type_of:*`):
	 *   - Direction A: when `$shared` is dirty and a clean section (`CleanNested`) is skipped, re-encoding `$shared`
	 *     must preserve every lazy `$shared` global imported by clean sections.
	 *   - Direction B: when a dirty section introduces a brand-new lazy `$shared` global while `$shared` was clean,
	 *     `$shared` must be marked dirty and re-encoded to export the new global.
	 */
	static function manifestDirtySharedPreservesAndAddsLazyGlobals():Void {
		// Direction A: clean CleanNested imports `$shared.__array_type_of:F64` and 3D `Array(I32)`, dirty Edited dirties `$shared`.
		var cleanNested = "class CleanNested { public static function make(n:Int):Array<Array<Float>> { "
			+ "var outer:Array<Array<Float>> = []; for (i in 0...n) outer.push([i * 1.0, i * 2.0]); return outer; } "
			+ "public static function cube():Array<Array<Array<Int>>> { "
			+ "var c:Array<Array<Array<Int>>> = []; c.push([[1]]); return c; } }";
		var editedV1 = "class Edited { public static var VAL:Int = Math.trunc(Math.floor(1.5)); "
			+ "public static function run():Int return VAL + CleanNested.make(2).length + CleanNested.cube().length; }";
		var editedV2 = "class Edited { public static var VAL:Int = Math.trunc(Math.floor(2.5)); "
			+ "public static function run():Int return VAL + CleanNested.make(2).length + CleanNested.cube().length; }";
		var mainA = "function main():Int return Edited.run();";
		var firstA = compiler(["CleanNested.hx" => cleanNested, "Edited.hx" => editedV1, "Main.hx" => mainA]);
		var builtA1 = firstA.compile("Main");
		HlStaticLink.link(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(builtA1.artifact)).toBytes());
		var wholeA = save(firstA, true);

		var restartA = loaded([wholeA], false);
		update(restartA, ["CleanNested.hx" => cleanNested, "Edited.hx" => editedV2, "Main.hx" => mainA]);
		var builtA2 = restartA.compile("Main");
		HlStaticLink.link(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(builtA2.artifact)).toBytes());
		matchesFresh(restartA, builtA2, ["CleanNested.hx" => cleanNested, "Edited.hx" => editedV2, "Main.hx" => mainA],
			"manifest Direction A warm build");

		// Direction B: dirty Edited adds brand-new `Array<Array<std.bytes.Bytes>>` while `$shared` was initially clean.
		var dirBV1 =
			"class Edited { public static function run(n:Int):Int { var a:Array<Int> = [n]; return a.length; } }";
		var dirBV2 = "class Edited { public static function run(n:Int):Int { "
			+ "var b:Array<Array<std.bytes.Bytes>> = []; b.push([std.bytes.Bytes.alloc(n)]); return b.length; } }";
		var mainB = "function main():Int return Edited.run(1);";
		var firstB = compiler(["Edited.hx" => dirBV1, "Main.hx" => mainB]);
		var builtB1 = firstB.compile("Main");
		HlStaticLink.link(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(builtB1.artifact)).toBytes());
		var wholeB = save(firstB, true);

		var restartB = loaded([wholeB], false);
		update(restartB, ["Edited.hx" => dirBV2, "Main.hx" => mainB]);
		var builtB2 = restartB.compile("Main");
		HlStaticLink.link(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(builtB2.artifact)).toBytes());
		matchesFresh(restartB, builtB2, ["Edited.hx" => dirBV2, "Main.hx" => mainB],
			"manifest Direction B warm build");
	}

	/**
	 * Lines moved in a file whose code others inline leave those others as they are after a restart: only the sections of the
	 * file and of the functions an edit changes are made again.
	 */
	static function movedInlinedDeclarationAfterRestart():Void {
		var lib = "class Lib { public static inline function twice(n:Int):Int { var m = n + n; return m; } "
			+ "public static function own():Int return 1; }",
			sources = [
				"Lib.hx" => lib,
				"Aside.hx"
					=> "class Aside { public static function text(n:Int):String return n > 0 ? 'first' : 'second'; }",
				"User.hx" => "class User { public static function text(n:Int):String "
					+ "return Lib.twice(n) > 3 ? 'third' : 'fourth'; }",
				"Zone.hx"
					=> "class Zone { public static function text(n:Int):String return n > 0 ? 'fifth' : 'sixth'; }",
				"Main.hx"
					=> "function main():Int return Aside.text(1).byteLength() + User.text(2).byteLength() + Zone.text(3).byteLength() "
					+ "+ Lib.own();"
			];
		var first = compiler(sources);
		first.compile("Main");
		var segments = [save(first, true)];

		function rebuilt(text:String, what:String):Int {
			var restarted = loaded(segments), edited = sources.copy();
			edited.set("Lib.hx", text);
			update(restarted, edited);
			var result = restarted.compile("Main");
			matchesFresh(restarted, result, edited, what);
			// Lowered again, or given other indices.
			return result.metrics.moduleFunctions - result.metrics.linkedFunctions + result.metrics.movedFunctions;
		}
		var moved = rebuilt("// one line\n// and another\n" + lib, "a file with moved lines after a restart");
		expect(moved == 0, 'a file with moved lines after a restart made $moved functions of other files again');
		rebuilt(lib.replace("n + n", "n + n + 1"), "an edited inline function after a restart");
	}

	/**
	 * Lines moved above an enum, its methods and a generic function change no declaration, though the generic's specialized body
	 * is made again: a restarted build parses the modules that takes, not the program. A running session builds the same.
	 */
	static function movedDeclarationsStayLazyAfterRestart():Void {
		var lib = "enum Shape { Dot; Box(size:Int); public function area():Int { return switch this { case Dot: 0; "
			+ "case Box(size): size * size; }; } }\n"
			+ "class Lib { public static function pick<T>(a:T, b:T, first:Bool):T { var f = () -> first ? a : b; return f(); } }",
			sources = [
				"Lib.hx" => lib,
				"Near.hx" => "class Near { public static function run():Int "
					+ "return Lib.pick(1, 2, true) + Lib.Shape.Box(3).area(); }",
				"Text.hx"
					=> "class Text { public static function run():Int return Lib.pick('ab', 'c', false).byteLength(); }",
				"Main.hx" => "function main():Int return Near.run() + Text.run();"
			];
		for (index in 0...12)
			sources.set('Far$index.hx', 'class Far$index { public static function run():Int return $index; }');
		sources.set("Main.hx",
			"function main():Int return Near.run() + Text.run()" + [for (index in 0...12) ' + Far$index.run()'].join("")
			+ ";");
		// Built as the driver builds: plain, and with no semantic index, which reads every module.
		function build(target:Compiler):compiler.Compiler.CompileResult {
			target.livePatching = false;
			return target.compile("Main", null, false);
		}
		var first = compiler(sources);
		build(first);
		var segments = [save(first, true)], edited = sources.copy();
		edited.set("Lib.hx", "// one line\n// and another\n" + lib);
		var fresh = build(compiler(edited)), restarted = loaded(segments);
		update(restarted, edited);
		var result = build(restarted);
		expect(sameBytes(fresh, result), "moved declarations after a restart wrote other bytes than a fresh build");
		// The edited module and the two that read its generic at most.
		expect(result.metrics.modulesParsed <= 3,
			'moved declarations after a restart parsed ${result.metrics.modulesParsed} modules');
		first.update("Lib.hx", edited.get("Lib.hx") ?? "");
		expect(sameBytes(fresh, build(first)),
			"moved declarations in a running session wrote other bytes than a fresh build");
	}

	/**
	 * A body edited after a restart that changes whether its function is pure types again what read that answer, in modules the
	 * restart has not loaded too; one that leaves the answers as they are loads what the edited body names alone.
	 */
	static function editedPurityAfterRestart():Void {
		var user = "class Box { public var text:Null<String>; public function new() text = 'a'; }\n"
			+ "@:nullSafety(Strict) class User { public static function run():Int { var box = new Box(); "
			+ "if (box.text != null) { Lib.touch(box); new Made().visit(box); return box.text.byteLength(); } return 0; } }",
			mid = "class Mid { public static function writes(box:User.Box):Void box.text = null;\n"
				+ "public static function reads(box:User.Box):Void { var text = box.text; } }",
			entry = "function main():Int { Mid.writes(new User.Box()); Mid.reads(new User.Box()); return User.run(); }";
		// The edited body is also an interface's default, which a class of another module is given a copy of.
		function touching(body:String, ?visited:String):Map<String, String>
			return [
				"Lib.hx" => 'class Lib { public static function touch(box:User.Box):Void { $body } }\n'
					+ 'interface Visitor { function visit(box:User.Box):Void { ${visited ?? "var seen = box.text;"} } }',
				"Made.hx" => "class Made implements Lib.Visitor { public function new() {} }",
				"Mid.hx" => mid,
				"User.hx" => user,
				"Main.hx" => entry
			];
		function build(target:Compiler):compiler.Compiler.CompileResult {
			target.livePatching = false;
			return target.compile("Main", null, false);
		}
		function rejected(target:Compiler):Bool
			return try {
				build(target);
				false;
			} catch (error:Dynamic) ValueText.of(error).contains("nullable");
		var first = compiler(touching("var text = box.text;"));
		build(first);
		var segments = [save(first, true)];
		function restart(body:String, ?visited:String):Compiler {
			var restarted = loaded(segments);
			update(restarted, touching(body, visited));
			return restarted;
		}
		for (body in ["box.text = null;", "Mid.writes(box);"]) {
			expect(rejected(compiler(touching(body))),
				'a fresh build keeps the narrowing across a call that does "$body"');
			expect(rejected(restart(body)), 'a restarted build keeps the narrowing across a call edited to do "$body"');
		}
		var reads = "var text = box.text;", writes = "box.text = null;";
		expect(rejected(compiler(touching(reads, writes))),
			"a fresh build keeps the narrowing across a default that writes");
		expect(rejected(restart(reads, writes)),
			"a restarted build keeps the narrowing across a default edited to write");
		for (body in ["var text = box.text; var again = text;", "Mid.reads(box);"]) {
			var result = build(restart(body));
			expect(sameBytes(build(compiler(touching(body))), result),
				'a restarted build of "$body" wrote other bytes than a fresh build');
			expect(result.metrics.modulesParsed <= 5,
				'a restarted build of "$body" parsed ${result.metrics.modulesParsed} modules');
		}
	}

	/**
	 * A method that overrides an inherited one without saying so (`override` may be left out) takes away the inherited one's purity: what
	 * read it is typed again, in a running session and after a restart.
	 */
	static function plainOverrideMovesPurity():Void {
		var sources = [
			"Box.hx" => "class Box { public var text:Null<String>; public function new() text = 'a'; }",
			"Base.hx"
				=> "class Base { public function new() {} public function visit(box:Box):Void { var text = box.text; } }",
			"Sub.hx" => "class Sub extends Base { public function other():Int return 1; }",
			"User.hx"
				=> "@:nullSafety(Strict) class User { public static function run(base:Base):Int { var box = new Box(); "
				+ "if (box.text != null) { base.visit(box); return box.text.byteLength(); } return 0; } }",
			"Main.hx" => "function main():Int return User.run(new Sub()) + new Sub().other();"
		];
		function rejected(target:Compiler):Bool {
			target.livePatching = false;
			return try {
				target.compile("Main", null, false);
				false;
			} catch (error:Dynamic) ValueText.of(error).contains("nullable");
		}
		for (modifier in ["", "override "]) {
			var first = compiler(sources), edited = sources.copy();
			expect(!rejected(first), "a pure method keeps the narrowing across a call of it");
			edited.set("Sub.hx", "class Sub extends Base { public function other():Int return 1; "
				+ modifier + "public function visit(box:Box):Void box.text = null; }");
			var restarted = loaded([save(first, true)]);
			update(restarted, edited);
			update(first, edited);
			expect(rejected(compiler(edited)), "a fresh build keeps the narrowing across a call an override can take");
			expect(rejected(first), 'a running session missed an "$modifier" override that writes');
			expect(rejected(restarted), 'a restarted session missed an "$modifier" override that writes');
		}
	}

	/** The warnings of modules a restart does not load, their parse's and their typing's, are those a fresh build gives. */
	static function warningsStandAfterRestart():Void {
		var sources = [
			"Lib.hx"
				=> "class Lib { public static function unused():Int { var left = 1; return 2; } public static function fail():Int throw 1; }",
			"Main.hx" => "function main():Int return Lib.unused() + Lib.fail();"
		];
		var first = compiler(sources);
		first.livePatching = false;
		var built = first.compile("Main", null, false),
			given = warnings(first, built),
			segments = [save(first, true)];
		expect(given.contains("left") && given.contains("non-Exception"), 'the first build warns: $given');
		for (main in [sources.get("Main.hx") ?? "", "function main():Int return Lib.unused() + Lib.fail() + 1;"]) {
			sources.set("Main.hx", main);
			var restarted = loaded(segments);
			restarted.livePatching = false;
			update(restarted, sources);
			var after = warnings(restarted, restarted.compile("Main", null, false));
			expect(after == given, 'a restarted build of "$main" gave other warnings: $after');
		}
	}

	/** A body edited after a restart that calls a function whose result is inferred, in a module the restart has not loaded. */
	static function bodyEditReadsInferredResultAfterRestart():Void {
		var sources = [
			"Lib.hx" => "class Lib { public static function count() return 3; }",
			"Main.hx" => "function main():Int return Lib.count() + 1;"
		];
		var first = compiler(sources);
		first.livePatching = false;
		first.compile("Main", null, false);
		var restarted = loaded([save(first, true)]);
		restarted.livePatching = false;
		sources.set("Main.hx", "function main():Int return Lib.count() + 2;");
		update(restarted, sources);
		var fresh = compiler(sources);
		fresh.livePatching = false;
		expect(sameBytes(fresh.compile("Main", null, false), restarted.compile("Main", null, false)),
			"a restarted body edit calling an inferred result wrote other bytes than a fresh build");
	}

	/**
	 * A function added or given another signature after a restart loads its module and those that read it, and builds or fails as a
	 * fresh build does; one whose change reaches declarations no reader names loads the program, with the same result.
	 */
	static function editedFunctionsStayLazyAfterRestart():Void {
		var lib =
			"class Lib { public static function twice(x:Int):Int return x * 2; public static function count() return 1; }",
			base =
				"class Base { public var n:Int; public function new(n:Int) this.n = n; public function size():Int return n; }",
			box =
				"class Box<T> { public var item:T; public function new(item:T) this.item = item; public function get():T return item; }",
			calls = [for (index in 0...12) ' + Far$index.run()'].join(""),
			sources = [
				"Lib.hx" => lib,
				"Base.hx" => base,
				"Sub.hx" => "class Sub extends Base { public function extra():Int return n + size(); }",
				"Box.hx" => box,
				"Free.hx" => "function helper(x:Int):Int return Lib.twice(x) + 1;",
				"User.hx" => "class User { public static function run():Int { var f = Lib.twice; "
					+ "return new Sub(3).extra() + new Box<Int>(Lib.count()).get() + f(2) + Free.helper(2); } }",
				"Main.hx" => 'function main():Int return User.run()$calls;'
			];
		for (index in 0...12)
			sources.set('Far$index.hx', 'class Far$index { public static function run():Int return $index; }');
		var first = compiler(sources);
		first.livePatching = false;
		first.compile("Main", null, false);
		var segments = [save(first, true)];
		function attempt(target:Compiler):{result:Null<compiler.Compiler.CompileResult>, error:String} {
			target.livePatching = false;
			return try {
				result: target.compile("Main", null, false), error: ""
			} catch (error:Exception)
				{result: null, error: error.message};
		}
		function edit(path:String, text:String, maxParsed:Int):Void {
			var edited = sources.copy();
			edited.set(path, text);
			var restarted = loaded(segments);
			update(restarted, edited);
			var fresh = attempt(compiler(edited)),
				after = attempt(restarted),
				expected = fresh.result,
				result = after.result;
			expect(fresh.error == after.error,
				'"$text" after a restart failed with "${after.error}", and a fresh build with "${fresh.error}"');
			if (expected == null || result == null)
				return;
			expect(sameBytes(expected, result), '"$text" after a restart wrote other bytes than a fresh build');
			expect(result.metrics.modulesParsed <= maxParsed,
				'"$text" after a restart parsed ${result.metrics.modulesParsed} modules');
		}
		function change(text:String, from:String, to:String):String {
			expect(text.contains(from), 'the source has "$from"');
			return text.replace(from, to);
		}
		function add(text:String, member:String):String
			return Needed.present(text.splitOnceLast("}"), "a closing brace").before + member + " }";
		var all = 1000;
		edit("Lib.hx", add(lib, "public static function thrice(x:Int):Int return x * 3;"), 1);
		// Its module and those of the three functions that call it.
		edit("Lib.hx", change(lib, "twice(x:Int)", "twice(x:Int, by:Int = 2)"), 9);
		edit("Lib.hx", change(lib, "twice(x:Int):Int return x * 2", "twice(x:String):Int return 2"), all);
		edit("Lib.hx", change(lib, "count() return 1", "count() return 1.5"), all);
		edit("Lib.hx", change(lib, "public static function twice", "@:pure public static function twice"), all);
		edit("Lib.hx", change(lib, "public static function twice", "static function twice"), all);
		edit("Base.hx", add(base, "public function other():Int return 7;"), 2);
		edit("Base.hx", add(base, "public function extra():Int return 7;"), all);
		edit("Base.hx", change(base, "size():Int return n", "size(by:Int = 1):Int return n * by"), 2);
		edit("Base.hx", change(base, "new(n:Int)", "new(n:Int, label:String)"), all);
		edit("Sub.hx",
			"class Sub extends Base { public function extra():Int return n; public function size():Int return 9; }",
			all);
		edit("Sub.hx",
			"class Sub extends Base { public function new(n:Int) super(n + 1); public function extra():Int return n; }",
			all);
		edit("Box.hx", add(box, "public function count():Int return 1;"), 2);
		edit("Box.hx", change(box, "get():T return item", "get(again:Bool = false):T return item"), all);
		edit("Free.hx", "function helper(x:Int, by:Int = 2):Int return Lib.twice(x) + by;", 9);
	}

	/**
	 * A checked restart of a program that opens a structure shape (ADR 0040) settles on the openings its restored units recorded,
	 * which are those typing finds (`FrontendTypingPhase.verifyRestoredDeclarations`).
	 */
	static function checkedRestartKeepsOpenedStructures():Void {
		var text = "typedef Pair = {x:Int, y:Int};\n"
			+ "class Holder<T> { public var value:T; public function new(value:T) this.value = value; }\n"
			+ "function main():Int { var holder = new Holder<Pair>({x: 20, y: 22}); var view:Holder<Dynamic> = holder; "
			+ "view.value = {x: 1, y: 2}; return holder.value.x + holder.value.y; }";
		var first = new Compiler("stdlib");
		first.livePatching = false;
		first.update("Main.hx", text);
		var built = first.compile("Main");
		var restarted = loaded([save(first, true)], true);
		restarted.livePatching = false;
		restarted.update("Main.hx", text);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0,
			"the checked restart of an opened structure typed functions again");
		expect(sameBytes(built, rebuilt), "the checked restart of an opened structure wrote other bytes");
	}

	/**
	 * A body edit after a restart types the edited function alone in a module that uses static extensions: the module, parsed
	 * again, keeps the static extension key its stored units were typed under (`StoredModules.restore`).
	 */
	static function bodyEditAfterRestartKeepsStaticExtensions():Void {
		var ext = "class Ext { public static function twice(x:Int):Int return x * 2; }";
		var main = "using Ext;\nfunction other():Int return 3.twice();\nfunction main():Int return other() + 1;";
		var first = compiler(["Ext.hx" => ext, "Main.hx" => main]);
		first.compile("Main");
		var restarted = loaded([save(first, true)]);
		var edited = ["Ext.hx" => ext, "Main.hx" => main.replace("other() + 1", "other() + 2")];
		update(restarted, edited);
		var result = restarted.compile("Main");
		expect(run(result) == 8, "the body edit after a restart in a module using static extensions runs");
		expect(result.metrics.retypedFunctions == 1,
			'the body edit after a restart in a module using static extensions typed ${result.metrics.retypedFunctions} functions, where it types 1');
		matchesFresh(restarted, result, edited, "the body edit after a restart in a module using static extensions");
	}

	/** A kept field still exposes its enum to reflection after an edit in another module. */
	static function bodyEditKeepsReflectedEnum():Void {
		var kind = "enum Kind { A; B(value:Int); }";
		var box = "class Box { public var kind:Kind; public function new() kind = A; }";
		var main = "function main():Int { var box = new Box(); return 1; }";
		var sources = ["Kind.hx" => kind, "Box.hx" => box, "Main.hx" => main];
		var first = compiler(sources);
		first.compile("Main", null, false);
		function operations(session:Compiler):Array<String> {
			var module = session.modules.get("Kind");
			if (module == null)
				throw "missing enum module";
			var names = [for (name in module.units.typedNames()) if (name.startsWith("$enum-")) name];
			std.Comparison.sort(names);
			return names;
		}
		var expected = operations(first);
		expect(expected.length >= 2, "the enum field needs reflection and parameter helpers");
		var restarted = loaded([save(first, true)]);
		var edited = sources.copy();
		edited.set("Main.hx", main.replace("return 1", "return 2"));
		update(restarted, edited);
		var result = restarted.compile("Main", null, false);
		expect(operations(restarted).join(",") == expected.join(","), "a kept field retains its enum operations");
		matchesFresh(restarted, result, edited, "a body edit with a kept enum field");
	}

	/**
	 * The store's pipeline snapshot renders every interface contract. A typedef that reaches itself has a cyclic field graph,
	 * which rendering the contract as a value followed until the stack overflowed, so no store was written.
	 */
	static function recursiveInterfaceContractPersists():Void {
		var text = "typedef Node = {next:Null<Node>, size:Int};\n"
			+ "interface Visitor { function visit(node:Node):Int; }\n"
			+ "class Size implements Visitor { public function new() {} public function visit(node:Node):Int return node.size; }\n"
			+ "function main():Int { var visitor:Visitor = new Size(); return visitor.visit({next: null, size: 3}); }";
		var first = compiler(["Main.hx" => text]);
		first.livePatching = false;
		var built = first.compile("Main");
		var restarted = loaded([save(first, true)], true);
		restarted.livePatching = false;
		restarted.update("Main.hx", text);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0 && sameBytes(built, rebuilt),
			"a recursive interface contract must restart from the store as built");
	}

	/**
	 * A shared helper (here the one making a case from Dynamic parameters) opens its payload's structure, and no typing of a later
	 * build asks for it while the function using it is kept: the structure must stay open, as in a fresh build.
	 */
	static function restartKeepsKeptHelperOpenings():Void {
		var shape = "enum Shape { At(point:{x:Int, y:Int}); Nothing; }";
		var make = "class Make { public static function shape():Shape { var all:Enum<Shape> = Shape; "
			+ "return runtime.EnumOf.createEnum(all, \"Nothing\"); } }";
		var main = "function main():Int return switch Make.shape() { case At(point): point.x; case Nothing: 1; };";
		var sources = ["Shape.hx" => shape, "Make.hx" => make, "Main.hx" => main];
		var first = compiler(sources);
		first.livePatching = false;
		var built = first.compile("Main");
		var whole = save(first, true);
		var restarted = loaded([whole], true);
		restarted.livePatching = false;
		update(restarted, sources);
		var rebuilt = restarted.compile("Main");
		expect(rebuilt.metrics.retypedFunctions == 0 && sameBytes(built, rebuilt),
			"a checked restart must keep the structures a kept helper opens");
		var edited = sources.copy();
		edited.set("Main.hx", main.replace("case Nothing: 1", "case Nothing: 2"));
		var fresh = compiler(edited);
		fresh.livePatching = false;
		var expected = fresh.compile("Main");
		for (check in [true, false]) {
			var next = loaded([whole], check);
			next.livePatching = false;
			update(next, edited);
			var result = next.compile("Main");
			expect(result.retyped.length == 1 && sameBytes(expected, result),
				'an edit beside a kept helper must keep its structures open (checkReuse=$check)');
		}
	}

	/**
	 * Restarted lowering builds (`haxeon build`, `indexSemantics = false`) keep unchanged store-restored modules header-only
	 * across lazy edits, eager static-initializer fallbacks, warm follow-up builds, late demand-body retries, eager unit
	 * lowering with shared helpers and generic specializations, and purity invalidations, while upgrading cleanly on body reads
	 * and matching fresh builds byte-for-byte.
	 */
	static function restartedBuildHeaderOnly():Void {
		var item = "struct Item implements Equatable implements Hashable { public final id:Int; }";
		var box = "class Box<T> { public var value:T; public function new(v:T) { value = v; } "
			+ "public function get():T { return value; } }";
		var other = "class Other { public static function keep(x:Int):Int { var n = x + 1; return n * 2; } }";
		var config = "class Config { public static var BASE:Int = Math.trunc(Math.floor(10.5)); }";
		var widget = "class Widget { public static var FACTOR:Int = Math.trunc(Math.floor(3.5)); "
			+ "public static function scale(x:Int):Int { return x * FACTOR; } }";
		var helper = "class Helper { public static var log:Int = 0; "
			+ "public static function touch():Int { return 1; } }";
		var watcher = "class Watcher { public static function observe(x:Int):Int { return Helper.touch() + x; } }";
		var lib = "import std.Hashing;\nclass Lib {\n"
			+ "\tpublic static function used(x:Int):Int { return Other.keep(x); }\n"
			+ "\tpublic static function unused(a:Item, b:Item):Int { "
			+ "var boxed = new Box<Item>(a); return boxed.get() == b ? Hashing.hash(a) + 7 : 9; }\n"
			+ "}";
		var main = "function main():Int { "
			+ "return Config.BASE + Widget.scale(2) + Lib.used(3) + Watcher.observe(1); }";
		var sources = [
			"Item.hx" => item,
			"Box.hx" => box,
			"Other.hx" => other,
			"Config.hx" => config,
			"Widget.hx" => widget,
			"Helper.hx" => helper,
			"Watcher.hx" => watcher,
			"Lib.hx" => lib,
			"Main.hx" => main
		];
		function freshBuild(files:Map<String, String>, eager:Bool):compiler.Compiler.CompileResult {
			var fresh = compiler(files);
			fresh.livePatching = false;
			fresh.eagerUnitLowering = eager;
			return fresh.compile("Main", null, false);
		}
		var first = compiler(sources);
		first.livePatching = false;
		var initialResult = first.compile("Main", null, false);
		expect(run(initialResult) == 10, "restartedBuildHeaderOnly initial build runs");
		var whole = save(first, true);

		// 1. Lazy 1-line edit in Main.hx: unchanged modules stay unparsed or header-only across build 1 and warm build 2.
		var lazyEdited = sources.copy();
		lazyEdited.set("Main.hx", main.replace("Watcher.observe(1)", "Watcher.observe(2)"));
		var lazySession = loaded([whole], false);
		lazySession.livePatching = false;
		update(lazySession, lazyEdited);
		var lazyResult = lazySession.compile("Main", null, false);
		expect(run(lazyResult) == 11, "lazy restarted build runs");
		expect(sameBytes(freshBuild(lazyEdited, false), lazyResult),
			"lazy restarted build matches fresh build byte-for-byte");
		var otherState = lazySession.modules.get("Other");
		var libState = lazySession.modules.get("Lib");
		expect(otherState != null && (otherState.ast == null || otherState.headerOnly),
			"lazy restarted build keeps Other unparsed or header-only");
		expect(libState != null && (libState.ast == null || libState.headerOnly),
			"lazy restarted build keeps Lib unparsed or header-only");

		// Warm follow-up edit in the same session keeps restored header-only modules without upgrading them.
		var warmEdited = lazyEdited.copy();
		warmEdited.set("Main.hx", main.replace("Watcher.observe(1)", "Watcher.observe(3)"));
		update(lazySession, warmEdited);
		var warmResult = lazySession.compile("Main", null, false);
		expect(run(warmResult) == 12, "warm follow-up build runs");
		expect(sameBytes(freshBuild(warmEdited, false), warmResult),
			"warm follow-up build matches fresh build byte-for-byte");
		var libAfterWarm = lazySession.modules.get("Lib");
		expect(libAfterWarm != null && (libAfterWarm.ast == null || libAfterWarm.headerOnly),
			"warm follow-up build keeps Lib header-only");

		// A subsequent body-reading analysis upgrades restored header-only syntax to full.
		lazySession.analyze("Main", null, {readsBodies: true});
		var libAfterRead = lazySession.modules.get("Lib");
		expect(libAfterRead != null && libAfterRead.ast != null && !libAfterRead.headerOnly,
			"readsBodies analysis upgrades restored header-only build module to full syntax");

		// 2. Eager fallback (`stayLazy = false` via edited module with static initializer): unchanged Other/Lib parse header-only.
		var widgetEdited = sources.copy();
		widgetEdited.set("Widget.hx", widget.replace("return x * FACTOR;", "return x * FACTOR + 1;"));
		var eagerFallback = loaded([whole], false);
		eagerFallback.livePatching = false;
		update(eagerFallback, widgetEdited);
		var eagerFallbackResult = eagerFallback.compile("Main", null, false);
		expect(run(eagerFallbackResult) == 11, "eager-fallback restarted build runs");
		expect(sameBytes(freshBuild(widgetEdited, false), eagerFallbackResult),
			"eager-fallback restarted build matches fresh build byte-for-byte");
		var otherEager = eagerFallback.modules.get("Other");
		expect(otherEager != null && otherEager.ast != null && otherEager.headerOnly,
			"eager-fallback restarted build parses unchanged Other header-only");

		// 3. Late body demand: Main.hx newly calls Lib.unused (stored deferred without IR + generic Box<Item> + shared helpers).
		// Targeted retry parses Lib full while keeping unrelated Other unparsed or header-only.
		var demandEdited = sources.copy();
		demandEdited.set("Main.hx",
			"function main():Int { return Config.BASE + Widget.scale(2) + Lib.used(3) + Watcher.observe(1) "
			+ "+ Lib.unused(new Item(1), new Item(2)); }");
		var demandSession = loaded([whole], false);
		demandSession.livePatching = false;
		update(demandSession, demandEdited);
		var demandResult = demandSession.compile("Main", null, false);
		expect(run(demandResult) == 19, "late-demand restarted build runs");
		expect(sameBytes(freshBuild(demandEdited, false), demandResult),
			"late-demand restarted build matches fresh build byte-for-byte");
		var otherDemand = demandSession.modules.get("Other");
		expect(otherDemand != null && (otherDemand.ast == null || otherDemand.headerOnly),
			"targeted DemandBodiesNeeded/BodyRequired retry keeps unrelated Other unparsed or header-only");

		// 4. Eager unit lowering (`eagerUnitLowering = true`) after restart: unreached Lib.unused + shared helpers + Box<Item>
		// lower cleanly without throwing missing-IR errors while unrelated Other stays header-only or unparsed.
		for (check in [false, true]) {
			var eagerSession = loaded([whole], check);
			eagerSession.livePatching = false;
			eagerSession.eagerUnitLowering = true;
			update(eagerSession, lazyEdited);
			var eagerResult = eagerSession.compile("Main", null, false);
			expect(run(eagerResult) == 11, 'eagerUnitLowering restarted build (check=$check) runs');
			expect(sameBytes(freshBuild(lazyEdited, true), eagerResult),
				'eagerUnitLowering restarted build (check=$check) matches fresh eager build byte-for-byte');
			if (!check) {
				var otherAfterEager = eagerSession.modules.get("Other");
				expect(otherAfterEager != null && (otherAfterEager.ast == null || otherAfterEager.headerOnly),
					"eagerUnitLowering restarted build keeps Other without deferred units header-only or unparsed");
			}
		}

		// 5. Purity invalidation under eager header-only fallback: making Helper.touch impure invalidates Watcher.observe's
		// purity node, so ProgramPurity upgrades Watcher instead of assuming its skipped placeholder body is pure.
		var purityEdited = sources.copy();
		purityEdited.set("Helper.hx", helper.replace("return 1;", "log++; return 1;"));
		purityEdited.set("Widget.hx", widget.replace("return x * FACTOR;", "return x * FACTOR + 2;"));
		var puritySession = loaded([whole], false);
		puritySession.livePatching = false;
		update(puritySession, purityEdited);
		var purityResult = puritySession.compile("Main", null, false);
		expect(run(purityResult) == 12, "purity-invalidated restarted build runs");
		expect(!puritySession.state.purity.pure.exists("Watcher.observe"),
			"purity-invalidated Watcher.observe must become impure rather than keeping placeholder purity");
		expect(sameBytes(freshBuild(purityEdited, false), purityResult),
			"purity-invalidated restarted build matches fresh build byte-for-byte");
	}

	static function matchesFresh(session:Compiler, result:compiler.Compiler.CompileResult, sources:Map<String, String>,
			what:String):Void {
		var fresh = compiler(sources), expected = fresh.compile("Main");
		expect(sameBytes(expected, result), '$what wrote other bytes than a fresh build');
		expect(warnings(fresh, expected) == warnings(session, result), '$what warned otherwise than a fresh build');
	}

	static function save(target:Compiler, whole:Bool):std.bytes.Bytes {
		target.state.storedModules.capture(target.state);
		return target.state.queries.save(IDENTITY, whole).bytes();
	}

	static function loaded(segments:Array<std.bytes.Bytes>, checkReuse = false):Compiler {
		// The tables numbered otherwise than the writer's (`CompileOptions.shiftStoreIds`): an id the store leaks fails.
		var result = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments, true));
		result.options = new CompileOptions({checkReuse: checkReuse});
		expect(result.storeLoaded, "the store loads");
		return result;
	}

	static function compiler(sources:Map<String, String>):Compiler {
		var result = new Compiler("stdlib");
		update(result, sources);
		return result;
	}

	static function update(target:Compiler, sources:Map<String, String>):Void
		for (path => text in sources)
			target.update(path, text);

	static function restoredModules(result:compiler.Compiler.CompileResult):Int {
		var report = result.metrics.storedModulesRestored;
		return report == null ? 0 : NumberText.parseIntPrefix(report.split(" ")[0]) ?? 0;
	}

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool {
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.sameBytes(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));
	}

	static function warnings(target:Compiler, result:compiler.Compiler.CompileResult):String
		return [for (warning in target.warnings(result.moduleNames)) warning.format()].join("\n");

	static function run(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("Main.main");

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
