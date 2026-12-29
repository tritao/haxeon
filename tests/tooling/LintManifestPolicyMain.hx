import haxe.io.Path;
import lint.LayeringLint;
import lint.LintCommand;
import lint.ManifestPolicyLint;
import lint.NoCompatLint;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only manifest-policy --workspace FILE` flags explicit manifest downgrades/opt-outs
 * (the policies of `[lint.deny]`, or their older camelCase keys) while leaving clean manifests that omit defaults untouched,
 * respecting `[lint].exclude` and package/path allowlists.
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
			'version = 1\nsourceRoots = ["src"]\nnullSafety = "off"\n\n[package]\nname = "bad_ns"\n');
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
			'nullSafety = "off"',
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

		// All three downgrade/opt-out policies with allowlists and exclude, by the older keys and by the tables.
		var legacy = [
			'forbidNullSafetyDowngrade = true',
			'allowNullSafetyDowngrade = ["app", "legacy"]',
			'forbidWarningsAsErrorsOptOut = true',
			'allowWarningsAsErrorsOptOut = ["app"]',
			'forbidScopeSourceRootsFalse = true',
			'allowScopeSourceRootsFalse = ["app"]'
		],
			tables = [
				'[lint.deny]',
				'null-safety-downgrade = true',
				'warnings-as-errors-opt-out = true',
				'unscoped-source-roots = true',
				'[lint.allow]',
				'null-safety-downgrade = ["app", "legacy"]',
				'warnings-as-errors-opt-out = ["app/haxeon.toml"]',
				'unscoped-source-roots = ["app"]'
			];
		for (policies in [legacy, tables]) {
			write(base, "test.workspace.toml", [
				'version = 1',
				'',
				'[defaults]',
				'warningsAsErrors = true',
				'',
				'[lint]',
				'exclude = ["ignored"]'
			].concat(policies).concat([
				'',
				'[[projects]]',
				'path = "clean/haxeon.toml"',
				'name = "clean"',
				''
			]).join("\n"));
			var findings = ManifestPolicyLint.check(wsPath), joined = findings.join("\n");
			if (findings.length != 4)
				throw 'Expected 4 manifest-policy findings, got ${findings.length}:\n$joined';
			for (expected in [
				"app_tools/haxeon.toml:3: manifest explicitly opts out of warningsAsErrors",
				"bad_ns/haxeon.toml:3: manifest explicitly downgrades nullSafety to \"off\"",
				"bad_scope/haxeon.toml:3: manifest explicitly disables scopeSourceRoots",
				"bad_werr/haxeon.toml:3: manifest explicitly opts out of warningsAsErrors"
			])
				if (!joined.contains(expected))
					throw 'Expected finding containing "$expected", got:\n$joined';
		}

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
		checkOverlappingAndRedundantDirs(Path.join([base, "roots-and-dirs"]));
		checkKebabCasePackageNames(Path.join([base, "kebab-names"]));
		checkTables(Path.join([base, "tables"]));
		checkOlderKeys(Path.join([base, "older"]));

		removeTree(base);
		Sys.println("PASS: haxeon lint --only manifest-policy enforces downgrade/opt-out policies cleanly");
	}

	/** `overlapping-source-roots` and `redundant-package-dirs`: positive, negative, allowlist, and `[lint] exclude`. */
	static function checkOverlappingAndRedundantDirs(base:String):Void {
		function workspace(lint:String):String {
			write(base, "test.workspace.toml", [
				'version = 1',
				'[lint]',
				'exclude = ["ignored"]',
				lint,
				'[[projects]]',
				'path = "clean/haxeon.toml"',
				''
			].join("\n"));
			return Path.join([base, "test.workspace.toml"]);
		}
		function expect(lint:String, expected:Array<String>):Void {
			var found = ManifestPolicyLint.check(workspace(lint)),
				full =
					[for (line in expected) Path.normalize(Path.join([FileSystem.fullPath(base), line.split(":")[0]]))
					+ line.removePrefix(line.split(":")[0])];
			if (found.join("\n") != full.join("\n"))
				throw 'manifest-policy roots/dirs with $lint: expected\n${full.join("\n")}\ngot\n${found.join("\n")}';
		}

		// Clean library with scoped rootPackage and flat files directly in src/.
		write(base, "clean/haxeon.toml",
			'version = 1\nrootPackage = "clean.pkg"\nsourceRoots = ["src"]\n[package]\nname = "clean"\n');
		write(base, "clean/src/Clean.hx", "package clean.pkg;\nclass Clean {}\n");

		// Identical overlap: parent library reaches into nested library's src/.
		write(base, "parent/haxeon.toml",
			'version = 1\nsourceRoots = ["src", "sub/src"]\nrootPackage = "parent"\n[package]\nname = "parent"\n');
		write(base, "parent/sub/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "parent.sub"\n[package]\nname = "parent.sub"\n');

		// Ancestor/descendant overlap: broad root "." contains nested library's "src".
		write(base, "broad/haxeon.toml",
			'version = 1\nsourceRoots = ["."]\nrootPackage = "broad"\n[package]\nname = "broad"\n');
		write(base, "broad/child/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "broad.child"\n[package]\nname = "broad.child"\n');

		// Program sharing a library's root must NOT trigger overlapping-source-roots.
		write(base, "prog/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["../clean/src"]\n[package]\nname = "prog"\n');

		// Excluded directory overlap must NOT trigger.
		write(base, "ignored/a/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "ignored-a"\n');
		write(base, "ignored/b/haxeon.toml",
			'version = 1\nsourceRoots = ["../a/src"]\n[package]\nname = "ignored-b"\n');

		// Redundant package dir: library with rootPackage = "foo.bar" and .hx file inside src/foo/bar/.
		write(base, "nested_rp/haxeon.toml",
			'version = 1\nrootPackage = "foo.bar"\nsourceRoots = ["src"]\n[package]\nname = "nested-rp"\n');
		write(base, "nested_rp/src/foo/bar/Widget.hx", "package foo.bar;\nclass Widget {}\n");

		// Redundant package dir with implicit default sourceRoots = ["src"].
		write(base, "implicit_rp/haxeon.toml",
			'version = 1\nrootPackage = "imp"\n[package]\nname = "implicit-rp"\n');
		write(base, "implicit_rp/src/imp/sub/Item.hx", "package imp.sub;\nclass Item {}\n");

		// Non-violations for redundant-package-dirs:
		// 1) unscopedSourceRoots exempts that root.
		write(base, "unscoped_root/haxeon.toml",
			'version = 1\nrootPackage = "unsc"\nsourceRoots = ["src"]\nunscopedSourceRoots = ["src"]\n[package]\nname = "unscoped-root"\n');
		write(base, "unscoped_root/src/unsc/Ok.hx", "package unsc;\nclass Ok {}\n");
		// 2) scopeSourceRoots = false exempts the manifest.
		write(base, "scope_false/haxeon.toml",
			'version = 1\nrootPackage = "sf"\nscopeSourceRoots = false\nsourceRoots = ["src"]\n[package]\nname = "scope-false"\n');
		write(base, "scope_false/src/sf/Ok.hx", "package sf;\nclass Ok {}\n");
		// 3) Empty directory (no .hx files) does not trigger.
		write(base, "empty_dir/haxeon.toml",
			'version = 1\nrootPackage = "emp"\nsourceRoots = ["src"]\n[package]\nname = "empty-dir"\n');
		write(base, "empty_dir/src/emp/README.txt", "no hx here\n");
		// 4) Program manifest does not trigger redundant-package-dirs.
		write(base, "prog_rp/haxeon.toml",
			'version = 1\nentry = "prp.Main"\nrootPackage = "prp"\nsourceRoots = ["src"]\n[package]\nname = "prog-rp"\n');
		write(base, "prog_rp/src/prp/Main.hx", "package prp;\nfunction main() {}\n");
		// 5) Excluded directory does not trigger redundant-package-dirs.
		write(base, "ignored/rp/haxeon.toml",
			'version = 1\nrootPackage = "ign"\nsourceRoots = ["src"]\n[package]\nname = "ignored-rp"\n');
		write(base, "ignored/rp/src/ign/Skip.hx", "package ign;\nclass Skip {}\n");

		// Off by default.
		expect("", []);

		// overlapping-source-roots positive + allowlist (by package name and relative path) + disable.
		var overlapFindings = [
			'broad/haxeon.toml:2: sourceRoots entry "." (broad) overlaps with package "broad.child" (broad/child/haxeon.toml, sourceRoot "broad/child/src")',
			'parent/haxeon.toml:2: sourceRoots entry "sub/src" (parent/sub/src) overlaps with package "parent.sub" (parent/sub/haxeon.toml, sourceRoot "parent/sub/src")'
		];
		expect('[lint.deny]\noverlapping-source-roots = true', overlapFindings);
		expect('[lint.deny]\noverlapping-source-roots = false', []);
		expect('[lint.deny]\noverlapping-source-roots = true\n[lint.allow]\noverlapping-source-roots = ["parent"]',
			[overlapFindings[0]]);
		expect('[lint.deny]\noverlapping-source-roots = true\n[lint.allow]\noverlapping-source-roots = ["parent", "broad/child/haxeon.toml"]',
			[]);

		// redundant-package-dirs positive + allowlist + disable.
		var redundantDirFindings = [
			'implicit_rp/haxeon.toml:2: sourceRoot "src" is already scoped to rootPackage = "imp", so nesting "imp/" inside "src/" is redundant',
			'nested_rp/haxeon.toml:3: sourceRoot "src" is already scoped to rootPackage = "foo.bar", so nesting "foo/bar/" inside "src/" is redundant'
		];
		expect('[lint.deny]\nredundant-package-dirs = true', redundantDirFindings);
		expect('[lint.deny]\nredundant-package-dirs = false', []);
		expect('[lint.deny]\nredundant-package-dirs = true\n[lint.allow]\nredundant-package-dirs = ["nested-rp"]',
			[redundantDirFindings[0]]);
		expect('[lint.deny]\nredundant-package-dirs = true\n[lint.allow]\nredundant-package-dirs = ["nested-rp", "implicit_rp/"]',
			[]);
	}

	/** `kebab-case-package-names`: valid/invalid names, allowlist exemption, and `[lint] exclude`. */
	static function checkKebabCasePackageNames(base:String):Void {
		function workspace(lint:String):String {
			write(base, "test.workspace.toml", [
				'version = 1',
				'[lint]',
				'exclude = ["ignored"]',
				lint,
				'[[projects]]',
				'path = "valid_app/haxeon.toml"',
				''
			].join("\n"));
			return Path.join([base, "test.workspace.toml"]);
		}
		function expect(lint:String, expected:Array<String>):Void {
			var found = ManifestPolicyLint.check(workspace(lint)),
				full =
					[for (line in expected) Path.normalize(Path.join([FileSystem.fullPath(base), line.split(":")[0]]))
					+ line.removePrefix(line.split(":")[0])];
			if (found.join("\n") != full.join("\n"))
				throw 'manifest-policy kebab-case-package-names with $lint: expected\n${full.join("\n")}\ngot\n${found.join("\n")}';
		}

		// Valid kebab-case package names (and a manifest without [package] name).
		write(base, "valid_app/haxeon.toml", 'version = 1\nentry = "Main"\n\n[package]\nname = "app"\n');
		write(base, "valid_ui/haxeon.toml", 'version = 1\n\n[package]\nname = "haxeon-ui"\n');
		write(base, "valid_cad/haxeon.toml", 'version = 1\n\n[package]\nname = "cad2d-v2"\n');
		write(base, "no_pkg/haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n');
		write(base, "no_name/haxeon.toml", 'version = 1\n\n[package]\nversion = "0.1.0"\n');

		// Invalid package names.
		write(base, "bad_dot/haxeon.toml", 'version = 1\n\n[package]\nname = "cadkit.ui"\n');
		write(base, "bad_underscore/haxeon.toml", 'version = 1\n\n[package]\nversion = "0.1.0"\nname = "my_pkg"\n');
		write(base, "bad_upper/haxeon.toml", 'version = 1\nentry = "Main"\n\n[package]\nname = "MyPkg"\n');
		write(base, "hyphens/leading/haxeon.toml", 'version = 1\n\n[package]\nname = "-bad"\n');
		write(base, "hyphens/trailing/haxeon.toml", 'version = 1\n\n[package]\nname = "bad-"\n');
		write(base, "hyphens/double/haxeon.toml", 'version = 1\n\n[package]\nname = "a--b"\n');

		// Excluded directory with invalid package name must NOT trigger.
		write(base, "ignored/haxeon.toml", 'version = 1\n\n[package]\nname = "bad_ignored"\n');

		// Off by default and when explicitly false.
		expect("", []);
		expect('[lint.deny]\nkebab-case-package-names = false', []);

		function bad(rel:String, line:Int, name:String):String
			return '$rel:$line: package name "$name" must be kebab-case ([a-z][a-z0-9-]*, no dots, underscores, or consecutive hyphens)';

		var allFindings = [
			bad("bad_dot/haxeon.toml", 4, "cadkit.ui"),
			bad("bad_underscore/haxeon.toml", 5, "my_pkg"),
			bad("bad_upper/haxeon.toml", 5, "MyPkg"),
			bad("hyphens/double/haxeon.toml", 4, "a--b"),
			bad("hyphens/leading/haxeon.toml", 4, "-bad"),
			bad("hyphens/trailing/haxeon.toml", 4, "bad-")
		];
		expect('[lint.deny]\nkebab-case-package-names = true', allFindings);

		// Allowlist exemptions by package name, relative manifest path, and relative directory prefix.
		expect('[lint.deny]\nkebab-case-package-names = true\n[lint.allow]\nkebab-case-package-names = ["cadkit.ui", "my_pkg", "bad_upper/haxeon.toml", "hyphens/"]',
			[]);
		expect('[lint.deny]\nkebab-case-package-names = true\n[lint.allow]\nkebab-case-package-names = ["cadkit.ui", "hyphens"]',
			[allFindings[1], allFindings[2]]);
	}

	/** `missing-root-package`, `cross-package-source-roots` and `redundant-defaults`, each alone and with its allowlist. */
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
					+ line.removePrefix(line.split(":")[0])];
			if (found.join("\n") != full.join("\n"))
				throw 'manifest-policy with $lint: expected\n${full.join("\n")}\ngot\n${found.join("\n")}';
		}
		// The first line is left empty where a `version` would repeat its default.
		write(base, "good/haxeon.toml",
			'\nrootPackage = "good"\nsourceRoots = ["src", "src/../gen", "."]\n\n[package]\nname = "good"\n');
		write(base, "unrooted/haxeon.toml", '\n\n[package]\nname = "unrooted"\n');
		// A program, and a manifest without [package], need no rootPackage.
		write(base, "program/haxeon.toml", '\nentry = "Main"\n\n[package]\nname = "program"\n');
		write(base, "plain/haxeon.toml", '\n');
		write(base, "reaching/haxeon.toml", [
			'',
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
			'',
			'rootPackage = "differing"',
			'nullSafety = "off"',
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
			'\nrootPackage = "nested"\nwarningsAsErrors = true\n[package]\nname = "nested"\n');

		expect("", []);
		// By its table keys, and by its older ones.
		function expectPolicy(policy:String, denied:String, allowed:String, exception:String,
				findings:Array<String>):Void {
			expect('$denied = true', findings);
			expect('$denied = true\n$allowed = ["$exception"]', []);
			expect('[lint.deny]\n$policy = true', findings);
			expect('[lint.deny]\n$policy = true\n[lint.allow]\n$policy = ["$exception"]', []);
			expect('[lint.deny]\n$policy = false', []);
		}
		expectPolicy("missing-root-package", "requireRootPackage", "allowMissingRootPackage", "unrooted",
			["unrooted/haxeon.toml:3: library manifest declares no rootPackage"]);
		function outside(line:Int, root:String):String
			return 'reaching/haxeon.toml:$line: manifest takes sourceRoots entry "$root" from outside its own directory; depend on the package that owns it';
		expectPolicy("cross-package-source-roots", "forbidCrossPackageSourceRoots", "allowCrossPackageSourceRoots",
			"reaching/haxeon.toml",
			[outside(5, "../good/src"), outside(6, "${workspace}/shared"), outside(8, "../reaching-too")]);
		function repeated(line:Int, setting:String, section:String):String
			return 'repeating/haxeon.toml:$line: manifest repeats the workspace default $setting; omit it to inherit [$section]';
		expectPolicy("redundant-defaults", "forbidRedundantDefaults", "allowRedundantDefaults", "repeating", [
			"repeating/haxeon.toml:1: manifest repeats the default version = 1; omit it",
			repeated(3, 'nullSafety = "strict"', "defaults"),
			repeated(4, "warningsAsErrors = true", "defaults"),
			repeated(5, 'target = "host"', "defaults"),
			repeated(9, '[lint] enable = ["no-untyped", "no-dynamic"]', "defaults.lint")
		]);
		var error = "";
		try
			ManifestPolicyLint.check(workspace('requireRootPackage = "yes"'))
		catch (caught:haxe.Exception)
			error = caught.message;
		if (!error.contains('"requireRootPackage" must be a boolean'))
			throw 'Expected a flag that is no boolean to be refused, got "$error"';
	}

	/** `lint-disable`, a downgrade from `strict-threaded`, and what `[lint.deny]` and `[lint.allow]` refuse. */
	static function checkTables(base:String):Void {
		var path = Path.join([base, "test.workspace.toml"]);
		function check(lint:String):Array<String> {
			write(base, "test.workspace.toml",
				'version = 1\n[defaults]\nnullSafety = "strict-threaded"\n$lint\n[[projects]]\npath = "clean/haxeon.toml"\n');
			return ManifestPolicyLint.check(path);
		}
		function expect(lint:String, expected:Array<String>):Void {
			var found = check(lint),
				full = [for (line in expected) Path.normalize(Path.join([FileSystem.fullPath(base), line]))];
			if (found.join("\n") != full.join("\n"))
				throw 'manifest-policy with $lint: expected\n${full.join("\n")}\ngot\n${found.join("\n")}';
		}
		function refuse(lint:String, messages:Array<String>):Void {
			var error = "";
			try
				check(lint)
			catch (caught:haxe.Exception)
				error = caught.message;
			for (message in messages)
				if (!error.contains(message))
					throw 'manifest-policy with $lint: expected an error saying "$message", got "$error"';
		}
		write(base, "clean/haxeon.toml",
			'version = 1\n[package]\nname = "clean"\n[lint]\nenable = ["no-untyped"]\ndisable = ["no-dynamic"]\n');
		write(base, "direct/haxeon.toml",
			'version = 1\n[package]\nname = "direct-pkg"\n[lint]\ndisable = [\n\t"no-dynamic",\n\t"no-untyped",\n]\n');
		write(base, "group/haxeon.toml",
			'version = 1\nnullSafety = "strict"\n[package]\nname = "group"\n[lint]\ndisable = ["style"]\n');

		var direct = 'direct/haxeon.toml:7: manifest disables lint "no-untyped", which the workspace forbids',
			group =
				'group/haxeon.toml:6: manifest disables lint "style" (which holds redundant-new), which the workspace forbids',
			deny = '[lint.deny]\nlint-disable = ["no-untyped", "redundant-new"]\n';
		expect(deny, [direct, group]);
		expect(deny + '[lint.allow]\nlint-disable = ["direct-pkg"]', [group]);
		expect(deny + '[lint.allow]\nlint-disable = ["direct/haxeon.toml", "group/"]', []);
		expect('[lint.deny]\nlint-disable = []', []);
		var downgrade = 'group/haxeon.toml:2: manifest explicitly downgrades nullSafety to "strict"';
		expect('[lint.deny]\nnull-safety-downgrade = true', [downgrade]);
		expect('[lint.deny]\nnull-safety-downgrade = false', []);
		// One policy by its older key and another by the tables is no conflict.
		expect('[lint]\nforbidNullSafetyDowngrade = true\n$deny', [direct, downgrade, group]);

		var known =
			"(known: compat, lint-disable, split-packages, null-safety-downgrade, warnings-as-errors-opt-out, unscoped-source-roots, "
			+ "missing-root-package, cross-package-source-roots, overlapping-source-roots, redundant-package-dirs, kebab-case-package-names, redundant-defaults)";
		refuse('[lint.deny]\nunscopedSourceRoots = true', [
			'[lint.deny] has unknown policy "unscopedSourceRoots"',
			known
		]);
		refuse('[lint.allow]\nlayering = ["a"]', ['[lint.allow] has unknown policy "layering"', known]);
		refuse('[lint]\ndeny = true', ['"lint.deny" must be an object']);
		for (policy in [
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
		])
			refuse('[lint.deny]\n$policy = "yes"', ['[lint.deny] "$policy" must be a boolean']);
		for (policy in ["compat", "lint-disable"]) {
			refuse('[lint.deny]\n$policy = true', ['[lint.deny] "$policy" must be an array of strings']);
			refuse('[lint.deny]\n$policy = [""]', ['[lint.deny] "$policy" must contain only non-empty strings']);
		}
		refuse('[lint.deny]\nlint-disable = ["no-such-rule"]', ['names unknown lint rule or group "no-such-rule"']);
		for (policy in [
			"compat",
			"split-packages",
			"null-safety-downgrade",
			"warnings-as-errors-opt-out",
			"unscoped-source-roots",
			"lint-disable",
			"missing-root-package",
			"cross-package-source-roots",
			"overlapping-source-roots",
			"redundant-package-dirs",
			"kebab-case-package-names",
			"redundant-defaults"
		])
			refuse('[lint.allow]\n$policy = true', ['[lint.allow] "$policy" must be an array of strings']);

		// The older key and the table conflict whichever half of the policy each gives.
		for (conflict in [
			{key: "forbidCompat", value: '["haxe"]', policy: "compat", denied: '["haxe"]'},
			{key: "allowSplitPackages", value: "[]", policy: "split-packages", denied: "true"},
			{key: "forbidNullSafetyDowngrade", value: "true", policy: "null-safety-downgrade", denied: "true"},
			{key: "allowNullSafetyDowngrade", value: "[]", policy: "null-safety-downgrade", denied: "true"},
			{key: "forbidWarningsAsErrorsOptOut", value: "true", policy: "warnings-as-errors-opt-out", denied: "true"},
			{key: "allowWarningsAsErrorsOptOut", value: "[]", policy: "warnings-as-errors-opt-out", denied: "true"},
			{key: "forbidScopeSourceRootsFalse", value: "true", policy: "unscoped-source-roots", denied: "true"},
			{key: "allowScopeSourceRootsFalse", value: "[]", policy: "unscoped-source-roots", denied: "true"},
			{key: "requireRootPackage", value: "true", policy: "missing-root-package", denied: "true"},
			{key: "allowMissingRootPackage", value: "[]", policy: "missing-root-package", denied: "true"},
			{key: "forbidCrossPackageSourceRoots", value: "true", policy: "cross-package-source-roots", denied: "true"},
			{key: "allowCrossPackageSourceRoots", value: "[]", policy: "cross-package-source-roots", denied: "true"},
			{key: "forbidRedundantDefaults", value: "true", policy: "redundant-defaults", denied: "true"},
			{key: "allowRedundantDefaults", value: "[]", policy: "redundant-defaults", denied: "true"}
		]) {
			var older = '[lint]\n${conflict.key} = ${conflict.value}\n';
			refuse('$older[lint.deny]\n${conflict.policy} = ${conflict.denied}',
				['sets the policy "${conflict.policy}" both in [lint.deny] and by the older key "${conflict.key}"']);
			refuse('$older[lint.allow]\n${conflict.policy} = ["clean"]',
				['sets the policy "${conflict.policy}" both in [lint.allow] and by the older key "${conflict.key}"']);
		}
	}

	/**
	 * Each older camelCase key of `[lint]` alone, in a workspace that breaks every policy: a key that denies reports its own
	 * policy's violation and no other, from the workspace file and from the one `--layering` names, and its allowlist takes
	 * that violation out. A key that is parsed and then dropped fails here.
	 */
	static function checkOlderKeys(base:String):Void {
		function manifest(name:String, setting:String, rooted:Bool = true):Void
			write(base, '$name/haxeon.toml',
				'\n$setting\n${rooted ? 'rootPackage = "$name"\n' : ""}[package]\nname = "$name"\n');
		manifest("downgrade", 'nullSafety = "off"');
		manifest("optout", "warningsAsErrors = false");
		manifest("unscoped", "scopeSourceRoots = false");
		manifest("unrooted", "", false);
		manifest("outside", 'sourceRoots = ["../shared"]');
		manifest("repeating", 'target = "host"');
		manifest("profiled", 'compat = ["old"]');
		manifest("first", "");
		manifest("second", "");
		for (library in ["first", "second"])
			write(base, '$library/src/twice/In$library.hx', 'package twice;\n\nclass In$library {}\n');
		var workspace = Path.join([base, "test.workspace.toml"]), policy = Path.join([base, "policy.toml"]);
		function configure(inWorkspace:String, inPolicy:String):Void {
			write(base, "test.workspace.toml",
				'version = 1\n[defaults]\ntarget = "host"\n$inWorkspace\n[[projects]]\npath = "first/haxeon.toml"\n[[projects]]\npath = "second/haxeon.toml"\n');
			write(base, "policy.toml", inPolicy);
		}
		function expect(rule:String, check:(String, Null<String>) -> Array<String>, lint:String,
				expected:Null<String>):Void {
			for (separate in [false, true]) {
				configure(separate ? "" : '[lint]\n$lint', separate ? '[lint]\n$lint' : "");
				var found = check(workspace, separate ? policy : null),
					arguments = ["--only", rule, "--workspace",
						workspace].concat(separate ? ["--layering", policy] : []),
					status = LintCommand.run(arguments);
				if (found.length != (expected == null ? 0 : 1) || expected != null && !found[0].contains(expected)
					|| status != found.length)
					throw '$rule with $lint (${separate ? "policy" : "workspace"} file): expected ${expected ?? "nothing"}, got status $status and\n${found.join("\n")}';
			}
		}
		for (key in [
			{
				deny: "forbidNullSafetyDowngrade",
				allow: "allowNullSafetyDowngrade",
				name: "downgrade",
				finding: 'downgrade/haxeon.toml:2: manifest explicitly downgrades nullSafety to "off"'
			},
			{
				deny: "forbidWarningsAsErrorsOptOut",
				allow: "allowWarningsAsErrorsOptOut",
				name: "optout",
				finding: "optout/haxeon.toml:2: manifest explicitly opts out of warningsAsErrors"
			},
			{
				deny: "forbidScopeSourceRootsFalse",
				allow: "allowScopeSourceRootsFalse",
				name: "unscoped",
				finding: "unscoped/haxeon.toml:2: manifest explicitly disables scopeSourceRoots"
			},
			{
				deny: "requireRootPackage",
				allow: "allowMissingRootPackage",
				name: "unrooted",
				finding: "unrooted/haxeon.toml:3: library manifest declares no rootPackage"
			},
			{
				deny: "forbidCrossPackageSourceRoots",
				allow: "allowCrossPackageSourceRoots",
				name: "outside",
				finding: 'outside/haxeon.toml:2: manifest takes sourceRoots entry "../shared"'
			},
			{
				deny: "forbidRedundantDefaults",
				allow: "allowRedundantDefaults",
				name: "repeating",
				finding: 'repeating/haxeon.toml:2: manifest repeats the workspace default target = "host"'
			}
		]) {
			expect("manifest-policy", ManifestPolicyLint.check, '${key.deny} = true', key.finding);
			expect("manifest-policy", ManifestPolicyLint.check, '${key.deny} = false', null);
			expect("manifest-policy", ManifestPolicyLint.check, '${key.deny} = true\n${key.allow} = ["first"]',
				key.finding);
			expect("manifest-policy", ManifestPolicyLint.check, '${key.deny} = true\n${key.allow} = ["${key.name}"]',
				null);
		}
		// "old" is not what `no-compat` forbids without the key, and a split package is reported without one.
		expect("no-compat", NoCompatLint.check, 'forbidCompat = ["old"]',
			'profiled/haxeon.toml:2: manifest declares forbidden compat profile "old"');
		expect("no-compat", NoCompatLint.check, 'forbidCompat = ["haxe"]', null);
		var split = "package twice is split across first";
		function checkSplit(workspacePath:String, policyPath:Null<String>):Array<String>
			return LayeringLint.checkSplitPackagesOnly(workspacePath, policyPath);
		expect("split-packages", checkSplit, 'allowSplitPackages = ["other"]', split);
		expect("split-packages", checkSplit, 'allowSplitPackages = ["twice"]', null);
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
