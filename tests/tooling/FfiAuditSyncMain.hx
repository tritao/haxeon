import build.FfiAuditSync;
import build.provider.FfiProvider;
import cli.FfiSyncCommand;
import compiler.core.InternalError;
import compiler.core.UsageError;
import compiler.ffi.AuditMain;
import compiler.ffi.hxi.HxiParser;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import project.PackageManifest;
import project.PackageManifest.FfiAuditManifest;
import project.ProjectDiscovery;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies declarative `[[ffi.audit]]` manifest parsing, recursive local C header hashing,
 * `// @hxi-inputs-sha256:` stamps, `haxeon ffi sync [--check] [--force]` topological ordering and instant
 * zero-clang skipping, and the `FfiProvider.syncProjectAudits` build hook (`--frozen-ffi` / local auto-sync).
 */
class FfiAuditSyncMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "ffi-audit-sync-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testManifestParsing();
			testRecursiveHeaderClosureAndHash(base);
			testSyncCheckTopologicalAndAutoDiscover(base);
			testBuildAutoCheckHook(base);
		} catch (e:haxe.Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: [[ffi.audit]], content-hashed .hxi stamps, haxeon ffi sync, and build auto-check work");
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
		var dir = Path.join([base, "closure"]);
		var incDir = Path.join([dir, "include"]);
		FileSystem.createDirectory(dir);
		FileSystem.createDirectory(incDir);

		var rootH = Path.join([dir, "root.h"]);
		var localH = Path.join([incDir, "local.h"]);
		var nestedH = Path.join([incDir, "nested.h"]);
		File.saveContent(nestedH, [
			'#pragma once',
			'#include "local.h" // circular include must terminate',
			'typedef struct { int32_t v; } NestedVal;',
			''
		].join("\n"));
		File.saveContent(localH, [
			'#pragma once',
			'#include <stdint.h>',
			'/* #include "commented_out.h" */',
			'// #include "also_commented.h"',
			'#include <nested.h>',
			'int32_t local_fn(NestedVal v);',
			''
		].join("\n"));
		File.saveContent(rootH, '#include "local.h"\n');

		var headers = FfiAuditSync.collectLocalHeaders(rootH, [incDir]);
		if (headers.length != 3)
			throw new Exception('expected 3 headers in recursive closure, got ${headers.length}: $headers');

		var manifest = PackageManifest.parse(Path.join([dir, "haxeon.toml"]), [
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
		var resolved = project.FfiManifest.ResolvedFfiAudit.resolve("closure", dir, Path.join([dir, "haxeon.toml"]),
			ffi.audits[0]);
		var hash1 = FfiAuditSync.computeInputHash(resolved, []);
		var hash2 = FfiAuditSync.computeInputHash(resolved, []);
		if (hash1 != hash2 || hash1.length != 64)
			throw new Exception('expected deterministic 64-hex hash, got $hash1 vs $hash2');

		// Editing a deeply nested included header changes the hash.
		File.saveContent(nestedH, [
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
		if (stripped.indexOf("@hxi-inputs-sha256") >= 0)
			throw new Exception("stripStamp did not remove stamp line");
		if (FfiAuditSync.readStamp(stripped) != null)
			throw new Exception("readStamp should return null when stamp is absent");
	}

	static function testSyncCheckTopologicalAndAutoDiscover(base:String):Void {
		var wsDir = Path.join([base, "ws"]);
		var pkgADir = Path.join([wsDir, "pkg_a"]);
		var pkgBDir = Path.join([wsDir, "pkg_b"]);
		FileSystem.createDirectory(wsDir);
		FileSystem.createDirectory(pkgADir);
		FileSystem.createDirectory(Path.join([pkgADir, "include"]));
		FileSystem.createDirectory(Path.join([pkgADir, "bindings"]));
		FileSystem.createDirectory(pkgBDir);
		FileSystem.createDirectory(Path.join([pkgBDir, "include"]));
		FileSystem.createDirectory(Path.join([pkgBDir, "bindings"]));

		var baseH = Path.join([pkgADir, "include", "base_api.h"]);
		File.saveContent(baseH, [
			'#pragma once',
			'#include <stdint.h>',
			'typedef struct BasePoint {',
			'  int32_t x;',
			'  int32_t y;',
			'} BasePoint;',
			'int32_t base_sum(BasePoint p);',
			''
		].join("\n"));
		File.saveContent(Path.join([pkgADir, "haxeon.toml"]), [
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

		var derivedH = Path.join([pkgBDir, "include", "derived_api.h"]);
		File.saveContent(derivedH, [
			'#pragma once',
			'#include "base_api.h"',
			'int32_t derived_scale(BasePoint p, int32_t factor);',
			''
		].join("\n"));
		// Note: pkg_b omits `dependencyHxi` — FfiAuditSync auto-discovers pkg_a's output via `depends = ["BaseApi"]`!
		File.saveContent(Path.join([pkgBDir, "haxeon.toml"]), [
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
				if (StringTools.startsWith(arg, "--interface="))
					runOrder.push(arg.substr(12));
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

		var baseHxiPath = Path.join([pkgADir, "bindings", "base_api.hxi"]);
		var derivedHxiPath = Path.join([pkgBDir, "bindings", "derived_api.hxi"]);
		var baseHxi = File.getContent(baseHxiPath);
		var derivedHxi = File.getContent(derivedHxiPath);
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
		File.saveContent(baseH, [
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
		if (File.getContent(baseHxiPath).indexOf("z: i32") < 0)
			throw new Exception("expected regenerated base_api.hxi to contain new field z");

		// 5. `--force` regenerates even when up-to-date.
		auditCalls = 0;
		if (FfiSyncCommand.run(["--force", "--project", pkgBDir], runner) != 0 || auditCalls != 2)
			throw new Exception('expected --force to regenerate all 2 entries, got $auditCalls calls');

		// 6. `--workspace` mode discovers workspace projects.
		var wsFile = Path.join([wsDir, "demo.workspace.toml"]);
		File.saveContent(wsFile, [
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
		var projDir = Path.join([base, "build-hook"]);
		FileSystem.createDirectory(projDir);
		FileSystem.createDirectory(Path.join([projDir, "src"]));
		FileSystem.createDirectory(Path.join([projDir, "include"]));
		FileSystem.createDirectory(Path.join([projDir, "bindings"]));

		var headerPath = Path.join([projDir, "include", "hook.h"]);
		var hxiPath = Path.join([projDir, "bindings", "hook.hxi"]);
		var manifestPath = Path.join([projDir, "haxeon.toml"]);
		File.saveContent(headerPath, [
			'#pragma once',
			'#include <stdint.h>',
			'int32_t hook_add(int32_t a, int32_t b);',
			''
		].join("\n"));
		File.saveContent(Path.join([projDir, "src", "Main.hx"]), "class Main { static function main() {} }\n");
		File.saveContent(manifestPath, [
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
		File.saveContent(headerPath, [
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
			threwFrozen = e.message.indexOf("stale") >= 0 && e.message.indexOf("haxeon ffi sync") >= 0;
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
		if (File.getContent(hxiPath).indexOf("hook_sub") < 0)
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
			if (e.message.indexOf(expectedFragment) < 0)
				throw new Exception('expected UsageError containing "$expectedFragment", got: ${e.message}');
			return;
		}
		throw new Exception('expected UsageError containing "$expectedFragment", but call succeeded');
	}
}
