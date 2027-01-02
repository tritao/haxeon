package project;

import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import compiler.core.UsageError;
import platform.FileStatus;
import platform.HostFiles;
import platform.Target;
import project.ManifestSchema.ManifestObject;
import project.WorkspaceMembers.WorkspaceMember;
import project.manifest.PackageManifestTypes.ClosureParameters;
import project.manifest.PackageManifestTypes.LintManifest;
import project.manifest.PackageManifestTypes.WorkspaceContext;
import project.manifest.PackageManifestTypes.WorkspaceDefaults;
import project.sources.PackageSourceCodec;
import std.fs.Files;
import std.fs.Path;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.time.Clock;

/**
 * Workspace discovery, inheritance (`[defaults]`, `[dependencies]`, `members`), shorthand expansion, and
 * `${workspace}` path normalization for `PackageManifest`.
 */
class PackageManifestWorkspace {
	/** The mode bits of a shared directory: sticky and writable by others. */
	static inline final SHARED_DIRECTORY = 0x202;

	static inline final WORKSPACE_SETTLE_SECONDS = 3.0;

	/** What a manifest path starts with to be relative to the directory of the enclosing `*.workspace.toml`. */
	static inline final WORKSPACE_VARIABLE = "${workspace}";

	/** `findWorkspaceFileIn`'s answers, by directory, with the directory's times when it was listed. */
	static final workspaceFileCache:Map<String, {signature:String, file:Null<String>}> = [];

	/** Cached `[defaults]` and `[dependencies]` read from enclosing `*.workspace.toml` files, keyed by file path. */
	static final workspaceContextCache:Map<String, {mtime:Float, size:Int, context:WorkspaceContext}> = [];

	/** The libraries the `members` of a workspace file match, by name, from the last scan for its context (`memberSource`). */
	static final memberCache:Map<String, {
		context:WorkspaceContext,
		libraries:Map<String, {member:WorkspaceMember, stamp:String}>
	}> = [];

	/** Parses and validates an optional `[defaults]` table from a workspace manifest document. */
	public static function parseWorkspaceDefaults(document:ManifestObject, path:String):Null<WorkspaceDefaults> {
		var defaults = document.optionalObject("defaults");
		if (defaults == null)
			return null;
		var nullSafety:Null<NullSafetyMode> = null;
		if (defaults.has("nullSafety")) {
			var raw = defaults.get("nullSafety");
			if (raw != null) {
				var text = raw.asText(),
					mode = text != null && PackageManifest.NULL_SAFETY_VALUES.indexOf(text) >= 0
						? NullSafetyMode.parse(text) : null;
				if (mode == null)
					throw new InternalError('$path defaults "nullSafety" must be one of '
						+ [for (name in PackageManifest.NULL_SAFETY_VALUES) '"$name"'].join(", "));
				nullSafety = mode;
			}
		}
		var warningsAsErrors:Null<Bool> = defaults.has("warningsAsErrors")
			? defaults.optionalBool("warningsAsErrors", false) : null;
		var scopeSourceRoots:Null<Bool> = defaults.has("scopeSourceRoots")
			? defaults.optionalBool("scopeSourceRoots", true) : null;
		var target = defaults.optionalNullableString("target");
		if (target != null)
			try {
				Target.parse(target);
			} catch (error:Exception) {
				throw new InternalError('$path defaults has an invalid target "$target": ${error}');
			}
		var lint = parseWorkspaceLint(defaults, path);
		return {
			nullSafety: nullSafety,
			warningsAsErrors: warningsAsErrors,
			scopeSourceRoots: scopeSourceRoots,
			target: target,
			closureParameters: parseClosureParameters(defaults, '$path defaults'),
			lintPreset: lint?.preset,
			lintEnable: lint?.enable,
			lintDisable: lint?.disable
		};
	}

	/** `closureParameters`: "escaping", the default, or "borrowed"; null when it is left out. */
	public static function parseClosureParameters(raw:ManifestObject, path:String):Null<ClosureParameters> {
		var value = raw.get("closureParameters");
		if (value == null)
			return null;
		var text = value.asText(),
			parsed = text == null ? null : ClosureParameters.parse(text);
		if (parsed == null)
			throw new InternalError('$path "closureParameters" must be "escaping" or "borrowed"');
		return parsed;
	}

