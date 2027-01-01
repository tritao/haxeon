package lint;

import compiler.core.JsonValues;
import platform.HostFiles;
import std.json.JsonValue;
import std.text.StringBuilder;
import std.text.TextCursor;
import build.WorkspaceManifest;
import build.WorkspaceManifest.WorkspaceLintPolicy;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import project.ManifestSchema.ManifestObject;
import project.PackageManifest;
import project.PathGlob;
import workspace.WorkspaceFiles;

/** A manifest the workspace reaches: one project of the workspace or a path dependency of one, however deep. */
private class LayeringUnit {
	/** Absolute path of the manifest, which names the unit: two manifests may share a package name. */
	public final manifest:String;

	public final name:String;

	/** A manifest without an `entry` is a library; one with an entry is a program (an application, a test, an example). */
	public final library:Bool;

	/** Absolute, normalized, each with a trailing slash. */
	public final roots:Array<String>;

	/** Optional `rootPackage` declared by the manifest (prepended to package-less/root-scoped files). */
	public final rootPackage:Null<String>;

	/** Friend package names declared in `[package] friends = [...]` (authorized targets for `@:allow`). */
	public final friends:Array<String>;

	/** Dependency names declared in `[lint] allowUnusedDependencies = [...]`. */
	public final allowUnusedDependencies:Array<String>;

	/** Dependency names declared in `[lint] allowUndeclaredDependencies = [...]`. */
	public final allowUndeclaredDependencies:Array<String>;

	/** The path dependencies it declares, sorted by name. */
	public final dependencies:Array<{name:String, manifest:String}> = [];

	/** Index into the policy's layers, -1 when no layer names the unit. */
	public var layer = -1;

	/** The path entry that gave the unit its layer; null when a name did, or nothing. */
	public var layerPath:Null<PathGlob> = null;

	public function new(manifest:String, name:String, library:Bool, roots:Array<String>, ?rootPackage:String,
			?friends:Array<String>, ?allowUnusedDependencies:Array<String>,
			?allowUndeclaredDependencies:Array<String>) {
		this.manifest = manifest;
		this.name = name;
		this.library = library;
		this.roots = roots;
		this.rootPackage = rootPackage;
		this.friends = friends == null ? [] : friends.copy();
		this.allowUnusedDependencies = allowUnusedDependencies == null ? [] : allowUnusedDependencies.copy();
		this.allowUndeclaredDependencies = allowUndeclaredDependencies == null
			? [] : allowUndeclaredDependencies.copy();
	}

	public function declares(other:LayeringUnit):Bool {
		for (dependency in dependencies)
			if (dependency.manifest == other.manifest)
				return true;
		return false;
	}
}

/**
 * What one source file says about other units: the modules it imports or names in full in its code (`verb` says which), and the
 * names its `@:allow` and `@:access` grant.
 */
private typedef LayeringReferences = {
	final imports:Array<{path:Array<String>, line:Int, verb:String}>;
	final grants:Array<{name:String, metadata:String, line:Int}>;
}

/**
 * Rule `layering` of `haxeon lint --only layering --workspace FILE [--layering FILE]`: checks that the units of a workspace depend
 * on each other only downwards. A unit is a manifest the workspace's projects reach through path dependencies. The policy is the
 * `layering` key of the workspace file, or of the file `--layering` names:
 * `"layering": {"layers": [["projectkit", "scenekit"], ["robotkit-*"]], "applicationOnly": ["robotkit"]}`. Layers come lowest
 * first and name units by package name, a trailing `*` matching any suffix; a unit no layer names is unconstrained. An entry with
 * a `/` names units by where their manifest is, relative to the workspace file: a directory and everything below it (`"aec/"`,
 * `"aec/walls"`), a glob over directories (`"core/*"` directly in `core`, `"core/**"` anywhere below it), or a manifest file
 * (`"kit/haxeon.live.toml"`). An entry that matches no unit, or a unit two layers match, is an error in the policy, but for this
 * precedence, whatever the order of the layers:
 * 1. A name, with a trailing `*` or not, wins over every path, so one package can leave the layer of its directory.
 * 2. Of the paths that match a unit, the most specific wins (`PathGlob.compareSpecificity`): `"core/base"` over `"core/*"` over
 *    `"core/**"`. Only equally specific ones in two layers are an error.
 *
 * Each `.hx` file under a unit's source roots belongs to one unit: a library before a program, then the longest source root, then
 * the first manifest by path. A reference is an import, a `using`, or a full name in code (`pkg.sub.Type`, lower-case words up
 * to the first capitalized one, not after a dot); it resolves as the compiler resolves an import, to the longest prefix that is a
 * module, against the unit's own source roots and then those of its path dependencies, however deep. Only libraries are checked: a program (an application, a test, an example) reaches what its
 * subject does and more, so a layer may name one, by a `*` pattern say, without constraining it. It reports a library's
 * - declared dependency, or reference, that reaches a higher layer than its own;
 * - reference to a unit it does not declare as a dependency, which the compiler accepts, as every source root of a project's
 *   dependency graph is visible to all of the project's sources;
 * - `@:allow` or `@:access` naming a module or package of a unit outside its dependency closure (a bare name is in the file's
 *   own package);
 * - declared dependency on a unit `applicationOnly` names;
 * and each package (a directory holding sources, relative to a source root) whose sources belong to more than one library, unless
 * `[lint.deny] split-packages = false`; `[lint.allow] split-packages` names packages that may be split, or units left out. Reads
 * syntax only, a file the lexer rejects is skipped; conditional compilation keeps every branch, so an import under any `#if` counts.
 */
class LayeringLint {
	final units:Array<LayeringUnit> = [];
	final unitByManifest:Map<String, LayeringUnit> = [];

	/** Each source file and the unit it belongs to. */
	final owners:Map<String, LayeringUnit> = [];

	/** Each source directory, slash-terminated, and the units whose sources it holds. */
	final directoryOwners:Map<String, Array<LayeringUnit>> = [];

	/** Each module by dotted path relative to its source root, and the units with a file of that path. */
	final modules:Map<String, Array<LayeringUnit>> = [];

	/** Each package by dotted path, and the libraries with a source directly in it, with the first such source of each. */
	final packages:Map<String, Array<{unit:LayeringUnit, file:String}>> = [];

	final visibleRoots:Map<String, Array<String>> = [];
	final closures:Map<String, Map<String, Bool>> = [];

	/** The Haxe packages that may be split. */
	final allowedSplitPackages:Map<String, Bool> = [];

	/** The units, by package name or path, whose sources do not count towards a split. */
	final allowedSplitUnits:Array<String> = [];

	/** Whether split packages are reported, unless `[lint.deny] split-packages = false` says otherwise. */
	var deniesSplitPackages = true;

	/** Forbidden dependency rules from `[layering.forbid]`: unit pattern -> forbidden target patterns. */
	final forbidRules:Array<{source:String, targets:Array<String>}> = [];

	/** Forbidden transitive dependency rules from `[layering.forbid-transitive]`: unit pattern -> forbidden target patterns. */
	final forbidTransitiveRules:Array<{source:String, targets:Array<String>}> = [];

