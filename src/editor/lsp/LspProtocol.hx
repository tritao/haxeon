package editor.lsp;

import compiler.core.DiskFiles;
import compiler.core.DynamicJson;
import std.thread.Mutex;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.service.EditorMessages.EditorAnswer;
import compiler.service.EditorMessages.EditorQuery;
import compiler.service.EditorMessages.EditorQueryKind;
import compiler.service.EditorMessages.ServedRange;
import compiler.service.EditorMessages.SourceOverlay;
import compiler.modules.ModulePath;
import compiler.service.LanguageService;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspWire.LspJson;
import editor.lsp.LspWire.LspLocation;
import editor.lsp.LspWire.LspRange;
#if !wasm
import profiler.ProfilerService;
#end
import runtime.DynamicAccess;
import std.json.JsonWriter;
import std.time.Clock;
import workspace.EditorSources;
import workspace.ProjectWorkspace;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;

@:allow(editor.lsp)
class LspRequestError extends Exception {
	public final code:Int;

	public function new(code:Int, message:String) {
		super(message);
		this.code = code;
	}
}

/** What a request answered by the editor's own compiler needs of its document's analysis (`servedOrLocal`). */
enum LocalRequirement {
	/** Whatever the analysis left, even failed or stale. */
	AnyAnalysis;

	/** Current type information (`requireCurrent`). */
	CurrentTypes;

	/** Current type information, else current syntax (`requireNavigationSyntax`). */
	NavigationSyntax;

	/** Current type information with every name of the file resolved (`requireCurrent`, `requireResolved`). */
	ResolvedNames;
}

/** Minimal standard LSP adapter over the compiler-owned language service. */
@:allow(editor.lsp)
class LspProtocol {
	final warmedEntries:Map<String, Bool> = [];
	/**
	 * The editor's own compiler, which answers what no check session serves: made by `makeService` when it first answers
	 * (`localService`), and given its configuration and sources only then. While a session serves every request it is never made,
	 * so no compiler is created and no build or base cache loaded.
	 */
	var made:Null<LanguageService> = null;

	final makeService:() -> LanguageService;

	/** The standard library the editor's compiler reads, which links and the bundled packages are found by without it. */
	final stdlib:String;

	/** The workspace's sources and the open documents' text, which the editor's compiler is given when it answers (`localService`). */
	final sources = new EditorSources();

	/**
	 * The configuration the editor's compiler is to answer in, given to it when it next answers (`localService`): null for the
	 * default one. `configurationPending` until it is.
	 */
	var localConfiguration:Null<HaxeProjectConfiguration> = null;

	var configurationPending = true;

	/** The id of the configuration the editor's compiler was last given ("" the default one), null before it answered at all. */
	var appliedConfigurationId:Null<String> = null;

	/** Normalized physical scope root keys of the active configuration, for demand-loading lazy disk sources. */
	var activeScopeKeys:Null<Array<String>> = null;

	/** Set while handling `workspace/symbol` / `workspaceSymbol/resolve` so `localService()` materializes lazy sources only if no check session serves. */
	var materializeAllSources = false;

	/** The check sessions the diagnostics are analysed in, and the queries answered in, when one serves a configuration (`CheckSessions`). */
	final checkSessions:CheckSessions;

	/**
	 * The diagnostics a check session last served, by `servedKey` of configuration and module: a later pass that does not target
	 * the module shows these, not what the editor's compiler holds from an analysis of its own, so they do not alternate.
	 */
	final servedDiagnostics:Map<String, Array<Diagnostic>> = [];

	/** What the typed lint rules found in the open documents a check session last served, as `servedDiagnostics` keeps the rest. */
	final servedLint:Map<String, Array<LspLint.LintFinding>> = [];

	/**
	 * Whether a check session answered the last query (`servedIn`) or pull of diagnostics (`servedPull`, and every module of a
	 * workspace pull).
	 */
	var lastQueryServed = false;

	var configurationSource:Null<String>;

	/** The id of the project configuration last given to the service: a file it shares with others stays with it. */
	var activeConfigurationId:Null<String>;

	final documents = new DocumentStore();
	final openDocumentPaths:Map<String, Bool> = [];
	#if !wasm
	final profiler = new ProfilerService();
	#end

	public final project = new ProjectWorkspace();

	final documentSync = new LspDocumentSync();
	final features = new LspFeatureHandlers();

	/** The colors of documents opened before anything is analysed. */
	final coldColors = new ColdColors();

	final lint:LspLint;

	#if !wasm
	/** What answers for `.hxon` documents, in place of `documentSync`, `features` and the compiler. */
	final hxon:LspHxon;

	/** Whether `hxon` is another thread's (`detachHxon`), and nothing here touches it. */
	var hxonDetached = false;
	#end

	final activeRequests:Map<String, CancellationToken> = [];
	final preemptedWorkspaceDiagnostics:Map<String, Bool> = [];
	var activeWorkspaceDiagnosticKey:Null<String> = null;

	/** Where messages go that precede a request's response (`LspDispatcher`), else they are returned with it. */
	var partialResultEmitter:Null<(String) -> Void> = null;

	/** The document of each request for semantic tokens not answered yet, by request (under `requestMutex`). */
	final coloringDocuments:Map<String, String> = [];

	/** The requests for semantic tokens an edit of their document cancelled (`supersedeColoring`), under `requestMutex`. */
	final supersededRequests:Map<String, Bool> = [];
	final requestMutex = new Mutex();
	final refreshSupported:Map<String, Bool> = [];
	final refreshPending:Map<String, String> = [];
	final refreshQueued:Map<String, Bool> = [];
	final refreshByRequest:Map<String, String> = [];
	var refreshSequence = 0;

	public var lastForegroundAnalysisMs(default, null):Float = 0.0;

	var foregroundAnalysisFailure:Null<String>;

	public var lastBackgroundAnalysisMs(default, null):Float = 0.0;

	var shutdownRequested = false;
	var exitRequested = false;

	/**
		Answers over the editor's own compiler that `makeService` makes, reading `stdlib`, on the first request no check session
		serves. `checkSessions` off leaves every analysis and query in the editor's own compilers (`haxeon lsp --no-server`).
	 **/
	public function new(stdlib:String, @:escaping makeService:() -> LanguageService, checkSessions = true) {
		this.stdlib = stdlib;
		this.makeService = makeService;
		this.checkSessions = new CheckSessions(checkSessions);
		this.lint = new LspLint(stdlib, path -> {
			var open = documents.forPath(path);
			return open == null ? null : open.source;
		});
		#if !wasm
		this.hxon = new LspHxon();
		#end
		project.bundledPackages = bundledPackages(stdlib);
	}

