package cli;

import build.FfiAuditSync;
import build.WorkspaceManifest;
import compiler.core.UsageError;
import platform.HostFiles;
import project.PackageManifest;
import std.fs.Files;

/**
 * `haxeon ffi sync [--check] [--force] [--project PATH | --workspace PATH]`
 *
 * Keeps checked-in `.hxi` files declared via `[[ffi.audit]]` in `haxeon.toml` synchronized with their C headers
 * and dependency `.hxi` files. Up-to-date entries skip `clang` completely via their `// @hxi-inputs-sha256:` stamp.
 */
class FfiSyncCommand {
	public static function run(arguments:Array<String>, ?auditRunner:(Array<String>) -> Int):Int {
		var check = false,
			force = false,
			projectPath:Null<String> = null,
			workspacePath:Null<String> = null,
			index = 0;
		while (index < arguments.length) {
			var arg = arguments[index++];
			if (arg == "--check")
				check = true;
			else if (arg == "--force")
				force = true;
			else if (arg == "--project") {
				if (index >= arguments.length)
					throw new UsageError('Option "--project" requires a value');
				projectPath = arguments[index++];
			} else if (arg.startsWith("--project="))
				projectPath = arg.removePrefix("--project=");
			else if (arg == "--workspace") {
				if (index >= arguments.length)
					throw new UsageError('Option "--workspace" requires a value');
				workspacePath = arguments[index++];
			} else if (arg.startsWith("--workspace="))
				workspacePath = arg.removePrefix("--workspace=");
			else
				throw new UsageError('Unknown ffi sync option "$arg". ${CliHelp.FFI_SYNC_USAGE}');
		}
		if (projectPath != null && workspacePath != null)
			throw new UsageError('Cannot combine "--project" with "--workspace"');
		if (check && force)
			throw new UsageError('Cannot combine "--check" with "--force"');

		var packages = if (workspacePath != null) {
			var resolved = resolveWorkspacePath(workspacePath);
			FfiAuditSync.discoverFromWorkspace(resolved);
		} else if (projectPath != null) {
			var manifest = Cli.projectManifest(projectPath);
			FfiAuditSync.discoverFromProject(manifest);
		} else {
			var cwd = Cli.resolvePath(".", Files.workingDirectory().toString());
			var workspace = WorkspaceManifest.find(cwd);
			if (workspace != null)
				FfiAuditSync.discoverFromWorkspace(workspace);
			else {
				var manifest = PackageManifest.pathIn(cwd);
				if (!HostFiles.exists(manifest))
					throw new UsageError('No workspace file or ${PackageManifest.TOML_NAME} found in $cwd; pass --project PATH or --workspace PATH');
				FfiAuditSync.discoverFromProject(manifest);
			}
		};

		var plan = FfiAuditSync.plan(packages);
		if (plan.length == 0) {
			println("ffi sync: no [[ffi.audit]] entries found");
			return 0;
		}
		var runner = auditRunner ?? (args -> Cli.runCompilerRole("ffi-audit", "cli.ffi.AuditMain", args));
		var result = FfiAuditSync.sync(plan, {
			check: check,
			force: force,
			displayPath: Cli.displayPath
		}, runner);
		if (check) {
			if (result.stale > 0)
				return 1;
			println('ffi sync: ${result.upToDate} up-to-date');
			return 0;
		}
		println('ffi sync: ${result.updated} updated, ${result.upToDate} up-to-date');
		return 0;
	}

	static function resolveWorkspacePath(raw:String):String {
		var path = Cli.resolvePath(raw, Files.workingDirectory().toString());
		if (!HostFiles.exists(path))
			throw new UsageError('Workspace file not found: $path');
		if (HostFiles.isDirectory(path)) {
			var found = WorkspaceManifest.find(path);
			if (found == null)
				throw new UsageError('No *${WorkspaceManifest.TOML_SUFFIX} file found in $path');
			return found;
		}
		return path;
	}
}