	/** Workspace-level `[lint.allowUnusedDependencies]`: unit pattern -> allowed unreferenced dependency names. */
	final unusedDepAllowlist:Array<{unitPattern:String, deps:Array<String>}> = [];

	/** Workspace-level `[lint.allowUndeclaredDependencies]`: unit pattern -> allowed undeclared transitive dependency names. */
	final undeclaredDepAllowlist:Array<{unitPattern:String, deps:Array<String>}> = [];

	/** Workspace `[lint] exclude` directories used to skip reporting on excluded manifests. */
	var excludedFiles:Null<WorkspaceFiles> = null;

	final findings:Array<{path:String, line:Int, message:String}> = [];

	final workspace:WorkspaceManifest;

	/** The directory of the workspace file, which path entries are relative to, with a trailing slash. */
	final root:String;

	function new(workspace:WorkspaceManifest) {
		this.workspace = workspace;
		root = Paths.addTrailingSlash(Paths.normalize(workspace.root));
	}

	/** Checks the workspace at `workspacePath` against the policy in `policyPath`, prints each finding, and returns 1 if any. */
	public static function run(workspacePath:String, policyPath:String):Int {
		var findings = check(workspacePath, policyPath);
		for (finding in findings)
			println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/** Checks only split packages across workspace units, prints each finding, and returns 1 if any. */
	public static function runSplitPackages(workspacePath:String, ?policyPath:String):Int {
		var findings = checkSplitPackagesOnly(workspacePath, policyPath);
		for (finding in findings)
			println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/** Checks only unused path dependencies across workspace units, prints each finding, and returns 1 if any. */
	public static function runUnusedDependencies(workspacePath:String, ?policyPath:String):Int {
		var findings = checkUnusedDependenciesOnly(workspacePath, policyPath);
		for (finding in findings)
			println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/** Checks only undeclared transitive dependencies across workspace units, prints each finding, and returns 1 if any. */
	public static function runUndeclaredDependencies(workspacePath:String, ?policyPath:String):Int {
		var findings = checkUndeclaredDependenciesOnly(workspacePath, policyPath);
		for (finding in findings)
			println(finding);
		return findings.length > 0 ? 1 : 0;
	}

	/** Checks only split packages across workspace units (no `[layering].layers` required). */
	public static function checkSplitPackagesOnly(workspacePath:String, ?policyPath:String):Array<String> {
		var workspace = WorkspaceManifest.load(workspacePath), lint = new LayeringLint(workspace);
		for (manifestPath in workspace.manifestPaths())
			lint.addUnit(Paths.normalize(HostFiles.absolutePath(manifestPath)));
		lint.units.sort((left, right) -> std.Comparison.compare(left.manifest, right.manifest));
		lint.loadSplitPackagePolicy(workspacePath, policyPath ?? workspacePath);
		lint.assignFiles();
		lint.checkSplitPackages();
		return lint.sortedFindings();
	}

	/** Checks only unused path dependencies across workspace units (no `[layering].layers` required). */
	public static function checkUnusedDependenciesOnly(workspacePath:String, ?policyPath:String):Array<String> {
		var workspace = WorkspaceManifest.load(workspacePath), lint = new LayeringLint(workspace);
		for (manifestPath in workspace.manifestPaths())
			lint.addUnit(Paths.normalize(HostFiles.absolutePath(manifestPath)));
		lint.units.sort((left, right) -> std.Comparison.compare(left.manifest, right.manifest));
		lint.loadUnusedDependencyAllowlist(workspacePath, policyPath ?? workspacePath);
		lint.assignFiles();
		lint.checkUnusedDependencies();
		return lint.sortedFindings();
	}

	/** Checks only undeclared transitive dependencies across workspace units (no `[layering].layers` required). */
	public static function checkUndeclaredDependenciesOnly(workspacePath:String, ?policyPath:String):Array<String> {
		var workspace = WorkspaceManifest.load(workspacePath), lint = new LayeringLint(workspace);
		for (manifestPath in workspace.manifestPaths())
			lint.addUnit(Paths.normalize(HostFiles.absolutePath(manifestPath)));
		lint.units.sort((left, right) -> std.Comparison.compare(left.manifest, right.manifest));
		lint.loadUndeclaredDependencyAllowlist(workspacePath, policyPath ?? workspacePath);
		lint.assignFiles();
		lint.checkUndeclaredDependencies();
		return lint.sortedFindings();
	}

	/** Each finding as `path:line: message`, by path and line. */
	public static function check(workspacePath:String, policyPath:String):Array<String> {
		var workspace = WorkspaceManifest.load(workspacePath), lint = new LayeringLint(workspace);
		for (manifestPath in workspace.manifestPaths())
			lint.addUnit(Paths.normalize(HostFiles.absolutePath(manifestPath)));
		lint.units.sort((left, right) -> std.Comparison.compare(left.manifest, right.manifest));
		var applicationOnly = lint.applyPolicy(policyPath);
		lint.loadSplitPackagePolicy(workspacePath, policyPath);
		lint.assignFiles();
		lint.checkDependencies(applicationOnly);
		lint.checkForbidTransitive();
		lint.checkSplitPackages();
		for (file => unit in lint.owners)
			lint.checkFile(file, unit);
		return lint.sortedFindings();
	}

	function sortedFindings():Array<String> {
		findings.sort((left, right) -> {
			if (left.path != right.path)
				return std.Comparison.compare(left.path, right.path);
			return left.line != right.line
				? left.line - right.line : std.Comparison.compare(left.message, right.message);
		});
		return [for (finding in findings) '${finding.path}:${finding.line}: ${finding.message}'];
	}

	function addUnit(manifest:String):LayeringUnit {
		var known = unitByManifest.get(manifest);
		if (known != null)
			return known;
		var parsed = PackageManifest.parse(manifest, HostFiles.readText(manifest)),
			directory = Paths.directory(manifest),
			unit = new LayeringUnit(manifest, parsed.packageName, parsed.entry == null, [
				for (root in parsed.sourceRoots)
					Paths.addTrailingSlash(Paths.normalize(Paths.join([directory, root])))
			], parsed.rootPackage, parsed.friends,
				parsed.lint == null ? null : parsed.lint.allowUnusedDependencies,
				parsed.lint == null ? null : parsed.lint.allowUndeclaredDependencies);
		unitByManifest.set(manifest, unit);
		units.push(unit);
		var names = [for (name in parsed.dependencies.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			var location = switch parsed.dependencies.get(name).source {
				case project.sources.PackageSource.Path(path) | project.sources.PackageSource.Workspace(path): path;
				default: null;
			}
			if (location == null)
				continue;
			var found = PackageManifest.find(Paths.isAbsolute(location) ? location : Paths.join([directory, location]));
			if (found != null)
				unit.dependencies.push({
					name: name,
					manifest: addUnit(Paths.normalize(HostFiles.absolutePath(found))).manifest
				});
		}
		return unit;
	}

	/** Gives each unit its layer and returns the `applicationOnly` units; throws on a policy that names a unit wrongly. */
	function applyPolicy(policyPath:String):Array<LayeringUnit> {
		var document:JsonValue = try {
			var content = HostFiles.readText(policyPath);
			WorkspaceManifest.isToml(policyPath) ? TomlDocument.parse(content) : JsonValues.parse(content);
		} catch (error:Exception)
			throw new InternalError('Invalid layering policy $policyPath: $error');
		var policy = JsonValues.present(document.field("layering"));
		if (policy == null)
			throw new InternalError('$policyPath has no "layering" key');
		var declaredLayers = JsonValues.present(policy.field("layers")),
			declaredApplications = JsonValues.present(policy.field("applicationOnly")),
			layers = declaredLayers == null ? null : [
				for (layer in listOf(declaredLayers, "layers", policyPath))
					namesOf(layer, "layers", policyPath)
			],
			applicationNames = declaredApplications == null
				? null : namesOf(declaredApplications, "applicationOnly", policyPath),
			hasForbid = policy.field("forbid") != null,
			hasForbidTransitive = policy.field("forbid-transitive") != null,
			policyObj = ManifestObject.tryOf(policy, policyPath),
			forbid = WorkspaceManifest.parseLayeringForbid(policyObj, policyPath),
			forbidTransitive = WorkspaceManifest.parseLayeringForbidTransitive(policyObj, policyPath);
		if (layers == null && !hasForbid && !hasForbidTransitive)
			throw new InternalError('$policyPath "layering" must list its "layers"');
		for (rule in forbid) {
			validatePattern(rule.source, policyPath);
			for (target in rule.targets)
				validatePattern(target, policyPath);
			forbidRules.push(rule);
		}
		for (rule in forbidTransitive) {
			validatePattern(rule.source, policyPath);
			for (target in rule.targets)
				validatePattern(target, policyPath);
			forbidTransitiveRules.push(rule);
		}
		if (layers != null) {
			var paths:Array<{glob:PathGlob, pattern:String, layer:Int}> = [];
			for (index in 0...layers.length)
				for (pattern in layers[index])
					if (isPath(pattern))
						paths.push({glob: new PathGlob(pattern), pattern: pattern, layer: index});
					else
						for (unit in matching(pattern, policyPath))
							place(unit, index);
			// The most specific first, so that a unit one placed is only compared with those that say as much.
			paths.sort((left, right) -> {
				var order = PathGlob.compareSpecificity(left.glob, right.glob);
				return order != 0 ? order : left.layer - right.layer;
			});
			for (path in paths)
				for (unit in matching(path.pattern, policyPath)) {
					var placed = unit.layerPath;
					if (unit.layer < 0
						|| (placed != null && PathGlob.compareSpecificity(path.glob, placed) == 0)) {
						place(unit, path.layer);
						unit.layerPath = path.glob;
					}
				}
		}
		var applicationOnly:Array<LayeringUnit> = [];
		for (pattern in applicationNames ?? [])
			for (unit in matching(pattern, policyPath))
				applicationOnly.push(unit);
		return applicationOnly;
	}

	/** The items of the array `value`, the policy's `layering.field`. */
	static function listOf(value:JsonValue, field:String, policyPath:String):Array<JsonValue> {
		var items = value.asList();
		if (items == null)
			throw new InternalError('$policyPath "layering.$field" must be a list');
		return items;
	}

	static function namesOf(value:JsonValue, field:String, policyPath:String):Array<String>
		return [for (item in listOf(value, field, policyPath)) {
			var name = item.asText();
			if (name == null)
				throw new InternalError('$policyPath "layering.$field" must hold only names');
			name;
		}];

	static function place(unit:LayeringUnit, index:Int):Void {
		if (unit.layer >= 0 && unit.layer != index)
			throw new InternalError('Unit ${unit.name} (${unit.manifest}) is in layer ${unit.layer + 1} and layer ${index + 1}');
		unit.layer = index;
	}

	/** Whether a policy entry names units by path: a package name has no `/`. */
	static function isPath(pattern:String):Bool
		return pattern.contains("/");

	/**
	 * Loads the `split-packages` policy: whether it is denied from the first of `policyPath` and `workspacePath` that says, and
	 * the allowlists of both. An entry of `[lint.allow]` is a Haxe package or a unit, one of `allowSplitPackages` a Haxe package.
	 */
	function loadSplitPackagePolicy(workspacePath:String, policyPath:String):Void {
		var denied:Null<Bool> = null,
			excludes:Array<String> = [],
			paths = policyPath == workspacePath ? [workspacePath] : [policyPath, workspacePath];
		for (path in paths) {
			var policy = WorkspaceLintPolicy.load(path);
			for (entry in policy.list("exclude"))
				excludes.push(entry);
			denied = denied ?? policy.denies("split-packages");
			for (entry in policy.allowed("split-packages")) {
				allowedSplitPackages.set(entry, true);
				allowedSplitUnits.push(entry);
			}
			for (name in policy.legacySplitPackages())
				allowedSplitPackages.set(name, true);
		}
		deniesSplitPackages = denied ?? true;
		excludedFiles = new WorkspaceFiles(workspace, excludes);
	}

	function isExcludedUnit(unit:LayeringUnit):Bool
		return excludedFiles != null && excludedFiles.excludes(unit.manifest);

	/** Loads workspace-level `[lint.allowUnusedDependencies]` and `[lint] exclude` from `policyPath` and `workspacePath`. */
	function loadUnusedDependencyAllowlist(workspacePath:String, policyPath:String):Void {
		var paths = policyPath == workspacePath ? [workspacePath] : [policyPath, workspacePath];
		var excludes:Array<String> = [];
		for (path in paths) {
			var policy = WorkspaceLintPolicy.load(path);
			for (entry in policy.list("exclude"))
				excludes.push(entry);
			var keys = [for (k in policy.allowUnusedDependencies.keys()) k];
			std.Comparison.sort(keys);
			for (unitPattern in keys) {
				validatePattern(unitPattern, path);
				unusedDepAllowlist.push({
					unitPattern: unitPattern,
					deps: policy.allowUnusedDependencies.get(unitPattern) ?? []
				});
			}
		}
		excludedFiles = new WorkspaceFiles(workspace, excludes);
	}

	/** Loads workspace-level `[lint.allowUndeclaredDependencies]` and `[lint] exclude` from `policyPath` and `workspacePath`. */
	function loadUndeclaredDependencyAllowlist(workspacePath:String, policyPath:String):Void {
		var paths = policyPath == workspacePath ? [workspacePath] : [policyPath, workspacePath];
		var excludes:Array<String> = [];
		for (path in paths) {
			var policy = WorkspaceLintPolicy.load(path);
			for (entry in policy.list("exclude"))
				excludes.push(entry);
			var keys = [for (k in policy.allowUndeclaredDependencies.keys()) k];
			std.Comparison.sort(keys);
			for (unitPattern in keys) {
				validatePattern(unitPattern, path);
				var deps = policy.allowUndeclaredDependencies.get(unitPattern) ?? [];
				for (dep in deps)
					validatePattern(dep, path);
				undeclaredDepAllowlist.push({
					unitPattern: unitPattern,
					deps: deps
				});
			}
		}
		excludedFiles = new WorkspaceFiles(workspace, excludes);
	}

	/** Rejects a non-path package pattern that places `*` anywhere except the end. */
	static function validatePattern(pattern:String, policyPath:String):Void {
		if (isPath(pattern))
			return;
		var parts = pattern.splitOnce("*");
		if (parts != null && !parts.after.isEmpty())
			throw new InternalError('$policyPath: "$pattern" may hold "*" only at its end');
	}

	/** Whether `pattern` (a path glob or package name with optional trailing `*`) matches `unit`. */
	function matchesPattern(pattern:String, unit:LayeringUnit):Bool {
		if (isPath(pattern))
			return matchesPath(new PathGlob(pattern), unit);
		var parts = pattern.splitOnce("*");
		return parts == null ? unit.name == pattern : unit.name.startsWith(parts.before);
	}

	function unitMatchesAnyForbid(unit:LayeringUnit):Bool {
		for (rule in forbidRules)
			if (matchesPattern(rule.source, unit))
				return true;
		return false;
	}

	function firstForbidMatch(unit:LayeringUnit, target:LayeringUnit):Null<{source:String, target:String}> {
		for (rule in forbidRules)
			if (matchesPattern(rule.source, unit))
				for (targetPattern in rule.targets)
					if (matchesPattern(targetPattern, target))
						return {source: rule.source, target: targetPattern};
		return null;
	}

	function unitMatchesAnyForbidTransitive(unit:LayeringUnit):Bool {
		for (rule in forbidTransitiveRules)
			if (matchesPattern(rule.source, unit))
				return true;
		return false;
	}

	function firstForbidTransitiveMatch(unit:LayeringUnit, target:LayeringUnit):Null<{source:String, target:String}> {
		for (rule in forbidTransitiveRules)
			if (matchesPattern(rule.source, unit))
				for (targetPattern in rule.targets)
					if (matchesPattern(targetPattern, target))
						return {source: rule.source, target: targetPattern};
		return null;
	}

	function isUnusedDependencyAllowed(unit:LayeringUnit, depName:String, targetName:String):Bool {
		if (unit.allowUnusedDependencies.indexOf(depName) >= 0
			|| unit.allowUnusedDependencies.indexOf(targetName) >= 0)
			return true;
		for (entry in unusedDepAllowlist)
			if (matchesPattern(entry.unitPattern, unit)
				&& (entry.deps.indexOf(depName) >= 0 || entry.deps.indexOf(targetName) >= 0))
				return true;
		return false;
	}

	function isUndeclaredDependencyAllowed(unit:LayeringUnit, target:LayeringUnit):Bool {
		for (pattern in unit.allowUndeclaredDependencies)
			if (matchesPattern(pattern, target))
				return true;
		for (entry in undeclaredDepAllowlist)
			if (matchesPattern(entry.unitPattern, unit))
				for (pattern in entry.deps)
					if (matchesPattern(pattern, target))
						return true;
		return false;
	}

	/**
	 * The units a policy entry matches: by path when it has a `/` (`matchesPath`), else the package name, or any name with the
	 * prefix before a trailing `*`.
	 */
	function matching(pattern:String, policyPath:String):Array<LayeringUnit> {
		if (isPath(pattern)) {
			var glob = new PathGlob(pattern), matched = [for (unit in units) if (matchesPath(glob, unit)) unit];
			if (matched.length == 0)
				throw new InternalError('$policyPath: "$pattern" matches no unit of the workspace');
			return matched;
		}
		var parts = pattern.splitOnce("*");
		if (parts != null && !parts.after.isEmpty())
			throw new InternalError('$policyPath: "$pattern" may hold "*" only at its end');
		var prefix = parts == null ? "" : parts.before,
			found = [
				for (unit in units)
					if (parts == null ? unit.name == pattern : unit.name.startsWith(prefix)) unit
			];
		if (found.length == 0)
			throw new InternalError('$policyPath: "$pattern" matches no unit of the workspace');
		return found;
	}

	/** Whether `glob` names `unit`'s manifest file, its directory, or, without a `*`, a directory above it. */
	function matchesPath(glob:PathGlob, unit:LayeringUnit):Bool {
		if (!unit.manifest.startsWith(root))
			return false;
		var manifest = unit.manifest.removePrefix(root), directory = Paths.directory(manifest);
		if (glob.pattern.endsWith(".toml"))
			return glob.matches(manifest);
		return glob.matches(directory)
			|| (!glob.isWild() && directory.startsWith(glob.pattern + "/"));
	}

	/** Gives each source file its unit, libraries first, then the longest source root, then the first manifest. */
	function assignFiles():Void {
		for (pass in [true, false]) {
			var best:Map<String, {unit:LayeringUnit, root:String}> = [];
			for (unit in units)
				if (unit.library == pass)
					for (root in unit.roots)
						for (file in sources(root))
							if (!owners.exists(file)) {
								var current = best.get(file);
								if (current == null || root.byteLength() > current.root.byteLength())
									best.set(file, {unit: unit, root: root});
							}
			for (file => owner in best) {
				owners.set(file, owner.unit);
				var directory = Paths.addTrailingSlash(Paths.directory(file)),
					inDirectory = directoryOwners.get(directory);
				if (inDirectory == null)
					directoryOwners.set(directory, inDirectory = []);
				if (inDirectory.indexOf(owner.unit) < 0)
					inDirectory.push(owner.unit);
				var relative = Paths.withoutExtension(file.removePrefix(owner.root)).split("/"),
					module = relative.join("."),
					withModule = modules.get(module);
				if (withModule == null)
					modules.set(module, withModule = []);
				if (withModule.indexOf(owner.unit) < 0)
					withModule.push(owner.unit);
				if (pass) {
					var pkgName = packageNameOf(file, owner.unit, relative);
					if (pkgName != null && pkgName != "") {
						var inPackage = packages.get(pkgName);
						if (inPackage == null)
							packages.set(pkgName, inPackage = []);
						var entry = inPackage.find(entry -> entry.unit == owner.unit);
						if (entry == null)
							inPackage.push({unit: owner.unit, file: file});
						else if (file < entry.file)
							entry.file = file;
					}
				}
			}
		}
	}

	final sourceLists:Map<String, Array<String>> = [];

	/** The `.hx` files under `root`, skipping hidden directories and build outputs. */
	function sources(root:String):Array<String> {
		var cached = sourceLists.get(root);
		if (cached != null)
			return cached;
		var files:Array<String> = [];
		if (HostFiles.exists(root) && HostFiles.isDirectory(root))
			collect(Paths.removeTrailingSlashes(root), files);
		sourceLists.set(root, files);
		return files;
	}

	static function collect(directory:String, into:Array<String>):Void {
		for (name in HostFiles.readDirectory(directory)) {
			var path = Paths.addTrailingSlash(directory) + name;
			if (HostFiles.isDirectory(path)) {
				if (!name.startsWith(".") && name != "build" && name != "out")
					collect(path, into);
			} else if (name.endsWith(".hx"))
				into.push(path);
		}
	}

	/** Layer order, `applicationOnly`, and `[layering.forbid]` on the dependencies each manifest declares. */
	function checkDependencies(applicationOnly:Array<LayeringUnit>):Void {
		for (unit in units)
			for (dependency in unit.dependencies) {
				var target = unitAt(dependency.manifest);
				if (unit.library && unit.layer >= 0 && target.layer > unit.layer)
					report(unit.manifest, dependencyLine(unit.manifest, dependency.name),
						'${describe(unit)} depends on ${describe(target)}, a higher layer');
				if (unit.library && applicationOnly.indexOf(target) >= 0)
					report(unit.manifest, dependencyLine(unit.manifest, dependency.name),
						'library ${unit.name} depends on ${target.name}, which only applications may depend on: declare the units it uses');
				var forbidden = firstForbidMatch(unit, target);
				if (forbidden != null)
					report(unit.manifest, dependencyLine(unit.manifest, dependency.name),
						'${unit.name} depends on ${target.name}, forbidden by [layering.forbid] "${forbidden.source}" -> "${forbidden.target}"');
			}
	}

	/** Checks `[layering.forbid-transitive]` over the transitive dependency closure of every matching unit (libraries and programs). */
	function checkForbidTransitive():Void {
		if (forbidTransitiveRules.length == 0)
			return;
		for (unit in units) {
			if (!unitMatchesAnyForbidTransitive(unit))
				continue;
			var visited:Map<String, Bool> = [unit.manifest => true];
			var parent:Map<String, {from:LayeringUnit, depName:String}> = [];
			var queue:Array<LayeringUnit> = [unit];
			var head = 0;
			while (head < queue.length) {
				var current = queue[head++];
				for (dep in current.dependencies)
					if (!visited.exists(dep.manifest)) {
						visited.set(dep.manifest, true);
						parent.set(dep.manifest, {from: current, depName: dep.name});
						queue.push(unitAt(dep.manifest));
					}
			}
			for (target in units) {
				if (target == unit || !visited.exists(target.manifest))
					continue;
				var forbidden = firstForbidTransitiveMatch(unit, target);
				if (forbidden == null)
					continue;
				var chain:Array<String> = [target.name];
				var cursor = target.manifest;
				var firstDepName = target.name;
				while (cursor != unit.manifest) {
					var step = parent.get(cursor);
					if (step == null)
						break;
					if (step.from == unit)
						firstDepName = step.depName;
					chain.push(step.from.name);
					cursor = step.from.manifest;
				}
				chain.reverse();
				report(unit.manifest, dependencyLine(unit.manifest, firstDepName),
					'${unit.name} transitively depends on ${target.name} (via ${chain.join(" -> ")}), forbidden by [layering.forbid-transitive] "${forbidden.source}" -> "${forbidden.target}"');
			}
		}
	}

	/**
	 * Reports declared path dependencies that no `.hx` file owned by `unit` references via import, `using`, qualified name,
	 * or `@:access`/`@:allow` grant. Skips units with 0 `.hx` files, dependencies with 0 `.hx` files (e.g. pure-native or
	 * umbrella packages), and dependencies allowlisted in `[lint] allowUnusedDependencies` (manifest or workspace).
	 */
	function checkUnusedDependencies():Void {
		var unitSourceCounts:Map<String, Int> = [];
		for (_ => owner in owners)
			unitSourceCounts.set(owner.manifest, (unitSourceCounts.get(owner.manifest) ?? 0) + 1);

		// Index module names and package names for each unit that has `.hx` files (handling `rootPackage` and `package` headers).
		var moduleOwners:Map<String, Array<LayeringUnit>> = [];
		var packageOwners:Map<String, Array<LayeringUnit>> = [];
		inline function addOwner(map:Map<String, Array<LayeringUnit>>, key:String, unit:LayeringUnit):Void {
			var list = map.get(key);
			if (list == null)
				map.set(key, list = []);
			if (list.indexOf(unit) < 0)
				list.push(unit);
		}
		for (unit in units) {
			for (root in unit.roots)
				for (file in sources(root)) {
					var relative = Paths.withoutExtension(file.removePrefix(root)).split("/");
					var relModule = relative.join(".");
					addOwner(moduleOwners, relModule, unit);
					if (relative.length > 1)
						addOwner(packageOwners, relative.slice(0, relative.length - 1).join("."), unit);
					var pkgName = packageNameOf(file, unit, relative);
					if (pkgName != null && pkgName != "") {
						var stem = relative[relative.length - 1];
						addOwner(moduleOwners, pkgName + "." + stem, unit);
						addOwner(packageOwners, pkgName, unit);
					}
					if (unit.rootPackage != null && unit.rootPackage != "") {
						addOwner(moduleOwners, unit.rootPackage + "." + relModule, unit);
						addOwner(packageOwners, unit.rootPackage, unit);
						if (relative.length > 1)
							addOwner(packageOwners,
								unit.rootPackage + "." + relative.slice(0, relative.length - 1).join("."), unit);
					}
				}
		}

		// Record which declared dependencies each unit references.
		var usedDeps:Map<String, Map<String, Bool>> = [];
		inline function markUsed(unit:LayeringUnit, target:LayeringUnit):Void {
			var map = usedDeps.get(unit.manifest);
			if (map == null)
				usedDeps.set(unit.manifest, map = []);
			map.set(target.manifest, true);
		}
		function markMatchingDeclared(unit:LayeringUnit, pathParts:Array<String>):Void {
			if (pathParts.length == 0)
				return;
			var declared:Map<String, Bool> = [];
			for (dep in unit.dependencies)
				declared.set(dep.manifest, true);
			if (pathParts[pathParts.length - 1] == "*") {
				var pkg = pathParts.slice(0, pathParts.length - 1).join(".");
				for (candidate in packageOwners.get(pkg) ?? [])
					if (declared.exists(candidate.manifest))
						markUsed(unit, candidate);
				return;
			}
			// Try longest prefix against module owners, then package owners.
			var count = pathParts.length;
			while (count > 0) {
				var prefix = pathParts.slice(0, count).join(".");
				var matchedAny = false;
				for (candidate in moduleOwners.get(prefix) ?? [])
					if (declared.exists(candidate.manifest)) {
						markUsed(unit, candidate);
						matchedAny = true;
					}
				if (matchedAny)
					return;
				count--;
			}
			var full = pathParts.join(".");
			for (dep in unit.dependencies) {
				var target = unitAt(dep.manifest);
				if (target.rootPackage != null && target.rootPackage != ""
					&& (full == target.rootPackage || full.startsWith(target.rootPackage + ".")))
					markUsed(unit, target);
			}
		}

		for (file => unit in owners) {
			if (unit.dependencies.length == 0)
				continue;
			var references = read(file);
			if (references == null)
				continue;
			for (reference in references.imports) {
				var resolved = resolveImport(unit, reference.path);
				if (resolved != null && resolved != unit && unit.declares(resolved))
					markUsed(unit, resolved);
				else
					markMatchingDeclared(unit, reference.path);
			}
			for (grant in references.grants)
				markMatchingDeclared(unit, grant.name.split("."));
		}

		for (unit in units) {
			if ((unitSourceCounts.get(unit.manifest) ?? 0) == 0)
				continue;
			if (isExcludedUnit(unit))
				continue;
			var used = usedDeps.get(unit.manifest);
			for (dependency in unit.dependencies) {
				var target = unitAt(dependency.manifest);
				if (!hasSourceFiles(target))
					continue;
				if (isUnusedDependencyAllowed(unit, dependency.name, target.name))
					continue;
				if (used == null || !used.exists(target.manifest))
					report(unit.manifest, dependencyLine(unit.manifest, dependency.name),
						'${unit.name} declares dependency "${dependency.name}" which is not referenced by any .hx file in ${unit.name}; remove it or add it to [lint] allowUnusedDependencies');
			}
		}
	}

	/**
	 * Reports references (`import`, `using`, qualified name) in non-excluded workspace units that resolve to a module in
	 * another workspace unit reached only transitively (not declared directly in `[dependencies]`).
	 */
	function checkUndeclaredDependencies():Void {
		var moduleOwners:Map<String, Array<LayeringUnit>> = [];
		var packageOwners:Map<String, Array<LayeringUnit>> = [];
		inline function addOwner(map:Map<String, Array<LayeringUnit>>, key:String, unit:LayeringUnit):Void {
			var list = map.get(key);
			if (list == null)
				map.set(key, list = []);
			if (list.indexOf(unit) < 0)
				list.push(unit);
		}
		for (unit in units) {
			for (root in unit.roots)
				for (file in sources(root)) {
					var relative = Paths.withoutExtension(file.removePrefix(root)).split("/");
					var stem = relative[relative.length - 1];
					var declared = declaredPackage(file);
					if (declared != null) {
						var modName = declared == "" ? stem : declared + "." + stem;
						addOwner(moduleOwners, modName, unit);
						if (declared != "")
							addOwner(packageOwners, declared, unit);
					} else {
						var relModule = relative.join(".");
						addOwner(moduleOwners, relModule, unit);
						if (relative.length > 1)
							addOwner(packageOwners, relative.slice(0, relative.length - 1).join("."), unit);
						if (unit.rootPackage != null && unit.rootPackage != "") {
							addOwner(moduleOwners, unit.rootPackage + "." + relModule, unit);
							addOwner(packageOwners, unit.rootPackage, unit);
							if (relative.length > 1)
								addOwner(packageOwners,
									unit.rootPackage + "." + relative.slice(0, relative.length - 1).join("."), unit);
						}
					}
				}
		}

		for (file => unit in owners) {
			if (isExcludedUnit(unit) || unit.dependencies.length == 0)
				continue;
			var references = read(file);
			if (references == null)
				continue;
			for (reference in references.imports) {
				var target = resolveUndeclaredTarget(unit, reference.path, moduleOwners, packageOwners);
				if (target == null || target == unit || unit.declares(target))
					continue;
				if (isUndeclaredDependencyAllowed(unit, target))
					continue;
				var ref = reference.path.join(".");
				report(file, reference.line,
					'${unit.name} references $ref from ${target.name}, which is not declared in [dependencies] (only reached transitively)');
			}
		}
	}

	function resolveUndeclaredTarget(unit:LayeringUnit, pathParts:Array<String>,
			moduleOwners:Map<String, Array<LayeringUnit>>,
			packageOwners:Map<String, Array<LayeringUnit>>):Null<LayeringUnit> {
		if (pathParts.length == 0)
			return null;
		var reach = closure(unit);
		function pickTransitive(candidates:Null<Array<LayeringUnit>>):{matched:Bool, target:Null<LayeringUnit>} {
			if (candidates == null || candidates.length == 0)
				return {matched: false, target: null};
			var transitive:Null<LayeringUnit> = null;
			for (candidate in candidates) {
				if (candidate == unit || unit.declares(candidate))
					return {matched: true, target: null};
				if (transitive == null && reach.exists(candidate.manifest))
					transitive = candidate;
			}
			return {matched: transitive != null, target: transitive};
		}
		if (pathParts[pathParts.length - 1] == "*") {
			var pkg = pathParts.slice(0, pathParts.length - 1).join(".");
			return pickTransitive(packageOwners.get(pkg)).target;
		}
		var count = pathParts.length;
		while (count > 0) {
			var prefix = pathParts.slice(0, count).join(".");
			var picked = pickTransitive(moduleOwners.get(prefix));
			if (picked.matched)
				return picked.target;
			count--;
		}
		return null;
	}

	function hasSourceFiles(unit:LayeringUnit):Bool {
		for (root in unit.roots)
			if (sources(root).length > 0)
				return true;
		return false;
	}

	function checkSplitPackages():Void {
		if (!deniesSplitPackages)
			return;
		for (name => owners in packages) {
			if (owners.length < 2 || allowedSplitPackages.exists(name))
				continue;
			var entries = [
				for (entry in owners)
					if (!isExcludedUnit(entry.unit)
					&& !ManifestPolicyLint.matchesAllowlist(allowedSplitUnits, entry.unit.name,
					entry.unit.manifest, root))
					entry
			];
			if (entries.length > 1) {
				entries.sort((left, right) -> std.Comparison.compare(left.unit.manifest, right.unit.manifest));
				report(entries[1].file, 1,
					'package $name is split across '
					+ [for (entry in entries) '${entry.unit.name} (${entry.unit.manifest})'].join(", "));
			}
		}
	}

	/**
	 * Determines a library file's Haxe package name: uses its explicit `package foo.bar;` header when present, else
	 * combines the unit's `rootPackage` (if any) with the file's directory relative to its source root.
	 */
	static function packageNameOf(file:String, unit:LayeringUnit, relative:Array<String>):Null<String> {
		var declared = declaredPackage(file);
		if (declared != null)
			return declared;
		var dirs = relative.length > 1 ? relative.slice(0, relative.length - 1).join(".") : "";
		if (unit.rootPackage != null && unit.rootPackage != "")
			return dirs == "" ? unit.rootPackage : unit.rootPackage + "." + dirs;
		return dirs == "" ? null : dirs;
	}

	/** Reads the leading `package a.b;` header of `file`, returning `""` for `package;`, or null when absent. */
	static function declaredPackage(path:String):Null<String> {
		var source:Null<String> = try HostFiles.readText(path) catch (_:Exception) null;
		if (source == null)
			return null;
		var bytes = source.utf8Bytes(), i = 0, len = bytes.length;
		// Skip UTF-8 BOM if present.
		if (len >= 3 && bytes.get(0) == 0xEF && bytes.get(1) == 0xBB && bytes.get(2) == 0xBF)
			i = 3;
		while (i < len) {
			var c = bytes.get(i);
			if (c == 32 || c == 9 || c == 10 || c == 13) {
				i++;
			} else if (c == "/".code && i + 1 < len && bytes.get(i + 1) == "/".code) {
				i += 2;
				while (i < len && bytes.get(i) != 10)
					i++;
			} else if (c == "/".code && i + 1 < len && bytes.get(i + 1) == "*".code) {
				i += 2;
				while (i + 1 < len && !(bytes.get(i) == "*".code && bytes.get(i + 1) == "/".code))
					i++;
				i = i + 2 <= len ? i + 2 : len;
			} else
				break;
		}
		if (!new TextCursor(source, bytes.textIndex(i)).skipText("package"))
			return null;
		var after = i + 7 < len ? bytes.get(i + 7) : -1;
		if ((after == "_".code || (after >= "a".code && after <= "z".code)
			|| (after >= "A".code && after <= "Z".code) || (after >= "0".code && after <= "9".code)))
			return null;
		i += 7;
		var semi = i;
		while (semi < len && bytes.get(semi) != ";".code)
			semi++;
		if (semi == len)
			return null;
		var buf = new StringBuilder();
		for (k in i...semi) {
			var ch = bytes.get(k);
			if (ch == 32 || ch == 9 || ch == 10 || ch == 13)
				continue;
			if (ch == ".".code || ch == "_".code || (ch >= "a".code && ch <= "z".code)
				|| (ch >= "A".code && ch <= "Z".code) || (ch >= "0".code && ch <= "9".code))
				buf.appendChar(ch);
			else
				return null;
		}
		return buf.toString();
	}

	function checkFile(file:String, unit:LayeringUnit):Void {
		var hasForbid = unitMatchesAnyForbid(unit);
		if (!unit.library && !hasForbid)
			return;
		var references = read(file);
		if (references == null)
			return;
		for (reference in references.imports) {
			var target = resolveImport(unit, reference.path);
			var path = reference.path.join(".");
			if (target != null && target != unit) {
				if (unit.library && unit.layer >= 0 && target.layer > unit.layer)
					report(file, reference.line,
						'${describe(unit)} ${reference.verb} $path from ${describe(target)}, a higher layer');
				if (unit.library && !unit.declares(target))
					report(file, reference.line,
						'${unit.name} ${reference.verb} $path from ${target.name}, which it does not declare as a dependency');
			}
			if (hasForbid) {
				var forbidTarget = target;
				if (forbidTarget == null) {
					var wildcard = reference.path[reference.path.length - 1] == "*";
					var dotted = wildcard ? reference.path.slice(0, reference.path.length - 1).join(".") : path;
					forbidTarget = resolveByRootPackage(unit, dotted, wildcard);
				}
				if (forbidTarget != null && forbidTarget != unit) {
					var forbidden = firstForbidMatch(unit, forbidTarget);
					if (forbidden != null)
						report(file, reference.line,
							'${unit.name} ${reference.verb} $path from ${forbidTarget.name}, forbidden by [layering.forbid] "${forbidden.source}" -> "${forbidden.target}"');
				}
			}
		}
		if (unit.library)
			for (grant in references.grants) {
				var target = grantTarget(unit, grant.name, grant.metadata == "allow");
				if (target != null)
					report(file, grant.line,
						'@:${grant.metadata}(${grant.name}) in ${unit.name} names ${target.name}, which ${unit.name} does not depend on');
			}
	}

	/** The unit an import reaches, found as the compiler finds it: the unit's own roots, then its dependencies'. */
	function resolveImport(unit:LayeringUnit, path:Array<String>):Null<LayeringUnit> {
		var roots = visible(unit);
		if (path[path.length - 1] == "*") {
			var directory = path.slice(0, path.length - 1).join("/") + "/";
			for (root in roots) {
				var owners = directoryOwners.get(root + directory);
				if (owners != null)
					return unit.roots.indexOf(root) >= 0 ? unit : owners[0];
			}
			return null;
		}
		var count = path.length;
		while (count > 0) {
			var module = path.slice(0, count).join("/") + ".hx";
			for (root in roots) {
				var owner = owners.get(root + module);
				if (owner != null)
					return unit.roots.indexOf(root) >= 0 ? unit : owner;
			}
			count--;
		}
		return null;
	}

	/** Fallback resolution for units that declare `rootPackage` with files placed directly under their source roots. */
	function resolveByRootPackage(unit:LayeringUnit, dotted:String, wildcard:Bool):Null<LayeringUnit> {
		var reach = closure(unit);
		for (candidate in units) {
			if (!reach.exists(candidate.manifest) || candidate.rootPackage == null || candidate.rootPackage == "")
				continue;
			var rp = candidate.rootPackage;
			if (dotted != rp && !dotted.startsWith(rp + "."))
				continue;
			var tail = dotted == rp ? "" : dotted.removePrefix(rp + ".");
			if (wildcard) {
				var dir = tail == "" ? "" : tail.replace(".", "/") + "/";
				for (root in candidate.roots)
					if (directoryOwners.exists(root + dir))
						return candidate;
			} else if (tail != "") {
				var parts = tail.split(".");
				var count = parts.length;
				while (count > 0) {
					var module = parts.slice(0, count).join("/") + ".hx";
					for (root in candidate.roots)
						if (owners.exists(root + module))
							return candidate;
					count--;
				}
			}
		}
		return null;
	}

	/**
	 * The unit outside `unit`'s dependency closure that an `@:allow` or `@:access` name points at, or null when the name is the
	 * unit's own, in its closure, a declared `[package] friends` target of `@:allow`, or nothing the workspace defines. The
	 * longest prefix that is a module or a package decides.
	 */
	function grantTarget(unit:LayeringUnit, name:String, isAllow:Bool):Null<LayeringUnit> {
		var parts = name.split("."), reach = closure(unit);
		var count = parts.length;
		while (count > 0) {
			var prefix = parts.slice(0, count).join("."),
				candidates = modules.get(prefix) ?? [for (entry in packages.get(prefix) ?? []) entry.unit];
			if (candidates.length > 0) {
				for (candidate in candidates)
					if (reach.exists(candidate.manifest)
						|| (isAllow && unit.friends.indexOf(candidate.name) >= 0))
						return null;
				return candidates[0];
			}
			count--;
		}
		return null;
	}

	/** The unit of a manifest the workspace reaches: every dependency's manifest is one, as loading the units made them. */
	function unitAt(manifest:String):LayeringUnit {
		var unit = unitByManifest.get(manifest);
		if (unit == null)
			throw new InternalError('Layering found no unit for $manifest');
		return unit;
	}

	/** The source roots `unit`'s imports resolve against: its own, then each dependency's, breadth first. */
	function visible(unit:LayeringUnit):Array<String> {
		var cached = visibleRoots.get(unit.manifest);
		if (cached != null)
			return cached;
		var roots:Array<String> = [], queue = [unit], seen = [unit.manifest => true];
		while (queue.length > 0) {
			var next = queue.splice(0, 1)[0];
			for (root in next.roots)
				if (roots.indexOf(root) < 0)
					roots.push(root);
			for (dependency in next.dependencies)
				if (!seen.exists(dependency.manifest)) {
					seen.set(dependency.manifest, true);
					queue.push(unitAt(dependency.manifest));
				}
		}
		visibleRoots.set(unit.manifest, roots);
		return roots;
	}

	/** `unit` and every unit it depends on, directly or not, by manifest. */
	function closure(unit:LayeringUnit):Map<String, Bool> {
		var cached = closures.get(unit.manifest);
		if (cached != null)
			return cached;
		var reach = [unit.manifest => true], queue = [unit];
		while (queue.length > 0)
			for (dependency in queue.splice(0, 1)[0].dependencies)
				if (!reach.exists(dependency.manifest)) {
					reach.set(dependency.manifest, true);
					queue.push(unitAt(dependency.manifest));
				}
		closures.set(unit.manifest, reach);
		return reach;
	}

	/**
	 * The file's tokens, lexed again with its conditional-compilation directives blanked when the lexer rejects it as written.
	 * Null when the lexer rejects it either way.
	 */
	static function tokenize(path:String, file:SourceFile):Null<Array<Token>> {
		try {
			return new Lexer(file).tokenize();
		} catch (_:Exception) {}
		var bytes = file.bytes.sub(0, file.bytes.length);
		try {
			for (offset in 0...bytes.length)
				if (bytes.get(offset) == "#".code)
					for (index in offset...ConditionalCompilation.directiveEnd(file, offset))
						bytes.set(index, " ".code);
			return new Lexer(new SourceFile(path, bytes.toString())).tokenize();
		} catch (_:Exception) {
			return null;
		}
	}

	/**
	 * A file's imports, `using`s and access grants, with every conditional-compilation branch kept: the directives are blanked,
	 * not evaluated. Null when the lexer rejects the file.
	 */
	static function read(path:String):Null<LayeringReferences> {
		var source = HostFiles.readText(path), file = new SourceFile(path, source);
		final lexed = tokenize(path, file);
		if (lexed == null)
			return null;
		final tokens:Array<Token> = lexed;
		var references:LayeringReferences = {imports: [], grants: []}, packageName:Array<String> = [], index = 0;
		if (tokens.length > 0 && tokens[0].kind == TokenKind.Package)
			while (++index < tokens.length && tokens[index].kind != TokenKind.Semicolon)
				if (tokens[index].kind != TokenKind.Dot)
					packageName.push(tokens[index].text);
		while (index < tokens.length) {
			var token = tokens[index++];
			if (token.kind == TokenKind.Import || isUsing(tokens, index - 1)) {
				var path:Array<String> = [];
				while (index < tokens.length && (isWord(tokens[index].text) || tokens[index].kind == TokenKind.Star)) {
					path.push(tokens[index++].text);
					if (index < tokens.length && tokens[index].kind == TokenKind.Dot)
						index++;
					else
						break;
				}
				if (path.length > 0)
					references.imports.push({path: path, line: file.lineAt(token.offset), verb: "imports"});
			} else if (token.kind == TokenKind.Identifier && (index == 1 || tokens[index - 2].kind != TokenKind.Dot)) {
				var path = qualifiedPath(tokens, index - 1), line = file.lineAt(token.offset);
				if (path != null && !references.imports.any(reference -> reference.line == line
					&& reference.path.join(".") == path.join(".")))
					references.imports.push({path: path, line: line, verb: "names"});
			} else if (token.kind == TokenKind.At && index + 2 < tokens.length && tokens[index].kind == TokenKind.Colon
				&& (tokens[index + 1].text == "allow" || tokens[index + 1].text == "access")
				&& tokens[index + 2].kind == TokenKind.LeftParen) {
				var metadata = tokens[index + 1].text, name = "";
				index += 3;
				while (index < tokens.length && tokens[index].kind != TokenKind.RightParen) {
					if (tokens[index].kind == TokenKind.Comma) {
						addGrant(references, name, metadata, packageName, file.lineAt(token.offset));
						name = "";
					} else
						name += tokens[index].text;
					index++;
				}
				addGrant(references, name, metadata, packageName, file.lineAt(token.offset));
			}
		}
		return references;
	}

	/**
	 * The full name that starts at `index` in code, as `pkg.sub.Type`: lower-case words joined by dots up to the first capitalized
	 * one. Null when the tokens there are not one, such as a field access `value.field` or a lone `Type`.
	 */
	static function qualifiedPath(tokens:Array<Token>, index:Int):Null<Array<String>> {
		var path:Array<String> = [];
		while (index < tokens.length && tokens[index].kind == TokenKind.Identifier && isWord(tokens[index].text)) {
			var word = tokens[index].text, first = word.utf8Bytes().get(0);
			path.push(word);
			if (first >= "A".code && first <= "Z".code)
				return path.length > 1 ? path : null;
			if (index + 1 >= tokens.length || tokens[index + 1].kind != TokenKind.Dot)
				return null;
			index += 2;
		}
		return null;
	}

	/** Whether the token at `index` starts a `using` statement: the word `using` where a statement may start. */
	static function isUsing(tokens:Array<Token>, index:Int):Bool {
		if (tokens[index].kind != TokenKind.Identifier || tokens[index].text != "using")
			return false;
		return index == 0 || tokens[index - 1].kind == TokenKind.Semicolon
			|| tokens[index - 1].kind == TokenKind.RightBrace;
	}

	static function addGrant(references:LayeringReferences, name:String, metadata:String, packageName:Array<String>,
			line:Int):Void {
		if (name == "")
			return;
		var qualified = !name.contains(".") && packageName.length > 0 ? packageName.join(".") + "." + name : name;
		references.grants.push({name: qualified, metadata: metadata, line: line});
	}

	static function isWord(text:String):Bool {
		if (text.isEmpty())
			return false;
		var bytes = text.utf8Bytes();
		for (index in 0...bytes.length) {
			var code = bytes.get(index);
			if (!(code == "_".code || (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
				|| (index > 0 && code >= "0".code && code <= "9".code)))
				return false;
		}
		return true;
	}

	/** The line of the manifest that declares dependency `name`: its key after the `dependencies` key, else line 1. */
	static function dependencyLine(manifest:String, name:String):Int {
		var lines = HostFiles.readText(manifest).split("\n"), inDependencies = false;
		for (index in 0...lines.length) {
			var line = lines[index].trim();
			if (line.contains("dependencies")) {
				if (line.contains('dependencies.$name]'))
					return index + 1;
				// An array of names may be on the key's own line.
				if (line.contains('"$name"'))
					return index + 1;
				inDependencies = true;
			} else if (inDependencies
				&& (line.startsWith('"$name"') || line.startsWith('$name ')
				|| line.startsWith('$name=')))
				return index + 1;
		}
		return 1;
	}

	static function describe(unit:LayeringUnit):String
		return '${unit.name} (layer ${unit.layer + 1})';

	function report(path:String, line:Int, message:String):Void
		findings.push({path: path, line: line, message: message});
}
