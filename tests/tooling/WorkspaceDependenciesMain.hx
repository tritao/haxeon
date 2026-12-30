import build.WorkspaceManifest;
import compiler.core.Paths;
import platform.HostFiles;
import project.PackageManifest;
import project.PackageResolver;
import project.sources.PackageSource;
import project.sources.PathSourceAcquirer;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies workspace `[dependencies]` declaration in `*.workspace.toml` and `{ workspace = true }`
 * inheritance in package manifests:
 * - nested packages inherit local path dependencies relative to the workspace root
 * - transitive workspace dependencies resolve cleanly through `PackageResolver`
 * - `platforms` combines with `workspace = true`
 * - non-path workspace sources (registry/git) inherit unchanged
 * - nested workspaces shadow outer workspaces
 * - missing entries, outside-workspace manifests, `workspace = false`, and combined source keys fail cleanly
 */
class WorkspaceDependenciesMain {
	static function main():Void {
		var tmpRoot = Environment.variable("TMPDIR") ?? Environment.variable("TEMP") ?? "/tmp";
		var base = Paths.join([tmpRoot, "haxeon-workspace-deps-" + SystemRandom.next(0x7fffffff)]);

		write(base, "ws/test.workspace.toml", [
			'version = 1',
			'',
			'[dependencies]',
			'core_lib = { path = "core/core_lib" }',
			'mid_lib = { path = "domain/mid_lib" }',
			'ext_reg = "^1.2"',
			'',
			'[[projects]]',
			'path = "app/haxeon.toml"',
			'name = "app"',
			''
		].join("\n"));

		write(base, "ws/core/core_lib/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "core_lib"',
			''
		].join("\n"));
		write(base, "ws/core/core_lib/src/Core.hx", "class Core { public static function v():Int return 42; }\n");

