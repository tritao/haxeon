import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.query.QueryStore.StoredQueries;

/**
 * An anonymous structure that only a static field's initializer uses stays in the program of a session restarted from the store
 * an edited one saved. That session's last build typed only the edit, so its own list of structures lacks this one, and the
 * restored module, which has no syntax, has to tell from its declarations that the field still has its initializer
 * (`ModuleStructures.declared`). Otherwise the stored boot function names an object the program does not have (`Object type must
 * be registered before use`). Each build is compared with a fresh compiler's.
 */
class InitializerStructureRestartMain {
	static inline final IDENTITY = "initializer structure test";

	static final TABLE = "class Table { static final count:Int = [{label: \"a\", size: 3}].length; "
		+ "public static function size():Int return count; }";

	/** The same field without the structure, which leaves the program with it. */
	static final PLAIN = "class Table { static final count:Int = [3].length; "
		+ "public static function size():Int return count; }";

	static final failures:Array<String> = [];

	static function main():Void {
		for (packageCode in [false, true])
			for (checkReuse in [false, true]) {
				replay("restarted after an edit", packageCode, checkReuse, [Build(1), Build(2), Restart, Build(2)]);
				replay("edited after that restart", packageCode, checkReuse,
					[Build(1), Build(2), Restart, Build(3), Restart, Build(3), Build(4)]);
				replay("restarted twice, with an edit between", packageCode, checkReuse,
					[Build(1), Restart, Build(2), Build(3), Restart, Build(3), Restart, Build(3)]);
				replay("the initializer edited after the restart", packageCode, checkReuse,
					[Build(1), Build(2), Restart, BuildPlain(2), Restart, BuildPlain(2), Build(2)]);
			}
		bootReferencesStay();
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a structure only a static initializer uses stays in the program of a session restarted after an edit");
	}

	/**
	 * What the boot functions reference (`SessionState.staticReferences`) stays in the store of a session that keeps them while a
	 * module is added and deleted, whether it made them or loaded them: a restart decodes no body to find it.
	 */
	static function bootReferencesStay():Void {
		var target = session([], false);
		for (generation in 0...3) {
			var built = build(target, TABLE, 1, false), decoded = built.metrics.storedBodiesDecoded ?? "0 of 0";
			if (generation > 0 && !decoded.startsWith("0 of "))
				failures.push('restart $generation after modules were added and deleted decoded stored bodies: $decoded');
			for (round in 0...2) {
				target.update("Added.hx",
					"class Added { public static function run(by:Int):Int return by <= 0 ? 0 : run(by - 1); }");
				target.update("Main.hx", "function main():Int return Table.size() + Added.run(3);");
				target.compile("Main", null, false);
				target.remove("Added.hx");
				build(target, TABLE, 1, false);
			}
			target.state.storedModules.capture(target.state);
			target = session([target.state.queries.save(IDENTITY, true).bytes()], false);
		}
	}

	static function replay(what:String, packageCode:Bool, checkReuse:Bool, steps:Array<Step>):Void {
		var target = session([], checkReuse), segments:Array<haxe.io.Bytes> = [];
		for (index in 0...steps.length) {
			var failure = try {
				switch steps[index] {
					case Restart:
						target.state.storedModules.capture(target.state);
						segments.push(target.state.queries.save(IDENTITY, segments.length == 0).bytes());
						target = session(segments, checkReuse);
						null;
					case Build(edit):
						compare(target, TABLE, edit, packageCode);
					case BuildPlain(edit):
						compare(target, PLAIN, edit, packageCode);
				}
			} catch (error:haxe.Exception) error.message;
			if (failure != null) {
				failures.push('$what (package code: $packageCode, --check-reuse: $checkReuse), step ${index + 1}: $failure');
				return;
			}
		}
	}

	static function compare(target:Compiler, table:String, edit:Int, packageCode:Bool):Null<String>
		return bytes(build(target, table, edit, packageCode))
			.sameBytes(bytes(build(session([], false), table, edit, packageCode)))
			? null : "wrote other bytes than a fresh build";

	static function build(target:Compiler, table:String, edit:Int, packageCode:Bool):CompileResult {
		target.update("Table.hx", table, null, null, packageCode);
		target.update("Main.hx", 'function main():Int return Table.size() + $edit;');
		return target.compile("Main", null, false);
	}

	static function bytes(result:CompileResult)
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(result.artifact));

	static function session(segments:Array<haxe.io.Bytes>, checkReuse:Bool):Compiler {
		var result = segments.length == 0 ? new Compiler("stdlib") : new Compiler("stdlib", null, null,
			new StoredQueries(IDENTITY, segments.copy(), true));
		result.options = new CompileOptions({checkReuse: checkReuse, compatHaxe: true});
		result.livePatching = false;
		return result;
	}
}

private enum Step {
	/** Builds with `Main` as `edit` writes it. */
	Build(edit:Int);

	/** `Build` with the initializer that uses no structure. */
	BuildPlain(edit:Int);

	/** The session starts again from the store it saved. */
	Restart;
}
