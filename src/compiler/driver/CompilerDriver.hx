package compiler.driver;

import compiler.BuildModes;
import compiler.core.DiskFiles;
import compiler.core.Verbosity;
import std.time.Clock;
import compiler.Compiler.CompileResult;
import compiler.abi.AbiChangeSchema;
import compiler.abi.AbiChangeSchema.AbiChangeRecord;
import compiler.backend.BackendTargets;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.backend.c.HlcDirectory;
import compiler.backend.c.HlcFile;
import compiler.compilation.BackendArtifacts;
import compiler.core.AllocationMeter;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.PeakProbe;
import compiler.doc.ApiJsonWriter;
import compiler.doc.ApiModelBuilder;
import compiler.doc.DocumentationCoverage;
import compiler.ffi.clang.CHeaderEmitter;
import compiler.backend.hl.HlWriter;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.Ir.IrProgram;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import std.encoding.Base64;
import std.bytes.Bytes;
import compiler.core.Paths;
import runtime.ValueText;

/** Executes one compiler request and writes its deterministic artifacts. */
class CompilerDriver {
	/**
	 * Compiles `request` and writes its artifacts. `published` runs once a live publication (patch, description, stamp) is
	 * on disk. A live edit that patches leaves the full module, its function map, build id, descriptors and `.live.full`
	 * marker to write after that; given `finishLater`, the driver leaves those writes in it for the caller to run when it
	 * likes (the compile server, after it answers the requester), else it writes them before returning. Such a caller also
	 * saves the unit cache (`CompilerSession.saveUnitCache`), which serves later builds and not this one.
	 */
	public static function compile(request:CompilerRequest, @:escaping ?progress:(String) -> Void,
			?session:CompilerSession,
			?cancellation:CancellationToken,
			?published:() -> Void, ?diagnostics:(String) -> Void, ?finishLater:FullModuleWrite):CompileResult {
		if (cancellation != null)
			cancellation.check();
		return compileWithStoreFallback(request, progress, session, false, cancellation, published, diagnostics,
			finishLater);
	}

	/**
	 * A build no later one in the process follows (`CompilerMain`): one a query store's result answers, writing and typing
	 * nothing, when everything the build it stands for read and wrote holds (`BuildResults`), and otherwise `compile`'s, whose
	 * result the store keeps for the next.
	 */
	public static function compileOnce(request:CompilerRequest, @:escaping progress:(String) -> Void,
			session:CompilerSession,
			@:escaping diagnostics:(String) -> Void):Void {
		if (request.compileUnit != null) {
			compileUnit(request, progress, session, null, diagnostics);
			return;
		}
		var startedAt = Clock.unixTime() * 1000.0, stored = session.storedBuild(request);
		if (stored == null) {
			session.recordBuild(request,
				compileWithStoreFallback(request, progress, session, true, null, null, diagnostics, null));
			return;
		}
		var printer = new DiagnosticPrinter(request, session.sourcePlaces);
		compiler.Compiler.reportStoredWarnings(request.options.warnings, stored.warnings,
			warnings -> diagnostics(printer.warnings(warnings)), request.options.warningsAsErrors);
		if (request.verbosity.atLeast(Verbosity.Detailed))
			progress("driver phases (ms): answer=" + milliseconds(Clock.unixTime() * 1000.0 - startedAt)
				+ " (reused: stored result, modules: " + stored.moduleNames.length + ")");
		if (request.verbosity.atLeast(Verbosity.Normal))
			progress("compiled " + '${request.paths.length}' + " source files -> " + request.output
				+ " (stored result)");
	}

	static function compileWithStoreFallback(request:CompilerRequest, @:escaping progress:Null<(String) -> Void>,
			session:Null<CompilerSession>, releaseSyntax:Bool, cancellation:Null<CancellationToken>,
			published:Null<() -> Void>, diagnostics:Null<(String) -> Void>,
			finishLater:Null<FullModuleWrite>):CompileResult {
		var run = prepare(request, progress, session);
		run.compiler.releaseSyntaxAfterTyping = releaseSyntax;
		if (releaseSyntax)
			run.compilerSession.saveUnitsAfterTables(request, run.report);
		try {
			return compilePrepared(run, cancellation, published, diagnostics, finishLater);
		} catch (error:compiler.query.QueryStore.StoreUnreadable) {
			if (!run.compilerSession.discardUnreadableStore(run.report, error.message))
				throw error;
			run = prepare(request, progress, run.compilerSession);
			run.compiler.releaseSyntaxAfterTyping = releaseSyntax;
			if (releaseSyntax)
				run.compilerSession.saveUnitsAfterTables(request, run.report);
			return compilePrepared(run, cancellation, published, diagnostics, finishLater);
		}
	}

	static function prepare(request:CompilerRequest, @:escaping progress:Null<(String) -> Void>,
			session:Null<CompilerSession>):DriverRun {
		var report:(String) -> Void = progress == null ? (message:String) -> {} : progress;
		// Progress at `normal`; the phase and allocation reports, which tools parse, at `detailed`; the pass reports at `diagnostic`.
		var progressReport:(String) -> Void = request.verbosity.atLeast(Verbosity.Normal)
			? report : (message:String) -> {};
		var requestStartedAt = Clock.unixTime() * 1000.0;
		// Before the first sample: a census here collects, which drops what other threads' buffers reserved and have not handed
		// out. The count includes those until a collection, so one inside a phase (the census after the write) would take a load
		// dependent amount off it.
		compiler.core.PeakProbe.mark("request-start");
		var allocationAtStart = AllocationMeter.sample();
		progressReport("loading " + '${request.paths.length}' + " sources");
		var compilerSession:CompilerSession = session == null ? new CompilerSession() : session;
		return {
			request: request,
			report: report,
			progressReport: progressReport,
			requestStartedAt: requestStartedAt,
			allocationAtStart: allocationAtStart,
			session: session,
			compilerSession: compilerSession,
			compiler: compilerSession.prepare(request, report),
			preparedAt: Clock.unixTime() * 1000.0
		};
	}

