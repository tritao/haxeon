package build;

import compiler.core.InternalError;
import haxe.Json;
import haxe.io.Path;
import project.ManifestSchema.ManifestObject;
import sys.FileSystem;
import sys.io.File;

/** One member project of a workspace build. */
@:nullSafety(Strict)
class WorkspaceProject {
	public final name:String;

	/** Absolute path of the project's manifest (haxeon.toml or haxeon.json). */
	public final manifestPath:String;

	public final tags:Array<String>;

	/**
	 * Whether a passing test run may be skipped while its inputs are unchanged. Turn it off for suites that
	 * are not hermetic, such as ones that depend on the clock, the network or a peer process.
	 */
	public final cacheTests:Bool;

	/**
	 * Extra files a test reads at run time, absolute. Its module, the runtime, its native libraries and its
	 * own project directory are always inputs; list data that lives elsewhere.
	 */
	public final testInputs:Array<String>;

	/**
	 * How many processes the project's tests are split across. Each runs the program with `--shard I/N` (see
	 * `haxeon.test.Shards`), so a suite of independent groups takes as long as its slowest shard. One means the program runs
	 * once, with no arguments.
	 */
	public final shards:Int;

	public function new(name:String, manifestPath:String, tags:Array<String>, cacheTests:Bool = true,
			?testInputs:Array<String>, shards:Int = 1) {
		this.name = name;
		this.manifestPath = manifestPath;
		this.tags = tags.copy();
		this.cacheTests = cacheTests;
		this.testInputs = testInputs == null ? [] : testInputs.copy();
		this.shards = shards;
	}

	public function hasTag(tag:String):Bool
		return tags.indexOf(tag) >= 0;
}

/**
 * Explicit list of projects that build as one graph:
 * `{"version": 1, "buildDir": "build/workspace", "projects": [{"path": "kit/tests/haxeon.json", "name": "kit", "tags": []}]}`.
 * Paths are relative to the workspace file. Tags let a caller skip projects that need MuJoCo, a display, or CadKit.
 */
@:nullSafety(Strict)
class WorkspaceManifest {
	public final path:String;
	public final root:String;
	public final buildRoot:String;
	public final projects:Array<WorkspaceProject>;

	function new(path:String, root:String, buildRoot:String, projects:Array<WorkspaceProject>) {
		this.path = path;
		this.root = root;
		this.buildRoot = buildRoot;
		this.projects = projects.copy();
	}

	public static function load(path:String):WorkspaceManifest {
		var absolute = Path.normalize(FileSystem.fullPath(path)),
			root = Path.directory(absolute),
			parsed:Dynamic;
		try {
			parsed = Json.parse(File.getContent(absolute));
		} catch (error:haxe.Exception) {
			throw new InternalError('Invalid workspace file $absolute: $error');
		}
		var document = ManifestObject.tryOf(parsed, absolute),
			version:Dynamic = document == null ? null : document.rawField("version");
		if (document == null || version != 1)
			throw new InternalError('Workspace file $absolute must declare "version": 1');
		var buildDir = document.nullableString("buildDir"),
			entries = document.optionalArray("projects");
		if (entries == null || entries.length == 0)
			throw new InternalError('Workspace file $absolute must list at least one project');
		var projects:Array<WorkspaceProject> = [],
			seen = new Map<String, Bool>();
		for (rawEntry in entries) {
			var entry = ManifestObject.tryOf(rawEntry, absolute),
				relative = entry == null ? null : entry.nullableString("path");
			if (entry == null || relative == null)
				throw new InternalError('Every project in $absolute needs a "path"');
			if (relative.length == 0)
				throw new InternalError('Every project in $absolute needs a "path"');
			var manifestPath = Path.normalize(Path.join([root, relative])),
				declaredName = entry.nullableString("name"),
				name = declaredName == null ? defaultName(relative) : declaredName,
				tags = entry.stringArray("tags", []);
			if (!FileSystem.exists(manifestPath))
				throw new InternalError('Workspace project "$name" not found: $manifestPath');
			if (seen.exists(name))
				throw new InternalError('Duplicate workspace project name "$name"');
			seen.set(name, true);
			var cache = entry.optionalBool("cache", true),
				inputs = entry.stringArray("inputs", []),
				declaredShards = entry.optionalNumber("shards"),
				projectDirectory = Path.directory(manifestPath);
			// Read as a number, not an Int: a JSON 1.5 must be refused, not truncated to 1 on the way in.
			if (declaredShards != null && (declaredShards != Math.floor(declaredShards) || declaredShards < 1))
				throw new InternalError('Workspace project "$name": "shards" must be a whole number of at least 1');
			projects.push(new WorkspaceProject(name, manifestPath, tags, cache,
				[for (input in inputs) Path.normalize(Path.join([projectDirectory, input]))],
				declaredShards == null ? 1 : Std.int(declaredShards)));
		}
		return new WorkspaceManifest(absolute, root, Path.normalize(Path.join([
			root,
			buildDir == null ? "build/workspace" : buildDir
		])), projects);
	}

	/** `animkit/tests/haxeon.json` becomes `animkit/tests`. */
	static function defaultName(relative:String):String {
		var directory = Path.directory(Path.normalize(relative));
		return directory == "" ? relative : directory;
	}
}
