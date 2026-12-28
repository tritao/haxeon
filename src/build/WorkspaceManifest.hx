package build;

import compiler.core.InternalError;
import compiler.core.UsageError;
import haxe.Json;
import haxe.io.Path;
import portable.toml.TomlParser;
import portable.toml.TomlPrinter;
import project.ManifestSchema;
import project.ManifestSchema.ManifestObject;
import project.PackageManifest;
import project.TestManifest;
import project.WorkspaceMembers;
import project.WorkspaceMembers.WorkspaceMember;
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
 * The policies on manifests and packages in the `[lint]` section of a workspace file, or of the file `--layering` names:
 *
 *   [lint.deny]
 *   compat = ["haxe"]                 # these `compat` profiles
 *   split-packages = true             # a package with sources in more than one library
 *   null-safety-downgrade = true      # a `nullSafety` below the workspace's default, or below "strict"
 *   warnings-as-errors-opt-out = true # `warningsAsErrors = false`
 *   unscoped-source-roots = true      # `scopeSourceRoots = false`
 *   lint-disable = ["no-untyped"]     # these rules or groups in `[lint] disable`
 *   missing-root-package = true       # a library without `rootPackage`
 *   cross-package-source-roots = true # a `sourceRoots` entry outside the manifest's directory
 *   overlapping-source-roots = true   # two library manifests with identical or nested `sourceRoots`
 *   redundant-package-dirs = true     # a scoped `sourceRoot` containing a `<rootPackage>` directory of `.hx` files
 *   kebab-case-package-names = true   # a `[package] name` that is not kebab-case
 *   redundant-defaults = true         # a setting that repeats what the manifest inherits
 *
 *   [lint.allow]                      # optional: the manifests each policy leaves alone
 *   unscoped-source-roots = ["legacy-pkg"]
 *
 * A policy that neither table names is read from its older camelCase keys (`LEGACY_KEYS`); naming it both ways is an error.
 */
class WorkspaceLintPolicy {
	/** The policies whose `[lint.deny]` value is a list of what is denied. */
	static final LIST_POLICIES = ["compat", "lint-disable"];

	/** The policies whose `[lint.deny]` value is a boolean. */
	static final FLAG_POLICIES = [
		"split-packages",
		"null-safety-downgrade",
		"warnings-as-errors-opt-out",
		"unscoped-source-roots",
		"missing-root-package",
		"cross-package-source-roots",
		"overlapping-source-roots",
		"redundant-package-dirs",
		"kebab-case-package-names",
		"redundant-defaults"
	];

	static final POLICIES = LIST_POLICIES.concat(FLAG_POLICIES);

	/** The older `[lint]` keys of each policy that has any. */
	static final LEGACY_KEYS:Map<String, {deny:Null<String>, allow:Null<String>}> = [
		"compat" => {deny: "forbidCompat", allow: null},
		// It lists Haxe packages, not manifests, so `legacySplitPackages` reads it, not `allowed`.
		"split-packages" => {deny: null, allow: "allowSplitPackages"},
		"null-safety-downgrade" => {deny: "forbidNullSafetyDowngrade", allow: "allowNullSafetyDowngrade"},
		"warnings-as-errors-opt-out" => {
			deny: "forbidWarningsAsErrorsOptOut",
			allow: "allowWarningsAsErrorsOptOut"
		},
		"unscoped-source-roots" => {deny: "forbidScopeSourceRootsFalse", allow: "allowScopeSourceRootsFalse"},
		"missing-root-package" => {deny: "requireRootPackage", allow: "allowMissingRootPackage"},
		"cross-package-source-roots" => {
			deny: "forbidCrossPackageSourceRoots",
			allow: "allowCrossPackageSourceRoots"
		},
		"redundant-defaults" => {deny: "forbidRedundantDefaults", allow: "allowRedundantDefaults"}
	];

	/** The `[lint]` section, null when the file has none. */
	final section:Null<ManifestObject>;

	final layering:Null<ManifestObject>;
	final deny:Null<ManifestObject>;
	final allow:Null<ManifestObject>;

	/**
	 * `[lint.excludeFilesByRule]`: by lint rule, the source files it leaves alone, written as `excludeFiles` are. A group's
	 * entry is here under each of its rules.
	 */
	public final excludeFilesByRule:Map<String, Array<String>> = [];

	/**
	 * `[lint.allowUnusedDependencies]`: maps unit package name or path pattern to dependency names that may remain
	 * unreferenced in `.hx` source files (for native/FFI-only or linking dependencies).
	 */
	public final allowUnusedDependencies:Map<String, Array<String>> = [];

