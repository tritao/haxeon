package lint;

import build.WorkspaceManifest;
import build.WorkspaceManifest.WorkspaceLintPolicy;
import haxe.Json;
import compiler.core.TomlDocument;
import sys.io.File;
import workspace.WorkspaceFiles;

/**
 * Rule `no-compat` of `haxeon lint --only no-compat --workspace FILE [--layering FILE]`: checks all discovered
 * `haxeon*.toml` and `haxeon*.json` manifests in a workspace and reports any that declare a forbidden `compat` profile.
 *
 * Configuration in `*.workspace.toml` (or JSON):
 *
 *   [lint]
 *   exclude = ["exosuit", "haxeon", "third_party", "vendor"]
 *
 *   [lint.deny]
 *   compat = ["haxe"]
 *
 *   [lint.allow]
 *   compat = ["legacy-pkg"]
 *
 * When `[lint.deny]` has no `compat`, `["haxe"]` is forbidden by default. Set `compat = []` there to explicitly allow
 * all profiles, or name the manifests that may declare one in `[lint.allow]`. Hidden directories (starting with `.`),
 * `build`, `out`, `vendor`, `third_party`, and the workspace's `buildDir` are skipped by default in addition to
 * `[lint].exclude`.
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
			policy = WorkspaceLintPolicy.select(workspacePath, policyPath),
			denied = policy.denied("compat") ?? DEFAULT_FORBID_COMPAT,
			allowed = policy.allowed("compat");
		if (denied.length == 0)
			return [];
		var sortedManifests = new WorkspaceFiles(workspace, policy.list("exclude")).manifests();
		var findings:Array<{path:String, line:Int, message:String}> = [];
		for (manifest in sortedManifests)
			checkManifest(manifest, workspace.root, denied, allowed, findings);
		findings.sort((left, right) -> {
			if (left.path != right.path)
				return Reflect.compare(left.path, right.path);
			return left.line != right.line ? left.line - right.line : Reflect.compare(left.message, right.message);
		});
		return [for (finding in findings) '${finding.path}:${finding.line}: ${finding.message}'];
	}

	static function checkManifest(manifest:String, root:String, denied:Array<String>, allowed:Array<String>,
			findings:Array<{path:String, line:Int, message:String}>):Void {
		var content:String;
		try {
			content = File.getContent(manifest);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		var doc:Dynamic = try {
			StringTools.endsWith(manifest, ".toml") ? TomlDocument.parse(content) : Json.parse(content);
		} catch (error:haxe.Exception) {
			findings.push({path: manifest, line: 1, message: 'unreadable manifest: $error'});
			return;
		}
		if (doc == null || !Reflect.isObject(doc))
			return;
		var compat:Dynamic = Reflect.field(doc, "compat");
		if (compat == null || !Std.isOfType(compat, Array)
			|| ManifestPolicyLint.matchesAllowlist(allowed, ManifestPolicyLint.extractPackageName(doc), manifest, root))
			return;
		var entries:Array<Dynamic> = cast compat,
			line = compatLine(content);
		for (entry in entries) {
			if (entry is String) {
				var profile:String = cast entry;
				if (denied.indexOf(profile) >= 0)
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