	static function compilePrepared(run:DriverRun, cancellation:Null<CancellationToken>, published:Null<() -> Void>,
			diagnostics:Null<(String) -> Void>, finishLater:Null<FullModuleWrite>):CompileResult {
		var request = run.request,
			report = run.report,
			verbosity = request.verbosity,
			progressReport = run.progressReport,
			requestStartedAt = run.requestStartedAt,
			allocationAtStart = run.allocationAtStart,
			session = run.session,
			compilerSession = run.compilerSession,
			compiler = run.compiler;
		var memoryContract = request.memoryContract == null ? null : MemoryContractCodec.load(request.memoryContract);
		// A persistent session serves interactive and batch requests alike, so the mode is set per request.
		compiler.livePatching = request.live;
		compiler.developmentMetadata = request.buildMode == "development";
		compiler.nativeDebugInfo = request.buildMode == BuildModes.OPTIMIZED_DEBUG;
		compiler.meterPasses = verbosity.atLeast(Verbosity.Diagnostic);
		compiler.cDirectory = request.options.keepSession ? null : cDirectory(request);
		var target = compiler.backendTarget, isWasm = BackendTargets.isWasm(target);
		// The Wasm backend builds the module during the compile (`WasmBackendSession`), with what the request asks of it.
		compiler.backendOptions = isWasm ? {
			target: target,
			debugNames: request.buildMode == "development",
			developmentMetadata: request.buildMode == "development",
			importMemory: request.importMemory,
			sharedMemory: request.sharedMemory == true,
			memoryBase: request.memoryBase,
			memoryContract: memoryContract,
			wasmMemoryStats: request.wasmMemoryStats,
			wasmGcAllocationCount: request.wasmGcAllocationCount,
			wasmGcStress: request.wasmGcStress,
			wasmRuntimeNeutral: request.wasmRuntimeNeutral,
			wasmLegacyExceptions: request.options.wasmLegacyExceptions,
			wasmHostStacks: request.options.wasmHostStacks,
			checkReuse: request.options.checkReuse,
			exports: request.exports,
			standardLibrary: request.stdlib,
			irCensus: request.options.irCensus
		} : null;
		var preparedAt = run.preparedAt;
		var allocationAfterPrepare = AllocationMeter.sample();
		progressReport("compiling entry " + request.entry);
		var result = compiler.compile(request.entry, cancellation, false);
		var printer = new DiagnosticPrinter(request, compilerSession.sourcePlaces),
			warned = diagnostics == null ? report : diagnostics;
		try {
			// A warning the rules raise to an error fails the compile here, which takes back the revision it would publish.
			compiler.reportWarnings(result.moduleNames, warnings -> warned(printer.warnings(warnings)));
			// An output may go to a folder that does not exist yet; writing into it failed with only "Could not open output file".
			var outputs:Array<Null<String>> = [
				request.publishedOutput, request.output,
				request.irOutput,
				request.inputsOutput, request.ffiHeader, request.baselineOutput
			];
			var ensuredDirectories:Map<String, Bool> = [];
			for (path in outputs)
				ensureParentDirectory(path, ensuredDirectories);
			if (target == HashLinkC)
				return writeC(compiler, compilerSession, result, request, report, preparedAt, finishLater == null);
			var compiledAt = Clock.unixTime() * 1000.0;
			var allocationAfterCompile = AllocationMeter.sample();
			if (cancellation != null)
				cancellation.check();
			var backendStartedAt = Clock.unixTime() * 1000.0;
			if (request.dumpFunction >= 0 && !isWasm)
				dumpFunction(result, request.dumpFunction, report);
			var outputBytes:Null<Bytes> = null,
				outputIndices:Null<Map<String, Int>> = null;
			// A live edit that patches publishes the patch and its stamp before the 40 MB module and the side files are written:
			// the host applies the patch from its own memory, and a reload waits for the `.live.full` marker that vouches for them.
			var patchBytes = isWasm ? null : BackendArtifacts.hashLink(result.artifact).patchBytes;
			var deferFullModule = !isWasm && request.live && patchBytes != null && !result.requiresReload;
			var publishedPath:String = request.publishedOutput == null ? request.output : request.publishedOutput;
			// An unchanged build leaves a publication the host may not have polled yet exactly as it is.
			var publishes = !isWasm && (!result.unchanged || !hasPublication(publishedPath, result));
			var intactOutput = !isWasm
				&& result.unchanged
				&& !publishes
				&& !deferFullModule
				&& session != null
				&& !request.options.checkReuse
				&& session.hasIntactOutput(publishedPath, BackendArtifacts.hashLink(result.artifact).buildId);
			if (!isWasm)
				deleteIfExists(request.output + ".live.full");
			if (isWasm)
				outputBytes = BackendArtifacts.wasm(result.artifact).bytes;
			else {
				outputIndices = BackendArtifacts.hashLink(result.artifact).functionIndices;
				PeakProbe.mark("write-start");
				if (!deferFullModule && !intactOutput) {
					writeModule(result, request.output, session);
					if (session != null)
						session.recordWrittenOutput(publishedPath, request.output,
							BackendArtifacts.hashLink(result.artifact).buildId);
				}
				PeakProbe.mark("write-done");
			}
			if (cancellation != null && !deferFullModule)
				cancellation.check();
			var backendDoneAt = Clock.unixTime() * 1000.0;
			var allocationAfterEncode = AllocationMeter.sample();
			var stampedAt = -1.0;
			var publishPatch = () -> {
				var build = BackendArtifacts.hashLink(result.artifact);
				var patch = build.patchBytes;
				if (patch != null)
					DiskFiles.writeBytes(request.output + ".hlp", patch);
				else
					deleteIfExists(request.output + ".hlp");
				// The host applies a patch from this summary alone and finds functions by name in the module it runs.
				var summary = request.output + ".live.patch.json";
				var identity = Base64.encode(build.runtimeIdentity.sub(4, 16)),
					reasons = [for (reason in result.reloadReasons) AbiChangeSchema.encode(reason)];
				DiskFiles.writeText(summary + ".tmp",
					publicationRecord(result.revision, result.baseRevision, null, identity, result.requiresReload,
					reasons,
					patch != null, result.changedFunctions));
				replaceFile(summary + ".tmp", summary);
				var manifest = request.output + ".live.json";
				var temporary = manifest + ".tmp";
				DiskFiles.writeText(temporary,
					publicationRecord(result.revision, result.baseRevision, result.unchanged, identity,
					result.requiresReload, reasons, patch != null, result.changedFunctions));
				replaceFile(temporary, manifest);
				// The live host reads this small stamp every tick, and the description only when the stamp changes.
				var stamp = request.output + ".live.stamp";
				DiskFiles.writeText(stamp + ".tmp", identity + ":" + result.revision);
				replaceFile(stamp + ".tmp", stamp);
				stampedAt = Clock.unixTime() * 1000.0;
				var onPublished = published;
				if (onPublished != null)
					onPublished();
				// An unchanged build kept its revision and left nothing pending.
				var status = compiler.publicationStatus();
				if (!result.unchanged && status.hasPendingRevision && status.pendingRevision == result.revision)
					compiler.acknowledgePublication(result.revision);
			};
			if (publishes && deferFullModule)
				publishPatch();
			if (isWasm) {
				if (outputBytes == null)
					throw new InternalError("Missing Wasm output bytes");
				DiskFiles.writeBytes(request.output, outputBytes);
				DiskFiles.writeText(request.output + ".functions", wasmFunctionMap(result.ir));
				// A Wasm module has no live host to acknowledge it: writing it publishes it.
				var status = compiler.publicationStatus();
				if (status.hasPendingRevision && status.pendingRevision == result.revision)
					compiler.acknowledgePublication(result.revision);
			}
			if (!isWasm && !intactOutput && !deferFullModule) {
				if (outputIndices == null)
					throw new InternalError("Missing HashLink function indices");
				DiskFiles.writeBytes(request.output + ".functions", session == null
					? functionMap(outputIndices) : session.functionMap.of(outputIndices, functionMap));
			}
			if (publishes && !deferFullModule) {
				DiskFiles.writeBytes(request.output + ".hli",
					BackendArtifacts.hashLink(result.artifact).runtimeIdentity);
				publishPatch();
			}
			// After the publication is acknowledged, so the state is the published module's.
			var baselineOutput = request.baselineOutput;
			if (baselineOutput != null)
				compilerSession.writeBaseline(baselineOutput);
			if (request.irOutput != null)
				DiskFiles.writeBytes(request.irOutput, CanonicalIrCodec.encode(result.ir));
			if (request.inputsOutput != null)
				DiskFiles.writeBytes(request.inputsOutput,
					compilerSession.inputsReport.of(compiler, result.moduleNames, request,
					compilerSession.sourcePlaces));
			if (request.ffiHeader != null && request.ffiLibrary != null)
				DiskFiles.writeText(request.ffiHeader,
					CHeaderEmitter.emit(result.ir.natives, request.ffiLibrary, result.nativeTypeDescriptors));
			// The module and what vouches for it. After a patch the host already runs, nothing waits on them but a reload, which
			// waits for the marker, and the next request, which the server serves after these writes.
			function writeFullModule():Void {
				var activeSession = session;
				if (deferFullModule) {
					var build = BackendArtifacts.hashLink(result.artifact);
					writeModule(result, request.output, activeSession);
					if (activeSession != null)
						activeSession.recordWrittenOutput(publishedPath, request.output, build.buildId);
					var indices = outputIndices;
					if (indices == null)
						throw new InternalError("Missing HashLink function indices");
					DiskFiles.writeBytes(request.output + ".functions", activeSession == null
						? functionMap(indices) : activeSession.functionMap.of(indices, functionMap));
					if (publishes)
						DiskFiles.writeBytes(request.output + ".hli", build.runtimeIdentity);
				}
				if (!intactOutput) {
					var buildId = if (isWasm) {
						var bytes = outputBytes;
						if (bytes == null)
							throw new InternalError("Missing Wasm output bytes");
						std.crypto.Sha256.digest(bytes).toHex();
					} else BackendArtifacts.hashLink(result.artifact).buildId;
					DiskFiles.writeText(request.output + ".build-id", buildId);
					compilerSession.descriptors.write(request.output, publishedPath, result.nativeTypeDescriptors);
				}
				// Every file a reload reads now belongs to the published revision; the marker is the host's licence to load them.
				if (!isWasm)
					DiskFiles.writeText(request.output + ".live.full",
						Base64.encode(BackendArtifacts.hashLink(result.artifact).runtimeIdentity.sub(4, 16)) + ":"
						+ result.revision);
				// The history this revision was assembled from is recorded beside it once the session is idle, so a session that
				// starts after this one patches the module it published. An edit against a baseline is resumed from that
				// baseline.
				if (!isWasm && request.live && request.baseline == null && activeSession != null)
					activeSession.recordLivePublication(publishedPath,
						DiskFiles.readText(request.output + ".live.full"));
			}
			if (deferFullModule && finishLater != null)
				finishLater.leave(writeFullModule);
			else
				writeFullModule();
			if (finishLater == null)
				compilerSession.saveUnitCache(request, report);
			var artifactsWrittenAt = Clock.unixTime() * 1000.0;
			var allocationAfterWrite = AllocationMeter.sample();
			if (verbosity.atLeast(Verbosity.Detailed))
				reportCosts(report, result, requestStartedAt, preparedAt, compiledAt, backendStartedAt, backendDoneAt,
					artifactsWrittenAt, stampedAt, deferFullModule, [
						AllocationMeter.delta("prepare", allocationAtStart, allocationAfterPrepare),
						AllocationMeter.delta("compile", allocationAfterPrepare, allocationAfterCompile),
						AllocationMeter.delta("encode", allocationAfterCompile, allocationAfterEncode),
						AllocationMeter.delta("write", allocationAfterEncode, allocationAfterWrite)
					], compiler.meterPasses);
			progressReport("compiled " + '${request.paths.length}' + " source files -> " + request.output);
			return result;
		} catch (error:Exception) {
			var status = compiler.publicationStatus();
			if (status.hasPendingRevision && status.pendingRevision == result.revision)
				compiler.rejectPublication(result.revision);
			throw error;
		}
	}