	/** Answers over `service`, already made. */
	public static function over(service:LanguageService, checkSessions = true):LspProtocol {
		var protocol = new LspProtocol(service.stdlib, () -> service, checkSessions);
		protocol.made = service;
		return protocol;
	}

	/** The editor's own compiler once it answered (`localService`), else null: until then it holds nothing. */
	function answeredService():Null<LanguageService>
		return appliedConfigurationId == null ? null : made;

	/**
		The packages the SDK bundles: `packages` beside the standard library in a checkout (and in the SDK a checkout stages, whose
		standard library is the checkout's), else null.
	 **/
	static function bundledPackages(stdlib:String):Null<String> {
		var directory = Paths.join([Paths.directory(DiskFiles.absolutePath(stdlib)), "packages"]);
		return DiskFiles.exists(directory) && DiskFiles.isDirectory(directory) ? directory : null;
	}

	/** Handle one JSON-RPC message and return zero or more JSON-RPC messages. */
	public function handle(message:String):Array<String> {
		var request:Dynamic;
		try {
			request = DynamicJson.parse(message);
		} catch (_:Exception) {
			return [error(null, -32700, "Parse error")];
		}
		return handleParsed(request);
	}

	/** Handle an already-parsed JSON-RPC message and return zero or more JSON-RPC messages. */
	public function handleParsed(request:Dynamic):Array<String> {
		if (request == null)
			return [error(null, -32600, "Invalid Request")];
		final rawMethod:Null<String> = DynamicAccess.field(request, "method");
		var id:Dynamic = DynamicAccess.field(request, "id");
		if (rawMethod == null)
			return (id != null
				&& (DynamicAccess.hasField(request,
				"result") || DynamicAccess.hasField(request, "error"))) ? serverResponse(id) : id == null
				? [] : [error(id, -32600, "Invalid Request")];
		final method = rawMethod;
		if (shutdownRequested && method != "exit")
			return id == null ? [] : [error(id, -32600, "Server has shut down")];
		function feature(run:(LspProtocol, Dynamic, CancellationToken) -> Null<LspJson>):Array<String>
			return cancellable(id, token -> run(this, request, token));
		return guarded(id, () -> {
			#if !wasm
			if (!hxonDetached && hxon.handles(method, request))
				return hxon.handle(this, method, request, id);
			#end
			return switch method {
				case "initialize": initialize(request, id);
				case "initialized": [watcherRegistration()];
				case "shutdown":
					shutdownRequested = true;
					dispose();
					[response(id, null)];
				case "exit":
					exitRequested = true;
					dispose();
					[];
				case "workspace/executeCommand": [response(id, executeCommand(request))];
				case "textDocument/didOpen": documentSync.synchronize(this, request, true);
				case "textDocument/didChange": documentSync.synchronize(this, request, false);
				case "textDocument/didClose": documentSync.closeDocument(this, request);
				case "workspace/didChangeWatchedFiles": documentSync.watchedFiles(this, request)
					#if !wasm
					.concat(hxonDetached ? [] : hxon.watchedFiles(this, request))
					#end
					;
				case "workspace/willRenameFiles": feature(features.willRenameFiles);
				case "workspace/didChangeConfiguration": changeConfiguration(request);
				case "workspace/didChangeWorkspaceFolders": documentSync.changeWorkspaceFolders(this, request)
					#if !wasm
					.concat(hxonDetached ? [] : hxon.changeFolders(this, request))
					#end
					;
				case "workspace/symbol": withAllSources(() -> feature(features.workspaceSymbols));
				case "workspace/diagnostic": workspaceDiagnostic(request, id);
				case "workspaceSymbol/resolve": withAllSources(() -> feature(features.resolveWorkspaceSymbol));
				case "textDocument/documentSymbol": feature(features.documentSymbols);
				case "textDocument/completion": feature(features.completion);
				case "completionItem/resolve": feature(features.resolveCompletion);
				case "textDocument/documentHighlight": feature(features.documentHighlights);
				case "textDocument/diagnostic": feature(documentSync.documentDiagnostic);
				case "textDocument/semanticTokens/full": feature(features.semanticTokens);
				case "textDocument/semanticTokens/range": feature(features.semanticTokenRange);
				case "textDocument/semanticTokens/full/delta": feature(features.semanticTokenDelta);
				case "textDocument/codeLens": feature(features.codeLenses);
				case "textDocument/codeAction": feature(features.codeActions);
				case "textDocument/inlayHint": feature(features.inlayHints);
				case "textDocument/prepareCallHierarchy": feature(features.prepareCallHierarchy);
				case "callHierarchy/incomingCalls": cancellable(id,
					token -> features.callHierarchyCalls(this, request, token, true));
				case "callHierarchy/outgoingCalls": cancellable(id,
					token -> features.callHierarchyCalls(this, request, token, false));
				case "textDocument/prepareTypeHierarchy": feature(features.prepareTypeHierarchy);
				case "typeHierarchy/supertypes": cancellable(id,
					token -> features.typeHierarchyTypes(this, request, token, true));
				case "typeHierarchy/subtypes": cancellable(id,
					token -> features.typeHierarchyTypes(this, request, token, false));
				case _ if (LspSyntax.answers(method)): cancellable(id, token -> syntaxAnswer(method, request, token));
				case "textDocument/hover": feature(features.hover);
				case "textDocument/signatureHelp": feature(features.signatureHelp);
				case "textDocument/definition": feature(features.definition);
				case "textDocument/typeDefinition": feature(features.typeDefinition);
				case "textDocument/implementation": feature(features.implementations);
				case "textDocument/references": feature(features.references);
				case "textDocument/prepareRename": feature(features.prepareRename);
				case "textDocument/rename": feature(features.rename);
				case "$/cancelRequest":
					cancel(request);
					[];
				default: id == null ? [] : [error(id, -32601, 'Method not found: $method')];
			};
		});
	}

	function withAllSources(run:() -> Array<String>):Array<String> {
		materializeAllSources = true;
		try {
			var result = run();
			materializeAllSources = false;
			return result;
		} catch (failure:Exception) {
			materializeAllSources = false;
			throw failure;
		}
	}

