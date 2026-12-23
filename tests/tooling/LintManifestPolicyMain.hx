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

		checkUniformity(Path.join([base, "uniform"]));

		removeTree(base);
		Sys.println("PASS: haxeon lint --only manifest-policy enforces downgrade/opt-out policies cleanly");
	}

	/** `requireRootPackage`, `forbidCrossPackageSourceRoots` and `forbidRedundantDefaults`, each alone and with its allowlist. */
	static function checkUniformity(base:String):Void {
		function workspace(lint:String):String {
			write(base, "test.workspace.toml", [
				'version = 1',
				'[defaults]',
				'nullSafety = "strict"',
				'warningsAsErrors = true',
				'target = "host"',
				'[defaults.lint]',
				'enable = ["no-dynamic", "no-untyped"]',
				'[lint]',
				lint,
				'[[projects]]',
				'path = "good/haxeon.toml"',
				''
			].join("\n"));
			return Path.join([base, "test.workspace.toml"]);
		}
		function expect(lint:String, expected:Array<String>):Void {
			var found = ManifestPolicyLint.check(workspace(lint)),
				full =
					[for (line in expected) Path.normalize(Path.join([FileSystem.fullPath(base), line.split(":")[0]]))
					+ line.substr(line.indexOf(":"))];
			if (found.join("\n") != full.join("\n"))
				throw 'manifest-policy with $lint: expected\n${full.join("\n")}\ngot\n${found.join("\n")}';
		}
		write(base, "good/haxeon.toml",
			'version = 1\nrootPackage = "good"\nsourceRoots = ["src", "src/../gen", "."]\n\n[package]\nname = "good"\n');
		write(base, "unrooted/haxeon.toml", 'version = 1\n\n[package]\nname = "unrooted"\n');
		// A program, and a manifest without [package], need no rootPackage.
		write(base, "program/haxeon.toml", 'version = 1\nentry = "Main"\n\n[package]\nname = "program"\n');
		write(base, "plain/haxeon.toml", 'version = 1\n');
		write(base, "reaching/haxeon.toml", [
			'version = 1',
			'rootPackage = "reaching"',
			'sourceRoots = [',
			'	"src",',
			'	"../good/src",',
			"	\"${workspace}/shared\",",
			"	\"${workspace}/reaching/own\",",
			'	"../reaching-too",',
			']',
			'[package]',
			'name = "reaching"',
			''
		].join("\n"));
		write(base, "repeating/haxeon.toml", [
			'version = 1',
			'rootPackage = "repeating"',
			'nullSafety = "strict"',
			'warningsAsErrors = true',
			'target = "host"',
			'[package]',
			'name = "repeating"',
			'[lint]',
			'enable = ["no-untyped", "no-dynamic"]',
			''
		].join("\n"));
		write(base, "differing/haxeon.toml", [
			'version = 1',
			'rootPackage = "differing"',
			'nullSafety = "warn"',
			'warningsAsErrors = false',
			'target = "wasm32"',
			'[package]',
			'name = "differing"',
			'[lint]',
			'enable = ["no-dynamic"]',
			''
		].join("\n"));
		// Its own workspace gives it no defaults, so what it sets repeats nothing.
		write(base, "nested/inner.workspace.toml", 'version = 1\n[[projects]]\npath = "haxeon.toml"\n');
		write(base, "nested/haxeon.toml",
			'version = 1\nrootPackage = "nested"\nwarningsAsErrors = true\n[package]\nname = "nested"\n');

		expect("", []);
		expect("requireRootPackage = true", ["unrooted/haxeon.toml:3: library manifest declares no rootPackage"]);
		expect('requireRootPackage = true\nallowMissingRootPackage = ["unrooted"]', []);
		function outside(line:Int, root:String):String
			return 'reaching/haxeon.toml:$line: manifest takes sourceRoots entry "$root" from outside its own directory; depend on the package that owns it';
		expect("forbidCrossPackageSourceRoots = true",
			[outside(5, "../good/src"), outside(6, "${workspace}/shared"), outside(8, "../reaching-too")]);
		expect('forbidCrossPackageSourceRoots = true\nallowCrossPackageSourceRoots = ["reaching/haxeon.toml"]', []);
		function repeated(line:Int, setting:String, section:String):String
			return 'repeating/haxeon.toml:$line: manifest repeats the workspace default $setting; omit it to inherit [$section]';
		expect("forbidRedundantDefaults = true", [
			repeated(3, 'nullSafety = "strict"', "defaults"),
			repeated(4, "warningsAsErrors = true", "defaults"),
			repeated(5, 'target = "host"', "defaults"),
			repeated(9, '[lint] enable = ["no-untyped", "no-dynamic"]', "defaults.lint")
		]);
		expect('forbidRedundantDefaults = true\nallowRedundantDefaults = ["repeating"]', []);
		var error = "";
		try
			ManifestPolicyLint.check(workspace('requireRootPackage = "yes"'))
		catch (caught:haxe.Exception)
			error = caught.message;
		if (error.indexOf('"requireRootPackage" must be a boolean') < 0)
			throw 'Expected a flag that is no boolean to be refused, got "$error"';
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