	/**
	 * `[lint.allowUndeclaredDependencies]`: maps unit package name or path pattern to transitive dependency names that
	 * may be referenced without being declared directly in `[dependencies]`.
	 */
	public final allowUndeclaredDependencies:Map<String, Array<String>> = [];

	/** Reads and checks both tables of `document`, the decoded workspace or policy file at `path`. */
	public function new(document:ManifestObject, path:String) {
		section = document.optionalObject("lint");
		// Only `allowSplitPackages` is read from `[layering]`, whose shape the layering rule checks.
		layering = ManifestObject.tryOf(document.rawField("layering"), path);
		deny = policyTable("deny", path);
		allow = policyTable("allow", path);
		for (policy in POLICIES) {
			if (deny != null)
				if (LIST_POLICIES.indexOf(policy) >= 0)
					checkRules(policy, deny.stringArray(policy, []), path);
				else
					deny.optionalBool(policy, false);
			if (allow != null)
				allow.stringArray(policy, []);
			var legacy = LEGACY_KEYS.get(policy);
			if (legacy == null)
				continue;
			var table = names(deny, policy) ? "deny" : names(allow, policy) ? "allow" : null;
			if (table != null)
				for (key in [legacy.deny, legacy.allow])
					if (key != null && (names(section, key) || (key == "allowSplitPackages" && names(layering, key))))
						throw new InternalError('$path sets the policy "$policy" both in [lint.$table] and by the older key "$key"; remove "$key"');
		}
		var byRule = section == null ? null : section.optionalObject("excludeFilesByRule", "lint.excludeFilesByRule");
		if (byRule != null) {
			var table = byRule.within('$path [lint.excludeFilesByRule]');
			for (name in table.keys()) {
				var rules = project.PackageManifest.LintManifest.expandRuleOrGroup(name);
				if (rules == null)
					throw new InternalError('$path [lint.excludeFilesByRule] names "$name", which is no lint rule or group that reads source files');
				var files = table.stringArray(name, []);
				for (rule in rules)
					excludeFilesByRule.set(rule, (excludeFilesByRule.get(rule) ?? []).concat(files));
			}
		}
		var unusedDeps = section == null ? null : section.optionalObject("allowUnusedDependencies",
			"lint.allowUnusedDependencies");
		if (unusedDeps != null) {
			var table = unusedDeps.within('$path [lint.allowUnusedDependencies]');
			for (unitPattern in table.keys())
				allowUnusedDependencies.set(unitPattern, table.stringArray(unitPattern, []));
		}
		var undeclaredDeps = section == null ? null : section.optionalObject("allowUndeclaredDependencies",
			"lint.allowUndeclaredDependencies");
		if (undeclaredDeps != null) {
			var table = undeclaredDeps.within('$path [lint.allowUndeclaredDependencies]');
			for (unitPattern in table.keys())
				allowUndeclaredDependencies.set(unitPattern, table.stringArray(unitPattern, []));
		}
	}

	/** The policies of the file at `path`. */
	public static function load(path:String):WorkspaceLintPolicy {
		var content = try File.getContent(path) catch (error:haxe.Exception)
			throw new InternalError('Invalid workspace lint configuration $path: $error');
		return new WorkspaceLintPolicy(ManifestObject.of(WorkspaceManifest.decode(path, content), path), path);
	}

	/** The policies of the file at `policyPath` when it has a `[lint]` section, else those of the workspace file. */
	public static function select(workspacePath:String, ?policyPath:String):WorkspaceLintPolicy {
		if (policyPath != null && policyPath != workspacePath) {
			var policy = load(policyPath);
			if (policy.section != null)
				return policy;
		}
		return load(workspacePath);
	}

	/** Whether `policy`, a boolean one, is denied; null when the file does not say. */
	public function denies(policy:String):Null<Bool> {
		if (deny != null && names(deny, policy))
			return deny.optionalBool(policy, false);
		var key = LEGACY_KEYS.get(policy)?.deny;
		return key != null && section != null && names(section, key) ? section.optionalBool(key, false) : null;
	}

	/** What `policy`, a list one, denies; null when the file does not say. */
	public function denied(policy:String):Null<Array<String>> {
		if (deny != null && names(deny, policy))
			return deny.stringArray(policy, []);
		var key = LEGACY_KEYS.get(policy)?.deny;
		return key != null && section != null && names(section, key) ? section.stringArray(key, []) : null;
	}

	/** The manifests `policy` leaves alone: package names, or manifests and directories relative to the workspace. */
	public function allowed(policy:String):Array<String> {
		if (allow != null && names(allow, policy))
			return allow.stringArray(policy, []);
		var key = LEGACY_KEYS.get(policy)?.allow;
		return key == null || key == "allowSplitPackages" || section == null ? [] : section.stringArray(key, []);
	}