	/** The `[defaults]` the manifest at `path` inherits, from the nearest enclosing workspace file, or null without any. */
	public static function inheritedDefaults(path:String):Null<WorkspaceDefaults> {
		var wsContext = findWorkspaceContext(path);
		return wsContext == null ? null : wsContext.defaults;
	}

	/** Where the builds of the workspace file `document`, in the directory `root`, go: its `buildDir`, or the default. */
	public static function workspaceBuildRoot(document:ManifestObject, root:String):String
		return Paths.normalize(Paths.join([root, document.nullableString("buildDir") ?? "build/workspace"]));

	/** The build root of the nearest workspace file enclosing the manifest at `path`, or null without a readable one. */
	public static function enclosingBuildRoot(path:String):Null<String> {
		var wsContext = findWorkspaceContext(path);
		return wsContext == null ? null : wsContext.buildRoot;
	}

	/** `[defaults.lint]`: the `preset`, `enable` and `disable` that packages start from, or null when the table is left out. */
	static function parseWorkspaceLint(defaults:ManifestObject,
			path:String):Null<{
				preset:Null<String>,
				enable:Array<String>,
				disable:Array<String>
			}> {
		var lint = defaults.optionalObject("lint", "defaults.lint");
		if (lint == null)
			return null;
		final table:ManifestObject = lint;
		for (key in table.keys())
			if (key != "preset" && key != "enable" && key != "disable")
				throw new UsageError('$path "defaults.lint" has unknown setting "$key" (known: preset, enable, disable)');
		var declaredPreset = table.get("preset"),
			preset = declaredPreset?.asText();
		if (declaredPreset != null && (preset == null || LintManifest.PRESETS.indexOf(preset) < 0))
			throw new UsageError('$path "defaults.lint.preset" must be one of '
				+ [for (name in LintManifest.PRESETS) '"$name"'].join(", ")
				+ ', not "${JsonValues.display(declaredPreset)}"');
		function rules(field:String):Array<String> {
			var names = table.stringArray(field, []);
			for (name in names)
				if (LintManifest.expandRuleOrGroup(name) == null)
					throw new UsageError('$path "defaults.lint.$field" names unknown lint rule or group "$name" '
						+ '(groups: ${LintManifest.PRESETS.join(", ")}; rules: ${LintManifest.FILE_RULES.join(", ")})');
			return names;
		}
		return {preset: preset, enable: rules("enable"), disable: rules("disable")};
	}

	/** Parses and validates an optional `[dependencies]` table from a workspace manifest document. */
	public static function parseWorkspaceDependencies(document:ManifestObject,
			path:String):Map<String, project.sources.PackageSource> {
		var result:Map<String, project.sources.PackageSource> = new Map();
		var rawDependencies = document.optionalObject("dependencies");
		if (rawDependencies == null)
			return result;
		var names = rawDependencies.keys();
		std.Comparison.sort(names);
		for (name in names) {
			var rawEntry = rawDependencies.get(name),
				entryPath = '$path dependency "$name"';
			result.set(name, PackageSourceCodec.parse(rawEntry, name, entryPath));
		}
		return result;
	}

