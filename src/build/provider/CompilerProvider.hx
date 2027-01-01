package build.provider;

import platform.HostFiles;
import std.process.Environment;
import compiler.core.Paths;
import build.AotCompiler;
import build.AotCompiler.SourcesDigest;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.CompilerClient;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.execution.ExecutionAction.ActionKind;
import compiler.BuildModes;
import compiler.CompileOptions;
import compiler.core.InternalError;
import compiler.core.UsageError;
import platform.ProcessRunner;
import platform.Target.TargetOs;
import platform.TargetLayout;
import std.fs.Files;
import project.CompilerInputs;
import project.PackageManifest.ClosureParameters;
import project.ResolvedProject;
import project.Sdk;
import project.ShaderInputs;

/** One project-level request to the persistent Haxeon compiler service. */
class CompilerProvider {
	public static function action(project:ResolvedProject, context:LoweringContext, actionId:ActionId,
			dependencies:Array<ActionId>,
			output:String, aheadOfTime:Bool = false, ?shaderRoot:String,
			?unitInputs:Array<String>):ExecutionAction {
		if (project == null)
			throw new InternalError("CompilerProvider requires a resolved project");
		// A description of a library's API has no program to start: it types the package's modules themselves. A check of a
		// package that requires its documentation checks that description.
		var requireDocs = context.checkOnly && project.manifest.documentationRequired,
			describe = (context.checkOnly && context.api != null) || requireDocs,
			entry = project.manifest.entry,
			// A check of a library, which has no program either, types its own modules the same way.
			library = context.checkOnly && entry == null && !describe;
		if (entry == null && !context.checkOnly)
			throw new InternalError('Root package "${project.rootPackage.name}" must declare an "entry" for a build');
		if (library && project.rootPackage.sources.length == 0)
			throw new InternalError('Package "${project.rootPackage.name}" has nothing to check: it names no "entry", and its "sourceRoots" hold no .hx file');
		// The compiler is built from the sources of the SDK's checkout (or `HAXEON_COMPILER_SOURCE`) by its self-hosted compiler
		// (`CompilerSources.builder`); a release has neither and runs the compiler it ships (`AotCompiler.program`).
		var home = context.compilerHome,
			source = Sdk.source(home),
			stdlib = Sdk.stdlib(home),
			compilerSource = Environment.variable("HAXEON_COMPILER_SOURCE"),
			compilerSourcePath = (compilerSource == null
				|| compilerSource == "") ? AotCompiler.sources(home) : compilerSource,
			// Which compiler runs, taken once for this build: the compile action's identity and the client's choice of program.
			compilerDigest = sourcesDigest(context, home, compilerSourcePath),
			compilerInputs = CompilerInputs.of(project, context.layout),
			sourcePaths = compilerInputs.sources,
			// An Android module runs in the debug host, which patches it: it is always built live, with the baseline the patches
			// are compiled against (`.hcs`); the host finds `main` by name.
			android = context.environment.target.isAndroid(),
			live = !context.checkOnly && (context.live || android),
			target = aheadOfTime ? "hlc" : compilerInputs.target,
			arguments = [
				// A program compiled ahead of time is C, which the native build compiles (`ArtifactKind.CModule`).
				"--target=" + target,
				"--build-mode=" + (live ? BuildModes.DEVELOPMENT : buildMode(context)),
				"--output=" + output
			].concat(entry == null ? [] : ["--entry=" + entry]),
			inputs:Array<String> = [],
			deferredContent:Null<() -> String> = null;
		// Release host programs use the collector's thread-local allocation buffers (`gc_inline.h`: static TLS on Linux,
		// `hl_gc_sole_tlab` with hoisted TLS fallback on macOS and Windows).
		if (aheadOfTime && !live && !context.developmentMetadata
			&& supportsInlineAllocation(context.environment.target.os))
			arguments.push(CompileOptions.INLINE_ALLOCATION);
		var webHost = context.webHost;
		if (webHost != null) {
			arguments.push("--export=haxeon.platform.app.BrowserHost.tick");
			arguments.push("--export=haxeon.platform.app.BrowserHost.wakeDelay");
			arguments.push("--export=haxeon.platform.app.BrowserHost.frameCount");
			var contract = Paths.join([webHost, "haxeon_memory_contract.json"]);
			arguments.push("--wasm-import-memory");
			if (target == "wasm-gc")
				arguments.push("--wasm-legacy-exceptions");
			arguments.push("--wasm-memory-contract=" + contract);
			inputs.push(contract);
		}
		// A Wasm module run under the shipped host (`haxeon test`, a web app) names its exceptions' stacks through it, in a
		// development build: a release build imports nothing for them.
		if (context.environment.target.isWasm() && context.nativesFromHost && (live || context.developmentMetadata))
			arguments.push(compiler.CompileOptions.WASM_HOST_STACKS);
		// Instrumentation a page or benchmark reads (`haxeon build --wasm-memory-stats`, `--wasm-gc-allocation-count`).
		if (context.wasmMemoryStats)
			arguments.push("--wasm-memory-stats");
		if (context.wasmGcAllocationCount)
			arguments.push("--wasm-gc-allocation-count");
		var webRunner = context.webRunner;
		if (context.environment.target.isWasm() && webRunner != null) {
			var exports = Paths.join([webRunner, "exports.txt"]);
			if (HostFiles.exists(exports)) {
				for (line in HostFiles.readText(exports).split("\n")) {
					var name = line.trim();
					if (name != "")
						arguments.push("--export=" + name);
				}
				inputs.push(exports);
			}
		}
		// A check writes nothing, so it has no outputs and always runs; its compiler session makes a repeat cheap.
		arguments.push(context.checkOnly ? "--no-output" : "--inputs-output=" + output + ".inputs.tsv");
		// The package each source belongs to: where its `internal` declarations may be used, and, in an API description, what its
		// sources are given relative to, never as this machine's path.
		for (entry in compilerInputs.sourcePackages) {
			arguments.push(compiler.CompileOptions.SOURCE_PACKAGE + entry.argument());
			for (friend in entry.friends)
				arguments.push(compiler.CompileOptions.PACKAGE_FRIEND + entry.name + "=" + friend);
		}
		if (describe) {
			var api = context.api;
			if (api != null)
				arguments.push("--api-json=" + api.output);
			if (requireDocs)
				arguments.push(compiler.CompileOptions.REQUIRE_DOCS);
			if (api != null && api.standardLibrary)
				arguments.push("--api-standard-library");
			else
				for (root in project.rootPackage.sourceRoots)
					arguments.push("--api-source=" + root);
		}
		for (sourceRoot in compilerInputs.roots)
			arguments.push("--root=" + sourceRoot);
		if (shaderRoot != null) {
			var generated = ShaderInputs.sources(shaderRoot);
			arguments.push("--root=" + shaderRoot);
			arguments.push("--sources-file=" + generated);
			inputs.push(generated);
			inputs.push(Paths.join([shaderRoot, "shaders"]));
		}
		for (root in compilerInputs.packageRoots)
			arguments.push('--package-root=${root.packageName}=${root.path}');
		for (root in compilerInputs.dependencyRoots)
			arguments.push("--dependency-root=" + root);
		// A build compiles these packages, each as its own unit on non-Wasm targets: a check types what such a unit does
		// (`checkedPaths`), reporting what the build would. Wasm builds compile only reachable modules, not whole dependency units.
		if (context.checkOnly && !describe && !library && !context.environment.target.isWasm())
			for (unitPackage in build.BuildPlanner.unitPackages(project))
				for (path in checkedPaths(unitPackage, context.selfHosted))
					arguments.push("--check-root=" + path);
		if (library)
			for (path in checkedPaths(project.rootPackage, context.selfHosted))
				arguments.push("--check-root=" + path);
		for (projection in compilerInputs.ffiProjections)
			arguments.push("--ffi-projection=" + projection);
		for (interfacePath in compilerInputs.ffiInterfaces)
			arguments.push("--ffi-interface=" + interfacePath);
		for (resolvedPackage in project.packages.packages)
			ffiOwners(resolvedPackage, context.layout, arguments);
		// The FFI imports' outputs, which this module's FFI actions write first.
		for (ffi in compilerInputs.generatedFfi) {
			arguments.push("--ffi-interface=" + ffi.interfacePath);
			inputs.push(ffi.interfacePath);
			var projectionRoot = ffi.projectionRoot, projectionManifest = ffi.projectionManifest;
			if (projectionRoot != null && projectionManifest != null) {
				arguments.push("--root=" + projectionRoot);
				arguments.push("--sources-file=" + projectionManifest);
				inputs.push(projectionManifest);
			}
		}
		// Build-graph generated sources (`[[generate]]`), emitted before compilation.
		for (gen in compilerInputs.generatedSources) {
			arguments.push("--root=" + gen.sourceRoot);
			arguments.push("--sources-file=" + gen.manifestPath);
			inputs.push(gen.manifestPath);
			inputs.push(gen.outputPath);
		}
		// Keep the process command line short on Windows; CompilerArguments already supports
		// newline-delimited source manifests, as used by the compiler bootstrap.
		var sourceManifest = output + ".sources.txt";
		arguments.push("--sources-file=" + sourceManifest);
		for (define in compilerInputs.defines.concat(context.extraDefines))
			arguments.push("--define=" + define);
		// The committed bootstrap compiler predates the flag, and finds the standard library where it runs, in the checkout.
		if (!context.selfHosted)
			arguments.push("--stdlib=" + stdlib);
		// The passes are the request's (`CompileOptions`): the manifest's `inline: false` turns inlining off.
		if (context.scriptModule != null)
			arguments.push(CompileOptions.SCRIPT_MODULE + context.scriptModule);
		// A development build ahead of time is the one a native debugger debugs (ADR 0026): every call is a frame.
		if (!compilerInputs.inlineEnabled || (aheadOfTime && !live && context.developmentMetadata))
			arguments.push("--no-inline");
		for (rule in compilerInputs.nullSafety)
			arguments.push(CompileOptions.NULL_SAFETY + rule.argument());
		for (rule in compilerInputs.warnings(context.warnings))
			arguments.push(CompileOptions.WARNING + rule.argument());
		if ((compilerInputs.warningsAsErrors || context.warningsAsErrors) && !context.selfHosted)
			arguments.push(CompileOptions.WARNINGS_AS_ERRORS);
		for (path in compilerInputs.escapingClosures)
			arguments.push(CompileOptions.ESCAPING_CLOSURES + path);
		// Artifact builds are the default: the module depends only on the source. Live sessions opt in.
		if (live) {
			arguments.push("--live");
			// The live host calls the entry class's entry points, which nothing in the program reaches.
			if (entry != null)
				for (point in LiveEntryPoints.ALL)
					arguments.push("--export=" + entry + "." + point);
		}
		if (android && !context.checkOnly) {
			arguments.push("--baseline-output=" + output + ".hcs");
		}
		// The worker keeps a build cache unless the command asks it not to (`CompilerClient.withQueryStore`). The bootstrap
		// compiler runs without a worker, and predates the mode.
		if (context.buildCache != null && !context.selfHosted)
			arguments.push("--build-cache=" + context.buildCache);
		if (context.unitCache != null && !context.selfHosted)
			arguments.push("--unit-cache=" + context.unitCache);
		if (unitInputs != null && !context.selfHosted)
			for (unitInput in unitInputs) {
				arguments.push("--unit-input=" + unitInput);
				inputs.push(unitInput);
			}
		var baseline = context.baseline;
		if (baseline != null) {
			arguments.push("--baseline=" + baseline);
			inputs.push(baseline);
		}
		var command:String,
			argumentsWithLauncher:Array<String>,
			environment:Map<String, String>,
			// Where the compiler runs: the checkout for the bootstrap compiler, which reads `stdlib` there; else the SDK.
			directory = home;
		if (context.selfHosted) {
			var checkout = Sdk.requireSource(home, "--self-hosted"),
				artifact = Paths.join([checkout, "bootstrap", "compiler.hl"]);
			var vm = build.HashLinkPath.compilerVm(home);
			command = vm[0];
			argumentsWithLauncher = vm.slice(1).concat([artifact]).concat(arguments);
			inputs.push(command);
			inputs.push(artifact);
			inputs.push(stdlib);
			environment = CompilerClient.runtimeLibraryEnvironment(home);
			directory = checkout;
		} else {
			// A release runs only what it ships; its action names the VM, which runs the shipped bytecode without the executable.
			// A checkout's action names the VM too: the worker runs on it, built from the compiler's sources by the self-hosted
			// compiler (`CompilerSources.builder`, which is an input).
			var prebuilt = source == null ? AotCompiler.program(home) : null;
			command = source == null && prebuilt != null ? prebuilt.command[0] : build.HashLinkPath.executable(home);
			argumentsWithLauncher = arguments;
			inputs.push(command);
			// A checkout's compiler is its sources and the standard library, by their digest, which the client also checks the
			// program built ahead of time against, and what builds the worker from them; a release's is the VM and the
			// standard library it ships.
			if (compilerSourcePath != null) {
				deferredContent = sourcesContent(compilerDigest);
				inputs.push(build.CompilerSources.builder(compilerSourcePath));
			} else
				inputs.push(stdlib);
			environment = new Map();
		}
		for (paths in [compilerInputs.sources, compilerInputs.ffiProjections, compilerInputs.ffiInterfaces])
			for (path in paths)
				inputs.push(path);
		// Presentation, added as the compile runs; the committed bootstrap compiler predates it, so a self-hosted compile goes without.
		// scripts/perf-guard.py measures this request as its `cli_request` writes it: a change here goes there too.
		var reported = arguments.concat(context.reportStyle.arguments());
		var session = context.session;
		if (context.live && !context.selfHosted && session != null)
			session.liveWarmup = function():Int {
				Files.createDirectory(Paths.directory(sourceManifest)).unwrap();
				HostFiles.writeText(sourceManifest, sourcePaths.join("\n") + "\n");
				// Only a resident worker can keep what it compiles; with none there is nothing to warm.
				return CompilerClient.run(command, compilerDigest, reported, context.environment.buildRoot,
					project.root,
					output, target, () -> 0, session, true, context.compilerProfilePort);
			};
		var lint = context.lint;
		var invoke = function():Int {
			var running = context.session;
			if (context.live && running != null)
				running.liveCompiled = true;
			Files.createDirectory(Paths.directory(sourceManifest)).unwrap();
			HostFiles.writeText(sourceManifest, sourcePaths.join("\n") + "\n");
			var api = context.api, collect = api == null ? null : api.collect;
			if (collect != null) {
				collect(command, compilerDigest, reported);
				return 0;
			}
			// The bootstrap compiler runs without a worker, so it has no session to lint in.
			var activeLint = lint;
			if (activeLint != null)
				return context.selfHosted ? 0 : CompilerClient.lint(command, compilerDigest, reported,
					context.environment.buildRoot, project.root, output, target, activeLint);
			return context.selfHosted ? ProcessRunner.run(command, argumentsWithLauncher, directory,
				environment) : CompilerClient.compile(command, compilerDigest, reported,
				context.environment.buildRoot, project.root, output, target, context.session,
				context.compilerProfilePort);
		};
		if (aheadOfTime && live)
			throw new UsageError("A program compiled ahead of time cannot be patched live; build it in development mode");
		var outputs = context.checkOnly ? [] : aheadOfTime ? [
			output + ".c/hlc.h",
			output + ".c/image.c",
			output + ".c/natives.txt",
			output + ".inputs.tsv"
		] : [
			output,
			output + ".inputs.tsv",
			output + ".functions",
			output + ".build-id",
			output + ".descriptors",
			output + ".descriptors.json"
		];
		// A HashLink module also has its runtime identity and live description; a Wasm module has neither.
		if (compilerInputs.target == "hl" && !aheadOfTime && !context.checkOnly) {
			outputs.push(output + ".hli");
			outputs.push(output + ".live.json");
		}
		if (android && !context.checkOnly)
			outputs.push(output + ".hcs");
		return ExecutionAction.create(actionId, dependencies, inputs, outputs,
			'Compile Haxe package "${project.rootPackage.name}" -> $output',
			Compiler(command, argumentsWithLauncher, directory, environment, invoke),
			new ActionFlags().orderOnly().deferred(deferredContent));
	}