	/** `key` of `[lint]` itself, a list such as `exclude`; empty when it is left out. */
	public function list(key:String):Array<String>
		return section == null ? [] : section.stringArray(key, []);

	/** The Haxe packages the older `allowSplitPackages` lists, in `[layering]` and `[lint]`. */
	public function legacySplitPackages():Array<String> {
		var found:Array<String> = [];
		for (table in [layering, section])
			if (table != null)
				found = found.concat(table.stringArray("allowSplitPackages", []));
		return found;
	}

	function policyTable(name:String, path:String):Null<ManifestObject> {
		var table = section == null ? null : section.optionalObject(name, 'lint.$name');
		if (table == null)
			return null;
		for (key in table.keys())
			if (POLICIES.indexOf(key) < 0)
				throw new InternalError('$path [lint.$name] has unknown policy "$key" (known: ${POLICIES.join(", ")})');
		return table.within('$path [lint.$name]');
	}

	static function checkRules(policy:String, rules:Array<String>, path:String):Void {
		if (policy == "lint-disable")
			for (rule in rules)
				if (project.PackageManifest.LintManifest.expandRuleOrGroup(rule) == null)
					throw new InternalError('$path [lint.deny] "lint-disable" names unknown lint rule or group "$rule"');
	}

	/** Whether `table` sets `key`; a JSON null means what a missing key means. */
	static function names(table:Null<ManifestObject>, key:String):Bool
		return table != null && table.rawField(key) != null;
}

