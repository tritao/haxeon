import build.WorkspaceManifest;
import cli.CliProjectCommands;
import compiler.core.Paths;
import compiler.core.UsageError;
import lint.ManifestPolicyLint;
import platform.HostFiles;
import project.PackageManifest;
import project.PackageManifest.ClosureParameters;
import project.PackageManifest.LintManifest;
import project.PackageResolver;
import project.sources.PackageSource;
import project.sources.PathSourceAcquirer;
import project.sources.RegistryIndex.RegistryPackage;
import project.sources.RegistryPublisher;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies what keeps workspace and package manifests short:
 * - a workspace file's `members` and `exclude`: the libraries and `[test]` projects they find, and that what the file itself says of
 *   a name or a manifest goes first
 * - `dependencies = [...]`, `NAME = "workspace"` and a top-level `name` in haxeon.toml
 * - the `strict` lint group, `[defaults.lint]` `preset` and `disable`, and `[defaults] closureParameters`
 * - the default `sourceLabel` of `[[ffi.audit]]`
 * - the settings `redundant-defaults` reports
 */
class WorkspaceMembersMain {
	static function main():Void {
		var tmpRoot = Environment.variable("TMPDIR") ?? Environment.variable("TEMP") ?? "/tmp",
			base = Paths.join([tmpRoot, "haxeon-workspace-members-" + SystemRandom.next(0x7fffffff)]);
		testDiscovery(Paths.join([base, "discovery"]));
		testPatterns(Paths.join([base, "patterns"]));
		testDuplicates(Paths.join([base, "duplicates"]));
		testNewMember(Paths.join([base, "new"]));
		testVersion(Paths.join([base, "version"]));
		testShorthand(Paths.join([base, "shorthand"]));
		testAddDependency(Paths.join([base, "add"]));
		testDefaults(Paths.join([base, "defaults"]));
		testPublish(Paths.join([base, "publish"]));
		testAuditLabel();
		testRedundantDefaults(Paths.join([base, "redundant"]));
		removeTree(base);
		println("PASS: workspace members, manifest shorthands and shared defaults work cleanly");
	}

