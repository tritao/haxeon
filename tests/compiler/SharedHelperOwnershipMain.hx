using compiler.compilation.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.FrontendCompilation.AssemblyOrder;
import compiler.compilation.ModuleFunctionEdges;
import compiler.core.Source.SourceFile;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.modules.SharedHelperModule;
import compiler.query.QueryStore.StoredQueries;
import compiler.types.typing.HelperRequests;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/**
 * A shared helper (the equality and hash of a struct, the equality of an enum, the hash of an `Int` field) belongs to its subject,
 * not to the code that asked for it first (docs/design/HELPER_OWNERSHIP.md): its origin is the subject's and it is emitted into the
 * module declaring the subject, or the shared helper module for a type no declaration owns, whichever entry or roots the build has.
 * Two requesters in two modules ask for the same helpers. Asked for in either order, the helpers have the same owners and the module
 * is the same; editing the first requester, making it stop asking and removing it while the other still asks keeps the helpers, as a
 * fresh build has them, and a requester that `main` folded in while it did not ask is called again once it asks. A session that
 * switches between two entries asking for the same helpers never joins one entry's module to the other's build, and builds what
 * fresh compilers build, also once restarted from its store. Helpers a store holds without body or IR are typed again by a build
 * that lowers everything. Lines added above a subject move its helpers with it. Each warm build is compared with a fresh one, in a build as it is and
 * in one checking its reuse.
 */
class SharedHelperOwnershipMain {
	static final keyModule =
		"struct Key implements Equatable implements Hashable { public final a:Int; public final b:Int; "
		+ "public function new(a:Int, b:Int) { this.a = a; this.b = b; } }";

	static final shadeModule = "enum Shade implements Equatable { Light; Dark(level:Int); }";

	/** What a requester asks for: the struct's equality and hash, which asks for the hash of `Int`, and the enum's equality. */
	static final asking = "x == y && Hashing.hash(x) == Hashing.hash(y) && Shade.Dark(x.a) == Shade.Dark(y.a)";

	static final notAsking = "x.a == y.a && x.b == y.b";

	/** A second entry asking for the same helpers, with a function of its own. */
	static final otherEntryModule = "function helper(v:Int):Int return v + 1;\n"
		+ "function main():Int return Omega.check(new Key(5, 6), new Key(5, 6)) ? helper(41) : 1;";

	/** A requester that does not ask, small enough that `main` splices it and folds the call on its constant keys. */
	static final folded = "x.a == y.a";

	static function requester(name:String, body:String):String
		return 'import std.Hashing;\nclass $name { public static function check(x:Key, y:Key):Bool return $body; }';

