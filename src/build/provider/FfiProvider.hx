package build.provider;

import platform.Console;
import platform.HostSystem;
import platform.HostFiles;
import std.process.Environment;
import build.FfiAuditSync;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.BuildOutput;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import std.fs.Files;
import project.FfiManifest.ResolvedFfiImport;
import project.ResolvedPackage;
import project.ResolvedProject;

/** Lowers a project FFI recipe into a deterministic header-import action and checks declarative `[[ffi.audit]]` stamps. */
class FfiProvider {
	/** Whether the current environment indicates CI (`CI=true` or `CI=1`). */
	public static function isCiEnvironment():Bool {
		var ci = Environment.variable("CI");
		if (ci == null)
			return false;
		var lower = ci.trim().toLowerCase();
		return lower == "true" || lower == "1";
	}

	/**
	 * Fast auto-check hook for builds: verifies `// @hxi-inputs-sha256:` stamps on every `[[ffi.audit]]` entry in
	 * `projects` (~1-2 ms, zero `clang` cost when fresh). On a mismatch:
	 * - When `frozen` (`--frozen-ffi` or CI): fails fast naming the stale `.hxi` and `haxeon ffi sync`.
	 * - Locally: regenerates only the stale entry via `runAudit` if `clang` is available; if `clang` is absent,
	 *   fails when the `.hxi` is missing or warns clearly when an existing `.hxi` is stale.
	 */
	public static function syncProjectsAudits(projects:Array<ResolvedProject>, frozen:Bool,
			runAudit:(Array<String>) -> Int, ?displayPath:(String) -> String, quiet:Bool = false,
			?clangAvailable:() -> Bool):Void {
		var hasAny = false;
		for (project in projects)
			for (pkg in project.packages.packages)
				if (pkg.ffiAudits.length > 0) {
					hasAny = true;
					break;
				}
		if (!hasAny)
			return;
		var plan = FfiAuditSync.planFromResolvedProjects(projects),
			display = displayPath ?? (p -> p),
			checkClang = clangAvailable ?? FfiAuditSync.isClangAvailable;
		for (item in plan) {
			var audit = item.audit,
				outputPath = audit.output;
			// Published packages may not ship C headers; skip silently if header is absent and `.hxi` already exists.
			if (!HostFiles.exists(audit.header) && HostFiles.exists(outputPath))
				continue;
			var expectedHash = FfiAuditSync.computeInputHash(audit, item.dependencyHxi);
			var staleReason:Null<String> = null;
			if (!HostFiles.exists(outputPath))
				staleReason = "missing";
			else {
				var currentStamp = FfiAuditSync.readStamp(HostFiles.readText(outputPath));
				if (currentStamp == null)
					staleReason = "missing @hxi-inputs-sha256 stamp";
				else if (currentStamp != expectedHash)
					staleReason = "inputs changed";
			}
			if (staleReason == null)
				continue;
			var shown = display(outputPath);
			if (frozen)
				throw new InternalError('$shown is stale ($staleReason); run "haxeon ffi sync"');
			if (!checkClang()) {
				if (!HostFiles.exists(outputPath))
					throw new InternalError('$shown is missing and clang is not installed; install clang and run "haxeon ffi sync"');
				if (!quiet)
					Console.writeError('warning: $shown is stale ($staleReason), but clang is not available; run "haxeon ffi sync" on a machine with clang\n');
				continue;
			}
			if (!quiet)
				BuildOutput.line('haxeon: updating stale FFI interface $shown ($staleReason)...');
			Files.createDirectory(Paths.directory(outputPath)).unwrap();
			var status = runAudit(FfiAuditSync.auditArguments(item, expectedHash));
			if (status != 0)
				throw new InternalError('FFI audit failed for ${display(audit.header)} -> $shown (exit $status)');
		}
	}

	/** Convenience single-project overload of `syncProjectsAudits`. */
	public static function syncProjectAudits(project:ResolvedProject, frozen:Bool, runAudit:(Array<String>) -> Int,
			?displayPath:(String) -> String, quiet:Bool = false, ?clangAvailable:() -> Bool):Void
		syncProjectsAudits([project], frozen, runAudit, displayPath, quiet, clangAvailable);
	public static function action(resolvedPackage:ResolvedPackage, ffi:ResolvedFfiImport, context:LoweringContext,
			actionId:ActionId,
			output:String):ExecutionAction {
		// `haxeon ffi import`, the SDK's own, on every host.
		var compiler = Paths.join([
			build.HashLinkPath.directory(context.compilerHome),
			HostSystem.isWindows() ? "haxeon.exe" : "haxeon"
		]),
			projectionDirectory = context.layout.ffiProjectionPath(resolvedPackage.name, ffi.config.name),
			projectionManifest = context.layout.ffiProjectionManifestPath(resolvedPackage.name, ffi.config.name),
			arguments = [
				"ffi",
				"import",
				"--manifest=" + ffi.manifestPath,
				"--target=" + clangTarget(context.environment.target),
				"--output=" + output
			],
			inputs = ffi.inputs(),
			outputs = [output],
			thunkSource = context.layout.ffiThunkSourcePath(resolvedPackage.name, ffi.config.name);
		// The importer is the CLI, built from the compiler's sources in a checkout; a release's never changes.
		var sources = build.AotCompiler.sources(context.compilerHome);
		if (sources != null)
			for (root in build.CompilerSources.roots(sources))
				inputs.push(root);
		if (ffi.config.cxxThunks) {
			arguments.push("--library=" + context.layout.ffiNativeLibraryPath(resolvedPackage.name, ffi.config.name));
			arguments.push("--cxx-thunks=" + thunkSource);
			outputs.push(thunkSource);
		} else if (ffi.config.library == resolvedPackage.name && resolvedPackage.nativeSources.length > 0) {
			// A recipe naming its own package calls the library the package's `[native] sources` link, whose file name is
			// not the `lib<name>` a logical library name maps to. Its file name, without the directory, is loaded from the
			// runtime library path `haxeon run` sets, as a logical name is.
			arguments.push("--library="
				+ Paths.withoutDirectory(context.layout.haxeonNativeLibraryPath(resolvedPackage.name)));
		}
		if (ffi.config.projection) {
			arguments.push("--haxe-output-dir=" + projectionDirectory);
			arguments.push("--haxe-source-manifest=" + projectionManifest);
			outputs.push(projectionDirectory);
			outputs.push(projectionManifest);
		}
		return new ExecutionAction(actionId, [], inputs, outputs,
			'Import ${ffi.config.language} FFI ${ffi.config.name} -> $output',
			Process(compiler, arguments, context.compilerHome, new Map()), true, false, false,
			ffi.config.projection ? [projectionDirectory] : []);
	}

	public static function clangTarget(target:Target):String {
		var architecture = switch target.arch {
			case TargetArch.X64: "x86_64";
			case TargetArch.Arm64: target.os == TargetOs.MacOS ? "arm64" : "aarch64";
			case _: throw new InternalError('FFI imports do not support target architecture ${Target.archName(target.arch)}');
		};
		return switch target.os {
			case TargetOs.Linux: architecture + "-linux-gnu";
			case TargetOs.MacOS: architecture + "-apple-darwin";
			case TargetOs.Windows:
				switch target.abi {
					case TargetAbi.Msvc: architecture + "-pc-windows-msvc";
					case _: architecture + "-w64-windows-gnu";
				}
			case TargetOs.Android: architecture + "-linux-android";
			case _: throw new InternalError('FFI imports do not support target ${target.toString()}');
		};
	}
}
