import build.FfiAuditSync;
import build.WorkspaceManifest;
import compiler.core.Paths;
import compiler.core.UsageError;
import lint.LintCommand;
import platform.HostFiles;
import project.PackageManifest;
import project.PackageResolver;
import project.sources.PathSourceAcquirer;
import project.sources.RegistryPublisher;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

/**
 * Verifies `${workspace}/` paths in package manifests and `[defaults.lint]` inheritance from the enclosing workspace file:
 * - every path setting accepts `${workspace}` and reads as the relative path it stands for, so both spellings are equal
 * - the resolver, FFI sync, the import lints and registry publishing see the resolved paths
 * - the nearest workspace file is the one meant
 * - a use outside a workspace, below a broken workspace file, or anywhere but the first directory fails cleanly
 * - packages inherit `[defaults.lint] enable`, keep their own `[lint]` settings, and opt out with `disable`
 */
class WorkspacePathsMain {
	static inline final WS = "${workspace}";

	static function main():Void {
		var tmpRoot = Environment.variable("TMPDIR") ?? Environment.variable("TEMP") ?? "/tmp";
		var base = Paths.normalize(Paths.join([tmpRoot, "haxeon-workspace-paths-" + SystemRandom.next(0x7fffffff)]));
		testDriveRoots();
		testPathSettings(base);
		testFailures(base);
		testConsumers(base);
		testLintDefaults(base);
		removeTree(base);
		println("PASS: workspace paths and [defaults.lint] inheritance work cleanly");
	}

	/** A trimmed root keeps its separator, and what is built beneath it has just one. */
	static function testDriveRoots():Void {
		for (pair in [
			["/", "/"], ["//", "/"], ["D:/", "D:/"], ["D://", "D:/"], ["C:\\", "C:\\"], ["D:/a/", "D:/a"], [
				"/a//",
				"/a"
			],
			["a/b//", "a/b"], ["", ""]
		])
			if (Paths.removeTrailingSlashes(pair[0]) != pair[1])
				throw 'removeTrailingSlashes("${pair[0]}") gave "${Paths.removeTrailingSlashes(pair[0])}", not "${pair[1]}"';
		for (pair in [["D:/", "D:/foo"], ["/", "/foo"]])
			if (Paths.addTrailingSlash(Paths.removeTrailingSlashes(pair[0])) + "foo" != pair[1]
				|| Paths.join([Paths.removeTrailingSlashes(pair[0]), "foo"]) != pair[1]
				|| PackageManifest.relativePath(pair[0], pair[1]) != "foo")
				throw 'A name below "${pair[0]}" is not "${pair[1]}"';
	}

