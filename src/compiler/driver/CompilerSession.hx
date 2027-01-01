package compiler.driver;

import compiler.compilation.SourceManifestLoader;
import compiler.compilation.SourceManifestLoader.SourcePlacer;
import compiler.compilation.SourceManifestLoader.SourcePlaces;
import compiler.core.DiagnosticFormat;
import compiler.core.DiskFiles;
import compiler.core.ErrorStream;
import compiler.core.Verbosity;
import compiler.modules.PackageSourceRoot;
import compiler.query.QueryStoreFiles;
import std.process.Environment;
import std.process.OperatingSystem;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlWriter;
import compiler.compilation.HlArtifact;
import compiler.compilation.BuildResults;
import compiler.compilation.BuildResults.StoredBuild;
import compiler.compilation.SessionState;
import compiler.core.FileVersion;
import compiler.core.InternalError;
import compiler.core.JsonText;
import std.json.JsonWriter;
import compiler.core.Paths;
import compiler.core.WasmHostFfi;
import compiler.driver.CompilerRequest.CompileSessionMode;
import compiler.driver.CompilerRequest.QueryStoreMode;
import compiler.service.EditorMessages.EditorAnalysis;
import compiler.service.EditorMessages.SourceOverlay;
import compiler.driver.LiveRefusal;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ffi.FfiRegistry.FfiInterfaceSource;
import compiler.ffi.FfiRegistry.FfiProjectionSource;
import compiler.ffi.hxi.HxiInterfaceOrder;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrPosition;
import compiler.ir.IrPassScratch;
import compiler.core.ColdArena;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.passes.objects.IrDevirtualization;
import compiler.modules.CodeIdentityTable;
import compiler.query.QueryDatabase;
import compiler.query.QueryStore.SegmentChecksum;
import compiler.query.QueryStore.StoreUnreadable;
import compiler.query.QueryStore.StoredQueries;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.ScopeScratch;
import std.bytes.Bytes;
import std.fs.FileStamp;
import runtime.SystemRandom;
import std.text.Format;

private typedef SourceRead = {
	final version:Bytes;
	final text:String;
	final settled:Bool;
}

/** One reusable semantic compiler, reset whenever its source/FFI configuration changes. */
class CompilerSession {
	var compiler:Null<Compiler>;

	/** A verified disk snapshot is disposable and must never become the session for a body query. */
	var editorSnapshot:Null<Compiler>;
	var configuration:Null<String>;

	/**
	 * Whether the session's compiles run the reuse checks (`CompileOptions.checkReuse`): not part of its configuration, as they
	 * change nothing a compile makes, but a compile without them lets go of what only they read, so turning them on or off starts the
	 * session over.
	 */
	var checksReuse = false;
	var keepsSession = true;
	var unrecordedPublication:Null<{output:String, marker:String}>;
	var requestSources:Map<String, String> = [];

	/**
	 * Each source file's text as the session last read it, with the file's version then (`FileVersion`): a request whose file
	 * still has that version takes the text without reading the file. A version is trusted once a later request has read the
	 * file at it again, so a write that left the version as it was (the same size, within the file system's timestamp
	 * resolution of the read) is read by that later request.
	 */
	var sourceReads:Map<String, SourceRead> = [];

	/**
	 * Where the manifest's files were placed (`SourceManifestLoader.load`), for the same roots: the configuration names them. The
	 * manifest itself is not the configuration: a file added to it or gone from it changes the program as an edit does.
	 */
	public var sourcePlaces(default, null) = new SourcePlaces();

	/** The inputs report's rows, kept for the next build's report (`InputsReport`). */
	public var inputsReport(default, null) = new InputsReport();

	/**
	 * The build of the compiler its live history is keyed by: the running program's fingerprint
	 * (`CodeIdentityTable.compilerVersion`) unless one is given.
	 */
	final compilerBuild:Null<String>;

	/** How many segments a query store grows to before the session writes it whole again (`saveQueryStore`). */
	static inline final QUERY_STORE_SEGMENTS = 16;

	public function new(?compilerBuild:String)
		this.compilerBuild = compilerBuild;

	/**
	 * A build whose IR stages made at least this many functions (`IrStageMemos.rewrites`), as a cold one or a changed
	 * declaration's does, leaves enough packed in the heap for `betweenBuilds` to be worth moving; a body edit makes a few.
	 */
	static inline final COLD_REWRITES = 4096;

	/** The stages' build (`IrStageMemos.build`) whose data `betweenBuilds` last moved, as its count stays while no stage runs. */
	var coldBuild = 0;

	/** Whether the last build remade much and what it kept has not been moved yet: the host then gives `betweenBuilds` a directory. */
	public function remadeMuch():Bool {
		var current = compiler;
		if (current == null)
			return false;
		var memos = current.sessionScope.stageMemos;
		return memos.build != coldBuild && memos.rewrites >= COLD_REWRITES;
	}

	/**
	 * Holds packed the IR forms the last build kept (`IrStageMemos.pack`) and the syntax bodies the session keeps
	 * (`SessionState.packBodies`), for a host with a moment between builds once the requester has its answer: the work then
	 * stays off the edit's path. Else the next build packs them before it starts.
	 * With a cold directory, move the packed data on this walk even if edits delay the first store write: after the first build,
	 * and after one that remade much (`remadeMuch`).
	 */
	public function betweenBuilds(?coldDirectory:String):Void {
		final current = compiler;
		if (current != null) {
			if (coldDirectory == null)
				current.state.sealBetweenBuilds();
			else {
				coldBuild = current.sessionScope.stageMemos.build;
				coldBytes += ColdArena.during(coldDirectory, () -> {
					current.state.sealBetweenBuilds();
					packCold(current);
				});
			}
		}
		IrPassScratch.releaseThreadScratch();
		IrBodyBuilder.releaseThreadScratch();
		IrBuilderScratch.releaseThreadScratch();
		IrDevirtualization.releaseThreadScratch();
		PurityInference.releaseThreadScratch();
		ScopeScratch.release();
	}

	@:allow(compiler.driver.SessionMemoryReport)
	@:allow(compiler.driver.CompilerMemoryCensus)
	@:allow(compiler.driver.CompilerMemoryLog)
	function activeCompiler():Null<Compiler>
		return compiler;

	@:allow(compiler.driver.SessionMemoryReport)
	@:allow(compiler.driver.CompilerMemoryCensus)
	function cachedSourceReads():Map<String, SourceRead>
		return sourceReads;

	/**
	 * The digest of the identity state this session last wrote (`writeBaseline`). A `baseline` request naming exactly that state
	 * builds on the session, which holds it; any other baseline starts the session over from the file.
	 */
	var writtenBaseline:Null<String>;

	/** The baseline digest written at each revision of this session, so a refused edit can retract and stay warm. */
	var baselineDigests:Map<Int, String> = [];

	/** The `.functions` map of the module last written (`CompilerDriver.functionMap`). */
	public var functionMap = new IndexText();

	/** The published HashLink module path, build id, and file version last written by this session. */
	var lastWrittenOutput:Null<String> = null;
	var lastWrittenBuildId:Null<String> = null;
	var lastWrittenVersion:Null<Bytes> = null;

	/** What the `.descriptors` files of the module last written were made from. */
	public var descriptors = new DescriptorFiles();

	/**
	 * The query store directory the session's database is in step with: the one it loaded or last wrote. A later segment there
	 * holds only what changed since; any other directory gets the whole database.
	 */
	var queryStore:Null<String>;

