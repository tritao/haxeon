package compiler.formatter;

import compiler.core.DiskFiles;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import compiler.formatter.FormatConfig.FormatConfigTools;
import std.json.JsonValue;

/**
 * The formatting of a source file, from its project: the nearest `format` section above it, else the standard style (tabs, 120
 * columns). `haxeon fmt`, `haxeon lint --fix` and the language server all ask here, so a file formats the same from every tool and
 * editor.
 *
 *   [format]
 *   indent = "tabs"  # or "spaces"
 *   indentWidth = 4
 *   lineWidth = 120
 *
 * (`"format": {"indent": "tabs", "indentWidth": 4, "lineWidth": 120}` in a legacy `.workspace.json` file.)
 *
 * The lookup walks up from the file's directory, stopping at a repository root (a directory containing `.git`, after
 * checking that directory itself). In each directory a manifest (haxeon.toml) with a `format` section
 * decides; else a workspace file there (`NAME.workspace.toml`, preferring TOML over legacy `NAME.workspace.json`, as
 * `haxeon workspace --workspace` reads) with one; else the parent
 * directory is asked. So a nested manifest without a `format` section (a package's tests) takes its enclosing project's,
 * a source in a directory no manifest with a `format` section encloses (a workspace's tools and docs) takes its
 * workspace's, and a git submodule does not silently inherit its superproject's formatting. Two
 * workspace files of the same format in one directory that give different settings are an error.
 *
 * Every key is optional. `indentWidth` is the width of one indentation level: the number of spaces, or the columns a tab counts for
 * when lines are measured.
 */
class ProjectFormat {
	/** The manifest file name (`haxeon.toml`). */
	static inline final MANIFEST = "haxeon.toml";

	/** The primary suffix of a workspace file's name: `materia.workspace.toml`. */
	static inline final WORKSPACE_TOML_SUFFIX = ".workspace.toml";

	/** The legacy JSON suffix of a workspace file's name: `materia.workspace.json`. */
	static inline final WORKSPACE_JSON_SUFFIX = ".workspace.json";

	/** Directory -> the configuration that applies to files in it, filled as lookups walk up. */
	final cache = new Map<String, FormatConfig>();

	public function new() {}

	public static function standard():FormatConfig
		return FormatConfigTools.make(4, false);

	/** The configuration for the file at `path` (it need not exist, so `<dir>/<stdin>` names a directory's). */
	public function forFile(path:String):FormatConfig {
		var directory = Paths.directory(DiskFiles.absolutePath(path)), visited = [], config:Null<FormatConfig> = null;
		while (true) {
			var cached = cache.get(directory);
			if (cached != null) {
				config = cached;
				break;
			}
			visited.push(directory);
			config = manifestFormat(directory) ?? workspaceFormat(directory);
			if (config != null)
				break;
			var parent = parentOf(directory);
			if (parent == null)
				break;
			directory = parent;
		}
		if (config == null)
			config = standard();
		for (seen in visited)
			cache.set(seen, config);
		return config;
	}

	/** What the sources of the manifest at `path` would follow without a `format` section of its own; null for the standard style. */
	public static function inherited(path:String):Null<FormatConfig> {
		var directory = Paths.directory(DiskFiles.absolutePath(path)), config = workspaceFormat(directory);
		while (config == null) {
			var parent = parentOf(directory);
			if (parent == null)
				return null;
			directory = parent;
			config = manifestFormat(directory) ?? workspaceFormat(directory);
		}
		return config;
	}

	static function manifestFormat(directory:String):Null<FormatConfig> {
		var manifest = Paths.join([directory, MANIFEST]);
		return DiskFiles.exists(manifest) ? read(manifest) : null;
	}

	/** The directory above `directory`, or null where the lookup ends: at a repository's root or the file system's. */
	static function parentOf(directory:String):Null<String> {
		if (DiskFiles.exists(Paths.join([directory, ".git"])))
			return null;
		var parent = Paths.directory(directory);
		return parent == directory || parent == "" ? null : parent;
	}

	/**
	 * The `format` section of the workspace files in `directory`, preferring `*.workspace.toml` over legacy `*.workspace.json`,
	 * or null when none has one. Two of the active format that differ are an error: which one a file follows would depend on
	 * the order the directory lists them in.
	 */
	static function workspaceFormat(directory:String):Null<FormatConfig> {
		if (!DiskFiles.isDirectory(directory))
			return null;
		var names = DiskFiles.readDirectory(directory);
		std.Comparison.sort(names);
		var toml = workspaceFormatWithSuffix(directory, names, WORKSPACE_TOML_SUFFIX);
		return toml != null ? toml : workspaceFormatWithSuffix(directory, names, WORKSPACE_JSON_SUFFIX);
	}

	static function workspaceFormatWithSuffix(directory:String, names:Array<String>,
			suffix:String):Null<FormatConfig> {
		var config:Null<FormatConfig> = null, origin = "";
		for (name in names) {
			var path = Paths.join([directory, name]);
			if (!name.endsWith(suffix) || DiskFiles.isDirectory(path))
				continue;
			var found = read(path);
			if (found == null)
				continue;
			if (config != null && !same(config, found))
				throw new InternalError('$path: its "format" differs from that of $origin, in the same directory');
			config = found;
			origin = path;
		}
		return config;
	}

	public static function same(a:FormatConfig, b:FormatConfig):Bool
		return a.useTabs == b.useTabs && a.indentWidth == b.indentWidth && a.lineWidth == b.lineWidth
			&& a.continuationIndentWidth == b.continuationIndentWidth;

	/**
	 * The `format` section of a manifest or workspace file, or null when it has none. Malformed settings are errors, never silently
	 * ignored.
	 */
	public static function read(manifest:String):Null<FormatConfig> {
		var isToml = Paths.extension(manifest).toLowerCase() == "toml", raw:JsonValue;
		try
			raw = isToml
				? TomlDocument.parse(DiskFiles.readText(manifest)) : JsonValues.parse(DiskFiles.readText(manifest))
		catch (error:Exception)
			throw new InternalError('$manifest: not valid ${isToml ? "TOML" : "JSON"}: $error');
		var section = JsonValues.present(raw.field("format"));
		if (section == null)
			return null;
		return parse(section, manifest);
	}

	public static function parse(section:Null<JsonValue>, origin:String):FormatConfig {
		var table = JsonValues.table(section);
		if (table == null)
			throw new InternalError('$origin: "format" must be an object');
		var spaces = false, indentWidth = 4, lineWidth = 120;
		for (field in table) {
			var key = field.name, value = field.value;
			switch key {
				case "indent":
					var indent = value.asText();
					if (indent != "tabs" && indent != "spaces")
						throw new InternalError('$origin: format.indent must be "tabs" or "spaces"');
					spaces = indent == "spaces";
				case "indentWidth":
					indentWidth = positive(value, origin, key);
				case "lineWidth":
					lineWidth = positive(value, origin, key);
				case _:
					throw new InternalError('$origin: unknown format setting "$key" (known: indent, indentWidth, lineWidth)');
			}
		}
		var config = FormatConfigTools.make(indentWidth, spaces);
		config.lineWidth = lineWidth;
		return config;
	}

	static function positive(value:JsonValue, origin:String, key:String):Int {
		var number = JsonText.intOf(value);
		if (number == null || number < 1)
			throw new InternalError('$origin: format.$key must be a whole number of at least 1');
		return number;
	}
}
