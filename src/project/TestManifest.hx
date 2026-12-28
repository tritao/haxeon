package project;

import compiler.core.InternalError;
import compiler.core.UsageError;
import project.ManifestSchema.ManifestObject;

/**
 * The `[test]` section of a haxeon.toml, which makes the project one of the tests of a workspace that finds it by its `members`:
 *
 *   [test]
 *   name = "cadkit"       # the package's name when left out, or the directory's
 *   tags = ["cadkit"]
 *   shards = 4
 *   cache = false
 *   inputs = ["../data"]
 *
 * Every key is optional and means what it does in a workspace file's `[[projects]]` (`build.WorkspaceManifest.WorkspaceProject`).
 */
class TestManifest {
	static final KEYS = ["name", "tags", "shards", "cache", "inputs"];

	public final name:Null<String>;
	public final tags:Array<String>;
	public final shards:Int;
	public final cache:Bool;

	/** Files the tests read at run time, relative to the manifest. */
	public final inputs:Array<String>;

	function new(name:Null<String>, tags:Array<String>, shards:Int, cache:Bool, inputs:Array<String>) {
		this.name = name;
		this.tags = tags;
		this.shards = shards;
		this.cache = cache;
		this.inputs = inputs;
	}

	/** The `[test]` section of the manifest `raw` at `path`, or null when it has none. */
	public static function parse(raw:ManifestObject, path:String):Null<TestManifest> {
		var declared:Dynamic = raw.rawField("test");
		if (declared == null)
			return null;
		var table = ManifestObject.tryOf(declared, '$path test');
		if (table == null)
			throw new UsageError('$path "test" must be a table');
		for (key in table.keys())
			if (KEYS.indexOf(key) < 0)
				throw new UsageError('$path "test" has unknown setting "$key" (known: ${KEYS.join(", ")})');
		return new TestManifest(table.optionalNullableString("name"), table.stringArray("tags", []),
			parseShards(table, '$path test'), table.optionalBool("cache", true), table.stringArray("inputs", []));
	}

	/** `shards` of `table`, 1 when it is left out; `owner` names the project in errors. */
	public static function parseShards(table:ManifestObject, owner:String):Int {
		var declared = table.optionalNumber("shards");
		if (declared == null)
			return 1;
		// Read as a number, not an Int: a JSON/TOML 1.5 must be refused, not truncated to 1 on the way in.
		if (declared != Math.floor(declared) || declared < 1)
			throw new InternalError('$owner: "shards" must be a whole number of at least 1');
		return Std.int(declared);
	}
}