	/** The id of the segment of `queryStore` the session loaded or last wrote (`QueryStoreFiles.save`). */
	var queryStoreTip = QueryStoreFiles.NO_TIP;

	/** Whether this session already holds an in-memory compiler instance (warm session). */
	public inline function hasCompiler():Bool
		return compiler != null;

	/** What the unit cache holds of the session's compiler since its last save (`saveUnitCache`). */
	public var savedUnits(default, null):Null<CompilationUnitSession.SavedUnits> = null;

	/** The headers of the compilation units this session's compiler started from. */
	var seededUnits:Array<compiler.modules.CompilationUnitArtifact.CompilationUnitHeader> = [];

	/**
	 * The last request that built and keeps a query store whose store is not written yet (`deferQueryStore`): the compile server
	 * writes it once requests pause, and the session before its compiler goes.
	 */
	@:allow(compiler.driver.CompilerMemoryCensus)
	var unsavedStore:Null<CompilerRequest> = null;

	public function reset():Void {
		// What the compiler holds is written before it goes: the next compiler may load it.
		var unwritten = saveDeferredQueryStore();
		if (unwritten != null)
			ErrorStream.write("query store not written: " + unwritten + "\n");
		// Then its sources' texts go, which the process-wide table of files (`SourceSpan`) would keep past the compiler.
		var discarded = compiler;
		if (discarded != null) {
			discarded.retireSources();
			discarded.close();
		}
		clearSessionState();
		queryStore = null;
		queryStoreTip = QueryStoreFiles.NO_TIP;
	}

	/** Drops the compiler and the session's caches, leaving only `queryStore` and `queryStoreTip` for the caller. */
	function clearSessionState():Void {
		compiler = null;
		factsSeen = -1;
		coldBuild = 0;
		savedUnits = null;
		seededUnits = [];
		writtenBaseline = null;
		baselineDigests = [];
		unrecordedPublication = null;
		configuration = null;
		functionMap = new IndexText();
		lastWrittenOutput = null;
		lastWrittenBuildId = null;
		lastWrittenVersion = null;
		descriptors = new DescriptorFiles();
		requestSources = [];
		sourceReads = [];
		sourcePlaces = new SourcePlaces();
		inputsReport = new InputsReport();
	}

	public function recordWrittenOutput(published:String, writtenPath:String, buildId:String):Void {
		lastWrittenOutput = published;
		lastWrittenBuildId = buildId;
		lastWrittenVersion = FileStamp.read(writtenPath);
	}

	/** Refreshes the recorded file version after a staged output is renamed to its published path (rename updates ctime). */
	public function confirmPublishedOutput(published:Null<String>):Void {
		if (published != null && lastWrittenOutput == published)
			lastWrittenVersion = FileStamp.read(published);
	}

	public function hasIntactOutput(published:String, buildId:String):Bool {
		var known = lastWrittenVersion;
		if (known == null || lastWrittenOutput != published || lastWrittenBuildId != buildId)
			return false;
		var current = FileStamp.read(published);
		if (current == null || current.compare(known) != 0)
			return false;
		if (!DiskFiles.exists(published + ".build-id") || DiskFiles.readText(published + ".build-id") != buildId)
			return false;
		return DiskFiles.exists(published + ".functions")
			&& DiskFiles.exists(published + ".descriptors")
			&& DiskFiles.exists(published + ".descriptors.json");
	}

	public function writeHashLink(artifact:HlArtifact, path:String):Void
		HlWriter.saveSegments(artifact.sections, path);

	/** Wasm guests import their host services through this interface of the standard library at `stdlib`. */
	static function hostInterfaces(target:Null<BackendTarget>, stdlib:String):{
		interfaces:Array<String>,
		projections:Array<String>
	} {
		return switch target {
			case Wasm32 | WasmGc:
				var interfaces = [Paths.join([stdlib, "runtime/wasm/HaxeonHost.hxi"])];
				var projections = [Paths.join([stdlib, "runtime/wasm/HaxeonHost.hxmap"])];
				for (file in WasmHostFfi.hostInterfaceFiles()) {
					var full = Paths.join([stdlib, "runtime/wasm/" + file]);
					if (file.endsWith(".hxi"))
						interfaces.push(full);
					else
						projections.push(full);
				}
				{
					interfaces: interfaces, projections: projections
				};
			case _:
				{interfaces: [], projections: []};
		};
	}

	/**
	 * Stdlib modules a Wasm host calls into: runtime.wasm.Uncaught in every guest, which reports an exception that escapes;
	 * with host stacks runtime.wasm.UncaughtStack, which gives its stack; and in a guest that shares linear memory with its
	 * host runtime.wasm.HostError, which reads its message from that memory (wasm32 always, wasm-gc when it imports memory).
	 */
	static function hostModules(request:CompilerRequest):Array<String> {
		var modules = switch BackendTargets.parse(request.target) {
			case Wasm32: [compiler.core.StdlibNames.WASM_UNCAUGHT, compiler.core.StdlibNames.WASM_HOST_ERROR];
			case WasmGc if (request.importMemory == true): [
				compiler.core.StdlibNames.WASM_UNCAUGHT,
				compiler.core.StdlibNames.WASM_HOST_ERROR
			];
			case WasmGc: [compiler.core.StdlibNames.WASM_UNCAUGHT];
			case _: return [];
		};
		if (request.options.wasmHostStacks)
			modules.push(compiler.core.StdlibNames.WASM_UNCAUGHT_STACK);
		return modules;
	}

