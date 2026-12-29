package lint;

import build.WorkspaceManifest;
import build.WorkspaceManifest.WorkspaceLintPolicy;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.formatter.ProjectFormat;
import compiler.core.Paths;
import compiler.core.TomlDocument;
import project.ManifestSchema;
import project.PackageManifest;
import project.PackageManifest.ClosureParameters;
import project.PackageManifest.LintManifest;
import sys.FileSystem;
import sys.io.File;
import workspace.WorkspaceFiles;

private typedef ManifestPolicies = {
	final denyNullSafetyDowngrade:Bool;
	final allowNullSafetyDowngrade:Array<String>;
	final denyWarningsAsErrorsOptOut:Bool;
	final allowWarningsAsErrorsOptOut:Array<String>;
	final denyUnscopedSourceRoots:Bool;
	final allowUnscopedSourceRoots:Array<String>;
	final denyLintDisable:Array<String>;
	final allowLintDisable:Array<String>;
	final denyMissingRootPackage:Bool;
	final allowMissingRootPackage:Array<String>;
	final denyCrossPackageSourceRoots:Bool;
	final allowCrossPackageSourceRoots:Array<String>;
	final denyOverlappingSourceRoots:Bool;
	final allowOverlappingSourceRoots:Array<String>;
	final denyRedundantPackageDirs:Bool;
	final allowRedundantPackageDirs:Array<String>;
	final denyKebabCasePackageNames:Bool;
	final allowKebabCasePackageNames:Array<String>;
	final denyRedundantDefaults:Bool;
	final allowRedundantDefaults:Array<String>;
}

private typedef LibrarySourceRoots = {
	final manifest:String;
	final relManifest:String;
	final directory:String;
	final packageName:String;
	final roots:Array<{written:String, absPath:String, relPath:String, line:Int}>;
}

/**
 * Rule `manifest-policy` of `haxeon lint --only manifest-policy --workspace FILE [--layering FILE]`:
 * checks discovered `haxeon*.toml` manifests in a workspace for forbidden explicit downgrades or opt-outs
 * (clean manifests that omit defaults — e.g. inheriting `[defaults]` from the workspace file — always pass), and for settings
 * that keep a workspace's packages from being uniform.
 *
 * Configuration in `*.workspace.toml` (or JSON):
 *
 *   [lint]
 *   exclude = ["exosuit", "haxeon", "third_party", "vendor"]
 *
 *   [lint.deny]
 *   null-safety-downgrade = true
 *   warnings-as-errors-opt-out = true
 *   unscoped-source-roots = true
 *   lint-disable = ["no-untyped"]
 *   missing-root-package = true
 *   cross-package-source-roots = true
 *   overlapping-source-roots = true
 *   redundant-package-dirs = true
 *   kebab-case-package-names = true
 *   redundant-defaults = true
 *
 *   [lint.allow]
 *   unscoped-source-roots = ["ported-lib"]
 *   missing-root-package = ["legacy-pkg"]
 *   cross-package-source-roots = ["tools/bundle"]
 *   overlapping-source-roots = ["legacy-split"]
 *   redundant-package-dirs = ["legacy-nested"]
 *   kebab-case-package-names = ["legacy_pkg"]
 *
 * - `null-safety-downgrade`: `nullSafety` is not set to `"off"`, nor to `"strict"` below a workspace whose default is
 *   `"strict-threaded"`.
 * - `lint-disable`: `[lint] disable` names none of these rules, nor a group that holds one.
 * - `missing-root-package`: a library (a manifest with `[package]` and no `entry`) declares its `rootPackage`.
 * - `cross-package-source-roots`: no `sourceRoots` entry is a directory outside the manifest's own, by `..`, `${workspace}/`
 *   or an absolute path; `src/../lib` is inside it.
 * - `overlapping-source-roots`: no two library manifests have identical or nested (ancestor/descendant) resolved `sourceRoots`.
 * - `redundant-package-dirs`: no library with a non-empty `rootPackage` and scoped source roots (`scopeSourceRoots != false`)
 *   nests a `<rootPackage>` subdirectory containing `.hx` files inside a scoped `sourceRoot`.
 * - `kebab-case-package-names`: every manifest declaring `[package] name` uses kebab-case (`[a-z][a-z0-9-]*`, ending in
 *   `[a-z0-9]`, with no dots, underscores, uppercase letters, or consecutive hyphens).
 * - `redundant-defaults`: `version`, `sourceRoots` and `outputDir` are not set to their defaults, nor `nullSafety`,
 *   `warningsAsErrors`, `target`, `closureParameters` and `[lint]` `preset`, `enable` and `disable` to the value the manifest
 *   inherits anyway, from the `[defaults]` and `[defaults.lint]` of its nearest workspace file, nor `[format]` to the style it
 *   inherits. The rules of `enable` and `disable` are compared in any order.
 *
 * Every policy is off by default so existing workspaces are unaffected until they opt in. Allowlist entries
 * match a manifest's package name, its normalized relative path, its relative directory, or a relative path prefix.
 */