	static function testDiscovery(base:String):Void {
		var workspacePath = Paths.join([base, "all.workspace.toml"]);
		function load(extra:String):WorkspaceManifest {
			write(base, "all.workspace.toml",
				'members = ["core/**", "app", "libs/*"]\nexclude = ["**/vendor/**"]\n$extra');
			return WorkspaceManifest.load(workspacePath);
		}
		write(base, "core/geo/haxeon.toml", 'name = "geokit"\n');
		write(base, "core/geo/src/Geo.hx", "package;\nclass Geo {}\n");
		write(base, "core/geo/tests/haxeon.toml",
			'entry = "Main"\n[test]\nname = "geo"\ntags = ["slow"]\nshards = 4\ncache = false\ninputs = ["../data", "$WS/shared"]\n');
		write(base, "core/mesh/haxeon.toml", 'dependencies = ["geokit"]\n[package]\nname = "meshkit"\n');
		write(base, "core/mesh/src/Mesh.hx", "package;\nclass Mesh {}\n");
		// No name and no entry: a project of tests, not a library called "tests".
		write(base, "core/mesh/tests/haxeon.toml", "[test]\n");
		write(base, "core/deep/er/tests/haxeon.toml", 'sourceRoots = ["src"]\n');
		// A library of test support names itself.
		write(base, "core/mesh/tests/support/haxeon.toml", 'name = "mesh-support"\n');
		write(base, "core/vendor/old/haxeon.toml", 'name = "geokit"\n');
		write(base, "core/build/copy/haxeon.toml", 'name = "geokit"\n');
		write(base, "core/.cache/copy/haxeon.toml", 'name = "geokit"\n');
		write(base, "libs/unnamed/haxeon.toml", "");
		write(base, "libs/unnamed/inner/haxeon.toml", 'name = "too-deep"\n');
		write(base, "app/haxeon.toml", 'name = "app"\nentry = "Main"\ndependencies = ["meshkit"]\n');
		write(base, "app/src/Main.hx", "class Main { static function main() {} }\n");

		var workspace = load("");
		same("libraries", describe(workspace.dependencies), [
			"geokit=core/geo",
			"mesh-support=core/mesh/tests/support",
			"meshkit=core/mesh",
			"unnamed=libs/unnamed"
		]);
		same("projects", [for (project in workspace.projects) project.name], ["geo", "mesh"]);
		var geo = workspace.projects[0];
		check("[test] settings", geo.hasTag("slow") && geo.shards == 4 && !geo.cacheTests
			&& geo.manifestPath
			== Paths.normalize(Paths.join([HostFiles.fullPath(base), "core/geo/tests/haxeon.toml"])));
		same("[test] inputs", geo.testInputs, [
			for (input in ["core/geo/data", "shared"]) Paths.normalize(Paths.join([HostFiles.fullPath(base), input]))
		]);
		var mesh = workspace.projects[1];
		check("[test] defaults",
			mesh.tags.length == 0 && mesh.shards == 1 && mesh.cacheTests && mesh.testInputs.length == 0);

		// The libraries resolve through the graph, each relative to who names it.
		var resolved = new PackageResolver(new PathSourceAcquirer()).resolve(Paths.join([base, "app/haxeon.toml"]));
		check("transitive members",
			resolved.packages.get("geokit") != null && resolved.packages.get("meshkit") != null);

		// What the workspace file says goes first.
		workspace = load('[dependencies]\ngeokit = { path = "libs/unnamed" }\next = "^1.2"\n'
			+ '[[projects]]\npath = "core/geo/tests/haxeon.toml"\nname = "geometry"\ntags = ["own"]\n');
		check("declared dependency wins",
			describe(workspace.dependencies).indexOf("geokit=libs/unnamed") >= 0
			&& workspace.dependencies.get("ext").match(Registry(_, "ext", "^1.2")));
		same("declared project wins", [for (project in workspace.projects) project.name], ["geometry", "mesh"]);
		check("declared project's settings",
			workspace.projects[0].hasTag("own") && !workspace.projects[0].hasTag("slow")
			&& workspace.projects[0].shards == 1);
		switch sourceOf(parse(base, "core/mesh/haxeon.toml"), "geokit") {
			case Workspace("../../libs/unnamed"):
			case other: throw 'Expected the declared geokit, got $other';
		}

		write(base, "core/mesh/tests/haxeon.toml", "[test]\nshard = 2\n");
		expectError("unknown [test] key", 'unknown setting "shard"', () -> load(""));
		expectError("unknown [test] key in its manifest", 'unknown setting "shard"',
			() -> parse(base, "core/mesh/tests/haxeon.toml"));
		write(base, "core/mesh/tests/haxeon.toml", "[test]\nshards = 1.5\n");
		expectError("bad shards", '"shards" must be a whole number', () -> load(""));
		write(base, "core/mesh/tests/haxeon.toml", '[test]\nname = "geo"\n');
		expectError("duplicate project", 'Duplicate workspace project name "geo"', () -> load(""));
	}

	static function testPatterns(base:String):Void {
		for (directory in ["", "a", "a/b", "a/b/c", "a/skip/d", "ab", "target/t"])
			write(base, Paths.join([directory, "haxeon.toml"]), "");
		function found(patterns:String):String {
			write(base, "p.workspace.toml", patterns);
			var workspace = WorkspaceManifest.load(Paths.join([base, "p.workspace.toml"]));
			return [for (member in workspace.members) member.directory].join(" ");
		}
		// `**` stands for any number of directories, none too.
		same("patterns", [
			found('members = ["a/**"]'),
			found('members = ["*"]'),
			found('members = ["a*/*"]'),
			found('members = ["**/c", "./a/"]'),
			found('members = ["**"]\nexclude = ["a/skip", "ab/**"]'),
			found('members = ["target/t", "missing"]'),
			found("members = []")
		], [
			"a a/b a/b/c a/skip/d",
			"a ab",
			"a/b",
			"a a/b/c",
			". a a/b a/b/c",
			"target/t",
			""
		]);
		expectError("members of another type", '"members" must be an array', () -> found('members = "a"'));
	}

