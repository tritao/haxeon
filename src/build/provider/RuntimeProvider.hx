package build.provider;

import build.LoweringContext;
import build.Target.TargetOs;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import haxe.io.Path;

/** Lowers the native HashLink/runtime artifact to its delegated CMake actions. */
@:nullSafety(Strict)
class RuntimeProvider {
	public static function lower(context:LoweringContext):Array<ExecutionAction> {
		var environment = context.environment,
			root = environment.projectRoot,
			preset = context.cmakePreset,
			configureId = new ActionId('cmake-configure:$preset'),
			buildId = new ActionId('cmake-build:$preset'),
			buildDirectory = Path.join([root, "out", "cmake", preset]),
			configuredGraph = Path.join([
				buildDirectory,
				"build.ninja"
			]),
			cmakeInputs = [
				Path.join([root, "CMakeLists.txt"]),
				Path.join([root, "CMakePresets.json"]),
				Path.join([root, "cmake"]),
				Path.join([root, "vendor", "hashlink", "CMakeLists.txt"])
			],
			hashlinkRoot = build.HashLinkPath.directory(build.HaxeonSdk.ofCheckout(root, preset)),
			programSuffix = environment.target.os == TargetOs.Windows ? ".exe" : "",
			// One file: libhl and the runtime are compiled into the VM.
			hashlink = Path.join([hashlinkRoot, "hl" + programSuffix]),
			profiler = Path.join([hashlinkRoot, "hlprof-live" + programSuffix]);

		return [
			new ExecutionAction(configureId, [], cmakeInputs, [
				configuredGraph,
				Path.join([buildDirectory, "CMakeCache.txt"])
			],
				'Configure HashLink and Haxeon runtime ($preset)', Process("cmake", [
					"--preset",
					preset,
					"-S",
					root
				], root, new Map()), true, false, false, null, false),
			// Let CMake/Ninja check its full dependency graph. Recursively hashing
			// HashLink's source and include trees here costs far more than an
			// incremental `cmake --build` and duplicates the native build check.
			new ExecutionAction(buildId, [configureId], [], [hashlink, profiler],
				'Build HashLink and Haxeon runtime ($preset)',
				Process("cmake",
				["--build", "--preset", preset].concat(context.vmOnly ? ["--target", "haxeon-vm"] : []), root,
				new Map()), true, true)
		];
	}
}
