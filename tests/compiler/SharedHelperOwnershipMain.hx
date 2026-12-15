using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.FrontendCompilation.AssemblyOrder;
import compiler.compilation.ModuleFunctionEdges;
import compiler.core.Source.SourceFile;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.types.typing.HelperRequests;

/**
 * A shared helper (the equality and hash of a struct, the equality of an enum, the hash of an `Int` field) belongs to its subject,
 * not to the code that asked for it first (docs/design/HELPER_OWNERSHIP.md): its origin is the subject's and it is emitted into the
 * module declaring the subject, or the entry module for a type no declaration owns. Two requesters in two modules ask for the same
 * helpers. Asked for in either order, the helpers have the same owners and the module is the same; editing the first requester,
 * making it stop asking and removing it while the other still asks keeps the helpers, as a fresh build has them, and a requester
 * that `main` folded in while it did not ask is called again once it asks. Each warm build is compared with a fresh one, in a build
 * as it is and in one checking its reuse.
 */
class SharedHelperOwnershipMain {
	static final keyModule =
		"struct Key implements Equatable implements Hashable { public final a:Int; public final b:Int; "
		+ "public function new(a:Int, b:Int) { this.a = a; this.b = b; } }";

	static final shadeModule = "enum Shade implements Equatable { Light; Dark(level:Int); }";

	/** What a requester asks for: the struct's equality and hash, which asks for the hash of `Int`, and the enum's equality. */
	static final asking = "x == y && Hashing.hash(x) == Hashing.hash(y) && Shade.Dark(x.a) == Shade.Dark(y.a)";

	static final notAsking = "x.a == y.a && x.b == y.b";

	/** A requester that does not ask, small enough that `main` splices it and folds the call on its constant keys. */
	static final folded = "x.a == y.a";