	static function testPathSettings(base:String):Void {
		write(base, "ws/test.workspace.toml", 'version = 1\n[[projects]]\npath = "kits/robot/haxeon.toml"\n');
		var path = Paths.join([base, "ws/kits/robot/haxeon.toml"]);

		var manifest = PackageManifest.parse(path, [
			'version = 1',
			'sourceRoots = ["src", "$WS/shared/src", "$WS/kits/robot/extra", "$WS"]',
			'unscopedSourceRoots = ["../../shared/src"]',
			'sources = ["$WS/shared/src/Shared.hx", "src/Main.hx"]',
			'[package]',
			'name = "robot"',
			'[native]',
			'includeDirs = ["$WS/shared/include", "native"]',
			'[native.cmake]',
			'source = "$WS/shared/native"',
			'target = "robot"',
			'inputs = ["$WS/shared/native", "native"]',
			'[ffi]',
			'imports = ["$WS/shared/import.json"]',
			'interfaces = ["$WS/shared/a.hxi", { path = "$WS/shared/b.hxi", platforms = ["linux"] }, "c.hxi"]',
			'projections = ["$WS/shared/a.projection.json"]',
			'[[ffi.audit]]',
			'header = "$WS/shared/include/a.h"',
			'output = "$WS/shared/a.hxi"',
			'includes = ["$WS/shared/include"]',
			'excludeHeaders = ["$WS/shared/include/skip.h"]',
			'dependencyHxi = ["$WS/shared/b.hxi"]',
			'[[generate]]',
			'kind = "hxon-schema"',
			'input = "$WS/shared/schemas/robot.schema.hxon"',
			'package = "robot"',
			'name = "RobotGenerated"',
			''
		].join("\n"));
		same("sourceRoots", manifest.sourceRoots, ["src", "../../shared/src", "extra", "../.."]);
		// `unscopedSourceRoots` must name a listed root: the two spellings of one directory match.
		same("unscopedSourceRoots", manifest.unscopedSourceRoots, ["../../shared/src"]);
		same("sources", manifest.legacySources, ["../../shared/src/Shared.hx", "src/Main.hx"]);
		var native = manifest.native, cmake = native == null ? null : native.cmake;
		if (native == null || cmake == null)
			throw "Expected a native.cmake section";
		same("native.includeDirs", native.includeDirs, ["../../shared/include", "native"]);
		same("native.cmake.source", [cmake.source], ["../../shared/native"]);
		same("native.cmake.inputs", cmake.inputs, ["../../shared/native", "native"]);
		var ffi = manifest.ffi;
		if (ffi == null)
			throw "Expected an ffi section";
		same("ffi.imports", ffi.imports, ["../../shared/import.json"]);
		same("ffi.interfaces", [for (entry in ffi.interfaces) entry.path], [
			"../../shared/a.hxi",
			"../../shared/b.hxi",
			"c.hxi"
		]);
		same("ffi.interfaces platforms", ffi.interfaces[1].platforms, ["linux"]);
		same("ffi.projections", ffi.projections, ["../../shared/a.projection.json"]);
		var audit = ffi.audits[0];
		same("ffi.audit", [audit.header, audit.output].concat(audit.includes).concat(audit.excludeHeaders)
			.concat(audit.dependencyHxi), [
				"../../shared/include/a.h",
				"../../shared/a.hxi",
				"../../shared/include",
				"../../shared/include/skip.h",
				"../../shared/b.hxi"
			]);
		same("generate.input", [manifest.generators[0].input], ["../../shared/schemas/robot.schema.hxon"]);

		// `native.sources` and `native.cargo` exclude `native.cmake`, so each has a manifest of its own.
		var sources = PackageManifest.parse(path,
			'version = 1\n[native]\nsources = ["$WS/shared/a.c", "b.c"]\n').native;
		same("native.sources", sources == null ? [] : sources.sources, ["../../shared/a.c", "b.c"]);
		var cargoNative = PackageManifest.parse(path,
			'version = 1\n[native.cargo]\nmanifest = "$WS/shared/Cargo.toml"\nlibrary = "robot"\ninputs = ["$WS/shared/rust"]\n')
			.native,
			cargo = cargoNative == null ? null : cargoNative.cargo;
		if (cargo == null)
			throw "Expected a native.cargo section";
		same("native.cargo", [cargo.manifest].concat(cargo.inputs), ["../../shared/Cargo.toml", "../../shared/rust"]);

		// The nearest workspace file wins.
		write(base, "ws/nested/inner.workspace.toml", 'version = 1\n[[projects]]\npath = "pkg/haxeon.toml"\n');
		same("nested workspace", PackageManifest.parse(Paths.join([base, "ws/nested/pkg/haxeon.toml"]),
			'version = 1\nsourceRoots = ["$WS/src"]\n').sourceRoots, ["../src"]);
	}

	static function testFailures(base:String):Void {
		var inside = Paths.join([base, "ws/kits/robot/haxeon.toml"]);
		expectUsageError("outside a workspace", "no enclosing *.workspace.toml",
			() -> PackageManifest.parse(Paths.join([base, "outside/haxeon.toml"]),
			'version = 1\nsourceRoots = ["$WS/src"]\n'));
		expectUsageError("variable below the first directory", "only as its first directory",
			() -> PackageManifest.parse(inside, 'version = 1\nsourceRoots = ["src/$WS"]\n'));
		expectUsageError("variable without a separator", "only as its first directory",
			() -> PackageManifest.parse(inside, 'version = 1\nsourceRoots = ["${WS}src"]\n'));
		write(base, "broken/bad.workspace.toml", 'version = 1\n[defaults]\nnullSafety = "bogus"\n');
		expectError("broken workspace file", "nullSafety", () -> PackageManifest.parse(Paths.join([
			base,
			"broken/pkg/haxeon.toml"
		]), 'version = 1\nsourceRoots = ["$WS/src"]\n'));
	}

	static function testConsumers(base:String):Void {
		write(base, "use/test.workspace.toml", 'version = 1\n[[projects]]\npath = "apps/deep/haxeon.toml"\n');
		write(base, "use/shared/src/Shared.hx", "class Shared { public static function v():Int return 1; }\n");
		write(base, "use/shared/include/shared.h", "int shared_value(void);\n");
		var manifest = [
			'version = 1',
			'sourceRoots = ["src", "$WS/shared/src"]',
			'[package]',
			'name = "deep"',
			'[ffi]',
			'[[ffi.audit]]',
			'header = "$WS/shared/include/shared.h"',
			'output = "shared.hxi"',
			''
		].join("\n");
		write(base, "use/apps/deep/haxeon.toml", manifest);
		// `Shared` is imported and unused: the import lint only reports an import it can resolve.
		write(base, "use/apps/deep/src/Main.hx", "import Shared;\n\nclass Main { static function main() {} }\n");
		var manifestPath = Paths.join([base, "use/apps/deep/haxeon.toml"]);

		var audits = FfiAuditSync.discoverFromWorkspace(Paths.join([base, "use/test.workspace.toml"]))[0].ffiAudits;
		same("FFI sync header", [Paths.normalize(audits[0].header)],
			[Paths.normalize(HostFiles.fullPath(Paths.join([base, "use/shared/include/shared.h"])))]);

		if (LintCommand.run(["--only", "unused-imports", Paths.join([base, "use/apps/deep/src/Main.hx"])]) == 0)
			throw 'Expected unused-imports to resolve Shared through a $WS source root';

		var published = RegistryPublisher.publishedManifest(manifestPath, "deep", "1.0.0", []);
		if (published.contains(WS) || !published.contains('"../../shared/src"'))
			throw 'Expected a published manifest without $WS, got:\n$published';

		write(base, "use/apps/deep/haxeon.toml",
			'version = 1\nsourceRoots = ["src", "$WS/shared/src"]\n[package]\nname = "deep"\n');
		var resolved = new PackageResolver(new PathSourceAcquirer()).resolve(manifestPath).packages.get("deep");
		if (resolved == null
			|| !resolved.sources.exists(source -> Paths.normalize(source).endsWith("shared/src/Shared.hx")))
			throw 'Expected PackageResolver to collect sources below $WS';
	}

