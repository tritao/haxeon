package cli.lint;

import build.WorkspaceManifest;
import cli.WorkspaceFiles;
import haxe.io.Path;
import portable.toml.TomlParser;
import sys.io.File;

/**
 * Rule `manifest-policy` of `haxeon lint --only manifest-policy --workspace FILE [--layering FILE]`:
 * checks discovered `haxeon*.toml` manifests in a workspace for forbidden explicit downgrades or opt-outs
 * (clean manifests that omit defaults — e.g. inheriting `[defaults]` from the workspace file — always pass).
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
 *
 * All three policies default to `false` so existing workspaces are unaffected until they opt in. Allowlist entries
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
			&& !config.forbidScopeSourceRootsFalse)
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

	static function loadConfig(workspacePath:String, policyPath:String):{
		exclude:Array<String>,
		forbidNullSafetyDowngrade:Bool,
		allowNullSafetyDowngrade:Array<String>,
		forbidWarningsAsErrorsOptOut:Bool,
		allowWarningsAsErrorsOptOut:Array<String>,
		forbidScopeSourceRootsFalse:Bool,
		allowScopeSourceRootsFalse:Array<String>
	} {
		var lintSection = NoCompatLint.readLintSection(policyPath);
		if (lintSection == null && policyPath != workspacePath)
			lintSection = NoCompatLint.readLintSection(workspacePath);
		if (lintSection == null)
			return {
				exclude: [],
				forbidNullSafetyDowngrade: false,
				allowNullSafetyDowngrade: [],
				forbidWarningsAsErrorsOptOut: false,
				allowWarningsAsErrorsOptOut: [],
				forbidScopeSourceRootsFalse: false,
				allowScopeSourceRootsFalse: []
			};
		return {
			exclude: NoCompatLint.readOptionalStringArray(lintSection, "exclude", policyPath) ?? [],
			forbidNullSafetyDowngrade: NoCompatLint.readOptionalBool(lintSection, "forbidNullSafetyDowngrade",
				policyPath) ?? false,
			allowNullSafetyDowngrade: NoCompatLint.readOptionalStringArray(lintSection, "allowNullSafetyDowngrade",
				policyPath) ?? [],
			forbidWarningsAsErrorsOptOut: NoCompatLint.readOptionalBool(lintSection, "forbidWarningsAsErrorsOptOut",
				policyPath) ?? false,
			allowWarningsAsErrorsOptOut: NoCompatLint.readOptionalStringArray(lintSection,
				"allowWarningsAsErrorsOptOut", policyPath) ?? [],
			forbidScopeSourceRootsFalse: NoCompatLint.readOptionalBool(lintSection, "forbidScopeSourceRootsFalse",
				policyPath) ?? false,
			allowScopeSourceRootsFalse: NoCompatLint.readOptionalStringArray(lintSection, "allowScopeSourceRootsFalse",
				policyPath) ?? []
		};
	}

	static function checkManifest(manifest:String, root:String, config:{
		exclude:Array<String>,
		forbidNullSafetyDowngrade:Bool,
		allowNullSafetyDowngrade:Array<String>,
		forbidWarningsAsErrorsOptOut:Bool,
		allowWarningsAsErrorsOptOut:Array<String>,
		forbidScopeSourceRootsFalse:Bool,
		allowScopeSourceRootsFalse:Array<String>
	}, findings:Array<{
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

	static function keyLine(content:String, key:String):Int {
		var lines = content.split("\n");
		for (index in 0...lines.length) {
			var trimmed = StringTools.trim(lines[index]);
			if (StringTools.startsWith(trimmed, key + " ") || StringTools.startsWith(trimmed, key + "=")
				|| StringTools.startsWith(trimmed, '"$key"'))
				return index + 1;
		}
		return 1;
	}
}
