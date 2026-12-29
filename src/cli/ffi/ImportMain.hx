package cli.ffi;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.driver.ResponseFile;
import compiler.ffi.clang.CHeaderImporter;
import compiler.ffi.cxx.CxxHeaderImporter;
import compiler.ffi.cxx.CxxProjection;
import compiler.ffi.cxx.CxxThunkGenerator;
import compiler.ffi.hxi.HxiWriter;
import platform.Console;
import platform.HostFiles;
import project.FfiManifest.FfiImportManifest;
import project.FfiManifest.ResolvedFfiImport;
import std.fs.Files;
import std.process.Environment;

/** C/C++ header to raw-HXI importer: `haxeon ffi import`. */
class ImportMain {
	static function main():Void
		Environment.exit(run(Environment.arguments()));

	static function usageError(message:String, showUsage = false):Int {
		Console.writeError('haxeon ffi import: $message\n');
		if (showUsage)
			Console.writeError(cli.CliHelp.FFI_IMPORT_USAGE + "\n");
		return 2;
	}

	public static function run(args:Array<String>):Int {
		args = ResponseFile.expand(args);
		for (arg in args)
			if (arg == "--help" || arg == "-h") {
				Console.write(cli.CliHelp.FFI_IMPORT_USAGE + "\n");
				return 0;
			}
		var manifestPath:Null<String> = null;
		for (arg in args)
			if (arg.startsWith("--manifest="))
				manifestPath = arg.removePrefix("--manifest=");
		var manifest:Null<ResolvedFfiImport> = manifestPath == null ? null : FfiImportManifest.resolve(manifestPath,
			Paths.directory(manifestPath)),
			config = manifest == null ? null : manifest.config,
			target = (config == null
				|| config.target == null) ? "" : config.target,
			output = "",
			language = config == null ? "c" : config.language,
			profile = config == null ? "default" : config.profile,
			standard = config == null ? "c11" : config.standard,
			clang = config == null ? "clang" : config.clang,
			compileCommands:Null<String> = manifest == null ? null : manifest.compileCommands,
			library:Null<String> = config == null ? null : config.library,
			interfaceName:Null<String> = config == null ? null : config.interfaceName,
			includes:Array<String> = manifest == null ? [] : manifest.includes.copy(),
			defines:Array<String> = config == null ? [] : config.defines.copy(),
			dependencies:Array<String> = config == null ? [] : config.dependencies.copy(),
			sourceLabel:Null<String> = config == null ? null : config.sourceLabel,
			excludedHeaders:Array<String> = manifest == null ? [] : manifest.excludedHeaders.copy(),
			paths:Array<String> = [],
			cxxSelections:Array<String> = config == null ? [] : config.cxxSelections.copy(),
			trivialValues = config == null ? false : config.trivialValues,
			cxxLifetimes = config == null ? false : config.lifetimes,
			cxxVirtual = config == null ? false : config.virtualDispatch,
			cxxOwnership:Map<String, String> = config == null ? [] : config.cxxOwnership.copy(),
			cxxThunksPath:Null<String> = null,
			haxeOutputDir:Null<String> = null,
			haxeSourceManifestPath:Null<String> = null;
		for (arg in args)
			if (arg.startsWith("--manifest="))
				continue;
			else if (arg.startsWith("--target="))
				target = arg.removePrefix("--target=");
			else if (arg.startsWith("--language="))
				language = arg.removePrefix("--language=");
			else if (arg.startsWith("--cxx-profile="))
				profile = arg.removePrefix("--cxx-profile=");
			else if (arg.startsWith("--std="))
				standard = arg.removePrefix("--std=");
			else if (arg.startsWith("--clang="))
				clang = arg.removePrefix("--clang=");
			else if (arg.startsWith("--output="))
				output = arg.removePrefix("--output=");
			else if (arg.startsWith("--include="))
				includes.push(arg.removePrefix("--include="));
			else if (arg.startsWith("--define="))
				defines.push(arg.removePrefix("--define="));
			else if (arg.startsWith("--compile-commands="))
				compileCommands = arg.removePrefix("--compile-commands=");
			else if (arg == "--cxx-trivial-values")
				trivialValues = true;
			else if (arg == "--cxx-lifetimes")
				cxxLifetimes = true;
			else if (arg == "--cxx-virtual")
				cxxVirtual = true;
			else if (arg.startsWith("--cxx-owned=")) {
				var mapping = arg.removePrefix("--cxx-owned="),
					parts = mapping.splitOnce("=");
				if (parts == null || parts.before.isEmpty() || parts.after.isEmpty())
					return usageError('Invalid --cxx-owned mapping "$mapping"; expected <factory>=<release>');
				cxxOwnership.set(parts.before, parts.after);
			} else if (arg.startsWith("--cxx-thunks="))
				cxxThunksPath = arg.removePrefix("--cxx-thunks=");
			else if (arg.startsWith("--library="))
				library = arg.removePrefix("--library=");
			else if (arg.startsWith("--interface="))
				interfaceName = arg.removePrefix("--interface=");
			else if (arg.startsWith("--depends="))
				dependencies.push(arg.removePrefix("--depends="));
			else if (arg.startsWith("--source-label="))
				sourceLabel = arg.removePrefix("--source-label=");
			else if (arg.startsWith("--haxe-output-dir="))
				haxeOutputDir = arg.removePrefix("--haxe-output-dir=");
			else if (arg.startsWith("--haxe-source-manifest="))
				haxeSourceManifestPath = arg.removePrefix("--haxe-source-manifest=");
			else if (arg.startsWith("--cxx-select="))
				cxxSelections.push(arg.removePrefix("--cxx-select="));
			else if (arg.startsWith("--exclude-header="))
				excludedHeaders.push(arg.removePrefix("--exclude-header="));
			else if (arg.startsWith("--") || (arg.startsWith("-") && arg.byteLength() > 1))
				return usageError('Unknown FFI import option "$arg"', true);
			else
				paths.push(arg);
		if (paths.length == 0 && manifest != null)
			paths.push(manifest.header);
		if (manifest != null && manifest.config.cxxThunks && cxxThunksPath == null) {
			if (output.isEmpty())
				return usageError("FFI manifest cxxThunks requires --output so the generated source path can be derived");
			cxxThunksPath = Paths.withoutExtension(output) + "-thunks.cpp";
		}
		if (language != "c" && language != "c++")
			return usageError('Unsupported FFI language "$language"');
		if (profile != "default" && profile != "direct" && profile != "virtual")
			return usageError('Unsupported C++ FFI profile "$profile"');
		if (language != "c++" && profile != "default")
			return usageError("--cxx-profile requires --language=c++");
		if (profile == "direct" && (cxxVirtual || cxxThunksPath != null))
			return usageError('C++ profile "direct" forbids virtual dispatch and generated C++ thunks');
		if (profile == "virtual")
			cxxVirtual = true;
		if (cxxSelections.length != 0 && language != "c++")
			return usageError("--cxx-select requires --language=c++");
		if (cxxOwnership.keys().hasNext() && language != "c++")
			return usageError("--cxx-owned requires --language=c++");
		if (haxeOutputDir != null && language != "c++")
			return usageError("--haxe-output-dir requires --language=c++");
		if (cxxThunksPath != null && language != "c++")
			return usageError("--cxx-thunks requires --language=c++");
		if (haxeOutputDir != null && library == null)
			return usageError("--haxe-output-dir requires --library so generated wrappers can call the HXI interface");
		if (manifest != null && manifest.config.projection && haxeOutputDir == null)
			return usageError("FFI manifest projection requires --haxe-output-dir");
		if (haxeSourceManifestPath != null && haxeOutputDir == null)
			return usageError("--haxe-source-manifest requires --haxe-output-dir");
		if (language == "c++" && clang == "clang")
			clang = "clang++";
		if (target.isEmpty() || output.isEmpty() || paths.length != 1)
			return usageError("Missing required options (--target, --output, and one header path)", true);
		var cxxResult = language == "c++" ? CxxHeaderImporter.importHeader(paths[0], target, includes, clang, library,
			interfaceName, dependencies,
			excludedHeaders, standard, defines, compileCommands, trivialValues, cxxLifetimes, cxxVirtual,
			cxxThunksPath != null,
			cxxSelections.length == 0 ? null : cxxSelections, cxxOwnership) : null,
			model = cxxResult == null ? CHeaderImporter.importHeaderWithOptions(paths[0], target, includes, clang,
				library, interfaceName, dependencies,
				excludedHeaders, defines, compileCommands) : cxxResult.hxi,
			label = sourceLabel == null ? paths[0] : sourceLabel,
			headerComment = '// Generated by Haxeon from $label for $target. Do not edit.';
		HostFiles.writeText(output, HxiWriter.write(model, headerComment));
		if (cxxThunksPath != null) {
			// --cxx-thunks is accepted only with --language=c++ (checked above), so the C++ import ran.
			var cxx = cxxResult;
			if (cxx == null)
				throw new InternalError("--cxx-thunks requires --language=c++");
			Files.createDirectory(Paths.directory(cxxThunksPath)).unwrap();
			HostFiles.writeText(cxxThunksPath, CxxThunkGenerator.source(cxx.model));
		}
		if (haxeOutputDir != null) {
			// --haxe-out is accepted only with --language=c++ (checked above), so the C++ import ran.
			var cxx = cxxResult;
			if (cxx == null)
				throw new InternalError("--haxe-out requires --language=c++");
			Files.createDirectory(haxeOutputDir).unwrap();
			var projectionFiles:Array<String> = [];
			for (projection in CxxProjection.sources(cxx.model, cxx.hxi, null, cxx.plans)) {
				var projectionPath = Paths.join([haxeOutputDir, projection.file]);
				HostFiles.writeText(projectionPath, projection.source);
				projectionFiles.push(projectionPath);
			}
			if (haxeSourceManifestPath != null) {
				projectionFiles.sort(Reflect.compare);
				Files.createDirectory(Paths.directory(haxeSourceManifestPath)).unwrap();
				HostFiles.writeText(haxeSourceManifestPath, projectionFiles.join("\n") + "\n");
			}
		}
		println("imported " + paths[0] + " -> " + output);
		return 0;
	}
}
