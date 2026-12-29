package haxeon.plugins;

import std.collections.ReadonlyArray;
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonValue;

/**
	Declarative metadata for a `.hx` source plugin, readable before compiling any plugin code.
	Supports both directory manifests (`plugin.json`) and zero-config single-file `.hx` plugins.
 **/
struct PluginManifest {
	/** Stable unique plugin identifier (for example `"user.demo"`). */
	public final id:String;

	/** Semantic version string (default `"0.1.0"`). */
	public final version:String;

	/** Host plugin API version required by this plugin (default `1`). */
	public final apiVersion:Int;

	/** Human-readable display name, or empty to fall back to `id`. */
	public final displayName:String;

	/** Entry Haxeon module name (for example `"Main"` for `Main.hx`). */
	public final entry:String;

	/** Resolved on-disk `.hx` source paths belonging to this plugin. */
	public final sources:ReadonlyArray<String>;

	/** IDs of other plugins/extensions that must be loaded before this one. */
	public final dependsOn:ReadonlyArray<String>;

	/** Declarative capability identifiers requested by this plugin. */
	public final capabilities:ReadonlyArray<String>;

	/** Root directory of this plugin on disk. */
	public final directory:String;

	/** Default filename for directory-based declarative plugin manifests. */
	public static inline final MANIFEST_FILE = "plugin.json";

	/** Creates a zero-config manifest for a single standalone `.hx` source file. */
	public static function fromSourceFile(sourcePath:String, apiVersion:Int = 1):PluginManifest {
		var stem = fileStem(sourcePath);
		var dir = parentDir(sourcePath);
		return PluginManifest("user." + stem.toLowerCase(), "0.1.0", apiVersion, "", stem, [sourcePath], [], [], dir);
	}

	/** Loads and parses a `plugin.json` manifest file from disk. */
	public static function loadJsonFile(manifestPath:String):Result<PluginManifest, String> {
		var text = switch Files.readText(manifestPath) {
			case Ok(content): content;
			case Err(err): return Err('Cannot read plugin manifest "$manifestPath": ${err.describe()}');
		};
		return parseJson(text, parentDir(manifestPath));
	}

	/** Parses a JSON plugin manifest string, resolving relative `sources` against `baseDir`. */
	public static function parseJson(jsonText:String, baseDir:String):Result<PluginManifest, String> {
		var parsed:JsonValue = switch Json.parse(jsonText) {
			case Ok(v): v;
			case Err(err): return Err('Invalid plugin manifest JSON: $err');
		};
		var obj = parsed.asObject();
		if (obj == null)
			return Err("Plugin manifest root must be a JSON object");
		var id = obj.string("id")?.trim() ?? "";
		if (id.isEmpty())
			return Err("Plugin manifest requires a non-empty \"id\"");
		var version = obj.string("version")?.trim() ?? "0.1.0";
		if (version.isEmpty())
			version = "0.1.0";
		var apiVersion = obj.int("apiVersion") ?? 1;
		var displayName = obj.string("displayName") ?? "";

		var rawSources = readStringArray(obj.field("sources"));
		var singleSource = obj.string("source");
		if (singleSource != null && !singleSource.trim().isEmpty())
			rawSources.push(singleSource.trim());
		if (rawSources.length == 0)
			return Err('Plugin manifest "$id" requires at least one source file');

		var basePath:Path = baseDir;
		var resolvedSources:Array<String> = [];
		for (src in rawSources) {
			var resolved = isAbsolute(src) ? src : basePath.join(src).toString();
			resolvedSources.push(resolved);
		}
		var entry = obj.string("entry")?.trim() ?? "";
		if (entry.isEmpty())
			entry = fileStem(resolvedSources[0]);

		var dependsOn = readStringArray(obj.field("dependsOn"));
		var capabilities = readStringArray(obj.field("capabilities"));
		return Ok(PluginManifest(id, version, apiVersion, displayName, entry, resolvedSources, dependsOn, capabilities,
			baseDir));
	}

	/**
		Discovers plugins in `directory` (both `<subdir>/plugin.json` folders and top-level `*.hx` files),
		sorted deterministically by path.
	 **/
	public static function discoverDirectory(directory:String,
			defaultApiVersion:Int = 1):Result<Array<PluginManifest>, String> {
		var dirPath:Path = directory;
		var entries = switch Files.list(dirPath) {
			case Ok(list): list;
			case Err(err): return Err('Cannot list plugins directory "$directory": ${err.describe()}');
		};
		entries.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		var found:Array<PluginManifest> = [];
		for (entry in entries) {
			var entryPath = dirPath.join(entry.name);
			if (entry.kind == Directory) {
				var manifestPath = entryPath.join(MANIFEST_FILE).toString();
				var hasManifest = switch Files.metadata(manifestPath) {
					case Ok(meta): meta.isFile();
					case Err(_): false;
				};
				if (hasManifest) {
					switch loadJsonFile(manifestPath) {
						case Ok(manifest): found.push(manifest);
						case Err(err): return Err(err);
					}
				}
			} else if (entry.kind == File && entry.name.endsWith(".hx")) {
				found.push(fromSourceFile(entryPath.toString(), defaultApiVersion));
			}
		}
		return Ok(found);
	}

	/** Discovers manifests from either a single `plugin.json`, a single `.hx` file, or a directory of plugins. */
	public static function discoverPath(path:String, defaultApiVersion:Int = 1):Result<Array<PluginManifest>, String> {
		return switch Files.metadata(path) {
			case Ok(meta) if (meta.isDirectory()):
				var directManifest = (path : Path).join(MANIFEST_FILE).toString();
				var hasDirect = switch Files.metadata(directManifest) {
					case Ok(m): m.isFile();
					case Err(_): false;
				};
				if (hasDirect) {
					switch loadJsonFile(directManifest) {
						case Ok(manifest): Ok([manifest]);
						case Err(err): Err(err);
					}
				} else {
					discoverDirectory(path, defaultApiVersion);
				}
			case Ok(_):
				if (path.endsWith(".json")) {
					switch loadJsonFile(path) {
						case Ok(manifest): Ok([manifest]);
						case Err(err): Err(err);
					}
				} else if (path.endsWith(".hx")) {
					Ok([fromSourceFile(path, defaultApiVersion)]);
				} else {
					Err('Unsupported plugin path "$path" (expected .hx, plugin.json, or directory)');
				}
			case Err(err):
				Err('Plugin path "$path" is not accessible: ${err.describe()}');
		};
	}

	static function readStringArray(value:Null<JsonValue>):Array<String> {
		if (value == null)
			return [];
		var out:Array<String> = [];
		if (value is List(items)) {
			for (item in items) {
				if (item is Text(text)) {
					var trimmed = text.trim();
					if (!trimmed.isEmpty())
						out.push(trimmed);
				}
			}
		}
		return out;
	}

	static function fileStem(path:String):String {
		var afterSlash = path.splitOnceLast("/")?.after ?? path;
		var fileName = afterSlash.splitOnceLast("\\")?.after ?? afterSlash;
		return fileName.endsWith(".hx") ? fileName.removeSuffix(".hx") : fileName;
	}

	static function parentDir(path:String):String {
		var splitSlash = path.splitOnceLast("/");
		if (splitSlash != null)
			return splitSlash.before;
		var splitBack = path.splitOnceLast("\\");
		if (splitBack != null)
			return splitBack.before;
		return ".";
	}

	static function isAbsolute(path:String):Bool {
		if (path.startsWith("/") || path.startsWith("\\"))
			return true;
		var colon = path.splitOnce(":");
		return colon != null && colon.before.byteLength() == 1;
	}
}
