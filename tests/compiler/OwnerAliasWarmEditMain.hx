using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;

/**
 * Two things a warm build keeps from the last one, each of which an edit can take away.
 *
 * A generic owner is shared by the types that lower to it (`IntMap<Name>` and `IntMap<Id>`),
 * and a build keeps the types its kept code holds. An edit that renames a type only the edited code held leaves the owner and
 * drops that name, as a fresh build does.
 *
 * A build types a second time when a fact that lowering read changes, as the openness of a structure does here. An edited generic
 * function's specialization, which only unchanged code calls, is made again by both typings, not by the first alone.
 */
class OwnerAliasWarmEditMain {
	static final KEPT = "class Kept { public static function count():Int { var names = new haxe.ds.IntMap<Name>(); "
		+ "names.set(1, new Name()); return names.exists(1) ? 1 : 0; } } class Name { public function new() {} }";

	/** A map of a class named `name`, which the renaming edit changes. */
	static function edited(name:String):String
		return 'class $name { } class Edited { public static function count():Int { var values = new haxe.ds.IntMap<$name>(); '
			+ "return values.exists(1) ? 1 : 0; } }";

	static function util(body:String):String
		return 'class Util { public static function pick<T>(values:Array<T>):T { $body } }';

	/** Unchanged: the only caller of `Util.pick`, which reads nothing the edit moves. */
	static final CALLER = "class Caller { public static function run():Int { var total = 0; "
		+ "for (i in 0...3) total += Util.pick([i, 1]); return total; } }";

	/** Unchanged: reads the shape `Opener` opens, so its IR is made again, which takes a second typing. */
	static final READER = "class Reader { public static function read(point:{x:Int}):Int return point.x; }";

	static function opener(open:Bool):String
		return "class Opener { public static function read(value:Dynamic):Int { "
			+ (open ? "var point:{x:Int} = value; return point.x;" : "return 0;") + " } }";

	static final MAIN = "class Main { static function main():Int return Kept.count() + Edited.count() "
		+ "+ Caller.run() + Reader.read({x: 1}) + Opener.read({x: 2}); }";

	static function main():Void {
		var failures:Array<String> = [];
		for (check in [false, true]) {
			var checked = check ? ", checked" : "";
			replay(failures, "a renamed type of a shared owner" + checked, check, [
				"Main.hx" => MAIN,
				"Kept.hx" => KEPT,
				"Edited.hx" => edited("Id"),
				"Util.hx" => util("return values[0];"),
				"Caller.hx" => CALLER,
				"Reader.hx" => READER,
				"Opener.hx" => opener(false)
			], ["Edited.hx" => edited("Tag")]);
			replay(failures, "an edited generic function in a build that types twice" + checked, check, [
				"Main.hx" => MAIN,
				"Kept.hx" => KEPT,
				"Edited.hx" => edited("Id"),
				"Util.hx" => util("return values[0];"),
				"Caller.hx" => CALLER,
				"Reader.hx" => READER,
				"Opener.hx" => opener(false)
			], [
				"Util.hx" => util("return values[values.length - 1];"),
				"Opener.hx" => opener(true)
			]);
		}
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("OK");
	}

	/** Builds `files`, then `edits` of them warm, which must give the bytes and generic owner types of a fresh build. */
	static function replay(failures:Array<String>, label:String, check:Bool, files:Map<String, String>,
			edits:Map<String, String>):Void {
		try {
			var session = compilerOf(files, check);
			session.compile("Main");
			for (path => text in edits) {
				files.set(path, text);
				session.update(path, text);
			}
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = compilerOf(files, false).withClassIdsOf(session),
				expected = fresh.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(expected) != 0)
				failures.push('$label: the warm module differs from a fresh one');
			var warmOwners = ownerTypes(session), freshOwners = ownerTypes(fresh);
			if (warmOwners != freshOwners)
				failures.push('$label: the warm program names its generic owners for other types than a fresh one\n'
					+ 'warm:  $warmOwners\nfresh: $freshOwners');
		} catch (error:Dynamic)
			failures.push('$label: $error');
	}

	static function ownerTypes(compiler:Compiler):String {
		var program = compiler.lastTypedProgram;
		if (program == null)
			throw "no typed program";
		var types = [for (type in program.genericOwnerAliases.keys()) type];
		types.sort(Reflect.compare);
		return types.join(" ");
	}

	static function compilerOf(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({checkReuse: check, keepSession: true, compatHaxe: true});
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
