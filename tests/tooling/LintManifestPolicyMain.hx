import cli.lint.LintCommand;
import cli.lint.ManifestPolicyLint;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only manifest-policy --workspace FILE` flags explicit manifest downgrades/opt-outs
 * (`forbidNullSafetyDowngrade`, `forbidWarningsAsErrorsOptOut`, `forbidScopeSourceRootsFalse`) while leaving clean
 * manifests that omit defaults untouched, respecting `[lint].exclude` and package/path allowlists.
 */
class LintManifestPolicyMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-manifest-policy-" + Std.random(0x7fffffff)]);
		var wsPath = Path.join([base, "test.workspace.toml"]);

		// Clean package omitting defaults passes all three policies.
		write(base, "clean/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		// Violating manifests.
		write(base, "bad_ns/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nnullSafety = "warn"\n\n[package]\nname = "bad_ns"\n');
		write(base, "bad_werr/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nwarningsAsErrors = false\n\n[package]\nname = "bad_werr"\n');
		write(base, "bad_scope/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "bad_scope"\n');
		// Explicit strict / true settings pass.
		write(base, "explicit_ok/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'nullSafety = "strict"',
			'warningsAsErrors = true',
			'scopeSourceRoots = true',
			'',
			'[package]',
			'name = "explicit_ok"',
			''
		].join("\n"));
		// Allowed by package name ("app") — must NOT allow "app_tools".
		write(base, "app/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'nullSafety = "off"',
			'warningsAsErrors = false',
			'scopeSourceRoots = false',
			'',
			'[package]',
			'name = "app"',
			''
		].join("\n"));
		write(base, "app_tools/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'warningsAsErrors = false',
			'',
			'[package]',
			'name = "app_tools"',
			''
		].join("\n"));
		// Allowed by relative path prefix ("legacy/").
		write(base, "legacy/sub/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'nullSafety = "warn"',
			'',
			'[package]',
			'name = "legacy-sub"',
			''
		].join("\n"));
		// Excluded directory.
		write(base, "ignored/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'nullSafety = "off"',
			'warningsAsErrors = false',
			'scopeSourceRoots = false',
			'',
			'[package]',
			'name = "ignored"',
			''
		].join("\n"));

		// Default (no policies enabled): zero findings.
		write(base, "test.workspace.toml", [
			'version = 1',
			'',
			'[defaults]',
			'warningsAsErrors = true',
			'',
			'[[projects]]',
			'path = "clean/haxeon.toml"',
			'name = "clean"',
			''
		].join("\n"));
		var offFindings = ManifestPolicyLint.check(wsPath);
		if (offFindings.length != 0)
			throw 'Expected 0 findings when policies are unset, got:\n${offFindings.join("\n")}';

		// Enable all three downgrade/opt-out policies with allowlists and exclude.
		write(base, "test.workspace.toml", [
			'version = 1',
			'',
			'[defaults]',
			'warningsAsErrors = true',
			'',
			'[lint]',
			'exclude = ["ignored"]',
			'forbidNullSafetyDowngrade = true',
			'allowNullSafetyDowngrade = ["app", "legacy"]',
			'forbidWarningsAsErrorsOptOut = true',
			'allowWarningsAsErrorsOptOut = ["app"]',
			'forbidScopeSourceRootsFalse = true',
			'allowScopeSourceRootsFalse = ["app"]',
			'',
			'[[projects]]',
			'path = "clean/haxeon.toml"',
			'name = "clean"',
			''
		].join("\n"));

		var findings = ManifestPolicyLint.check(wsPath);
		if (findings.length != 4)
			throw 'Expected 4 manifest-policy findings, got ${findings.length}:\n${findings.join("\n")}';
		var joined = findings.join("\n");
		for (expected in [
			"app_tools/haxeon.toml:3: manifest explicitly opts out of warningsAsErrors",
			"bad_ns/haxeon.toml:3: manifest explicitly downgrades nullSafety to \"warn\"",
			"bad_scope/haxeon.toml:3: manifest explicitly disables scopeSourceRoots",
			"bad_werr/haxeon.toml:3: manifest explicitly opts out of warningsAsErrors"
		])
			if (joined.indexOf(expected) < 0)
				throw 'Expected finding containing "$expected", got:\n$joined';

		// CLI invocation returns 1 on violations and accepts combined workspace rules.
		var status = LintCommand.run(["--only", "manifest-policy,no-compat", "--workspace", wsPath]);
		if (status != 1)
			throw 'Expected status 1 from --only manifest-policy,no-compat, got $status';

		// Separate --layering policy file that disables all policies returns 0.
		var permissive = Path.join([base, "permissive.toml"]);
		File.saveContent(permissive, '[lint]\nforbidNullSafetyDowngrade = false\n');
		var cleanStatus = LintCommand.run(["--only", "manifest-policy", "--workspace", wsPath, "--layering",
			permissive]);
		if (cleanStatus != 0)
			throw 'Expected status 0 with permissive --layering policy, got $cleanStatus';

		removeTree(base);
		Sys.println("PASS: haxeon lint --only manifest-policy enforces downgrade/opt-out policies cleanly");
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else {
			FileSystem.deleteFile(path);
		}
	}
}