	/**
	 * Executes a `--no-output` request: types the program from its entry and reports its warnings, as a compile does, but
	 * generates nothing and writes no file. A type error is thrown as from `compile`.
	 */
	public static function check(request:CompilerRequest, ?progress:(String) -> Void, ?session:CompilerSession,
			?cancellation:CancellationToken, ?diagnostics:(String) -> Void,
			?finishLater:FullModuleWrite):compiler.Compiler.AnalysisResult {
		if (request.compileUnit != null)
			return compileUnit(request, progress, session, cancellation, diagnostics);
		if (!request.noOutput)
			throw new InternalError("CompilerDriver.check takes a --no-output request");
		var report = progress == null ? (message:String) -> {} : progress,
			progressReport = request.verbosity.atLeast(Verbosity.Normal) ? report : (message:String) -> {};
		progressReport("loading " + '${request.paths.length}' + " sources");
		var compilerSession = session == null ? new CompilerSession() : session;
		try {
			return checkWithSession(request, report, progressReport, compilerSession, cancellation, diagnostics,
				finishLater);
		} catch (error:compiler.query.QueryStore.StoreUnreadable) {
			if (!compilerSession.discardUnreadableStore(report, error.message))
				throw error;
			return checkWithSession(request, report, progressReport, compilerSession, cancellation, diagnostics,
				finishLater);
		}
	}

