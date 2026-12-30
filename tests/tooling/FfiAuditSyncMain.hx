import build.FfiAuditSync;
import build.provider.FfiProvider;
import cli.FfiSyncCommand;
import cli.ffi.AuditMain;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.ffi.hxi.HxiParser;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.PackageManifest;
import project.PackageManifest.FfiAuditManifest;
import project.ProjectDiscovery;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * Verifies declarative `[[ffi.audit]]` manifest parsing, recursive local C header hashing,
 * `// @hxi-inputs-sha256:` stamps, `haxeon ffi sync [--check] [--force]` topological ordering and instant
 * zero-clang skipping, input hashes that do not depend on which directories are symlinks, and the `FfiProvider.syncProjectAudits` build hook (`--frozen-ffi` / local auto-sync).
 */
class FfiAuditSyncMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "ffi-audit-sync-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testManifestParsing();
			testRecursiveHeaderClosureAndHash(base);
			testSymlinkedDependencyHash(base);
			testSyncCheckTopologicalAndAutoDiscover(base);
			testBuildAutoCheckHook(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: [[ffi.audit]], content-hashed .hxi stamps, haxeon ffi sync, and build auto-check work");
	}

	static function testManifestParsing():Void {
		var manifest = PackageManifest.parse("demo/haxeon.toml", [
			'version = 1',
			'[package]',
			'name = "demo"',
			'[ffi]',
			'interfaces = ["bindings/a.hxi", "bindings/b.hxi"]',
			'',
			'[[ffi.audit]]',
			'header = "bindings/a_import.h"',
			'output = "bindings/a.hxi"',
			'library = "demo_a"',
			'interface = "DemoA"',
			'includes = ["include"]',
			'defines = ["DEMO_ABI=1"]',
			'',
			'[[ffi.audit]]',
			'header = "bindings/b_import.h"',
			'output = "bindings/b.hxi"',
			'library = "demo_b"',
			'interface = "DemoB"',
			'profile = "portable-abi64"',
			'targets = ["x86_64-linux-gnu", "x86_64-w64-windows-gnu"]',
			'depends = ["DemoA"]',
			'dependencyHxi = ["bindings/a.hxi"]',
			'excludeHeaders = ["include/a.h"]',
			'sourceLabel = "demo/bindings/b_import.h"',
			''
		].join("\n"));
		if (manifest.ffi == null || manifest.ffi.audits.length != 2)
			throw new Exception("expected 2 [[ffi.audit]] entries");
		var first = manifest.ffi.audits[0],
			second = manifest.ffi.audits[1];
		if (first.profile != "portable" || first.targets.length != FfiAuditManifest.DEFAULT_TARGETS_PORTABLE.length)
			throw new Exception("expected default portable profile and 6 targets");
		if (first.defines.length != 1 || first.defines[0] != "DEMO_ABI=1")
			throw new Exception("expected defines to be parsed");
		if (second.profile != "portable-abi64" || second.targets.length != 2)
			throw new Exception("expected explicit profile and 2 targets");
		if (second.depends.join(",") != "DemoA" || second.dependencyHxi.join(",") != "bindings/a.hxi")
			throw new Exception("expected depends and dependencyHxi to be parsed");
		if (second.sourceLabel != "demo/bindings/b_import.h")
			throw new Exception("expected sourceLabel to be parsed");

		// Audit-only [ffi] section (no interfaces/imports/projections) is also valid.
		var auditOnly = PackageManifest.parse("only/haxeon.toml", [
			'version = 1',
			'[[ffi.audit]]',
			'header = "a.h"',
			'output = "a.hxi"',
			''
		].join("\n"));
		if (auditOnly.ffi == null || auditOnly.ffi.audits.length != 1)
			throw new Exception("expected audit-only [ffi] section to parse");

		// Validation errors.
		expectUsageError(() -> PackageManifest.parse("bad/haxeon.toml",
			'version = 1\n[[ffi.audit]]\nheader = "a.h"\noutput = "a.hxi"\nunknownKey = 1\n'),
			"unknown setting");
		expectUsageError(() -> PackageManifest.parse("bad/haxeon.toml",
			'version = 1\n[[ffi.audit]]\nheader = "a.h"\noutput = "a.hxi"\nprofile = "bogus"\n'),
			"profile");
		expectUsageError(() -> PackageManifest.parse("bad/haxeon.toml",
			'version = 1\n[[ffi.audit]]\nheader = "a.h"\noutput = "a.hxi"\ntargets = ["x86_64-linux-gnu"]\n'),
			"at least 2");
		expectUsageError(() -> PackageManifest.parse("bad/haxeon.toml",
			'version = 1\n[[ffi.audit]]\nheader = "a.h"\noutput = "same.hxi"\n[[ffi.audit]]\nheader = "b.h"\noutput = "same.hxi"\n'),
			"duplicates output");
	}

	static function testRecursiveHeaderClosureAndHash(base:String):Void {
		var dir = Paths.join([base, "closure"]);
		var incDir = Paths.join([dir, "include"]);
		HostFiles.createDirectory(dir);
		HostFiles.createDirectory(incDir);

		var rootH = Paths.join([dir, "root.h"]);
		var localH = Paths.join([incDir, "local.h"]);
		var nestedH = Paths.join([incDir, "nested.h"]);
		HostFiles.writeText(nestedH, [
			'#pragma once',
			'#include "local.h" // circular include must terminate',
			'typedef struct { int32_t v; } NestedVal;',
			''
		].join("\n"));
		HostFiles.writeText(localH, [
			'#pragma once',
			'#include <stdint.h>',
			'/* #include "commented_out.h" */',
			'// #include "also_commented.h"',
			'#include <nested.h>',
			'int32_t local_fn(NestedVal v);',
			''
		].join("\n"));
		HostFiles.writeText(rootH, '#include "local.h"\n');

		var headers = FfiAuditSync.collectLocalHeaders(rootH, [incDir]);
		if (headers.length != 3)
			throw new Exception('expected 3 headers in recursive closure, got ${headers.length}: $headers');

		var manifest = PackageManifest.parse(Paths.join([dir, "haxeon.toml"]), [
			'version = 1',
			'[[ffi.audit]]',
			'header = "root.h"',
			'output = "out.hxi"',
			'includes = ["include"]',
			''
		].join("\n"));
		var ffi = manifest.ffi;
		if (ffi == null || ffi.audits.length != 1)
			throw new Exception("expected 1 [[ffi.audit]] entry in closure fixture");
		var resolved = project.FfiManifest.ResolvedFfiAudit.resolve("closure", dir, Paths.join([dir, "haxeon.toml"]),
			ffi.audits[0]);
		var hash1 = FfiAuditSync.computeInputHash(resolved, []);
		var hash2 = FfiAuditSync.computeInputHash(resolved, []);
		if (hash1 != hash2 || hash1.byteLength() != 64)
			throw new Exception('expected deterministic 64-hex hash, got $hash1 vs $hash2');

		// Editing a deeply nested included header changes the hash.
		HostFiles.writeText(nestedH, [
			'#pragma once',
			'#include "local.h"',
			'typedef struct { int32_t v; int32_t w; } NestedVal;',
			''
		].join("\n"));
		var hash3 = FfiAuditSync.computeInputHash(resolved, []);
		if (hash3 == hash1)
			throw new Exception("expected nested header edit to change input SHA-256");

		// Stamp read / strip round-trip.
		var sampleHxi = '// Generated by Haxeon from root.h for portable. Do not edit.\n'
			+ '// @hxi-inputs-sha256: $hash3\n'
			+ 'interface Root @target("portable") {\n}\n';
		if (FfiAuditSync.readStamp(sampleHxi) != hash3)
			throw new Exception("readStamp did not recover embedded hash");
		var stripped = FfiAuditSync.stripStamp(sampleHxi);
		if (stripped.contains("@hxi-inputs-sha256"))
			throw new Exception("stripStamp did not remove stamp line");
		if (FfiAuditSync.readStamp(stripped) != null)
			throw new Exception("readStamp should return null when stamp is absent");
	}

	/**
	 * A workspace whose dependency directory is a symlink (a worktree that shares a submodule's checkout) hashes its audits as one
	 * that holds the directory itself, both as `haxeon ffi sync` and as the build hook plan them.
	 */
	static function testSymlinkedDependencyHash(base:String):Void {
		if (HostSystem.systemName() == "Windows")
			return;
		var realRoot = Paths.join([base, "links", "real", "ws"]),
			linkedRoot = Paths.join([base, "links", "linked", "ws"]),
			// Neither as deep as the link nor under the same names, so a path that follows the link cannot look the same.
			target = Paths.join([base, "links", "elsewhere", "other", "checkout"]),
			link = Paths.join([linkedRoot, "dep"]);
		writeLinkedWorkspace(realRoot, Paths.join([realRoot, "dep"]));
		writeLinkedWorkspace(linkedRoot, target);
		if (ProcessStatus.run("ln", ["-s", target, link]) != 0)
			throw new Exception('could not link $link');

		var expected = auditHashes(realRoot);
		for (planned in ["ffi sync", "build hook"]) {
			var real = expected.get(planned) ?? "", linked = auditHashes(linkedRoot).get(planned) ?? "";
			if (!real.contains("App=") || !real.contains("Kit=") || real != expected.get("ffi sync"))
				throw new Exception('$planned: expected one hash for App and one for Kit in every plan, got:\n$real');
			if (linked != real)
				throw new Exception('$planned: a symlinked dependency changed the hashes:\n$linked\nnot:\n$real');
		}

		// The stamps of the workspace with the real directory are up to date in the linked one.
		for (hash in (expected.get("ffi sync") ?? "").split("\n")) {
			var parts = hash.split("="),
				output = Paths.join([linkedRoot, parts[0] == "App" ? "app/app.hxi" : "dep/packages/kit/kit.hxi"]);
			HostFiles.writeText(output,
				FfiAuditSync.STAMP_PREFIX + parts[1] + "\n" + FfiAuditSync.stripStamp(HostFiles.readText(output)));
		}
		var check = ["--check", "--workspace", Paths.join([linkedRoot, "demo.workspace.toml"])];
		if (FfiSyncCommand.run(check, _ -> 1) != 0)
			throw new Exception("expected the real workspace's stamps to be up to date in the linked one");

		// The bytes are read through the link.
		HostFiles.writeText(Paths.join([target, "vendor/native/include/version.h"]), "#define VERSION 2\n");
		if (auditHashes(linkedRoot).get("ffi sync") == expected.get("ffi sync"))
			throw new Exception("expected an edit behind the symlink to change the hashes");
		if (FfiSyncCommand.run(check, _ -> 1) != 1)
			throw new Exception("expected an edit behind the symlink to make the stamps stale");
		HostFiles.deleteFile(link);
	}

	/** The input hash of each audit of the workspace at `root`, as `INTERFACE=HASH` lines, by what planned them. */
	static function auditHashes(root:String):Map<String, String> {
		var discovered = FfiAuditSync.discoverFromWorkspace(Paths.join([root, "demo.workspace.toml"])),
			project = ProjectDiscovery.discover(Paths.join([root, "app", "haxeon.toml"]));
		return [for (planned in [
			{name: "ffi sync", audits: FfiAuditSync.plan(discovered)},
			{name: "build hook", audits: FfiAuditSync.planFromResolvedProjects([project])}
		])
			planned.name => [for (item in planned.audits) {
				// Named in the manifest and found by its interface, the dependency is still one file.
				if (item.dependencyHxi.length != (item.audit.interfaceName() == "App" ? 1 : 0))
					throw new Exception('${planned.name}: unexpected dependencies ${item.dependencyHxi}');
				item.audit.interfaceName() + "=" + FfiAuditSync.computeInputHash(item.audit,
					item.dependencyHxi);
			}].join("\n")];
	}

	/** Writes a workspace of one project at `root`, and at `dependency` the checkout it reaches as its `dep` directory. */
	static function writeLinkedWorkspace(root:String, dependency:String):Void {
		for (directory in [
			Paths.join([root, "app/src"]),
			Paths.join([dependency, "vendor/native/include/detail"]),
			Paths.join([dependency, "packages/kit/src"])
		])
			HostFiles.createDirectory(directory);
		HostFiles.writeText(Paths.join([root, "demo.workspace.toml"]), '[[projects]]\npath = "app/haxeon.toml"\n');
		HostFiles.writeText(Paths.join([root, "app/haxeon.toml"]), [
			'[package]',
			'name = "app"',
			'[dependencies]',
			'kit = { path = "../dep/packages/kit" }',
			'[[ffi.audit]]',
			'header = "app.h"',
			'output = "app.hxi"',
			'interface = "App"',
			'includes = ["../dep/vendor/native/include"]',
			'excludeHeaders = ["../dep/vendor/native/include/native.h"]',
			'depends = ["Kit"]',
			'dependencyHxi = ["../dep/packages/kit/kit.hxi"]',
			''
		].join("\n"));
		HostFiles.writeText(Paths.join([root, "app/app.h"]),
			'#include <native.h>\n#include "../dep/vendor/direct.h"\nint app_value(void);\n');
		HostFiles.writeText(Paths.join([root, "app/app.hxi"]), 'interface App @target("portable") {\n}\n');
		HostFiles.writeText(Paths.join([dependency, "vendor/direct.h"]), "int direct_value(void);\n");
		var include = Paths.join([dependency, "vendor/native/include"]);
		HostFiles.writeText(Paths.join([include, "native.h"]), '#include "detail/types.h"\nint native_value(void);\n');
		HostFiles.writeText(Paths.join([include, "detail/types.h"]),
			'#include "../version.h"\ntypedef int native_t;\n');
		HostFiles.writeText(Paths.join([include, "version.h"]), "#define VERSION 1\n");
		HostFiles.writeText(Paths.join([dependency, "packages/kit/haxeon.toml"]), [
			'[package]',
			'name = "kit"',
			'[ffi]',
			'interfaces = ["kit.hxi"]',
			'[[ffi.audit]]',
			'header = "../../vendor/native/include/native.h"',
			'output = "kit.hxi"',
			'interface = "Kit"',
			''
		].join("\n"));
		HostFiles.writeText(Paths.join([dependency, "packages/kit/kit.hxi"]),
			'interface Kit @target("portable") {\n}\n');
	}

	static function testSyncCheckTopologicalAndAutoDiscover(base:String):Void {
		var wsDir = Paths.join([base, "ws"]);
		var pkgADir = Paths.join([wsDir, "pkg_a"]);
		var pkgBDir = Paths.join([wsDir, "pkg_b"]);
		HostFiles.createDirectory(wsDir);
		HostFiles.createDirectory(pkgADir);
		HostFiles.createDirectory(Paths.join([pkgADir, "include"]));
		HostFiles.createDirectory(Paths.join([pkgADir, "bindings"]));
		HostFiles.createDirectory(pkgBDir);
		HostFiles.createDirectory(Paths.join([pkgBDir, "include"]));
		HostFiles.createDirectory(Paths.join([pkgBDir, "bindings"]));

		var baseH = Paths.join([pkgADir, "include", "base_api.h"]);
		HostFiles.writeText(baseH, [
			'#pragma once',
			'#include <stdint.h>',
			'typedef struct BasePoint {',
			'  int32_t x;',
			'  int32_t y;',
			'} BasePoint;',
			'int32_t base_sum(BasePoint p);',
			''
		].join("\n"));
		HostFiles.writeText(Paths.join([pkgADir, "haxeon.toml"]), [
			'version = 1',
			'[package]',
			'name = "pkg_a"',
			'[ffi]',
			'interfaces = ["bindings/base_api.hxi"]',
			'[[ffi.audit]]',
			'header = "include/base_api.h"',
			'output = "bindings/base_api.hxi"',
			'library = "base_api"',
			'interface = "BaseApi"',
			'profile = "portable"',
			'targets = ["x86_64-linux-gnu", "x86_64-w64-windows-gnu", "wasm32-unknown-wasi"]',
			'includes = ["include"]',
			''
		].join("\n"));

		var derivedH = Paths.join([pkgBDir, "include", "derived_api.h"]);
		HostFiles.writeText(derivedH, [
			'#pragma once',
			'#include "base_api.h"',
			'int32_t derived_scale(BasePoint p, int32_t factor);',
			''
		].join("\n"));
		// Note: pkg_b omits `dependencyHxi` — FfiAuditSync auto-discovers pkg_a's output via `depends = ["BaseApi"]`!
		HostFiles.writeText(Paths.join([pkgBDir, "haxeon.toml"]), [
			'version = 1',
			'[package]',
			'name = "pkg_b"',
			'[dependencies]',
			'pkg_a = { path = "../pkg_a" }',
			'[ffi]',
			'interfaces = ["bindings/derived_api.hxi"]',
			'[[ffi.audit]]',
			'header = "include/derived_api.h"',
			'output = "bindings/derived_api.hxi"',
			'library = "derived_api"',
			'interface = "DerivedApi"',
			'profile = "portable"',
			'targets = ["x86_64-linux-gnu", "x86_64-w64-windows-gnu", "wasm32-unknown-wasi"]',
			'depends = ["BaseApi"]',
			'includes = ["include", "../pkg_a/include"]',
			'excludeHeaders = ["../pkg_a/include/base_api.h"]',
			''
		].join("\n"));

		var auditCalls = 0;
		var runOrder:Array<String> = [];
		var runner = (args:Array<String>) -> {
			auditCalls++;
			for (arg in args)
				if (arg.startsWith("--interface="))
					runOrder.push(arg.removePrefix("--interface="));
			return AuditMain.run(args);
		};

		// 1. `--check` fails before initial generation without calling clang.
		var checkMissing = FfiSyncCommand.run(["--check", "--project", pkgBDir], runner);
		if (checkMissing != 1)
			throw new Exception('expected --check to fail on missing .hxi, got $checkMissing');
		if (auditCalls != 0)
			throw new Exception('expected --check to invoke 0 audits, got $auditCalls');

		// 2. Initial `sync` generates pkg_a BEFORE pkg_b (topological order) with stamps.
		var syncFirst = FfiSyncCommand.run(["--project", pkgBDir], runner);
		if (syncFirst != 0)
			throw new Exception('expected initial ffi sync to succeed, got $syncFirst');
		if (auditCalls != 2 || runOrder.join(",") != "BaseApi,DerivedApi")
			throw new Exception('expected BaseApi then DerivedApi, got $runOrder ($auditCalls calls)');

		var baseHxiPath = Paths.join([pkgADir, "bindings", "base_api.hxi"]);
		var derivedHxiPath = Paths.join([pkgBDir, "bindings", "derived_api.hxi"]);
		var baseHxi = HostFiles.readText(baseHxiPath);
		var derivedHxi = HostFiles.readText(derivedHxiPath);
		if (FfiAuditSync.readStamp(baseHxi) == null || FfiAuditSync.readStamp(derivedHxi) == null)
			throw new Exception("expected both generated .hxi files to contain @hxi-inputs-sha256 stamps");
		// Verify HxiParser parses stamped .hxi files cleanly.
		var parsedBase = HxiParser.parse(baseHxiPath, baseHxi);
		var parsedDerived = HxiParser.parse(derivedHxiPath, derivedHxi);
		if (parsedBase.name != "BaseApi" || parsedDerived.name != "DerivedApi")
			throw new Exception("HxiParser failed to parse stamped .hxi files");

		// 3. Second `sync` AND `--check` skip clang completely (0 audit calls!).
		auditCalls = 0;
		if (FfiSyncCommand.run(["--project", pkgBDir], runner) != 0 || auditCalls != 0)
			throw new Exception('expected fresh sync to skip clang completely, got $auditCalls calls');
		if (FfiSyncCommand.run(["--check", "--project", pkgBDir], runner) != 0 || auditCalls != 0)
			throw new Exception('expected fresh --check to pass with 0 clang calls, got $auditCalls calls');

		// 4. Editing a header triggers `--check` failure (0 clang calls) and incremental regeneration on `sync`.
		HostFiles.writeText(baseH, [
			'#pragma once',
			'#include <stdint.h>',
			'typedef struct BasePoint {',
			'  int32_t x;',
			'  int32_t y;',
			'  int32_t z;',
			'} BasePoint;',
			'int32_t base_sum(BasePoint p);',
			''
		].join("\n"));
		auditCalls = 0;
		if (FfiSyncCommand.run(["--check", "--project", pkgBDir], runner) != 1 || auditCalls != 0)
			throw new Exception("expected --check to fail on stale header without calling clang");

		runOrder = [];
		if (FfiSyncCommand.run(["--project", pkgBDir], runner) != 0)
			throw new Exception("expected sync after header edit to succeed");
		if (runOrder.join(",") != "BaseApi,DerivedApi")
			throw new Exception('expected BaseApi then DerivedApi to regenerate after ABI change, got $runOrder');
		if (!HostFiles.readText(baseHxiPath).contains("z: i32"))
			throw new Exception("expected regenerated base_api.hxi to contain new field z");

		// 5. `--force` regenerates even when up-to-date.
		auditCalls = 0;
		if (FfiSyncCommand.run(["--force", "--project", pkgBDir], runner) != 0 || auditCalls != 2)
			throw new Exception('expected --force to regenerate all 2 entries, got $auditCalls calls');

		// 6. `--workspace` mode discovers workspace projects.
		var wsFile = Paths.join([wsDir, "demo.workspace.toml"]);
		HostFiles.writeText(wsFile, [
			'version = 1',
			'[[projects]]',
			'path = "pkg_b/haxeon.toml"',
			'name = "pkg_b"',
			''
		].join("\n"));
		auditCalls = 0;
		if (FfiSyncCommand.run(["--check", "--workspace", wsFile], runner) != 0 || auditCalls != 0)
			throw new Exception("expected --workspace --check to pass with 0 clang calls");
	}

	static function testBuildAutoCheckHook(base:String):Void {
		var projDir = Paths.join([base, "build-hook"]);
		HostFiles.createDirectory(projDir);
		HostFiles.createDirectory(Paths.join([projDir, "src"]));
		HostFiles.createDirectory(Paths.join([projDir, "include"]));
		HostFiles.createDirectory(Paths.join([projDir, "bindings"]));

		var headerPath = Paths.join([projDir, "include", "hook.h"]);
		var hxiPath = Paths.join([projDir, "bindings", "hook.hxi"]);
		var manifestPath = Paths.join([projDir, "haxeon.toml"]);
		HostFiles.writeText(headerPath, [
			'#pragma once',
			'#include <stdint.h>',
			'int32_t hook_add(int32_t a, int32_t b);',
			''
		].join("\n"));
		HostFiles.writeText(Paths.join([projDir, "src", "Main.hx"]), "class Main { static function main() {} }\n");
		HostFiles.writeText(manifestPath, [
			'version = 1',
			'entry = "Main"',
			'[package]',
			'name = "hook_pkg"',
			'[ffi]',
			'interfaces = ["bindings/hook.hxi"]',
			'[[ffi.audit]]',
			'header = "include/hook.h"',
			'output = "bindings/hook.hxi"',
			'library = "hook_lib"',
			'interface = "HookNative"',
			'profile = "portable"',
			'targets = ["x86_64-linux-gnu", "x86_64-w64-windows-gnu", "wasm32-unknown-wasi"]',
			'includes = ["include"]',
			''
		].join("\n"));

		// Generate initial stamped `.hxi`.
		if (FfiSyncCommand.run(["--project", projDir], args -> AuditMain.run(args)) != 0)
			throw new Exception("initial sync failed for build-hook fixture");

		var resolved = ProjectDiscovery.discover(manifestPath);

		// 1. Fresh tree: 0 clang calls even when clangAvailable is false!
		var calls = 0;
		FfiProvider.syncProjectAudits(resolved, true, args -> {
			calls++;
			return AuditMain.run(args);
		}, null, true, () -> false);
		if (calls != 0)
			throw new Exception('expected 0 audit calls on fresh tree, got $calls');

		// 2. Edit header -> frozen mode fails fast!
		HostFiles.writeText(headerPath, [
			'#pragma once',
			'#include <stdint.h>',
			'int32_t hook_add(int32_t a, int32_t b);',
			'int32_t hook_sub(int32_t a, int32_t b);',
			''
		].join("\n"));
		var threwFrozen = false;
		try {
			FfiProvider.syncProjectAudits(resolved, true, args -> {
				calls++;
				return AuditMain.run(args);
			}, null, true, () -> true);
		} catch (e:InternalError) {
			threwFrozen = e.message.contains("stale") && e.message.contains("haxeon ffi sync");
		}
		if (!threwFrozen || calls != 0)
			throw new Exception("expected --frozen-ffi to fail fast without invoking clang");

		// 3. Stale tree without clang when .hxi exists -> warns cleanly and does not throw.
		FfiProvider.syncProjectAudits(resolved, false, args -> {
			calls++;
			return AuditMain.run(args);
		}, null, true, () -> false);
		if (calls != 0)
			throw new Exception("expected 0 audit calls when clang is unavailable");

		// 4. Stale tree locally with clang -> automatically regenerates only the stale entry!
		FfiProvider.syncProjectAudits(resolved, false, args -> {
			calls++;
			return AuditMain.run(args);
		}, null, true, () -> true);
		if (calls != 1)
			throw new Exception('expected 1 automatic regeneration call, got $calls');
		if (!HostFiles.readText(hxiPath).contains("hook_sub"))
			throw new Exception("expected auto-regenerated .hxi to include hook_sub");

		// 5. Subsequent build hook is instant again (0 calls).
		calls = 0;
		FfiProvider.syncProjectAudits(resolved, true, args -> {
			calls++;
			return AuditMain.run(args);
		}, null, true, () -> false);
		if (calls != 0)
			throw new Exception("expected 0 audit calls after automatic regeneration");
	}

	static function expectUsageError(fn:() -> Void, expectedFragment:String):Void {
		try {
			fn();
		} catch (e:UsageError) {
			if (!e.message.contains(expectedFragment))
				throw new Exception('expected UsageError containing "$expectedFragment", got: ${e.message}');
			return;
		}
		throw new Exception('expected UsageError containing "$expectedFragment", but call succeeded');
	}
}