	static function requester(name:String, body:String):String
		return 'import haxeon.Hashing;\nclass $name { public static function check(x:Key, y:Key):Bool return $body; }';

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
		left.units.setIr(other.name, null);
		if (order.arranged(modules, ["Left", "Right"], _ -> current) != null)
			throw "a duplicate hid a missing function";
		left.units.setIr("added", body("added", 4));
		if (order.arranged(modules, ["Left", "Right"], _ -> current) != null)
			throw "assembly reused the order after a function was renamed";
	}

	static function main():Void {
		assemblyOrder();
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null || temp == "")
			temp = "out";
		for (check in [false, true]) {
			requestOrder(check, temp + "/shared-helper-ownership-order.hl");
			firstRequester(check, temp + "/shared-helper-ownership-first.hl");
			foldedRequester(check, temp + "/shared-helper-ownership-folded.hl");
			otherEntry(check, temp + "/shared-helper-ownership-other-entry.hl");
			withoutEntry(check);
		}
		Sys.println("PASS: a shared helper belongs to its subject, whichever code asks for it and in whichever order");
	}

	/** Both requesters asking, reached by adding the second to a build where only the first asks, in either order. */
	static function requestOrder(check:Bool, path:String):Void {
		var alphaFirst = program(asking, notAsking),
			omegaFirst = program(notAsking, asking),
			alpha = newCompiler(alphaFirst, check),
			omega = newCompiler(omegaFirst, check);
		ownedBySubject(alpha, alpha.compile("Main"), 'Alpha asking alone (check: $check)');
		ownedBySubject(omega, omega.compile("Main"), 'Omega asking alone (check: $check)');
		var both = program(asking, asking);
		alpha.update("Omega.hx", both.get("Omega.hx"));
		omega.update("Alpha.hx", both.get("Alpha.hx"));
		var where = 'both asking (check: $check)',
			fromAlpha = alpha.compile("Main"),
			fromOmega = omega.compile("Main"),
			freshCompiler = newCompiler(both, false),
			fresh = freshCompiler.compile("Main");
		var owners = ownedBySubject(freshCompiler, fresh, '$where, fresh');
		if (ownedBySubject(alpha, fromAlpha, '$where, Alpha first') != owners
			|| ownedBySubject(omega, fromOmega, '$where, Omega first') != owners)
			throw 'the helpers have other owners when the requests come in another order: $where';
		var freshBytes = bytes(fresh);
		if (bytes(fromAlpha).compare(freshBytes) != 0 || bytes(fromOmega).compare(freshBytes) != 0)
			throw 'the order of the requests changed the module: $where';
		run(freshBytes, path, where);
	}

	/** The first requester (by module order) edited, stopping to ask, asking again and removed, while the other keeps asking. */
	static function firstRequester(check:Bool, path:String):Void {
		var files = program(asking, asking), compiler = newCompiler(files, check);
		var owners = ownedBySubject(compiler, compiler.compile("Main"), 'cold (check: $check)');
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
			var freshOwners = ownedBySubject(freshCompiler, fresh, '$where, fresh');
			if (ownedBySubject(compiler, warm, where) != freshOwners)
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
	 * is held by both entries' modules then, and its record names the other's, which typed it last: the compile takes the entry's
	 * own copy, as a fresh build has it, and leaves the other entry's module and its functions as its analysis left them.
	 */
	static function otherEntry(check:Bool, path:String):Void {
		var files = program(asking, asking);
		files.set("Other.hx",
			"function helper(v:Int):Int return v + 1;\n"
			+ "function main():Int return Omega.check(new Key(5, 6), new Key(5, 6)) ? helper(6) : 1;");
		var compiler = newCompiler(files, check), where = 'another entry analysed in between (check: $check)';
		compiler.analyze("Main");
		compiler.analyze("Other");
		var other = heldFunctions(compiler, "Other"),
			warm = compiler.compile("Main"),
			fresh = newCompiler(files, false).compile("Main");
		if (heldFunctions(compiler, "Other") != other)
			throw 'compiling the entry changed what the other entry\'s module holds: $where';
		var warmBytes = bytes(warm);
		if (warmBytes.compare(bytes(fresh)) != 0)
			throw 'the warm module differs from a fresh one: $where';
		run(warmBytes, path, where);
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
		held.sort(Reflect.compare);
		return held.join(",");
	}

	/** Whether `main` of `result` still calls `Alpha.check` or its scalar-argument entry. */
	static function callsAlpha(result:compiler.Compiler.CompileResult):Bool {
		for (fn in result.ir.functions)
			if (fn.name == "main")
				return compiler.ir.IrText.printBody(fn.encodedBody()).indexOf("Alpha.check") >= 0;
		throw "no main in the program";
	}

	/**
	 * An analysis without an entry (`haxeon check` of a library) types its roots alone: a helper of a type no declaration owns, the
	 * hash of `Int`, goes to its first root, as a cold and a warm analysis give it.
	 */
	static function withoutEntry(check:Bool):Void {
		var files = program(asking, asking);
		files.remove("Main.hx");
		var compiler = newCompiler(files, check);
		for (build in ["cold", "warm"]) {
			var where = '$build analysis without an entry (check: $check)';
			compiler.analyze(ModuleReachability.NO_ENTRY, null, {roots: ["Omega", "Alpha"], indexSemantics: false});
			var found = false;
			for (module => state in compiler.modules)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null || !ModuleFunctionEdges.shared(fn) || HelperRequests.originSubject(fn.origin) != "")
						continue;
					if (module != "Omega")
						throw 'shared helper "$name" of no declaration is held by "$module", not the first root: $where';
					found = true;
				}
			if (!found)
				throw 'no shared helper of a type no declaration owns: $where';
		}
	}

	/**
	 * The shared helpers of the program as `helper@module`, sorted, after checking that each has its subject as origin and is held
	 * by the module declaring the subject (the entry module for a type none declares); the Key and Shade helpers must be there.
	 */
	static function ownedBySubject(compiler:Compiler, result:compiler.Compiler.CompileResult, where:String):String {
		var inProgram = [for (fn in result.ir.functions) fn.name => true], owned:Array<String> = [];
		for (module => state in compiler.modules)
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null || !ModuleFunctionEdges.shared(fn) || !inProgram.exists(name))
					continue;
				var subject = switch fn.role {
					case ProviderFunction(type, _): HelperRequests.subjectOrigin(type);
					default: null;
				};
				if (fn.origin != subject)
					throw 'shared helper "$name" is made for "${fn.origin}", not its subject "$subject": $where';
				var declaration = HelperRequests.originSubject(subject);
				var expected = switch declaration {
					case "": "Main";
					case "Key" | "Shade": declaration;
					default: null;
				};
				if (expected == null)
					continue;
				if (module != expected)
					throw 'shared helper "$name" of "$declaration" is held by "$module", not "$expected": $where';
				owned.push('$name@$module');
			}
		owned.sort(Reflect.compare);
		for (module in ["Key", "Shade", "Main"])
			if (!Lambda.exists(owned, helper -> StringTools.endsWith(helper, "@" + module)))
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

	static function bytes(result:compiler.Compiler.CompileResult):haxe.io.Bytes
		return result.artifact.hashLink().hashLinkBytes().flatten();

	static function run(module:haxe.io.Bytes, path:String, where:String):Void {
		sys.io.File.saveBytes(path, module);
		if (Sys.command(TestHashLink.vm(), [path]) != 42)
			throw 'the module computes the wrong result: $where';
	}

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (file => text in files)
			compiler.update(file, text);
		return compiler;
	}
}
