package build.provider;

import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionKind;
import build.native.CMakeToolchain;
import compiler.core.Paths;
import platform.Target.TargetOs;
import project.Sdk;

/** Lowers the native HashLink/runtime artifact to its delegated CMake actions. */
class RuntimeProvider {
	public static function lower(context:LoweringContext):Array<ExecutionAction> {
		var environment = context.environment,
			root = environment.projectRoot,
			preset = context.cmakePreset,
			configureId = new ActionId('cmake-configure:$preset'),
			buildId = new ActionId('cmake-build:$preset'),
			buildDirectory = Paths.join([root, "out", "cmake", preset]),
			configuredGraph = Paths.join([
				buildDirectory,
				"build.ninja"
			]),
			cmakeInputs = [
				Paths.join([root, "CMakeLists.txt"]),
				Paths.join([root, "CMakePresets.json"]),
				Paths.join([root, "cmake"]),
				Paths.join([root, "vendor", "hashlink", "CMakeLists.txt"])
			],
			hashlinkRoot = build.HashLinkPath.directory(Sdk.ofCheckout(root, preset)),
			programSuffix = environment.target.os == TargetOs.Windows ? ".exe" : "",
			// One file: libhl and the runtime are compiled into the VM.
			hashlink = Paths.join([hashlinkRoot, "hl" + programSuffix]),
			profiler = Paths.join([hashlinkRoot, "hlprof-live" + programSuffix]),
			cmakeExe = CMakeToolchain.require(context.compilerHome);

		return [
			new ExecutionAction(configureId, [], cmakeInputs, [
				configuredGraph,
				Paths.join([buildDirectory, "CMakeCache.txt"])
			],
				'Configure HashLink and Haxeon runtime ($preset)', Process(cmakeExe, [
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
				Process(cmakeExe,
				["--build", "--preset", preset].concat(context.vmOnly ? ["--target", "haxeon-vm"] : []), root,
				new Map()), true, true)
		];
	}
}