	/** A move can leave two copies of one helper. Only the current owner decides its body. */
	static function assemblyOrder():Void {
		function body(name:String, value:Int):IrFunction {
			var builder = new IrBuilder();
			builder.returnValue(builder.constInt(value));
			return builder.finish(name, I32, Ordinary);
		}
		var left = new ModuleState("Left", new SourceFile("Left.hx", "")),
			right = new ModuleState("Right", new SourceFile("Right.hx", "")),
			modules = ["Left" => left, "Right" => right],
			order = new AssemblyOrder(),
			old = body("helper", 1),
			current = body("helper", 2),
			other = body("other", 3);
		order.keep([old, other]);
		left.units.setIr(old.name, old);
		right.units.setIr(current.name, current);
		left.units.setIr(other.name, other);
		for (paths in [["Left", "Right"], ["Right", "Left"]]) {
			var sorted = order.arranged(modules, paths, _ -> current);
			if (sorted == null || sorted.length != 2 || sorted[0] != current || sorted[1] != other)
				throw "assembly order lost the current owner's helper";
		}
		// Once the duplicate is gone, the sole holder can change its body in two independent
		// copies of the same state. Equal version numbers must not carry a body across copies.
		left.units.setIr(old.name, null);
		var paths = ["Left", "Right"];
		function check(expected:IrFunction):Void {
			var sorted = order.arranged(modules, paths, _ -> throw "unexpected duplicate");
			if (sorted == null || sorted.length != 2 || sorted[0] != expected || sorted[1] != other)
				throw "assembly reused a stale body";
			sorted.pop();
		}
		check(current);
		check(current);
		var first = right.copy(), second = right.copy();
		first.units.setIr(old.name, old);
		var replacement = body("helper", 5);
		second.units.setIr(old.name, replacement);
		for (state in [first, second, right]) {
			modules.set("Right", state);
			check(state == first ? old : state == second ? replacement : current);
		}
		right.units.setIr(current.name, null);
		left.units.setIr(old.name, old);
		check(old);
		right.units.setIr(current.name, current);
		var shared = order.arranged(modules, paths, _ -> current);
		if (shared == null || shared[0] != current)
			throw "a newly shared helper did not consult its owner";
		left.units.setIr(other.name, null);
		if (order.arranged(modules, ["Left", "Right"], _ -> current) != null)
			throw "a duplicate hid a missing function";
		left.units.setIr("added", body("added", 4));
		if (order.arranged(modules, ["Left", "Right"], _ -> current) != null)
			throw "assembly reused the order after a function was renamed";
	}

