package compiler.driver;

import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.core.UsageError;
import compiler.driver.CompilerRequest.CompileSessionMode;
import compiler.driver.CompilerRequest.PackageSourceRoot;
import compiler.driver.CompilerRequest.QueryStoreMode;
import compiler.driver.DiagnosticFormat;
import sys.io.File;

/** Parses and validates the stable command-line build interface. */
class CompilerArguments {
	/** The options that take a value, as `--name=value` or `--name value`. */
	static final VALUED = [
		"--output", "--api-json", "--api-source", "--target", "--build-mode", "--entry", "--ir-output",
		"--inputs-output", "--baseline",
		"--baseline-output", "--build-cache", "--base-cache", "--query-store", "--query-store-read",
		"--query-store-base", "--unit-cache", "--compile-unit",
		"--root", "--sources-file", "--package-root", "--dependency-root", "--ffi-header", "--ffi-library",
		"--ffi-interface",
		"--ffi-projection", "--define", "--dump-function", "--session", "--verbosity", "--diagnostic-format", "--color",
		"--diagnostic-directory", "--stdlib", "--wasm-memory-base", "--wasm-memory-contract", "--export",
		"--null-safety"
	];

	public static function parse(arguments:Array<String>):CompilerRequest {
		arguments = joinValues(arguments);
		var target = "hl",
			buildMode = "development",
			output = "out/main.hl",
			apiJsonOutput:Null<String> = null,
			apiSources:Array<String> = [],
			apiStandardLibrary = false,
			irOutput:Null<String> = null,
			inputsOutput:Null<String> = null,
			baseline:Null<String> = null,
			baselineOutput:Null<String> = null,
			queryStore:QueryStoreMode = Off,
			queryStoreBase:Null<String> = null,
			unitCache:Null<String> = null,
			compileUnit:Null<String> = null,
			unitStamp:Null<String> = null,
			unitInputs:Array<String> = [],
			entry = "compiler.driver.CompilerMain",
			entryGiven = false,
			dumpFunction = -1,
			live = false,
			noOutput = false,
			buildModeExplicit = false,
			importMemory = false,
			sharedMemory = false,
			memoryBase = 0,
			memoryContract:Null<String> = null,
			wasmMemoryStats = false,
			wasmGcAllocationCount = false,
			wasmGcStress = false,
			wasmRuntimeNeutral = false,
			exports:Array<String> = [],
			ffiHeader:Null<String> = null,
			ffiLibrary:Null<String> = null,
			ffiInterfaces:Array<String> = [],
			ffiProjections:Array<String> = [],
			roots:Array<String> = [],
			stdlib = "stdlib",
			defines:Array<String> = [],
			paths:Array<String> = [],
			optionFlags:Array<String> = [],
			session = CompileSessionMode.Reuse,
			verbosity = Verbosity.Normal,
			diagnosticFormat = DiagnosticFormat.Short,
			color = false,
			diagnosticDirectory:Null<String> = null;
		var packageRoots:Array<PackageSourceRoot> = [], dependencyRoots:Array<String> = [];
		var index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (StringTools.startsWith(argument, "--output="))
				output = value(argument, "--output=");
			else if (StringTools.startsWith(argument, "--target="))
				target = value(argument, "--target=");
			else if (StringTools.startsWith(argument, "--build-mode=")) {
				buildMode = value(argument, "--build-mode=");
				buildModeExplicit = true;
			}
				else if (StringTools.startsWith(argument, "--api-json="))
				apiJsonOutput = value(argument, "--api-json=");
			else if (StringTools.startsWith(argument, "--api-source="))
				apiSources.push(value(argument, "--api-source="));
			else if (argument == "--api-standard-library")
				apiStandardLibrary = true;
			else if (StringTools.startsWith(argument, "--entry=")) {
				entry = value(argument, "--entry=");
				entryGiven = true;
			}
				else if (StringTools.startsWith(argument, "--ir-output="))
				irOutput = value(argument, "--ir-output=");
			else if (StringTools.startsWith(argument, "--inputs-output="))
				inputsOutput = value(argument, "--inputs-output=");
			else if (StringTools.startsWith(argument, "--baseline="))
				baseline = value(argument, "--baseline=");
			else if (StringTools.startsWith(argument, "--baseline-output="))
				baselineOutput = value(argument, "--baseline-output=");
			else if (StringTools.startsWith(argument, "--build-cache=")) {
				var directory = value(argument, "--build-cache=");
				queryStore = directory == "off" ? Off : ReadWrite(directory);
			} else if (StringTools.startsWith(argument, "--query-store=")) {
				var directory = value(argument, "--query-store=");
				queryStore = directory == "off" ? Off : ReadWrite(directory);
			} else if (StringTools.startsWith(argument, "--query-store-read="))
				queryStore = Read(value(argument, "--query-store-read="));
			else if (StringTools.startsWith(argument, "--base-cache=")) {
				var base = value(argument, "--base-cache=");
				queryStoreBase = base == "off" ? null : base;
			} else if (StringTools.startsWith(argument, "--query-store-base=")) {
				var base = value(argument, "--query-store-base=");
				queryStoreBase = base == "off" ? null : base;
			} else if (StringTools.startsWith(argument, "--unit-cache=")) {
				var dir = value(argument, "--unit-cache=");
				unitCache = dir == "off" ? null : dir;
			} else if (StringTools.startsWith(argument, "--compile-unit=")) {
				compileUnit = value(argument, "--compile-unit=");
			} else if (StringTools.startsWith(argument, "--unit-stamp=")) {
				unitStamp = value(argument, "--unit-stamp=");
			} else if (StringTools.startsWith(argument, "--unit-input=")) {
				unitInputs.push(value(argument, "--unit-input="));
			}
				else if (StringTools.startsWith(argument, "--root="))
				roots.push(value(argument, "--root="));
			else if (StringTools.startsWith(argument, "--stdlib="))
				stdlib = value(argument, "--stdlib=");
			else if (StringTools.startsWith(argument, "--sources-file=")) {
				var manifest = File.getContent(value(argument, "--sources-file="));
				for (path in manifest.split("\n")) {
					if (StringTools.endsWith(path, "\r"))
						path = path.substr(0, path.length - 1);
					if (path.length > 0)
						paths.push(path);
				}
			} else if (StringTools.startsWith(argument, "--package-root="))
				packageRoots.push(packageRoot(value(argument, "--package-root=")));
			else if (StringTools.startsWith(argument, "--dependency-root="))
				dependencyRoots.push(value(argument, "--dependency-root="));
			else if (StringTools.startsWith(argument, "--ffi-header="))
				ffiHeader = value(argument, "--ffi-header=");
			else if (StringTools.startsWith(argument, "--ffi-library="))
				ffiLibrary = value(argument, "--ffi-library=");
			else if (StringTools.startsWith(argument, "--ffi-interface="))
				ffiInterfaces.push(value(argument, "--ffi-interface="));
			else if (StringTools.startsWith(argument, "--ffi-projection="))
				ffiProjections.push(value(argument, "--ffi-projection="));
			else if (StringTools.startsWith(argument, "--define="))
				defines.push(parseDefine(value(argument, "--define=")));
			else if (StringTools.startsWith(argument, "--dump-function="))
				dumpFunction = parseIndex(value(argument, "--dump-function="));
			else if (compiler.CompileOptions.isFlag(argument))
				optionFlags.push(argument);
			else if (StringTools.startsWith(argument, "--session="))
				session = switch value(argument, "--session=") {
					case "reuse": CompileSessionMode.Reuse;
					case "fresh": CompileSessionMode.Fresh;
					case other: throw new UsageError('Compiler option "--session=" takes reuse or fresh, not "$other"');
				};
			else if (StringTools.startsWith(argument, "--verbosity=")) {
				var level = Verbosity.parse(value(argument, "--verbosity="));
				if (level == null)
					throw new UsageError('Compiler option "--verbosity=" takes ${Verbosity.NAMES.join(", ")}, not "${value(argument, "--verbosity=")}"');
				verbosity = level;
			} else if (StringTools.startsWith(argument, "--diagnostic-format=")) {
				var format = DiagnosticFormat.parse(value(argument, "--diagnostic-format="));
				if (format == null)
					throw new UsageError('Compiler option "--diagnostic-format=" takes ${DiagnosticFormat.NAMES.join(", ")}, not "${value(argument, "--diagnostic-format=")}"');
				diagnosticFormat = format;
			} else if (StringTools.startsWith(argument, "--color="))
				color = switch value(argument, "--color=") {
					case "always": true;
					case "never": false;
					case other: throw new UsageError('Compiler option "--color=" takes always, never, not "$other"');
				};
			else if (StringTools.startsWith(argument, "--diagnostic-directory="))
				diagnosticDirectory = value(argument, "--diagnostic-directory=");
			else if (argument == "--live")
				live = true;
			else if (argument == "--no-output")
				noOutput = true;
			else if (argument == "--wasm-shared-memory")
				sharedMemory = true;
			else if (argument == "--wasm-import-memory")
				importMemory = true;
			else if (StringTools.startsWith(argument, "--wasm-memory-base="))
				memoryBase = parseIndex(value(argument, "--wasm-memory-base="));
			else if (StringTools.startsWith(argument, "--wasm-memory-contract="))
				memoryContract = value(argument, "--wasm-memory-contract=");
			else if (argument == "--wasm-memory-stats")
				wasmMemoryStats = true;
			else if (argument == "--wasm-gc-allocation-count")
				wasmGcAllocationCount = true;
			else if (argument == "--wasm-gc-stress")
				wasmGcStress = true;
			else if (argument == "--wasm-runtime-neutral")
				wasmRuntimeNeutral = true;
			else if (StringTools.startsWith(argument, "--export="))
				exports.push(value(argument, "--export="));
			else if (StringTools.startsWith(argument, "--"))
				throw new UsageError('Unknown compiler option "$argument"');
			else
				paths.push(argument);
		}
		if ((ffiHeader == null) != (ffiLibrary == null))
			throw new UsageError("--ffi-header and --ffi-library must be provided together");
		if (roots.length == 0)
			roots.push("src");
		if (paths.length == 0 && !apiStandardLibrary && compileUnit == null)
			throw new UsageError("Haxeon compiler requires an explicit source manifest");
		var backend = BackendTargets.parse(target);
		if (backend == Wasm64)
			throw new UsageError('Compiler target "wasm64" is not implemented yet; use --target=wasm32 or --target=wasm-gc');
		if (backend == null)
			throw new UsageError('Unknown compiler target "$target". Valid: ${BackendTargets.names().join(", ")}');
		var wasm = BackendTargets.isWasm(backend);
		if ((importMemory || memoryBase != 0) && !wasm)
			throw new UsageError("Wasm memory options require --target=wasm32 or --target=wasm-gc");
		if (live && backend != HashLink)
			throw new UsageError("--live requires --target=hl");
		if (noOutput
			&& (live || baselineOutput != null
			|| irOutput != null
			|| inputsOutput != null || ffiHeader != null))
			throw new UsageError("--no-output builds nothing, so it takes no option that writes a build's file or a live publication");
		// A description of the sources is an analysis: it types them and builds nothing, and needs no entry. Requiring their
		// documentation checks the same description.
		var requireDocs = optionFlags.indexOf(compiler.CompileOptions.REQUIRE_DOCS) >= 0,
			describes = apiJsonOutput != null || requireDocs;
		if (apiJsonOutput != null && !noOutput)
			throw new UsageError("--api-json describes the sources without building them: use it with --no-output");
		if (requireDocs && !noOutput)
			throw new UsageError("--require-docs checks the sources' description without building them: use it with --no-output");
		if (apiSources.length > 0 && !describes)
			throw new UsageError("--api-source shapes what --api-json and --require-docs describe: use it with one of them");
		if (apiStandardLibrary && (!describes || apiSources.length > 0))
			throw new UsageError("--api-standard-library describes the standard library instead of --api-source: use it with --api-json or --require-docs");
		if (describes && !entryGiven)
			entry = compiler.modules.ModuleReachability.NO_ENTRY;
		if (compileUnit != null) {
			if (unitCache == null)
				throw new UsageError("--compile-unit requires --unit-cache=<dir>");
			if (live)
				throw new UsageError("--compile-unit cannot be combined with --live");
			noOutput = true;
			if (!entryGiven)
				entry = compiler.modules.ModuleReachability.NO_ENTRY;
		}
		if (baseline != null && !live)
			throw new UsageError("--baseline requires --live");
		if (baselineOutput != null && backend != HashLink)
			throw new UsageError("--baseline-output requires --target=hl");
		if (buildMode != "release" && buildMode != "development")
			throw new UsageError('Unknown compiler build mode "$buildMode". Valid: development, release');
		if (live && buildModeExplicit && buildMode != "development")
			throw new UsageError("--live requires development build mode");
		if (live) buildMode = "development";
		if (buildMode == "release" && optionFlags.indexOf(compiler.CompileOptions.VERIFY_IR) < 0)
			optionFlags.push(compiler.CompileOptions.NO_VERIFY_IR);
		if ((wasmMemoryStats || wasmGcStress) && backend != Wasm32)
			throw new UsageError("Wasm allocator options require --target=wasm32");
		if (wasmGcAllocationCount && backend != WasmGc)
			throw new UsageError("--wasm-gc-allocation-count requires --target=wasm-gc");
		if (wasmRuntimeNeutral && backend != Wasm32)
			throw new UsageError("--wasm-runtime-neutral requires --target=wasm32");
		if (optionFlags.indexOf(compiler.CompileOptions.WASM_HOST_STACKS) >= 0 && !wasm)
			throw new UsageError("--wasm-host-stacks requires a Wasm target");
		// A live module's host calls its exports by name, as a Wasm host does.
		if (exports.length != 0 && !wasm && !live)
			throw new UsageError("Function exports require a Wasm32 or Wasm GC target, or --live");
		if (memoryContract != null && !wasm)
			throw new UsageError("--wasm-memory-contract requires --target=wasm32 or --target=wasm-gc");
		if (sharedMemory && (!importMemory || memoryContract == null))
			throw new UsageError("--wasm-shared-memory requires imported memory and a bounded memory contract");
		if (memoryContract != null && !importMemory)
			throw new UsageError("--wasm-memory-contract requires --wasm-import-memory");
		if (memoryContract != null && memoryBase != 0)
			throw new UsageError("--wasm-memory-contract and --wasm-memory-base are mutually exclusive");
		// What `--ir-output` writes is the result's IR, which a compile that keeps no session would otherwise let go.
		if (irOutput != null && optionFlags.indexOf(compiler.CompileOptions.KEEP_IR) < 0)
			optionFlags.push(compiler.CompileOptions.KEEP_IR);
		// A query store is the session kept on disk, and it is written from a session that read whole declarations: one kept in
		// memory. So a store keeps the session even where the compile would let it go (a one-shot compile).
		if (!queryStore.match(Off) || queryStoreBase != null || unitCache != null)
			while (optionFlags.remove(compiler.CompileOptions.NO_KEEP_SESSION)) {}
		var options = compiler.CompileOptions.fromArguments(optionFlags);
		return {
			target: target,
			buildMode: buildMode,
			defines: defines,
			output: output,
			apiJsonOutput: apiJsonOutput,
			apiSources: apiSources,
			apiStandardLibrary: apiStandardLibrary,
			irOutput: irOutput,
			inputsOutput: inputsOutput,
			baseline: baseline,
			baselineOutput: baselineOutput,
			queryStore: queryStore,
			queryStoreBase: queryStoreBase,
			unitCache: unitCache,
			compileUnit: compileUnit,
			unitStamp: unitStamp,
			unitInputs: unitInputs.length > 0 ? unitInputs : null,
			entry: entry,
			dumpFunction: dumpFunction,
			importMemory: importMemory,
			sharedMemory: sharedMemory,
			memoryBase: memoryBase,
			memoryContract: memoryContract,
			wasmMemoryStats: wasmMemoryStats,
			wasmGcAllocationCount: wasmGcAllocationCount,
			wasmGcStress: wasmGcStress,
			wasmRuntimeNeutral: wasmRuntimeNeutral,
			options: options,
			session: session,
			verbosity: verbosity,
			diagnosticFormat: diagnosticFormat,
			color: color,
			diagnosticDirectory: diagnosticDirectory,
			live: live,
			noOutput: noOutput,
			exports: exports,
			ffiHeader: ffiHeader,
			ffiLibrary: ffiLibrary,
			ffiInterfaces: ffiInterfaces,
			ffiProjections: ffiProjections,
			roots: roots,
			stdlib: stdlib,
			packageRoots: packageRoots,
			dependencyRoots: dependencyRoots,
			paths: paths
		};
	}

	/** `--name value` as `--name=value`, for the options in VALUED: the compiler takes either, as the project CLI does. */
	static function joinValues(arguments:Array<String>):Array<String> {
		var result = [], index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (VALUED.indexOf(argument) >= 0) {
				if (index >= arguments.length)
					throw new UsageError('Compiler option "$argument" requires a value');
				argument += "=" + arguments[index++];
			}
			result.push(argument);
		}
		return result;
	}

	static function value(argument:String, prefix:String):String {
		var result = argument.substring(prefix.length, argument.length);
		if (result.length == 0)
			throw new UsageError('Compiler option "$prefix" requires a value');
		return result;
	}

	static function packageRoot(value:String):PackageSourceRoot {
		var separator = value.indexOf("=");
		if (separator <= 0 || separator == value.length - 1)
			throw new UsageError('Invalid package source root "$value"; expected NAME=PATH');
		return {packageName: value.substr(0, separator), path: value.substr(separator + 1)};
	}

	static function parseIndex(value:String):Int {
		var result = 0;
		for (index in 0...value.length) {
			var code = value.charCodeAt(index);
			if (code == null || code < 48 || code > 57)
				throw new UsageError('Invalid function index "$value"');
			result = result * 10 + (code - 48);
		}
		return result;
	}

	static function parseDefine(value:String):String {
		var separator = value.indexOf("=");
		var name = separator < 0 ? value : value.substr(0, separator);
		if (name.length == 0)
			throw new UsageError('Compiler option "--define=" requires a non-empty name');
		for (index in 0...name.length) {
			var code = name.charCodeAt(index);
			if (code == 32 || code == 9 || code == 10 || code == 13)
				throw new UsageError('Invalid conditional define name "$name"');
		}
		return value;
	}
}