class ManifestPolicyLint {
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
			policy = WorkspaceLintPolicy.select(workspacePath, policyPath),
			config = readPolicies(policy);
		if (!config.denyNullSafetyDowngrade && !config.denyWarningsAsErrorsOptOut && !config.denyUnscopedSourceRoots
			&& config.denyLintDisable.length == 0 && !config.denyMissingRootPackage
			&& !config.denyCrossPackageSourceRoots && !config.denyOverlappingSourceRoots
			&& !config.denyRedundantPackageDirs && !config.denyKebabCasePackageNames
			&& !config.denyRedundantDefaults)
			return [];
		var manifests = new WorkspaceFiles(workspace, policy.list("exclude")).manifests();
		var findings:Array<{path:String, line:Int, message:String}> = [];
		var libraryRoots:Array<LibrarySourceRoots> = [];
		for (manifest in manifests) {
			if (!StringTools.endsWith(manifest, ".toml"))
				continue;
			checkManifest(manifest, workspace.root, config, findings, libraryRoots);
		}
		if (config.denyOverlappingSourceRoots && libraryRoots.length > 1)
			checkOverlappingSourceRoots(libraryRoots, findings);
		findings.sort((left, right) -> {
			if (left.path != right.path)
				return Reflect.compare(left.path, right.path);
			return left.line != right.line ? left.line - right.line : Reflect.compare(left.message, right.message);
		});
		return [for (finding in findings) '${finding.path}:${finding.line}: ${finding.message}'];
	}

	static function readPolicies(policy:WorkspaceLintPolicy):ManifestPolicies {
		return {
			denyNullSafetyDowngrade: policy.denies("null-safety-downgrade") ?? false,
			allowNullSafetyDowngrade: policy.allowed("null-safety-downgrade"),
			denyWarningsAsErrorsOptOut: policy.denies("warnings-as-errors-opt-out") ?? false,
			allowWarningsAsErrorsOptOut: policy.allowed("warnings-as-errors-opt-out"),
			denyUnscopedSourceRoots: policy.denies("unscoped-source-roots") ?? false,
			allowUnscopedSourceRoots: policy.allowed("unscoped-source-roots"),
			denyLintDisable: policy.denied("lint-disable") ?? [],
			allowLintDisable: policy.allowed("lint-disable"),
			denyMissingRootPackage: policy.denies("missing-root-package") ?? false,
			allowMissingRootPackage: policy.allowed("missing-root-package"),
			denyCrossPackageSourceRoots: policy.denies("cross-package-source-roots") ?? false,
			allowCrossPackageSourceRoots: policy.allowed("cross-package-source-roots"),
			denyOverlappingSourceRoots: policy.denies("overlapping-source-roots") ?? false,
			allowOverlappingSourceRoots: policy.allowed("overlapping-source-roots"),
			denyRedundantPackageDirs: policy.denies("redundant-package-dirs") ?? false,
			allowRedundantPackageDirs: policy.allowed("redundant-package-dirs"),
			denyKebabCasePackageNames: policy.denies("kebab-case-package-names") ?? false,
			allowKebabCasePackageNames: policy.allowed("kebab-case-package-names"),
			denyRedundantDefaults: policy.denies("redundant-defaults") ?? false,
			allowRedundantDefaults: policy.allowed("redundant-defaults")
		};
	}

	static function checkManifest(manifest:String, root:String, config:ManifestPolicies, findings:Array<{
		path:String,
		line:Int,
		message:String
	}>, libraryRoots:Array<LibrarySourceRoots>):Void {
		var content:String;
		try {
			content = File.getContent(manifest);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		var doc:Dynamic = try PackageManifest.expandShorthand(TomlDocument.parse(content),
			manifest) catch (error:haxe.Exception) {
				findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
				return;
			};
		if (doc == null || !Reflect.isObject(doc))
			return;

		var packageName = extractPackageName(doc);
		function allowed(allowlist:Array<String>):Bool
			return matchesAllowlist(allowlist, packageName, manifest, root);

		if (config.denyNullSafetyDowngrade
			&& !allowed(config.allowNullSafetyDowngrade)
			&& Reflect.hasField(doc, "nullSafety")) {
			var raw:Dynamic = Reflect.field(doc, "nullSafety");
			if (raw is String) {
				var mode:String = cast raw;
				if (mode == "off"
					|| (mode == "strict"
					&& PackageManifest.inheritedDefaults(manifest)?.nullSafety == NullSafetyMode.StrictThreaded))
					findings.push({
						path: manifest,
						line: keyLine(content, "nullSafety"),
						message: 'manifest explicitly downgrades nullSafety to "$mode"'
					});
			}
		}

		if (config.denyWarningsAsErrorsOptOut
			&& !allowed(config.allowWarningsAsErrorsOptOut)
			&& Reflect.hasField(doc, "warningsAsErrors")) {
			var raw:Dynamic = Reflect.field(doc, "warningsAsErrors");
			if ((raw is Bool) && !(cast raw:Bool))
				findings.push({
					path: manifest,
					line: keyLine(content, "warningsAsErrors"),
					message: 'manifest explicitly opts out of warningsAsErrors (warningsAsErrors = false)'
				});
		}

		if (config.denyUnscopedSourceRoots
			&& !allowed(config.allowUnscopedSourceRoots)
			&& Reflect.hasField(doc, "scopeSourceRoots")) {
			var raw:Dynamic = Reflect.field(doc, "scopeSourceRoots");
			if ((raw is Bool) && !(cast raw:Bool))
				findings.push({
					path: manifest,
					line: keyLine(content, "scopeSourceRoots"),
					message: 'manifest explicitly disables scopeSourceRoots (scopeSourceRoots = false)'
				});
		}

		if (config.denyLintDisable.length > 0 && !allowed(config.allowLintDisable))
			checkLintDisable(manifest, doc, content, config.denyLintDisable, findings);

		if (config.denyMissingRootPackage
			&& !allowed(config.allowMissingRootPackage)
			&& Reflect.field(doc, "package") != null && Reflect.field(doc, "entry") == null
			&& Reflect.field(doc, "rootPackage") == null)
			findings.push({
				path: manifest,
				line: sectionLine(content, "package"),
				message: "library manifest declares no rootPackage"
			});

		if (config.denyCrossPackageSourceRoots
			&& !allowed(config.allowCrossPackageSourceRoots))
			checkSourceRoots(manifest, doc, content, findings);

		if (config.denyOverlappingSourceRoots
			&& !allowed(config.allowOverlappingSourceRoots)
			&& Reflect.field(doc, "package") != null && Reflect.field(doc, "entry") == null)
			collectLibrarySourceRoots(manifest, doc, content, root, packageName, libraryRoots);

		if (config.denyRedundantPackageDirs
			&& !allowed(config.allowRedundantPackageDirs)
			&& Reflect.field(doc, "package") != null && Reflect.field(doc, "entry") == null)
			checkRedundantPackageDirs(manifest, doc, content, findings);

		if (config.denyKebabCasePackageNames
			&& !allowed(config.allowKebabCasePackageNames))
			checkKebabCasePackageName(manifest, doc, content, findings);

		if (config.denyRedundantDefaults
			&& !allowed(config.allowRedundantDefaults))
			checkRedundantDefaults(manifest, doc, content, findings);
	}

	/** The entries of `[lint] disable` that turn off a rule of `denied`, by its name or by a group that holds it. */
	static function checkLintDisable(manifest:String, doc:Dynamic, content:String, denied:Array<String>,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var lint:Dynamic = Reflect.field(doc, "lint");
		if (!ManifestSchema.isObject(lint))
			return;
		var rules:Array<String> = [];
		for (name in denied)
			rules = rules.concat(LintManifest.expandRuleOrGroup(name) ?? []);
		for (name in strings(Reflect.field(lint, "disable"))) {
			var disabled = [
				for (rule in LintManifest.expandRuleOrGroup(name) ?? []) if (rules.indexOf(rule) >= 0) rule
			];
			if (disabled.length > 0)
				findings.push({
					path: manifest,
					line: valueLine(content, "disable", name, "lint"),
					message: 'manifest disables lint "$name"'
						+ (disabled[0] == name ? "" : ' (which holds ${disabled.join(", ")})')
						+ ', which the workspace forbids'
				});
		}
	}

	/** The entries of `sourceRoots` that name a directory outside the manifest's own. */
	static function checkSourceRoots(manifest:String, doc:Dynamic, content:String,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var written = strings(Reflect.field(doc, "sourceRoots"));
		if (written.length == 0)
			return;
		// With each `${workspace}` replaced; a manifest that uses it wrongly does not load at all, which its build reports.
		var resolved = try strings(Reflect.field(PackageManifest.decodeResolved(manifest, content),
			"sourceRoots")) catch (_:haxe.Exception) written;
		var directory = Paths.removeTrailingSlashes(Paths.normalize(Paths.directory(manifest)));
		for (index in 0...written.length) {
			var root = Paths.removeTrailingSlashes(Paths.normalize(Paths.isAbsolute(resolved[index])
				? resolved[index] : Paths.join([directory, resolved[index]])));
			if (root != directory && !StringTools.startsWith(root, Paths.addTrailingSlash(directory)))
				findings.push({
					path: manifest,
					line: valueLine(content, "sourceRoots", written[index]),
					message: 'manifest takes sourceRoots entry "${written[index]}" from outside its own directory; depend on the package that owns it'
				});
		}
	}

	static function resolveManifestRoots(manifest:String, doc:Dynamic, content:String,
			field:String, defaultEntries:Array<String>):{
				written:Array<String>,
				absPaths:Array<String>,
				explicit:Bool
			} {
		var explicit = Reflect.hasField(doc, field);
		var written = explicit ? strings(Reflect.field(doc, field)) : defaultEntries;
		if (written.length == 0)
			return {written: [], absPaths: [], explicit: explicit};
		var resolved = explicit ? (try strings(Reflect.field(PackageManifest.decodeResolved(manifest, content),
			field)) catch (_:haxe.Exception) written) : written;
		if (resolved.length != written.length)
			resolved = written;
		var directory = Paths.removeTrailingSlashes(Paths.normalize(Paths.directory(manifest)));
		var absPaths = [
			for (index in 0...written.length)
				Paths.removeTrailingSlashes(Paths.normalize(Paths.isAbsolute(resolved[index])
				? resolved[index] : Paths.join([directory, resolved[index]])))
		];
		return {written: written, absPaths: absPaths, explicit: explicit};
	}

	static function relativeToWorkspace(path:String, wsRoot:String):String {
		var prefix = Paths.addTrailingSlash(Paths.normalize(wsRoot));
		var normalized = Paths.removeTrailingSlashes(Paths.normalize(path));
		if (StringTools.startsWith(normalized, prefix))
			return normalized.removePrefix(prefix);
		return normalized == Paths.removeTrailingSlashes(Paths.normalize(wsRoot)) ? "." : normalized;
	}

	static function collectLibrarySourceRoots(manifest:String, doc:Dynamic, content:String, wsRoot:String,
			packageName:Null<String>, into:Array<LibrarySourceRoots>):Void {
		var resolved = resolveManifestRoots(manifest, doc, content, "sourceRoots", ["src"]);
		if (resolved.written.length == 0)
			return;
		var directory = Paths.removeTrailingSlashes(Paths.normalize(Paths.directory(manifest)));
		var name = packageName != null && packageName != "" ? packageName : Paths.withoutDirectory(directory);
		var defaultLine = sectionLine(content, "package");
		var entries = [
			for (index in 0...resolved.written.length) {
				written: resolved.written[index],
				absPath: resolved.absPaths[index],
				relPath: relativeToWorkspace(resolved.absPaths[index], wsRoot),
				line: resolved.explicit ? valueLine(content, "sourceRoots", resolved.written[index]) : defaultLine
			}
		];
		into.push({
			manifest: manifest,
			relManifest: relativeToWorkspace(manifest, wsRoot),
			directory: directory,
			packageName: name,
			roots: entries
		});
	}

	static function isStrictAncestor(ancestor:String, descendant:String):Bool
		return descendant != ancestor && StringTools.startsWith(descendant, Paths.addTrailingSlash(ancestor));

	static function isInsideDirectory(path:String, directory:String):Bool
		return path == directory || StringTools.startsWith(path, Paths.addTrailingSlash(directory));

	/** Reports pairs of distinct library manifests whose resolved `sourceRoots` are identical or nested. */
	static function checkOverlappingSourceRoots(libraries:Array<LibrarySourceRoots>,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		for (i in 0...libraries.length) {
			var left = libraries[i];
			for (j in i + 1...libraries.length) {
				var right = libraries[j];
				for (leftRoot in left.roots) {
					for (rightRoot in right.roots) {
						var same = leftRoot.absPath == rightRoot.absPath;
						var leftContainsRight = isStrictAncestor(leftRoot.absPath, rightRoot.absPath);
						var rightContainsLeft = isStrictAncestor(rightRoot.absPath, leftRoot.absPath);
						if (!same && !leftContainsRight && !rightContainsLeft)
							continue;
						var reportLeft = if (leftContainsRight) true
							else if (rightContainsLeft) false
							else {
								var leftInside = isInsideDirectory(leftRoot.absPath, left.directory);
								var rightInside = isInsideDirectory(rightRoot.absPath, right.directory);
								if (leftInside != rightInside)
									!leftInside;
								else if (left.directory.byteLength() != right.directory.byteLength())
									left.directory.byteLength() < right.directory.byteLength();
								else
									false;
							};
						var primary = reportLeft ? left : right;
						var primaryRoot = reportLeft ? leftRoot : rightRoot;
						var other = reportLeft ? right : left;
						var otherRoot = reportLeft ? rightRoot : leftRoot;
						findings.push({
							path: primary.manifest,
							line: primaryRoot.line,
							message: 'sourceRoots entry "${primaryRoot.written}" (${primaryRoot.relPath}) overlaps with package "${other.packageName}" (${other.relManifest}, sourceRoot "${otherRoot.relPath}")'
						});
					}
				}
			}
		}
	}

	/** Reports scoped `sourceRoots` that redundantly nest `<rootPackage>` subdirectories containing `.hx` files. */
	static function checkRedundantPackageDirs(manifest:String, doc:Dynamic, content:String,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var rawRootPackage:Dynamic = Reflect.field(doc, "rootPackage");
		if (!(rawRootPackage is String))
			return;
		var rootPackage = StringTools.trim((cast rawRootPackage:String));
		if (rootPackage == "")
			return;
		var rawScope:Dynamic = Reflect.field(doc, "scopeSourceRoots");
		if ((rawScope is Bool) && !(cast rawScope:Bool))
			return;
		var resolved = resolveManifestRoots(manifest, doc, content, "sourceRoots", ["src"]);
		if (resolved.written.length == 0)
			return;
		var unscoped = resolveManifestRoots(manifest, doc, content, "unscopedSourceRoots", []);
		var unscopedSet:Map<String, Bool> = [for (path in unscoped.absPaths) path => true];
		var pkgDirRel = StringTools.replace(rootPackage, ".", "/");
		var rpLine = keyLine(content, "rootPackage");
		for (index in 0...resolved.written.length) {
			var absRoot = resolved.absPaths[index];
			if (unscopedSet.exists(absRoot))
				continue;
			var nestedDir = Paths.join([absRoot, pkgDirRel]);
			if (FileSystem.exists(nestedDir) && FileSystem.isDirectory(nestedDir) && containsHxFile(nestedDir))
				findings.push({
					path: manifest,
					line: resolved.explicit ? valueLine(content, "sourceRoots", resolved.written[index]) : rpLine,
					message: 'sourceRoot "${resolved.written[index]}" is already scoped to rootPackage = "$rootPackage", so nesting "$pkgDirRel/" inside "${resolved.written[index]}/" is redundant'
				});
		}
	}

	static function containsHxFile(directory:String):Bool {
		var entries = try FileSystem.readDirectory(directory) catch (_:haxe.Exception) [];
		for (name in entries) {
			var path = Paths.addTrailingSlash(directory) + name;
			if (FileSystem.isDirectory(path)) {
				if (!StringTools.startsWith(name, ".") && name != "build" && name != "out" && containsHxFile(path))
					return true;
			} else if (StringTools.endsWith(name, ".hx")) {
				return true;
			}
		}
		return false;
	}

	/** Reports a manifest whose `[package] name` is not kebab-case. */
	static function checkKebabCasePackageName(manifest:String, doc:Dynamic, content:String,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var pkg:Dynamic = Reflect.field(doc, "package");
		if (pkg == null || !Reflect.isObject(pkg) || !Reflect.hasField(pkg, "name"))
			return;
		var raw:Dynamic = Reflect.field(pkg, "name");
		if (!(raw is String))
			return;
		var name:String = cast raw;
		if (!isKebabCasePackageName(name)) {
			var line = keyLine(content, "name", "package");
			if (line == 1 && !StringTools.startsWith(StringTools.trim(content.split("\n")[0]), "name"))
				line = keyLine(content, "package.name");
			findings.push({
				path: manifest,
				line: line,
				message: 'package name "$name" must be kebab-case ([a-z][a-z0-9-]*, no dots, underscores, or consecutive hyphens)'
			});
		}
	}

	/** Whether `name` is valid kebab-case: `[a-z]`, then `[a-z0-9]` or `-` immediately followed by `[a-z0-9]`. */
	public static function isKebabCasePackageName(name:String):Bool {
		if (name.isEmpty())
			return false;
		var bytes = name.utf8Bytes(), first = bytes.get(0);
		if (first < "a".code || first > "z".code)
			return false;
		var last = bytes.get(bytes.length - 1);
		if (!isLowerAlnum(last))
			return false;
		var prevHyphen = false;
		for (index in 1...bytes.length) {
			var code = bytes.get(index);
			if (code == "-".code) {
				if (prevHyphen)
					return false;
				prevHyphen = true;
			} else if (isLowerAlnum(code)) {
				prevHyphen = false;
			} else {
				return false;
			}
		}
		return true;
	}

	static inline function isLowerAlnum(code:Int):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "0".code && code <= "9".code);

	/** The settings that repeat a manifest's own defaults, or what it inherits from its workspace. */
	static function checkRedundantDefaults(manifest:String, doc:Dynamic, content:String,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		function repeats(line:Int, setting:String):Void
			findings.push({
				path: manifest,
				line: line,
				message: 'manifest repeats the default $setting; omit it'
			});
		if (Reflect.field(doc, "version") == 1)
			repeats(keyLine(content, "version"), "version = 1");
		var sourceRoots = strings(Reflect.field(doc, "sourceRoots"));
		if (sourceRoots.length == 1 && sourceRoots[0] == "src")
			repeats(keyLine(content, "sourceRoots"), 'sourceRoots = ["src"]');
		var outputDir:Dynamic = Reflect.field(doc, "outputDir");
		if ((outputDir is String) && (cast outputDir:String) == PackageManifest.defaultOutputDir(manifest))
			repeats(keyLine(content, "outputDir"), 'outputDir = "$outputDir"');

		function redundant(line:Int, setting:String, section:String):Void
			findings.push({
				path: manifest,
				line: line,
				message: 'manifest repeats the workspace default $setting; omit it to inherit [$section]'
			});
		if (repeatsFormat(manifest, Reflect.field(doc, "format")))
			findings.push({
				path: manifest,
				line: sectionLine(content, "format"),
				message: "manifest repeats the [format] section it inherits; omit it"
			});
		var defaults = PackageManifest.inheritedDefaults(manifest);
		if (defaults == null)
			return;
		var nullSafety:Dynamic = Reflect.field(doc, "nullSafety");
		if ((nullSafety is String) && defaults.nullSafety != null
			&& NullSafetyMode.parse(nullSafety) == defaults.nullSafety)
			redundant(keyLine(content, "nullSafety"), 'nullSafety = "$nullSafety"', "defaults");
		var warningsAsErrors:Dynamic = Reflect.field(doc, "warningsAsErrors");
		if ((warningsAsErrors is Bool) && defaults.warningsAsErrors != null
			&& (cast warningsAsErrors:Bool) == defaults.warningsAsErrors)
			redundant(keyLine(content, "warningsAsErrors"), 'warningsAsErrors = $warningsAsErrors', "defaults");
		var target:Dynamic = Reflect.field(doc, "target");
		if ((target is String) && defaults.target != null && (cast target:String) == defaults.target)
			redundant(keyLine(content, "target"), 'target = "$target"', "defaults");
		var closureParameters:Dynamic = Reflect.field(doc, "closureParameters");
		if ((closureParameters is String) && defaults.closureParameters != null
			&& ClosureParameters.parse(closureParameters) == defaults.closureParameters)
			redundant(keyLine(content, "closureParameters"), 'closureParameters = "$closureParameters"', "defaults");
		var lint:Dynamic = Reflect.field(doc, "lint");
		if (!ManifestSchema.isObject(lint))
			return;
		var preset:Dynamic = Reflect.field(lint, "preset");
		if ((preset is String) && defaults.lintPreset != null && (cast preset:String) == defaults.lintPreset)
			redundant(keyLine(content, "preset", "lint"), '[lint] preset = "$preset"', "defaults.lint");
		var enabled = strings(Reflect.field(lint, "enable")),
			disabled = strings(Reflect.field(lint, "disable")),
			off = expandRules(defaults.lintDisable ?? []);
		// A rule the workspace disables too is on only because the package enables it.
		if (sameRules(enabled, defaults.lintEnable)
			&& !Lambda.exists(expandRules(enabled), rule -> off.indexOf(rule) >= 0))
			redundant(keyLine(content, "enable", "lint"),
				'[lint] enable = [${[for (rule in enabled) '"$rule"'].join(", ")}]', "defaults.lint");
		// Likewise one the package enables is off only because it disables it.
		var on = expandRules(enabled);
		if (sameRules(disabled, defaults.lintDisable)
			&& !Lambda.exists(expandRules(disabled), rule -> on.indexOf(rule) >= 0))
			redundant(keyLine(content, "disable", "lint"),
				'[lint] disable = [${[for (rule in disabled) '"$rule"'].join(", ")}]', "defaults.lint");
	}

	/** Whether `section`, a manifest's `[format]`, says what its sources follow without it; false for one that is not valid. */
	static function repeatsFormat(manifest:String, section:Dynamic):Bool {
		if (section == null)
			return false;
		try {
			var inherited = ProjectFormat.inherited(manifest);
			return inherited != null && ProjectFormat.same(ProjectFormat.parse(section, manifest), inherited);
		} catch (_:haxe.Exception) {
			return false;
		}
	}

	/** Whether `rules` and `inherited` name the same rules and groups, in any order. */
	static function sameRules(rules:Array<String>, inherited:Null<Array<String>>):Bool
		return inherited != null && rules.length > 0 && !Lambda.exists(rules, rule -> inherited.indexOf(rule) < 0)
			&& !Lambda.exists(inherited, rule -> rules.indexOf(rule) < 0);

	static function expandRules(names:Array<String>):Array<String> {
		var rules:Array<String> = [];
		for (name in names)
			rules = rules.concat(LintManifest.expandRuleOrGroup(name) ?? []);
		return rules;
	}

	/** `value` as an array of strings; empty when it is anything else, which the manifest's own parser reports. */
	static function strings(value:Dynamic):Array<String> {
		if (!(value is Array))
			return [];
		var items:Array<Dynamic> = cast value;
		for (item in items)
			if (!(item is String))
				return [];
		return [for (item in items)(cast item:String)];
	}

	public static function extractPackageName(doc:Dynamic):Null<String> {
		var pkg:Dynamic = Reflect.field(doc, "package");
		if (pkg != null && Reflect.isObject(pkg) && Reflect.hasField(pkg, "name")) {
			var name:Dynamic = Reflect.field(pkg, "name");
			if (name is String)
				return cast name;
		}
		if (Reflect.hasField(doc, "name")) {
			var name:Dynamic = Reflect.field(doc, "name");
			if (name is String)
				return cast name;
		}
		return null;
	}

	/**
	 * Whether an entry of `allowlist` names the package `packageName`, or the file, directory or a directory above of `manifest`,
	 * relative to the workspace's directory `root`.
	 */
	public static function matchesAllowlist(allowlist:Array<String>, packageName:Null<String>, manifest:String,
			root:String):Bool {
		var prefix = Paths.addTrailingSlash(Paths.normalize(root)), relativePath = Paths.normalize(manifest);
		if (StringTools.startsWith(relativePath, prefix))
			relativePath = relativePath.removePrefix(prefix);
		for (entry in allowlist) {
			var normalized = Paths.removeTrailingSlashes(StringTools.replace(StringTools.trim(entry), "\\", "/"));
			if (normalized == "")
				continue;
			if (packageName != null && normalized == packageName)
				return true;
			if (relativePath == normalized
				|| StringTools.startsWith(relativePath, Paths.addTrailingSlash(normalized)))
				return true;
		}
		return false;
	}

	/** The line that sets `key`, below the header of `section` when it is given, else 1. */
	static function keyLine(content:String, key:String, ?section:String):Int {
		var lines = content.split("\n");
		for (index in (section == null ? 0 : sectionLine(content, section) - 1)...lines.length) {
			var trimmed = StringTools.trim(lines[index]);
			if (StringTools.startsWith(trimmed, key + " ") || StringTools.startsWith(trimmed, key + "=")
				|| StringTools.startsWith(trimmed, '"$key"'))
				return index + 1;
		}
		return 1;
	}

	/** The line of the header `[section]`, else 1. */
	static function sectionLine(content:String, section:String):Int {
		var lines = content.split("\n");
		for (index in 0...lines.length)
			if (StringTools.startsWith(StringTools.trim(lines[index]), '[$section]'))
				return index + 1;
		return 1;
	}

	/** The line of the string `value` in the array `key` holds (`keyLine`), which may span lines, else the line of `key`. */
	static function valueLine(content:String, key:String, value:String, ?section:String):Int {
		var lines = content.split("\n"), start = keyLine(content, key, section);
		for (index in start - 1...lines.length) {
			if (lines[index].contains('"$value"') || lines[index].contains('\'$value\''))
				return index + 1;
			if (lines[index].contains("]"))
				break;
		}
		return start;
	}
}