	public function prepare(request:CompilerRequest, report:(String) -> Void):Compiler {
		editorSnapshot = null;
		var analysis = request.editorAnalysis;
		if (compiler == null && analysis != null && request.noOutput && request.session != Fresh
			&& (analysis.lint == null || analysis.lint.length == 0)) {
			var key = checkKey(request), stored = key == null ? null : storedCheck(request, key);
			if (stored != null) {
				var snapshot = CheckedEditorSnapshot.of(request, analysis, stored);
				if (snapshot != null) {
					editorSnapshot = snapshot;
					return snapshot;
				}
			}
		}
		// A fresh request owes nothing to the requests before it.
		if (request.session == CompileSessionMode.Fresh)
			reset();
		// A baseline the session did not write is where the module now is — unless a live refusal retracts this session
		// back to the exact revision whose baseline matches it, keeping the session warm.
		var baseline = request.baseline,
			retracted = false;
		if (baseline != null) {
			var requestedDigest = digest(DiskFiles.readBytes(baseline));
			if (writtenBaseline != requestedDigest) {
				var running = request.live ? takeBackRefusedRevisions(request, report) : null;
				retracted = true;
				if (running == null || baselineDigests.get(running) != requestedDigest)
					reset();
			}
		}
		// This compile moves the session past whatever it wrote; only writing the state again names it.
		writtenBaseline = null;
		// Every consumer of a source in this request sees the same bytes.
		requestSources = [];
		var host = hostInterfaces(BackendTargets.parse(request.target), request.stdlib),
			interfacePaths = request.ffiInterfaces.concat(host.interfaces),
			projectionPaths = request.ffiProjections.concat(host.projections);
		var interfaces:Array<FfiInterfaceSource> = [for (path in interfacePaths) {
			path: path, text: read(path)
		}],
			projections:Array<FfiProjectionSource> = [for (path in projectionPaths) {
				path: path, text: read(path)
			}],
			identity = identityOf(request, interfaces, projections);
		if (configuration != identity || checksReuse != request.options.checkReuse
			|| keepsSession != request.options.keepSession || !request.options.keepSession)
			reset();
		if (compiler == null) {
			interfaces = [for (path in interfacePaths) {
				path: path, text: read(path)
			}];
			projections = [for (path in projectionPaths) {
				path: path, text: read(path)
			}];
		}
		// Snapshot sources before calling report. Keep exact spellings as well as read()'s resolved
		// keys because a callback can change a symlink or remove a file.
		var snapshot:Map<String, String> = [];
		var existing = compiler;
		if (existing != null) {
			// A lazily loaded module has an absolute path. One whose file is gone leaves the program, as the manifest's files do
			// (`SourceManifestLoader.load`): what imported it resolves its names again and finds what a new session would.
			var gone:Array<String> = [];
			for (name => state in existing.modules) {
				var path = state.source.path;
				if (Paths.isAbsolute(path)) {
					var text = readIfExists(path);
					if (text == null)
						gone.push(name);
					else
						snapshot.set(path, text);
				}
			}
			std.Comparison.sort(gone);
			for (name in gone)
				existing.removeModule(name);
			for (source in request.paths)
				snapshot.set(source, read(source));
		}
		function readSource(path:String):Null<String> {
			var text = snapshot.get(path);
			return text == null ? read(path) : text;
		}
		if (request.live && !retracted)
			takeBackRefusedRevisions(request, report);
		// `report` is caller code, so nothing proved about the field survives a call to it; a local does.
		existing = compiler;
		// The session's identity leaves out what changes no output, such as the warning rules: each request brings its own.
		if (existing != null)
			existing.options = request.options;
		var active:Compiler;
		if (existing == null) {
			var resumed = baseline != null ? resumeBaseline(baseline, request.stdlib, interfaces, projections,
				report) : request.live ? resumeLiveModule(request, identity, interfaces, projections, report) : null;
			var store = storeDirectory(request.queryStore, identity);
			var created = resumed != null ? resumed : store != null ? storedCompiler(request, store, identity,
				report) : new Compiler(request.stdlib);
			var loadedFromStore = resumed == null && store != null && created.storeLoaded;
			var unitCacheDir = request.unitCache;
			if (resumed == null && !created.storeLoaded && unitCacheDir != null) {
				var seededUnit = seedFromUnitCache(request, unitCacheDir, report);
				if (seededUnit != null)
					created = seededUnit;
			}
			compiler = created;
			active = created;
			queryStore = loadedFromStore ? store : null;
			if (resumed == null && (request.live || request.baselineOutput != null)) {
				created.enablePublicationTracking();
			}
			var defines = request.defines.concat(BackendTargets.defines(request.target));
			if (request.options.wasmHostStacks && defines.indexOf("wasm_host_stacks") < 0)
				defines.push("wasm_host_stacks");
			created.configure("cli:" + request.target + ":" + defines.join("|"), "cli:" + request.target, defines);
			created.options = request.options;
			if (resumed == null) {
				for (source in projections) {
					if (request.verbosity.atLeast(Verbosity.Detailed))
						report("loading FFI projection " + source.path);
					created.addFfiProjection(source.path, source.text);
				}
				for (entry in HxiInterfaceOrder.parsedDependenciesFirst(interfaces)) {
					var source = entry.source;
					if (request.verbosity.atLeast(Verbosity.Detailed))
						report("loading FFI interface " + source.path);
					created.addFfiInterface(source.path, source.text, entry.parsed);
				}
			}
			for (root in request.roots)
				created.addSourceRoot(root, request.dependencyRoots.indexOf(root) >= 0);
			for (root in request.packageRoots)
				created.addPackageSourceRoot(root.packageName, root.path,
					request.dependencyRoots.indexOf(root.path) >= 0);
			configuration = identity;
			checksReuse = request.options.checkReuse;
			keepsSession = request.options.keepSession;
		} else {
			active = existing;
			if (request.verbosity.atLeast(Verbosity.Normal))
				report("reusing compiler session");
			for (name => state in existing.modules) {
				var path = state.source.path;
				if (Paths.isAbsolute(path)) {
					var changed = readSource(path);
					if (changed != null)
						existing.refreshLoadedSource(name, changed);
				}
			}
		}
		SourceManifestLoader.load(active, request.roots, request.paths, request.packageRoots, readSource,
			request.dependencyRoots, sourcePlaces);
		// Wasm guests always carry the stdlib modules their host calls into.
		for (name in hostModules(request))
			active.addHostModule(name);
		active.setExportedFunctions(request.exports);
		// `requestSources` only deduplicates reads inside `prepare`; drop it immediately, and on a one-shot build
		// drop `sourceReads` too so UTF-16 source text is not pinned on the driver's stack through compilation.
		// `prepare` reads every file the session holds, so a file it did not read left the program (renamed, removed from the
		// manifest, deleted) and its text goes.
		if (!request.options.keepSession)
			sourceReads = [];
		else
			for (key in [for (key in sourceReads.keys()) if (!requestSources.exists(key)) key])
				sourceReads.remove(key);
		var unitCache = request.unitCache;
		active.eagerUnitLowering = request.compileUnit != null
			|| (unitCache != null && !request.noOutput && active.options.keepSession
			&& queryStore == null
			&& (savedUnits == null || !savedUnits.hold(active.state, unitCache))
			&& seededUnits.length < 1 + CompilationUnitSession.discoverDependencyPackages(request).length);
		requestSources = [];
		return active;
	}

	/**
	 * The live host writes `<output>.live.refused` (`compiler.driver.LiveRefusal`) when `--strict-live` refuses a revision. The app
	 * keeps running the older revision, so a patch built on the refused one could never apply, and neither could any after
	 * it. The compiler takes the refused revisions back before it reads the sources, and this build patches the revision
	 * the app runs, with the refused edits in it again.
	 */
	function takeBackRefusedRevisions(request:CompilerRequest, report:(String) -> Void):Null<Int> {
		var active = compiler;
		if (active == null)
			return null;
		var published = request.publishedOutput == null ? request.output : request.publishedOutput,
			path = LiveRefusal.path(published);
		if (!DiskFiles.exists(path))
			return null;
		var text:Null<String> = try DiskFiles.readText(path) catch (_:Exception) null;
		try
			DiskFiles.deleteFile(path)
		catch (_:Exception) {}
		if (text == null)
			return null;
		var marker:Null<String> = try DiskFiles.readText(published + ".live.full") catch (_:Exception) null,
			stated = marker == null ? null : marker.splitOnceLast(":"),
			expectedIdentity = marker == null ? active.moduleIdentity() : stated == null ? "" : stated.before,
			record = LiveRefusal.parse(text);
		if (record == null || record.identity != expectedIdentity)
			return null;
		if (active.retractPublication(record.running)) {
			// The published marker still names the refused revision, which the retracted history no longer describes.
			unrecordedPublication = null;
			report('live host refused revision ${record.refused}; patching from revision ${record.running}, which it runs');
			return record.running;
		}
		report('live host runs revision ${record.running}, which this compiler no longer holds; restart the live session to patch again');
		return null;
	}

	/** A compiler resumed from the identity state at `path`, as the module built from it left it. */
	function resumeBaseline(path:String, stdlib:String, interfaces:Array<FfiInterfaceSource>,
			projections:Array<FfiProjectionSource>,
			report:(String) -> Void):Compiler {
		report("compiling against the baseline " + path);
		return new Compiler(stdlib, DiskFiles.readBytes(path), new FfiConfiguration(interfaces, projections));
	}