	/** The compiler's build mode of `context`'s build. */
	static function buildMode(context:LoweringContext):String
		return context.developmentMetadata ? BuildModes.DEVELOPMENT : context.nativeDebugInfo
			? BuildModes.OPTIMIZED_DEBUG : BuildModes.RELEASE;

	/**
	 * What of `pkg` is typed when it is checked or compiled as a unit (`--check-root=`), with whatever that imports: the
	 * `sources` its manifest lists, or every module of its source roots when it lists none. The roots of a package that lists
	 * its sources only say where imports are found, and may hold other programs' files. The committed bootstrap compiler
	 * takes only directories.
	 */
	static function checkedPaths(pkg:project.ResolvedPackage, selfHosted:Bool):Array<String>
		return selfHosted || !listsSources(pkg) ? pkg.sourceRoots : pkg.sources;

	static function listsSources(pkg:project.ResolvedPackage):Bool
		return pkg.manifest.legacySources.length > 0;

	/** Adds which FFI files `pkg` declares, for the keys of the units (`CompilerRequest.ffiOwners`). */
	static function ffiOwners(pkg:project.ResolvedPackage, layout:TargetLayout, arguments:Array<String>):Void
		for (path in pkg.ffiInterfaces.concat(pkg.ffiProjections)
			.concat([for (ffi in pkg.ffiImports) layout.ffiInterfacePath(pkg.name, ffi.config.name)]))
			arguments.push('--ffi-owner=${pkg.name}=$path');