	static function main():Void {
		assemblyOrder();
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "")
			temp = "out";
		for (check in [false, true]) {
			requestOrder(check, temp + "/shared-helper-ownership-order.hl");
			firstRequester(check, temp + "/shared-helper-ownership-first.hl");
			foldedRequester(check, temp + "/shared-helper-ownership-folded.hl");
			otherEntry(check, temp + "/shared-helper-ownership-other-entry.hl");
			switchingEntries(check, temp + "/shared-helper-ownership-switching.hl");
			withoutEntry(check);
			movedSubjects(check, temp + "/shared-helper-ownership-moved.hl");
			staleHelperOfKeptUser(check);
			unreachedAfterRestart(check, temp + "/shared-helper-ownership-unreached.hl");
		}
		println("PASS: a shared helper belongs to its subject, whichever code asks for it and in whichever order");
	}

	/** Both requesters asking, reached by adding the second to a build where only the first asks, in either order. */
	static function requestOrder(check:Bool, path:String):Void {
		var alphaFirst = program(asking, notAsking),
			omegaFirst = program(notAsking, asking),
			alpha = newCompiler(alphaFirst, check),
			omega = newCompiler(omegaFirst, check);
		alpha.compile("Main");
		ownedBySubject(alpha, 'Alpha asking alone (check: $check)');
		omega.compile("Main");
		ownedBySubject(omega, 'Omega asking alone (check: $check)');
		var both = program(asking, asking);
		alpha.update("Omega.hx", Needed.present(both.get("Omega.hx"), "Omega.hx"));
		omega.update("Alpha.hx", Needed.present(both.get("Alpha.hx"), "Alpha.hx"));
		var where = 'both asking (check: $check)',
			fromAlpha = alpha.compile("Main"),
			fromOmega = omega.compile("Main"),
			freshCompiler = newCompiler(both, false),
			fresh = freshCompiler.compile("Main");
		var owners = ownedBySubject(freshCompiler, '$where, fresh');
		if (ownedBySubject(alpha, '$where, Alpha first') != owners
			|| ownedBySubject(omega, '$where, Omega first') != owners)
			throw 'the helpers have other owners when the requests come in another order: $where';
		var freshBytes = bytes(fresh);
		if (bytes(fromAlpha).compare(freshBytes) != 0 || bytes(fromOmega).compare(freshBytes) != 0)
			throw 'the order of the requests changed the module: $where';
		run(freshBytes, path, where);
	}

	/** The first requester (by module order) edited, stopping to ask, asking again and removed, while the other keeps asking. */
	static function firstRequester(check:Bool, path:String):Void {
		var files = program(asking, asking), compiler = newCompiler(files, check);
		compiler.compile("Main");
		var owners = ownedBySubject(compiler, 'cold (check: $check)');
		var steps:Array<{label:String, alpha:Null<String>}> = [
			{label: "first requester edited", alpha: asking + " && x.a >= 0"},
			{label: "first requester stops asking", alpha: notAsking},
			{label: "first requester asks again", alpha: asking},
			{label: "first requester removed", alpha: null}
		];
		for (step in steps) {
			var where = '${step.label} (check: $check)';
			var alpha = step.alpha;
			if (alpha == null) {
				files.remove("Alpha.hx");
				compiler.remove("Alpha.hx");
				files.set("Main.hx", entry(false));
				compiler.update("Main.hx", entry(false));
			} else {
				files.set("Alpha.hx", requester("Alpha", alpha));
				compiler.update("Alpha.hx", requester("Alpha", alpha));
			}
			var warm = compiler.compile("Main"),
				freshCompiler = newCompiler(files, false),
				fresh = freshCompiler.compile("Main");
			var freshOwners = ownedBySubject(freshCompiler, '$where, fresh');
			if (ownedBySubject(compiler, where) != freshOwners)
				throw 'the warm build has other helpers or owners than a fresh one: $where';
			if (freshOwners != owners)
				throw 'a requester that still asks lost or moved a helper: $where';
			var warmBytes = bytes(warm);
			if (warmBytes.compare(bytes(fresh)) != 0)
				throw 'the warm module differs from a fresh one: $where';
			run(warmBytes, path, where);
		}
	}

	/**
	 * The first requester stops asking with a body `main` splices and folds, then asks again: `main` calls it again, as in a fresh
	 * build, not the fold of the build before (the inliner's memo of `main` keeps the older form then, the same to callers).
	 */
	static function foldedRequester(check:Bool, path:String):Void {
		var files = program(asking, asking), compiler = newCompiler(files, check);
		compiler.compile("Main");
		for (alpha in [folded, asking]) {
			var where =
				'first requester ${alpha == folded ? "folded into main" : "asks again after the fold"} (check: $check)';
			files.set("Alpha.hx", requester("Alpha", alpha));
			compiler.update("Alpha.hx", requester("Alpha", alpha));
			var warm = compiler.compile("Main"), fresh = newCompiler(files, false).compile("Main");
			if (callsAlpha(fresh) == (alpha == folded))
				throw 'main ${alpha == folded ? "still calls" : "does not call"} the first requester in a fresh build: $where';
			var warmBytes = bytes(warm);
			if (warmBytes.compare(bytes(fresh)) != 0)
				throw 'the warm module differs from a fresh one: $where';
			run(warmBytes, path, where);
		}
	}

	/**
	 * An editor analyses the entry, then another entry asking for the same helpers, and the entry is compiled. The hash of `Int`
	 * is held by the shared helper module alone, so the compile joins no other module for it, is byte for byte a fresh build, and
	 * leaves the other entry's module and its functions as its analysis left them.
	 */
	static function otherEntry(check:Bool, path:String):Void {
		var files = program(asking, asking);
		files.set("Other.hx", otherEntryModule);
		var compiler = newCompiler(files, check), where = 'another entry analysed in between (check: $check)';
		compiler.analyze("Main");
		compiler.analyze("Other");
		heldOnce(compiler, where);
		var other = heldFunctions(compiler, "Other"),
			warm = compiler.compile("Main"),
			fresh = newCompiler(files, false).compile("Main");
		noJoins(compiler, where);
		if (heldFunctions(compiler, "Other") != other)
			throw 'compiling the entry changed what the other entry\'s module holds: $where';
		var warmBytes = bytes(warm);
		if (warmBytes.compare(bytes(fresh)) != 0)
			throw 'the warm module differs from a fresh one: $where';
		run(warmBytes, path, where);
	}

	/**
	 * An editor switches between two entries, each with a module-level `main`, asking for the same helpers, analysing and compiling
	 * each in turn. No build joins the other entry's module to its own for the helpers, changes what that module holds or types its
	 * functions again, or types again a helper the first build made; once both entries are built, no build types anything again.
	 * Each compile is byte for byte a fresh compiler's build of its entry. A session restarted from the store this one saves
	 * restores the shared helper module and builds both entries as fresh compilers do, without typing anything again.
	 */
	static function switchingEntries(check:Bool, path:String):Void {
		var files = program(asking, asking);
		files.set("Other.hx", otherEntryModule);
		var fresh = [for (entry in ["Main", "Other"]) entry => bytes(newCompiler(files, false).compile(entry))],
			compiler = newCompiler(files, check);
		var steps:Array<{entry:String, compile:Bool}> = [
			{entry: "Main", compile: false},
			{entry: "Other", compile: false},
			{entry: "Main", compile: true},
			{entry: "Other", compile: false},
			{entry: "Other", compile: true},
			{entry: "Main", compile: false},
			{entry: "Main", compile: true}
		];
		for (index in 0...steps.length) {
			var step = steps[index],
				entry = step.entry,
				other = entry == "Main" ? "Other" : "Main",
				where = 'step ${index + 1}, ${step.compile ? "compiling" : "analysing"} $entry (check: $check)',
				held = heldFunctions(compiler, other);
			var retyped = if (step.compile) {
				var result = compiler.compile(entry), module = bytes(result);
				if (module.compare(Needed.present(fresh.get(entry), 'fresh $entry')) != 0)
					throw 'the warm module differs from a fresh one: $where';
				run(module, path, where);
				result.retyped;
			} else compiler.analyze(entry).retyped;
			// Once both entries are built, switching between them types nothing again: no function of either collides with the
			// other's, and what one program leaves out the session keeps for when it comes back.
			if (index >= 2 && retyped.length > 0)
				throw 'building $entry typed ${retyped.join(", ")} again: $where';
			noJoins(compiler, where);
			heldOnce(compiler, where);
			if (heldFunctions(compiler, other) != held)
				throw 'building $entry changed what $other holds: $where';
			for (name in retyped) {
				var holders = holdersOf(compiler, name);
				if (index > 0 && holders.indexOf(SharedHelperModule.NAME) >= 0)
					throw 'building $entry typed the shared helper "$name" again: $where';
				if (holders.indexOf(other) >= 0 && holders.indexOf(entry) < 0)
					throw 'building $entry typed "$name" of $other again: $where';
			}
		}
		var restarted = newCompiler(files, check, save(compiler));
		for (entry in ["Main", "Other"]) {
			var where = 'compiling $entry after a restart (check: $check)', result = restarted.compile(entry);
			if (result.metrics.retypedFunctions != 0)
				throw 'the restarted build typed ${result.retyped.join(", ")} again: $where';
			noJoins(restarted, where);
			heldOnce(restarted, where);
			var module = bytes(result);
			if (module.compare(Needed.present(fresh.get(entry), 'fresh $entry')) != 0)
				throw 'the restarted module differs from a fresh one: $where';
			run(module, path, where);
		}
	}

	/**
	 * A class creator is asked for by the one function that calls the creating native, for every class at once. An edit that
	 * leaves that function as it was and makes some creators' code stale (here, a function added to the entry module) types the
	 * function again, which asks for them again: they stay in the program, as a fresh build has them.
	 */
	static function staleHelperOfKeptUser(check:Bool):Void {
		var source = "class Plugin { public var name:String; public function new(name:String) this.name = name; }\n"
			+ "function held():Class<Dynamic> return Plugin;\n"
			+ "function main():Int { var made:Dynamic = runtime.ClassOf.createInstance(held(), [\"p\"]); return made.name == \"p\" ? 42 : 1; }\n";
		// The creator is asked for by runtime.ClassOf.createInstance, the reflection call this checks.
		var files = ["Main.hx" => source], compiler = newCompiler(files, check);
		compiler.compile("Main");
		files.set("Main.hx", source + "function unused():Int return 1;\n");
		compiler.update("Main.hx", Needed.present(files.get("Main.hx"), "Main.hx"));
		var where = 'a function added beside a held class made by its creator (check: $check)';
		if (bytes(compiler.compile("Main")).compare(bytes(newCompiler(files, false).compile("Main"))) != 0)
			throw 'the warm module differs from a fresh one: $where';
	}

	/**
	 * A store holds what its program did not reach without body or IR: a function asking for helpers no other does, and those
	 * helpers. A later build that lowers everything, one saving compilation units (`Compiler.eagerUnitLowering`), types them
	 * again rather than publishing them: right after the restart, after the unreached function was edited, so it has its body and
	 * its helpers have none, and after a field type they compare changes. Each build, and a demand build after it, is byte for byte
	 * a fresh one.
	 */
	static function unreachedAfterRestart(check:Bool, path:String):Void {
		var lib = 'import std.Hashing;\nclass Lib { public static function unused(x:Key, y:Key):Bool return $asking; '
			+ "public static function used():Int return 40; }";
		var main = "function main():Int return Lib.used() + 2;";
		var initial = [
			"Key.hx" => keyModule,
			"Shade.hx" => shadeModule,
			"Lib.hx" => lib,
			"Main.hx" => main
		];
		var saved = newCompiler(initial, false);
		saved.compile("Main");
		saved.state.storedModules.capture(saved.state);
		var segment = saved.state.queries.save(STORE_IDENTITY, true).bytes();
		var cases:Array<{label:String, demandEdit:Bool, path:String, text:String}> = [
			{label: "the entry edited", demandEdit: false, path: "Main.hx", text: main + "\n// edit"},
			{label: "the unreached function edited first", demandEdit: true, path: "Main.hx", text: main + "\n// edit"},
			{
				label: "a compared field's type changed",
				demandEdit: false,
				path: "Key.hx",
				text: keyModule.replace("final b:Int", "final b:Float").replace("b:Int)", "b:Float)")
			}
		];
		for (step in cases) {
			var where = 'eager build after a restart, ${step.label} (check: $check)',
				files = initial.copy(),
				compiler = newCompiler(files, check, new StoredQueries(STORE_IDENTITY, [segment], true));
			if (step.demandEdit) {
				var edited = lib.replace("x == y &&", "y == x &&");
				files.set("Lib.hx", edited);
				compiler.update("Lib.hx", edited);
				compiler.compile("Main");
			}
			compiler.eagerUnitLowering = true;
			files.set(step.path, step.text);
			compiler.update(step.path, step.text);
			eagerMatchesFresh(compiler, files, true, path, where);
			compiler.eagerUnitLowering = false;
			var again = step.text + "\n// again";
			files.set(step.path, again);
			compiler.update(step.path, again);
			eagerMatchesFresh(compiler, files, false, path, 'then a demand build, ${step.label} (check: $check)');
		}
	}

	static function eagerMatchesFresh(compiler:Compiler, files:Map<String, String>, eager:Bool, path:String,
			where:String):Void {
		var warm = bytes(compiler.compile("Main")), fresh = newCompiler(files, false);
		fresh.eagerUnitLowering = eager;
		if (warm.compare(bytes(fresh.compile("Main"))) != 0)
			throw 'the warm module differs from a fresh one: $where';
		run(warm, path, where);
	}

	/** That the last build joined no module outside it to its own for the shared helpers it holds (`ProgramUnitsMark.joined`). */
	static function noJoins(compiler:Compiler, where:String):Void {
		var mark = @:privateAccess compiler.state.sessionScope.programUnits;
		if (mark != null && mark.joined.length > 0)
			throw 'the build joined ${mark.joined.join(",")} for the shared helpers they hold: $where';
	}

	/** That every shared helper of a type no declaration owns is held by the shared helper module, and only there; and there is one. */
	static function heldOnce(compiler:Compiler, where:String):Void {
		var found = false;
		for (module => state in compiler.modules)
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null || !ModuleFunctionEdges.shared(fn) || HelperRequests.originSubject(fn.origin) != "")
					continue;
				if (module != SharedHelperModule.NAME)
					throw 'shared helper "$name" of no declaration is held by "$module": $where';
				found = true;
			}
		if (!found)
			throw 'no shared helper of a type no declaration owns: $where';
	}

	/** The modules holding function `name` typed. */
	static function holdersOf(compiler:Compiler, name:String):Array<String>
		return [for (module => state in compiler.modules) if (state.units.hasTyped(name)) module];

	static inline final STORE_IDENTITY = "shared helper ownership test";

	/** The whole store of `compiler`'s session, as a restart loads it. */
	static function save(compiler:Compiler):StoredQueries {
		compiler.state.storedModules.capture(compiler.state);
		return new StoredQueries(STORE_IDENTITY, [compiler.state.queries.save(STORE_IDENTITY, true).bytes()], true);
	}

	/** The functions `module` holds typed, as `name` or `name(pending)` while its IR waits for a build that lowers, sorted. */
	static function heldFunctions(compiler:Compiler, module:String):String {
		var state = compiler.modules.get(module);
		if (state == null)
			throw 'no module "$module"';
		var held = [
			for (name => unit in state.units.all)
				if (unit.typed != null) unit.irPending ? '$name(pending)' : name
		];
		std.Comparison.sort(held);
		return held.join(",");
	}

	/** Whether `main` of `result` still calls `Alpha.check` or its scalar-argument entry. */
	static function callsAlpha(result:compiler.Compiler.CompileResult):Bool {
		for (fn in result.ir.functions)
			if (fn.name == "Main.main")
				return compiler.ir.IrText.printBody(fn.encodedBody()).contains("Alpha.check");
		throw "no Main.main in the program";
	}

	/**
	 * An analysis without an entry (`haxeon check` of a library) types its roots alone: a helper of a type no declaration owns, the
	 * hash of `Int`, goes to the shared helper module, as with an entry, whichever roots come first, in a cold and a warm analysis.
	 */
	static function withoutEntry(check:Bool):Void {
		var files = program(asking, asking);
		files.remove("Main.hx");
		var compiler = newCompiler(files, check);
		for (build in ["cold", "warm", "roots in the other order"]) {
			var where = '$build analysis without an entry (check: $check)';
			var roots = build == "roots in the other order" ? ["Alpha", "Omega"] : ["Omega", "Alpha"];
			compiler.analyze(ModuleReachability.NO_ENTRY, null, {roots: roots, indexSemantics: false});
			noJoins(compiler, where);
			heldOnce(compiler, where);
		}
	}

	/**
	 * Lines added to a body above the subjects, then taken away again, move their declarations and nothing else. A helper placed at a
	 * declaration moves with it, although the declaration tables can keep the object the edit only moved
	 * (`ProgramTypeEnv.indexHelperSpans`): each warm module is byte for byte a fresh build's.
	 */
	static function movedSubjects(check:Bool, path:String):Void {
		var files = program(asking, asking);
		files.set("Key.hx", below("AboveKey", "") + keyModule);
		files.set("Shade.hx", below("AboveShade", "") + shadeModule);
		var compiler = newCompiler(files, check);
		compiler.compile("Main");
		for (lines in ["\n\n\n", "\n", ""]) {
			var where = 'subjects ${lines.byteLength()} lines down (check: $check)';
			for (subject in [{name: "Key", declaration: keyModule}, {name: "Shade", declaration: shadeModule}]) {
				var file = subject.name + ".hx", text = below("Above" + subject.name, lines) + subject.declaration;
				files.set(file, text);
				compiler.update(file, text);
				var warm = bytes(compiler.compile("Main"));
				if (warm.compare(bytes(newCompiler(files, false).compile("Main"))) != 0)
					throw 'the warm module differs from a fresh one after moving ${subject.name}: $where';
				run(warm, path, where);
			}
		}
	}

	/** A module's text before its declaration: a class whose method body holds `lines`. */
	static function below(name:String, lines:String):String
		return 'class $name { public function new() {} public function f():Int {$lines return 1; } }\n';

	/**
	 * The shared helpers of the program of `compiler`'s last build as `helper@module`, sorted, after checking that each has its
	 * subject as origin and is held by the module declaring the subject (the shared helper module for a type none declares); the
	 * Key and Shade helpers and the hash of `Int` must be there. The program's helpers are its units as the build marked them
	 * (`ProgramUnitsMark`), not the functions left in its IR: the optimizer inlines the hash of `Int` into its callers and calls
	 * the equalities through their scalar-argument entries, and the prune after inlining drops what nothing calls any more.
	 */
	static function ownedBySubject(compiler:Compiler, where:String):String {
		var mark = @:privateAccess compiler.state.sessionScope.programUnits, owned:Array<String> = [];
		if (mark == null)
			throw 'the build marked no program units: $where';
		for (module => state in compiler.modules)
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null || !ModuleFunctionEdges.shared(fn) || !mark.has(name))
					continue;
				var subject = switch fn.role {
					case ProviderFunction(type, _): HelperRequests.subjectOrigin(type);
					default: null;
				};
				if (fn.origin != subject)
					throw 'shared helper "$name" is made for "${fn.origin}", not its subject "$subject": $where';
				var declaration = HelperRequests.originSubject(subject);
				var expected = switch declaration {
					case "": SharedHelperModule.NAME;
					case "Key" | "Shade": declaration;
					default: null;
				};
				if (expected == null)
					continue;
				if (module != expected)
					throw 'shared helper "$name" of "$declaration" is held by "$module", not "$expected": $where';
				owned.push('$name@$module');
			}
		std.Comparison.sort(owned);
		for (module in ["Key", "Shade", SharedHelperModule.NAME])
			if (!owned.any(helper -> helper.endsWith("@" + module)))
				throw 'no shared helper held by "$module": $where';
		return owned.join(",");
	}

	static function program(alpha:String, omega:String):Map<String, String>
		return [
			"Key.hx" => keyModule,
			"Shade.hx" => shadeModule,
			"Alpha.hx" => requester("Alpha", alpha),
			"Omega.hx" => requester("Omega", omega),
			"Main.hx" => entry(true)
		];

	static function entry(withAlpha:Bool):String
		return "function main():Int return " + (withAlpha ? "Alpha.check(new Key(1, 2), new Key(1, 2)) && " : "")
			+ "Omega.check(new Key(3, 4), new Key(3, 4)) && !Omega.check(new Key(3, 4), new Key(3, 5)) ? 42 : 1;";

	static function bytes(result:compiler.Compiler.CompileResult):std.bytes.Bytes
		return result.artifact.hashLink().hashLinkBytes().toBytes();

	static function run(module:std.bytes.Bytes, path:String, where:String):Void {
		HostFiles.writeBytes(path, module);
		if (ProcessStatus.run(TestHashLink.vm(), [path]) != 42)
			throw 'the module computes the wrong result: $where';
	}

	static function newCompiler(files:Map<String, String>, check:Bool, ?stored:StoredQueries):Compiler {
		var compiler = new Compiler("stdlib", null, null, stored);
		if (stored != null && !compiler.storeLoaded)
			throw "the store does not load";
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (file => text in files)
			compiler.update(file, text);
		return compiler;
	}
}
