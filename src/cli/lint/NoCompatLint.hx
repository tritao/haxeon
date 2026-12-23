package cli.lint;

import build.WorkspaceManifest;
import compiler.core.InternalError;
import haxe.Json;
import haxe.io.Path;
import portable.toml.TomlParser;
import project.PackageManifest;
import sys.FileSystem;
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
	public static final DEFAULT_EXCLUDED_DIRS = ["build", "out", "vendor", "third_party"];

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
		var sortedManifests = discoverManifests(workspace, config.exclude);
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

	/** Discovers all `haxeon*.toml` and `haxeon*.json` manifests in `workspace`, respecting default and `[lint].exclude` exclusions. */
	public static function discoverManifests(workspace:WorkspaceManifest, exclude:Array<String>):Array<String> {
		var excludedNames:Map<String, Bool> = [],
			excludedPaths:Array<String> = [];
		for (name in DEFAULT_EXCLUDED_DIRS)
			excludedNames.set(name, true);
		var normalizedBuildRoot = Path.removeTrailingSlashes(Path.normalize(workspace.buildRoot));
		if (normalizedBuildRoot != "")
			excludedPaths.push(normalizedBuildRoot);
		var normalizedRoot = Path.removeTrailingSlashes(Path.normalize(workspace.root));
		for (entry in exclude) {
			var trimmed = Path.removeTrailingSlashes(StringTools.replace(StringTools.trim(entry), "\\", "/"));
			if (trimmed == "")
				continue;
			if (trimmed.indexOf("/") >= 0)
				excludedPaths.push(Path.removeTrailingSlashes(Path.normalize(Path.join([normalizedRoot, trimmed]))));
			else
				excludedNames.set(trimmed, true);
		}
		var manifests:Map<String, Bool> = [];
		if (FileSystem.exists(normalizedRoot) && FileSystem.isDirectory(normalizedRoot))
			walkManifests(normalizedRoot, excludedNames, excludedPaths, manifests);
		// Also inspect manifests reachable from declared workspace projects (e.g. sibling directories outside root).
		var visitedUnits:Map<String, Bool> = [];
		for (project in workspace.projects)
			collectProjectManifests(Path.normalize(FileSystem.absolutePath(project.manifestPath)), normalizedRoot,
				excludedNames, excludedPaths, visitedUnits, manifests);
		var sortedManifests = [for (path in manifests.keys()) path];
		sortedManifests.sort(Reflect.compare);
		return sortedManifests;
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

	public static function isExcludedPath(path:String, root:String, excludedNames:Map<String, Bool>,
			excludedPaths:Array<String>):Bool {
		var normalized = Path.removeTrailingSlashes(Path.normalize(path));
		for (excluded in excludedPaths)
			if (normalized == excluded || StringTools.startsWith(normalized, excluded + "/"))
				return true;
		var relative = normalized == root ? "" : StringTools.startsWith(normalized, root + "/")
			? normalized.substr(root.length + 1) : null;
		if (relative != null && relative != "") {
			var parts = relative.split("/");
			// Check directory components (not the manifest filename itself).
			var limit = FileSystem.exists(normalized) && FileSystem.isDirectory(normalized)
				? parts.length : parts.length - 1;
			for (i in 0...limit) {
				var segment = parts[i];
				if (StringTools.startsWith(segment, ".") || excludedNames.exists(segment))
					return true;
			}
		}
		return false;
	}

	static function walkManifests(directory:String, excludedNames:Map<String, Bool>, excludedPaths:Array<String>,
			into:Map<String, Bool>):Void {
		var names = FileSystem.readDirectory(directory);
		names.sort(Reflect.compare);
		for (name in names) {
			var full = Path.normalize(directory + "/" + name);
			if (FileSystem.isDirectory(full)) {
				if (StringTools.startsWith(name, ".") || excludedNames.exists(name))
					continue;
				var skip = false;
				for (excluded in excludedPaths)
					if (full == excluded || StringTools.startsWith(full, excluded + "/")) {
						skip = true;
						break;
					}
				if (!skip)
					walkManifests(full, excludedNames, excludedPaths, into);
			} else if (isManifestFileName(name)) {
				into.set(full, true);
			}
		}
	}

	static function collectProjectManifests(manifest:String, root:String, excludedNames:Map<String, Bool>,
			excludedPaths:Array<String>, visited:Map<String, Bool>, into:Map<String, Bool>):Void {
		if (visited.exists(manifest) || !FileSystem.exists(manifest))
			return;
		visited.set(manifest, true);
		if (isExcludedPath(manifest, root, excludedNames, excludedPaths))
			return;
		into.set(manifest, true);
		var parsed:Null<PackageManifest> = try PackageManifest.parse(manifest,
			File.getContent(manifest)) catch (_:haxe.Exception) null;
		if (parsed == null)
			return;
		var directory = Path.directory(manifest);
		for (name in parsed.dependencies.keys()) {
			var location = switch parsed.dependencies.get(name).source {
				case project.sources.PackageSource.Path(path) | project.sources.PackageSource.Workspace(path): path;
				default: null;
			};
			if (location == null)
				continue;
			var found = PackageManifest.find(Path.isAbsolute(location) ? location : Path.join([directory, location]));
			if (found != null)
				collectProjectManifests(Path.normalize(FileSystem.absolutePath(found)), root, excludedNames,
					excludedPaths, visited, into);
		}
	}

	static function isManifestFileName(name:String):Bool
		return StringTools.startsWith(name, "haxeon")
			&& (StringTools.endsWith(name, ".toml") || StringTools.endsWith(name, ".json"));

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