	static function testDuplicates(base:String):Void {
		write(base, "one/haxeon.toml", 'name = "kit"\n');
		write(base, "two/haxeon.toml", '[package]\nname = "kit"\n');
		write(base, "app/haxeon.toml", 'name = "app"\nentry = "Main"\ndependencies = ["kit"]\n');
		write(base, "d.workspace.toml", 'members = ["*"]\n');
		function load():WorkspaceManifest
			return WorkspaceManifest.load(Paths.join([base, "d.workspace.toml"]));
		function expectBoth(attempt:() -> Void):Void {
			var message = expectError("duplicate library", 'two members named "kit"', attempt).message;
			check("both paths are named",
				message.contains("one/haxeon.toml") && message.contains("two/haxeon.toml"));
		}
		expectBoth(() -> load());
		expectBoth(() -> parse(base, "app/haxeon.toml"));
		write(base, "d.workspace.toml", 'members = ["*"]\n[dependencies]\nkit = { path = "two" }\n');
		check("[dependencies] settle a name", describe(load().dependencies).join(" ") == "kit=two");
		write(base, "d.workspace.toml", 'members = ["*"]\nexclude = ["one"]\n');
		check("exclude settles a name", describe(load().dependencies).join(" ") == "kit=two");
	}

	/** A process that has read the workspace once sees a member that is added, moved or renamed afterwards. */
	static function testNewMember(base:String):Void {
		write(base, "n.workspace.toml", 'members = ["*"]\n');
		write(base, "first/haxeon.toml", 'name = "first"\n');
		write(base, "app/haxeon.toml", 'name = "app"\nentry = "Main"\ndependencies = ["first"]\n');
		parse(base, "app/haxeon.toml");
		write(base, "app/haxeon.toml", 'name = "app"\nentry = "Main"\ndependencies = ["first", "second"]\n');
		expectError("no such member", "nor a library its members match", () -> parse(base, "app/haxeon.toml"));
		write(base, "second/haxeon.toml", 'name = "second"\n');
		check("added member", parse(base, "app/haxeon.toml").dependencies.exists("second"));
		HostFiles.rename(Paths.join([base, "first"]), Paths.join([base, "moved"]));
		switch sourceOf(parse(base, "app/haxeon.toml"), "first") {
			case Workspace("../moved"):
			case other: throw 'Expected the moved member, got $other';
		}
		write(base, "moved/haxeon.toml", 'name = "renamed"\n');
		expectError("renamed member", '"first" is not declared', () -> parse(base, "app/haxeon.toml"));
	}

	static function testVersion(base:String):Void {
		write(base, "pkg/haxeon.toml", "");
		function load(content:String):WorkspaceManifest {
			write(base, "v.workspace.toml", content);
			return WorkspaceManifest.load(Paths.join([base, "v.workspace.toml"]));
		}
		var projects = '[[projects]]\npath = "pkg/haxeon.toml"\n';
		check("version left out", load(projects).projects.length == 1);
		check("version 1", load("version = 1\n" + projects).projects.length == 1);
		for (version in ["2", "1.5", '"1"'])
			expectError("version " + version, 'must declare "version": 1', () -> load('version = $version\n$projects'));
		// A file may be there for what its packages share alone.
		check("defaults alone", load("[defaults]\nwarningsAsErrors = true\n").projects.length == 0);
		expectError("nothing", "at least one project", () -> load("version = 1\n"));
	}