	/**
	 * Executes a `--compile-unit=<unitName>` request (ADR 0005 Migration Step 4): compiles and lowers
	 * the unit's modules (seeding from `stdlib` and any already-cached dependency `.hxcu` units in
	 * `request.unitCache`), captures and stores `<unitName>/<cacheKey>.hxcu`, and exits without linking
	 * or emitting a backend binary.
	 */
	public static function compileUnit(request:CompilerRequest, ?progress:(String) -> Void, ?session:CompilerSession,
			?cancellation:CancellationToken, ?diagnostics:(String) -> Void):compiler.Compiler.AnalysisResult {
		var unitName = request.compileUnit;
		if (unitName == null)
			throw new InternalError("CompilerDriver.compileUnit takes a --compile-unit request");
		var report = progress == null ? (message:String) -> {} : progress,
			progressReport = request.verbosity.atLeast(Verbosity.Normal) ? report : (message:String) -> {};
		var compilerSession = session == null ? new CompilerSession() : session;
		if (compilerSession.answerUnit(request, unitName)) {
			progressReport('unit $unitName is in the unit cache');
			return nothingAnalyzed();
		}
		progressReport('compiling unit $unitName (' + '${request.paths.length}' + " sources)");
		try {
			return compileUnitWithSession(request, unitName, report, progressReport, compilerSession, cancellation,
				diagnostics);
		} catch (error:compiler.query.QueryStore.StoreUnreadable) {
			if (!compilerSession.discardUnreadableStore(report, error.message))
				throw error;
			return compileUnitWithSession(request, unitName, report, progressReport, compilerSession, cancellation,
				diagnostics);
		}
	}

	/** A result served without typing. */
	@:allow(compiler.driver)
	static function nothingAnalyzed(?names:Array<String>, elapsed:Float = 0.0):compiler.Compiler.AnalysisResult
		return {
			moduleNames: names ?? [],
			retyped: [],
			diagnosticModules: [],
			elapsedMs: elapsed,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: [],
			typedefMutations: [],
			discardedResults: [],
			unclosedDisposables: [],
			mutexDeferReleases: [],
			moduleNamespaceUses: [],
			checkedBodies: []
		};

	static function compileUnitWithSession(request:CompilerRequest, unitName:String, @:escaping report:(String) -> Void,
			progressReport:(String) -> Void, compilerSession:CompilerSession, cancellation:Null<CancellationToken>,
			diagnostics:Null<(String) -> Void>):compiler.Compiler.AnalysisResult {
		var compiler = compilerSession.prepare(request, report);
		var roots = unitRootModules(compiler, request, unitName);
		var result = compiler.analyze(request.entry, cancellation, {
			requireEntry: false,
			roots: roots,
			indexSemantics: false,
			lowers: true
		});
		var printer = new DiagnosticPrinter(request, compilerSession.sourcePlaces),
			warned = diagnostics == null ? report : diagnostics,
			clean = true;
		compiler.reportWarnings(roots, warnings -> {
			clean = false;
			warned(printer.warnings(warnings));
		});
		var saved = compilerSession.saveSingleUnitCache(request, unitName, report), directory = request.unitCache;
		if (clean && saved != null && directory != null)
			CompilationUnitSession.markChecked(request, directory, saved);
		progressReport('compiled unit $unitName (' + '${result.moduleNames.length}' + " modules)");
		return result;
	}

	static function unitRootModules(compiler:compiler.Compiler, request:CompilerRequest,
			unitName:String):Array<String> {
		if (unitName == "stdlib")
			return compiler.loadStandardLibrary();
		// A package that lists its sources is compiled from those, not from all that its roots hold.
		if (request.checkRoots.length > 0)
			return describedModules(compiler, request.checkRoots);
		var discovered = CompilationUnitSession.discoverDependencyPackages(request);
		for (pkg in discovered)
			if (pkg.unitName == unitName)
				return pkg.moduleNames.copy();
		var prefix = unitName + ".";
		var matched:Array<String> = [];
		for (name => state in compiler.modules)
			if (!state.source.isStandardLibrarySource && (name == unitName || name.startsWith(prefix)))
				matched.push(name);
		if (matched.length == 0)
			for (name => state in compiler.modules)
				if (!state.source.isStandardLibrarySource && state.isSourceFile())
					matched.push(name);
		std.Comparison.sort(matched);
		return matched;
	}

	/**
	 * The modules of the dependency packages a build compiles (`CompilerRequest.checkRoots`), which a check types with its
	 * entry: under their package's name where the root is a package's (`--package-root`), as their compilation unit names them,
	 * and those loaded from the files among them.
	 */
	static function checkedPackageModules(request:CompilerRequest, compiler:compiler.Compiler):Array<String> {
		var modules:Array<String> = [], seen:Map<String, Bool> = [], files:Array<String> = [];
		for (root in request.checkRoots) {
			if (DiskFiles.exists(root) && !DiskFiles.isDirectory(root)) {
				files.push(root);
				continue;
			}
			var prefix:Null<String> = null, key = Paths.normalize(root);
			for (packageRoot in request.packageRoots)
				if (Paths.normalize(packageRoot.path) == key)
					prefix = packageRoot.packageName;
			for (name in compiler.modules.CompilationUnitBuilder.scanPackageUnit([root], prefix, null).moduleNames)
				if (!seen.exists(name)) {
					seen.set(name, true);
					modules.push(name);
				}
		}
		// No file means no module here, where `describedModules` takes an empty list for every module.
		if (files.length > 0)
			for (name in describedModules(compiler, files))
				if (!seen.exists(name)) {
					seen.set(name, true);
					modules.push(name);
				}
		return modules;
	}