	/** Writes the session's identity state to `path`: the baseline a later request compiles against (`CompilerRequest.baseline`). */
	public function writeBaseline(path:String):Void {
		var active = compiler;
		if (active == null)
			throw new InternalError("No compiler to write a baseline from");
		var state = active.exportIdentityState();
		DiskFiles.writeBytes(path, state);
		var stateDigest = digest(state);
		writtenBaseline = stateDigest;
		var revision = active.publicationStatus().acknowledgedRevision;
		if (revision > 0)
			baselineDigests.set(revision, stateDigest);
	}

	static function digest(bytes:Bytes):String
		return std.crypto.Sha256.digest(bytes).toHex();

	/** Notes a live publication whose history `recordLiveState` writes once the session is idle. */
	public function recordLivePublication(output:String, marker:String):Void
		unrecordedPublication = {output: output, marker: marker};

	/**
	 * Records the history the last live revision was assembled from beside the module it published (`<output>.live.state`),
	 * keyed by that publication's `.live.full` marker, this session's configuration and the compiler build. A later
	 * session, such as the compile server started after the editor restarts, resumes it and patches the module the app is
	 * running instead of assembling a new module whose identity forces a reload. Encoding the history of an app takes
	 * seconds, so the server calls this between requests rather than on an edit's path. True when it wrote the history.
	 */
	public function recordLiveState():Bool {
		var publication = unrecordedPublication,
			current = configuration,
			active = compiler;
		unrecordedPublication = null;
		if (publication == null || current == null || active == null)
			return false;
		var output = publication.output;
		// A module published since (by another compiler) is not the one this history describes.
		if (!DiskFiles.exists(output + ".live.full") || DiskFiles.readText(output + ".live.full") != publication.marker)
			return false;
		var key = Bytes.ofString(liveStateKey(publication.marker, current) + "\n"),
			state = active.exportIdentityState(),
			bytes = Bytes.alloc(key.length + state.length);
		bytes.blit(0, key, 0, key.length);
		bytes.blit(key.length, state, 0, state.length);
		var temporary = output + ".live.state.tmp." + '${SystemRandom.next(0x3fffffff)}';
		try {
			DiskFiles.writeBytes(temporary, bytes);
			// A different compiler can finish publishing while this one encodes its history.
			if (DiskFiles.readText(output + ".live.full") != publication.marker) {
				DiskFiles.deleteFile(temporary);
				return false;
			}
			CompilerDriver.replaceFile(temporary, output + ".live.state");
		} catch (error:Exception) {
			if (DiskFiles.exists(temporary))
				DiskFiles.deleteFile(temporary);
			throw error;
		}
		return true;
	}

	public function hasUnrecordedLiveState():Bool
		return unrecordedPublication != null;

	/**
	 * The compiler that published the module now at the request's output, when its recorded history is for exactly that
	 * module (the whole module is on disk, its `.live.full` marker names the recorded revision) under this configuration
	 * and compiler. Anything else (no history, a stale or partial module, another compiler) starts a new module.
	 */
	function resumeLiveModule(request:CompilerRequest, identity:String, interfaces:Array<FfiInterfaceSource>,
			projections:Array<FfiProjectionSource>,
			report:(String) -> Void):Null<Compiler> {
		var published = request.publishedOutput == null ? request.output : request.publishedOutput;
		if (published == null || !DiskFiles.exists(published + ".live.full")
			|| !DiskFiles.exists(published + ".live.state"))
			return null;
		try {
			var key = liveStateKey(DiskFiles.readText(published + ".live.full"), identity),
				bytes = DiskFiles.readBytes(published + ".live.state"),
				separator = -1;
			for (index in 0...bytes.length)
				if (bytes.get(index) == "\n".code) {
					separator = index;
					break;
				}
			if (separator < 0 || bytes.getString(0, separator) != key) {
				report("live history does not match the published module; starting a new module");
				return null;
			}
			var resumed = new Compiler(request.stdlib, bytes.sub(separator + 1, bytes.length - separator - 1),
				new FfiConfiguration(interfaces, projections));
			report("resuming the published live module " + DiskFiles.readText(published + ".live.full"));
			return resumed;
		} catch (error:Exception) {
			report("live history could not be resumed (" + '$error' + "); starting a new module");
			return null;
		}
	}

	/** A standalone export can reset the database's object numbers while the on-disk tip stays the same. */
	function savedTip(store:String, queries:compiler.query.QueryDatabase):String
		return store == queryStore && queries.savedAt != 0 ? queryStoreTip : QueryStoreFiles.NO_TIP;

	/**
	 * Writes the session's query store (`request.queryStore`), after a build of `request` succeeded: a segment of what changed,
	 * or the whole database when the directory holds no store the session is in step with, or too many segments to load quickly.
	 * Then removes the stores of other identities past their age or the stores' size (`QueryStoreFiles.evict`). With `last`, it is
	 * the whole database without what only the names of deleted declarations keep (`QueryDatabase.forgetUnread`), for the process
	 * that takes this one's place.
	 */
	public function saveQueryStore(request:CompilerRequest, last = false):Bool {
		var current = compiler, identity = configuration;
		if (current == null || identity == null || !request.queryStore.match(ReadWrite(_)))
			return true;
		var store = storeDirectory(request.queryStore, identity);
		if (store == null)
			return true;
		var queries = current.state.queries;
		if (last)
			queries.forgetUnread();
		current.state.storedModules.capture(current.state);
		var previous = last ? QueryStoreFiles.NO_TIP : savedTip(store, queries);
		if (previous != QueryStoreFiles.NO_TIP && !queries.changedSinceSave())
			return true;
		var named = storeIdentity(identity);
		var tip = QueryStoreFiles.save(store, previous, QUERY_STORE_SEGMENTS, (whole, output) -> {
			// Once the database is written, the next segment is of what changes after: when this one does not reach the store, no
			// segment there is one the session can follow.
			queryStoreTip = QueryStoreFiles.NO_TIP;
			queries.stream(named, whole, output);
		});
		// Another process held the store: the next save writes what this one would have.
		if (tip == null)
			return false;
		queryStore = store;
		queryStoreTip = tip;
		QueryStoreFiles.evict(Paths.directory(store), store);
		return true;
	}

	/**
	 * Writes the session's query store for a one-shot build (`CompilerMain`) that will not compile again with this session:
	 * captures the modules into the database, clears non-persisted query kinds, drops the compiler (`SessionState`, typed and
	 * semantic programs, pipeline snapshot, backend) and the session's caches so only the database stays live, collects once so
	 * streaming reuses those pages instead of raising the cold peak (ADR 0025, D2), and streams the segment to disk.
	 */
	public function saveOneShotQueryStore(request:CompilerRequest):Bool {
		var current = compiler, identity = configuration;
		if (current == null || identity == null || !request.queryStore.match(ReadWrite(_)))
			return true;
		var store = storeDirectory(request.queryStore, identity);
		if (store == null)
			return true;
		var queries = current.state.queries;
		var tip = savedTip(store, queries);
		{
			var state = current.state;
			state.storedModules.capture(state);
			if (tip != QueryStoreFiles.NO_TIP && !queries.changedSinceSave()) {
				clearSessionState();
				return true;
			}
			// None of these kinds persist (SessionState); clearing them drops typed fields, canonical keys, parses and owner
			// specializations before the database streams.
			state.initializerInputs.clear();
			state.declarationKeys.clear();
			state.moduleNames.clear();
			state.programNames.clear();
		}
		current.sessionScope.clearTransientCaches();
		var named = storeIdentity(identity);
		// Drop every reference to the compiler, its SessionState and the session's caches before streaming, leaving only
		// `queries` (and what `StoredModules.capture` kept of `modules`, `typedDeclarations` and `declarationFacts`) live.
		current = null;
		clearSessionState();
		queryStore = null;
		queryStoreTip = QueryStoreFiles.NO_TIP;
		// Reclaim the build's dead pages (including old-generation typed/semantic/backend state) before streaming so the
		// writer's buffers do not raise the cold peak.
		std.memory.Collector.collectFully();
		var written = QueryStoreFiles.save(store, tip, QUERY_STORE_SEGMENTS,
			(whole, output) -> queries.stream(named, whole, output));
		// Another process held the store: the next save writes what this one would have.
		if (written == null)
			return false;
		queryStore = store;
		queryStoreTip = written;
		QueryStoreFiles.evict(Paths.directory(store), store);
		return true;
	}

