package cli.lint;

import build.WorkspaceManifest;
import cli.WorkspaceFiles;
import compiler.core.InternalError;
import haxe.Json;
import portable.toml.TomlParser;
import sys.io.File;

/**
 * Rule `no-compat` of `haxeon lint --only no-compat --workspace FILE [--layering FILE]`: checks all discovered
 * `haxeon*.toml` and `haxeon*.json` manifests in a workspace and reports any that declare a forbidden `compat` profile.
 *
 * Configuration in `*.workspace.toml` (or JSON):
 *
 *   [lint]
 *   forbidCompat = ["haxe"]
 *   exclude = ["exosuit", "haxeon", "third_party", "vendor"]
 *
 * When `[lint].forbidCompat` is omitted, `["haxe"]` is forbidden by default. Set `forbidCompat = []` to explicitly allow
 * all profiles. Hidden directories (starting with `.`), `build`, `out`, `vendor`, `third_party`, and the workspace's
 * `buildDir` are skipped by default in addition to `[lint].exclude`.
 */
class NoCompatLint {
	static final DEFAULT_FORBID_COMPAT = ["haxe"];

	/** Checks the workspace at `workspacePath`, prints each finding, and returns 1 if any. */
	public static function run(workspacePath:String, ?policyPath:String):Int {
		var findings = check(workspacePath, policyPath);
		for (finding in findings)
			Sys.println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/** Each finding as `path:line: message`, sorted by path and line. */
	public static function check(workspacePath:String, ?policyPath:String):Array<String> {
		var workspace = WorkspaceManifest.load(workspacePath),
			config = loadConfig(workspacePath, policyPath ?? workspacePath);
		if (config.forbidCompat.length == 0)
			return [];
		var sortedManifests = new WorkspaceFiles(workspace, config.exclude).manifests();
		var findings:Array<{path:String, line:Int, message:String}> = [];
		for (manifest in sortedManifests)
			checkManifest(manifest, config.forbidCompat, findings);
		findings.sort((left, right) -> {
			if (left.path != right.path)
				return Reflect.compare(left.path, right.path);
			return left.line != right.line ? left.line - right.line : Reflect.compare(left.message, right.message);
		});
		return [for (finding in findings) '${finding.path}:${finding.line}: ${finding.message}'];
	}

	static function loadConfig(workspacePath:String,
			policyPath:String):{
				forbidCompat:Array<String>,
				exclude:Array<String>
			} {
		var lintSection = readLintSection(policyPath);
		if (lintSection == null && policyPath != workspacePath)
			lintSection = readLintSection(workspacePath);
		if (lintSection == null)
			return {forbidCompat: DEFAULT_FORBID_COMPAT.copy(), exclude: []};
		var forbid = readOptionalStringArray(lintSection, "forbidCompat", policyPath),
			exclude = readOptionalStringArray(lintSection, "exclude", policyPath);
		return {
			forbidCompat: forbid == null ? DEFAULT_FORBID_COMPAT.copy() : forbid,
			exclude: exclude == null ? [] : exclude
		};
	}

	/** Reads `[lint]` from a TOML or JSON workspace/policy file, or null when absent. */
	public static function readLintSection(path:String):Null<Dynamic> {
		var document:Dynamic = try {
			var content = File.getContent(path);
			WorkspaceManifest.isToml(path) ? TomlParser.parse(content) : Json.parse(content);
		} catch (error:haxe.Exception)
			throw new InternalError('Invalid workspace lint configuration $path: $error');
		return Reflect.field(document, "lint");
	}

	/** Reads an optional string array field `key` from `section`, validating its element types. */
	public static function readOptionalStringArray(section:Dynamic, key:String, path:String):Null<Array<String>> {
		if (!Reflect.hasField(section, key))
			return null;
		var raw:Dynamic = Reflect.field(section, key);
		if (raw == null)
			return null;
		if (!Std.isOfType(raw, Array))
			throw new InternalError('$path: "$key" must be an array of strings');
		var items:Array<Dynamic> = cast raw,
			result:Array<String> = [];
		for (item in items) {
			if (!(item is String))
				throw new InternalError('$path: "$key" entries must be strings');
			result.push(cast item);
		}
		return result;
	}

	/** Reads an optional boolean field `key` from `section`, validating its type. */
	public static function readOptionalBool(section:Dynamic, key:String, path:String):Null<Bool> {
		if (!Reflect.hasField(section, key))
			return null;
		var raw:Dynamic = Reflect.field(section, key);
		if (raw == null)
			return null;
		if (!(raw is Bool))
			throw new InternalError('$path: "$key" must be a boolean');
		return cast raw;
	}

	/** Reads an optional string field `key` from `section`, validating its type. */
	public static function readOptionalString(section:Dynamic, key:String, path:String):Null<String> {
		if (!Reflect.hasField(section, key))
			return null;
		var raw:Dynamic = Reflect.field(section, key);
		if (raw == null)
			return null;
		if (!(raw is String))
			throw new InternalError('$path: "$key" must be a string');
		return cast raw;
	}

	static function checkManifest(manifest:String, forbidCompat:Array<String>,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var content:String;
		try {
			content = File.getContent(manifest);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		var doc:Dynamic = try {
			StringTools.endsWith(manifest, ".toml") ? TomlParser.parse(content) : Json.parse(content);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		if (doc == null || !Reflect.isObject(doc))
			return;
		var compat:Dynamic = Reflect.field(doc, "compat");
		if (compat == null || !Std.isOfType(compat, Array))
			return;
		var entries:Array<Dynamic> = cast compat,
			line = compatLine(content);
		for (entry in entries) {
			if (entry is String) {
				var profile:String = cast entry;
				if (forbidCompat.indexOf(profile) >= 0)
					findings.push({
						path: manifest,
						line: line,
						message: 'manifest declares forbidden compat profile "$profile"'
					});
			}
		}
	}

	static function compatLine(content:String):Int {
		var lines = content.split("\n");
		for (index in 0...lines.length) {
			var trimmed = StringTools.trim(lines[index]);
			if (StringTools.startsWith(trimmed, "compat ") || StringTools.startsWith(trimmed, "compat=")
				|| StringTools.startsWith(trimmed, '"compat"'))
				return index + 1;
		}
		return 1;
	}
}