	/**
	 * The root modules a check of `request` types beside its entry (`checkWithSession`), which an editor's analysis or query in
	 * that check's session includes too (`cli.CompilerServer`) so the session's program stays the check's instead of shrinking and
	 * expanding between them.
	 */
	public static function checkRoots(request:CompilerRequest, compiler:compiler.Compiler):Array<String> {
		var describes = request.apiJsonOutput != null || request.options.requireDocumentation,
			hasEntry = request.entry != ModuleReachability.NO_ENTRY;
		return !describes ? (hasEntry ? checkedPackageModules(request,
			compiler) : describedModules(compiler,
			request.checkRoots)) : request.apiStandardLibrary
			? compiler.loadStandardLibrary() : describedModules(compiler,
			request.apiSources);
	}

	static function checkWithSession(request:CompilerRequest, @:escaping report:(String) -> Void,
			progressReport:(String) -> Void, compilerSession:CompilerSession, cancellation:Null<CancellationToken>,
			diagnostics:Null<(String) -> Void>,
			finishLater:Null<FullModuleWrite>):compiler.Compiler.AnalysisResult {
		// Stored check results are only consulted before a session has an in-memory compiler (`storedResult`).
		var started = Clock.unixTime() * 1000.0,
			key = compilerSession.hasCompiler() ? null : compilerSession.checkKey(request);
		if (key != null) {
			var stored = compilerSession.storedCheck(request, key);
			if (stored != null) {
				if (cancellation != null)
					cancellation.check();
				var printer = new DiagnosticPrinter(request, compilerSession.sourcePlaces),
					warned = diagnostics == null ? report : diagnostics;
				compiler.Compiler.reportStoredWarnings(request.options.warnings, stored.warnings,
					warnings -> warned(printer.warnings(warnings)), request.options.warningsAsErrors);
				progressReport('checked ${stored.moduleNames.length} modules (stored result)');
				return nothingAnalyzed(stored.moduleNames, Clock.unixTime() * 1000.0 - started);
			}
		}
		var compiler = compilerSession.prepare(request, report),
			apiJsonOutput = request.apiJsonOutput;
		// A description covers every source it was given, not only what an entry reaches: each loaded module but the standard
		// library's is typed as a root, or each of the standard library's when it is what is described. Without an entry, those
		// roots are the whole program.
		var describes = apiJsonOutput != null || request.options.requireDocumentation,
			hasEntry = request.entry != ModuleReachability.NO_ENTRY,
			roots = checkRoots(request, compiler);
		progressReport(hasEntry ? "checking entry " + request.entry : "checking " + roots.length + " modules");
		var result = compiler.analyze(request.entry, cancellation, {
			requireEntry: hasEntry,
			roots: roots,
			indexSemantics: false,
			describesDeclarations: describes,
			fastCheck: !describes,
			auditsNoGc: true
		}),
			printer = new DiagnosticPrinter(request, compilerSession.sourcePlaces),
			warned = diagnostics == null ? report : diagnostics;
		compiler.reportWarnings(result.moduleNames, warnings -> warned(printer.warnings(warnings)));
		if (key != null)
			compilerSession.recordCheck(request, key, result.moduleNames);
		else if (request.queryStore.match(ReadWrite(_))) {
			if (finishLater != null) {
				final names = result.moduleNames;
				finishLater.leave(() -> {
					var deferredKey = compilerSession.checkKey(request);
					if (deferredKey != null)
						compilerSession.recordCheck(request, deferredKey, names);
				});
			} else {
				var warmKey = compilerSession.checkKey(request);
				if (warmKey != null)
					compilerSession.recordCheck(request, warmKey, result.moduleNames);
			}
		}
		progressReport("checked " + '${result.moduleNames.length}' + " modules");
		if (describes) {
			var model = describeAnalysis(request, compiler, roots);
			writeApiModel(request, model);
			if (request.options.requireDocumentation) {
				var missing = DocumentationCoverage.missing(model);
				if (missing.length > 0)
					throw new CompileError(missing[0], missing.slice(1));
			}
		}
		return result;
	}

	/**
	 * The API model of `roots`, the modules `request` describes, from the analysis `compiler` last made; for `relocated` and
	 * `within`, see `ApiModelBuilder.build`.
	 */
	public static function describeAnalysis(request:CompilerRequest, compiler:compiler.Compiler, roots:Array<String>,
			?relocated:Map<String, String>, ?within:Map<String, Bool>):compiler.doc.ApiModel {
		var semantic = compiler.state.semanticProgram;
		if (semantic == null)
			throw new InternalError("An analysis keeps its semantic program");
		var sourceRoots = request.roots.copy();
		for (root in request.packageRoots)
			sourceRoots.push(root.path);
		return ApiModelBuilder.build(semantic, compiler.modules, sourceRoots, roots,
			new compiler.SourcePackages(request.options.sourcePackages), request.stdlib, false, relocated, within);
	}

	/** Writes `model` where `request` asks for it (`--api-json`), if it does. */
	public static function writeApiModel(request:CompilerRequest, model:compiler.doc.ApiModel):Void {
		var path = request.apiJsonOutput;
		if (path == null)
			return;
		DiskFiles.createDirectory(Paths.directory(absolutePath(path)));
		DiskFiles.writeText(path, ApiJsonWriter.emit(model));
	}

	/**
	 * The modules an API description covers, typed as the roots of its analysis: those loaded from `sources` (`describedIn`). What
	 * a package keeps to itself is written `internal`, and described so.
	 */
	static function describedModules(compiler:compiler.Compiler, sources:Array<String>):Array<String> {
		var directories = sourceDirectories(sources), result:Array<String> = [];
		for (name => state in compiler.modules)
			if (describedIn(state, directories))
				result.push(name);
		std.Comparison.sort(result);
		return result;
	}