	/**
	 * What the compiler calls the unit of `pkg` (`CompilationUnitSession.discoverDependencyPackages`): the package its scoped
	 * source roots hold, which `rootPackage` may set apart from the package's own name.
	 */
	static function unitName(pkg:project.ResolvedPackage):String {
		var rootPackage = pkg.manifest.rootPackage;
		if (rootPackage != null)
			for (sourceRoot in pkg.sourceRoots)
				if (pkg.unscopedSourceRoots.indexOf(sourceRoot) < 0)
					return rootPackage;
		return pkg.name;
	}

	/**
	 * Lowers a single dependency package `CompilationUnit` artifact into an `ExecutionAction` invoking
	 * `--compile-unit=<pkg> --unit-cache=<dir>` (ADR 0005 Migration Step 4).
	 *
	 * The action's command line and outputs depend only on `resolvedPackage`, its transitive dependency
	 * packages, the target/build-mode, `context.extraDefines` and `context.warnings` — never on whichever root project
	 * requested it — so `WorkspaceBuild.lower` (`ActionMerge.combine`) deduplicates shared library
	 * unit compilations across workspace members.
	 */
	public static function unitAction(resolvedPackage:project.ResolvedPackage, project:ResolvedProject,
			context:LoweringContext, actionId:ActionId, dependencies:Array<ActionId>,
			aheadOfTime:Bool = false):ExecutionAction {
		var home = context.compilerHome,
			source = Sdk.source(home),
			stdlib = Sdk.stdlib(home),
			compilerSource = Environment.variable("HAXEON_COMPILER_SOURCE"),
			compilerSourcePath = (compilerSource == null
				|| compilerSource == "") ? AotCompiler.sources(home) : compilerSource,
			compilerDigest = sourcesDigest(context, home, compilerSourcePath),
			unitPackages = transitiveUnitPackages(resolvedPackage, project),
			target = aheadOfTime ? "hlc" : CompilerInputs.compilerTarget(context.environment.target),
			stampPath = context.layout.compilationUnitStampPath(resolvedPackage.name),
			unitCacheDir = CompilerClient.resolvedUnitCache(context.unitCache, context.environment.buildRoot),
			sourceManifest = stampPath + ".sources.txt",
			arguments:Array<String> = [
				"--compile-unit=" + unitName(resolvedPackage),
				"--unit-cache=" + unitCacheDir,
				"--unit-stamp=" + stampPath,
				"--target=" + target,
				"--build-mode=" + buildMode(context)
			],
			inputs:Array<String> = [],
			deferredContent:Null<() -> String> = null,
			sourcePaths:Array<String> = [];

		if (aheadOfTime && !context.developmentMetadata && supportsInlineAllocation(context.environment.target.os))
			arguments.push(CompileOptions.INLINE_ALLOCATION);

		for (pkg in unitPackages) {
			var srcPkg = new compiler.SourcePackages.SourcePackage(pkg.name, pkg.root, pkg.manifest.friends);
			arguments.push(CompileOptions.SOURCE_PACKAGE + srcPkg.argument());
			for (friend in srcPkg.friends)
				arguments.push(CompileOptions.PACKAGE_FRIEND + srcPkg.name + "=" + friend);
		}
		var localWarnings:Array<compiler.WarningRule> = [], fetchedWarnings:Array<compiler.WarningRule> = [];
		for (pkg in unitPackages) {
			for (sourceRoot in pkg.sourceRoots) {
				arguments.push("--root=" + sourceRoot);
				arguments.push("--dependency-root=" + sourceRoot);
				if (pkg.unscopedSourceRoots.indexOf(sourceRoot) < 0) {
					var rootPackage = pkg.manifest.rootPackage;
					if (rootPackage != null)
						arguments.push('--package-root=$rootPackage=$sourceRoot');
					else if (pkg.manifest.scopeSourceRoots)
						arguments.push('--package-root=${pkg.name}=$sourceRoot');
				}
			}
			// Each package's settings hold in the unit as in a whole program's compile.
			var rules = CompilerInputs.packageRules(pkg);
			for (rule in rules.nullSafety)
				arguments.push(CompileOptions.NULL_SAFETY + rule.argument());
			for (rule in rules.localWarnings)
				localWarnings.push(rule);
			for (rule in rules.fetchedWarnings)
				fetchedWarnings.push(rule);
			for (projection in pkg.ffiProjections) {
				arguments.push("--ffi-projection=" + projection);
				inputs.push(projection);
			}
			for (interfacePath in pkg.ffiInterfaces) {
				arguments.push("--ffi-interface=" + interfacePath);
				inputs.push(interfacePath);
			}
			for (ffi in pkg.ffiImports) {
				var ifacePath = context.layout.ffiInterfacePath(pkg.name, ffi.config.name);
				arguments.push("--ffi-interface=" + ifacePath);
				inputs.push(ifacePath);
				if (ffi.config.projection) {
					var projRoot = context.layout.ffiProjectionPath(pkg.name, ffi.config.name),
						projManifest = context.layout.ffiProjectionManifestPath(pkg.name, ffi.config.name);
					arguments.push("--root=" + projRoot);
					arguments.push("--dependency-root=" + projRoot);
					arguments.push("--sources-file=" + projManifest);
					inputs.push(projManifest);
				}
			}
			ffiOwners(pkg, context.layout, arguments);
			for (gen in pkg.generators) {
				var generated = CompilerInputs.generatedSource(pkg, gen, context.layout);
				arguments.push("--root=" + generated.sourceRoot);
				arguments.push("--dependency-root=" + generated.sourceRoot);
				arguments.push("--sources-file=" + generated.manifestPath);
				inputs.push(generated.manifestPath);
				inputs.push(generated.outputPath);
			}
			for (src in pkg.sources) {
				sourcePaths.push(src);
				inputs.push(src);
			}
			if (pkg.manifest.closureParameters == ClosureParameters.Escaping)
				for (sourceRoot in pkg.sourceRoots)
					arguments.push(CompileOptions.ESCAPING_CLOSURES + sourceRoot);
		}
		// As `CompilerInputs.warnings` orders them: the packages' levels, the command line's, then the fetched silence.
		for (rule in localWarnings.concat(context.warnings).concat(fetchedWarnings))
			arguments.push(CompileOptions.WARNING + rule.argument());
		if (context.warningsAsErrors && !context.selfHosted)
			arguments.push(CompileOptions.WARNINGS_AS_ERRORS);
		// Without this a unit is every module of its package's roots.
		if (listsSources(resolvedPackage))
			for (path in resolvedPackage.sources)
				arguments.push("--check-root=" + path);
		std.Comparison.sort(sourcePaths);
		arguments.push("--sources-file=" + sourceManifest);
		var defines:Array<String> = [];
		for (pkg in unitPackages)
			for (d in pkg.manifest.defines)
				if (defines.indexOf(d) < 0)
					defines.push(d);
		for (d in context.extraDefines)
			if (defines.indexOf(d) < 0)
				defines.push(d);
		for (d in defines)
			arguments.push("--define=" + d);
		arguments.push("--stdlib=" + stdlib);

		var prebuilt = source == null ? AotCompiler.program(home) : null,
			command = source == null && prebuilt != null ? prebuilt.command[0] : build.HashLinkPath.executable(home),
			environment = new Map<String, String>(),
			directory = home;
		inputs.push(command);
		if (compilerSourcePath != null) {
			deferredContent = sourcesContent(compilerDigest);
			inputs.push(build.CompilerSources.builder(compilerSourcePath));
		} else
			inputs.push(stdlib);

		var reported = arguments.concat(context.reportStyle.arguments());
		var invoke = function():Int {
			Files.createDirectory(Paths.directory(sourceManifest)).unwrap();
			HostFiles.writeText(sourceManifest, sourcePaths.join("\n") + "\n");
			var status = CompilerClient.compile(command, compilerDigest, reported, context.environment.buildRoot,
				resolvedPackage.root, stampPath, target, context.session, context.compilerProfilePort);
			if (status == 0 && !HostFiles.exists(stampPath)) {
				Files.createDirectory(Paths.directory(stampPath)).unwrap();
				HostFiles.writeText(stampPath, resolvedPackage.name + "\n");
			}
			return status;
		};
		return ExecutionAction.create(actionId, dependencies, inputs, [stampPath],
			'Compile Haxe unit "${resolvedPackage.name}"',
			Compiler(command, arguments, directory, environment, invoke),
			new ActionFlags().orderOnly().deferred(deferredContent));
	}