	static function testShorthand(base:String):Void {
		write(base, "s.workspace.toml",
			'[dependencies]\na = { path = "a" }\nb = { path = "b" }\nr = "^1.0"\n');
		function pkg(content:String):PackageManifest {
			write(base, "pkg/haxeon.toml", content);
			return parse(base, "pkg/haxeon.toml");
		}
		function sources(content:String):String {
			var dependencies = pkg(content).dependencies, names = [for (name in dependencies.keys()) name];
			std.Comparison.sort(names);
			return [for (name in names) '$name=${dependencies.get(name).source}'].join(" ");
		}
		var long =
			sources("[dependencies]\na = { workspace = true }\nb = { workspace = true }\nr = { workspace = true }\n");
		check("long form", long.contains("../a"));
		same("short forms", [
			sources('dependencies = ["a", "b", "r"]\n'),
			sources('[dependencies]\na = "workspace"\nb = { workspace = true }\nr = "workspace"\n')
		], [
			long,
			long
		]);
		expectError("undeclared name", '"nope" is not declared', () -> pkg('dependencies = ["nope"]\n'));
		expectError("name listed twice", 'lists "a" twice', () -> pkg('dependencies = ["a", "a"]\n'));
		expectError("array of tables", "only names", () -> pkg('dependencies = [{ path = "../a" }]\n'));
		write(base, "s.workspace.toml", '[dependencies]\na = "workspace"\n');
		expectError("keyword in a workspace file", "only valid inside a package manifest",
			() -> WorkspaceManifest.load(Paths.join([base, "s.workspace.toml"])));

		check("top-level name", pkg('name = "short"\n').packageName == "short");
		check("directory's name", pkg("").packageName == "pkg");
		var mixed = pkg('name = "short"\n[package]\nfriends = ["other"]\n');
		check("top-level name beside [package]", mixed.packageName == "short" && mixed.friends.length == 1);
		check("conflict is a usage error",
			expectError("both names", 'both "name" and "package.name"',
			() -> pkg('name = "short"\n[package]\nname = "long"\n')) is UsageError);
		expectError("name of another type", '"name" must be a non-empty string', () -> pkg("name = 3\n"));
	}

	/** `haxeon add` cannot put an outside source in an array of names, and says so instead of adding a second `dependencies`. */
	static function testAddDependency(base:String):Void {
		var content = 'name = "app"\ndependencies = ["kit"]\n';
		write(base, "a.workspace.toml", 'members = ["*"]\n');
		write(base, "kit/haxeon.toml", 'name = "kit"\n');
		write(base, "app/haxeon.toml", content);
		var manifest = Paths.join([base, "app/haxeon.toml"]);
		expectError("add to an array", "[dependencies] table",
			() -> CliProjectCommands.add(["ext", "--version", "^1.0", "--project", manifest]));
		check("manifest left as it was", HostFiles.readText(manifest) == content);
	}

	static function testDefaults(base:String):Void {
		var strict = LintManifest.expandRuleOrGroup("strict") ?? [];
		for (rule in (LintManifest.expandRuleOrGroup("all") ?? []).concat([
			"no-unsafe-cast",
			"object-initializer",
			"nan-comparison"
		]))
			check('strict has $rule', strict.indexOf(rule) >= 0);
		for (rule in [
			"max-parameters",
			"class-view",
			"no-unwrap",
			"module-namespace",
			"unused-parameter",
			"no-allow-escape"
		])
			check('strict leaves $rule out', strict.indexOf(rule) < 0);
		for (index in 0...strict.length)
			check('${strict[index]} is a rule, listed once',
				LintManifest.FILE_RULES.indexOf(strict[index]) >= 0 && strict.indexOf(strict[index]) == index);

		write(base, "d.workspace.toml",
			'[defaults]\nclosureParameters = "borrowed"\n[defaults.lint]\npreset = "strict"\nenable = ["class-view"]\ndisable = ["prefer-final", "style"]\n');
		function rules(content:String):Map<String, Bool> {
			write(base, "pkg/haxeon.toml", content);
			var lint = parse(base, "pkg/haxeon.toml").lint;
			if (lint == null)
				throw "Expected inherited lint configuration";
			return lint.resolveRules();
		}
		function expect(label:String, content:String, on:Array<String>, off:Array<String>):Void {
			var found = rules(content);
			for (rule in on)
				check('$label: $rule is on', found.exists(rule));
			for (rule in off)
				check('$label: $rule is off', !found.exists(rule));
		}
		expect("inherited", "", ["no-dynamic", "class-view", "unused-imports"], ["prefer-final", "redundant-new"]);
		expect("own disable", '[lint]\ndisable = ["no-dynamic"]\n', ["no-untyped"], ["no-dynamic", "prefer-final"]);
		expect("own enable wins over an inherited disable", '[lint]\nenable = ["prefer-final"]\n', ["prefer-final"],
			["redundant-new"]);
		expect("own preset replaces", '[lint]\npreset = "default"\n', ["unused-imports", "class-view"],
			["no-dynamic", "throw-non-exception"]);

		check("closureParameters inherited",
			parse(base, "pkg/haxeon.toml").closureParameters == ClosureParameters.Borrowed);
		write(base, "pkg/haxeon.toml", 'closureParameters = "escaping"\n');
		check("closureParameters overridden",
			parse(base, "pkg/haxeon.toml").closureParameters == ClosureParameters.Escaping);

		for (bad in [
			'[defaults]\nclosureParameters = "sometimes"\n' => '"closureParameters" must be',
			'[defaults.lint]\npreset = "stern"\n' => "defaults.lint.preset",
			'[defaults.lint]\ndisable = ["no-such-rule"]\n' => "defaults.lint.disable"
		].keyValueIterator()) {
			write(base, "d.workspace.toml", bad.key);
			expectError(bad.key, bad.value, () -> WorkspaceManifest.load(Paths.join([base, "d.workspace.toml"])));
		}
	}

