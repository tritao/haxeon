package compiler.formatter;

import compiler.core.InternalError;
import compiler.formatter.FormatConfig.FormatConfigTools;
import haxe.Json;
import haxe.io.Path;
import portable.toml.TomlParser;
import sys.FileSystem;
import sys.io.File;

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
 * (`"format": {"indent": "tabs", "indentWidth": 4, "lineWidth": 120}` in JSON.)
 *
 * The lookup walks up from the file's directory. In each directory a manifest (haxeon.toml or haxeon.json) with a `format` section
 * decides; else a workspace file there (`NAME.workspace.json`, as `haxeon workspace --workspace` reads) with one; else the parent
 * directory is asked. So a nested manifest without a `format` section (a package's tests) takes its enclosing project's, and a
 * source in a directory no manifest with a `format` section encloses (a workspace's tools and docs) takes its workspace's. Two
 * workspace files of one directory that give different settings are an error.
 *
 * Every key is optional. `indentWidth` is the width of one indentation level: the number of spaces, or the columns a tab counts for
 * when lines are measured.
 */
class ProjectFormat {
	/** The manifest names, as project.PackageManifest.find looks for them (which also refuses a directory with both). */
	static final MANIFESTS = ["haxeon.toml", "haxeon.json"];

	/** The suffix of a workspace file's name: `materia.workspace.json`. */
	static inline final WORKSPACE_SUFFIX = ".workspace.json";

	/** Directory -> the configuration that applies to files in it, filled as lookups walk up. */
	final cache = new Map<String, FormatConfig>();

	public function new() {}

	public static function standard():FormatConfig
		return FormatConfigTools.make(4, false);

	/** The configuration for the file at `path` (it need not exist, so `<dir>/<stdin>` names a directory's). */
	public function forFile(path:String):FormatConfig {
		var directory = Path.directory(FileSystem.absolutePath(path)), visited = [], config:Null<FormatConfig> = null;
		while (true) {
			var cached = cache.get(directory);
			if (cached != null) {
				config = cached;
				break;
			}
			visited.push(directory);
			for (name in MANIFESTS) {
				var manifest = Path.join([directory, name]);
				if (config == null && FileSystem.exists(manifest))
					config = read(manifest);
			}
			if (config == null)
				config = workspaceFormat(directory);
			if (config != null)
				break;
			var parent = Path.directory(directory);
			if (parent == directory || parent == "")
				break;
			directory = parent;
		}
		if (config == null)
			config = standard();
		for (seen in visited)
			cache.set(seen, config);
		return config;
	}

	/**
	 * The `format` section of the workspace files in `directory`, or null when none has one. Two that differ are an error: which
	 * one a file follows would depend on the order the directory lists them in.
	 */
	static function workspaceFormat(directory:String):Null<FormatConfig> {
		if (!FileSystem.isDirectory(directory))
			return null;
		var names = FileSystem.readDirectory(directory);
		names.sort(Reflect.compare);
		var config:Null<FormatConfig> = null, origin = "";
		for (name in names) {
			var path = Path.join([directory, name]);
			if (!StringTools.endsWith(name, WORKSPACE_SUFFIX) || FileSystem.isDirectory(path))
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

	static function same(a:FormatConfig, b:FormatConfig):Bool
		return a.useTabs == b.useTabs && a.indentWidth == b.indentWidth && a.lineWidth == b.lineWidth
			&& a.continuationIndentWidth == b.continuationIndentWidth;

	/**
	 * The `format` section of a manifest or workspace file, or null when it has none. Malformed settings are errors, never silently
	 * ignored.
	 */
	public static function read(manifest:String):Null<FormatConfig> {
		var raw:Dynamic;
		try
			raw = Path.extension(manifest) == "toml"
				? TomlParser.parse(File.getContent(manifest)) : Json.parse(File.getContent(manifest))
		catch (error:haxe.Exception)
			throw new InternalError('$manifest: not valid ${Path.extension(manifest) == "toml" ? "TOML" : "JSON"}: $error');
		var section:Dynamic = Reflect.field(raw, "format");
		if (section == null)
			return null;
		return parse(section, manifest);
	}

	public static function parse(section:Dynamic, origin:String):FormatConfig {
		if (section == null || !Reflect.isObject(section) || (section is String)
			|| (section is Array))
			throw new InternalError('$origin: "format" must be an object');
		var spaces = false, indentWidth = 4, lineWidth = 120;
		for (key in Reflect.fields(section)) {
			var value:Dynamic = Reflect.field(section, key);
			switch key {
				case "indent":
					if (value != "tabs" && value != "spaces")
						throw new InternalError('$origin: format.indent must be "tabs" or "spaces"');
					spaces = value == "spaces";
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

	static function positive(value:Dynamic, origin:String, key:String):Int {
		if (!(value is Int) || (value:Int) < 1)
			throw new InternalError('$origin: format.$key must be a whole number of at least 1');
		return value;
	}
}