	static function testLintDefaults(base:String):Void {
		write(base, "lint/test.workspace.toml",
			'version = 1\n[defaults.lint]\nenable = ["no-dynamic", "no-untyped"]\n[[projects]]\npath = "pkg/haxeon.toml"\n');
		write(base, "lint/pkg/haxeon.toml", "version = 1\n");
		var path = Paths.join([base, "lint/pkg/haxeon.toml"]);
		function rules(content:String):Map<String, Bool> {
			var lint = PackageManifest.parseLint(path, content), parsed = PackageManifest.parse(path, content).lint;
			if (lint == null || parsed == null)
				throw "Expected inherited lint configuration";
			same("parse and parseLint", lint.enable, parsed.enable);
			return lint.resolveRules();
		}

		var defaults = WorkspaceManifest.load(Paths.join([base, "lint/test.workspace.toml"])).defaults;
		same("defaults.lintEnable", defaults == null ? [] : defaults.lintEnable ?? [], ["no-dynamic", "no-untyped"]);

		var bare = rules("version = 1\n");
		expectRules("no [lint]", bare, ["unused-imports", "no-dynamic", "no-untyped"], ["prefer-final"]);
		expectRules("own enable and preset",
			rules('version = 1\n[lint]\npreset = "style"\nenable = ["no-unsafe-cast", "no-dynamic"]\n'),
			["prefer-final", "no-unsafe-cast", "no-dynamic", "no-untyped"], ["unused-imports"]);
		expectRules("opt out", rules('version = 1\n[lint]\ndisable = ["no-dynamic"]\n'), [
			"no-untyped",
			"unused-imports"
		],
			["no-dynamic"]);

		// The command line reads the inherited rules, and the package's opt-out.
		var file = Paths.join([base, "lint/pkg/src/Main.hx"]);
		write(base, "lint/pkg/src/Main.hx", "class Main {\n\tpublic static var value:Dynamic = 1;\n}\n");
		if (LintCommand.run([file]) == 0)
			throw "Expected haxeon lint to apply the inherited no-dynamic rule";
		write(base, "lint/pkg/haxeon.toml", 'version = 1\n[lint]\ndisable = ["no-dynamic"]\n');
		if (LintCommand.run([file]) != 0)
			throw "Expected [lint] disable to turn the inherited no-dynamic rule off";

		// Without [defaults.lint] a package that says nothing still has no lint configuration.
		if (PackageManifest.parseLint(Paths.join([base, "ws/kits/robot/haxeon.toml"]), "version = 1\n") != null)
			throw "Expected no lint configuration without [lint] and [defaults.lint]";

		for (bad in ['enable = ["no-such-rule"]', 'preset = "no-such-preset"']) {
			write(base, "badlint/bad.workspace.toml",
				'version = 1\n[defaults.lint]\n$bad\n[[projects]]\npath = "pkg/haxeon.toml"\n');
			write(base, "badlint/pkg/haxeon.toml", "version = 1\n");
			expectUsageError('[defaults.lint] $bad', "defaults.lint",
				() -> WorkspaceManifest.load(Paths.join([base, "badlint/bad.workspace.toml"])));
		}
	}

	static function expectRules(label:String, rules:Map<String, Bool>, on:Array<String>, off:Array<String>):Void {
		for (rule in on)
			if (!rules.exists(rule))
				throw '$label: expected rule $rule to be on';
		for (rule in off)
			if (rules.exists(rule))
				throw '$label: expected rule $rule to be off';
	}

	static function same(label:String, actual:Array<String>, expected:Array<String>):Void {
		if (actual.join("\n") != expected.join("\n"))
			throw '$label: expected $expected, got $actual';
	}

	static function expectUsageError(label:String, text:String, fn:() -> Void):Void {
		if (!(expectError(label, text, fn) is UsageError))
			throw '$label: expected a usage error';
	}

	static function expectError(label:String, text:String, fn:() -> Void):Exception {
		try {
			fn();
		} catch (error:Exception) {
			if (!ValueText.of(error).contains(text))
				throw '$label: expected an error with "$text", got $error';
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