	/**
	 * Whether a check of `request` holds `state`'s module to its documentation (`CompileOptions.requireDocumentation`): one of the
	 * modules it describes, of the standard library when that is what is described.
	 */
	public static function requiresDocumentation(request:CompilerRequest, state:ModuleState):Bool {
		if (!request.options.requireDocumentation)
			return false;
		if (request.apiStandardLibrary)
			return state.source.isStandardLibrarySource && state.isSourceFile();
		return describedIn(state, sourceDirectories(request.apiSources));
	}

	/**
	 * Whether an API description of `directories` (none for every source; a file is taken for itself) covers `state`'s module:
	 * one loaded from a file of them that is not the standard library's. `physicalPath` is the file to go by, the module's own by default.
	 */
	public static function describedIn(state:ModuleState, directories:Array<String>, ?physicalPath:String):Bool {
		if (state.source.isStandardLibrarySource || !state.isSourceFile())
			return false;
		if (directories.length == 0)
			return true;
		var file = absolutePath(physicalPath ?? state.source.physicalPath);
		for (directory in directories)
			if (file.startsWith(directory) || Paths.addTrailingSlash(file) == directory)
				return true;
		return false;
	}

	/** `sources` as `describedIn` takes them. */
	public static function sourceDirectories(sources:Array<String>):Array<String>
		return [for (source in sources) Paths.addTrailingSlash(absolutePath(source))];

	static function absolutePath(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([DiskFiles.workingDirectory(), path]));

	/**
	 * The `detailed` reports: where the request's time and allocations went, phase by phase; and pass by pass when the compile
	 * metered its passes (`Compiler.meterPasses`, at `diagnostic`).
	 */
	static function reportCosts(report:(String) -> Void, result:CompileResult, requestStartedAt:Float, preparedAt:Float,
			compiledAt:Float, backendStartedAt:Float, backendDoneAt:Float, artifactsWrittenAt:Float, stampedAt:Float,
			deferFullModule:Bool, driverAllocations:Array<PhaseAllocation>, passes:Bool):Void {
		report("driver phases (ms): prepare="
			+ milliseconds(preparedAt - requestStartedAt)
			+ " compile="
			+ milliseconds(compiledAt - preparedAt)
			+ " encode="
			+ milliseconds(backendDoneAt - backendStartedAt)
			+ " write="
			+ milliseconds(artifactsWrittenAt - backendDoneAt)
			+ (stampedAt < 0 ? "" : " stamp=" + milliseconds(stampedAt - requestStartedAt)
			+ (deferFullModule ? " (patch first)" : "")));
		report(phaseReport(result, backendDoneAt - backendStartedAt));
		var visits = result.metrics.stageVisits;
		if (visits != null)
			report(visits.report());
		var stages = result.metrics.frontendStages;
		if (stages != null)
			report("frontend " + compiler.compilation.FrontendCompilation.stagesReport(stages));
		if (passes) {
			report("ir passes (ms/MB/k objects): "
				+ [for (entry in result.metrics.irPassCosts) entry.name + "=" + Math.round(entry.milliseconds) + "/"
				+ Math.round(entry.bytes / 104857.6) / 10 + "/"
				+ Math.round(entry.count / 1000.0)].join(" "));
			report("ir pass functions (read/made/dropped): "
				+ [for (entry in result.metrics.irPassCosts) entry.name + "=" + entry.read + "/" + entry.made + "/"
				+ entry.dropped].join(" "));
		}
		report(allocationReport("compiler allocation phases:", result.metrics.allocationPhases));
		report(allocationReport("driver allocation phases:", driverAllocations));
	}

	/**
	 * A C build (docs/design/AOT_BACKEND.md): the sources go to `OUTPUT.c/`, from which the SDK's CMake package builds the
	 * executable (`haxeon_add_c_executable`). Like a Wasm module, it has no live host: writing it publishes it.
	 */
	static function writeC(owner:compiler.Compiler, session:CompilerSession, result:CompileResult,
			request:CompilerRequest,
			@:escaping report:(String) -> Void, preparedAt:Float, savesUnits:Bool):CompileResult {
		var compiledAt = Clock.unixTime() * 1000.0;
		// The sources are written in place, so a C build (this one's or an app runner's) compiles only those that changed. A compile
		// that keeps no session wrote them as it made them (`Compiler.cDirectory`): one that fails after that leaves some of
		// them, and the next one that succeeds makes the directory whole again.
		var published = request.publishedOutput == null ? request.output : request.publishedOutput;
		var sources = BackendArtifacts.c(result.artifact).files, directory = cDirectory(request);
		var buildId = cBuildId(sources), files = sources.concat([buildIdSource(buildId)]);
		var changed = writeCSources(files, directory);
		DiskFiles.writeText(published + ".build-id", buildId);
		// What the program was compiled from, which a project build reads to know when to compile it again.
		if (request.inputsOutput != null)
			DiskFiles.writeBytes(request.inputsOutput,
				session.inputsReport.of(owner, result.moduleNames, request, session.sourcePlaces));
		var writtenAt = Clock.unixTime() * 1000.0;
		report("driver phases (ms): compile=" + milliseconds(compiledAt - preparedAt) + " write-c="
			+ milliseconds(writtenAt - compiledAt));
		report(phaseReport(result, 0));
		var status = owner.publicationStatus();
		if (status.hasPendingRevision && status.pendingRevision == result.revision)
			owner.acknowledgePublication(result.revision);
		report('wrote ${files.length} C sources ($changed changed) -> $directory');
		if (savesUnits)
			session.saveUnitCache(request, report);
		return result;
	}

	/**
	 * A C build's id, as `.build-id` beside a module holds a module's: the digest of every source's path and text, so two
	 * builds share it exactly when they compile the same program.
	 */
	static function cBuildId(files:Array<HlcFile>):String {
		var lines = [for (file in files) file.path + " " + file.digest];
		std.Comparison.sort(lines);
		return std.crypto.Sha256.digest(Bytes.ofString("haxeon-c-build-v1\n" + lines.join("\n"))).toHex();
	}

	/**
	 * The source that links the build id into the executable, where the program reads it (`ProgramIdentity.linked`). A file of
	 * its own: the id changes with every edit, and image.c, the other file that does, is slow to compile.
	 */
	static function buildIdSource(buildId:String):HlcFile
		return HlcFile.ofString("build_id.c", 'const char hlc_build_id[] = "$buildId";\n');

