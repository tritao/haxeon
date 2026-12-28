import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only layering` checks a workspace's units against the `layering` policy of its workspace file. The fixture is a
 * clean workspace, three layered libraries (low, mid, high), an application-only library and an application, and each case
 * changes it to break one check, or the policy itself.
 */
class LayeringMain {
	static final POLICY = '"layering":{"layers":[["low","app"],["mid"],["high*"]],"applicationOnly":["umbrella"]}';
	static final TOML_POLICY =
		'[layering]\nlayers = [\n  ["low", "app"],\n  ["mid"],\n  ["high*"],\n]\napplicationOnly = ["umbrella"]\n';

	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-layering-" + Std.random(0x7fffffff)]);
		expect(base, "clean", _ -> {}, []);
		expect(base, "a dependency on a higher layer", root -> {
			library(root, "mid", ["low", "high"]);
		}, ["mid/haxeon.toml:6: mid (layer 2) depends on high (layer 3), a higher layer"]);
		expect(base, "an import that reaches a higher layer through an unconstrained unit", root -> {
			library(root, "bridge", ["high"]);
			library(root, "low", ["bridge"]);
			source(root, "low", "low/Low.hx", "package low;\n\n#if never\nimport high.High;\n#end\n\nclass Low {}\n");
		}, [
			"low/src/low/Low.hx:4: low (layer 1) imports high.High from high (layer 3), a higher layer",
			"low/src/low/Low.hx:4: low imports high.High from high, which it does not declare as a dependency"
		]);
		expect(base, "an import of a dependency's dependency", root -> {
			source(root, "high", "high/High.hx", "package high;\n\nimport mid.Mid;\nimport low.*;\n\nclass High {}\n");
		}, ["high/src/high/High.hx:4: high imports low.* from low, which it does not declare as a dependency"]);
		expect(base, "a full name in code", root -> {
			library(root, "bridge", ["high"]);
			library(root, "low", ["bridge"]);
			source(root, "low", "low/Low.hx",
				"package low;\n\nclass Low {\n\tstatic var text = \"high.High\";\n\t// high.High\n"
				+ "\tstatic function make(value:Dynamic):Any\n\t\treturn [new high.High(), value.high.High];\n}\n");
		}, [
			"low/src/low/Low.hx:7: low (layer 1) names high.High from high (layer 3), a higher layer",
			"low/src/low/Low.hx:7: low names high.High from high, which it does not declare as a dependency"
		]);
		expect(base, "a package two libraries define", root -> {
			source(root, "high", "low/Extra.hx", "package low;\n\nclass Extra {}\n");
		},
			["low/src/low/Low.hx:1: package low is split across high (${root}/high/haxeon.toml), low (${root}/low/haxeon.toml)"]);
		expect(base, "access to a unit outside the closure", root -> {
			source(root, "low", "low/Low.hx",
				"package low;\n\n@:access(mid.Mid, low.Sibling)\n@:allow(high.High) class Low {}\n");
		}, [
			"low/src/low/Low.hx:3: @:access(mid.Mid) in low names mid, which low does not depend on",
			"low/src/low/Low.hx:4: @:allow(high.High) in low names high, which low does not depend on"
		]);
		expect(base, "a library on an application-only unit", root -> {
			library(root, "high", ["mid", "umbrella"]);
		},
			["high/haxeon.toml:6: library high depends on umbrella, which only applications may depend on: declare the units it uses"]);
		expectError(base, "a stale policy name", '"layering":{"layers":[["low"],["ghost"]]}',
			'"ghost" matches no unit');
		expectError(base, "a unit in two layers", '"layering":{"layers":[["low"],["lo*"]]}',
			"is in layer 1 and layer 2");
		// Verify TOML workspace and TOML policy files work identically.
		expectToml(base, "clean-toml", _ -> {}, []);
		expectToml(base, "higher-layer-toml", root -> {
			library(root, "mid", ["low", "high"]);
		}, ["mid/haxeon.toml:6: mid (layer 2) depends on high (layer 3), a higher layer"]);
		checkPathEntries(base);
		checkForbidRules(base);
		checkForbidTransitiveRules(base);
		checkUnusedDependenciesRule(base);
		checkUndeclaredDependenciesRule(base);
		checkSplitPackagesRule(base);
		checkNoCompatRule(base);
		checkCombinedWorkspaceCli(base);
		FileTree.remove(base);
		Sys.println("PASS: lint layering, forbid, forbid-transitive, unused-dependencies, undeclared-dependencies, split-packages, and no-compat report each check cleanly");
	}

	/** Layer entries by path, over `core/a`, `core/deep/b` and `edge/c`, where `a` depends on `c` and `c` on `b`. */
	static function checkPathEntries(base:String):Void {
		function unit(root:String, directory:String, name:String, dependencies:Array<String>):Void
			write(root, '$directory/haxeon.toml',
				'version = 1\n[package]\nname = "$name"\n[dependencies]\n${dependencies.join("\n")}\n');
		function findings(name:String, policy:String):Array<String> {
			var root = Path.join([base, "paths-" + name]), workspace = Path.join([root, "workspace.json"]);
			unit(root, "core/a", "a", ['c = { path = "../../edge/c" }']);
			unit(root, "core/deep/b", "b", []);
			unit(root, "edge/c", "c", ['b = { path = "../../core/deep/b" }']);
			write(root, "workspace.json",
				'{"version":1,"projects":[{"path":"core/a/haxeon.toml"}],"layering":{$policy}}');
			return [
				for (line in cli.lint.LayeringLint.check(workspace, workspace))
					line.substr(line.indexOf("haxeon.toml:") + "haxeon.toml:0: ".length)
			];
		}
		function expect(name:String, policy:String, expected:Array<String>):Void {
			var found = findings(name, policy);
			if (found.join("\n") != expected.join("\n"))
				throw 'layering by path, $name: expected\n${expected.join("\n")}\nfound\n${found.join("\n")}';
		}
		function expectFailure(name:String, policy:String, message:String):Void {
			var error = "";
			try
				findings(name, policy)
			catch (caught:compiler.core.InternalError)
				error = caught.message;
			if (error.indexOf(message) < 0)
				throw 'layering by path, $name: expected an error saying "$message", got "$error"';
		}
		var upwards = "a (layer 1) depends on c (layer 2), a higher layer",
			downwards = "c (layer 1) depends on b (layer 2), a higher layer";
		// `*` is one directory, so `core/*` leaves `core/deep/b` unconstrained; `**` and a plain directory hold all below.
		expect("star", '"layers":[["edge/*"],["core/*"]]', []);
		expect("star-upwards", '"layers":[["core/*"],["edge/*"]]', [upwards]);
		expect("double-star", '"layers":[["edge/*"],["core/**"]]', [downwards]);
		expect("directory", '"layers":[["edge/"],["core/"]]', [downwards]);
		expect("manifest", '"layers":[["core/a/haxeon.toml"],["edge/c/haxeon.toml"]]', [upwards]);
		// The more specific entry wins, whichever layer comes first.
		expect("specific-first", '"layers":[["core/deep/*","edge/*"],["core/**"]]', []);
		expect("specific-last", '"layers":[["core/**"],["core/deep/*","edge/*"]]', [upwards]);
		// A name wins over any path, the exact directory too, as does a name with a trailing `*`.
		expect("name", '"layers":[["core/**","edge/c"],["b"]]', [downwards]);
		expect("name-over-exact", '"layers":[["b","edge/c"],["core/deep/b"]]', []);
		expect("name-pattern", '"layers":[["core/**","edge/c"],["b*"]]', [downwards]);
		expect("application-only", '"layers":[["a"]],"applicationOnly":["edge/*"]',
			["library a depends on c, which only applications may depend on: declare the units it uses"]);
		expectFailure("stale", '"layers":[["core/**"],["ghost/*"]]', '"ghost/*" matches no unit');
		expectFailure("tie", '"layers":[["edge/c*"],["edge/*c"],["edge/c*"]]', "is in layer 1 and layer 3");
		// Two that tie for a unit are no error when a third, in any layer, says more of it.
		expect("settled-tie", '"layers":[["core/*/b"],["core/*/b"],["core/deep/b","edge/c"]]', []);
	}

	static function checkForbidRules(base:String):Void {
		function unit(root:String, dir:String, name:String, deps:Array<String>, ?entry:String,
				?rootPackage:String):Void {
			var entryLine = entry == null ? "" : 'entry = "$entry"\n';
			var rpLine = rootPackage == null ? "" : 'rootPackage = "$rootPackage"\n';
			write(root, '$dir/haxeon.toml',
				'version = 1\n$entryLine${rpLine}[package]\nname = "$name"\n[dependencies]\n${deps.join("\n")}\n');
		}
		function makeWorkspace(name:String, policyToml:String, withBadDep:Bool, withScopedImport:Bool = false):String {
			var root = Path.join([base, "forbid-" + name]);
			unit(root, "core/math", "math", []);
			source(root, "core/math", "math/Math.hx", "package math;\nclass Math {}\n");
			unit(root, "aec/bimkit", "bimkit", [], null, withScopedImport ? "bimkit" : null);
			source(root, "aec/bimkit", withScopedImport ? "Bim.hx" : "bimkit/Bim.hx",
				"package bimkit;\nclass Bim {}\n");
			unit(root, "robotics/humankit-sim", "humankit-sim", []);
			source(root, "robotics/humankit-sim", "humankit/Human.hx", "package humankit;\nclass Human {}\n");
			unit(root, "machines/arm/ctrl", "arm-ctrl", []);
			source(root, "machines/arm/ctrl", "arm/Ctrl.hx", "package arm;\nclass Ctrl {}\n");
			unit(root, "core/engine", "engine",
				withBadDep
				? [
					'bimkit = { path = "../../aec/bimkit" }',
					'arm-ctrl = { path = "../../machines/arm/ctrl" }'
				]
				: ['math = { path = "../math" }']);
			source(root, "core/engine", "engine/Engine.hx", "package engine;\nclass Engine {}\n");
			unit(root, "app", "app",
				withBadDep
				? [
					'engine = { path = "../core/engine" }',
					'humankit-sim = { path = "../robotics/humankit-sim" }'
				]
				: ['engine = { path = "../core/engine" }'],
				"app.Main");
			source(root, "app", "app/Main.hx",
				withScopedImport
				? "package app;\nimport bimkit.Bim;\nfunction main() {}\n"
				: "package app;\nimport engine.Engine;\nfunction main() {}\n");
			write(root, "demo.workspace.toml",
				'version = 1\n\n$policyToml\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
			return Path.join([root, "demo.workspace.toml"]);
		}

		var forbidPolicy =
			'[layering.forbid]\n'
			+ 'app = ["bimkit", "framingkit", "humankit*", "robotkit*"]\n'
			+ '"core/*" = ["aec/*", "manufacturing/*", "robotics/*", "sim/*", "machines/**"]\n';

		// Clean pass with standalone [layering.forbid] (no layers) and unmatched preemptive target globs.
		var cleanWs = makeWorkspace("clean", forbidPolicy, false);
		var cleanFound = cli.lint.LayeringLint.check(cleanWs, cleanWs);
		if (cleanFound.length != 0)
			throw 'forbid clean: expected none, got ${cleanFound.join("\n")}';

		// Violations on both application (name glob) and library (path glob + **).
		var badWs = makeWorkspace("bad", forbidPolicy, true);
		var badFound = cli.lint.LayeringLint.check(badWs, badWs);
		var expectedFragments = [
			'app depends on humankit-sim, forbidden by [layering.forbid] "app" -> "humankit*"',
			'engine depends on arm-ctrl, forbidden by [layering.forbid] "core/*" -> "machines/**"',
			'engine depends on bimkit, forbidden by [layering.forbid] "core/*" -> "aec/*"'
		];
		if (badFound.length != expectedFragments.length)
			throw 'forbid bad: expected ${expectedFragments.length} findings, got:\n${badFound.join("\n")}';
		for (fragment in expectedFragments)
			if (!Lambda.exists(badFound, line -> line.indexOf(fragment) >= 0))
				throw 'forbid bad: missing "$fragment" in:\n${badFound.join("\n")}';

		// Transitive import into a rootPackage-scoped forbidden dependency from an application unit.
		var importWs = makeWorkspace("scoped-import", forbidPolicy, true, true);
		var importFound = cli.lint.LayeringLint.check(importWs, importWs);
		if (!Lambda.exists(importFound,
			line -> line.indexOf('app imports bimkit.Bim from bimkit, forbidden by [layering.forbid] "app" -> "bimkit"')
			>= 0))
			throw 'forbid scoped import: expected app import violation, got:\n${importFound.join("\n")}';

		// Invalid non-trailing wildcard in [layering.forbid] is rejected.
		var badPatternWs = makeWorkspace("bad-pattern", '[layering.forbid]\napp = ["human*kit"]\n', false);
		var patternErr = "";
		try
			cli.lint.LayeringLint.check(badPatternWs, badPatternWs)
		catch (e:compiler.core.InternalError)
			patternErr = e.message;
		if (patternErr.indexOf('may hold "*" only at its end') < 0)
			throw 'forbid bad pattern: expected wildcard error, got "$patternErr"';

		// Invalid [layering.forbid] shape is rejected by WorkspaceManifest.load.
		var badShapeWs = makeWorkspace("bad-shape", '[layering.forbid]\napp = "bimkit"\n', false);
		var shapeErr = "";
		try
			build.WorkspaceManifest.load(badShapeWs)
		catch (e:compiler.core.InternalError)
			shapeErr = e.message;
		if (shapeErr.indexOf("[layering.forbid]") < 0)
			throw 'forbid bad shape: expected schema error, got "$shapeErr"';
	}

	static function checkForbidTransitiveRules(base:String):Void {
		function unit(root:String, dir:String, name:String, deps:Array<String>, ?entry:String):Void {
			var entryLine = entry == null ? "" : 'entry = "$entry"\n';
			write(root, '$dir/haxeon.toml',
				'version = 1\n$entryLine[package]\nname = "$name"\n[dependencies]\n${deps.join("\n")}\n');
		}
		var root = Path.join([base, "forbid-transitive"]);
		// Graph: app (program) -> ui -> mid -> forbidden-leaf, plus app -> bridge -> forbidden-leaf (3-hop vs 4-hop),
		// and core/engine (library) -> mid -> forbidden-leaf.
		unit(root, "leaf/bad", "forbidden-leaf", []);
		source(root, "leaf/bad", "bad/Bad.hx", "package bad;\nclass Bad {}\n");
		unit(root, "core/mid", "mid", ['forbidden-leaf = { path = "../../leaf/bad" }']);
		source(root, "core/mid", "mid/Mid.hx", "package mid;\nclass Mid {}\n");
		unit(root, "core/engine", "engine", ['mid = { path = "../mid" }']);
		source(root, "core/engine", "engine/Engine.hx", "package engine;\nclass Engine {}\n");
		unit(root, "ui", "ui", ['engine = { path = "../core/engine" }']);
		source(root, "ui", "ui/Ui.hx", "package ui;\nclass Ui {}\n");
		unit(root, "app", "app", ['ui = { path = "../ui" }', 'mid = { path = "../core/mid" }'], "app.Main");
		source(root, "app", "app/Main.hx", "package app;\nfunction main() {}\n");

		// Clean pass with standalone [layering.forbid-transitive] and unmatched preemptive globs.
		write(root, "clean.workspace.toml",
			'version = 1\n\n[layering.forbid-transitive]\napp = ["ghost*"]\n"core/*" = ["nonexistent/**"]\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var cleanWs = Path.join([root, "clean.workspace.toml"]);
		var cleanFound = cli.lint.LayeringLint.check(cleanWs, cleanWs);
		if (cleanFound.length != 0)
			throw 'forbid-transitive clean: expected none, got:\n${cleanFound.join("\n")}';

		// Catches shortest transitive chain for both program (`app`: 2-hop via `mid`, NOT 4-hop via `ui`) and library
		// (`engine`: 2-hop via `mid`), and direct dep (`mid` -> `forbidden-leaf`) when matched.
		write(root, "bad.workspace.toml",
			'version = 1\n\n[layering.forbid-transitive]\napp = ["forbidden-*"]\n"core/*" = ["leaf/**"]\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var badWs = Path.join([root, "bad.workspace.toml"]);
		var badFound = cli.lint.LayeringLint.check(badWs, badWs);
		var expectedFragments = [
			'app/haxeon.toml:7: app transitively depends on forbidden-leaf (via app -> mid -> forbidden-leaf), forbidden by [layering.forbid-transitive] "app" -> "forbidden-*"',
			'core/engine/haxeon.toml:5: engine transitively depends on forbidden-leaf (via engine -> mid -> forbidden-leaf), forbidden by [layering.forbid-transitive] "core/*" -> "leaf/**"',
			'core/mid/haxeon.toml:5: mid transitively depends on forbidden-leaf (via mid -> forbidden-leaf), forbidden by [layering.forbid-transitive] "core/*" -> "leaf/**"'
		];
		if (badFound.length != expectedFragments.length)
			throw 'forbid-transitive bad: expected ${expectedFragments.length} findings, got:\n${badFound.join("\n")}';
		for (fragment in expectedFragments)
			if (!Lambda.exists(badFound, line -> line.indexOf(fragment) >= 0))
				throw 'forbid-transitive bad: missing "$fragment" in:\n${badFound.join("\n")}';

		// Invalid non-trailing wildcard is rejected.
		write(root, "bad-pattern.workspace.toml",
			'version = 1\n\n[layering.forbid-transitive]\napp = ["for*bid"]\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var patErr = "";
		try
			cli.lint.LayeringLint.check(Path.join([root, "bad-pattern.workspace.toml"]),
				Path.join([root, "bad-pattern.workspace.toml"]))
		catch (e:compiler.core.InternalError)
			patErr = e.message;
		if (patErr.indexOf('may hold "*" only at its end') < 0)
			throw 'forbid-transitive bad pattern: expected wildcard error, got "$patErr"';

		// Invalid schema is rejected by WorkspaceManifest.load.
		write(root, "bad-shape.workspace.toml",
			'version = 1\n\n[layering.forbid-transitive]\napp = "forbidden-leaf"\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var shapeErr = "";
		try
			build.WorkspaceManifest.load(Path.join([root, "bad-shape.workspace.toml"]))
		catch (e:compiler.core.InternalError)
			shapeErr = e.message;
		if (shapeErr.indexOf("[layering.forbid-transitive]") < 0)
			throw 'forbid-transitive bad shape: expected schema error, got "$shapeErr"';
	}

	static function checkUnusedDependenciesRule(base:String):Void {
		var root = Path.join([base, "unused-deps"]);
		// Used via import.
		library(root, "used-import", []);
		source(root, "used-import", "used/Imp.hx", "package used;\nclass Imp {}\n");
		// Used via qualified name in code.
		library(root, "used-qual", []);
		source(root, "used-qual", "qual/Qual.hx", "package qual;\nclass Qual {}\n");
		// Used via rootPackage prefix (files directly under src/).
		write(root, "used-rp/haxeon.toml",
			'version = 1\nrootPackage = "my.scoped"\n[package]\nname = "used-rp"\n');
		source(root, "used-rp", "Scoped.hx", "package my.scoped;\nclass Scoped {}\n");
		// Used via @:access grant.
		library(root, "used-grant", []);
		source(root, "used-grant", "grant/Grant.hx", "package grant;\nclass Grant {}\n");
		// Pure native/FFI-only dependency with 0 .hx source files (must be skipped).
		write(root, "native-only/haxeon.toml", 'version = 1\n[package]\nname = "native-only"\n');
		write(root, "native-only/native/stub.c", "int stub(void) { return 0; }\n");
		// Unused Haxe dependency (must be flagged).
		library(root, "unused-lib", []);
		source(root, "unused-lib", "unused/Dead.hx", "package unused;\nclass Dead {}\n");
		// Unused dependency allowlisted in manifest `[lint] allowUnusedDependencies`.
		library(root, "allowed-local", []);
		source(root, "allowed-local", "alocal/Local.hx", "package alocal;\nclass Local {}\n");
		// Unused dependency allowlisted in workspace `[lint.allowUnusedDependencies]`.
		library(root, "allowed-ws", []);
		source(root, "allowed-ws", "aws/Ws.hx", "package aws;\nclass Ws {}\n");
		// Umbrella unit with 0 .hx files (must be skipped even though it depends on unused-lib).
		library(root, "umbrella-empty", ["unused-lib"]);

		write(root, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\n\n[package]\nname = "app"\n\n'
			+ '[dependencies]\n'
			+ 'used-import = { path = "../used-import" }\n'
			+ 'used-qual = { path = "../used-qual" }\n'
			+ 'used-rp = { path = "../used-rp" }\n'
			+ 'used-grant = { path = "../used-grant" }\n'
			+ 'native-only = { path = "../native-only" }\n'
			+ 'unused-lib = { path = "../unused-lib" }\n'
			+ 'allowed-local = { path = "../allowed-local" }\n'
			+ 'allowed-ws = { path = "../allowed-ws" }\n'
			+ 'umbrella-empty = { path = "../umbrella-empty" }\n\n'
			+ '[lint]\nallowUnusedDependencies = ["allowed-local"]\n');
		source(root, "app", "app/Main.hx",
			'package app;\nimport used.Imp;\nimport my.scoped.Scoped;\n@:access(grant.Grant)\n'
			+ 'function main() { final _ = new qual.Qual(); }\n');

		write(root, "demo.workspace.toml",
			'version = 1\n\n[lint.allowUnusedDependencies]\napp = ["allowed-ws"]\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var ws = Path.join([root, "demo.workspace.toml"]);
		var found = cli.lint.LayeringLint.checkUnusedDependenciesOnly(ws);
		if (found.length != 1 || found[0].indexOf('app declares dependency "unused-lib"') < 0)
			throw 'unused-dependencies: expected only unused-lib finding, got:\n${found.join("\n")}';

		// CLI wiring returns 1 on violation, rejects --fix and path filters.
		if (cli.lint.LintCommand.run(["--only", "unused-dependencies", "--workspace", ws]) != 1)
			throw "expected --only unused-dependencies to exit 1 when unused-lib is present";
		var fixRejected = false;
		try {
			cli.lint.LintCommand.run(["--fix", "--only", "unused-dependencies", "--workspace", ws]);
		} catch (e:compiler.core.InternalError) {
			fixRejected = e.message.indexOf("has no fix") >= 0;
		}
		if (!fixRejected)
			throw "expected --fix --only unused-dependencies to fail with 'has no fix'";
		var pathRejected = false;
		try {
			cli.lint.LintCommand.run(["--only", "unused-dependencies", "--workspace", ws, root]);
		} catch (_:compiler.core.UsageError) {
			pathRejected = true;
		}
		if (!pathRejected)
			throw "expected --only unused-dependencies with path filter to throw UsageError";

		// Clean workspace after allowlisting unused-lib via workspace glob exits 0.
		write(root, "clean.workspace.toml",
			'version = 1\n\n[lint.allowUnusedDependencies]\napp = ["allowed-ws"]\n"app/" = ["unused-lib"]\n\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var cleanWs = Path.join([root, "clean.workspace.toml"]);
		if (cli.lint.LintCommand.run(["--only", "unused-dependencies", "--workspace", cleanWs]) != 0)
			throw "expected --only unused-dependencies to exit 0 after allowlisting";

		// Dependencies inside [lint] exclude directories (`./sub` and `vendor`) are not reported for their own unused
		// deps, while non-excluded units (including ones in a nested `sub/` dir) and dependencies pointing INTO excluded
		// dirs are still checked.
		var exRoot = Path.join([base, "unused-deps-exclude"]);
		library(exRoot, "leaf-unused", []);
		source(exRoot, "leaf-unused", "leaf/Leaf.hx", "package leaf;\nclass Leaf {}\n");
		write(exRoot, "sub/pkg/haxeon.toml",
			'version = 1\n[package]\nname = "sub-pkg"\n[dependencies]\nleaf-unused = { path = "../../leaf-unused" }\n');
		source(exRoot, "sub/pkg", "subpkg/SubPkg.hx", "package subpkg;\nclass SubPkg {}\n");
		write(exRoot, "vendor/dep/haxeon.toml",
			'version = 1\n[package]\nname = "vendor-dep"\n[dependencies]\nleaf-unused = { path = "../../leaf-unused" }\n');
		source(exRoot, "vendor/dep", "vendordep/VendorDep.hx", "package vendordep;\nclass VendorDep {}\n");
		write(exRoot, "nested/sub/haxeon.toml",
			'version = 1\n[package]\nname = "nested-sub"\n[dependencies]\nleaf-unused = { path = "../../leaf-unused" }\n');
		source(exRoot, "nested/sub", "nestedsub/NestedSub.hx", "package nestedsub;\nclass NestedSub {}\n");
		write(exRoot, "consumer/haxeon.toml",
			'version = 1\nentry = "consumer.Main"\n[package]\nname = "consumer"\n[dependencies]\n'
			+ 'sub-pkg = { path = "../sub/pkg" }\n'
			+ 'vendor-dep = { path = "../vendor/dep" }\n'
			+ 'nested-sub = { path = "../nested/sub" }\n');
		source(exRoot, "consumer", "consumer/Main.hx",
			"package consumer;\nimport subpkg.SubPkg;\nimport nestedsub.NestedSub;\nfunction main() {}\n");
		write(exRoot, "ex.workspace.toml",
			'version = 1\n[lint]\nexclude = ["./sub", "vendor"]\n'
			+ '[[projects]]\npath = "consumer/haxeon.toml"\nname = "consumer"\n');
		var exWs = Path.join([exRoot, "ex.workspace.toml"]);
		var exFound = cli.lint.LayeringLint.checkUnusedDependenciesOnly(exWs);
		if (exFound.length != 2
			|| exFound[0].indexOf('consumer declares dependency "vendor-dep"') < 0
			|| exFound[1].indexOf('nested-sub declares dependency "leaf-unused"') < 0)
			throw 'unused-dependencies exclude: expected consumer->vendor-dep and nested-sub->leaf-unused, got:\n${exFound.join("\n")}';
	}

	static function checkUndeclaredDependenciesRule(base:String):Void {
		var root = Path.join([base, "undeclared-deps"]);
		// Transitive leaf with rootPackage (files directly under src/, like haxeon-editor).
		write(root, "trans-rp/haxeon.toml",
			'version = 1\nrootPackage = "trans.editor"\n[package]\nname = "trans-rp"\n');
		source(root, "trans-rp", "ViewportLook.hx", "package trans.editor;\nclass ViewportLook {}\n");
		// Transitive leaf referenced via import and using.
		library(root, "trans-lib", []);
		source(root, "trans-lib", "tlib/Tool.hx", "package tlib;\nclass Tool {}\n");
		source(root, "trans-lib", "tlib/Ext.hx", "package tlib;\nclass Ext {}\n");
		// Transitive leaf allowlisted locally in manifest `[lint] allowUndeclaredDependencies`.
		library(root, "trans-allow-local", []);
		source(root, "trans-allow-local", "talocal/Local.hx", "package talocal;\nclass Local {}\n");
		// Transitive leaf allowlisted at workspace level `[lint.allowUndeclaredDependencies]`.
		library(root, "trans-allow-ws", []);
		source(root, "trans-allow-ws", "taws/Ws.hx", "package taws;\nclass Ws {}\n");
		// Direct dependency that re-exports all transitive leaves.
		library(root, "mid-ui", ["trans-rp", "trans-lib", "trans-allow-local", "trans-allow-ws"]);
		source(root, "mid-ui", "midui/Button.hx", "package midui;\nclass Button {}\n");
		// Excluded unit with its own undeclared transitive usage (must be skipped).
		write(root, "vendor/ext/haxeon.toml",
			'version = 1\n[package]\nname = "vendor-ext"\n[dependencies]\nmid-ui = { path = "../../mid-ui" }\n');
		source(root, "vendor/ext", "vext/ExtUser.hx", "package vext;\nimport tlib.Tool;\nclass ExtUser {}\n");

		// Checked library: declares mid-ui and vendor-ext directly, uses stdlib + own module + direct dep (all OK),
		// plus transitive refs to trans-rp (qualified), trans-lib (import + using + wildcard), and allowlisted ones.
		write(root, "app-core/haxeon.toml",
			'version = 1\nrootPackage = "app.core"\n[package]\nname = "app-core"\n[dependencies]\n'
			+ 'mid-ui = { path = "../mid-ui" }\n'
			+ 'vendor-ext = { path = "../vendor/ext" }\n'
			+ '[lint]\nallowUndeclaredDependencies = ["trans-allow-local"]\n');
		source(root, "app-core", "Own.hx", "package app.core;\nclass Own {}\n");
		source(root, "app-core", "Settings.hx", [
			'package app.core;',
			'import haxe.io.Path;',
			'import app.core.Own;',
			'import midui.Button;',
			'import talocal.Local;',
			'import taws.Ws;',
			'import tlib.Tool;',
			'using tlib.Ext;',
			'import tlib.*;',
			'class Settings {',
			'  public static final look = trans.editor.ViewportLook;',
			'}',
			''
		].join("\n"));

		write(root, "demo.workspace.toml",
			'version = 1\n\n[lint]\nexclude = ["vendor"]\n\n'
			+ '[lint.allowUndeclaredDependencies]\n"app-core" = ["trans-allow-ws"]\n\n'
			+ '[[projects]]\npath = "app-core/haxeon.toml"\nname = "app-core"\n');
		var ws = Path.join([root, "demo.workspace.toml"]);
		var found = cli.lint.LayeringLint.checkUndeclaredDependenciesOnly(ws);
		var expectedFragments = [
			'app-core/src/Settings.hx:7: app-core references tlib.Tool from trans-lib, which is not declared in [dependencies] (only reached transitively)',
			'app-core/src/Settings.hx:8: app-core references tlib.Ext from trans-lib, which is not declared in [dependencies] (only reached transitively)',
			'app-core/src/Settings.hx:9: app-core references tlib.* from trans-lib, which is not declared in [dependencies] (only reached transitively)',
			'app-core/src/Settings.hx:11: app-core references trans.editor.ViewportLook from trans-rp, which is not declared in [dependencies] (only reached transitively)'
		];
		if (found.length != expectedFragments.length)
			throw 'undeclared-dependencies: expected ${expectedFragments.length} findings, got:\n${found.join("\n")}';
		for (fragment in expectedFragments)
			if (!Lambda.exists(found, line -> line.indexOf(fragment) >= 0))
				throw 'undeclared-dependencies: missing "$fragment" in:\n${found.join("\n")}';

		// CLI wiring returns 1 on violations, rejects --fix and path filters.
		if (cli.lint.LintCommand.run(["--only", "undeclared-dependencies", "--workspace", ws]) != 1)
			throw "expected --only undeclared-dependencies to exit 1 when transitive refs exist";
		var fixRejected = false;
		try {
			cli.lint.LintCommand.run(["--fix", "--only", "undeclared-dependencies", "--workspace", ws]);
		} catch (e:compiler.core.InternalError) {
			fixRejected = e.message.indexOf("has no fix") >= 0;
		}
		if (!fixRejected)
			throw "expected --fix --only undeclared-dependencies to fail with 'has no fix'";
		var pathRejected = false;
		try {
			cli.lint.LintCommand.run(["--only", "undeclared-dependencies", "--workspace", ws, root]);
		} catch (_:compiler.core.UsageError) {
			pathRejected = true;
		}
		if (!pathRejected)
			throw "expected --only undeclared-dependencies with path filter to throw UsageError";

		// Clean workspace after allowlisting via workspace wildcard pattern exits 0.
		write(root, "clean.workspace.toml",
			'version = 1\n\n[lint]\nexclude = ["vendor"]\n\n'
			+ '[lint.allowUndeclaredDependencies]\n"app-*" = ["trans-*"]\n\n'
			+ '[[projects]]\npath = "app-core/haxeon.toml"\nname = "app-core"\n');
		var cleanWs = Path.join([root, "clean.workspace.toml"]);
		if (cli.lint.LintCommand.run(["--only", "undeclared-dependencies", "--workspace", cleanWs]) != 0)
			throw "expected --only undeclared-dependencies to exit 0 after allowlisting";
	}
	static function checkSplitPackagesRule(base:String):Void {
		// Standalone split-packages works without any [layering] section at all.
		var cleanRoot = fixture(base, "split-only-clean", POLICY);
		write(cleanRoot, "bare.workspace.toml", 'version = 1\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var bareWs = Path.join([cleanRoot, "bare.workspace.toml"]);
		var foundClean = cli.lint.LayeringLint.checkSplitPackagesOnly(bareWs);
		if (foundClean.length != 0)
			throw 'split-packages clean: expected none, got ${foundClean.join("\n")}';

		// Detects split package across two libraries (both directory-based and declared package header).
		source(cleanRoot, "high", "low/Extra.hx", "package low;\n\nclass Extra {}\n");
		var foundSplit = cli.lint.LayeringLint.checkSplitPackagesOnly(bareWs);
		if (foundSplit.length != 1 || foundSplit[0].indexOf("package low is split across") < 0)
			throw 'split-packages violation: unexpected findings: ${foundSplit.join("\n")}';

		// Detects split package declared via explicit `package` header even in a flat root.
		var headerRoot = fixture(base, "split-header", POLICY);
		write(headerRoot, "bare.workspace.toml", 'version = 1\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		source(headerRoot, "high", "FlatExtra.hx", "/* comment */\npackage low;\n\nclass FlatExtra {}\n");
		var headerFindings =
			cli.lint.LayeringLint.checkSplitPackagesOnly(Path.join([headerRoot, "bare.workspace.toml"]));
		if (headerFindings.length != 1 || headerFindings[0].indexOf("package low is split across") < 0)
			throw 'split-packages header violation: unexpected findings: ${headerFindings.join("\n")}';

		// Respects optional allowSplitPackages allowlist in [lint] and [layering].
		write(cleanRoot, "allowed.workspace.toml",
			'version = 1\n[lint]\nallowSplitPackages = ["low"]\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var foundAllowed =
			cli.lint.LayeringLint.checkSplitPackagesOnly(Path.join([cleanRoot, "allowed.workspace.toml"]));
		if (foundAllowed.length != 0)
			throw 'split-packages allowlist [lint]: expected none, got ${foundAllowed.join("\n")}';

		write(cleanRoot, "allowed-layering.workspace.toml",
			'version = 1\n$TOML_POLICY'
			+ 'allowSplitPackages = ["low"]\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var allowedLayeringWs = Path.join([cleanRoot, "allowed-layering.workspace.toml"]);
		var foundAllowedLayering = cli.lint.LayeringLint.check(allowedLayeringWs, allowedLayeringWs);
		if (foundAllowedLayering.length != 0)
			throw 'split-packages allowlist [layering]: expected none, got ${foundAllowedLayering.join("\n")}';

		// `[lint.deny]` and `[lint.allow]`, for `split-packages` alone and within `layering`.
		function policy(tables:String, splits:Int):Void {
			write(cleanRoot, "tables.workspace.toml",
				'version = 1\n$TOML_POLICY$tables\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
			var path = Path.join([cleanRoot, "tables.workspace.toml"]);
			for (found in [
				cli.lint.LayeringLint.checkSplitPackagesOnly(path),
				cli.lint.LayeringLint.check(path, path)
			])
				if (found.length != splits)
					throw 'split-packages with $tables: expected $splits findings, got ${found.join("\n")}';
		}
		policy("", 1);
		policy("[lint]\nallowSplitPackages = []", 1);
		policy("[lint.deny]\nsplit-packages = true", 1);
		policy("[lint.deny]\nsplit-packages = false", 0);
		// By Haxe package, by unit name, and by the unit's manifest; any other unit changes nothing.
		for (entry in ["low", "high", "high/haxeon.toml", "high/"])
			policy('[lint.deny]\nsplit-packages = true\n[lint.allow]\nsplit-packages = ["$entry"]', 0);
		policy('[lint.allow]\nsplit-packages = ["mid"]', 1);
		// The older key names Haxe packages only.
		policy('[lint]\nallowSplitPackages = ["high"]', 1);
		var conflict = "";
		try
			policy('allowSplitPackages = ["low"]\n[lint.deny]\nsplit-packages = true', 0)
		catch (error:compiler.core.InternalError)
			conflict = error.message;
		if (conflict.indexOf('by the older key "allowSplitPackages"') < 0)
			throw 'split-packages by [layering] allowSplitPackages and [lint.deny]: expected a conflict, got "$conflict"';

		// Units inside [lint] exclude directories (`./sub`, `vendor`) are skipped by split-packages, while
		// non-excluded units (including ones in a nested `sub/` dir) are still checked.
		var exSplitRoot = Path.join([base, "split-exclude"]);
		write(exSplitRoot, "sub/a/haxeon.toml", 'version = 1\n[package]\nname = "sub-a"\n');
		source(exSplitRoot, "sub/a", "shared/A.hx", "package shared;\nclass A {}\n");
		write(exSplitRoot, "sub/b/haxeon.toml", 'version = 1\n[package]\nname = "sub-b"\n');
		source(exSplitRoot, "sub/b", "shared/B.hx", "package shared;\nclass B {}\n");
		write(exSplitRoot, "vendor/c/haxeon.toml", 'version = 1\n[package]\nname = "vendor-c"\n');
		source(exSplitRoot, "vendor/c", "shared/C.hx", "package shared;\nclass C {}\n");
		write(exSplitRoot, "nested/sub/haxeon.toml", 'version = 1\n[package]\nname = "nested-sub"\n');
		source(exSplitRoot, "nested/sub", "real/One.hx", "package real;\nclass One {}\n");
		write(exSplitRoot, "other/haxeon.toml", 'version = 1\n[package]\nname = "other"\n');
		source(exSplitRoot, "other", "real/Two.hx", "package real;\nclass Two {}\n");
		write(exSplitRoot, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\n[package]\nname = "app"\n[dependencies]\n'
			+ 'sub-a = { path = "../sub/a" }\nsub-b = { path = "../sub/b" }\n'
			+ 'vendor-c = { path = "../vendor/c" }\nnested-sub = { path = "../nested/sub" }\n'
			+ 'other = { path = "../other" }\n');
		source(exSplitRoot, "app", "app/Main.hx", "package app;\nfunction main() {}\n");
		write(exSplitRoot, "ex.workspace.toml",
			'version = 1\n[lint]\nexclude = ["./sub", "vendor"]\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var exSplitWs = Path.join([exSplitRoot, "ex.workspace.toml"]);
		var exSplitFound = cli.lint.LayeringLint.checkSplitPackagesOnly(exSplitWs);
		if (exSplitFound.length != 1 || exSplitFound[0].indexOf("package real is split across") < 0)
			throw 'split-packages exclude: expected only real split, got:\n${exSplitFound.join("\n")}';
		// Also verify full LayeringLint.check respects [lint] exclude for split-packages.
		write(exSplitRoot, "ex-layering.workspace.toml",
			'version = 1\n[layering]\nlayers = [["app"]]\n[lint]\nexclude = ["./sub", "vendor"]\n'
			+ '[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var exLayerWs = Path.join([exSplitRoot, "ex-layering.workspace.toml"]);
		var exLayerFound = cli.lint.LayeringLint.check(exLayerWs, exLayerWs);
		if (exLayerFound.length != 1 || exLayerFound[0].indexOf("package real is split across") < 0)
			throw 'layering split-packages exclude: expected only real split, got:\n${exLayerFound.join("\n")}';
	}

	static function checkNoCompatRule(base:String):Void {
		var root = fixture(base, "no-compat", POLICY);
		var ws = Path.join([root, "demo.workspace.toml"]);
		write(root, "demo.workspace.toml",
			'version = 1\n\n[lint]\nforbidCompat = ["haxe"]\nexclude = ["exosuit", "haxeon"]\n\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		// Clean workspace has zero findings.
		var clean = cli.lint.NoCompatLint.check(ws);
		if (clean.length != 0)
			throw 'no-compat clean: expected none, got ${clean.join("\n")}';

		// Excluded directories (default vendor/build/out + configured exosuit/haxeon) are skipped.
		write(root, "vendor/legacy/haxeon.toml", 'version = 1\ncompat = ["haxe"]\n');
		write(root, "exosuit/app/haxeon.toml", 'version = 1\ncompat = ["haxe"]\n');
		write(root, "haxeon/pkg/haxeon.toml", 'version = 1\ncompat = ["haxe"]\n');
		var afterExcluded = cli.lint.NoCompatLint.check(ws);
		if (afterExcluded.length != 0)
			throw 'no-compat excluded: expected none, got ${afterExcluded.join("\n")}';

		// Variant TOML and legacy JSON manifests outside excluded dirs are caught with accurate line numbers.
		write(root, "app/haxeon.live.toml", 'version = 1\nentry = "app.Main"\ncompat = ["haxe"]\n');
		write(root, "examples/demo/haxeon.json", '{"version": 1,\n"compat": ["haxe"]}\n');
		var offenders = cli.lint.NoCompatLint.check(ws);
		var expected = [
			Path.join([root, "app/haxeon.live.toml"]) + ':3: manifest declares forbidden compat profile "haxe"',
			Path.join([root, "examples/demo/haxeon.json"]) + ':2: manifest declares forbidden compat profile "haxe"'
		];
		if (offenders.join("\n") != expected.join("\n"))
			throw 'no-compat offenders: expected\n${expected.join("\n")}\nfound\n${offenders.join("\n")}';

		// Default (no [lint] section) also forbids "haxe".
		var defaultWs = Path.join([root, "default.workspace.toml"]);
		write(root, "default.workspace.toml",
			'version = 1\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		var defaultOffenders = cli.lint.NoCompatLint.check(defaultWs);
		if (defaultOffenders.length < 2)
			throw 'no-compat default: expected offenders, got ${defaultOffenders.join("\n")}';

		// Explicit empty forbidCompat = [] disables the check cleanly.
		var allowWs = Path.join([root, "allow.workspace.toml"]);
		write(root, "allow.workspace.toml",
			'version = 1\n[lint]\nforbidCompat = []\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		if (cli.lint.NoCompatLint.check(allowWs).length != 0)
			throw "no-compat empty forbidCompat should report nothing";

		// The same policy in `[lint.deny]`, with the manifests `[lint.allow]` lets keep a profile.
		function tables(lint:String, expected:Int):Void {
			write(root, "tables.workspace.toml",
				'version = 1\n[lint]\nexclude = ["exosuit", "haxeon"]\n$lint\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
			var found = cli.lint.NoCompatLint.check(Path.join([root, "tables.workspace.toml"]));
			if (found.length != expected)
				throw 'no-compat with $lint: expected $expected findings, got ${found.join("\n")}';
		}
		tables('[lint.deny]\ncompat = ["haxe"]', 2);
		tables('[lint.deny]\nsplit-packages = true', 2);
		tables("[lint.deny]\ncompat = []", 0);
		tables('[lint.deny]\ncompat = ["other"]', 0);
		tables('[lint.allow]\ncompat = ["app"]', 1);
		tables('[lint.deny]\ncompat = ["haxe"]\n[lint.allow]\ncompat = ["app/haxeon.live.toml", "examples"]', 0);

		// Malformed manifest is reported as unreadable.
		write(root, "examples/broken/haxeon.toml", 'version = [unclosed\n');
		var withBroken = cli.lint.NoCompatLint.check(ws);
		if (!Lambda.exists(withBroken,
			line -> line.indexOf("examples/broken/haxeon.toml:1: unreadable manifest:") >= 0))
			throw 'no-compat broken manifest not reported: ${withBroken.join("\n")}';
	}

	static function checkCombinedWorkspaceCli(base:String):Void {
		var root = fixture(base, "cli-combined", POLICY);
		var ws = Path.join([root, "demo.workspace.toml"]);
		write(root, "demo.workspace.toml",
			'version = 1\n\n$TOML_POLICY\n[lint]\nforbidCompat = ["haxe"]\n\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		if (cli.lint.LintCommand.run(["--only", "layering,no-compat", "--workspace", ws]) != 0)
			throw "combined clean layering,no-compat should exit 0";
		if (cli.lint.LintCommand.run(["--only", "split-packages,no-compat", "--workspace", ws]) != 0)
			throw "combined clean split-packages,no-compat should exit 0";
		write(root, "app/haxeon.extra.toml", 'version = 1\ncompat = ["haxe"]\n');
		if (cli.lint.LintCommand.run(["--only", "layering,no-compat", "--workspace", ws]) != 1)
			throw "combined layering,no-compat with compat violation should exit 1";
		var fixRejected = false;
		try {
			cli.lint.LintCommand.run(["--fix", "--only", "no-compat", "--workspace", ws]);
		} catch (e:compiler.core.InternalError) {
			fixRejected = e.message.indexOf("has no fix") >= 0;
		}
		if (!fixRejected)
			throw "expected --fix --only no-compat to fail with 'has no fix'";
		// A rule that reads files runs beside it: the finding of either alone is the command's status.
		var mixed = ["--only", "no-compat,shadowed-local", "--workspace", ws];
		if (cli.lint.LintCommand.run(mixed) != 1)
			throw new haxe.Exception("expected no-compat,shadowed-local to exit 1 for the compat violation");
		write(root, "app/haxeon.extra.toml", "version = 1\n");
		if (cli.lint.LintCommand.run(mixed) != 0)
			throw new haxe.Exception("expected no-compat,shadowed-local to exit 0 on a clean workspace");
		write(root, "app/src/Shadow.hx",
			"function shadow():Int {\n\tfinal x = 1;\n\t{\n\t\tfinal x = 2;\n\t\ttrace(x);\n\t}\n\treturn x;\n}\n");
		if (cli.lint.LintCommand.run(mixed) != 1)
			throw new haxe.Exception("expected no-compat,shadowed-local to exit 1 for the shadowed local");
	}

	static function expectToml(base:String, name:String, change:String->Void, expected:Array<String>):Void {
		var root = fixture(base, name, POLICY);
		write(root, "demo.workspace.toml",
			'version = 1\n\n$TOML_POLICY\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		write(root, "policy.toml", TOML_POLICY);
		change(root);
		var expanded = [for (line in expected) Path.join([root, StringTools.replace(line, "$" + "{root}", root)])];
		var ws = Path.join([root, "demo.workspace.toml"]);
		var foundEmbedded = cli.lint.LayeringLint.check(ws, ws);
		if (foundEmbedded.join("\n") != expanded.join("\n"))
			throw 'layering TOML embedded, $name: expected\n${expanded.join("\n")}\nfound\n${foundEmbedded.join("\n")}';
		var foundSeparate = cli.lint.LayeringLint.check(ws, Path.join([root, "policy.toml"]));
		if (foundSeparate.join("\n") != expanded.join("\n"))
			throw 'layering TOML policy, $name: expected\n${expanded.join("\n")}\nfound\n${foundSeparate.join("\n")}';
	}

	static function expect(base:String, name:String, change:String->Void, expected:Array<String>):Void {
		var root = fixture(base, name, POLICY);
		change(root);
		var expanded = [for (line in expected) Path.join([root, StringTools.replace(line, "$" + "{root}", root)])];
		var found = cli.lint.LayeringLint.check(Path.join([root, "workspace.json"]),
			Path.join([root, "workspace.json"]));
		if (found.join("\n") != expanded.join("\n"))
			throw 'layering, $name: expected\n${expanded.join("\n")}\nfound\n${found.join("\n")}';
	}

	static function expectError(base:String, name:String, policy:String, message:String):Void {
		var root = fixture(base, name, policy), workspace = Path.join([root, "workspace.json"]);
		var error = try {
			cli.lint.LayeringLint.check(workspace, workspace);
			null;
		} catch (error:compiler.core.InternalError) error.message;
		if (error == null || error.indexOf(message) < 0)
			throw 'layering, $name: expected an error saying "$message", got $error';
	}

	/** The clean workspace, in its own directory. */
	static function fixture(base:String, name:String, policy:String):String {
		var root = Path.join([base, StringTools.replace(name, " ", "-")]);
		library(root, "low", []);
		source(root, "low", "low/Low.hx", "package low;\n\n@:access(Sibling) class Low {}\n");
		source(root, "low", "low/Sibling.hx", "package low;\n\nclass Sibling {}\n");
		library(root, "mid", ["low"]);
		source(root, "mid", "mid/Mid.hx", "package mid;\n\nimport low.Low;\n\nclass Mid {}\n");
		library(root, "high", ["mid"]);
		source(root, "high", "high/High.hx",
			"package high;\n\nimport mid.Mid;\n\n@:allow(low.Low, mid.Mid) class High {}\n");
		library(root, "umbrella", ["high"]);
		source(root, "umbrella", "umbrella/Umbrella.hx", "package umbrella;\n\nclass Umbrella {}\n");
		write(root, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\n\n[package]\nname = "app"\n\n[dependencies]\numbrella = { path = "../umbrella" }\n');
		source(root, "app", "app/Main.hx",
			"package app;\n\nimport high.High;\nimport low.Low;\n\nfunction main() {}\n");
		// A program's sources may share a library's package: a test beside its subject.
		source(root, "app", "mid/MidCheck.hx", "package mid;\n\n@:access(high.High) class MidCheck {}\n");
		write(root, "workspace.json", '{"version":1,"projects":[{"path":"app/haxeon.toml","name":"app"}],$policy}');
		return root;
	}

	/** A library manifest, one dependency a line so that a finding names its line. */
	static function library(root:String, name:String, dependencies:Array<String>):Void {
		var lines = [for (dependency in dependencies) '$dependency = { path = "../$dependency" }'];
		write(root, '$name/haxeon.toml',
			'version = 1\n[package]\nname = "$name"\n[dependencies]\n${lines.join("\n")}\n');
	}

	static function source(root:String, unit:String, relative:String, text:String):Void
		write(root, '$unit/src/$relative', text);

	static function write(root:String, relative:String, text:String):Void {
		var path = Path.join([root, relative]);
		FileSystem.createDirectory(Path.directory(path));
		File.saveContent(path, text);
	}
}
