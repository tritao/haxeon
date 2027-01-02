import build.WorkspaceManifest;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.PackageManifest;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies workspace `[defaults]` inheritance when loading `haxeon.toml` manifests:
 * - omitted `warningsAsErrors`, `nullSafety`, `scopeSourceRoots`, and `target` inherit from the nearest enclosing workspace file
 * - explicit values in a package manifest override workspace defaults
 * - nested workspaces without `[defaults]` shadow outer workspaces
 * - manifests outside any workspace keep standard Haxeon defaults
 */
class WorkspaceDefaultsMain {
	static function main():Void {
		var tmpRoot = Environment.variable("TMPDIR") ?? Environment.variable("TEMP") ?? "/tmp";
		var base = Paths.join([tmpRoot, "haxeon-workspace-defaults-" + SystemRandom.next(0x7fffffff)]);

		write(base, "ws/test.workspace.toml", [
			'version = 1',
			'',
			'[defaults]',
			'warningsAsErrors = true',
			'nullSafety = "strict-threaded"',
			'scopeSourceRoots = false',
			'',
			'[[projects]]',
			'path = "pkg_inherit/haxeon.toml"',
			'name = "pkg_inherit"',
			''
		].join("\n"));

		// Package omitting fields inherits all workspace defaults.
		var inheritPath = Paths.join([base, "ws/pkg_inherit/haxeon.toml"]);
		var inheritContent = 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "pkg_inherit"\n';
		write(base, "ws/pkg_inherit/haxeon.toml", inheritContent);

		var ws = WorkspaceManifest.load(Paths.join([base, "ws/test.workspace.toml"]));
		if (ws.defaults == null || ws.defaults.warningsAsErrors != true
			|| ws.defaults.nullSafety != NullSafetyMode.StrictThreaded || ws.defaults.scopeSourceRoots != false)
			throw 'Unexpected parsed WorkspaceManifest.defaults: ${ws.defaults}';

		var inherited = PackageManifest.parse(inheritPath, inheritContent);
		if (!inherited.warningsAsErrors || inherited.nullSafety != NullSafetyMode.StrictThreaded
			|| inherited.scopeSourceRoots != false)
			throw 'Expected inherited defaults (werr=true, ns=StrictThreaded, scope=false), got '
				+ '(werr=${inherited.warningsAsErrors}, ns=${inherited.nullSafety}, scope=${inherited.scopeSourceRoots})';

		// Package explicitly overriding fields wins over workspace defaults.
		var overridePath = Paths.join([base, "ws/pkg_override/haxeon.toml"]);
		var overrideContent = [
			'version = 1',
			'sourceRoots = ["src"]',
			'warningsAsErrors = false',
			'nullSafety = "strict"',
			'scopeSourceRoots = true',
			'',
			'[package]',
			'name = "pkg_override"',
			''
		].join("\n");
		write(base, "ws/pkg_override/haxeon.toml", overrideContent);
		var overridden = PackageManifest.parse(overridePath, overrideContent);
		if (overridden.warningsAsErrors || overridden.nullSafety != NullSafetyMode.Strict
			|| !overridden.scopeSourceRoots)
			throw 'Expected explicit overrides (werr=false, ns=Strict, scope=true), got '
				+ '(werr=${overridden.warningsAsErrors}, ns=${overridden.nullSafety}, scope=${overridden.scopeSourceRoots})';

		// A directory anyone may write to (/tmp) is no one's workspace: its files configure no build.
		if (HostSystem.systemName() != "Windows") {
			write(base, "shared/planted.workspace.toml", 'version = 1\n[defaults]\nwarningsAsErrors = true\n');
			write(base, "shared/pkg/haxeon.toml", "version = 1\n" + '\n[package]\nname = "pkg"\n');
			var shared = Paths.join([base, "shared"]), sharedPkg = Paths.join([shared, "pkg/haxeon.toml"]);
			if (ProcessStatus.run("chmod", ["1777", shared]) != 0)
				throw "Cannot mark the shared directory fixture";
			if (PackageManifest.workspaceFileOf(sharedPkg) != null)
				throw "Expected a workspace file in a shared directory to be ignored";
			if (ProcessStatus.run("chmod", ["755", shared]) != 0 || PackageManifest.workspaceFileOf(sharedPkg) == null)
				throw "Expected the workspace file of an ordinary directory to be found";
		}

		// `target` is inherited, and set by the manifest that names one, `host` too.
		var targetWs = 'version = 1\n[defaults]\ntarget = "wasm-gc"\n[[projects]]\npath = "pkg/haxeon.toml"\n',
			targetPath = Paths.join([base, "target_ws/pkg/haxeon.toml"]),
			targetContent = '\n[package]\nname = "pkg"\n';
		write(base, "target_ws/target.workspace.toml", targetWs);
		write(base, "target_ws/pkg/haxeon.toml", "version = 1\n" + targetContent);
		var targetDefaults = WorkspaceManifest.load(Paths.join([base, "target_ws/target.workspace.toml"])).defaults;
		if (targetDefaults == null || targetDefaults.target != "wasm-gc")
			throw 'Expected [defaults] target to be parsed, got $targetDefaults';
		if (PackageManifest.parse(targetPath, "version = 1\n" + targetContent).target != "wasm-gc")
			throw "Expected an omitted target to inherit [defaults] target";
		if (PackageManifest.parse(targetPath, 'version = 1\ntarget = "host"\n' + targetContent).target != "host")
			throw "Expected an explicit target to override [defaults] target";
		if (inherited.target != "host")
			throw 'Expected target to default to host without [defaults] target, got ${inherited.target}';
		// A manifest's `version` is its own format's: it may be left out anywhere, and no workspace has to state it.
		if (PackageManifest.parse(targetPath, targetContent).version != 1)
			throw "Expected an omitted version to mean version 1";
		write(base, "bad_target/bad.workspace.toml", targetWs.replace("wasm-gc", "toaster"));
		write(base, "bad_target/pkg/haxeon.toml", targetContent);
		var targetError = "";
		try
			WorkspaceManifest.load(Paths.join([base, "bad_target/bad.workspace.toml"]))
		catch (error:Exception)
			targetError = error.message;
		if (!targetError.contains('invalid target "toaster"'))
			throw 'Expected an invalid [defaults] target to be refused, got "$targetError"';

		// Nested workspace without [defaults] shadows outer workspace.
		write(base, "ws/nested/inner.workspace.toml", [
			'version = 1',
			'',
			'[[projects]]',
			'path = "pkg/haxeon.toml"',
			'name = "pkg"',
			''
		].join("\n"));
		var nestedPath = Paths.join([base, "ws/nested/pkg/haxeon.toml"]);
		var nestedContent = 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "pkg"\n';
		write(base, "ws/nested/pkg/haxeon.toml", nestedContent);
		var nested = PackageManifest.parse(nestedPath, nestedContent);
		if (nested.warningsAsErrors || nested.nullSafety != NullSafetyMode.Strict || !nested.scopeSourceRoots)
			throw 'Expected nested workspace without [defaults] to use standard defaults, got '
				+ '(werr=${nested.warningsAsErrors}, ns=${nested.nullSafety}, scope=${nested.scopeSourceRoots})';

		// Manifest outside any workspace uses standard defaults.
		var outsidePath = Paths.join([base, "outside/haxeon.toml"]);
		var outsideContent = 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "outside"\n';
		write(base, "outside/haxeon.toml", outsideContent);
		var outside = PackageManifest.parse(outsidePath, outsideContent);
		if (outside.warningsAsErrors || outside.nullSafety != NullSafetyMode.Strict || !outside.scopeSourceRoots)
			throw 'Expected outside manifest to use standard defaults, got '
				+ '(werr=${outside.warningsAsErrors}, ns=${outside.nullSafety}, scope=${outside.scopeSourceRoots})';

		// Legacy *.workspace.json files are ignored; one *.workspace.toml configures defaults and two name no workspace.
		var werr = 'version = 1\n\n[defaults]\nwarningsAsErrors = true\n',
			choicePath = Paths.join([base, "choice/pkg/haxeon.toml"]);
		write(base, "choice/a.workspace.json", '{"version": 1, "defaults": {"warningsAsErrors": true}}');
		if (PackageManifest.parse(choicePath, outsideContent).warningsAsErrors)
			throw "Expected a legacy *.workspace.json file to be ignored";
		write(base, "choice/m.workspace.toml", werr);
		if (!PackageManifest.parse(choicePath, outsideContent).warningsAsErrors)
			throw "Expected the *.workspace.toml file to configure defaults";
		write(base, "choice/b.workspace.toml", werr);
		if (PackageManifest.parse(choicePath, outsideContent).warningsAsErrors)
			throw "Expected two *.workspace.toml files in one directory to name no workspace";

		// Invalid [defaults] (including retired "warn") throws cleanly.
		for (bad in ["bogus", "warn"]) {
			write(base, 'bad_ws_$bad/bad.workspace.toml', [
				'version = 1',
				'[defaults]',
				'nullSafety = "$bad"',
				'[[projects]]',
				'path = "pkg/haxeon.toml"',
				''
			].join("\n"));
			var threw = false;
			try WorkspaceManifest.load(Paths.join([base, 'bad_ws_$bad/bad.workspace.toml'])) catch (_:Exception)
				threw = true;
			if (!threw)
				throw 'Expected invalid [defaults].nullSafety = "$bad" to throw';
		}

		removeTree(base);
		println("PASS: workspace [defaults] inheritance works cleanly");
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
