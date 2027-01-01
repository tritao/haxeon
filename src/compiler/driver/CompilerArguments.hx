package compiler.driver;

import compiler.BuildModes;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.core.DiagnosticFormat;
import compiler.core.DiskFiles;
import compiler.core.UsageError;
import compiler.core.Verbosity;
import compiler.driver.CompilerRequest.CompileSessionMode;
import compiler.driver.CompilerRequest.QueryStoreMode;
import compiler.modules.PackageSourceRoot;
import compiler.protocol.CompilerServerProtocol;

/** Parses and validates the stable command-line build interface. */
class CompilerArguments {
	/** The options that take a value, as `--name=value` or `--name value`. */
	static final VALUED = [
		"--output", "--api-json", "--api-source", "--target", "--build-mode", "--entry", "--ir-output",
		"--inputs-output", "--baseline",
		"--baseline-output", "--build-cache", "--unit-cache", "--compile-unit",
		"--root", "--sources-file", "--package-root", "--dependency-root", "--check-root", "--ffi-header",
		"--ffi-library",
		"--ffi-interface",
		"--ffi-projection", "--ffi-owner", "--define", "--dump-function", "--session", "--verbosity",
		"--diagnostic-format", "--color",
		"--diagnostic-directory", "--stdlib", "--wasm-memory-base", "--wasm-memory-contract", "--export",
		"--null-safety"
	];

