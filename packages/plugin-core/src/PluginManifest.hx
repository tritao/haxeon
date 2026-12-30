package haxeon.plugins;

import std.collections.ReadonlyArray;
import std.fs.Files;
import std.fs.Path;
import std.toml.Toml;
import std.toml.TomlTable;
import std.toml.TomlValue;

/**
	Declarative metadata for a `.hx` source plugin, readable before compiling any plugin code.
	Supports `plugin.toml`, a `[plugin]` section inside `haxeon.toml`, and zero-config standalone `.hx` files.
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

	/** Optional host targets this plugin supports (e.g. `["editor"]`, `["headless"]`); empty matches all targets. */
	public final targets:ReadonlyArray<String> = [];

	/** Parsed TOML root table when loaded from `plugin.toml` or `haxeon.toml`, enabling single-pass host sections. */
	public final rawTable:Null<TomlTable> = null;

	/** Default filename for directory-based declarative plugin manifests. */
	public static inline final MANIFEST_FILE = "plugin.toml";

	/** Optional package manifest filename that may carry a `[plugin]` table. */
	public static inline final PACKAGE_FILE = "haxeon.toml";

	/** Returns the `[plugin]` table when present, otherwise the root TOML table (or `null` for standalone `.hx`). */
	public function pluginSection():Null<TomlTable> {
		var root = rawTable;
		return root == null ? null : (root.table("plugin") ?? root);
	}

	/** Reads a host-specific TOML table from `[plugin]` (or top-level) without re-parsing the manifest file. */
	public function hostTable(name:String):Null<TomlTable> {
		var section = pluginSection();
		var found = section?.table(name);
		return found ?? rawTable?.table(name);
	}

	/** Reads a host-specific TOML array (for example `[[commands]]`) without re-parsing the manifest file. */
	public function hostArray(name:String):Null<Array<TomlValue>> {
		var section = pluginSection();
		var found = section?.array(name);
		return found ?? rawTable?.array(name);
	}

	/** Reads a host-specific TOML string field without re-parsing the manifest file. */
	public function hostString(name:String):Null<String> {
		var section = pluginSection();
		var found = section?.string(name);
		return found ?? rawTable?.string(name);
	}

	/** Returns whether this manifest is compatible with `target` (empty `targets` matches every target). */
	public function matchesTarget(target:Null<String>):Bool {
		if (target == null)
			return true;
		var wanted = target.trim().toLowerCase();
		if (wanted.isEmpty() || targets.length == 0)
			return true;
		for (candidate in targets) {
			if (candidate.trim().toLowerCase() == wanted)
				return true;
		}
		return false;
	}

	/** Creates a zero-config manifest for a single standalone `.hx` source file. */
	public static function fromSourceFile(sourcePath:String, apiVersion:Int = 1):PluginManifest {
		var stem = fileStem(sourcePath);
		var dir = parentDir(sourcePath);
		return PluginManifest("user." + stem.toLowerCase(), "0.1.0", apiVersion, "", stem, [sourcePath], [], [], dir,
			[]);
	}

	/** Loads and parses a `plugin.toml` (or `haxeon.toml` with `[plugin]`) manifest file from disk. */
	public static function loadTomlFile(manifestPath:String):Result<PluginManifest, String> {
		var text = switch Files.readText(manifestPath) {
			case Ok(content): content;
			case Err(err): return Err('Cannot read plugin manifest "$manifestPath": ${err.describe()}');
		};
		return parseToml(text, parentDir(manifestPath));
	}

	/**
		Parses a TOML plugin manifest string, resolving relative `sources` against `baseDir`.
		Accepts either top-level fields (`plugin.toml`) or a `[plugin]` table (with fallback metadata from `[package]`).
	 **/
	public static function parseToml(tomlText:String, baseDir:String):Result<PluginManifest, String> {
		var root = switch Toml.parse(tomlText) {
			case Ok(table): table;
			case Err(err): return Err('Invalid plugin manifest TOML: $err');
		};
		return parseTomlTable(root, baseDir);
	}

	/**
		Builds a `PluginManifest` from an already-parsed TOML `root` table, resolving relative `sources`
		against `baseDir` and retaining `root` in `rawTable` so hosts never need to parse TOML twice.
	 **/
	public static function parseTomlTable(root:TomlTable, baseDir:String):Result<PluginManifest, String> {
		var pkgTable = root.table("package");
		var pluginTable = root.table("plugin") ?? root;

		var id = (pluginTable.string("id") ?? pkgTable?.string("name") ?? "").trim();
		if (id.isEmpty())
			return Err("Plugin manifest requires a non-empty \"id\"");
		var version = (pluginTable.string("version") ?? pkgTable?.string("version") ?? "0.1.0").trim();
		if (version.isEmpty())
			version = "0.1.0";
		var apiVersion = pluginTable.int("apiVersion") ?? 1;
		var displayName = pluginTable.string("displayName") ?? "";

		var rawSources = readStringArray(pluginTable.array("sources"));
		var singleSource = pluginTable.string("source");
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
		var entry = (pluginTable.string("entry") ?? "").trim();
		if (entry.isEmpty())
			entry = fileStem(resolvedSources[0]);

		var dependsOn = readStringArray(pluginTable.array("dependsOn"));
		var capabilities = readStringArray(pluginTable.array("capabilities"));
		var targets = readStringArray(pluginTable.array("targets"));
		return Ok(PluginManifest(id, version, apiVersion, displayName, entry, resolvedSources, dependsOn, capabilities,
			baseDir, targets, root));
	}

	/**
		Discovers plugins in `directory` (`<subdir>/plugin.toml`, `<subdir>/haxeon.toml` containing `[plugin]`,
		and top-level `*.hx` files), sorted deterministically by name.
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
				if (isFile(manifestPath)) {
					switch loadTomlFile(manifestPath) {
						case Ok(manifest): found.push(manifest);
						case Err(err): return Err(err);
					}
				} else {
					var pkgPath = entryPath.join(PACKAGE_FILE).toString();
					if (isFile(pkgPath)) {
						switch loadPackageManifestIfPresent(pkgPath) {
							case Ok(manifest) if (manifest != null): found.push(manifest);
							case Ok(_):
							case Err(err): return Err(err);
						}
					}
				}
			} else if (entry.kind == File && entry.name.endsWith(".hx")) {
				found.push(fromSourceFile(entryPath.toString(), defaultApiVersion));
			}
		}
		return Ok(found);
	}

	/** Discovers manifests from a `plugin.toml`, a `haxeon.toml` with `[plugin]`, a `.hx` file, or a directory. */
	public static function discoverPath(path:String, defaultApiVersion:Int = 1):Result<Array<PluginManifest>, String> {
		return switch Files.metadata(path) {
			case Ok(meta) if (meta.isDirectory()):
				var dirPath:Path = path;
				var directManifest = dirPath.join(MANIFEST_FILE).toString();
				if (isFile(directManifest)) {
					switch loadTomlFile(directManifest) {
						case Ok(manifest): Ok([manifest]);
						case Err(err): Err(err);
					}
				} else {
					var directPkg = dirPath.join(PACKAGE_FILE).toString();
					if (isFile(directPkg)) {
						switch loadPackageManifestIfPresent(directPkg) {
							case Ok(manifest) if (manifest != null): Ok([manifest]);
							case Ok(_): discoverDirectory(path, defaultApiVersion);
							case Err(err): Err(err);
						}
					} else {
						discoverDirectory(path, defaultApiVersion);
					}
				}
			case Ok(_):
				if (path.endsWith(".toml")) {
					switch loadTomlFile(path) {
						case Ok(manifest): Ok([manifest]);
						case Err(err): Err(err);
					}
				} else if (path.endsWith(".hx")) {
					Ok([fromSourceFile(path, defaultApiVersion)]);
				} else {
					Err('Unsupported plugin path "$path" (expected .hx, plugin.toml, haxeon.toml, or directory)');
				}
			case Err(err):
				Err('Plugin path "$path" is not accessible: ${err.describe()}');
		};
	}

	/** Discovers manifests at `path` and filters to those matching `target` (empty `targets` always matches). */
	public static function discoverPathForTarget(path:String, target:Null<String>,
			defaultApiVersion:Int = 1):Result<Array<PluginManifest>, String> {
		return discoverPathsForTarget([path], target, defaultApiVersion);
	}

	/** Discovers manifests across multiple `paths` in order and filters to those matching `target`. */
	public static function discoverPathsForTarget(paths:ReadonlyArray<String>, target:Null<String>,
			defaultApiVersion:Int = 1):Result<Array<PluginManifest>, String> {
		var filtered:Array<PluginManifest> = [];
		var filterActive = target != null && !target.trim().isEmpty();
		for (path in paths) {
			var all = discoverPath(path, defaultApiVersion)?;
			for (manifest in all) {
				if (!filterActive || manifest.matchesTarget(target))
					filtered.push(manifest);
			}
		}
		return Ok(filtered);
	}

	static function isFile(path:String):Bool {
		return switch Files.metadata(path) {
			case Ok(meta): meta.isFile();
			case Err(_): false;
		};
	}

	static function loadPackageManifestIfPresent(path:String):Result<Null<PluginManifest>, String> {
		var text = switch Files.readText(path) {
			case Ok(content): content;
			case Err(_): return Ok(null);
		};
		var root = switch Toml.parse(text) {
			case Ok(table): table;
			case Err(_): return Ok(null);
		};
		if (root.table("plugin") == null)
			return Ok(null);
		return switch parseTomlTable(root, parentDir(path)) {
			case Ok(manifest): Ok(manifest);
			case Err(err): Err(err);
		};
	}

	static function readStringArray(items:Null<Array<TomlValue>>):Array<String> {
		if (items == null)
			return [];
		var out:Array<String> = [];
		for (item in items) {
			if (item is String(text)) {
				var trimmed = text.trim();
				if (!trimmed.isEmpty())
					out.push(trimmed);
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