	/**
	 * Notes that `request` built, so that its query store is written later, by `saveDeferredQueryStore`, rather than on the
	 * request's path: a store holds what the session's compiler holds when it is written, the last good build's.
	 */
	public function deferQueryStore(request:CompilerRequest):Void
		unsavedStore = request.queryStore.match(ReadWrite(_)) ? request : null;

	public function hasDeferredQueryStore():Bool
		return unsavedStore != null;

	/**
	 * Runs `analysis` on the compiler `prepare` left, with each overlay's text in place of its file's (`Analyze`), and then puts
	 * back the text `prepare` read from disk, whether the analysis succeeded or threw: the session keeps what is on disk, so a
	 * check or build after it reads the files and types again what the overlays changed. An overlay of a file the session has not
	 * loaded is left out, as is one whose text is the file's. Before the analysis, the query store a build left unwritten is
	 * written, and no store is owed after: a store captures the modules as they are when it is written
	 * (`StoredModules.capture`), and those the overlays typed hold none of what is on disk, while a program kept with failed
	 * bodies (`AnalysisRequest.keepsFailedBodies`) is no build's. Returns how many overlays went in.
	 */
	public function withOverlays(overlays:Array<SourceOverlay>, analysis:(Compiler) -> Void):Int {
		var snapshot = editorSnapshot;
		if (snapshot != null) {
			editorSnapshot = null;
			defer snapshot.close();
			analysis(snapshot);
			return 0;
		}
		final current = compiler;
		if (current == null)
			throw new InternalError("No compiler to analyse with overlays");
		final active:Compiler = current;
		var byPath:Map<String, String> = [];
		for (name => state in active.modules)
			if (Paths.isAbsolute(state.source.physicalPath))
				byPath.set(Paths.key(state.source.physicalPath), name);
		var replaced:Array<{name:String, text:String}> = [];
		function restore():Void
			for (entry in replaced)
				active.refreshLoadedSource(entry.name, entry.text);
		var unwritten = saveDeferredQueryStore();
		// What it could not write now it never writes: the next build owes the store again.
		unsavedStore = null;
		if (unwritten != null)
			ErrorStream.write("query store not written before an editor's analysis: " + unwritten + "\n");
		try {
			for (overlay in overlays) {
				var name = byPath.get(Paths.key(overlay.path));
				if (name == null)
					continue;
				var state = active.modules.get(name);
				if (state == null || state.loadedText == overlay.text)
					continue;
				replaced.push({name: name, text: state.loadedText});
				active.refreshLoadedSource(name, overlay.text);
			}
			analysis(active);
		} catch (error:Exception) {
			restore();
			throw error;
		}
		restore();
		return replaced.length;
	}

	/** Keep the original throw site and chained causes in diagnostic worker logs. */
	public static function traceFailures(request:CompilerRequest):Bool
		return request.options.checkReuse || request.verbosity.atLeast(Verbosity.Diagnostic);

	/** How many declaration facts the session had when `outgrown` last looked; -1 before it did. */
	var factsSeen = -1;

	/**
	 * Whether the session holds so many names of deleted declarations that a process started from its store in its place is worth
	 * having: `least` or more of its declaration facts are of nothing any more, and they are a quarter as many as those that are.
	 *
	 * What a declaration was numbered by (facts, symbols, types, function keys) stays for as long as the process, as memos and IR
	 * hold the numbers: a number given again would make one that missed its deletion read another declaration's answer. So a
	 * session is replaced rather than renumbered, and only one a store can be started from: never one that publishes, whose
	 * identities a running program holds. The facts are counted only once `least` were named since the last look, so a session
	 * that names nothing new costs a comparison.
	 */
	public function outgrown(least:Int):Bool {
		var active = compiler;
		if (active == null || (queryStore == null && unsavedStore == null) || active.publicationStatus().tracking)
			return false;
		var facts = active.state.declarationFacts, count = facts.factCount(), before = factsSeen;
		// None before the first build that needs them loads those of a store.
		if (count == 0 || (before >= 0 && count - before < least))
			return false;
		factsSeen = count;
		if (before < 0)
			return false;
		var unread = facts.countUnread();
		return unread >= least && unread * 4 >= count - unread;
	}

	/**
	 * Writes the query store `deferQueryStore` left unwritten, if any; gives why it could not be written, or null. With `last`, the
	 * store is the one the process that takes this one's place starts from (`saveQueryStore`).
	 */
	public function saveDeferredQueryStore(last = false):Null<String> {
		var request = unsavedStore;
		unsavedStore = null;
		if (request != null)
			try {
				if (!saveQueryStore(request, last)) {
					unsavedStore = request;
					return "another process held the store lock";
				}
			} catch (error:Exception)
				return traceFailures(request) ? error.details() : error.message;
		return null;
	}

	/** How many bodies the segment the last `saveAndEvictDeferred` wrote holds for the session; 0 when none left its memory. */
	public var evictedBodies(default, null) = 0;

	/**
	 * Writes the query store as `saveDeferredQueryStore` does, for a host that then waits, and has the session read the IR bodies the
	 * segment holds from its mapped file (`IrStageMemos.evict`), rather than keep them packed in memory. A segment that cannot be
	 * mapped or read leaves them where they are.
	 */
	public function saveAndEvictDeferred():Null<String> {
		evictedBodies = 0;
		var current = compiler, identity = configuration, before = queryStoreTip;
		if (current == null || identity == null)
			return saveDeferredQueryStore();
		var functions = current.state.storedFunctions;
		functions.keepsWritten = true;
		var unwritten = saveDeferredQueryStore(), store = queryStore;
		if (unwritten == null && store != null && queryStoreTip != QueryStoreFiles.NO_TIP && queryStoreTip != before)
			try {
				var segment = QueryStoreFiles.mappedSegment(store, queryStoreTip),
					input = segment == null
						? null : QueryDatabase.storedFirstTable(storeIdentity(identity), segment,
						IrFunctionTable.NAME);
				if (segment != null && input != null)
					evictedBodies = current.sessionScope.stageMemos.evict(segment, input);
			} catch (error:Exception)
				ErrorStream.write("IR bodies stay in memory: " + error.message + "\n");
		functions.forgetWritten();
		current.state.declarationFacts.releaseLookups();
		if (unwritten == null && store != null) {
			final active = current;
			coldBytes += ColdArena.during(store, () -> packCold(active));
		}
		return unwritten;
	}

	/** How many bytes `betweenBuilds` and `saveAndEvictDeferred` moved out of the heap so far. */
	public var coldBytes(default, null) = 0;

	/** Goes through what the session keeps packed and in columns, as `betweenBuilds` does, for a `ColdArena` to take. */
	function packCold(current:Compiler):Void {
		current.state.keepCold();
		keepColdData(current);
	}

