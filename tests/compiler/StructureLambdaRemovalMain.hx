import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.query.QueryStore.StoredQueries;

/**
 * A function that makes an anonymous structure in a lambda leaves the program with its last call: an edited session writes the bytes
 * a fresh compiler does, with its structure, lambda and formatter gone, and so does one restarted between the two builds. A restarted
 * session does not restore the module that was edited, and has to learn from its stored record what its bodies named before
 * (`StoredModules.readBodyReferences`), or it takes the library function for one the program still reaches.
 */
class StructureLambdaRemovalMain {
	static inline final IDENTITY = "structure lambda removal test";

	static final TABLE = "class Table { public static function rows(n:Int):Int { "
		+ "var make = (label:String) -> {label: label, size: n}; var row:Dynamic = make(\"a\"); return Std.string(row).byteLength(); } "
		+ "public static function plain(n:Int):Int return n; }";

	/** `Main` has a structure of the same shape, whose layout is its own once nothing makes one `Dynamic`. */
	static final OWN = "function own(n:Int):Int { var list = [for (i in 0...n) {label: \"b\", size: i}]; "
		+ "var sum = 0; for (row in list) sum += row.size + row.label.byteLength(); return sum; } ";

	static final USES = OWN + "function main():Int return own(4) + Table.rows(3);";
	static final LEAVES = OWN + "function main():Int return own(4) + Table.plain(3);";

	static final failures:Array<String> = [];

	static function main():Void {
		for (packageCode in [false, true])
			for (checkReuse in [false, true])
				for (inlining in [false, true]) {
					replay("call removed", packageCode, checkReuse, inlining, [Build(USES), Build(LEAVES)]);
					replay("call removed and back", packageCode, checkReuse, inlining, [
						Build(USES),
						Build(LEAVES),
						Build(USES),
						Build(LEAVES)
					]);
					replay("call removed after a restart", packageCode, checkReuse, inlining, [
						Build(USES),
						Restart,
						Build(LEAVES),
						Restart,
						Build(LEAVES)
					]);
				}
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a structure a lambda makes leaves the program with the last call of the lambda's function");
	}

	static function replay(what:String, packageCode:Bool, checkReuse:Bool, inlining:Bool, steps:Array<Step>):Void {
		var target = session([], checkReuse, inlining), segments:Array<haxe.io.Bytes> = [];
		for (index in 0...steps.length) {
			var failure = try {
				switch steps[index] {
					case Restart:
						target.state.storedModules.capture(target.state);
						segments.push(target.state.queries.save(IDENTITY, segments.length == 0).bytes());
						target = session(segments, checkReuse, inlining);
						null;
					case Build(text):
						compare(target, text, packageCode, inlining);
				}
			} catch (error:haxe.Exception) error.message;
			if (failure != null) {
				failures.push('$what (package code: $packageCode, --check-reuse: $checkReuse, inlining: $inlining), step ${index + 1}: $failure');
				return;
			}
		}
	}

	static function compare(target:Compiler, text:String, packageCode:Bool, inlining:Bool):Null<String> {
		var warm = bytes(build(target, text, packageCode)),
			fresh = bytes(build(session([], false, inlining), text, packageCode));
		return warm.sameBytes(fresh) ? null : 'wrote ${warm.length} bytes, a fresh build ${fresh.length}';
	}

	static function build(target:Compiler, text:String, packageCode:Bool):CompileResult {
		target.update("Table.hx", TABLE, null, null, packageCode);
		target.update("Main.hx", text);
		return target.compile("Main", null, false);
	}

	static function bytes(result:CompileResult)
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(result.artifact));

	static function session(segments:Array<haxe.io.Bytes>, checkReuse:Bool, inlining:Bool):Compiler {
		var result = segments.length == 0 ? new Compiler("stdlib") : new Compiler("stdlib", null, null,
			new StoredQueries(IDENTITY, segments.copy(), true));
		result.options = new CompileOptions({checkReuse: checkReuse, compatHaxe: true, inlining: inlining});
		result.livePatching = false;
		return result;
	}
}

private enum Step {
	/** Builds with `Main` as given. */
	Build(text:String);

	/** The session starts again from the store it saved. */
	Restart;
}
