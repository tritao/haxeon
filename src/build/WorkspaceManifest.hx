package build;

import compiler.core.InternalError;
import compiler.core.UsageError;
import haxe.Json;
import haxe.io.Path;
import portable.toml.TomlParser;
import portable.toml.TomlPrinter;
import project.ManifestSchema;
import project.ManifestSchema.ManifestObject;
import sys.FileSystem;
import sys.io.File;

/** One member project of a workspace build. */
class WorkspaceProject {
	public final name:String;

	/** Absolute path of the project's manifest (haxeon.toml). */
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
	 * `std.test.Shards`), so a suite of independent groups takes as long as its slowest shard. One means the program runs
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
 * Explicit list of projects that build as one graph, in `NAME.workspace.toml` (or legacy `NAME.workspace.json`):
 *
 *   version = 1
 *   buildDir = "build/workspace"
 *
 *   [[projects]]
 *   path = "kit/tests/haxeon.toml"
 *   name = "kit"
 *   tags = []
 *
 * Paths are relative to the workspace file. Tags let a caller skip projects that need MuJoCo, a display, or CadKit.
 */
class WorkspaceManifest {
	/** The primary workspace manifest suffix: `materia.workspace.toml`. */
	public static inline final TOML_SUFFIX = ".workspace.toml";

	/** The legacy JSON workspace manifest suffix, still accepted for transition and `haxeon migrate --workspace`. */
	public static inline final JSON_SUFFIX = ".workspace.json";

	/** The order a written workspace manifest's keys take; other keys follow alphabetically. */
	static final FIELD_ORDER = [
		"version", "buildDir", "defaults", "dependencies", "format", "indent", "indentWidth", "lineWidth", "lint",
		"forbidCompat", "exclude", "excludeFiles", "allowSplitPackages", "layering", "layers", "applicationOnly",
		"projects", "path",
		"name", "tags", "cache", "inputs", "shards"
	];

	public final path:String;
	public final root:String;
	public final buildRoot:String;
	public final projects:Array<WorkspaceProject>;
	public final defaults:Null<project.PackageManifest.WorkspaceDefaults>;
	public final dependencies:Map<String, project.sources.PackageSource>;

	function new(path:String, root:String, buildRoot:String, projects:Array<WorkspaceProject>,
			?defaults:project.PackageManifest.WorkspaceDefaults,
			?dependencies:Map<String, project.sources.PackageSource>) {
		this.path = path;
		this.root = root;
		this.buildRoot = buildRoot;
		this.projects = projects.copy();
		this.defaults = defaults;
		this.dependencies = dependencies == null ? new Map() : dependencies;
	}

	public static function isToml(path:String):Bool
		return Path.extension(path).toLowerCase() == "toml";

	public static function isWorkspaceTomlName(name:String):Bool
		return StringTools.endsWith(name, TOML_SUFFIX);

	public static function isWorkspaceJsonName(name:String):Bool
		return StringTools.endsWith(name, JSON_SUFFIX);

	public static function isWorkspaceName(name:String):Bool
		return isWorkspaceTomlName(name) || isWorkspaceJsonName(name);

	/** Files (not directories) in `directory` ending with `suffix`, sorted by name. */
	public static function filesWithSuffix(directory:String, suffix:String):Array<String> {
		if (!FileSystem.exists(directory) || !FileSystem.isDirectory(directory))
			return [];
		var names = FileSystem.readDirectory(directory);
		names.sort(Reflect.compare);
		var result:Array<String> = [];
		for (name in names) {
			if (!StringTools.endsWith(name, suffix))
				continue;
			var full = Path.join([directory, name]);
			if (!FileSystem.isDirectory(full))
				result.push(Path.normalize(full));
		}
		return result;
	}

	/**
	 * The workspace file in `directory`, preferring `*.workspace.toml` over `*.workspace.json`, or null when there is none.
	 * Multiple files of the preferred format in the same directory are a usage error.
	 */
	public static function find(directory:String):Null<String> {
		var toml = filesWithSuffix(directory, TOML_SUFFIX);
		if (toml.length == 1)
			return toml[0];
		if (toml.length > 1)
			throw new UsageError('Multiple workspace files found in $directory ('
				+ [for (file in toml) Path.withoutDirectory(file)].join(", ") + '); pass --workspace PATH');
		var json = filesWithSuffix(directory, JSON_SUFFIX);
		if (json.length == 1)
			return json[0];
		if (json.length > 1)
			throw new UsageError('Multiple workspace files found in $directory ('
				+ [for (file in json) Path.withoutDirectory(file)].join(", ") + '); pass --workspace PATH');
		return null;
	}