/**
 * The projects that build as one graph, and what the packages below the file share, in `NAME.workspace.toml` (or legacy
 * `NAME.workspace.json`):
 *
 *   buildDir = "build/workspace"
 *   members = ["core/**", "tools/*"]
 *   exclude = ["core/vendor/**"]
 *
 *   [[projects]]
 *   path = "kit/tests/haxeon.toml"
 *   name = "kit"
 *   tags = []
 *
 * Each library `members` finds (`project.WorkspaceMembers`) is one of the workspace's `[dependencies]`, and each manifest with a
 * `[test]` section one of its projects; what the file itself says of the same name or manifest goes first.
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
		"version", "buildDir", "members", "defaults", "dependencies", "format", "indent", "indentWidth", "lineWidth",
		"lint",
		"forbidCompat", "exclude", "excludeFiles", "excludeFilesByRule", "allowSplitPackages",
		"allowUnusedDependencies", "allowUndeclaredDependencies", "deny", "allow",
		"compat", "split-packages", "null-safety-downgrade", "warnings-as-errors-opt-out", "unscoped-source-roots",
		"lint-disable", "missing-root-package", "cross-package-source-roots", "overlapping-source-roots",
		"redundant-package-dirs", "kebab-case-package-names", "redundant-defaults", "layering",
		"layers", "applicationOnly", "forbid", "forbid-transitive", "projects", "path", "name", "tags", "cache",
		"inputs", "shards"
	];

	/** What a file without projects is for: any one of these makes it a workspace. */
	static final SHARED_FIELDS = ["members", "defaults", "dependencies", "lint", "layering", "format"];

	public final path:String;
	public final root:String;
	public final buildRoot:String;

	/** Those of `[[projects]]`, then those the members' `[test]` sections make. */
	public final projects:Array<WorkspaceProject>;

	/** The manifests `members` finds; empty for a file without it. */
	public final members:Array<WorkspaceMember>;

	public final defaults:Null<project.PackageManifest.WorkspaceDefaults>;

	/** Those of `[dependencies]`, and the libraries among `members`. */
	public final dependencies:Map<String, project.sources.PackageSource>;

	function new(path:String, root:String, buildRoot:String, projects:Array<WorkspaceProject>,
			?defaults:project.PackageManifest.WorkspaceDefaults,
			?dependencies:Map<String, project.sources.PackageSource>, ?members:Array<WorkspaceMember>) {
		this.path = path;
		this.root = root;
		this.buildRoot = buildRoot;
		this.projects = projects.copy();
		this.defaults = defaults;
		this.dependencies = dependencies == null ? new Map() : dependencies;
		this.members = members == null ? [] : members.copy();
	}

	/** The manifest of each project and member, once. */
	public function manifestPaths():Array<String> {
		var paths:Array<String> = [], seen:Map<String, Bool> = [];
		for (path in [for (project in projects) project.manifestPath].concat([
			for (member in members) member.manifestPath
		]))
			if (!seen.exists(path)) {
				seen.set(path, true);
				paths.push(path);
			}
		return paths;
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
		if (document == null)
			throw new InternalError('Workspace file $absolute must contain a table');
		if (version != null && !isVersionOne(version))
			throw new InternalError('Workspace file $absolute must declare "version": 1 or leave it out, not "$version"');
		var buildDir = document.nullableString("buildDir"),
			entries = document.optionalArray("projects") ?? [],
			memberPatterns = WorkspaceMembers.patterns(document, "members"),
			excludePatterns = WorkspaceMembers.patterns(document, "exclude"),
			members = validatePaths ? WorkspaceMembers.scan(root, memberPatterns, excludePatterns) : [];
		if (entries.length == 0 && !Lambda.exists(SHARED_FIELDS, field -> document.rawField(field) != null))
			throw new InternalError('Workspace file $absolute must list at least one project, or set ${SHARED_FIELDS.join(", ")}');
		var projects:Array<WorkspaceProject> = [],
			// The manifest of each project, by the project's name.
			seen = new Map<String, String>(),
			listed = new Map<String, Bool>();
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
			seen.set(name, manifestPath);
			listed.set(manifestPath, true);
			var cache = entry.optionalBool("cache", true),
				inputs = entry.stringArray("inputs", []),
				projectDirectory = Path.directory(manifestPath);
			projects.push(new WorkspaceProject(name, manifestPath, tags, cache,
				[for (input in inputs) Path.normalize(Path.join([projectDirectory, input]))],
				TestManifest.parseShards(entry, 'Workspace project "$name"')));
		}
		for (member in members) {
			var test = member.test;
			if (test == null || listed.exists(member.manifestPath))
				continue;
			var name = member.testName(), known = seen.get(name);
			if (known != null)
				throw new InternalError('Duplicate workspace project name "$name": $known and ${member.manifestPath}; '
					+ 'set "name" in the [test] section of one');
			seen.set(name, member.manifestPath);
			var directory = Path.directory(member.manifestPath);
			projects.push(new WorkspaceProject(name, member.manifestPath, test.tags, test.cache,
				[
					for (input in PackageManifest.resolveTestInputs(test.inputs, member.manifestPath))
						Path.normalize(Path.join([directory, input]))
				], test.shards));
		}
		// Checked here so that a misspelled policy fails every command, not only the lint rule that would read it.
		new WorkspaceLintPolicy(document, absolute);
		var layeringObject = ManifestObject.tryOf(document.rawField("layering"), absolute);
		parseLayeringForbid(layeringObject, absolute);
		parseLayeringForbidTransitive(layeringObject, absolute);
		var defaults = project.PackageManifest.parseWorkspaceDefaults(document, absolute),
			dependencies = project.PackageManifest.parseWorkspaceDependencies(document, absolute),
			declared = dependencies.copy();
		for (name => member in WorkspaceMembers.libraries(members, name -> declared.exists(name), absolute))
			dependencies.set(name, project.sources.PackageSource.Path(member.directory));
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
		])), projects, defaults, dependencies, members);
	}

	static function isVersionOne(version:Dynamic):Bool {
		var numeric:Float = if (version is Int)(cast version:Int) else if (version is Float)(cast version:Float)
			else Math.NaN;
		return !Math.isNaN(numeric) && Math.ffloor(numeric) == numeric && Std.int(numeric) == 1;
	}

	/** Parses and validates `[layering.forbid]`, mapping unit name/path patterns to forbidden target patterns. */
	public static function parseLayeringForbid(layering:Null<ManifestObject>,
			path:String):Array<{
				source:String,
				targets:Array<String>
			}>
		return parseLayeringForbidTable(layering, "forbid", path);

	/** Parses and validates `[layering.forbid-transitive]`, mapping unit name/path patterns to forbidden transitive target patterns. */
	public static function parseLayeringForbidTransitive(layering:Null<ManifestObject>,
			path:String):Array<{
				source:String,
				targets:Array<String>
			}>
		return parseLayeringForbidTable(layering, "forbid-transitive", path);

	static function parseLayeringForbidTable(layering:Null<ManifestObject>, key:String,
			path:String):Array<{
				source:String,
				targets:Array<String>
			}> {
		if (layering == null)
			return [];
		var table = layering.optionalObject(key, 'layering.$key');
		if (table == null)
			return [];
		var scoped = table.within('$path [layering.$key]');
		var keys = scoped.keys();
		keys.sort(Reflect.compare);
		var rules:Array<{source:String, targets:Array<String>}> = [];
		for (source in keys) {
			if (source == "")
				throw new InternalError('$path [layering.$key] keys must be non-empty');
			rules.push({source: source, targets: scoped.stringArray(source, [])});
		}
		return rules;
	}

	/** `animkit/tests/haxeon.toml` becomes `animkit/tests`. */
	static function defaultName(relative:String):String {
		var directory = Path.directory(Path.normalize(relative));
		return directory == "" ? relative : directory;
	}
}
