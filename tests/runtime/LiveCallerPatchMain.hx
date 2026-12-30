using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.hl.HlFunction;
import runtime.ValueText;
import std.code.LoadedModule;
import std.code.Patch;

/**
 * A function whose signature changes takes a new slot. Every caller that called its old slot is compiled again in the same
 * patch, those in files the edit did not touch too, so no direct call keeps reaching the old code.
 */
class LiveCallerPatchMain {
	// Recursive, so the inliner leaves the calls to it in place.
	static final callee = [
		"function scale(v:Int):Int return v <= 0 ? 0 : 2 + scale(v - 1);\n",
		"function scale(v:Int, by:Int = 3):Int return v <= 0 ? 0 : by + scale(v - 1, by);\n",
		"function scale(v:Int, by:Int = 3, plus:Int = 0):Int return v <= 0 ? plus + 1000 : by + scale(v - 1, by, plus);\n"
	];

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Other.hx",
			"class Other {\n  public static function twice(v:Int):Int return Main.scale(v) + Main.scale(v);\n}\n");
		compiler.update("Main.hx", source(0));
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().toBytes(),
				build.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		// twice(5) = 10 + 10, scale(1) = 2.
		expect(live.callInt(mainId), 20 * 1000 + 2, "before the edits");
		for (version in 1...callee.length) {
			compiler.update("Main.hx", source(version));
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw 'version $version: required a reload: ${[for (reason in changed.reloadReasons) ValueText.of(reason)].join(", ")}';
			live.apply(new Patch(build.revision, changed.revision,
				Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
				changed.changedFunctions)).unwrap();
			build = changed;
			var expected = fresh(changed);
			expect(live.callInt(mainId), expected, 'version $version, the patched module against a fresh one');
		}
		live.dispose();
		assemblerRecompilesCallers();
		adaptersAreVerified();
		println("PASS: callers of a function whose signature changed call its new code, from files the edit did not touch too");
	}

	/**
	 * The assembler on its own: told that only `scale` changed, it still lowers `Other.twice` again, because its lowered code
	 * calls the slot `scale` left.
	 */
	static function assemblerRecompilesCallers():Void {
		var first = new Compiler("stdlib"), second = new Compiler("stdlib");
		first.livePatching = true;
		second.livePatching = true;
		for (compiler in [first, second])
			compiler.update("Other.hx",
				"class Other {\n  public static function twice(v:Int):Int return Main.scale(v) + Main.scale(v);\n}\n");
		first.update("Main.hx", source(0));
		second.update("Main.hx", source(1));
		var before = first.compile("Main").ir, after = second.compile("Main").ir;
		var assembler = new compiler.backend.hl.incremental.HlModuleAssembler();
		assembler.fieldReserve = 0;
		assembler.livePatching = true;
		assembler.sources = first.sourceAnchors();
		assembler.assemble(before, [for (fn in before.functions) fn.name], Patch);
		assembler.sources = second.sourceAnchors();
		var assembly = assembler.assemble(after, ["Main.scale"], Patch);
		if (assembly.requiresReload)
			throw 'the assembler reloaded: ${assembly.layoutReasons.join(", ")}';
		var scaleSlot = assembly.functionIndices.get("Main.scale");
		if (assembly.changedFunctions.indexOf("Other.twice") < 0)
			throw 'Other.twice calls the slot Main.scale left, but the patch does not compile it again';
		var twiceSlot = assembly.functionIndices.get("Other.twice"), calls = 0;
		for (fn in assembly.module.functions)
			if (fn.functionIndex == twiceSlot)
				for (opcode in fn.opcodes)
					switch opcode {
						case Call0(_, target) | Call1(_, target, _) | Call2(_, target, _, _) | CallN(_, target, _):
							if (target != scaleSlot)
								throw 'Other.twice calls slot $target, not the new slot $scaleSlot of Main.scale';
							calls++;
						default:
					}
		if (calls != 2)
			throw 'Other.twice makes $calls calls to Main.scale, not 2';
	}

	/**
	 * The adapter the slot `scale` left takes is checked against the program the build's verification prepared: one prepared from
	 * the program before the edit, where `scale` takes one argument, refuses it.
	 */
	static function adaptersAreVerified():Void {
		function program(version:Int) {
			var made = new Compiler("stdlib");
			made.livePatching = true;
			made.update("Other.hx",
				"class Other {\n  public static function twice(v:Int):Int return Main.scale(v) + Main.scale(v);\n}\n");
			made.update("Main.hx", source(version));
			return {ir: made.compile("Main").ir, sources: made.sourceAnchors()};
		}
		var before = program(0), after = program(1);
		function patch(verified:compiler.ir.Ir.IrProgram):Null<String> {
			var assembler = new compiler.backend.hl.incremental.HlModuleAssembler();
			assembler.livePatching = true;
			assembler.irVerified = true;
			assembler.sources = before.sources;
			assembler.assemble(before.ir, [for (fn in before.ir.functions) fn.name], Patch);
			assembler.sources = after.sources;
			try
				assembler.assemble(after.ir, ["Main.scale"], Patch, null, null,
					compiler.ir.IrVerifier.prepare(verified, false))
			catch (error:compiler.core.InternalError)
				return error.message;
			return null;
		}
		var accepted = patch(after.ir), refused = patch(before.ir);
		if (accepted != null)
			throw 'a sound adapter was refused: $accepted';
		if (refused == null || !refused.contains("IR verification failed for Main.scale"))
			throw 'an adapter that calls Main.scale with the wrong arguments was not refused: $refused';
	}

	static function source(version:Int):String
		return callee[version] + "function main():Int return Other.twice(5) * 1000 + scale(1);\n";

	static function fresh(build:Dynamic):Int {
		var module =
			LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(build.artifact)).toBytes(),
			BackendArtifacts.hashLink(build.artifact).runtimeIdentity).unwrap();
		var value = module.callInt(module.requireFunctionId("Main.main"));
		module.dispose();
		return value;
	}

	static function expect(actual:Int, expected:Int, label:String):Void
		if (actual != expected)
			throw '$label: the program returned $actual instead of $expected';
}
