package cli.lint;

import build.WorkspaceManifest;
import cli.WorkspaceFiles;
import compiler.NullSafetyRule.NullSafetyMode;
import haxe.io.Path;
import portable.toml.TomlParser;
import project.PackageManifest;
import sys.io.File;

private typedef ManifestPolicies = {
	final exclude:Array<String>;
	final forbidNullSafetyDowngrade:Bool;
	final allowNullSafetyDowngrade:Array<String>;
	final forbidWarningsAsErrorsOptOut:Bool;
	final allowWarningsAsErrorsOptOut:Array<String>;
	final forbidScopeSourceRootsFalse:Bool;
	final allowScopeSourceRootsFalse:Array<String>;
	final requireRootPackage:Bool;
	final allowMissingRootPackage:Array<String>;
	final forbidCrossPackageSourceRoots:Bool;
	final allowCrossPackageSourceRoots:Array<String>;
	final forbidRedundantDefaults:Bool;
	final allowRedundantDefaults:Array<String>;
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
 *   forbidNullSafetyDowngrade = true
 *   allowNullSafetyDowngrade = ["legacy-pkg"]
 *   forbidWarningsAsErrorsOptOut = true
 *   allowWarningsAsErrorsOptOut = ["app"]
 *   forbidScopeSourceRootsFalse = true
 *   allowScopeSourceRootsFalse = ["ported-lib"]
 *   requireRootPackage = true
 *   allowMissingRootPackage = ["legacy-pkg"]
 *   forbidCrossPackageSourceRoots = true
 *   allowCrossPackageSourceRoots = ["tools/bundle"]
 *   forbidRedundantDefaults = true
 *   allowRedundantDefaults = ["template"]
 *
 * - `requireRootPackage`: a library (a manifest with `[package]` and no `entry`) declares its `rootPackage`.
 * - `forbidCrossPackageSourceRoots`: no `sourceRoots` entry is a directory outside the manifest's own, by `..`, `${workspace}/`
 *   or an absolute path; `src/../lib` is inside it.
 * - `forbidRedundantDefaults`: `nullSafety`, `warningsAsErrors`, `target` and `[lint] enable` are not set to the value the
 *   manifest inherits anyway, from the `[defaults]` and `[defaults.lint]` of its nearest workspace file. The rules of `enable` are
 *   compared in any order.
 *
 * Every policy defaults to `false` so existing workspaces are unaffected until they opt in. Allowlist entries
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
			config = loadConfig(workspacePath, policyPath ?? workspacePath);
		if (!config.forbidNullSafetyDowngrade && !config.forbidWarningsAsErrorsOptOut
			&& !config.forbidScopeSourceRootsFalse && !config.requireRootPackage
			&& !config.forbidCrossPackageSourceRoots && !config.forbidRedundantDefaults)
			return [];
		var normalizedRoot = Path.removeTrailingSlashes(Path.normalize(workspace.root)),
			manifests = new WorkspaceFiles(workspace, config.exclude).manifests();
		var findings:Array<{path:String, line:Int, message:String}> = [];
		for (manifest in manifests) {
			if (!StringTools.endsWith(manifest, ".toml"))
				continue;
			checkManifest(manifest, normalizedRoot, config, findings);
		}
		findings.sort((left, right) -> {
			if (left.path != right.path)
				return Reflect.compare(left.path, right.path);
			return left.line != right.line ? left.line - right.line : Reflect.compare(left.message, right.message);
		});
		return [for (finding in findings) '${finding.path}:${finding.line}: ${finding.message}'];
	}

	static function loadConfig(workspacePath:String, policyPath:String):ManifestPolicies {
		var lintSection = NoCompatLint.readLintSection(policyPath);
		if (lintSection == null && policyPath != workspacePath)
			lintSection = NoCompatLint.readLintSection(workspacePath);
		function policy(key:String):Bool
			return lintSection != null && (NoCompatLint.readOptionalBool(lintSection, key, policyPath) ?? false);
		function names(key:String):Array<String>
			return lintSection == null ? [] : NoCompatLint.readOptionalStringArray(lintSection, key, policyPath) ?? [];
		return {
			exclude: names("exclude"),
			forbidNullSafetyDowngrade: policy("forbidNullSafetyDowngrade"),
			allowNullSafetyDowngrade: names("allowNullSafetyDowngrade"),
			forbidWarningsAsErrorsOptOut: policy("forbidWarningsAsErrorsOptOut"),
			allowWarningsAsErrorsOptOut: names("allowWarningsAsErrorsOptOut"),
			forbidScopeSourceRootsFalse: policy("forbidScopeSourceRootsFalse"),
			allowScopeSourceRootsFalse: names("allowScopeSourceRootsFalse"),
			requireRootPackage: policy("requireRootPackage"),
			allowMissingRootPackage: names("allowMissingRootPackage"),
			forbidCrossPackageSourceRoots: policy("forbidCrossPackageSourceRoots"),
			allowCrossPackageSourceRoots: names("allowCrossPackageSourceRoots"),
			forbidRedundantDefaults: policy("forbidRedundantDefaults"),
			allowRedundantDefaults: names("allowRedundantDefaults")
		};
	}

	static function checkManifest(manifest:String, root:String, config:ManifestPolicies, findings:Array<{
		path:String,
		line:Int,
		message:String
	}>):Void {
		var content:String;
		try {
			content = File.getContent(manifest);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		var doc:Dynamic = try TomlParser.parse(content) catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		};
		if (doc == null || !Reflect.isObject(doc))
			return;

		var packageName = extractPackageName(doc),
			normalizedManifest = Path.normalize(manifest),
			relativePath = StringTools.startsWith(normalizedManifest, root + "/")
				? normalizedManifest.substr(root.length + 1) : normalizedManifest,
			relativeDir = Path.removeTrailingSlashes(Path.directory(relativePath));

		if (config.forbidNullSafetyDowngrade
			&& !matchesAllowlist(config.allowNullSafetyDowngrade, packageName, relativePath, relativeDir)
			&& Reflect.hasField(doc, "nullSafety")) {
			var raw:Dynamic = Reflect.field(doc, "nullSafety");
			if (raw is String) {
				var mode:String = cast raw;
				if (mode == "warn" || mode == "off")
					findings.push({
						path: manifest,
						line: keyLine(content, "nullSafety"),
						message: 'manifest explicitly downgrades nullSafety to "$mode"'
					});
			}
		}

		if (config.forbidWarningsAsErrorsOptOut
			&& !matchesAllowlist(config.allowWarningsAsErrorsOptOut, packageName, relativePath, relativeDir)
			&& Reflect.hasField(doc, "warningsAsErrors")) {
			var raw:Dynamic = Reflect.field(doc, "warningsAsErrors");
			if ((raw is Bool) && !(cast raw:Bool))
				findings.push({
					path: manifest,
					line: keyLine(content, "warningsAsErrors"),
					message: 'manifest explicitly opts out of warningsAsErrors (warningsAsErrors = false)'
				});
		}

		if (config.forbidScopeSourceRootsFalse
			&& !matchesAllowlist(config.allowScopeSourceRootsFalse, packageName, relativePath, relativeDir)
			&& Reflect.hasField(doc, "scopeSourceRoots")) {
			var raw:Dynamic = Reflect.field(doc, "scopeSourceRoots");
			if ((raw is Bool) && !(cast raw:Bool))
				findings.push({
					path: manifest,
					line: keyLine(content, "scopeSourceRoots"),
					message: 'manifest explicitly disables scopeSourceRoots (scopeSourceRoots = false)'
				});
		}

		if (config.requireRootPackage
			&& !matchesAllowlist(config.allowMissingRootPackage, packageName, relativePath, relativeDir)
			&& Reflect.field(doc, "package") != null && Reflect.field(doc, "entry") == null
			&& Reflect.field(doc, "rootPackage") == null)
			findings.push({
				path: manifest,
				line: sectionLine(content, "package"),
				message: "library manifest declares no rootPackage"
			});

		if (config.forbidCrossPackageSourceRoots
			&& !matchesAllowlist(config.allowCrossPackageSourceRoots, packageName, relativePath, relativeDir))
			checkSourceRoots(manifest, doc, content, findings);

		if (config.forbidRedundantDefaults
			&& !matchesAllowlist(config.allowRedundantDefaults, packageName, relativePath, relativeDir))
			checkRedundantDefaults(manifest, doc, content, findings);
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
		var directory = Path.removeTrailingSlashes(Path.normalize(Path.directory(manifest)));
		for (index in 0...written.length) {
			var root = Path.removeTrailingSlashes(Path.normalize(Path.isAbsolute(resolved[index])
				? resolved[index] : Path.join([directory, resolved[index]])));
			if (root != directory && !StringTools.startsWith(root, directory + "/"))
				findings.push({
					path: manifest,
					line: valueLine(content, "sourceRoots", written[index]),
					message: 'manifest takes sourceRoots entry "${written[index]}" from outside its own directory; depend on the package that owns it'
				});
		}
	}

	/** The settings that repeat what the manifest inherits from its workspace. */
	static function checkRedundantDefaults(manifest:String, doc:Dynamic, content:String,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var defaults = PackageManifest.inheritedDefaults(manifest);
		if (defaults == null)
			return;
		function redundant(line:Int, setting:String, section:String):Void
			findings.push({
				path: manifest,
				line: line,
				message: 'manifest repeats the workspace default $setting; omit it to inherit [$section]'
			});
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
		var lint:Dynamic = Reflect.field(doc, "lint"), inherited = defaults.lintEnable;
		if (lint != null && Reflect.isObject(lint) && inherited != null) {
			var enabled = strings(Reflect.field(lint, "enable"));
			if (enabled.length > 0 && !Lambda.exists(enabled, rule -> inherited.indexOf(rule) < 0)
				&& !Lambda.exists(inherited, rule -> enabled.indexOf(rule) < 0))
				redundant(keyLine(content, "enable", "lint"),
					'[lint] enable = [${[for (rule in enabled) '"$rule"'].join(", ")}]', "defaults.lint");
		}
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

	static function extractPackageName(doc:Dynamic):Null<String> {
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

	static function matchesAllowlist(allowlist:Array<String>, packageName:Null<String>, relativePath:String,
			relativeDir:String):Bool {
		for (entry in allowlist) {
			var normalized = Path.removeTrailingSlashes(StringTools.replace(StringTools.trim(entry), "\\", "/"));
			if (normalized == "")
				continue;
			if (packageName != null && normalized == packageName)
				return true;
			if (relativePath == normalized || relativeDir == normalized
				|| StringTools.startsWith(relativePath, normalized + "/"))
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

	/** The line of the string `value` in the array `key` holds, which may span lines, else the line of `key`. */
	static function valueLine(content:String, key:String, value:String):Int {
		var lines = content.split("\n"), start = keyLine(content, key);
		for (index in start - 1...lines.length) {
			if (lines[index].indexOf('"$value"') >= 0 || lines[index].indexOf('\'$value\'') >= 0)
				return index + 1;
			if (lines[index].indexOf("]") >= 0)
				break;
		}
		return start;
	}
}