		write(base, "ws/domain/mid_lib/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "mid_lib"',
			'',
			'[dependencies]',
			'core_lib = { workspace = true }',
			''
		].join("\n"));
		write(base, "ws/domain/mid_lib/src/Mid.hx",
			"class Mid { public static function v():Int return Core.v() + 1; }\n");

		var appManifestPath = Paths.join([base, "ws/app/haxeon.toml"]);
		var appContent = [
			'version = 1',
			'entry = "Main"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "app"',
			'',
			'[dependencies]',
			'mid_lib = { workspace = true, platforms = ["linux", "macos", "windows"] }',
			'ext_reg = { workspace = true }',
			''
		].join("\n");
		write(base, "ws/app/haxeon.toml", appContent);
		write(base, "ws/app/src/Main.hx", "class Main { static function main() Sys.println(Mid.v()); }\n");

		// WorkspaceManifest.load parses [dependencies].
		var ws = WorkspaceManifest.load(Paths.join([base, "ws/test.workspace.toml"]));
		if (!ws.dependencies.exists("core_lib") || !ws.dependencies.exists("mid_lib")
			|| !ws.dependencies.exists("ext_reg"))
			throw 'Expected workspace dependencies core_lib, mid_lib, ext_reg';

		// PackageManifest.parse resolves workspace = true to relative Workspace(...) paths and preserves platforms/registry.
		var appManifest = PackageManifest.parse(appManifestPath, appContent);
		var midDep = appManifest.dependencies.get("mid_lib");
		if (midDep == null)
			throw "Missing mid_lib dependency";
		switch midDep.source {
			case PackageSource.Workspace(rel):
				if (rel != "../domain/mid_lib")
					throw 'Expected relative workspace path "../domain/mid_lib", got "$rel"';
			case other:
				throw 'Expected Workspace source for mid_lib, got $other';
		}
		if (midDep.platforms.length != 3 || midDep.platforms[0] != "linux")
			throw 'Expected platforms preserved on workspace dep, got ${midDep.platforms}';

		var regDep = appManifest.dependencies.get("ext_reg");
		if (regDep == null)
			throw "Missing ext_reg dependency";
		switch regDep.source {
			case PackageSource.Registry("haxeon", "ext_reg", "^1.2"):
			case other:
				throw 'Expected Registry source for ext_reg, got $other';
		}

		// Transitive resolution through PackageResolver works without ext_reg.
		var appLocalPath = Paths.join([base, "ws/app/haxeon.local.toml"]);
		var appLocalContent = [
			'version = 1',
			'entry = "Main"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "app_local"',
			'',
			'[dependencies]',
			'mid_lib = { workspace = true }',
			''
		].join("\n");
		write(base, "ws/app/haxeon.local.toml", appLocalContent);
		var resolver = new PackageResolver(new PathSourceAcquirer());
		var resolved = resolver.resolve(appLocalPath);
		if (resolved.packages.get("core_lib") == null || resolved.packages.get("mid_lib") == null)
			throw "Expected PackageResolver to resolve transitive workspace dependencies";

		// Missing entry in workspace [dependencies] fails cleanly.
		var missingPath = Paths.join([base, "ws/missing/haxeon.toml"]);
		var missingContent =
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "missing"\n[dependencies]\nno_such = { workspace = true }\n';
		write(base, "ws/missing/haxeon.toml", missingContent);
		expectThrows("missing workspace dep", () -> PackageManifest.parse(missingPath, missingContent));

		// Nested workspace without [dependencies] shadows outer workspace.
		write(base, "ws/nested/inner.workspace.toml", 'version = 1\n[[projects]]\npath = "pkg/haxeon.toml"\n');
		var nestedPath = Paths.join([base, "ws/nested/pkg/haxeon.toml"]);
		var nestedContent =
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "pkg"\n[dependencies]\ncore_lib = { workspace = true }\n';
		write(base, "ws/nested/pkg/haxeon.toml", nestedContent);
		expectThrows("nested workspace shadow", () -> PackageManifest.parse(nestedPath, nestedContent));

		// Manifest outside any workspace fails cleanly.
		var outsidePath = Paths.join([base, "outside/haxeon.toml"]);
		var outsideContent =
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "outside"\n[dependencies]\ncore_lib = { workspace = true }\n';
		write(base, "outside/haxeon.toml", outsideContent);
		expectThrows("outside workspace", () -> PackageManifest.parse(outsidePath, outsideContent));

		// workspace = false and combined sources fail cleanly.
		var badFalse =
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "bad"\n[dependencies]\ncore_lib = { workspace = false }\n';
		expectThrows("workspace = false",
			() -> PackageManifest.parse(Paths.join([base, "ws/bad/haxeon.toml"]), badFalse));
		var badCombo =
			'version = 1\nsourceRoots = ["src"]\n[package]\nname = "bad"\n[dependencies]\ncore_lib = { workspace = true, path = "../core/core_lib" }\n';
		expectThrows("combined workspace + path",
			() -> PackageManifest.parse(Paths.join([base, "ws/bad/haxeon.toml"]), badCombo));

		// Missing workspace dependency path fails on WorkspaceManifest.load.
		write(base, "bad_ws/bad.workspace.toml", [
			'version = 1',
			'[dependencies]',
			'ghost = { path = "does/not/exist" }',
			'[[projects]]',
			'path = "pkg/haxeon.toml"',
			''
		].join("\n"));
		write(base, "bad_ws/pkg/haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n[package]\nname = "pkg"\n');
		expectThrows("missing workspace dep path", () -> WorkspaceManifest.load(Paths.join([
			base,
			"bad_ws/bad.workspace.toml"
		])));

		// workspace = true inside a workspace file itself is rejected.
		write(base, "bad_ws2/bad.workspace.toml", [
			'version = 1',
			'[dependencies]',
			'self_ref = { workspace = true }',
			'[[projects]]',
			'path = "pkg/haxeon.toml"',
			''
		].join("\n"));
		write(base, "bad_ws2/pkg/haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n[package]\nname = "pkg"\n');
		expectThrows("workspace = true in workspace file", () -> WorkspaceManifest.load(Paths.join([
			base,
			"bad_ws2/bad.workspace.toml"
		])));

		removeTree(base);
		println("PASS: workspace [dependencies] inheritance works cleanly");
	}

	static function expectThrows(label:String, fn:() -> Void):Void {
		var threw = false;
		try fn() catch (_:Exception) threw = true;
		if (!threw)
			throw 'Expected $label to throw';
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
