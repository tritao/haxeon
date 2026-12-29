package platform;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Target.TargetArch;
import platform.Target.TargetOs;

/** What of a build decides where its outputs go; a `build.BuildEnvironment` is one. */
typedef LayoutEnvironment = {
	final buildRoot:String;

	/** Where `[[generate]]` items' sources go, which builds with other build roots may share. */
	final generatorDirectory:String;

	final target:Target;
	final toolchain:ToolchainInfo;
}

/** Converts logical package outputs to paths below one build root. */
class TargetLayout {
	final environment:LayoutEnvironment;

	public function new(environment:LayoutEnvironment)
		this.environment = environment;

	/** The target whose outputs this lays out. */
	public function target():Target
		return environment.target;

	public function packageRoot(packageName:String):String
		return Paths.join([environment.buildRoot, targetDirectory(), "native", packageName]);

	/**
	 * Workspace builds give each distinct CMake (source, target) pair one directory, no matter how many
	 * packages request it: `build` holds the CMake tree and `out` the runtime libraries.
	 */
	public function sharedCMakeRoot(name:String):String
		return Paths.join([environment.buildRoot, targetDirectory(), "cmake", name]);

	public function hashLinkModulePath(packageName:String):String
		return Paths.join([
			environment.buildRoot,
			targetDirectory(),
			packageName == "" ? "main.hl" : packageName + ".hl"
		]);

	public function hashLinkPatchPath(packageName:String):String
		return Paths.join([environment.buildRoot, targetDirectory(), packageName + ".hlp"]);

	public function wasmModulePath(packageName:String):String
		return Paths.join([
			environment.buildRoot,
			targetDirectory(),
			packageName == "" ? "main.wasm" : packageName + ".wasm"
		]);

	/** Stamp file written when a dependency package's compilation unit (`.hxcu`) has been compiled into the unit cache. */
	public function compilationUnitStampPath(packageName:String):String
		return Paths.join([
			environment.buildRoot,
			targetDirectory(),
			"units",
			safeFfiName(packageName) + ".hxcu.stamp"
		]);

	public function objectPath(packageName:String, source:String):String {
		var relative = StringTools.startsWith(source, "native/") ? source.removePrefix("native/") : source;
		return Paths.join([
			packageRoot(packageName),
			Paths.withoutExtension(relative) + environment.toolchain.objectSuffix
		]);
	}

	public function nativeStaticLibraryPath(packageName:String, libraryName:String):String
		return Paths.join([
			packageRoot(packageName),
			"lib" + libraryName + environment.toolchain.staticLibrarySuffix
		]);

	public function nativeSharedLibraryPath(packageName:String, libraryName:String):String
		return Paths.join([
			packageRoot(packageName),
			"lib" + libraryName + environment.toolchain.sharedLibrarySuffix
		]);

	/** CMake's default shared-library filename, placed in the package runtime directory. */
	public function cmakeSharedLibraryPath(packageName:String, libraryName:String):String
		return Paths.join([
			packageRoot(packageName),
			(environment.target.os == TargetOs.Windows ? "" : "lib") + libraryName
				+ environment.toolchain.sharedLibrarySuffix
		]);

	public function haxeonNativeLibraryPath(packageName:String):String {
		if (environment.target.isAndroid())
			return Paths.join([
				environment.buildRoot,
				targetDirectory(),
				"jniLibs",
				androidAbi(),
				"lib" + packageName + ".so"
			]);
		return Paths.join([packageRoot(packageName), packageName + ".hdll"]);
	}

	public function ffiRoot(packageName:String, name:String):String
		return Paths.join([packageRoot(packageName), "ffi", safeFfiName(name)]);

	public function ffiInterfacePath(packageName:String, name:String):String
		return Paths.join([ffiRoot(packageName, name), safeFfiName(name) + ".hxi"]);

	public function ffiProjectionPath(packageName:String, name:String):String
		return Paths.join([ffiRoot(packageName, name), "projection"]);

	public function ffiProjectionManifestPath(packageName:String, name:String):String
		return Paths.join([ffiRoot(packageName, name), "projection.sources"]);

	public function ffiThunkSourcePath(packageName:String, name:String):String
		return Paths.join([ffiRoot(packageName, name), safeFfiName(name) + "-thunks.cpp"]);

	public function ffiNativeLibraryPath(packageName:String, name:String):String
		return Paths.join([
			packageRoot(packageName),
			"lib" + safeFfiName(name) + environment.toolchain.sharedLibrarySuffix
		]);

	/** The directory of all `[[generate]]` items, the same for every target: what an item makes does not depend on one. */
	public function generatorDirectory():String
		return environment.generatorDirectory;

	/** The directory of the item `name` of the package that `packageKey` tells from all others (`CompilerInputs.generatedSource`). */
	public function generatorRoot(packageKey:String, name:String):String
		return Paths.join([environment.generatorDirectory, safeFfiName(packageKey), safeFfiName(name)]);

	/** The `generatorDirectory` of builds in `buildRoot`, a project's or a workspace's. */
	public static function generatorsBelow(buildRoot:String):String
		return Paths.join([buildRoot, "generators"]);

	public function targetDirectory():String
		return directoryFor(environment.target);

	public static function projectBuildDirectory(root:String, outputDir:String, instrument:Bool):String
		return Paths.join([root, outputDir + (instrument ? "-instrument" : "")]);

	public static function directoryFor(target:Target):String
		return target.equals(Target.detectHost()) ? "host" : target.toString();

	public function androidAbi():String {
		if (!environment.target.isAndroid())
			throw new InternalError("JNI ABI is only defined for Android targets");
		return switch environment.target.arch {
			case TargetArch.Arm64: "arm64-v8a";
			case TargetArch.X64: "x86_64";
			case TargetArch.X86: "x86";
			case _: throw new InternalError('Android does not support target architecture ${Target.archName(environment.target.arch)}');
		};
	}

	static function safeFfiName(name:String):String
		return StringTools.replace(StringTools.replace(name, "/", "_"), "\\", "_");
}