	public static function parse(invocation:CompilerServerProtocol.CompilerInvocation):CompilerRequest {
		var arguments = joinValues(invocation.flags());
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
			ffiOwners:Array<PackageSourceRoot> = [],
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
		var packageRoots:Array<PackageSourceRoot> = [],
			dependencyRoots:Array<String> = [],
			checkRoots:Array<String> = [];
		var index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument.startsWith("--output="))
				output = value(argument, "--output=");
			else if (argument.startsWith("--target="))
				target = value(argument, "--target=");
			else if (argument.startsWith("--build-mode=")) {
				buildMode = value(argument, "--build-mode=");
				buildModeExplicit = true;
			}
			else if (argument.startsWith("--api-json="))
				apiJsonOutput = value(argument, "--api-json=");
			else if (argument.startsWith("--api-source="))
				apiSources.push(value(argument, "--api-source="));
			else if (argument == "--api-standard-library")
				apiStandardLibrary = true;
			else if (argument.startsWith("--entry=")) {
				entry = value(argument, "--entry=");
				entryGiven = true;
			}
			else if (argument.startsWith("--ir-output="))
				irOutput = value(argument, "--ir-output=");
			else if (argument.startsWith("--inputs-output="))
				inputsOutput = value(argument, "--inputs-output=");
			else if (argument.startsWith("--baseline="))
				baseline = value(argument, "--baseline=");
			else if (argument.startsWith("--baseline-output="))
				baselineOutput = value(argument, "--baseline-output=");
			else if (argument.startsWith("--build-cache=")) {
				var directory = value(argument, "--build-cache=");
				queryStore = directory == "off" ? Off : ReadWrite(directory);
			} else if (argument.startsWith("--unit-cache=")) {
				var dir = value(argument, "--unit-cache=");
				unitCache = dir == "off" ? null : dir;
			} else if (argument.startsWith("--compile-unit=")) {
				compileUnit = value(argument, "--compile-unit=");
			} else if (argument.startsWith("--unit-stamp=")) {
				unitStamp = value(argument, "--unit-stamp=");
			} else if (argument.startsWith("--unit-input=")) {
				unitInputs.push(value(argument, "--unit-input="));
			}
			else if (argument.startsWith("--root="))
				roots.push(value(argument, "--root="));
			else if (argument.startsWith("--stdlib="))
				stdlib = value(argument, "--stdlib=");
			else if (argument.startsWith("--sources-file=")) {
				var manifest = DiskFiles.readText(value(argument, "--sources-file="));
				for (path in manifest.split("\n")) {
					if (path.endsWith("\r"))
						path = path.removeSuffix("\r");
					if (!path.isEmpty())
						paths.push(path);
				}
			} else if (argument.startsWith("--package-root="))
				packageRoots.push(packageRoot(value(argument, "--package-root=")));
			else if (argument.startsWith("--dependency-root="))
				dependencyRoots.push(value(argument, "--dependency-root="));
			else if (argument.startsWith("--check-root="))
				checkRoots.push(value(argument, "--check-root="));
			else if (argument.startsWith("--ffi-header="))
				ffiHeader = value(argument, "--ffi-header=");
			else if (argument.startsWith("--ffi-library="))
				ffiLibrary = value(argument, "--ffi-library=");
			else if (argument.startsWith("--ffi-interface="))
				ffiInterfaces.push(value(argument, "--ffi-interface="));
			else if (argument.startsWith("--ffi-projection="))
				ffiProjections.push(value(argument, "--ffi-projection="));
			else if (argument.startsWith("--ffi-owner="))
				ffiOwners.push(packageRoot(value(argument, "--ffi-owner=")));
			else if (argument.startsWith("--define="))
				defines.push(parseDefine(value(argument, "--define=")));
			else if (argument.startsWith("--dump-function="))
				dumpFunction = parseIndex(value(argument, "--dump-function="));
			else if (compiler.CompileOptions.isFlag(argument))
				optionFlags.push(argument);
			else if (argument.startsWith("--session="))
				session = switch value(argument, "--session=") {
					case "reuse": CompileSessionMode.Reuse;
					case "fresh": CompileSessionMode.Fresh;
					case other: throw new UsageError('Compiler option "--session=" takes reuse or fresh, not "$other"');
				};
			else if (argument.startsWith("--verbosity=")) {
				var level = Verbosity.parse(value(argument, "--verbosity="));
				if (level == null)
					throw new UsageError('Compiler option "--verbosity=" takes ${Verbosity.NAMES.join(", ")}, not "${value(argument, "--verbosity=")}"');
				verbosity = level;
			} else if (argument.startsWith("--diagnostic-format=")) {
				var format = DiagnosticFormat.parse(value(argument, "--diagnostic-format="));
				if (format == null)
					throw new UsageError('Compiler option "--diagnostic-format=" takes ${DiagnosticFormat.NAMES.join(", ")}, not "${value(argument, "--diagnostic-format=")}"');
				diagnosticFormat = format;
			} else if (argument.startsWith("--color="))
				color = switch value(argument, "--color=") {
					case "always": true;
					case "never": false;
					case other: throw new UsageError('Compiler option "--color=" takes always, never, not "$other"');
				};
			else if (argument.startsWith("--diagnostic-directory="))
				diagnosticDirectory = value(argument, "--diagnostic-directory=");
			else if (argument == "--live")
				live = true;
			else if (argument == "--no-output")
				noOutput = true;
			else if (argument == "--wasm-shared-memory")
				sharedMemory = true;
			else if (argument == "--wasm-import-memory")
				importMemory = true;
			else if (argument.startsWith("--wasm-memory-base="))
				memoryBase = parseIndex(value(argument, "--wasm-memory-base="));
			else if (argument.startsWith("--wasm-memory-contract="))
				memoryContract = value(argument, "--wasm-memory-contract=");
			else if (argument == "--wasm-memory-stats")
				wasmMemoryStats = true;
			else if (argument == "--wasm-gc-allocation-count")
				wasmGcAllocationCount = true;
			else if (argument == "--wasm-gc-stress")
				wasmGcStress = true;
			else if (argument == "--wasm-runtime-neutral")
				wasmRuntimeNeutral = true;
			else if (argument.startsWith("--export="))
				exports.push(value(argument, "--export="));
			else if (argument.startsWith("--"))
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
		// So is a check of the sources of `--check-root` alone: a library's own.
		if ((describes || (noOutput && checkRoots.length > 0)) && !entryGiven)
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
		if (buildMode != "release" && buildMode != "development" && buildMode != BuildModes.OPTIMIZED_DEBUG)
			throw new UsageError('Unknown compiler build mode "$buildMode". Valid: development, release, optimized-debug');
		if (buildMode == BuildModes.OPTIMIZED_DEBUG && backend != HashLinkC)
			throw new UsageError("optimized-debug build mode requires --target=hlc");
		if (live && buildModeExplicit && buildMode != "development")
			throw new UsageError("--live requires development build mode");
		if (live) buildMode = "development";
		if (buildMode != "development" && optionFlags.indexOf(compiler.CompileOptions.VERIFY_IR) < 0)
			optionFlags.push(compiler.CompileOptions.NO_VERIFY_IR);
		if ((wasmMemoryStats || wasmGcStress) && backend != Wasm32)
			throw new UsageError("Wasm allocator options require --target=wasm32");
		if (wasmGcAllocationCount && backend != WasmGc)
			throw new UsageError("--wasm-gc-allocation-count requires --target=wasm-gc");
		if (wasmRuntimeNeutral && backend != Wasm32)
			throw new UsageError("--wasm-runtime-neutral requires --target=wasm32");
		var hasHostStacksDefine = false;
		for (define in defines) {
			var pair = define.splitOnce("=");
			if ((pair == null ? define : pair.before) == "wasm_host_stacks") {
				hasHostStacksDefine = true;
				break;
			}
		}
		if (hasHostStacksDefine && optionFlags.indexOf(compiler.CompileOptions.WASM_HOST_STACKS) < 0)
			optionFlags.push(compiler.CompileOptions.WASM_HOST_STACKS);
		if (optionFlags.indexOf(compiler.CompileOptions.WASM_HOST_STACKS) >= 0) {
			if (!wasm)
				throw new UsageError("--wasm-host-stacks requires a Wasm target");
			if (!hasHostStacksDefine)
				defines.push("wasm_host_stacks");
		}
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
		if (!queryStore.match(Off) || unitCache != null)
			while (optionFlags.remove(compiler.CompileOptions.NO_KEEP_SESSION)) {}
		var options = compiler.CompileOptions.fromArguments(optionFlags);
		return {
			editorAnalysis: invocation.analysis(),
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
			ffiOwners: ffiOwners,
			roots: roots,
			stdlib: stdlib,
			packageRoots: packageRoots,
			dependencyRoots: dependencyRoots,
			checkRoots: checkRoots,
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
		var result = argument.removePrefix(prefix);
		if (result.isEmpty())
			throw new UsageError('Compiler option "$prefix" requires a value');
		return result;
	}

	static function packageRoot(value:String):PackageSourceRoot {
		var pair = value.splitOnce("=");
		if (pair == null || pair.before.isEmpty() || pair.after.isEmpty())
			throw new UsageError('Invalid package source root "$value"; expected NAME=PATH');
		return {packageName: pair.before, path: pair.after};
	}

	static function parseIndex(value:String):Int {
		var result = 0;
		for (code in value.codePoints()) {
			if (code < 48 || code > 57)
				throw new UsageError('Invalid function index "$value"');
			result = result * 10 + (code - 48);
		}
		return result;
	}

	static function parseDefine(value:String):String {
		var pair = value.splitOnce("=");
		var name = pair == null ? value : pair.before;
		if (name.isEmpty())
			throw new UsageError('Compiler option "--define=" requires a non-empty name');
		for (code in name.codePoints()) {
			if (code == 32 || code == 9 || code == 10 || code == 13)
				throw new UsageError('Invalid conditional define name "$name"');
		}
		return value;
	}
}