	/**
	 * Parses a manifest `[dependencies]` entry, resolving `{ workspace = true }` against the nearest enclosing
	 * `*.workspace.toml` `[dependencies]` table. Path sources from the workspace are rewritten to relative
	 * `PackageSource.Workspace(...)` paths from `manifestPath`'s directory so all downstream tools resolve them uniformly.
	 */
	public static function resolveDependencySource(rawDependency:Null<JsonValue>, name:String, manifestPath:String,
			?wsContext:WorkspaceContext):project.sources.PackageSource {
		var dependencyPath = '$manifestPath dependency "$name"';
		if (!PackageSourceCodec.isWorkspaceInherited(rawDependency, dependencyPath))
			return PackageSourceCodec.parse(rawDependency, name, dependencyPath);
		var ctx = wsContext != null ? wsContext : findWorkspaceContext(manifestPath);
		if (ctx == null)
			throw new UsageError('$dependencyPath uses workspace = true, but no enclosing *.workspace.toml was found');
		if (ctx.error != null)
			throw new InternalError(ctx.error);
		var wsSource = ctx.dependencies.get(name) ?? memberSource(ctx, name);
		if (wsSource == null)
			throw new UsageError('$dependencyPath uses workspace = true, but "$name" is not declared in [dependencies] of ${ctx.path}'
				+ (ctx.members.length == 0 ? "" : ", nor a library its members match"));
		return switch wsSource {
			case Path(relPath) | Workspace(relPath):
				var targetAbs = Paths.normalize(Paths.isAbsolute(relPath) ? relPath : Paths.join([ctx.root, relPath]));
				project.sources.PackageSource.Workspace(relativePath(absoluteDirectory(manifestPath), targetAbs));
			case other:
				other;
		};
	}

	/**
	 * The manifest table `raw` with its short forms written out: a top-level `name` as `package.name`, and an array of
	 * `dependencies` as a table that takes each from the workspace.
	 */
	public static function expandShorthand(raw:JsonObject, path:String):JsonObject {
		var name = JsonValues.get(raw, "name");
		if (name != null) {
			var text = name.asText();
			if (text == null || text.isEmpty())
				throw new UsageError('$path "name" must be a non-empty string');
			var packageData = JsonValues.get(raw, "package");
			if (packageData == null) {
				packageData = JsonValue.Object(JsonObject.of([]));
				raw = JsonValues.with(raw, "package", packageData);
			}
			var table = JsonValues.table(packageData);
			if (table != null) {
				if (JsonValues.get(table, "name") != null)
					throw new UsageError('$path sets both "name" and "package.name"; keep one');
				raw = JsonValues.without(JsonValues.with(raw, "package",
					JsonValue.Object(JsonValues.with(table, "name", name))), "name");
			}
		}
		var dependencies = JsonValues.get(raw, "dependencies")?.asList();
		if (dependencies != null) {
			var table:Array<JsonField> = [], listed:Map<String, Bool> = [];
			for (dependency in dependencies) {
				var dependencyName = dependency.asText();
				if (dependencyName == null || dependencyName.isEmpty())
					throw new UsageError('$path "dependencies" written as an array must hold only names of workspace dependencies');
				if (listed.exists(dependencyName))
					throw new UsageError('$path "dependencies" lists "$dependencyName" twice');
				listed.set(dependencyName, true);
				table.push(new JsonField(dependencyName,
					JsonValue.Object(JsonObject.of([new JsonField("workspace", JsonValue.Bool(true))]))));
			}
			raw = JsonValues.with(raw, "dependencies", JsonValue.Object(JsonObject.of(table)));
		}
		return raw;
	}

	/**
	 * The directory the entry `raw` of a manifest's dependencies names, relative to the manifest's, or null when it comes from
	 * elsewhere or does not resolve: for tools that read a manifest which may have errors.
	 */
	public static function dependencyDirectoryOf(raw:Null<JsonValue>, name:String, manifestPath:String):Null<String> {
		var source:Null<project.sources.PackageSource> = try resolveDependencySource(raw, name, manifestPath)
			catch (_:Exception) null;
		return source == null ? null : switch source {
			case Path(path) | Workspace(path): path;
			default: null;
		};
	}

	/**
	 * The manifest table `raw` of the file at `path` with the settings it inherits from its workspace's `[defaults]`, for a
	 * copy that is read outside the workspace. The lint configuration, which only the package's own development uses, stays out.
	 */
	public static function withInheritedDefaults(raw:JsonObject, path:String):JsonObject {
		var defaults = inheritedDefaults(path);
		if (defaults == null)
			return raw;
		function inherit(field:String, value:Null<JsonValue>):Void
			if (value != null && !raw.has(field))
				raw = JsonValues.with(raw, field, value);
		function text(value:Null<String>):Null<JsonValue>
			return value == null ? null : JsonValue.Text(value);
		function flag(value:Null<Bool>):Null<JsonValue>
			return value == null ? null : JsonValue.Bool(value);
		inherit("nullSafety", text(defaults.nullSafety));
		inherit("warningsAsErrors", flag(defaults.warningsAsErrors));
		inherit("scopeSourceRoots", flag(defaults.scopeSourceRoots));
		inherit("target", text(defaults.target));
		inherit("closureParameters", text(defaults.closureParameters));
		return raw;
	}