	/** Move the remaining session data after packing bodies and narrowing memo columns in the active arena. */
	function keepColdData(current:Compiler):Void {
		var state = current.state;
		state.storedFunctions.keepCold();
		var hashLink:Null<compiler.compilation.HashLinkBackendSession> =
			state.backend is compiler.compilation.HashLinkBackendSession ? cast state.backend : null;
		if (hashLink != null)
			hashLink.keepLoweredCold();
		functionMap.keepCold();
		current.keepSourcesCold();
		// Mostly the Strings the modules hold, moved with them; a file read twice has another.
		for (read in sourceReads)
			ColdArena.keepText(read.text);
		var cached = current.cachedCompileResult;
		if (cached != null)
			if (cached.artifact is compiler.compilation.HlArtifact) {
				var sections = compiler.compilation.HlArtifact.of(cached.artifact).sections;
				for (index in 0...sections.segmentCount)
					ColdArena.keep(sections.segmentBytes(index));
			}
		SymbolTable.keepCold();
		IrPosition.keepCold();
	}

	/**
	 * The directory of the store a session of `configuration` keeps under `mode`'s: one per store identity, named by its checksum
	 * (the store itself holds the identity, which a load compares). Null without a store.
	 */
	function storeDirectory(mode:QueryStoreMode, configuration:String):Null<String> {
		var root = switch mode {
			case Off: null;
			case Read(directory) | ReadWrite(directory): directory;
		}
		if (root == null)
			return null;
		return storeDirectoryForRoot(root, configuration);
	}

	function storeDirectoryForRoot(root:String, configuration:String):String {
		// The identity holds the FFI interfaces' text: it is named once per configuration, not at every build.
		var named = storeName;
		if (named == null || named.configuration != configuration) {
			var sum = SegmentChecksum.of(Bytes.ofString(storeIdentity(configuration)), 0);
			named = storeName = {
				configuration: configuration,
				name: (Format.hex(sum.first, 8).toUpperCase() + Format.hex(sum.second, 8).toUpperCase()).toLowerCase()
			};
		}
		return Paths.join([DiskFiles.absolutePath(root), named.name]);
	}

	/** The name of the last configuration's store (`storeDirectory`). */
	var storeName:Null<{configuration:String, name:String}> = null;

	/**
	 * Discards a query store whose body failed block checksum verification during lazy loading, resetting the session so the
	 * driver can re-prepare and rebuild cold without failing the build (ADR 0025, D1).
	 */
	public function discardUnreadableStore(report:(String) -> Void, message:String):Bool {
		var store = queryStore;
		if (store == null)
			return false;
		report("query store discarded: " + message);
		reset();
		QueryStoreFiles.discard(store);
		return true;
	}

	/**
	 * A new compiler whose database starts from the query store in `store`, a session's of `identity`. A store that cannot be read
	 * (`StoreUnreadable`: damaged, cut short, gone under the reader) is discarded, and the compiler starts empty. An error over
	 * data that read whole is the compiler's, and is not hidden.
	 */
	function storedCompiler(request:CompilerRequest, store:String, identity:String, report:(String) -> Void):Compiler {
		var segments:Null<Array<Bytes>> = null;
		try {
			var read = QueryStoreFiles.read(store);
			segments = read.segments;
			var created = new Compiler(request.stdlib, null, null,
				new StoredQueries(storeIdentity(identity), read.segments, request.options.shiftStoreIds));
			queryStoreTip = created.storeLoaded ? read.tip : QueryStoreFiles.NO_TIP;
			return created;
		} catch (error:StoreUnreadable) {
			QueryStoreFiles.unmapAll(segments);
			report("query store discarded: " + error.message);
			QueryStoreFiles.discard(store);
			queryStoreTip = QueryStoreFiles.NO_TIP;
			return new Compiler(request.stdlib);
		}
	}

	/**
	 * Seeds a fresh compiler from a content-addressed compilation unit cache (`--unit-cache=`, ADR 0005 Migration Steps 2–3)
	 * for `"stdlib"` and matching dependency package units when valid artifacts match the current compiler build, target
	 * profile, options, and sources.
	 */
	function seedFromUnitCache(request:CompilerRequest, unitCacheDir:String, report:(String) -> Void):Null<Compiler> {
		var version = compilerBuild ?? CodeIdentityTable.compilerVersion();
		var seeded = CompilationUnitSession.seedCompiler(request, unitCacheDir, version, report);
		if (seeded == null)
			return null;
		queryStoreTip = QueryStoreFiles.NO_TIP;
		seededUnits = seeded.units;
		return seeded.compiler;
	}

	/**
	 * Captures and stores `"stdlib"` and compiled dependency package compilation unit artifacts into `request.unitCache`
	 * after a successful build when the cache does not already hold entries for the current keys (ADR 0005 Migration Steps 2–3).
	 * A build that left the library modules as the last save found them has nothing to save.
	 */
	public function saveUnitCache(request:CompilerRequest, ?report:(String) -> Void):Void {
		var unitCacheDir = request.unitCache;
		var active = compiler;
		if (unitCacheDir == null || active == null || request.noOutput)
			return;
		// A build that ended its session has saved them (`saveUnitsAfterTables`).
		if (!active.options.keepSession || active.savesUnitsAfterTables != null)
			return;
		saveUnitsOf(active.state, request, unitCacheDir, report);
	}

	function saveUnitsOf(state:SessionState, request:CompilerRequest, unitCacheDir:String,
			?report:(String) -> Void):Void {
		var version = compilerBuild ?? CodeIdentityTable.compilerVersion();
		var saved = savedUnits;
		if (saved == null || !saved.hold(state, unitCacheDir))
			savedUnits = CompilationUnitSession.saveUnits(request, state, unitCacheDir, version, seededUnits,
				report);
	}

	/**
	 * Has `compiler`, prepared for `request`, save its units halfway through its build and end the session there
	 * (`Compiler.savesUnitsAfterTables`), when no later build follows and only the unit cache asks for a session: the passes over
	 * the whole program then have the memory the session would hold.
	 */
	public function saveUnitsAfterTables(request:CompilerRequest, @:escaping report:(String) -> Void):Void {
		var unitCacheDir = request.unitCache, active = compiler;
		if (unitCacheDir == null || active == null || !request.queryStore.match(Off) || request.live
			|| request.options.checkReuse || request.irOutput != null || request.baselineOutput != null)
			return;
		var directory:String = unitCacheDir;
		active.savesUnitsAfterTables = state -> saveUnitsOf(state, request, directory, report);
	}

	/** Whether the unit cache answers the `--compile-unit` request (`CompilationUnitSession.answerUnit`), with nothing compiled. */
	public function answerUnit(request:CompilerRequest, unitName:String):Bool {
		var directory = request.unitCache;
		return directory != null && CompilationUnitSession.answerUnit(request, directory,
			compilerBuild ?? CodeIdentityTable.compilerVersion(), unitName);
	}

	/**
	 * Captures and stores a single compilation unit (`--compile-unit=<unitName>`, ADR 0005 Step 4)
	 * into `request.unitCache`.
	 */
	public function saveSingleUnitCache(request:CompilerRequest, unitName:String,
			?report:(String) -> Void):Null<compiler.modules.CompilationUnitArtifact.CompilationUnitHeader> {
		var unitCacheDir = request.unitCache;
		var active = compiler;
		if (unitCacheDir == null || active == null)
			return null;
		if (!active.options.keepSession)
			return null;
		var version = compilerBuild ?? CodeIdentityTable.compilerVersion();
		return CompilationUnitSession.saveSingleUnit(request, active.state, unitCacheDir, version, unitName,
			seededUnits,
			report);
	}