	/**
		Answers `workspace/diagnostic`. With a `partialResultToken` the reports go out as `$/progress` notifications, a batch at
		a time, and the response holds none.
	 **/
	function workspaceDiagnostic(request:Dynamic, id:Dynamic):Array<String> {
		var partialToken:Dynamic = DynamicAccess.field(LspWire.required(request, "params"), "partialResultToken"),
			collected:Array<String> = [],
			progress:Null<(Array<LspJson>) -> Void> = null;
		if (partialToken != null)
			progress = items -> {
				var message = notification("$/progress", LspWire.json(out -> {
					out.beginObject();
					LspWire.writeUntyped(out.name("token"), partialToken);
					out.name("value").beginObject();
					LspWire.writeList(out.name("items"), items);
					out.endObject().endObject();
				})),
					emit = partialResultEmitter;
				if (emit != null)
					emit(message);
				else
					collected.push(message);
			};
		var answer = cancellable(id, token -> {
			var key = requestKey(id);
			requestMutex.acquire();
			activeWorkspaceDiagnosticKey = key;
			requestMutex.release();
			try {
				var report = documentSync.workspaceDiagnostic(this, request, token, progress);
				requestMutex.acquire();
				if (activeWorkspaceDiagnosticKey == key)
					activeWorkspaceDiagnosticKey = null;
				preemptedWorkspaceDiagnostics.remove(key);
				requestMutex.release();
				return report;
			} catch (failure:Exception) {
				requestMutex.acquire();
				if (activeWorkspaceDiagnosticKey == key)
					activeWorkspaceDiagnosticKey = null;
				requestMutex.release();
				throw failure;
			}
		});
		return collected.concat(answer);
	}

	/** The answer to a request of a document's syntax, when no lane beside the worker takes it (`LspSyntaxLane`). */
	function syntaxAnswer(method:String, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var document = document(request),
			defines = LspSyntax.definesOf(project.configurationFor(document.path, activeConfigurationId));
		return LspSyntax.answer(method, request, document, defines, documents, sources, stdlib, token);
	}

	/** What `answer` gives for request `id`, null for a notification; else the error response its failure is, on any thread. */
	function guarded(id:Dynamic, answer:() -> Array<String>):Array<String> {
		try {
			return answer();
		} catch (failure:LspRequestError) {
			return id == null ? [] : [error(id, failure.code, failure.message)];
		} catch (_:CancellationError) {
			if (id == null)
				return [];
			if (takePreemptedWorkspaceDiagnostic(id))
				return [
					error(id, -32802, "Server cancelled workspace diagnostics",
						LspWire.json(out -> out.beginObject().name("retriggerRequest").bool(true).endObject()))
				];
			return [error(id, -32800, "Request cancelled")];
		} catch (failure:Exception) {
			return id == null ? [] : [error(id, -32603, '$failure')];
		}
	}

	public function shouldExit():Bool
		return exitRequested;

	public function enableProfilerNotifications(@:escaping emit:(String) -> Void):Void {
		#if !wasm
		profiler.setEmitter(message -> {
			// The profiler names every message's method; one without is malformed, and dropped rather than sent.
			var method:Null<String> = DynamicAccess.field(message, "method");
			if (method != null)
				emit(notification(method, LspWire.untyped(DynamicAccess.field(message, "params"))));
		});
		#end
	}

	public function dispose():Void {
		#if !wasm
		profiler.close();
		#end
	}

	public function enablePartialResults(@:escaping emit:(String) -> Void):Void
		partialResultEmitter = emit;

	public function enableDeferredDiagnostics():Void
		documentSync.deferDiagnostics = true;

	/**
		Whether parsed request `request` should wait for the running background analysis instead of cancelling it: the pass is
		currently analysing the request's own document, by its path on disk. Cancelling would drop all of the pass's work, and
		the request would then repeat it from the start. Once the current target finishes, the pass yields to the joined
		foreground request.
	 **/
	public function joinsBackgroundAnalysis(request:Dynamic):Bool
		return documentSync.joinsBackgroundAnalysis(request);

	/**
		Whether parsed notification `request` opens a document with the text the editor already holds for that file
		(`EditorSources.loadedText`), as an editor reopening its last session does: the sources the background pass types are the
		same, so it is not an edit, and does not cancel the pass (without doing synchronous disk I/O on the stdin reader thread).
	 **/
	public function opensUnchangedDocument(request:Dynamic):Bool
		return documentSync.opensUnchangedDocument(this, request);

	/**
	 * Whether parsed `workspace/didChangeWatchedFiles` `request` changes what the projects are or which sources they have: a
	 * configuration, or a source made or deleted. Safe on the reader thread.
	 */
	function changesProjects(request:Dynamic):Bool {
		var changes:Dynamic = DynamicAccess.field(DynamicAccess.field(request, "params"), "changes");
		if (!(changes is Array))
			return false;
		for (change in cast(changes, Array<Dynamic>)) {
			var uri:Dynamic = DynamicAccess.field(change, "uri");
			if ((uri is String) && (DynamicAccess.field(change, "type") != 2 || project.isConfiguration(uri)))
				return true;
		}
		return false;
	}

	#if !wasm
	/** Leaves the `.hxon` documents to the caller, whose thread alone uses what this returns from then on (`LspHxonLane`). */
	function detachHxon():LspHxon {
		hxonDetached = true;
		return hxon;
	}
	#end

	/**
	 * The projects as they are once message `sequence` is handled, for the syntax requests answered on another thread
	 * (`LspSyntaxLane`).
	 */
	function syntaxProjects(sequence:Int):LspSyntax.SyntaxProjects {
		var defines:Map<String, Map<String, String>> = [];
		for (document in documents)
			defines.set(Paths.key(document.path),
				LspSyntax.definesOf(project.configurationFor(document.path, activeConfigurationId)));
		var selected = project.selectedConfiguration();
		return new LspSyntax.SyntaxProjects(sequence, defines,
			selected == null ? project.configurations.copy() : [selected]);
	}

	/** Whether deferred diagnostics still have queued targets waiting to be analysed. */
	public function hasPendingDiagnostics():Bool
		return #if !wasm (!hxonDetached && hxon.pending) || #end documentSync.hasPendingDiagnostics();

	public function cancelPendingDiagnostics():Void
		documentSync.cancelPendingDiagnostics();