	/** A published manifest is read outside its workspace, so it states what it took from it. */
	static function testPublish(base:String):Void {
		write(base, "p.workspace.toml",
			'members = ["*"]\n[defaults]\nclosureParameters = "borrowed"\nnullSafety = "strict-threaded"\n[dependencies]\next = "^1.2"\nrepo = { git = "https://example.com/repo", rev = "abc" }\n');
		write(base, "a/haxeon.toml", 'name = "a"\n');
		write(base, "b/haxeon.toml",
			'name = "b"\nnullSafety = "strict"\n[dependencies]\na = "workspace"\next = { workspace = true, platforms = ["linux"] }\nrepo = "workspace"\n');
		var packages:Map<String, RegistryPackage> = [
			Paths.normalize(HostFiles.fullPath(Paths.join([base, "a"]))) => {name: "a", version: "0.3.1"}
		],
			text = RegistryPublisher.publishedManifest(Paths.normalize(Paths.join([base, "b/haxeon.toml"])), "b",
				"0.3.1",
				packages),
			// No workspace file is above this path.
			published = PackageManifest.parse("/nowhere/b/haxeon.toml", text);
		check("published settings", published.closureParameters == ClosureParameters.Borrowed
			&& published.nullSafety == compiler.NullSafetyRule.NullSafetyMode.Strict && published.packageName == "b"
			&& published.packageVersion == "0.3.1");
		check('published dependencies in\n$text', sourceOf(published, "a").match(Registry(_, "a", "^0.3"))
			&& sourceOf(published, "ext").match(Registry(_, "ext", "^1.2"))
			&& published.dependencies.get("ext")?.platforms?.length == 1
			&& sourceOf(published, "repo").match(Git("https://example.com/repo", "abc")));
	}

	static function testAuditLabel():Void {
		var ffi = PackageManifest.parse("haxeon.toml",
			'name = "n"\n[[ffi.audit]]\nheader = "native/a.h"\noutput = "a.hxi"\n[[ffi.audit]]\nheader = "native/b.h"\noutput = "b.hxi"\nsourceLabel = "own/b.h"\n')
			.ffi;
		same("sourceLabel", ffi == null ? [] : [for (audit in ffi.audits) audit.sourceLabel],
			["native/a.h", "own/b.h"]);
	}