	/** The objects and arrays a workspace file holds: TOML for a `.toml` file, else JSON. */
	public static function decode(path:String, content:String):Dynamic {
		try {
			return isToml(path) ? TomlParser.parse(content) : Json.parse(content);
		} catch (error:haxe.Exception) {
			throw new InternalError('Invalid workspace file $path: $error');
		}
	}

	/** A workspace manifest's objects as `*.workspace.toml` text. */
	public static function toToml(raw:Dynamic):String
		return TomlPrinter.print(raw, FIELD_ORDER);

	/**
	 * The `*.workspace.toml` that says what the `*.workspace.json` at `path` says. Checks that the schema is valid, the printed
	 * TOML reads back to the same values (a JSON null means what a missing key means), and the TOML parses cleanly.
	 */
	public static function migrateToToml(path:String, content:String):String {
		parse(path, content, false);
		var raw = decode(path, content), text = toToml(raw), tomlPath = Path.withExtension(path, "toml");
		if (!ManifestSchema.sameValue(raw, TomlParser.parse(text)))
			throw new InternalError('$path cannot be written as TOML without changing it');
		parse(tomlPath, text, false);
		return text;
	}

	public static function load(path:String):WorkspaceManifest {
		var absolute = Path.normalize(FileSystem.fullPath(path)), content:String;
		try {
			content = File.getContent(absolute);
		} catch (error:haxe.Exception) {
			throw new InternalError('Invalid workspace file $absolute: $error');
		}
		return parse(absolute, content, true);
	}

	public static function parse(path:String, content:String, validatePaths:Bool = true):WorkspaceManifest {
		var absolute = Path.normalize(path),
			root = Path.directory(absolute),
			parsed = decode(absolute, content),
			document = ManifestObject.tryOf(parsed, absolute),
			version:Dynamic = document == null ? null : document.rawField("version");
		if (document == null || !isVersionOne(version))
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
			if (validatePaths && !FileSystem.exists(manifestPath))
				throw new InternalError('Workspace project "$name" not found: $manifestPath');
			if (seen.exists(name))
				throw new InternalError('Duplicate workspace project name "$name"');
			seen.set(name, true);
			var cache = entry.optionalBool("cache", true),
				inputs = entry.stringArray("inputs", []),
				declaredShards = entry.optionalNumber("shards"),
				projectDirectory = Path.directory(manifestPath);
			// Read as a number, not an Int: a JSON/TOML 1.5 must be refused, not truncated to 1 on the way in.
			if (declaredShards != null && (declaredShards != Math.floor(declaredShards) || declaredShards < 1))
				throw new InternalError('Workspace project "$name": "shards" must be a whole number of at least 1');
			projects.push(new WorkspaceProject(name, manifestPath, tags, cache,
				[for (input in inputs) Path.normalize(Path.join([projectDirectory, input]))],
				declaredShards == null ? 1 : Std.int(declaredShards)));
		}
		var defaults = project.PackageManifest.parseWorkspaceDefaults(document, absolute),
			dependencies = project.PackageManifest.parseWorkspaceDependencies(document, absolute);
		if (validatePaths) {
			var depNames = [for (name in dependencies.keys()) name];
			depNames.sort(Reflect.compare);
			for (name in depNames) {
				switch dependencies.get(name) {
					case project.sources.PackageSource.Path(relPath) | project.sources.PackageSource.Workspace(relPath):
						var depPath = Path.normalize(Path.isAbsolute(relPath) ? relPath : Path.join([root, relPath]));
						if (!FileSystem.exists(depPath))
							throw new InternalError('Workspace dependency "$name" not found: $depPath');
					case _:
				}
			}
		}
		return new WorkspaceManifest(absolute, root, Path.normalize(Path.join([
			root,
			buildDir == null ? "build/workspace" : buildDir
		])), projects, defaults, dependencies);
	}

	static function isVersionOne(version:Dynamic):Bool {
		if (version == null)
			return false;
		var numeric:Float = if (version is Int)(cast version:Int) else if (version is Float)(cast version:Float)
			else Math.NaN;
		return !Math.isNaN(numeric) && Math.ffloor(numeric) == numeric && Std.int(numeric) == 1;
	}

	/** `animkit/tests/haxeon.toml` becomes `animkit/tests`. */
	static function defaultName(relative:String):String {
		var directory = Path.directory(Path.normalize(relative));
		return directory == "" ? relative : directory;
	}
}