	/** Where the C sources of `request` go: beside the published output, under its name rather than a request's staging one. */
	static function cDirectory(request:CompilerRequest):String
		return (request.publishedOutput == null ? request.output : request.publishedOutput) + ".c";

	/**
	 * Writes a C build's `files` into `directory`; returns how many changed. A file whose text did not change is not written,
	 * so the C build compiles only what an edit changed; one the backend wrote already is not written again. Files of an earlier
	 * build that this one lacks are removed.
	 */
	static function writeCSources(files:Array<HlcFile>, path:String):Int {
		var directory = new HlcDirectory(path), changed = 0;
		for (file in files) {
			var bytes = file.bytes;
			if (bytes == null ? file.changed : directory.write(file.path, bytes, bytes.length))
				changed++;
		}
		directory.removeOthers(files);
		return changed;
	}

	/**
	 * The text of a live publication's `.live.json` and, without `unchanged`, of its `.live.patch.json`: what the live host
	 * reads.
	 */
	static function publicationRecord(revision:Int, baseRevision:Int, unchanged:Null<Bool>, moduleIdentity:String,
			requiresReload:Bool, reasons:Array<AbiChangeRecord>, patchAvailable:Bool,
			changedFunctions:Array<String>):String {
		var out = JsonText.writer().beginObject();
		out.name("revision").int(revision).name("baseRevision").int(baseRevision);
		if (unchanged != null)
			out.name("unchanged").bool(unchanged);
		out.name("moduleIdentity").string(moduleIdentity).name("requiresReload").bool(requiresReload);
		out.name("reloadReasons").beginArray();
		for (reason in reasons) {
			out.beginObject().name("code").string(reason.code).name("entityId").string(reason.entityId);
			out.name("entityKind").string(reason.entityKind).endObject();
		}
		out.endArray().name("patchAvailable").bool(patchAvailable);
		return out.name("changedFunctions").strings(changedFunctions).endObject().toString();
	}

	/** Keep the last patch available until the live host has had a chance to observe its stamp. */
	static function hasPublication(output:String, result:CompileResult):Bool {
		var stamp = output + ".live.stamp";
		return DiskFiles.exists(stamp)
			&& DiskFiles.exists(output + ".live.json")
			&& DiskFiles.exists(output + ".hli")
			&& DiskFiles.readText(stamp)
			== Base64.encode(BackendArtifacts.hashLink(result.artifact).runtimeIdentity.sub(4, 16))
			+ ":" + result.revision;
	}

	static function writeModule(result:CompileResult, output:String, session:Null<CompilerSession>):Void {
		var build = BackendArtifacts.hashLink(result.artifact);
		if (session == null)
			HlWriter.saveSegments(BackendArtifacts.hashLinkBytes(build), output);
		else
			session.writeHashLink(build, output);
	}

	static function deleteIfExists(path:String):Void
		if (DiskFiles.exists(path))
			DiskFiles.deleteFile(path);

	static function phaseReport(result:CompileResult, outputBackendMs:Float):String {
		var metrics = result.metrics;
		return "compiler phases (reused: " + metrics.reuse + ", linked functions: " + metrics.linkedFunctions
			+ ", of which re-indexed: " + metrics.movedFunctions + ", stage rewrites: " + metrics.stageRewrites
			+ ", facts moved: " + metrics.factsMoved + ", retyped functions: " + metrics.retypedFunctions
			+ ", modules parsed: " + metrics.modulesParsed
			+ (metrics.sectionsEncoded == null ? "" : ", sections encoded: " + metrics.sectionsEncoded)
			+ (metrics.storedBodiesDecoded == null ? "" : ", stored bodies decoded: " + metrics.storedBodiesDecoded)
			+ (metrics.storedModulesRestored == null
			? "" : ", stored modules restored: " + metrics.storedModulesRestored)
			+ ") (ms): snapshot="
			+ milliseconds(metrics.transactionSnapshotMs) + " candidate="
			+ milliseconds(metrics.candidateSetupMs) + " frontend=" + milliseconds(metrics.frontendMs)
			+ " (graph=" + milliseconds(metrics.frontendGraphMs) + " parse=" + milliseconds(metrics.graphParseMs)
			+ " dependencies="
			+ milliseconds(metrics.graphDependencyMs) + " initialization=" + milliseconds(metrics.graphInitializationMs)
			+ " semantic="
			+ milliseconds(metrics.semanticAssemblyMs) + " (alias-setup=" + milliseconds(metrics.semanticAliasMs)
			+ " canonicalization="
			+ milliseconds(metrics.semanticCanonicalizationMs) + " contribution-reuse="
			+ milliseconds(metrics.semanticContributionReuseMs)
			+ " contribution-rebuild=" + milliseconds(metrics.semanticContributionRebuildMs) + " invalidation="
			+ milliseconds(metrics.semanticInvalidationMs) + " semantic-bytes="
			+ '${metrics.semanticAllocatedBytes}' + "))" + " typing/lowering="
			+ milliseconds(metrics.typingLoweringMs) + " (analysis=" + milliseconds(metrics.analysisMs)
			+ " (declarations=" + milliseconds(metrics.declarationMs) + " shapes="
			+ milliseconds(metrics.shapeConnectionMs) + " signatures=" + milliseconds(metrics.signatureTypingMs)
			+ ") setup="
			+ milliseconds(metrics.typerSetupMs) + " no-return=" + milliseconds(metrics.typerNoReturnMs) + " metadata="
			+ milliseconds(metrics.typerMetadataMs) + " class-bodies=" + milliseconds(metrics.typerClassBodiesMs)
			+ " function-bodies="
			+ milliseconds(metrics.typerFunctionBodiesMs) + " generated=" + milliseconds(metrics.typerGeneratedMs)
			+ " body-transition="
			+ milliseconds(metrics.bodyTransitionMs) + " assembly=" + milliseconds(metrics.typerAssemblyMs)
			+ " finalization="
			+ milliseconds(metrics.finalizationTransitionMs) + " ir-generation=" + milliseconds(metrics.irGenerationMs)
			+ ")" + " ir-assembly=" + milliseconds(metrics.irAssemblyMs) + " abi="
			+ milliseconds(metrics.abiPlanningMs) + " incremental-backend=" + milliseconds(metrics.backendAssemblyMs)
			+ " (assembler-copy="
			+ milliseconds(metrics.backendAssemblerCopyMs) + " cache-preparation="
			+ milliseconds(metrics.backendCachePreparationMs) + " backend-lowering="
			+ milliseconds(metrics.backendLoweringMs) + " publication=" + milliseconds(metrics.backendPublicationMs)
			+ " snapshots="
			+ milliseconds(metrics.backendSnapshotMs) + " verify=" + milliseconds(metrics.backendVerificationMs)
			+ " lower-metadata="
			+ milliseconds(metrics.backendMetadataMs) + " lower-functions="
			+ milliseconds(metrics.backendFunctionLoweringMs) + " lower-debug="
			+ milliseconds(metrics.backendDebugAssemblyMs) + " lower-finalize="
			+ milliseconds(metrics.backendFinalizationMs) + ") patch="
			+ milliseconds(metrics.patchEncodingMs) + " finalize=" + milliseconds(metrics.finalizeMs)
			+ " output-backend=" + milliseconds(outputBackendMs);
	}