	static function testRedundantDefaults(base:String):Void {
		write(base, "r.workspace.toml", [
			'members = ["*"]',
			'[defaults]',
			'closureParameters = "borrowed"',
			'[defaults.lint]',
			'preset = "strict"',
			'enable = ["class-view"]',
			'disable = ["prefer-final", "no-dynamic"]',
			'[format]',
			'indent = "spaces"',
			'indentWidth = 2',
			'[lint.deny]',
			'redundant-defaults = true',
			''
		].join("\n"));
		write(base, "repeats/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'closureParameters = "borrowed"',
			'outputDir = "build"',
			'[lint]',
			'preset = "strict"',
			'enable = ["class-view"]',
			'disable = ["no-dynamic", "prefer-final"]',
			'[format]',
			'indentWidth = 2',
			'indent = "spaces"',
			''
		].join("\n"));
		write(base, "variant/haxeon.checks.toml", 'outputDir = "build/checks"\n');
		write(base, "differs/haxeon.toml", [
			'sourceRoots = ["src", "gen"]',
			'closureParameters = "escaping"',
			'outputDir = "out"',
			'[lint]',
			'preset = "all"',
			// Without this line the workspace's `disable` would turn the rule off.
			'enable = ["class-view", "no-dynamic"]',
			'disable = ["prefer-final"]',
			'[format]',
			'indentWidth = 4',
			''
		].join("\n"));
		// The style it would follow without its own section is the manifest's above, not the workspace's.
		write(base, "differs/inner/haxeon.toml", '[format]\nindent = "spaces"\nindentWidth = 2\n');
		write(base, "clean/haxeon.toml", 'name = "clean"\n');

		function own(line:Int, setting:String):String
			return 'repeats/haxeon.toml:$line: manifest repeats the default $setting; omit it';
		function inherits(line:Int, setting:String, section:String):String
			return 'repeats/haxeon.toml:$line: manifest repeats the workspace default $setting; omit it to inherit [$section]';
		var root = Paths.addTrailingSlash(Paths.normalize(HostFiles.fullPath(base)));
		same("redundant-defaults", [
			for (finding in ManifestPolicyLint.check(Paths.join([base, "r.workspace.toml"])))
				finding.replace(root, "")
		], [
			own(1, "version = 1"),
			own(2, 'sourceRoots = ["src"]'),
			inherits(3, 'closureParameters = "borrowed"', "defaults"),
			own(4, 'outputDir = "build"'),
			inherits(6, '[lint] preset = "strict"', "defaults.lint"),
			inherits(7, '[lint] enable = ["class-view"]', "defaults.lint"),
			inherits(8, '[lint] disable = ["no-dynamic", "prefer-final"]', "defaults.lint"),
			"repeats/haxeon.toml:9: manifest repeats the [format] section it inherits; omit it",
			'variant/haxeon.checks.toml:1: manifest repeats the default outputDir = "build/checks"; omit it'
		]);
	}

	/** The workspace variable, kept out of string interpolation. */
	static final WS = "$" + "{workspace}";

	static function parse(base:String, path:String):PackageManifest {
		var full = Paths.join([base, path]);
		return PackageManifest.parse(full, HostFiles.readText(full));
	}

	static function sourceOf(manifest:PackageManifest, name:String):PackageSource {
		var dependency = manifest.dependencies.get(name);
		if (dependency == null)
			throw 'Expected a dependency "$name"';
		return dependency.source;
	}

	static function describe(dependencies:Map<String, PackageSource>):Array<String> {
		var described = [for (name => source in dependencies)
			switch source {
				case Path(path): '$name=$path';
				case other: '$name: $other';
			}];
		std.Comparison.sort(described);
		return described;
	}

	static function check(label:String, passed:Bool):Void
		if (!passed)
			throw 'Failed: $label';

	static function same(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join("\n") != expected.join("\n"))
			throw '$label: expected\n${expected.join("\n")}\ngot\n${actual.join("\n")}';

	static function expectError(label:String, text:String, fn:() -> Void):Exception {
		try
			fn()
		catch (error:Exception) {
			if (!error.message.contains(text))
				throw '$label: expected an error with "$text", got ${error.message}';
			return error;
		}
		throw '$label: expected an error with "$text"';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}
}