	/**
	 * The result the query store of `request` keeps of the same build (`BuildResults`), when this session has built nothing, the
	 * request writes only its output, and everything that build read and wrote holds; null otherwise. Read before the store is
	 * loaded, which a build it answers never does.
	 */
	public function storedBuild(request:CompilerRequest):Null<StoredBuild>
		return storedResult(request, null);

	function storedResult(request:CompilerRequest, checkKey:Null<String>):Null<StoredBuild> {
		if (request.queryStore.match(Off) || request.session == Fresh || compiler != null
			|| (checkKey == null && !answerable(request)))
			return null;
		requestSources = [];
		var host = hostInterfaces(BackendTargets.parse(request.target), request.stdlib);
		var interfaces:Array<FfiInterfaceSource> = [
			for (path in request.ffiInterfaces.concat(host.interfaces)) {path: path, text: read(path)}
		],
			projections:Array<FfiProjectionSource> = [
				for (path in request.ffiProjections.concat(host.projections)) {path: path, text: read(path)}
			];
		var identity = identityOf(request, interfaces, projections),
			store = storeDirectory(request.queryStore, identity);
		return store == null ? null : BuildResults.answer(storeIdentity(identity), QueryStoreFiles.newestFirst(store),
			request.entry, request.paths, checkKey ?? DiskFiles.absolutePath(request.output), checkKey != null);
	}

	/**
	 * A check uses the build-result section in its own (noOutput) store. Its output key covers even the
	 * options omitted from the session key and the source search space, including newly shadowing files.
	 * The result itself verifies loaded source contents and embeds. Never answer an editor overlay here.
	 */
	public function checkKey(request:CompilerRequest):Null<String> {
		if (request.queryStore.match(Off) || request.apiJsonOutput != null || request.options.requireDocumentation
			|| request.options.checkReuse || request.live || request.baseline != null || !request.options.keepSession)
			return null;
		try {
			var listed = [for (path in request.paths) Paths.key(DiskFiles.absolutePath(path)) => true],
				roots = request.roots.concat([for (root in request.packageRoots) root.path]).concat([request.stdlib]),
				seen:Map<String, Bool> = [],
				entries:Array<String> = [],
				parents:Map<String, Bool> = [];
			function visit(path:String):Void {
				var resolved = DiskFiles.fullPath(path);
				if (seen.exists(resolved))
					return;
				seen.set(resolved, true);
				switch std.fs.Files.list(path) {
					case Err(_): throw new InternalError('Cannot list $path');
					case Ok(files):
						for (file in files) {
							var child = Paths.join([path, file.name]);
							if (file.kind.match(SymbolicLink))
								entries.push(child + "=" + DiskFiles.fullPath(child));
							if (file.kind.match(Directory)
								|| (file.kind.match(SymbolicLink) && DiskFiles.isDirectory(child)))
								visit(child);
							else if (file.name.endsWith(".hx")) {
								// The manifest's modules are checked against the bytes actually compiled. Include
								// other candidates too, even a file the previous graph did not load.
								if (listed.exists(Paths.key(DiskFiles.absolutePath(child))))
									entries.push(child);
								else {
									var sum = SegmentChecksum.ofFile(child);
									if (sum == null)
										throw new InternalError('Cannot read $child');
									entries.push(child + "=" + sum.first + ":" + sum.second);
								}
							}
						}
				}
			}
			for (root in roots) {
				if (DiskFiles.isDirectory(root))
					visit(root);
				var path = DiskFiles.absolutePath(root);
				while (path != "" && !parents.exists(path)) {
					parents.set(path, true);
					for (name in ["haxeon.toml", "haxeon.json"]) {
						var file = Paths.join([path, name]);
						if (DiskFiles.exists(file))
							entries.push(file + "=" + digest(DiskFiles.readBytes(file)));
					}
					path = Paths.directory(path);
				}
			}
			std.Comparison.sort(entries);
			var key = JsonText.writer().beginObject();
			key.name("options").strings(request.options.arguments()).name("inputs").strings(entries);
			key.name("ffiOwners");
			var owners = request.ffiOwners;
			if (owners == null)
				key.nil();
			else
				writeSourceRoots(key, owners);
			return key.name("unitInputs").strings(request.unitInputs).endObject().toString();
		} catch (_:Exception) {
			return null;
		}
	}

	public function storedCheck(request:CompilerRequest, key:String):Null<StoredBuild> {
		var stored = storedResult(request, key);
		// The full printer resolves module paths back to the spellings in the manifest. A hit
		// bypasses SourceManifestLoader.load, so restore those mappings from the verified texts.
		if (stored != null && stored.warnings.length > 0 && request.diagnosticFormat == DiagnosticFormat.Full
			&& request.editorAnalysis == null) {
			var placer = new SourcePlacer(request.roots, request.packageRoots,
				request.dependencyRoots);
			for (path in request.paths) {
				var source = stored.checked.get(Paths.key(DiskFiles.absolutePath(path)));
				if (source != null)
					sourcePlaces.add(path, placer.place(path, source.text));
			}
		}
		return stored;
	}

	public function recordCheck(request:CompilerRequest, key:String, names:Array<String>):Void {
		var current = compiler;
		if (current != null && request.queryStore.match(ReadWrite(_))) {
			var projected:Map<String, Bool> = [];
			for (model in current.ffi.interfaces())
				for (path in current.ffi.projectedFiles(model.name))
					projected.set(path, true);
			current.state.buildResults.record(current.state, request.entry, request.paths, names, key, projected);
		}
	}

	/** What a session is a session of (`configuration`): what a build of `request` reads but its sources. */
	static function baseIdentityOf(request:CompilerRequest, interfaces:Array<FfiInterfaceSource>,
			projections:Array<FfiProjectionSource>):String {
		var out = JsonText.writer().beginObject();
		out.name("target").string(request.target).name("buildMode").string(request.buildMode);
		out.name("importMemory").bool(request.importMemory).name("sharedMemory").bool(request.sharedMemory == true);
		out.name("memoryBase").int(request.memoryBase).name("memoryContract").string(request.memoryContract);
		out.name("wasmMemoryStats").bool(request.wasmMemoryStats);
		out.name("wasmGcAllocationCount").bool(request.wasmGcAllocationCount);
		out.name("wasmGcStress").bool(request.wasmGcStress);
		out.name("wasmRuntimeNeutral").bool(request.wasmRuntimeNeutral);
		out.name("defines").strings(request.defines);
		// Another set of passes is another session: caches (inlining, pipeline, lowering) hold their results.
		out.name("options").string(request.options.baseKey());
		out.name("interfaces").beginArray();
		for (item in interfaces)
			writeFfiSource(out, relocatableFfiPath(item.path, request.stdlib), item.text);
		out.endArray().name("projections").beginArray();
		for (item in projections)
			writeFfiSource(out, relocatableFfiPath(item.path, request.stdlib), item.text);
		return out.endArray().endObject().toString();
	}

	static function writeFfiSource(out:JsonWriter, path:String, text:String):Void
		out.beginObject().name("path").string(path).name("text").string(text).endObject();

	static function writeSourceRoots(out:JsonWriter, roots:Array<PackageSourceRoot>):Void {
		out.beginArray();
		for (root in roots)
			out.beginObject().name("packageName").string(root.packageName).name("path").string(root.path).endObject();
		out.endArray();
	}