	/**
	 * The manifest table `raw` with each path setting rewritten by `resolveWorkspacePath`. Values of the wrong type are left for
	 * the setting's own validation to report.
	 */
	public static function resolveWorkspacePaths(raw:JsonObject, manifestPath:String,
			wsContext:Null<WorkspaceContext>):JsonObject {
		function resolveText(value:JsonValue):JsonValue {
			var text = value.asText();
			return text == null ? value : JsonValue.Text(resolveWorkspacePath(text, manifestPath, wsContext));
		}
		function resolve(table:JsonObject, keys:Array<String>):JsonObject {
			for (key in keys) {
				var value = JsonValues.get(table, key);
				if (value == null)
					continue;
				var items = value.asList();
				table = JsonValues.with(table, key, items == null
					? resolveText(value) : JsonValue.List([for (item in items) resolveText(item)]));
			}
			return table;
		}
		// `table` with its table `name`, when it has one, as `edit` makes it.
		function within(table:JsonObject, name:String, edit:(JsonObject) -> JsonObject):JsonObject {
			var child = JsonValues.table(table.field(name));
			return child == null ? table : JsonValues.with(table, name, JsonValue.Object(edit(child)));
		}
		// Likewise each table of the array `name`.
		function each(table:JsonObject, name:String, keys:Array<String>):JsonObject {
			var items = JsonValues.get(table, name)?.asList();
			if (items == null)
				return table;
			return JsonValues.with(table, name, JsonValue.List([for (item in items) {
				var entry = JsonValues.table(item);
				entry == null ? item : JsonValue.Object(resolve(entry, keys));
			}]));
		}
		function providers(table:JsonObject):JsonObject {
			table = within(table, "cmake", cmake -> resolve(cmake, ["source", "inputs"]));
			return within(table, "hxon", hxon -> resolve(hxon, ["file", "inputs"]));
		}
		raw = resolve(raw, ["sourceRoots", "unscopedSourceRoots", "sources"]);
		raw = each(raw, "generate", ["input"]);
		raw = within(raw, "native", native -> {
			native = providers(resolve(native, ["sources", "includeDirs"]));
			native = within(native, "cargo", cargo -> resolve(cargo, ["manifest", "inputs"]));
			return within(native, "variants", variants -> {
				for (field in variants)
					variants = within(variants, field.name, providers);
				return variants;
			});
		});
		raw = within(raw, "test", test -> resolve(test, ["inputs"]));
		return within(raw, "ffi", ffi -> {
			ffi = resolve(ffi, ["imports", "interfaces", "projections"]);
			ffi = each(ffi, "interfaces", ["path"]);
			return each(ffi, "audit", ["header", "output", "includes", "excludeHeaders", "dependencyHxi"]);
		});
	}

	/**
	 * A manifest path as one relative to the manifest's directory: `${workspace}` and `${workspace}/PATH` name the directory of
	 * the nearest enclosing workspace file and a path below it; any other path is returned unchanged.
	 */
	static function resolveWorkspacePath(value:String, manifestPath:String, wsContext:Null<WorkspaceContext>):String {
		if (!value.contains(WORKSPACE_VARIABLE))
			return value;
		if (value != WORKSPACE_VARIABLE && !value.startsWith(WORKSPACE_VARIABLE + "/"))
			throw new UsageError('$manifestPath path "$value" may use $WORKSPACE_VARIABLE only as its first directory');
		if (wsContext == null)
			throw new UsageError('$manifestPath path "$value" uses $WORKSPACE_VARIABLE, but no enclosing *.workspace.toml was found');
		if (wsContext.error != null)
			throw new InternalError(wsContext.error);
		return relativePath(absoluteDirectory(manifestPath),
			Paths.join([wsContext.root, value.removePrefix(WORKSPACE_VARIABLE).removePrefix("/")]));
	}