	static function sourcesDigest(context:LoweringContext, home:String, compilerSource:Null<String>):SourcesDigest {
		var shared = context.sourcesDigest;
		if (shared == null) {
			shared = new SourcesDigest(home, compilerSource,
				context.session == null ? null : context.session.digests);
			context.sourcesDigest = shared;
		}
		return shared;
	}

	/**
	 * A checkout's compiler as a fingerprint takes it: the digest of its sources, which is taken on a thread while the rest of the
	 * build goes on, and said to be stale once (`AotCompiler.programOf`). What builds it from them is a file input.
	 */
	static function sourcesContent(digest:SourcesDigest):() -> String {
		digest.begin();
		return () -> {
			AotCompiler.programOf(digest);
			return "compiler-sources:" + digest.value();
		};
	}

	/**
	 * Returns `resolvedPackage` and its transitive dependencies in canonical dependency-first order, derived solely from
	 * `resolvedPackage`'s dependency subgraph so every workspace member produces identical `compile-unit` commands.
	 */
	static function transitiveUnitPackages(resolvedPackage:project.ResolvedPackage,
			project:ResolvedProject):Array<project.ResolvedPackage> {
		var visited = new Map<String, Bool>(),
			ordered:Array<project.ResolvedPackage> = [];
		function visit(name:String):Void {
			if (visited.exists(name))
				return;
			visited.set(name, true);
			var pkg = project.packages.get(name);
			if (pkg == null)
				return;
			var dependencies = pkg.dependencies.copy();
			std.Comparison.sort(dependencies);
			for (dep in dependencies)
				visit(dep);
			ordered.push(pkg);
		}
		visit(resolvedPackage.name);
		return ordered;
	}

	static function supportsInlineAllocation(os:TargetOs):Bool
		return os == TargetOs.Linux || os == TargetOs.MacOS || os == TargetOs.Windows;
}
