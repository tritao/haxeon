package cli;

import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.native.NativeHxonCMake;
import build.native.NativeHxonModel;
import build.native.ZigToolchain;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target;
import project.PackageManifest;
import std.fs.Files;

/** Native build helper commands (`haxeon native export-cmake ...`). */
class CliNativeCommands {
	public static function run(arguments:Array<String>, home:String):Int {
		var subcommand = arguments.length == 0 ? "" : arguments.shift();
		return switch subcommand {
			case "export-cmake": exportCMake(arguments, home);
			default:
				throw new UsageError('Usage: haxeon native export-cmake --package <dir|manifest> --output <dir> [--target <target>] [--profile debug|release]');
		};
	}

	/**
	 * Exports an evaluated `CMakeLists.txt` for a `native.hxon` package so external CMake projects
	 * (such as custom Android NDK or desktop CMake builds) can `add_subdirectory` it directly.
	 */
	static function exportCMake(arguments:Array<String>, home:String):Int {
		var packageArg:Null<String> = null,
			outputArg:Null<String> = null,
			targetArg:Null<String> = null,
			profileArg:Null<String> = null,
			variantArg:Null<String> = null;
		var index = 0;
		while (index < arguments.length) {
			var arg = arguments[index++];
			function nextValue(flag:String):String {
				if (index >= arguments.length)
					throw new UsageError('$flag requires a value');
				return arguments[index++];
			}
			if (arg == "--package")
				packageArg = nextValue(arg);
			else if (arg.startsWith("--package="))
				packageArg = arg.removePrefix("--package=");
			else if (arg == "--output")
				outputArg = nextValue(arg);
			else if (arg.startsWith("--output="))
				outputArg = arg.removePrefix("--output=");
			else if (arg == "--target")
				targetArg = nextValue(arg);
			else if (arg.startsWith("--target="))
				targetArg = arg.removePrefix("--target=");
			else if (arg == "--profile")
				profileArg = nextValue(arg);
			else if (arg.startsWith("--profile="))
				profileArg = arg.removePrefix("--profile=");
			else if (arg == "--variant")
				variantArg = nextValue(arg);
			else if (arg.startsWith("--variant="))
				variantArg = arg.removePrefix("--variant=");
			else
				throw new UsageError('Unknown option "$arg" for "haxeon native export-cmake"');
		}
		if (packageArg == null || packageArg == "" || outputArg == null || outputArg == "")
			throw new UsageError("Usage: haxeon native export-cmake --package <dir|manifest> --output <dir> [--target <target>] [--profile debug|release] [--variant <name>]");

		var packagePath = absolutePath(packageArg),
			manifestPath = HostFiles.isDirectory(packagePath) ? PackageManifest.find(packagePath) : packagePath;
		if (manifestPath == null || !HostFiles.exists(manifestPath))
			throw new UsageError('No Haxeon package manifest found at "$packagePath"');
		var manifest = PackageManifest.parse(manifestPath, HostFiles.readText(manifestPath)),
			native = manifest.native;
		if (native == null)
			throw new UsageError('Package "${manifest.packageName}" ($manifestPath) has no [native] section');
		if (variantArg != null && variantArg != "") {
			var variant = native.variants.get(variantArg);
			if (variant == null)
				throw new UsageError('Package "${manifest.packageName}" has no native variant "$variantArg"');
			native = native.withVariant(variant);
		}
		var hxon = native.hxon;
		if (hxon == null)
			throw new UsageError('Package "${manifest.packageName}" ($manifestPath) has no [native.hxon] configuration');

		var packageRoot = Paths.directory(manifestPath),
			hxonPath = Paths.normalize(Paths.join([packageRoot, hxon.file])),
			target = targetArg == null || targetArg == "" ? Target.detectHost() : Target.parse(targetArg),
			profile = profileArg == "debug" ? BuildProfile.Debug : BuildProfile.Release,
			outputDir = absolutePath(outputArg),
			env = new BuildEnvironment(packageRoot, outputDir, profile, target),
			zigActive = !target.isAndroid() && !target.isWasm() && ZigToolchain.isRequestedByEnv(),
			compilerKind = NativeHxonModel.detectCompilerKind(env, zigActive),
			model = NativeHxonModel.load(hxonPath, env, compilerKind),
			closure = model.orderedClosure(hxon.target),
			rootTarget = model.target(hxon.target);
		if (rootTarget == null)
			throw new UsageError('$hxonPath has no target "${hxon.target}"');
		NativeHxonCMake.writePackage(outputDir, model, closure, rootTarget, hxon.library, manifest.packageName, target,
			home);
		return 0;
	}

	static function absolutePath(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([Files.workingDirectory().toString(), path]));
}