	static inline function milliseconds(value:Float):String
		return '${Math.round(value * 100.0) / 100.0}';

	static function allocationReport(prefix:String, phases:Array<PhaseAllocation>):String {
		var values = [prefix];
		for (phase in phases) {
			values.push(phase.name + "-bytes=" + '${phase.bytes}');
			values.push(phase.name + "-count=" + '${phase.count}');
			values.push(phase.name + "-gcs=" + '${phase.collections}');
			values.push(phase.name + "-gc-ms=" + milliseconds(phase.markMicros / 1000.0));
		}
		return values.join(" ");
	}

	/** Creates the folder an output file goes in when it is missing, so a compile can write to a new folder. */
	static function ensureParentDirectory(path:Null<String>, ?seen:Map<String, Bool>):Void {
		if (path == null)
			return;
		var directory = Paths.directory(path);
		if (directory == "")
			return;
		if (seen != null) {
			if (seen.exists(directory))
				return;
			seen.set(directory, true);
		}
		if (DiskFiles.exists(directory)) {
			if (!DiskFiles.isDirectory(directory))
				throw new InternalError('Output folder "$directory" exists and is not a directory');
			return;
		}
		try
			DiskFiles.createDirectory(directory)
		catch (error:Exception)
			throw new InternalError('Could not create the output folder $directory: ${error.message}');
	}

	/**
	 * Renames over an existing file. On Windows a rename fails while another process has the destination open, as the
	 * live host briefly has the stamp every tick, so this retries for up to half a second before giving up. `rename` replaces
	 * the file, where the plain rename would wait for the new one to be written out (`std.fs.PublishedFile`).
	 */
	public static function replaceFile(from:String, to:String, ?rename:(String, String) -> Void):Void {
		var move = rename ?? DiskFiles.rename;
		var attempt = 0;
		while (true) {
			try {
				move(from, to);
				return;
			} catch (error:Exception) {
				if (++attempt >= 50)
					throw error;
				Clock.sleep(0.01);
			}
		}
	}

	static function dumpFunction(result:CompileResult, index:Int, report:(String) -> Void):Void {
		var module = BackendArtifacts.hashLink(result.artifact).module, relocations = module.relocations;
		for (position in 0...module.functions.length)
			if ((relocations == null ? module.functions[position].functionIndex : relocations.functionIndices[position])
				== index) {
				// A sectioned build's function is shown with this module's indices.
				var fn = relocations == null ? module.functions[position] : relocations.materialize(position,
					new compiler.backend.hl.incremental.HlSymbolRequest.HlRemap());
				report('function ${fn.functionIndex} type=${fn.type} registers=${[for (register in fn.registers) ValueText.of(register)].join(",")}');
				for (instructionIndex in 0...fn.opcodes.length)
					report('$instructionIndex\t${fn.opcodes[instructionIndex]}');
			}
	}

	static function functionMap(indices:Map<String, Int>):Bytes {
		var names = [for (name in indices.keys()) name];
		std.Comparison.sort(names);
		var buf = new std.bytes.BytesBuffer();
		var digits = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
		for (name in names) {
			var idx = indices.get(name) ?? 0;
			if (idx == 0) {
				buf.addByte("0".code);
			} else {
				if (idx < 0) {
					buf.addByte("-".code);
					idx = -idx;
				}
				var count = 0;
				while (idx > 0) {
					digits[count++] = "0".code + (idx % 10);
					idx = Math.trunc(idx / 10);
				}
				while (count > 0)
					buf.addByte(digits[--count]);
			}
			buf.addByte("\t".code);
			buf.addString(name);
			buf.addByte("\n".code);
		}
		return buf.getBytes();
	}

	static function wasmFunctionMap(program:IrProgram):String {
		var index = 0, lines:Array<String> = [];
		for (fn in program.functions) {
			if (fn.name == "__entry")
				continue;
			lines.push('${index++}' + "\t" + fn.name);
		}
		return lines.join("\n") + (lines.length == 0 ? "" : "\n");
	}
}

/** A request the driver prepared the session for (`CompilerDriver.prepare`), with what its reports count from. */
private typedef DriverRun = {
	final request:CompilerRequest;
	final report:(String) -> Void;
	final progressReport:(String) -> Void;
	final requestStartedAt:Float;
	final allocationAtStart:compiler.core.AllocationMeter.AllocationSnapshot;
	final session:Null<CompilerSession>;
	final compilerSession:CompilerSession;
	final compiler:compiler.Compiler;
	final preparedAt:Float;
}

/** The full module's writes a live patch leaves to its caller (`CompilerDriver.compile`'s `finishLater`). */
class FullModuleWrite {
	var write:Null<() -> Void> = null;

	/** Whether the compile left writes that have not run: false before it does, and when it wrote everything itself. */
	public var pending(get, never):Bool;

	public function new() {}

	function get_pending():Bool
		return write != null;

	public function leave(@:escaping write:() -> Void):Void
		this.write = write;

	/**
	 * Runs the writes left, if any, and lets go of them first: they hold the compile's whole result, which a server waiting for
	 * its next request must not keep through a reference to this, on its stack or elsewhere.
	 */
	public function run():Void {
		var pending = write;
		write = null;
		if (pending != null)
			pending();
	}
}