	/** The normalized absolute directory of the manifest at `manifestPath`, which may be relative to the current one. */
	static function absoluteDirectory(manifestPath:String):String
		return Paths.directory(Paths.normalize(Paths.isAbsolute(manifestPath)
			? manifestPath : Paths.join([Files.workingDirectory().toString(), manifestPath])));

	/** The workspace file (`*.workspace.toml`) whose `[defaults]` the manifest at `manifestPath` inherits; null for a package in no workspace. */
	public static function workspaceFileOf(manifestPath:String):Null<String>
		return findWorkspaceContext(manifestPath)?.path;

	public static function findWorkspaceContext(manifestPath:String):Null<WorkspaceContext> {
		var absolute = Paths.normalize(Paths.isAbsolute(manifestPath)
			? manifestPath : Paths.join([Files.workingDirectory().toString(), manifestPath]));
		for (ancestor in Path.of(absolute).ancestors().slice(1)) {
			var directory = ancestor.toString();
			if (HostFiles.exists(directory) && HostFiles.isDirectory(directory)) {
				var wsFile = findWorkspaceFileIn(directory);
				if (wsFile != null)
					return loadWorkspaceContext(wsFile);
			}
		}
		return null;
	}

	/**
	 * `directory`'s workspace file (`*.workspace.toml`), or null when it has none or several. Every manifest asks this of each
	 * directory above it, some of them large, so the names are taken in any order.
	 */
	static function findWorkspaceFileIn(directory:String):Null<String> {
		// A build asks about the same ancestors once per manifest and more, so a listing is remembered while the directory's
		// times stand. Those are whole seconds: it is kept only for a directory that had not changed for a while when it was
		// listed, as `ContentDigestCache` keeps a digest, so a file added within the same second is never missed.
		var listedAt = Clock.unixTime(),
			stat = HostFiles.status(directory),
			modified = stat.modifiedMilliseconds,
			changed = stat.changedMilliseconds;
		// Anyone may write to it and only a file's owner may remove it (/tmp, /var/tmp, /dev/shm): it is no one's workspace,
		// another user's file there must not configure this build, and listing its thousands of names costs every command.
		if (stat.mode & SHARED_DIRECTORY == SHARED_DIRECTORY)
			return null;
		var signature = stat.dev + ":" + stat.ino + ":" + modified + ":" + changed,
			cached = workspaceFileCache.get(directory);
		if (cached != null && cached.signature == signature)
			return cached.file;
		var found = listWorkspaceFile(directory),
			settled = (listedAt - WORKSPACE_SETTLE_SECONDS) * 1000.0;
		if (modified <= settled && changed <= settled)
			workspaceFileCache.set(directory, {signature: signature, file: found});
		return found;
	}

	static function listWorkspaceFile(directory:String):Null<String> {
		var toml:Null<String> = null;
		for (name in HostFiles.readDirectory(directory)) {
			if (name.endsWith(".workspace.toml")) {
				var full = Paths.join([directory, name]);
				if (!HostFiles.isDirectory(full)) {
					if (toml != null)
						return null;
					toml = Paths.normalize(full);
				}
			}
		}
		return toml;
	}