	public function analyzePendingDiagnostics():Array<String>
		return #if !wasm (hxonDetached
			? [] : hxon.diagnosePending()).concat #end(documentSync.analyzePendingDiagnostics(this));

	function initialize(request:Dynamic, id:Dynamic):Array<String> {
		var params = LspWire.required(request, "params");
		features.completionSnippets = clientCompletionSnippets(params);
		documentSync.supportsPullDiagnostics = LspWire.dig(params,
			["capabilities", "textDocument", "diagnostic"]) != null;
		refreshSupported.set("semanticTokens", clientRefreshSupport(params, "semanticTokens"));
		refreshSupported.set("diagnostic", clientRefreshSupport(params, "diagnostics"));
		refreshSupported.set("inlayHint", clientRefreshSupport(params, "inlayHint"));
		project.initialize(params, sources);
		#if !wasm
		if (!hxonDetached)
			hxon.initialize(request);
		#end
		if (project.configurations.length > 0)
			configure(project.configurations[0]);
		else if (project.implicitConfiguration != null)
			configure(project.implicitConfiguration);
		coldColors.configure(clientRefreshSupport(params, "semanticTokens"), clientAugmentsSyntax(params),
			syntaxProjects(0));
		var result = [response(id, initializeResult())];
		for (message in project.errors)
			result.push(projectProblem(message));
		return result;
	}

	/** Tells the person of `message`, an error of the workspace's projects (`ProjectWorkspace.errors`). */
	static function projectProblem(message:String):String
		return showMessage('Haxe project configuration: $message');

	/** An error the person is told of. */
	static function showMessage(message:String):String
		return notification("window/showMessage",
			LspWire.json(out -> out.beginObject().name("type").int(1).name("message").string(message).endObject()));

	function changeConfiguration(request:Dynamic):Array<String> {
		var params = LspWire.required(request, "params"),
			settings:Dynamic = DynamicAccess.field(params, "settings"),
			selected:Dynamic = settings;
		if (settings != null && DynamicAccess.hasField(settings, "haxeon"))
			selected = DynamicAccess.field(settings, "haxeon");
		lint.invalidate();
		var id:Dynamic = LspWire.field(selected, "configuration");
		if (id != null && !(id is String))
			return [showMessage("haxeon.configuration must be a build id or configuration path")];
		if (!project.selectConfiguration(cast id))
			return [showMessage('Unknown Haxe build configuration: $id')];
		var configuration = project.configurationFor(configurationSource ?? "");
		if (configuration != null)
			configure(configuration);
		else if (activeConfigurationId != null)
			configureDefault();
		documentSync.analysisGeneration++;
		for (module in diagnosedModules())
			documentSync.pendingDiagnosticTargets.set(module, true);
		features.clearAllSemanticTokenSnapshots();
		documentSync.clearAllPullDiagnosticSnapshots();
		return refreshRequests();
	}

	function watcherRegistration():String
		return serverRequest("haxeon/register-watchers", "client/registerCapability", LspWire.json(out -> {
			out.beginObject().name("registrations").beginArray().beginObject();
			out.name("id").string("haxeon-workspace-files").name("method").string("workspace/didChangeWatchedFiles");
			out.name("registerOptions").beginObject().name("watchers").beginArray();
			for (pattern in [
				"**/*.hx",
				"**/*.hxml",
				"**/haxe.json",
				"**/haxeon.toml",
				"**/haxeon.json",
				"**/*.workspace.toml",
				"**/*.workspace.json",
				"**/haxeon.lock",
				"**/*.hxi",
				"**/*.hxon",
				"**/*.hxmap"
			])
				out.beginObject().name("globPattern").string(pattern).name("kind").int(7).endObject();
			out.endArray().endObject().endObject().endArray().endObject();
		}));

	function initializeResult():LspJson
		return LspWire.json(out -> {
			out.beginObject().name("capabilities").beginObject();
			out.name("positionEncoding").string("utf-16");
			out.name("textDocumentSync").beginObject().name("openClose").bool(true).name("change").int(2).endObject();
			out.name("documentSymbolProvider").bool(true);
			// The quote and "#" start a value in HXON (`LspFeatureHandlers.completion`).
			out.name("completionProvider").beginObject().name("triggerCharacters").strings([".", "\"", "#"])
				.name("resolveProvider").bool(true).endObject();
			out.name("documentHighlightProvider").bool(true);
			out.name("diagnosticProvider").beginObject().name("identifier").string("haxeon")
				.name("interFileDependencies")
				.bool(true).name("workspaceDiagnostics").bool(true).endObject();
			out.name("semanticTokensProvider").beginObject();
			out.name("legend").beginObject().name("tokenTypes").strings(LspFeatureHandlers.SEMANTIC_TOKEN_TYPES)
				.name("tokenModifiers").strings(LspFeatureHandlers.SEMANTIC_TOKEN_MODIFIERS).endObject();
			out.name("range").bool(true).name("full").beginObject().name("delta").bool(true).endObject();
			out.endObject();
			out.name("codeActionProvider").beginObject().name("codeActionKinds").strings([
				"quickfix",
				"refactor",
				"refactor.extract",
				"refactor.inline",
				"refactor.rewrite",
				"source.organizeImports"
			]).endObject();
			out.name("inlayHintProvider").bool(true);
			out.name("callHierarchyProvider").bool(true);
			out.name("typeHierarchyProvider").bool(true);
			out.name("codeLensProvider").beginObject().name("resolveProvider").bool(false).endObject();
			out.name("foldingRangeProvider").bool(true);
			out.name("documentFormattingProvider").bool(true);
			out.name("documentRangeFormattingProvider").bool(true);
			out.name("selectionRangeProvider").bool(true);
			out.name("documentLinkProvider").beginObject().name("resolveProvider").bool(false).endObject();
			out.name("hoverProvider").bool(true);
			out.name("signatureHelpProvider").beginObject().name("triggerCharacters").strings(["(", ","]).endObject();
			out.name("definitionProvider").bool(true);
			out.name("typeDefinitionProvider").bool(true);
			out.name("implementationProvider").bool(true);
			out.name("referencesProvider").bool(true);
			out.name("renameProvider").beginObject().name("prepareProvider").bool(true).endObject();
			out.name("workspaceSymbolProvider").beginObject().name("resolveProvider").bool(true).endObject();
			out.name("executeCommandProvider").beginObject().name("commands").strings([
				"haxeon.profiler.connect",
				"haxeon.profiler.start",
				"haxeon.profiler.pause",
				"haxeon.profiler.poll",
				"haxeon.profiler.reset",
				"haxeon.profiler.snapshot",
				"haxeon.profiler.captureStart",
				"haxeon.profiler.captureStop",
				"haxeon.profiler.disconnect"
			]).endObject();
			out.name("workspace").beginObject();
			out.name("workspaceFolders").beginObject().name("supported").bool(true).name("changeNotifications")
				.bool(true)
				.endObject();
			out.name("fileOperations").beginObject().name("willRename").beginObject().name("filters").beginArray();
			writeRenameFilter(out, "**/*.hx", "file");
			// A folder's rename moves the modules under it, and only a folder filter asks for it.
			writeRenameFilter(out, "**/*", "folder");
			out.endArray().endObject().endObject();
			out.endObject().endObject();
			out.name("serverInfo").beginObject().name("name").string("haxeon").name("version").string("0.1.0")
				.endObject();
			out.endObject();
		});

	static function writeRenameFilter(out:JsonWriter, glob:String, matches:String):Void
		out.beginObject().name("scheme").string("file").name("pattern").beginObject().name("glob").string(glob)
			.name("matches").string(matches).endObject().endObject();

	function executeCommand(request:Dynamic):LspJson {
		var params = LspWire.required(request, "params"),
			command = LspWire.requiredString(params, "command"),
			rawArguments:Dynamic = DynamicAccess.field(params, "arguments"),
			arguments:Array<Dynamic> = rawArguments == null ? [] : cast rawArguments;
		if (!(arguments is Array))
			throw new InternalError('Field "arguments" must be an array');
		#if wasm
		throw new LspRequestError(-32602, 'Unsupported command "$command"');
		#else
		if (!command.startsWith("haxeon.profiler."))
			throw new LspRequestError(-32602, 'Unsupported command "$command"');
		return LspWire.untyped(profiler.execute(command, arguments));
		#end
	}

	function configurationForModule(module:String):Null<HaxeProjectConfiguration> {
		var physical = sourcePhysicalPath(module);
		return project.configurationFor(physical == null ? "" : project.diskPath(physical), activeConfigurationId);
	}

	/**
	 * The modules with a source: the workspace's and the open documents' (`sources`), and, once the editor's own compiler answered,
	 * those its analyses loaded (the standard library's).
	 */
	function knownModules():Array<String> {
		var known = sources.modules(), local = answeredService();
		if (local == null)
			return known;
		var seen = [for (module in known) module => true];
		for (module in local.knownModules())
			if (!seen.exists(module))
				known.push(module);
		std.Comparison.sort(known);
		return known;
	}

	/** The modules a pass over the whole workspace diagnoses. */
	function diagnosedModules():Array<String>
		return [for (module in knownModules()) {
			var physical = sourcePhysicalPath(module);
			if (physical == null || isDiagnosed(project.diskPath(physical)))
				module;
		}];

	/** Whether the editor shows diagnostics of the file at `diskPath`: the SDK's own packages have them only when open. */
	function isDiagnosed(diskPath:String):Bool
		return !project.isBundledSource(diskPath) || documents.forPath(diskPath) != null;

	/** The file on disk of `module`: its source's, else the one the editor's compiler loaded it from; null for none. */
	function sourcePhysicalPath(module:String):Null<String> {
		var known = sources.physicalPathOf(module), local = answeredService();
		return known != null || local == null ? known : local.sourcePhysicalPath(module);
	}

	/** The modules that depend on `module` in any configuration the editor's compiler holds: none before it was made. */
	function dependentModulesAcrossConfigurations(module:String):Array<String> {
		var local = made;
		return local == null ? [] : local.dependentModulesAcrossConfigurations(module);
	}

	/** The source of `module` in the editor's text: its source's (`sources`), else the editor's compiler's; null for none. */
	function sourceOf(module:String):Null<SourceFile> {
		var known = sources.sourceOf(module), local = answeredService();
		if (known != null || local == null)
			return known;
		var state = local.compiler.modules.get(module);
		return state == null || !state.isSourceFile() ? null : state.source;
	}

	/** The open documents `configuration` owns, as the overlays a check session reads in place of their files. */
	function openOverlays(configuration:HaxeProjectConfiguration):Array<SourceOverlay> {
		var overlays:Array<SourceOverlay> = [];
		for (path in openDocumentPaths.keys()) {
			var document = documents.forPath(path);
			if (document != null && configuration.owns(document.path))
				overlays.push({path: document.path, text: document.source});
		}
		return overlays;
	}

	/**
	 * `kind` at `offset` of `document` (to `end` for a range's kinds; `text` the new name of a rename), answered in the session of
	 * its configuration's check (`servedIn`): null when none answers it, and the caller answers it here.
	 */
	function servedQuery(document:LspDocument, kind:EditorQueryKind, offset:ByteOffset, end:ByteOffset,
			token:CancellationToken, ?text:String):Null<EditorAnswer> {
		lastQueryServed = false;
		var configuration = project.configurationFor(document.path, activeConfigurationId);
		return configuration == null ? null : servedIn(configuration, {
			kind: kind,
			file: document.path,
			position: offset.toInt(),
			end: end.toInt(),
			overlays: openOverlays(configuration),
			text: text
		}, token);
	}

	/**
	 * `kind` at `offset` of `document` (to `end`; `text` the new name of a rename) answered in the session of its configuration's
	 * check (`servedQuery`) through `served`; else answered here through `local`, by the editor's own compiler once `document`
	 * is analysed (`ensureAnalyzed`) and its analysis meets `requirement`.
	 */
	function servedOrLocal<T>(document:LspDocument, kind:EditorQueryKind, offset:ByteOffset, end:ByteOffset,
			token:CancellationToken, requirement:LocalRequirement, served:(EditorAnswer) -> T,
			local:(LanguageService) -> T,
			?text:String):T {
		var answer = servedQuery(document, kind, offset, end, token, text);
		if (answer != null)
			return served(answer);
		ensureAnalyzed(document, token);
		switch requirement {
			case AnyAnalysis:
			case CurrentTypes:
				requireCurrent(document);
			case NavigationSyntax:
				requireNavigationSyntax(document);
			case ResolvedNames:
				requireCurrent(document);
				requireResolved(document);
		}
		return local(localService());
	}

	/**
	 * `query` answered in the session of `configuration`'s check (`CheckSessions.query`), its overlays the configuration's open
	 * documents: null when none answers it, and the caller answers it here. A refusal (a rename of a program that does not type, a
	 * hierarchy item that is gone) fails the request with its reason. A served query leaves the editor's own compilers as they
	 * were: its configuration is not activated (`activateConfiguration`), nothing is analysed.
	 */
	function servedIn(configuration:HaxeProjectConfiguration, query:EditorQuery,
			token:CancellationToken):Null<EditorAnswer> {
		lastQueryServed = false;
		var answer = checkSessions.query(configuration, query, token);
		token.check();
		if (answer == null || !answer.loaded)
			return null;
		lastQueryServed = true;
		var refused = answer.refused;
		if (refused != null)
			throw new LspRequestError(-32801, refused);
		return answer;
	}

	/**
	 * A query of the program that reads no file (`EditorQueries.readsFile`: workspace symbols, and the calls or types of a hierarchy
	 * item), answered in the session of `configuration`'s check (`servedIn`).
	 */
	function servedProgramQuery(configuration:HaxeProjectConfiguration,
			kind:EditorQueryKind,
			token:CancellationToken, ?text:String, ?identity:String):Null<EditorAnswer>
		return servedIn(configuration, {
			kind: kind,
			file: "",
			position: 0,
			end: 0,
			overlays: openOverlays(configuration),
			text: text,
			identity: identity
		}, token);

	/** The configuration the editor's compilers answer for now: the active one, else the project's first. */
	function currentConfiguration():Null<HaxeProjectConfiguration> {
		var id = activeConfigurationId,
			active = id == null ? null : project.configurationById(id);
		return active != null ? active : project.configurations.length > 0 ? project.configurations[0] : null;
	}

	/** A location an answer of a check session names, as the editor's location. */
	function servedLocationJson(range:ServedRange):LspLocation
		return {uri: documents.uri(range.path), range: LspWire.servedRange(range)};

	static inline function servedKey(configuration:Null<String>, module:String):String
		return (configuration ?? "") + "\n" + module;

	function ensureAnalyzed(document:LspDocument, token:CancellationToken):Void {
		foregroundAnalysisFailure = null;
		lastForegroundAnalysisMs = 0;
		var path = compilerPath(document),
			module = ModulePath.fromFile(path),
			local = localService(),
			roots = analysisRoots(module);
		var existing = local.compiler.modules.get(module),
			dirty = documentSync.dirtyDiagnosticTargets.exists(module)
				|| (existing != null && existing.hasDeferredWork());
		if (!dirty) {
			if (local.isCurrent(path))
				return;
			switch local.cachedAnalysisOutcome(module, roots) {
				case Succeeded:
					return;
				case Failed(message):
					foregroundAnalysisFailure = message;
					return;
				case null:
			}
		}
		var started = Clock.unixTime();
		if (documentSync.deferDiagnostics)
			token.check();
		try
			analyzeDocument(local, module, roots, token)
		catch (cancelled:CancellationError)
			throw cancelled
		catch (error:CompileError) {
			foregroundAnalysisFailure = error.diagnostic.format();
		} catch (error:Exception) {
			#if !wasm
			if (dirty)
				std.thread.Thread.recoverStackOverflow();
			#end
			foregroundAnalysisFailure = '$error';
		}
		if (dirty)
			documentSync.dirtyDiagnosticTargets.remove(module);
		lastForegroundAnalysisMs = (Clock.unixTime() - started) * 1000.0;
	}

	/**
	 * A pull client's analysis parses closed imports as headers, with the open files of this configuration as its other roots.
	 * The roots follow what is open alone, never what has been parsed: analyses of one set of documents then reach one set of
	 * modules, so each keeps the semantic program the last one built. Null for an analysis of the entry's whole closure.
	 */
	function analysisRoots(module:String):Null<Array<String>> {
		if (!documentSync.supportsPullDiagnostics || !documentSync.deferDiagnostics)
			return null;
		var roots:Array<String> = [];
		for (path in openDocumentPaths.keys()) {
			var name = ModulePath.fromFile(project.compilerPath(path));
			if (name != module && project.configurationFor(path, activeConfigurationId)?.id == activeConfigurationId)
				roots.push(name);
		}
		std.Comparison.sort(roots);
		return roots;
	}

	function analyzeDocument(local:LanguageService, module:String, roots:Null<Array<String>>,
			token:Null<CancellationToken>):Void {
		if (roots == null)
			local.analyze(module, token);
		else
			local.analyzeOpenDocuments(module, token, roots.length == 0 ? null : roots);
	}

	/** Indexes up to `limit` workspace modules for the editor's own compiler, once it has answered (`answeredService`). */
	public function indexWorkspaceSymbolsChunk(limit:Int):Bool {
		var local = answeredService();
		return local != null && localService().indexWorkspaceSymbolsChunk(limit);
	}

	/** Whether the editor's own compiler's workspace symbols are to be indexed: once it answers, of the sources it holds. */
	public function workspaceSymbolsIndexNeedsWork():Bool {
		var local = answeredService();
		return local != null && (configurationPending || sources.changed() || local.workspaceSymbolsIndexNeedsWork());
	}

	/**
		Runs `query` under request `id`'s token: the one `admitRequest` registered when the request was queued, which a
		`$/cancelRequest` may already have cancelled, else a new one.
	 **/
	function cancellable(id:Dynamic, query:(CancellationToken) -> Null<LspJson>):Array<String> {
		var key = requestKey(id);
		requestMutex.acquire();
		var admitted = activeRequests.get(key),
			token = admitted != null ? admitted : new CancellationToken();
		activeRequests.set(key, token);
		requestMutex.release();
		try {
			token.check();
			var result = query(token);
			removeRequest(key);
			return [response(id, result)];
		} catch (failure:Exception) {
			requestMutex.acquire();
			var superseded = supersededRequests.exists(key);
			requestMutex.release();
			removeRequest(key);
			// "Content modified": the editor asks again for the text it has now.
			if (superseded && (failure is CancellationError))
				throw new LspRequestError(-32801, "The document changed");
			throw failure;
		}
	}

	function cancel(request:Dynamic):Void {
		var id = DynamicAccess.field(LspWire.required(request, "params"), "id");
		if (id == null)
			return;
		requestMutex.acquire();
		var token = activeRequests.get(requestKey(id));
		if (token != null)
			token.cancel();
		requestMutex.release();
	}

	/**
		Registers request `id` as it is queued, before it runs, so a `$/cancelRequest` that arrives while it waits cancels it
		(`cancellable` then answers it cancelled without analysing anything). `retireRequest` drops it once it is answered.
		`coloring` is the request itself when it asks for semantic tokens, which an edit of its document cancels too
		(`supersedeColoring`).
	 **/
	public function admitRequest(id:Dynamic, ?coloring:Dynamic):Void {
		var key = requestKey(id),
			uri = coloring == null ? null : namedDocument(coloring);
		requestMutex.acquire();
		if (!activeRequests.exists(key))
			activeRequests.set(key, new CancellationToken());
		if (uri != null)
			coloringDocuments.set(key, uri);
		requestMutex.release();
	}

	/**
		Cancels the requests for semantic tokens of the document that parsed notification `change` edits, queued or running: they
		are answered "content modified", and the editor asks for the new text's.
	 **/
	public function supersedeColoring(change:Dynamic):Void {
		var uri = namedDocument(change);
		if (uri == null)
			return;
		requestMutex.acquire();
		for (key => document in coloringDocuments) {
			var token = document == uri ? activeRequests.get(key) : null;
			if (token != null) {
				supersededRequests.set(key, true);
				token.cancel();
			}
		}
		requestMutex.release();
	}

	/** The document parsed message `message` names, or null when it names none. */
	static function namedDocument(message:Dynamic):Null<String> {
		var uri:Dynamic = LspWire.dig(message, ["params", "textDocument", "uri"]);
		return (uri is String) ? cast uri : null;
	}

	/** Drops request `id`'s token (`admitRequest`): it was answered, or will never run. */
	public function retireRequest(id:Dynamic):Void {
		var key = requestKey(id);
		requestMutex.acquire();
		activeRequests.remove(key);
		coloringDocuments.remove(key);
		supersededRequests.remove(key);
		preemptedWorkspaceDiagnostics.remove(key);
		if (activeWorkspaceDiagnosticKey == key)
			activeWorkspaceDiagnosticKey = null;
		requestMutex.release();
	}

	/** Whether queued request `id` has already been cancelled by `$/cancelRequest`. */
	public function isRequestCancelled(id:Dynamic):Bool {
		var key = requestKey(id);
		requestMutex.acquire();
		var token = activeRequests.get(key),
			cancelled = token != null && token.cancelled;
		requestMutex.release();
		return cancelled;
	}

	function takePreemptedWorkspaceDiagnostic(id:Dynamic):Bool {
		var key = requestKey(id);
		requestMutex.acquire();
		var preempted = preemptedWorkspaceDiagnostics.exists(key);
		if (preempted)
			preemptedWorkspaceDiagnostics.remove(key);
		requestMutex.release();
		return preempted;
	}

	function removeRequest(key:String):Void {
		requestMutex.acquire();
		activeRequests.remove(key);
		coloringDocuments.remove(key);
		supersededRequests.remove(key);
		if (activeWorkspaceDiagnosticKey == key)
			activeWorkspaceDiagnosticKey = null;
		requestMutex.release();
	}

	static function requestKey(id:Dynamic):String
		return LspWire.encode(LspWire.untyped(id));

	/** Whether `path` is a placeholder module's (`ModuleReachability.placeholder`), which no client can open. */
	static function placeholderPath(path:String):Bool
		return path.startsWith(compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX);

	function locationJson(path:String, start:Int, end:Int, ?source:SourceFile):LspLocation {
		var target = source == null ? sourceForPath(path) : source;
		return {uri: documents.uri(project.diskPath(path)), range: sourceRange(target, start, end)};
	}

	function sourceForPath(path:String):SourceFile {
		var diskPath = project.diskPath(path),
			open = documents.forPath(diskPath);
		if (open != null)
			return open.snapshot;
		return closedSourceForPath(path, diskPath);
	}

	function closedSourceForPath(path:String, diskPath:String):SourceFile {
		var local = localService(), state = local.compiler.moduleForPath(path);
		if (state == null && diskPath != path)
			state = local.compiler.moduleForPath(diskPath);
		if (state == null) {
			var fromSources = sources.sourceOf(ModulePath.fromFile(path));
			if (fromSources != null)
				return fromSources;
			throw new InternalError('Unknown source path: $path');
		}
		return state.source;
	}

	static function sourceRange(source:SourceFile, start:Int, end:Int):LspRange
		return {start: source.lspPosition(start), end: source.lspPosition(end)};

	function document(request:Dynamic):LspDocument
		return documents.get(documentUri(request));

	function requireNavigationSyntax(document:LspDocument):Void {
		var path = compilerPath(document), local = localService();
		if (!local.isCurrent(path) && !local.hasCurrentSyntax(path))
			requireCurrent(document);
	}

	function requireCurrent(document:LspDocument):Void {
		var path = compilerPath(document);
		if (!localService().isCurrent(path))
			throw new LspRequestError(-32801,
				foregroundAnalysisFailure == null
				? "Language analysis has not produced current type information for this file"
				: "Language analysis could not complete: " + foregroundAnalysisFailure);
	}

	/**
		Requires that the document and the other loaded modules of its configuration name only modules, types and variables
		that exist: an editor's analysis types unresolved names as Dynamic and goes on, so a rename could silently miss uses
		in any module whose types or bindings fell back to Dynamic.
	 **/
	function requireResolved(document:LspDocument):Void {
		var currentName = ModulePath.fromFile(compilerPath(document)),
			modules = localService().compiler.modules,
			current = modules.get(currentName);
		if (current != null)
			for (diagnostic in current.diagnostics)
				if (diagnostic.unresolvedName != null)
					throw new LspRequestError(-32801,
						"Rename needs every name of this file resolved: " + diagnostic.format());
		var others = [
			for (name => state in modules)
				if (name != currentName && state.isSourceFile()) name
		];
		std.Comparison.sort(others);
		for (name in others) {
			var state = modules.get(name);
			if (state != null)
				for (diagnostic in state.diagnostics)
					if (diagnostic.unresolvedName != null)
						throw new LspRequestError(-32801,
							"Rename needs every name in the workspace resolved: " + diagnostic.format());
		}
	}

	function revalidateActiveConfiguration():Void {
		var configuration:Null<HaxeProjectConfiguration> = null,
			source = configurationSource;
		if (source != null)
			configuration = project.configurationFor(source, activeConfigurationId);
		var currentId = activeConfigurationId;
		if (configuration == null && currentId != null)
			configuration = project.configurationById(currentId);
		if (configuration == null) {
			if (project.configurations.length > 0)
				configuration = project.configurations[0];
			else {
				var implicit = project.implicitConfiguration;
				if (implicit != null)
					configuration = implicit;
			}
		}
		if (configuration != null)
			configure(configuration);
		else
			configureDefault();
	}

	function compilerPath(document:LspDocument):String
		return activateConfiguration(document.path);

	function activateConfiguration(path:String):String {
		configurationSource = path;
		var configuration = project.configurationFor(path, activeConfigurationId);
		if (configuration != null)
			configure(configuration);
		else
			configureDefault();
		return project.compilerPath(path);
	}

	/**
	 * Lets go of the compilers of configurations the projects no longer have, as an edit of a manifest makes another. The others
	 * stay when their last document closes, as many as `LanguageService.configurationCompilerLimit` allows, so coming back to
	 * a project types nothing again.
	 */
	function pruneUnusedConfigurations():Void {
		var local = made;
		if (local == null)
			return;
		var keep:Map<String, Bool> = [];
		for (configuration in project.everyConfiguration())
			keep.set(LanguageService.configurationKey(configuration.scopeId, configuration.ffiIdentity), true);
		for (openPath in openDocumentPaths.keys())
			if (project.configurationFor(openPath, activeConfigurationId) == null) {
				keep.set(LanguageService.configurationKey("default", ""), true);
				break;
			}
		local.pruneInactiveConfigurations(key -> keep.exists(key));
	}

	/** Makes `configuration` the active one, which the editor's compiler answers in from its next answer (`localService`). */
	function configure(configuration:HaxeProjectConfiguration):Void {
		activeConfigurationId = configuration.id;
		localConfiguration = configuration;
		configurationPending = true;
	}

	/** Makes the default configuration (no project's) the active one, as `configure` does a project's. */
	function configureDefault():Void {
		activeConfigurationId = null;
		localConfiguration = null;
		configurationPending = true;
	}

	/**
	 * The editor's own compiler, about to answer: given the active configuration, with the open documents of that configuration in
	 * its scope, and the sources that changed since it last answered (`EditorSources.flush`). Until a request needs it, it is not
	 * made (`makeService`): what a check session serves never comes here.
	 */
	function localService():LanguageService {
		var service = made;
		if (service == null) {
			service = makeService();
			made = service;
		}
		// Only a server that diagnoses in the background finishes what an analysis leaves for later.
		service.defersImportedBodies = documentSync.deferDiagnostics;
		if (configurationPending) {
			configurationPending = false;
			var configuration = localConfiguration;
			if (configuration == null) {
				service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
				appliedConfigurationId = "";
				activeScopeKeys = null;
			} else {
				var scope = project.sourceScopeOf(configuration);
				for (openPath in openDocumentPaths.keys()) {
					var owner = project.configurationFor(openPath, configuration.id);
					if (owner != null && owner.id == configuration.id && scope.indexOf(openPath) < 0)
						scope.push(openPath);
				}
				std.Comparison.sort(scope);
				service.configure(configuration.id, configuration.scopeId, configuration.defines.copy(),
					configuration.ffi, configuration.ffiIdentity, configuration.nullSafety.copy(),
					configuration.sourcePackages.copy(), configuration.documentedPackage, configuration.warnings.copy(),
					configuration.escapingClosures.copy(), scope,
					[for (dir in configuration.buildCacheDirectories) dir]);
				appliedConfigurationId = configuration.id;
				activeScopeKeys = [for (root in scope) Paths.key(root)];
			}
			var scopeKeys = activeScopeKeys;
			service.compiler.setLazySources(module -> sources.lazyLoad(module, scopeKeys),
				pkg -> sources.lazyPackageModules(pkg, scopeKeys),
				() -> sources.lazyAllModules(scopeKeys));
		}
		if (materializeAllSources)
			sources.flushAll(service, activeScopeKeys);
		else
			sources.flush(service);
		return service;
	}

	function diagnosticContext(path:String, ?preferred:String):String {
		var configuration = project.configurationFor(path, preferred ?? activeConfigurationId);
		return configuration == null ? "default" : configuration.id;
	}

	static function documentUri(request:Dynamic):String
		return LspWire.requiredString(LspWire.required(LspWire.required(request, "params"), "textDocument"), "uri");

	static function workspaceFolderUris(raw:Dynamic):Array<String> {
		if (!(raw is Array))
			throw new LspRequestError(-32602, "Workspace folder changes must be arrays");
		return [for (folder in cast(raw, Array<Dynamic>)) LspWire.requiredString(folder, "uri")];
	}

	static function clientCompletionSnippets(params:Dynamic):Bool
		return LspWire.dig(params,
			["capabilities", "textDocument", "completion", "completionItem", "snippetSupport"]) == true;

	/** Whether the client colors words, literals and comments itself, and wants of the server only what a grammar cannot tell. */
	static function clientAugmentsSyntax(params:Dynamic):Bool
		return LspWire.dig(params, ["capabilities", "textDocument", "semanticTokens", "augmentsSyntaxTokens"]) == true;

	static function clientRefreshSupport(params:Dynamic, feature:String):Bool
		return LspWire.dig(params, ["capabilities", "workspace", feature, "refreshSupport"]) == true;

	function refreshRequests(?only:String):Array<String> {
		var result:Array<String> = [];
		for (feature in only == null ? ["semanticTokens", "diagnostic", "inlayHint"] : [only])
			if (refreshSupported.get(feature) == true) {
				if (refreshPending.exists(feature))
					refreshQueued.set(feature, true);
				else
					result.push(beginRefresh(feature));
			}
		return result;
	}

	function beginRefresh(feature:String):String {
		var id = "haxeon/refresh/" + feature + "/" + refreshSequence++,
			method = switch feature {
				case "semanticTokens": "workspace/semanticTokens/refresh";
				case "diagnostic": "workspace/diagnostic/refresh";
				case "inlayHint": "workspace/inlayHint/refresh";
				default: throw new InternalError('Unknown refresh feature "$feature"');
			};
		refreshPending.set(feature, id);
		refreshByRequest.set(id, feature);
		return serverRequest(id, method);
	}

	function serverResponse(id:Dynamic):Array<String> {
		if (!(id is String))
			return [];
		var key:String = cast id, feature = refreshByRequest.get(key);
		if (feature == null)
			return [];
		refreshByRequest.remove(key);
		if (refreshPending.get(feature) == key)
			refreshPending.remove(feature);
		if (!refreshQueued.exists(feature))
			return [];
		refreshQueued.remove(feature);
		return [beginRefresh(feature)];
	}

	/** A JSON-RPC message, whose fields after `jsonrpc` `body` writes. */
	static function message(@:escaping body:(JsonWriter) -> Void):String
		return LspWire.encode(LspWire.json(out -> {
			out.beginObject().name("jsonrpc").string("2.0");
			body(out);
			out.endObject();
		}));

	static function writeValue(out:JsonWriter, value:Null<LspJson>):Void {
		if (value == null)
			out.nil();
		else
			value.write(out);
	}

	static function response(id:Dynamic, result:Null<LspJson>):String
		return message(out -> {
			LspWire.writeUntyped(out.name("id"), id);
			writeValue(out.name("result"), result);
		});

	static function notification(method:String, params:LspJson):String
		return message(out -> {
			out.name("method").string(method);
			params.write(out.name("params"));
		});

	static function serverRequest(id:String, method:String, ?params:LspJson):String
		return message(out -> {
			out.name("id").string(id).name("method").string(method);
			if (params != null)
				params.write(out.name("params"));
		});

	static function error(id:Dynamic, code:Int, text:String, ?data:LspJson):String
		return message(out -> {
			LspWire.writeUntyped(out.name("id"), id);
			out.name("error").beginObject().name("code").int(code).name("message").string(text);
			if (data != null)
				data.write(out.name("data"));
			out.endObject();
		});

	/**
		Preempts any currently running `workspace/diagnostic` request so interactive requests and edits do not wait behind a
		workspace-wide sweep. The cancelled request answers with LSP `-32802` (`{retriggerRequest: true}`).
	 **/
	public function preemptWorkspaceDiagnostics():Void {
		requestMutex.acquire();
		var key = activeWorkspaceDiagnosticKey;
		if (key != null) {
			var token = activeRequests.get(key);
			if (token != null && !token.cancelled) {
				preemptedWorkspaceDiagnostics.set(key, true);
				token.cancel();
			}
		}
		requestMutex.release();
	}
}