	static function relocatableFfiPath(path:String, stdlib:String):String {
		var normalizedPath = Paths.normalize(path).replace("\\", "/"),
			normalizedStdlib = Paths.normalize(stdlib).replace("\\", "/");
		if (normalizedStdlib != "" && !normalizedStdlib.endsWith("/"))
			normalizedStdlib += "/";
		if (normalizedStdlib != "" && normalizedPath.startsWith(normalizedStdlib))
			return "<stdlib>/" + normalizedPath.removePrefix(normalizedStdlib);
		return normalizedPath;
	}

	static function identityOf(request:CompilerRequest, interfaces:Array<FfiInterfaceSource>,
			projections:Array<FfiProjectionSource>):String {
		var out = JsonText.writer().beginObject();
		out.name("stdlib").string(request.stdlib).name("options").string(request.options.key());
		out.name("exports").strings(request.exports).name("live").bool(request.live);
		out.name("noOutput").bool(request.noOutput).name("baselineOutput").bool(request.baselineOutput != null);
		out.name("entry").string(request.entry).name("roots").strings(request.roots);
		out.name("packageRoots");
		writeSourceRoots(out, request.packageRoots);
		out.name("dependencyRoots").strings(request.dependencyRoots).name("checkRoots").strings(request.checkRoots);
		return baseIdentityOf(request, interfaces, projections) + "\n--project--\n" + out.endObject().toString();
	}

	/** Keeps `result`, the build of `request`, for the query store to answer the same build with (`storedBuild`). */
	public function recordBuild(request:CompilerRequest, result:compiler.Compiler.CompileResult):Void {
		var current = compiler;
		if (request.queryStore.match(ReadWrite(_)) && current != null && answerable(request))
			current.state.buildResults.record(current.state, request.entry, request.paths, result.moduleNames,
				DiskFiles.absolutePath(request.output));
	}

	/** Whether a build of `request` writes only its output and the files named after it, which a stored result vouches for. */
	static function answerable(request:CompilerRequest):Bool
		return !request.live && request.baseline == null && request.publishedOutput == null && request.irOutput == null
			&& request.inputsOutput == null && request.apiJsonOutput == null && request.ffiHeader == null
			&& request.baselineOutput == null && request.dumpFunction < 0
			&& !BackendTargets.parse(request.target).match(HashLinkC);

	/** The identity of the query store of a session of `configuration`: what it holds is the work of this compiler's build. */
	function storeIdentity(configuration:String):String
		return program() + "\n" + configuration;

	function program():String {
		var given = compilerBuild;
		return given == null ? CodeIdentityTable.compilerVersion() : given;
	}

	/**
	 * The key of the history recorded for the module `marker` names under `configuration`. It names the compiler's build, not
	 * its program's path: history is the functions, slots and stable ids that build lowered the module to, and another build
	 * at the same path (a compile server rebuilt in place) lowers the unchanged functions differently, so it must not patch
	 * on top of them.
	 */
	function liveStateKey(marker:String, configuration:String):String {
		return marker + " " + std.crypto.Sha256.digest(Bytes.ofString(configuration + "\n" + program())).toHex();
	}

	static inline function settledText(path:String, known:Null<SourceRead>):Null<String> {
		if (known == null || !known.settled)
			return null;
		var stamp = FileStamp.read(path);
		return stamp != null && stamp.compare(known.version) == 0 ? known.text : null;
	}

	// POSIX HashLink stamps include the device, inode and status-change time. Other hosts
	// still resolve the path first, since size and modification time alone can match a replacement.
	#if hl
	static final checkDirectPath = Environment.operatingSystem() != OperatingSystem.Windows;
	#end

	/**
	 * `read(path)`, or null when nothing exists at `path`: a settled file's stamp answers both, so it is asked once, not once
	 * for whether it exists and again for whether it changed.
	 */
	function readIfExists(path:String):Null<String> {
		#if hl
		if (checkDirectPath) {
			var direct = settledText(path, sourceReads.get(path));
			if (direct != null) {
				requestSources.set(path, direct);
				return direct;
			}
		}
		#end
		return DiskFiles.exists(path) ? read(path) : null;
	}

	function read(path:String):String {
		#if hl
		// Only an exact resolved key can hit here. stat follows links in every component, so
		// a changed target, missing file or unconfirmed version goes through resolution below.
		if (checkDirectPath) {
			var direct = settledText(path, sourceReads.get(path));
			if (direct != null) {
				requestSources.set(path, direct);
				return direct;
			}
		}
		#end
		// fullPath is null for a path that does not exist (a source list that names a deleted file).
		var resolved = DiskFiles.fullPath(path);
		if (resolved == null)
			throw new InternalError('Source file does not exist: $path');
		var key = Paths.resolvedKey(resolved);
		var cached = requestSources.get(key);
		if (cached != null)
			return cached;
		var known = sourceReads.get(key), text = settledText(resolved, known);
		if (text == null) {
			// The same text keeps the String the modules hold, which they then find unchanged without reading it.
			var version = known == null ? null : FileVersion.versionOfText(resolved, known.text), readText:String;
			if (known != null && version != null)
				readText = known.text;
			else {
				var read = FileVersion.readVersionedSource(resolved);
				version = read.version;
				readText = known != null && known.text == read.text ? known.text : read.text;
			}
			text = readText;
			sourceReads.set(key, {
				version: version,
				text: readText,
				settled: known != null && known.version.compare(version) == 0
			});
		}
		requestSources.set(key, text);
		return text;
	}
}

/** A cold Analyze with no typed lint or unsaved changes reads only module diagnostics. */
private class CheckedEditorSnapshot extends Compiler {
	final names:Array<String>;

	function new(request:CompilerRequest, names:Array<String>) {
		super(request.stdlib);
		this.names = names;
		options = request.options;
	}

	public static function of(request:CompilerRequest, analysis:EditorAnalysis,
			stored:StoredBuild):Null<CheckedEditorSnapshot> {
		for (overlay in analysis.overlays) {
			var source = stored.checked.get(Paths.key(overlay.path));
			if (source == null || source.text != overlay.text)
				return null;
		}
		// The manifest and the roots are spelled as given (separators, `.` segments, case on Windows); compare them by key.
		var listed = [for (path in request.paths) Paths.key(DiskFiles.absolutePath(path)) => true],
			checkRoots = [for (path in request.checkRoots) Paths.key(DiskFiles.absolutePath(path)) => true],
			dependencyRoots = [for (path in request.dependencyRoots) Paths.key(DiskFiles.absolutePath(path))],
			files:Array<compiler.compilation.BuildResults.CheckedSource> = [];
		for (path in analysis.files) {
			var key = Paths.key(path), source = stored.checked.get(key);
			if (source == null || !listed.exists(Paths.key(source.physical)))
				return null;
			// A dependency made an extra root can demand bodies the entry never checked.
			for (root in dependencyRoots)
				if (Paths.keyContains(root,
					key) && !checkRoots.exists(root) && !checkRoots.exists(Paths.key(source.physical)))
					return null;
			files.push(source);
		}
		var result = new CheckedEditorSnapshot(request, stored.moduleNames);
		for (file in files)
			result.update(file.path, file.text, file.name, file.physical);
		for (warning in stored.warnings) {
			var module = result.modules.get(warning.module);
			if (module != null)
				module.diagnostics.push(warning.diagnostic);
		}
		return result;
	}

	override public function analyze(entryModule:String, ?token:compiler.core.CancellationToken,
			?request:compiler.Compiler.AnalysisRequest):compiler.Compiler.AnalysisResult
		return CompilerDriver.nothingAnalyzed(names);
}