	static function loadWorkspaceContext(wsFile:String):Null<WorkspaceContext> {
		var stat:FileStatus;
		try {
			stat = HostFiles.status(wsFile);
		} catch (_:Exception) {
			return null;
		}
		var mtime = stat.modifiedMilliseconds, size = stat.size;
		var cached = workspaceContextCache.get(wsFile);
		if (cached != null && cached.mtime == mtime && cached.size == size)
			return cached.context;
		var root = Paths.directory(wsFile);
		var context:WorkspaceContext = try {
			var content = HostFiles.readText(wsFile),
				parsed = TomlDocument.parse(content),
				document = ManifestObject.tryOf(parsed, wsFile);
			if (document == null) {
				({
					path: wsFile,
					root: root,
					buildRoot: null,
					defaults: null,
					dependencies: new Map(),
					members: [],
					exclude: [],
					error: 'Invalid workspace file $wsFile'
				}:WorkspaceContext);
			} else {
				({
					path: wsFile,
					root: root,
					buildRoot: workspaceBuildRoot(document, root),
					defaults: parseWorkspaceDefaults(document, wsFile),
					dependencies: parseWorkspaceDependencies(document, wsFile),
					members: WorkspaceMembers.patterns(document, "members"),
					exclude: WorkspaceMembers.patterns(document, "exclude"),
					error: null
				}:WorkspaceContext);
			}
		} catch (error:Exception) {
			({
				path: wsFile,
				root: root,
				buildRoot: null,
				defaults: null,
				dependencies: new Map(),
				members: [],
				exclude: [],
				error: '$error'
			}:WorkspaceContext);
		};
		workspaceContextCache.set(wsFile, {mtime: mtime, size: size, context: context});
		return context;
	}

	/**
	 * The library named `name` that the `members` of the workspace match. A scan's answer is kept while the manifest it names stays
	 * as it was; a name it does not have scans again, as the package may be new.
	 */
	static function memberSource(ctx:WorkspaceContext, name:String):Null<project.sources.PackageSource> {
		if (ctx.members.length == 0)
			return null;
		var known = memberCache.get(ctx.path),
			library = known == null || known.context != ctx
				? null : known.libraries.get(name);
		if (library == null || library.stamp != fileStamp(library.member.manifestPath)) {
			var libraries:Map<String, {member:WorkspaceMember, stamp:String}> = [
				for (libraryName => member in WorkspaceMembers.libraries(WorkspaceMembers.scan(ctx.root, ctx.members,
					ctx.exclude), declared -> ctx.dependencies.exists(declared), ctx.path))
					libraryName => {member: member, stamp: fileStamp(member.manifestPath)}
			];
			memberCache.set(ctx.path, {context: ctx, libraries: libraries});
			library = libraries.get(name);
		}
		return library == null ? null : project.sources.PackageSource.Path(library.member.directory);
	}

	/** What tells an edit of the file at `path`, or that it is gone. */
	static function fileStamp(path:String):String {
		var stat:Null<FileStatus> = try HostFiles.status(path) catch (_:Exception) null;
		return stat == null ? "" : '${stat.modifiedMilliseconds}:${stat.size}';
	}

	/** `[test] inputs` as paths relative to the manifest at `path`, with `${workspace}` replaced. */
	public static function resolveTestInputs(inputs:Array<String>, path:String):Array<String>
		return [
			for (input in inputs)
				!input.contains(WORKSPACE_VARIABLE)
				? input : resolveWorkspacePath(input, path, findWorkspaceContext(path))
		];

	/** Relative path from normalized absolute directory `fromDir` to normalized absolute path `toPath`. */
	public static function relativePath(fromDir:String, toPath:String):String {
		var fromNorm = Paths.removeTrailingSlashes(Paths.normalize(fromDir)),
			toNorm = Paths.removeTrailingSlashes(Paths.normalize(toPath));
		if (fromNorm == toNorm)
			return ".";
		var fromParts = fromNorm == "" ? [] : fromNorm.split("/"),
			toParts = toNorm == "" ? [] : toNorm.split("/");
		// A root keeps its separator, which would otherwise count as one more, empty, directory.
		if (fromParts.length > 0 && fromParts[fromParts.length - 1] == "")
			fromParts.pop();
		if (toParts.length > 0 && toParts[toParts.length - 1] == "")
			toParts.pop();
		// Different Windows drive roots cannot be made relative.
		if (fromParts.length > 0 && toParts.length > 0 && fromParts[0] != toParts[0])
			return toNorm;
		var common = 0, limit = fromParts.length < toParts.length ? fromParts.length : toParts.length;
		while (common < limit && fromParts[common] == toParts[common])
			common++;
		var parts:Array<String> = [];
		for (_ in common...fromParts.length)
			parts.push("..");
		for (i in common...toParts.length)
			parts.push(toParts[i]);
		return parts.length == 0 ? "." : parts.join("/");
	}
}
