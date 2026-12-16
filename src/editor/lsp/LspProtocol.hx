package editor.lsp;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.modules.ModulePath;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQuery;
import compiler.driver.CompilerServerProtocol.EditorQueryKind;
import compiler.driver.CompilerServerProtocol.ServedHierarchyItem;
import compiler.driver.CompilerServerProtocol.ServedRange;
import compiler.driver.CompilerServerProtocol.ServedSignature;
import compiler.driver.CompilerServerProtocol.ServedToken;
import compiler.driver.CompilerServerProtocol.SourceOverlay;
import compiler.service.LanguageService;
import compiler.service.LanguageService.TextEdit;
import editor.ProfilerService;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.ProjectWorkspace;
import haxe.Json;

@:nullSafety(Strict)
private class LspRequestError extends haxe.Exception {
	public final code:Int;

	public function new(code:Int, message:String) {
		super(message);
		this.code = code;
	}
}

private typedef SemanticTokenSnapshot = {
	final uri:String;
	final context:String;
	final data:Array<Int>;
}

private typedef DiagnosticSnapshot = {
	final context:String;
	final version:Null<Int>;
	final fingerprint:String;
	final resultId:String;
}

/** An edit of a code action or a rename: its file on disk, its range as LSP's, and its text. */
private typedef ActionEdit = {
	final path:String;
	final range:Dynamic;
	final newText:String;
}

private typedef MultiConfigAnalysis = {
	final states:Map<String, compiler.modules.ModuleState>;
	final diagnostics:Map<String, Array<Diagnostic>>;
	final remaining:Array<String>;
	final cancelled:Bool;

	/** How many targets a check session analysed, and how many the editor's own compilers did. */
	final served:Int;

	final analysedHere:Int;
}

/** Minimal standard LSP adapter over the compiler-owned language service. */
@:nullSafety(Strict)
class LspProtocol {
	static final SEMANTIC_TOKEN_TYPES = [
		"namespace",
		"type",
		"class",
		"enum",
		"interface",
		"struct",
		"typeParameter",
		"parameter",
		"variable",
		"property",
		"enumMember",
		"event",
		"function",
		"method",
		"macro",
		"keyword",
		"modifier",
		"comment",
		"string",
		"number",
		"regexp",
		"operator",
		"decorator"
	];
	static final SEMANTIC_TOKEN_MODIFIERS = [
		"declaration",
		"definition",
		"readonly",
		"static",
		"deprecated",
		"abstract",
		"async",
		"modification",
		"documentation",
		"defaultLibrary"
	];

	final service:LanguageService;

	/** The check sessions the diagnostics are analysed in, and the queries answered in, when one serves a configuration (`CheckSessions`). */
	final checkSessions:CheckSessions;

	/**
	 * The diagnostics a check session last served, by `servedKey` of configuration and module: a later pass that does not target
	 * the module shows these, not what the editor's compiler holds from an analysis of its own, so they do not alternate.
	 */
	final servedDiagnostics:Map<String, Array<Diagnostic>> = [];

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
	final profiler = new ProfilerService();

	public final project = new ProjectWorkspace();

	final publishedDiagnostics:Map<String, String> = [];
	final publishedNonEmptyPaths:Map<String, Bool> = [];
	final activeRequests:Map<String, CancellationToken> = [];
	final requestMutex = new sys.thread.Mutex();
	final diagnosticMutex = new sys.thread.Mutex();
	final pullDiagnosticMutex = new sys.thread.Mutex();
	final semanticTokenMutex = new sys.thread.Mutex();
	final pendingDiagnosticTargets:Map<String, Bool> = [];
	final semanticTokenSnapshots:Map<String, SemanticTokenSnapshot> = [];
	final semanticTokenOrder:Array<String> = [];
	final pullDiagnosticSnapshots:Map<String, DiagnosticSnapshot> = [];
	final refreshSupported:Map<String, Bool> = [];
	final refreshPending:Map<String, String> = [];
	final refreshQueued:Map<String, Bool> = [];
	final refreshByRequest:Map<String, String> = [];
	var semanticTokenSequence = 0;
	var pullDiagnosticSequence = 0;
	var refreshSequence = 0;
	var diagnosticToken:Null<CancellationToken>;

	/**
		The file on disk of the module the running background pass is currently analysing, compared as `comparablePath` gives
		it (under `diagnosticMutex`), for `joinsBackgroundAnalysis`. Only the actively running target is joined so a request
		never waits behind unrelated queued modules.
	**/
	var activeBackgroundPath:Null<String> = null;

	/** The background pass a foreground request joined (under `diagnosticMutex`), so it yields after the current target. */
	var joinYieldToken:Null<CancellationToken> = null;

	var deferDiagnostics = false;
	var analysisGeneration = 0;
	var completionSnippets = false;

	public var lastForegroundAnalysisMs(default, null):Float = 0.0;

	var foregroundAnalysisFailure:Null<String>;

	public var lastBackgroundAnalysisMs(default, null):Float = 0.0;

	var shutdownRequested = false;
	var exitRequested = false;

	/** `checkSessions` off leaves every analysis and query in the editor's own compilers (`haxeon lsp --no-server`). */
	public function new(service:LanguageService, checkSessions = true) {
		this.service = service;
		this.checkSessions = new CheckSessions(checkSessions);
		project.bundledPackages = bundledPackages(service.stdlib);
	}

	/**
		The packages the SDK bundles: `packages` beside the standard library in a checkout (and in the SDK a checkout stages, whose
		standard library is the checkout's), else null.
	**/
	static function bundledPackages(stdlib:String):Null<String> {
		var directory = haxe.io.Path.join([haxe.io.Path.directory(sys.FileSystem.absolutePath(stdlib)), "packages"]);
		return sys.FileSystem.exists(directory) && sys.FileSystem.isDirectory(directory) ? directory : null;
	}

	/** Handle one JSON-RPC message and return zero or more JSON-RPC messages. */
	public function handle(message:String):Array<String> {
		var request:Dynamic;
		try {
			request = Json.parse(message);
		} catch (_:Dynamic) {
			return [error(null, -32700, "Parse error")];
		}
		return handleParsed(request);
	}

	/** Handle an already-parsed JSON-RPC message and return zero or more JSON-RPC messages. */
	public function handleParsed(request:Dynamic):Array<String> {
		if (request == null)
			return [error(null, -32600, "Invalid Request")];
		var method:Null<String> = Reflect.field(request, "method"),
			id:Dynamic = Reflect.field(request, "id");
		if (method == null)
			return id != null
				&& (Reflect.hasField(request,
				"result") || Reflect.hasField(request, "error")) ? serverResponse(id) : id == null
				? [] : [error(id, -32600, "Invalid Request")];
		if (shutdownRequested && method != "exit")
			return id == null ? [] : [error(id, -32600, "Server has shut down")];
		try {
			return switch method {
				case "initialize": initialize(request, id);
				case "initialized": [watcherRegistration()];
				case "shutdown":
					shutdownRequested = true;
					profiler.close();
					[response(id, null)];
				case "exit":
					exitRequested = true;
					profiler.close();
					[];
				case "workspace/executeCommand": [response(id, executeCommand(request))];
				case "textDocument/didOpen": synchronize(request, true);
				case "textDocument/didChange": synchronize(request, false);
				case "textDocument/didClose": closeDocument(request);
				case "workspace/didChangeWatchedFiles": watchedFiles(request);
				case "workspace/didChangeConfiguration": changeConfiguration(request);
				case "workspace/didChangeWorkspaceFolders": changeWorkspaceFolders(request);
				case "workspace/symbol": cancellable(id, token -> workspaceSymbols(request, token));
				case "workspace/diagnostic": cancellable(id, token -> workspaceDiagnostic(request, token));
				case "workspaceSymbol/resolve": cancellable(id, token -> resolveWorkspaceSymbol(request, token));
				case "textDocument/documentSymbol": cancellable(id, token -> documentSymbols(request, token));
				case "textDocument/completion": cancellable(id, token -> completion(request, token));
				case "completionItem/resolve": cancellable(id, token -> resolveCompletion(request, token));
				case "textDocument/documentHighlight": cancellable(id, token -> documentHighlights(request, token));
				case "textDocument/diagnostic": cancellable(id, token -> documentDiagnostic(request, token));
				case "textDocument/semanticTokens/full": cancellable(id, token -> semanticTokens(request, token));
				case "textDocument/semanticTokens/full/delta": cancellable(id,
					token -> semanticTokenDelta(request, token));
				case "textDocument/codeAction": cancellable(id, token -> codeActions(request, token));
				case "textDocument/inlayHint": cancellable(id, token -> inlayHints(request, token));
				case "textDocument/prepareCallHierarchy": cancellable(id,
					token -> prepareCallHierarchy(request, token));
				case "callHierarchy/incomingCalls": cancellable(id, token -> callHierarchyCalls(request, token, true));
				case "callHierarchy/outgoingCalls": cancellable(id, token -> callHierarchyCalls(request, token, false));
				case "textDocument/prepareTypeHierarchy": cancellable(id,
					token -> prepareTypeHierarchy(request, token));
				case "typeHierarchy/supertypes": cancellable(id, token -> typeHierarchyTypes(request, token, true));
				case "typeHierarchy/subtypes": cancellable(id, token -> typeHierarchyTypes(request, token, false));
				case "textDocument/foldingRange": cancellable(id, token -> foldingRanges(request, token));
				case "textDocument/formatting": cancellable(id, token -> formatting(request, token, false));
				case "textDocument/rangeFormatting": cancellable(id, token -> formatting(request, token, true));
				case "textDocument/selectionRange": cancellable(id, token -> selectionRanges(request, token));
				case "textDocument/documentLink": cancellable(id, token -> documentLinks(request, token));
				case "textDocument/hover": cancellable(id, token -> hover(request, token));
				case "textDocument/signatureHelp": cancellable(id, token -> signatureHelp(request, token));
				case "textDocument/definition": cancellable(id, token -> definition(request, token));
				case "textDocument/typeDefinition": cancellable(id, token -> typeDefinition(request, token));
				case "textDocument/implementation": cancellable(id, token -> implementations(request, token));
				case "textDocument/references": cancellable(id, token -> references(request, token));
				case "textDocument/prepareRename": cancellable(id, token -> prepareRename(request, token));
				case "textDocument/rename": cancellable(id, token -> rename(request, token));
				case "$/cancelRequest":
					cancel(request);
					[];
				default: id == null ? [] : [error(id, -32601, 'Method not found: $method')];
			};
		} catch (failure:LspRequestError) {
			return id == null ? [] : [error(id, failure.code, failure.message)];
		} catch (_:CancellationError) {
			return id == null ? [] : [error(id, -32800, "Request cancelled")];
		} catch (failure:Dynamic) {
			return id == null ? [] : [error(id, -32603, Std.string(failure))];
		}
	}

	public function shouldExit():Bool
		return exitRequested;

	public function enableProfilerNotifications(@:escaping emit:String->Void):Void
		profiler.setEmitter(message -> {
			// The profiler names every message's method; one without is malformed, and dropped rather than sent.
			var method:Null<String> = Reflect.field(message, "method");
			if (method != null)
				emit(notification(method, Reflect.field(message, "params")));
		});

	public function dispose():Void
		profiler.close();

	public function enableDeferredDiagnostics():Void
		deferDiagnostics = true;

	/**
		Whether parsed request `request` should wait for the running background analysis instead of cancelling it: the pass is
		currently analysing the request's own document, by its path on disk. Cancelling would drop all of the pass's work, and
		the request would then repeat it from the start. Once the current target finishes, the pass yields to the joined
		foreground request.
	**/
	public function joinsBackgroundAnalysis(request:Dynamic):Bool {
		if (request == null)
			return false;
		diagnosticMutex.acquire();
		var active = activeBackgroundPath;
		diagnosticMutex.release();
		if (active == null)
			return false;
		var params:Dynamic = Reflect.field(request, "params"),
			textDocument:Dynamic = params == null ? null : Reflect.field(params, "textDocument"),
			rawUri:Dynamic = textDocument == null ? null : Reflect.field(textDocument, "uri");
		if (!(rawUri is String))
			return false;
		var path = comparablePath(FileUri.toPath(cast rawUri));
		diagnosticMutex.acquire();
		var token = diagnosticToken,
			joins = token != null && activeBackgroundPath == path;
		if (joins && token != null)
			joinYieldToken = token;
		diagnosticMutex.release();
		return joins;
	}

	static inline function comparablePath(path:String):String
		return Paths.key(path);

	/**
		Whether parsed notification `request` opens a document with the text the compiler already holds in memory for that file,
		as an editor reopening its last session does: the sources the background pass types are the same, so it is not an edit,
		and does not cancel the pass (without doing synchronous disk I/O on the stdin reader thread).
	**/
	public function opensUnchangedDocument(request:Dynamic):Bool {
		if (request == null || Reflect.field(request, "method") != "textDocument/didOpen")
			return false;
		var params:Dynamic = Reflect.field(request, "params"),
			textDocument:Dynamic = params == null ? null : Reflect.field(params, "textDocument");
		if (textDocument == null)
			return false;
		var rawUri:Dynamic = Reflect.field(textDocument, "uri"),
			rawText:Dynamic = Reflect.field(textDocument, "text");
		if (!(rawUri is String) || !(rawText is String))
			return false;
		var path = FileUri.toPath(cast rawUri),
			loaded = service.loadedSource(path);
		return loaded != null && loaded == (cast rawText:String);
	}

	/** Whether deferred diagnostics still have queued targets waiting to be analysed. */
	public function hasPendingDiagnostics():Bool
		return pendingDiagnosticTargets.keys().hasNext();

	public function cancelPendingDiagnostics():Void {
		diagnosticMutex.acquire();
		if (diagnosticToken != null)
			diagnosticToken.cancel();
		diagnosticMutex.release();
	}

	public function analyzePendingDiagnostics():Array<String> {
		if (!deferDiagnostics)
			return [];
		var token = new CancellationToken();
		diagnosticMutex.acquire();
		diagnosticToken = token;
		activeBackgroundPath = null;
		joinYieldToken = null;
		diagnosticMutex.release();
		var generation = analysisGeneration,
			targets = [for (target in pendingDiagnosticTargets.keys()) target];
		for (target in targets)
			pendingDiagnosticTargets.remove(target);
		var started = Sys.time(),
			analysed = analyzeTargetsByConfiguration(targets, token, true, true);
		for (remaining in analysed.remaining)
			pendingDiagnosticTargets.set(remaining, true);
		clearDiagnosticToken(token);
		lastBackgroundAnalysisMs = (Sys.time() - started) * 1000.0;
		if (analysed.cancelled)
			return [];
		return generation == analysisGeneration ? diagnosticNotifications(generation, analysed.states,
			analysed.diagnostics) : [];
	}

	function initialize(request:Dynamic, id:Dynamic):Array<String> {
		var params = required(request, "params");
		completionSnippets = clientCompletionSnippets(params);
		refreshSupported.set("semanticTokens", clientRefreshSupport(params, "semanticTokens"));
		refreshSupported.set("diagnostic", clientRefreshSupport(params, "diagnostics"));
		refreshSupported.set("inlayHint", clientRefreshSupport(params, "inlayHint"));
		project.initialize(params, service);
		if (project.configurations.length > 0)
			configure(project.configurations[0]);
		else if (project.implicitConfiguration != null)
			configure(project.implicitConfiguration);
		var result = [response(id, initializeResult())];
		for (message in project.errors)
			result.push(notification("window/showMessage", {type: 1, message: 'Haxe project configuration: $message'}));
		return result;
	}

	function changeConfiguration(request:Dynamic):Array<String> {
		var params = required(request, "params"),
			settings:Dynamic = Reflect.field(params, "settings"),
			selected:Dynamic = settings;
		if (settings != null && Reflect.hasField(settings, "haxeon"))
			selected = Reflect.field(settings, "haxeon");
		var id:Dynamic = selected == null ? null : Reflect.field(selected, "configuration");
		if (id != null && !(id is String))
			return [
				notification("window/showMessage", {
					type: 1,
					message: "haxeon.configuration must be a build id or configuration path"
				})
			];
		if (!project.selectConfiguration(cast id))
			return [
				notification("window/showMessage", {type: 1, message: 'Unknown Haxe build configuration: $id'})
			];
		var configuration = project.configurationFor(configurationSource ?? "");
		if (configuration != null)
			configure(configuration);
		else if (activeConfigurationId != null) {
			activeConfigurationId = null;
			service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
		}
		analysisGeneration++;
		for (module in service.knownModules())
			pendingDiagnosticTargets.set(module, true);
		clearAllSemanticTokenSnapshots();
		clearAllPullDiagnosticSnapshots();
		return refreshRequests();
	}

	function watcherRegistration():String
		return serverRequest("haxeon/register-watchers", "client/registerCapability", {
			registrations: [
				{
					id: "haxeon-workspace-files",
					method: "workspace/didChangeWatchedFiles",
					registerOptions: {
						watchers: [
							{globPattern: "**/*.hx", kind: 7},
							{globPattern: "**/*.hxml", kind: 7},
							{globPattern: "**/haxe.json", kind: 7},
							{globPattern: "**/haxeon.json", kind: 7},
							{globPattern: "**/haxeon.toml", kind: 7},
							{globPattern: "**/*.hxi", kind: 7},
							{globPattern: "**/*.hxmap", kind: 7}
						]
					}
				}
			]
		});

	function initializeResult():Dynamic
		return {
			capabilities: {
				positionEncoding: "utf-16",
				textDocumentSync: {openClose: true, change: 2},
				documentSymbolProvider: true,
				completionProvider: {triggerCharacters: ["."], resolveProvider: true},
				documentHighlightProvider: true,
				diagnosticProvider: {identifier: "haxeon", interFileDependencies: true, workspaceDiagnostics: true},
				semanticTokensProvider: {
					legend: {tokenTypes: SEMANTIC_TOKEN_TYPES, tokenModifiers: SEMANTIC_TOKEN_MODIFIERS},
					full: {delta: true}
				},
				codeActionProvider: {codeActionKinds: ["quickfix"]},
				inlayHintProvider: true,
				callHierarchyProvider: true,
				typeHierarchyProvider: true,
				foldingRangeProvider: true,
				documentFormattingProvider: true,
				documentRangeFormattingProvider: true,
				selectionRangeProvider: true,
				documentLinkProvider: {
					resolveProvider: false
				},
				hoverProvider: true,
				signatureHelpProvider: {triggerCharacters: ["(", ","]},
				definitionProvider: true,
				typeDefinitionProvider: true,
				implementationProvider: true,
				referencesProvider: true,
				renameProvider: {prepareProvider: true},
				workspaceSymbolProvider: {resolveProvider: true},
				executeCommandProvider: {
					commands: [
						"haxeon.profiler.connect",
						"haxeon.profiler.start",
						"haxeon.profiler.pause",
						"haxeon.profiler.poll",
						"haxeon.profiler.reset",
						"haxeon.profiler.snapshot",
						"haxeon.profiler.captureStart",
						"haxeon.profiler.captureStop",
						"haxeon.profiler.disconnect"
					]
				},
				workspace: {workspaceFolders: {supported: true, changeNotifications: true}}
			},
			serverInfo: {name: "haxeon", version: "0.1.0"}
		};

	function executeCommand(request:Dynamic):Dynamic {
		var params = required(request, "params"),
			command = requiredString(params, "command"),
			rawArguments:Dynamic = Reflect.field(params, "arguments"),
			arguments:Array<Dynamic> = rawArguments == null ? [] : cast rawArguments;
		if (!(arguments is Array))
			throw new InternalError('Field "arguments" must be an array');
		if (!StringTools.startsWith(command, "haxeon.profiler."))
			throw new LspRequestError(-32602, 'Unsupported command "$command"');
		return profiler.execute(command, arguments);
	}

	function synchronize(request:Dynamic, opening:Bool):Array<String> {
		var params:Dynamic = required(request, "params"),
			textDocument:Dynamic = required(params, "textDocument"),
			uri = requiredString(textDocument, "uri"),
			version = requiredInt(textDocument, "version"),
			document:Null<LspDocument>;
		if (opening)
			document = documents.open(uri, version, requiredString(textDocument, "text"));
		else {
			var rawChanges:Dynamic = required(params, "contentChanges");
			if (!(rawChanges is Array))
				throw new LspRequestError(-32602, 'Field "contentChanges" must be an array');
			document = documents.applyChanges(uri, version, cast rawChanges);
		}
		if (document == null)
			return [];
		if (opening) {
			openDocumentPaths.set(document.path, true);
			project.includeDocument(document.path, document.source, service, path -> documents.forPath(path) != null);
		}
		var path = activateConfiguration(document.path);
		if (opening)
			pruneUnusedConfigurations();
		var changed = !opening || !service.hasUnchangedSource(path, document.source, document.path),
			generation = changed ? ++analysisGeneration : analysisGeneration;
		var changedModule = ModulePath.fromFile(path),
			previousState = service.compiler.modules.get(changedModule),
			hadPreviousDiagnostics = previousState != null && previousState.diagnostics.length > 0;
		service.update(path, document.source, document.path);
		var targets = service.compiler.dependentModules(changedModule);
		if (targets.length == 0)
			targets.push(changedModule);
		else if (targets.indexOf(changedModule) < 0)
			targets.unshift(changedModule);
		if (deferDiagnostics) {
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
			return [];
		}
		var bodyOnlyClean = false;
		if (!opening && changed) {
			try {
				service.analyze(changedModule);
				var currentState = service.compiler.modules.get(changedModule);
				bodyOnlyClean = service.lastAnalysisBodyOnly && !hadPreviousDiagnostics
					&& currentState != null && currentState.diagnostics.length == 0;
			} catch (_:CompileError) {}
		}
		for (target in targets) {
			if (target == changedModule && !opening && changed)
				continue;
			if (bodyOnlyClean) {
				var depState = service.compiler.modules.get(target);
				if (depState != null && depState.ast != null && depState.lastGoodRevision == depState.revision
					&& depState.diagnostics.length == 0)
					continue;
			}
			try
				service.analyze(target)
			catch (_:CompileError) {}
		}
		return generation == analysisGeneration ? diagnosticNotifications(generation) : [];
	}

	function closeDocument(request:Dynamic):Array<String> {
		var uri = documentUri(request),
			document = documents.get(uri),
			compilerPath = project.compilerPath(document.path),
			module = ModulePath.fromFile(compilerPath),
			targets = service.dependentModulesAcrossConfigurations(module);
		clearSemanticTokenSnapshots(uri);
		clearPullDiagnosticSnapshot(uri);
		documents.close(uri);
		openDocumentPaths.remove(document.path);
		var restored = project.restore(document.path, service);
		if (configurationSource == document.path)
			configurationSource = null;
		var currentId = activeConfigurationId;
		if (currentId != null && project.configurationById(currentId) == null)
			revalidateActiveConfiguration();
		publishedDiagnostics.set(uri, "");
		var result = [notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []})];
		if (!restored) {
			pruneUnusedConfigurations();
			return result;
		}
		var generation = ++analysisGeneration;
		if (targets.length == 0 && service.sourcePhysicalPath(module) != null)
			targets.push(module);
		if (deferDiagnostics) {
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
			pruneUnusedConfigurations();
		} else {
			var analysed = analyzeTargetsByConfiguration(targets);
			if (generation == analysisGeneration)
				for (message in diagnosticNotifications(generation, analysed.states, analysed.diagnostics))
					result.push(message);
		}
		return result;
	}

	function watchedFiles(request:Dynamic):Array<String> {
		var changes:Array<Dynamic> = cast required(required(request, "params"), "changes"),
			targets:Map<String, Bool> = [],
			configurationChanged = false,
			mutated = false;
		for (change in changes) {
			var path = ProjectWorkspace.pathFromUri(requiredString(change, "uri"));
			if (project.isConfiguration(path)) {
				configurationChanged = true;
				continue;
			}
			if (!StringTools.endsWith(path, ".hx"))
				continue;
			var open = documents.forPath(path) != null,
				compilerPath = project.compilerPath(path),
				module = ModulePath.fromFile(compilerPath);
			if (!open) {
				for (dependent in service.compiler.dependentModules(module))
					targets.set(dependent, true);
				mutated = true;
			}
			project.refresh(path, service, open);
			if (!open && service.sourcePhysicalPath(module) != null)
				targets.set(module, true);
		}
		if (configurationChanged) {
			project.reload(service, path -> documents.forPath(path) != null, activeConfigurationId);
			revalidateActiveConfiguration();
			for (module in service.knownModules())
				targets.set(module, true);
			mutated = true;
		}
		if (!mutated)
			return [];
		var generation = ++analysisGeneration;
		if (deferDiagnostics) {
			for (target in targets.keys())
				pendingDiagnosticTargets.set(target, true);
			return refreshRequests();
		}
		var analysed = analyzeTargetsByConfiguration([for (target in targets.keys()) target]);
		var result = generation == analysisGeneration ? diagnosticNotifications(generation, analysed.states,
			analysed.diagnostics) : [];
		for (message in refreshRequests())
			result.push(message);
		return result;
	}

	function changeWorkspaceFolders(request:Dynamic):Array<String> {
		var event = required(required(request, "params"), "event"),
			added = workspaceFolderUris(required(event, "added")),
			removed = workspaceFolderUris(required(event, "removed")),
			previousUris:Map<String, Bool> = [];
		for (module in service.knownModules()) {
			var physical = service.sourcePhysicalPath(module);
			if (physical != null)
				previousUris.set(documents.uri(project.diskPath(physical)), true);
		}
		project.changeWorkspaceFolders(added, removed, service, path -> documents.forPath(path) != null,
			activeConfigurationId);
		revalidateActiveConfiguration();
		clearAllSemanticTokenSnapshots();
		clearAllPullDiagnosticSnapshots();
		var currentUris:Map<String, Bool> = [],
			targets = service.knownModules();
		for (module in targets) {
			var physical = service.sourcePhysicalPath(module);
			if (physical != null)
				currentUris.set(documents.uri(project.diskPath(physical)), true);
		}
		var result:Array<String> = [];
		for (uri in previousUris.keys())
			if (!currentUris.exists(uri)) {
				publishedDiagnostics.set(uri, "");
				result.push(notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []}));
			}
		var generation = ++analysisGeneration;
		pendingDiagnosticTargets.clear();
		if (deferDiagnostics) {
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
			for (message in refreshRequests())
				result.push(message);
			return result;
		}
		var analysed = analyzeTargetsByConfiguration(targets);
		if (generation == analysisGeneration)
			for (message in diagnosticNotifications(generation, analysed.states, analysed.diagnostics))
				result.push(message);
		for (message in refreshRequests())
			result.push(message);
		return result;
	}

	function configurationForModule(module:String):Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration> {
		var state = service.compiler.modules.get(module);
		if (state != null)
			return project.configurationFor(project.diskPath(state.source.path), activeConfigurationId);
		var physical = service.sourcePhysicalPath(module);
		if (physical != null)
			return project.configurationFor(project.diskPath(physical), activeConfigurationId);
		return project.configurationFor("", activeConfigurationId);
	}

	/**
	 * Analyses `targets` grouped one configuration at a time (the active configuration first), snapshots full closure
	 * diagnostics before switching away from each configuration, recovers stack overflows per target, and restores the
	 * user's `activeConfigurationId` afterward.
	 */
	function analyzeTargetsByConfiguration(targets:Array<String>, ?token:CancellationToken,
			trackBackground:Bool = false,
			skipCached:Bool = false):MultiConfigAnalysis {
		var savedConfigurationId = activeConfigurationId,
			savedConfiguration = savedConfigurationId == null ? null : project.configurationById(savedConfigurationId),
			groups:Map<String, Array<String>> = [],
			configurations:Map<String, Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration>> = [],
			order:Array<String> = [],
			sorted = targets.copy();
		sorted.sort(Reflect.compare);
		for (target in sorted) {
			var configuration = configurationForModule(target),
				key = configuration == null ? "" : configuration.id,
				group = groups.get(key);
			if (group == null) {
				group = [];
				groups.set(key, group);
				configurations.set(key, configuration);
				order.push(key);
			}
			group.push(target);
		}
		var active = savedConfigurationId ?? "";
		order.sort((left, right) -> left == active ? -1 : right == active ? 1 : Reflect.compare(left, right));
		var states:Map<String, compiler.modules.ModuleState> = [],
			diagnosticsByModule:Map<String, Array<Diagnostic>> = [],
			remaining:Array<String> = [],
			cancelled = false,
			servedCount = 0,
			analysedHere = 0;
		function snapshotCurrent(groupTargets:Map<String, Bool>):Void {
			for (name => state in service.compiler.modules) {
				if (!state.isSourceFile())
					continue;
				if (!states.exists(name) || groupTargets.exists(name)) {
					states.set(name, state);
					var diskPath = project.diskPath(state.source.path),
						open = documents.forPath(diskPath),
						served = servedDiagnostics.get(servedKey(activeConfigurationId, name));
					diagnosticsByModule.set(name,
						served != null ? served : open == null
						? (state.diagnostics.length == 0 ? EMPTY_DIAGNOSTICS : state.diagnostics.copy())
						: service.moduleDiagnostics(state));
				}
			}
		}
		function restoreConfiguration():Void {
			if (activeConfigurationId == savedConfigurationId)
				return;
			var saved = savedConfiguration;
			if (saved != null)
				configure(saved);
			else {
				activeConfigurationId = null;
				service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
			}
		}
		function collectRemaining(groupIndex:Int, targetIndex:Int):Void {
			for (gi in groupIndex...order.length) {
				var group = groups.get(order[gi]);
				if (group == null)
					continue;
				var start = gi == groupIndex ? targetIndex : 0;
				for (ti in start...group.length)
					remaining.push(group[ti]);
			}
		}
		var groupIndex = 0, targetIndex = 0;
		try {
			while (groupIndex < order.length) {
				var key = order[groupIndex],
					configuration = configurations.get(key),
					group = groups.get(key);
				if (group == null || group.length == 0) {
					groupIndex++;
					continue;
				}
				if (configuration != null) {
					if (activeConfigurationId != configuration.id)
						configure(configuration);
				} else if (activeConfigurationId != null) {
					activeConfigurationId = null;
					service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
				}
				if (configuration != null) {
					var served = analyzeInCheckSession(configuration, group, states, diagnosticsByModule, token);
					if (token != null)
						token.check();
					var before = group.length;
					group = [for (target in group) if (!served.exists(target)) target];
					servedCount += before - group.length;
					groups.set(key, group);
				}
				var groupTargets:Map<String, Bool> = [], yielded = false;
				targetIndex = 0;
				while (targetIndex < group.length) {
					if (token != null)
						token.check();
					var target = group[targetIndex];
					analysedHere++;
					groupTargets.set(target, true);
					servedDiagnostics.remove(servedKey(activeConfigurationId, target));
					if (!skipCached || service.cachedAnalysisOutcome(target) == null) {
						if (trackBackground) {
							var state = service.compiler.modules.get(target),
								targetPath = state == null
									? null : comparablePath(state.source.physicalPath ?? state.source.path);
							diagnosticMutex.acquire();
							activeBackgroundPath = targetPath;
							diagnosticMutex.release();
						}
						try
							service.analyze(target, token)
						catch (cancel:CancellationError) {
							if (trackBackground) {
								diagnosticMutex.acquire();
								activeBackgroundPath = null;
								diagnosticMutex.release();
							}
							throw cancel;
						} catch (_:CompileError) {} catch (_:Dynamic) {
							portable.CurrentThread.recoverStackOverflow();
						}
						if (trackBackground) {
							diagnosticMutex.acquire();
							activeBackgroundPath = null;
							diagnosticMutex.release();
						}
					}
					targetIndex++;
					if (trackBackground && token != null) {
						diagnosticMutex.acquire();
						var yieldNow = joinYieldToken == token;
						diagnosticMutex.release();
						if (yieldNow && (targetIndex < group.length || groupIndex + 1 < order.length)) {
							collectRemaining(groupIndex, targetIndex);
							yielded = true;
							break;
						}
					}
				}
				snapshotCurrent(groupTargets);
				if (yielded)
					break;
				groupIndex++;
			}
		} catch (cancel:CancellationError) {
			restoreConfiguration();
			pruneUnusedConfigurations();
			if (!trackBackground)
				throw cancel;
			// Cancellation drops this pass without publishing, so re-queue every target;
			// already-completed targets hit `cachedAnalysisOutcome` in O(1) on resume and still get snapshotted.
			remaining = [];
			collectRemaining(0, 0);
			cancelled = true;
		}
		restoreConfiguration();
		pruneUnusedConfigurations();
		return {
			states: states,
			diagnostics: diagnosticsByModule,
			remaining: remaining,
			cancelled: cancelled,
			served: servedCount,
			analysedHere: analysedHere
		};
	}

	/**
	 * Analyses the modules of `targets` in the session `configuration`'s check keeps (`CheckSessions`), with the open documents of
	 * the configuration as overlays, and records each module it serves in `states` and `diagnostics`, as an analysis here would.
	 * Returns the modules served; the rest are analysed here. A cancelled `token` gives up waiting for the session, and the caller
	 * drops the pass.
	 */
	function analyzeInCheckSession(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration,
			targets:Array<String>,
			states:Map<String, compiler.modules.ModuleState>,
			diagnostics:Map<String, Array<Diagnostic>>, ?token:CancellationToken):Map<String, Bool> {
		var served:Map<String, Bool> = [], files:Array<String> = [], targetByFile:Map<String, String> = [];
		for (target in targets) {
			var state = service.compiler.modules.get(target);
			if (state == null || !state.isSourceFile())
				continue;
			var file = project.diskPath(state.source.path);
			if (!haxe.io.Path.isAbsolute(file) || targetByFile.exists(file))
				continue;
			files.push(file);
			targetByFile.set(file, target);
		}
		var answer = checkSessions.analyze(configuration, files, openOverlays(configuration), token);
		if (answer == null)
			return served;
		for (file => found in answer) {
			var target = targetByFile.get(file),
				state = target == null ? null : service.compiler.modules.get(target);
			if (target == null || state == null)
				continue;
			var shown = CheckSessions.diagnostics(state.source, found);
			states.set(target, state);
			diagnostics.set(target, shown);
			servedDiagnostics.set(servedKey(configuration.id, target), shown);
			served.set(target, true);
		}
		return served;
	}

	/** The open documents `configuration` owns, as the overlays a check session reads in place of their files. */
	function openOverlays(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration):Array<SourceOverlay> {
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
	function servedQuery(document:LspDocument, kind:EditorQueryKind, offset:Int, end:Int, token:CancellationToken,
			?text:String):Null<EditorAnswer> {
		lastQueryServed = false;
		var configuration = project.configurationFor(document.path, activeConfigurationId);
		return configuration == null ? null : servedIn(configuration, {
			kind: kind,
			file: document.path,
			position: offset,
			end: end,
			overlays: openOverlays(configuration),
			text: text
		}, token);
	}

	/**
	 * `query` answered in the session of `configuration`'s check (`CheckSessions.query`), its overlays the configuration's open
	 * documents: null when none answers it, and the caller answers it here. A refusal (a rename of a program that does not type, a
	 * hierarchy item that is gone) fails the request with its reason. A served query leaves the editor's own compilers as they
	 * were: its configuration is not activated (`activateConfiguration`), nothing is analysed.
	 */
	function servedIn(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration, query:EditorQuery,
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
	function servedProgramQuery(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration,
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
	function currentConfiguration():Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration> {
		var id = activeConfigurationId,
			active = id == null ? null : project.configurationById(id);
		return active != null ? active : project.configurations.length > 0 ? project.configurations[0] : null;
	}

	/**
	 * `document`'s diagnostics as the session of its configuration's check analyses it (`CheckSessions.analyze`, as the background
	 * diagnostics are), with the configuration's open documents as overlays: null when none serves it, and the caller analyses it
	 * here.
	 */
	function servedPull(document:LspDocument, token:CancellationToken):Null<Array<Diagnostic>> {
		lastQueryServed = false;
		var configuration = project.configurationFor(document.path, activeConfigurationId);
		if (configuration == null)
			return null;
		var answer = checkSessions.analyze(configuration, [document.path], openOverlays(configuration), token);
		token.check();
		var found = answer == null ? null : answer.get(document.path);
		if (found == null)
			return null;
		lastQueryServed = true;
		return CheckSessions.diagnostics(document.snapshot, found);
	}

	/** A location an answer of a check session names, as the editor's location. */
	function servedLocationJson(range:ServedRange):Dynamic
		return {uri: documents.uri(range.path), range: servedRangeJson(range)};

	static function servedRangeJson(range:ServedRange):Dynamic
		return {
			start: {line: range.startLine, character: range.startCharacter},
			end: {line: range.endLine, character: range.endCharacter}
		};

	static inline function servedKey(configuration:Null<String>, module:String):String
		return (configuration ?? "") + "\n" + module;

	/** Each module's state from `analysed`, and the active compiler's for the modules analysis added (the standard library's). */
	function analysedStates(?analysed:Map<String, compiler.modules.ModuleState>):Array<compiler.modules.ModuleState> {
		if (analysed == null)
			return [for (state in service.compiler.modules) state];
		var states = [for (state in analysed) state];
		for (name => state in service.compiler.modules)
			if (!analysed.exists(name))
				states.push(state);
		return states;
	}

	function diagnosticNotifications(generation:Int, ?analysed:Map<String, compiler.modules.ModuleState>,
			?analysedDiagnostics:Map<String, Array<Diagnostic>>):Array<String> {
		var pending:Array<{uri:String, path:String, fingerprint:String, message:String}> = [],
			candidates:Array<compiler.modules.ModuleState> = [];
		for (state in analysedStates(analysed)) {
			if (generation != analysisGeneration)
				return [];
			if (!state.isSourceFile())
				continue;
			var snapshotted = analysedDiagnostics == null ? null : analysedDiagnostics.get(state.name),
				hasDiagnostics = snapshotted != null ? snapshotted.length > 0 : state.diagnostics.length > 0;
			if (!hasDiagnostics && !publishedNonEmptyPaths.exists(state.source.path)) {
				var diskPath = project.diskPath(state.source.path);
				if (documents.forPath(diskPath) == null)
					continue;
			}
			candidates.push(state);
		}
		candidates.sort((left, right) -> Reflect.compare(left.source.path, right.source.path));
		for (state in candidates) {
			if (generation != analysisGeneration)
				return [];
			var diskPath = project.diskPath(state.source.path),
				uri = documents.uri(diskPath),
				open = documents.forPath(diskPath),
				// An open document also shows what its package requires documented; checking every module of a large
				// package on each analysis would cost more than the editor can spend.
				snapshotted = analysedDiagnostics == null ? null : analysedDiagnostics.get(state.name),
				diagnostics = snapshotted != null ? snapshotted
					: (open == null ? state.diagnostics : service.moduleDiagnostics(state)),
				fingerprint = diagnosticFingerprint(diagnostics),
				published = publishedDiagnostics.get(uri);
			if (published == fingerprint)
				continue;
			// A client needs diagnostics for open documents and workspace files. Clean unopened modules
			// that have no previous publication need no empty notification.
			if (open == null && (diagnostics.length == 0 || !project.hasDiskSource(diskPath)))
				continue;
			var params:Dynamic = {
				uri: uri,
				diagnostics: [for (diagnostic in diagnostics) diagnosticJson(diagnostic)]
			};
			if (open != null)
				Reflect.setField(params, "version", open.version);
			pending.push({
				uri: uri,
				path: state.source.path,
				fingerprint: fingerprint,
				message: notification("textDocument/publishDiagnostics", params)
			});
		}
		if (generation != analysisGeneration)
			return [];
		for (publication in pending) {
			publishedDiagnostics.set(publication.uri, publication.fingerprint);
			if (publication.fingerprint.length > 0)
				publishedNonEmptyPaths.set(publication.path, true);
			else
				publishedNonEmptyPaths.remove(publication.path);
		}
		return [for (publication in pending) publication.message];
	}

	static function diagnosticFingerprint(diagnostics:Array<Diagnostic>):String
		return [
			for (diagnostic in diagnostics)
				diagnostic.code
				+ ":"
				+ diagnostic.span.start
				+ ":"
				+ diagnostic.span.end
				+ ":"
				+ diagnostic.message
		].join("\n");

	function documentDiagnostic(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			previous:Dynamic = Reflect.field(required(request, "params"), "previousResultId");
		if (previous != null && !(previous is String))
			throw new LspRequestError(-32602, 'Field "previousResultId" must be a string');
		var served = servedPull(document, token);
		if (served != null)
			return diagnosticReport(document.uri, document.version, diagnosticContext(document.path), served,
				cast previous);
		ensureAnalyzed(document, token);
		token.check();
		var path = compilerPath(document),
			state = service.compiler.modules.get(ModulePath.fromFile(path));
		if (state == null || state.source.text != document.source)
			throw new LspRequestError(-32801, "Diagnostic snapshot does not match the current document version");
		// What the background pass publishes for an open document, as a session's pull answers it too.
		return diagnosticReport(document.uri, document.version, diagnosticContext(document.path),
			service.moduleDiagnostics(state), cast previous);
	}

	function workspaceDiagnostic(request:Dynamic, token:CancellationToken):Dynamic {
		var params = required(request, "params"),
			rawPrevious:Dynamic = Reflect.field(params, "previousResultIds"),
			previous:Map<String, String> = [];
		if (rawPrevious != null) {
			if (!(rawPrevious is Array))
				throw new LspRequestError(-32602, 'Field "previousResultIds" must be an array');
			for (item in cast(rawPrevious, Array<Dynamic>))
				previous.set(requiredString(item, "uri"), requiredString(item, "value"));
		}
		// The modules of a configuration whose check session runs are analysed there, as the background diagnostics are.
		var analysed = analyzeTargetsByConfiguration(service.knownModules(), token, false, false),
			states = analysedStates(analysed.states);
		lastQueryServed = analysed.served > 0 && analysed.analysedHere == 0;
		states.sort((left, right) -> Reflect.compare(project.diskPath(left.source.path),
			project.diskPath(right.source.path)));
		var items:Array<Dynamic> = [];
		for (state in states) {
			token.check();
			if (!state.isSourceFile())
				continue;
			var diskPath = project.diskPath(state.source.path),
				uri = documents.uri(diskPath),
				open = documents.forPath(diskPath),
				version:Null<Int> = open == null ? null : open.version,
				diagnostics = analysed.diagnostics.get(state.name) ?? state.diagnostics,
				report:Dynamic = diagnosticReport(uri, version, diagnosticContext(diskPath), diagnostics,
					previous.get(uri));
			Reflect.setField(report, "uri", uri);
			Reflect.setField(report, "version", version);
			items.push(report);
		}
		return {items: items};
	}

	function diagnosticReport(uri:String, version:Null<Int>, context:String, diagnostics:Array<Diagnostic>,
			previous:Null<String>):Dynamic {
		var fingerprint = diagnosticFingerprint(diagnostics), resultId:String;
		pullDiagnosticMutex.acquire();
		var snapshot = pullDiagnosticSnapshots.get(uri);
		if (snapshot != null && snapshot.context == context && snapshot.version == version
			&& snapshot.fingerprint == fingerprint)
			resultId = snapshot.resultId;
		else {
			resultId = context + ":" + (version == null ? "disk" : Std.string(version)) + ":"
				+ pullDiagnosticSequence++;
			pullDiagnosticSnapshots.set(uri, {
				context: context,
				version: version,
				fingerprint: fingerprint,
				resultId: resultId
			});
		}
		pullDiagnosticMutex.release();
		return previous == resultId ? {
			kind: "unchanged", resultId: resultId
		} : {
			kind: "full",
			resultId: resultId,
			items: [for (diagnostic in diagnostics) diagnosticJson(diagnostic)]
		};
	}

	function documentSymbols(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			served = servedQuery(document, DocumentSymbols, 0, 0, token);
		if (served != null)
			return [for (symbol in served.symbols ?? [])
				{
					name: symbol.name,
					kind: symbolKind(symbol.kind),
					detail: symbol.detail,
					range: servedRangeJson(symbol.range),
					selectionRange: servedRangeJson(symbol.range)
				}];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (symbol in service.documentSymbols(compilerPath(document)))
			{
				name: symbol.name,
				kind: symbolKind(symbol.kind),
				detail: symbol.detail,
				range: document.range(symbol.span.start, symbol.span.end),
				selectionRange: document.range(symbol.span.start, symbol.span.end)
			}];
	}

	function workspaceSymbols(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		lastQueryServed = false;
		var query = requiredString(required(request, "params"), "query"),
			configuration = currentConfiguration(),
			served = configuration == null ? null : servedProgramQuery(configuration, WorkspaceSymbols, token, query);
		// A served symbol has its location whole, so it is not resolved again.
		if (served != null)
			return [for (symbol in served.workspaceSymbols ?? [])
				{
					name: symbol.name,
					kind: symbolKind(symbol.kind),
					containerName: symbol.container,
					tags: symbol.deprecated ? [1] : null,
					location: servedLocationJson(symbol.range)
				}];
		return [for (symbol in service.workspaceSymbols(query, token))
			{
				name: symbol.name,
				kind: symbolKind(symbol.kind),
				containerName: symbol.container,
				tags: symbol.deprecated ? [1] : null,
				location: {uri: documents.uri(project.diskPath(symbol.path))},
				data: {identity: symbol.identity, revision: symbol.revision}
			}];
	}

	function resolveWorkspaceSymbol(request:Dynamic, token:CancellationToken):Dynamic {
		var item:Dynamic = required(request, "params"),
			data = required(item, "data"),
			identity = requiredString(data, "identity"),
			revision = requiredInt(data, "revision");
		token.check();
		var symbol = service.resolveWorkspaceSymbol(identity, revision);
		if (symbol == null)
			throw new LspRequestError(-32801, "Workspace symbol no longer matches its source revision");
		Reflect.setField(item, "location", {
			uri: documents.uri(project.diskPath(symbol.path)),
			range: sourceRange(symbol.span.file, symbol.span.start, symbol.span.end)
		});
		if (symbol.deprecated)
			Reflect.setField(item, "tags", [1]);
		return item;
	}

	function completion(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			start = identifierStart(document.source, offset),
			served = servedQuery(document, Completion, offset, offset, token);
		// A served item comes with the import it adds, so it is not resolved again: its revision is the session's.
		if (served != null)
			return {isIncomplete: served.incomplete == true,
				items: [for (item in served.items ?? []) {
					var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
						item.sortText,
						item.insertText);
					if (item.edits.length > 0)
						Reflect.setField(result, "additionalTextEdits", [for (edit in item.edits)
							{
								range: servedRangeJson(edit.range), newText: edit.text
							}]);
					result;
				}]};
		ensureAnalyzed(document, token);
		var completion = service.completeResult(compilerPath(document), offset, token, deferDiagnostics);
		return {isIncomplete: completion.isIncomplete,
			items: [for (item in completion.items) {
				var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
					item.sortText,
					item.insertText);
				if (item.identity != null) Reflect.setField(result, "data", {
					uri: document.uri,
					identity: item.identity,
					revision: item.revision,
					importPath: item.importPath
				});
				result;
			}]};
	}

	/** A completion item that replaces the identifier from `start` to `offset` of `document`. */
	function completionItemJson(document:LspDocument, start:Int, offset:Int, label:String, kind:String, detail:String,
			sortText:Null<String>, insertText:Null<String>):Dynamic {
		var insertion = insertText == null ? label : insertText,
			snippet = completionSnippets && StringTools.endsWith(insertion, "(");
		return {
			label: label,
			kind: completionKind(kind),
			detail: detail,
			sortText: sortText,
			insertTextFormat: snippet ? 2 : 1,
			textEdit: {
				range: document.range(start, offset),
				newText: snippet ? insertion + "${1})" : insertion
			}
		};
	}

	function resolveCompletion(request:Dynamic, token:CancellationToken):Dynamic {
		var item:Dynamic = required(request, "params"),
			data:Dynamic = Reflect.field(item, "data");
		if (data == null)
			return item;
		var uri = requiredString(data, "uri"),
			document = documents.get(uri),
			identity = requiredString(data, "identity"),
			revision = requiredInt(data, "revision"),
			importPath:Dynamic = Reflect.field(data, "importPath");
		if (importPath != null && !(importPath is String))
			throw new LspRequestError(-32602, "Invalid completion import path");
		token.check();
		var resolved = service.resolveCompletion(compilerPath(document), identity, revision, cast importPath);
		if (resolved == null)
			throw new LspRequestError(-32801, "Completion item no longer matches the current document version");
		Reflect.setField(item, "detail", resolved.detail);
		Reflect.setField(item, "documentation", {kind: "markdown", value: resolved.documentation});
		Reflect.setField(item, "additionalTextEdits", [for (edit in resolved.edits)
			{
				range: document.range(edit.span.start, edit.span.end), newText: edit.replacement
			}]);
		return item;
	}

	function documentHighlights(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, DocumentHighlights, offset, offset, token);
		if (served != null)
			return [for (highlight in served.highlights ?? [])
				{
					range: servedRangeJson(highlight.range), kind: highlight.write ? 3 : 2
				}];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (highlight in service.documentHighlights(compilerPath(document), offset, token))
			{
				range: document.range(highlight.span.start, highlight.span.end), kind: highlight.write ? 3 : 2
			}];
	}

	function semanticTokens(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		var data = encodedSemanticTokens(document, token),
			resultId = rememberSemanticTokens(document.uri, data);
		return {data: data, resultId: resultId};
	}

	function semanticTokenDelta(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			previousId = requiredString(required(request, "params"), "previousResultId"),
			previous = semanticTokenSnapshot(previousId),
			data = encodedSemanticTokens(document, token),
			resultId = rememberSemanticTokens(document.uri, data);
		if (previous == null || previous.uri != document.uri || previous.context != semanticTokenContext(document))
			return {data: data, resultId: resultId};
		var oldTokens = Std.int(previous.data.length / 5), newTokens = Std.int(data.length / 5), prefix = 0;
		while (prefix < oldTokens && prefix < newTokens && sameSemanticToken(previous.data, data, prefix, prefix)) {
			token.check();
			prefix++;
		}
		var suffix = 0;
		while (suffix < oldTokens - prefix
			&& suffix < newTokens - prefix
			&& sameSemanticToken(previous.data, data, oldTokens - suffix - 1, newTokens - suffix - 1)) {
			token.check();
			suffix++;
		}
		if (prefix == oldTokens && prefix == newTokens)
			return {edits: [], resultId: resultId};
		// Include the first unchanged suffix token because its delta is relative to the replaced predecessor.
		var rebase = suffix > 0 ? 1 : 0,
			oldEnd = oldTokens - suffix + rebase,
			newEnd = newTokens - suffix + rebase,
			start = prefix * 5,
			deleteCount = (oldEnd - prefix) * 5,
			replacement = data.slice(start, newEnd * 5);
		if (replacement.length + 3 >= data.length)
			return {data: data, resultId: resultId};
		return {edits: [{start: start, deleteCount: deleteCount, data: replacement}], resultId: resultId};
	}

	function encodedSemanticTokens(document:LspDocument, token:CancellationToken):Array<Int> {
		var served = servedQuery(document, SemanticTokens, 0, 0, token);
		if (served != null)
			return encodeSemanticTokens(document, served.tokens ?? [], token);
		ensureAnalyzed(document, token);
		requireNavigationSyntax(document);
		return encodeSemanticTokens(document, [for (semantic in service.semanticTokens(compilerPath(document), token))
			{
				start: semantic.span.start,
				end: semantic.span.end,
				type: semantic.type,
				modifiers: semantic.modifiers
			}], token);
	}

	/** `tokens`, offsets into `document`'s text in order, in LSP's relative encoding. */
	static function encodeSemanticTokens(document:LspDocument, tokens:Array<ServedToken>,
			token:CancellationToken):Array<Int> {
		var data:Array<Int> = [], previousLine = 0, previousCharacter = 0;
		for (semantic in tokens) {
			token.check();
			var start:Dynamic = document.position(semantic.start),
				end:Dynamic = document.position(semantic.end);
			appendSemanticToken(data, start.line, start.character, Std.int(end.character - start.character),
				semantic.type, semantic.modifiers, previousLine,
				previousCharacter);
			previousLine = start.line;
			previousCharacter = start.character;
		}
		return data;
	}

	function codeActions(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			params = required(request, "params"),
			range = required(params, "range"),
			start = positionOffset(document, required(range, "start")),
			end = positionOffset(document, required(range, "end"));
		token.check();
		var served = servedQuery(document, CodeActions, start, end, token);
		if (served != null)
			return [for (action in served.actions ?? [])
				codeActionJson(action.title, action.preferred,
				CheckSessions.diagnostics(document.snapshot, [action.diagnostic])[0], [for (edit in action.edits)
				{
					path: edit.range.path,
					range: servedRangeJson(edit.range),
					newText: edit.text
				}])];
		return [for (action in service.codeActions(compilerPath(document), start, end))
			codeActionJson(action.title, action.preferred, action.diagnostic,
			[for (edit in action.edits) codeActionEdit(edit)])];
	}

	/**
	 * An edit of the editor's own code action or rename, in the text of its file the editor holds: the open document's, else the
	 * disk's.
	 */
	function codeActionEdit(edit:TextEdit):ActionEdit {
		var diskPath = project.diskPath(edit.path),
			open = documents.forPath(diskPath),
			target = open != null ? open.snapshot : closedSourceForPath(edit.path, diskPath);
		return {path: diskPath, range: sourceRange(target, edit.span.start, edit.span.end), newText: edit.replacement};
	}

	/** A quick fix of `diagnostic` whose edits (`path` on disk, `range` as LSP's) are versioned for the documents open. */
	function codeActionJson(title:String, preferred:Bool, diagnostic:Diagnostic, edits:Array<ActionEdit>):Dynamic
		return {
			title: title,
			kind: "quickfix",
			diagnostics: [diagnosticJson(diagnostic)],
			isPreferred: preferred,
			edit: workspaceEditJson(edits)
		};

	/** The workspace edit of `edits` (a code action's or a rename's), by file, versioned for the documents open. */
	function workspaceEditJson(edits:Array<ActionEdit>):Dynamic {
		var changes:Map<String, Array<Dynamic>> = [],
			openTargets:Map<String, LspDocument> = [],
			order:Array<String> = [];
		for (edit in edits) {
			var uri = documents.uri(edit.path), open = documents.forPath(edit.path), existing = changes.get(uri);
			if (existing == null) {
				changes.set(uri, existing = []);
				order.push(uri);
			}
			if (open != null)
				openTargets.set(uri, open);
			existing.push({range: edit.range, newText: edit.newText});
		}
		return {documentChanges: [for (uri in order)
			{
				textDocument: {
					uri: uri,
					version: versionOf(openTargets.get(uri))
				},
				edits: changes.get(uri)
			}]};
	}

	function inlayHints(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			range = required(required(request, "params"), "range"),
			start = positionOffset(document, required(range, "start")),
			end = positionOffset(document, required(range, "end")),
			served = servedQuery(document, InlayHints, start, end, token);
		if (served != null)
			return [for (hint in served.hints ?? [])
				inlayHintJson(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (hint in service.inlayHints(compilerPath(document), start, end, token))
			inlayHintJson(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)];
	}

	static function inlayHintJson(document:LspDocument, position:Int, label:String, kind:String, paddingLeft:Bool,
			paddingRight:Bool):Dynamic
		return {
			position: document.position(position),
			label: label,
			kind: kind == "type" ? 1 : 2,
			paddingLeft: paddingLeft,
			paddingRight: paddingRight
		};

	function prepareCallHierarchy(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, PrepareCallHierarchy, offset, offset, token),
			item = served == null ? null : served.item;
		if (served != null)
			return item == null ? null : [servedHierarchyItemJson(item, document.path)];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var item = service.prepareCallHierarchy(compilerPath(document), offset);
		return item == null || placeholderPath(item.path) ? null : [callHierarchyItem(item)];
	}

	function callHierarchyCalls(request:Dynamic, token:CancellationToken, incoming:Bool):Array<Dynamic> {
		var item:Dynamic = required(required(request, "params"), "item"),
			data = required(item, "data"),
			identity = requiredString(data, "identity");
		lastQueryServed = false;
		if (Reflect.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(data, incoming ? IncomingCalls : OutgoingCalls, identity, token,
				"Call hierarchy item no longer matches its source revision"),
				origin = requiredString(data, "servedFor");
			return [for (call in served.calls ?? [])
				incoming ? {
					from: servedHierarchyItemJson(call.item, origin),
					fromRanges: [for (range in call.ranges) servedRangeJson(range)]
				} : {
					to: servedHierarchyItemJson(call.item, origin),
					fromRanges: [for (range in call.ranges) servedRangeJson(range)]
				}];
		}
		var revision = requiredInt(data, "revision");
		if (!service.isCallHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Call hierarchy item no longer matches its source revision");
		var relations = incoming ? service.incomingCalls(identity, revision, token) : service.outgoingCalls(identity,
			revision, token);
		relations = [for (relation in relations) if (!placeholderPath(relation.item.path)) relation];
		return incoming ? [for (relation in relations)
			{
				from: callHierarchyItem(relation.item),
				fromRanges: [for (range in relation.ranges) sourceRange(range.file, range.start, range.end)]
			}] : [for (relation in relations)
			{
				to: callHierarchyItem(relation.item),
				fromRanges: [for (range in relation.ranges) sourceRange(range.file, range.start, range.end)]
			}];
	}

	function callHierarchyItem(item:compiler.service.LanguageService.CallHierarchyItem):Dynamic {
		var range = sourceRange(item.span.file, item.span.start, item.span.end);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: documents.uri(project.diskPath(item.path)),
			range: range,
			selectionRange: range,
			data: {
				identity: item.identity,
				revision: item.revision
			}
		};
	}

	function prepareTypeHierarchy(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, PrepareTypeHierarchy, offset, offset, token),
			item = served == null ? null : served.item;
		if (served != null)
			return item == null ? null : [servedHierarchyItemJson(item, document.path)];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var item = service.prepareTypeHierarchy(compilerPath(document), offset);
		return item == null || placeholderPath(item.path) ? null : [typeHierarchyItem(item)];
	}

	function typeHierarchyTypes(request:Dynamic, token:CancellationToken, supertypes:Bool):Array<Dynamic> {
		var item:Dynamic = required(required(request, "params"), "item"),
			data = required(item, "data"),
			identity = requiredString(data, "identity");
		lastQueryServed = false;
		if (Reflect.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(data, supertypes ? Supertypes : Subtypes, identity, token,
				"Type hierarchy item no longer matches its source revision"),
				origin = requiredString(data, "servedFor");
			return [for (related in served.types ?? []) servedHierarchyItemJson(related, origin)];
		}
		var revision = requiredInt(data, "revision");
		if (!service.isTypeHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Type hierarchy item no longer matches its source revision");
		var related = supertypes ? service.typeSupertypes(identity, revision, token) : service.typeSubtypes(identity,
			revision, token);
		return [for (entry in related) if (!placeholderPath(entry.path)) typeHierarchyItem(entry)];
	}

	/**
	 * A hierarchy item a check session answered, whose queries go to the session of the configuration of `origin`, the document it
	 * was prepared in (`servedFor`): its identity holds there across edits, where its revision would not.
	 */
	function servedHierarchyItemJson(item:ServedHierarchyItem, origin:String):Dynamic {
		var range = servedRangeJson(item.range);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: documents.uri(item.range.path),
			range: range,
			selectionRange: range,
			data: {identity: item.identity, servedFor: origin}
		};
	}

	/**
	 * `kind` of the hierarchy item a check session answered (`data`), in the session of the configuration of the document it was
	 * prepared in. The editor's own compilers know neither the session's items nor its revisions: when no session answers now, the
	 * item is reported as changed (`stale`), and the editor prepares it again, from them.
	 */
	function servedHierarchyQuery(data:Dynamic, kind:EditorQueryKind, identity:String, token:CancellationToken,
			stale:String):EditorAnswer {
		var configuration = project.configurationFor(requiredString(data, "servedFor"), activeConfigurationId),
			served = configuration == null ? null : servedProgramQuery(configuration, kind, token, null, identity);
		if (served == null)
			throw new LspRequestError(-32801, stale);
		return served;
	}

	function typeHierarchyItem(item:compiler.service.LanguageService.TypeHierarchyItem):Dynamic {
		var range = sourceRange(item.span.file, item.span.start, item.span.end);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: documents.uri(project.diskPath(item.path)),
			range: range,
			selectionRange: range,
			data: {
				identity: item.identity,
				revision: item.revision
			}
		};
	}

	function foldingRanges(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var result:Array<Dynamic> = [];
		for (fold in service.foldingRanges(compilerPath(document))) {
			token.check();
			var start:Dynamic = document.position(fold.span.start),
				end:Dynamic = document.position(fold.span.end);
			if (start.line < end.line)
				result.push({
					startLine: start.line,
					startCharacter: start.character,
					endLine: end.line,
					endCharacter: end.character,
					kind: fold.kind
				});
		}
		return result;
	}

	function formatting(request:Dynamic, token:CancellationToken, ranged:Bool):Array<Dynamic> {
		token.check();
		// The editor's tabSize and insertSpaces are ignored: the project's haxeon.json decides (ProjectFormat), so a file formats the
		// same from every editor and from `haxeon fmt`. Read fresh per request, so an edit to the setting takes effect at once.
		var document = document(request), params = required(request, "params"), start = 0, end = document.source.length;
		if (ranged) {
			var range = required(params, "range"),
				startPosition = required(range, "start"),
				endPosition = required(range, "end");
			start = document.offset(requiredInt(startPosition, "line"), requiredInt(startPosition, "character"));
			end = document.offset(requiredInt(endPosition, "line"), requiredInt(endPosition, "character"));
		}
		var path = compilerPath(document),
			edits = service.format(path, start, end, new compiler.formatter.ProjectFormat().forFile(path));
		return [for (edit in edits)
			{
				range: document.range(edit.span.start, edit.span.end), newText: edit.replacement
			}];
	}

	function selectionRanges(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			positions:Array<Dynamic> = cast required(required(request, "params"), "positions"),
			offsets = [];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		for (position in positions) {
			token.check();
			offsets.push(positionOffset(document, position));
		}
		return [
			for (spans in service.selectionRanges(compilerPath(document), offsets))
				selectionRange(document, spans)
		];
	}

	static function selectionRange(document:LspDocument, spans:Array<compiler.core.Source.SourceSpan>):Dynamic {
		var parent:Dynamic = null, index = spans.length - 1;
		while (index >= 0) {
			var item:Dynamic = {range: document.range(spans[index].start, spans[index].end)};
			if (parent != null)
				Reflect.setField(item, "parent", parent);
			parent = item;
			index--;
		}
		return parent;
	}

	function documentLinks(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (link in service.documentLinks(compilerPath(document), token))
			{
				range: document.range(link.span.start, link.span.end),
				target: documents.uri(project.diskPath(link.targetPath)),
				tooltip: link.tooltip
			}];
	}

	function hover(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, Hover, offset, offset, token);
		if (served != null)
			return hoverJson(served.hover, served.documentation);
		ensureAnalyzed(document, token);
		var path = compilerPath(document),
			value = service.hover(path, offset),
			documentation = service.hoverDocumentation(path, offset);
		if (value == null)
			value = service.importHover(path, offset);
		return hoverJson(value, documentation == null ? null : documentation.markdown);
	}

	/** A hover of `value` (code) and its `documentation` (Markdown, empty or null for none); null without a value. */
	static function hoverJson(value:Null<String>, documentation:Null<String>):Dynamic
		return value == null ? null : documentation == null || documentation.length == 0 ? {
			contents: {kind: "plaintext", value: value}
		} : {
			contents: {kind: "markdown", value: "```haxe\n" + value + "\n```\n\n" + documentation}
		};

	function signatureHelp(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, SignatureHelp, offset, offset, token);
		if (served != null)
			return signatureHelpJson(served.signature);
		ensureAnalyzed(document, token);
		var value = service.signatureHelp(compilerPath(document), offset);
		return signatureHelpJson(value == null ? null : {
			label: value.label,
			parameters: value.parameters,
			activeParameter: value.activeParameter,
			documentation: value.documentation,
			parameterDocumentation: value.parameterDocumentation
		});
	}

	static function signatureHelpJson(value:Null<ServedSignature>):Dynamic {
		return value == null ? null : {
			signatures: [{
				label: value.label,
				documentation: value.documentation == null ? null : {
					kind: "markdown",
					value: value.documentation
				},
				parameters: [for (index in 0...value.parameters.length)
					{
						label: value.parameters[index],
						documentation: value.parameterDocumentation == null
							|| value.parameterDocumentation[index] == null ? null : {
								kind: "markdown",
								value: value.parameterDocumentation[index]
							}
					}]
			}],
			activeSignature: 0,
			activeParameter: value.activeParameter
		};
	}

	function definition(request:Dynamic, token:CancellationToken):Dynamic {
		lastForegroundAnalysisMs = 0;
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, Definition, offset, offset, token);
		if (served != null) {
			var range = served.definition;
			return range == null ? null : servedLocationJson(range);
		}
		var path = compilerPath(document);
		if (!service.isCurrent(path)) {
			var fastImport = service.importDefinition(path, offset);
			if (fastImport != null && fastImport.stale != true && !placeholderPath(fastImport.path))
				return locationJson(fastImport.path, fastImport.span.start, fastImport.span.end, fastImport.span.file);
		}
		ensureAnalyzed(document, token);
		var location = service.definition(path, offset);
		if (location == null || location.stale == true)
			location = service.importDefinition(path, offset);
		if (location == null) {
			requireNavigationSyntax(document);
			if (!service.isCurrent(path) && foregroundAnalysisFailure != null)
				throw new LspRequestError(-32801,
					"Definition could not be resolved because analysis failed: " + foregroundAnalysisFailure);
			return null;
		}
		return location.stale == true || placeholderPath(location.path) ? null : locationJson(location.path,
			location.span.start, location.span.end, location.span.file);
	}

	function typeDefinition(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, TypeDefinition, offset, offset, token);
		if (served != null) {
			var range = served.definition;
			return range == null ? null : servedLocationJson(range);
		}
		ensureAnalyzed(document, token);
		requireNavigationSyntax(document);
		var location = service.typeDefinition(compilerPath(document), offset, token);
		if (location == null && !service.isCurrent(compilerPath(document)) && foregroundAnalysisFailure != null)
			throw new LspRequestError(-32801,
				"Type information is unavailable because analysis failed: " + foregroundAnalysisFailure);
		return location == null || location.stale == true
			|| StringTools.startsWith(location.path,
			compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX) ? null : locationJson(location.path,
			location.span.start, location.span.end,
			location.span.file);
	}

	function implementations(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, Implementations, offset, offset, token);
		if (served != null)
			return [for (range in served.locations ?? []) servedLocationJson(range)];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [
			for (location in service.implementations(compilerPath(document), offset, token))
				if (!placeholderPath(location.path))
				locationJson(location.path, location.span.start, location.span.end, location.span.file)
		];
	}

	function references(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, References, offset, offset, token);
		if (served != null)
			return [for (range in served.locations ?? []) servedLocationJson(range)];
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var locations = service.references(compilerPath(document), offset, token);
		return [
			for (location in locations)
				if (!placeholderPath(location.path))
				locationJson(location.path, location.span.start, location.span.end, location.span.file)
		];
	}

	function ensureAnalyzed(document:LspDocument, token:CancellationToken):Void {
		foregroundAnalysisFailure = null;
		lastForegroundAnalysisMs = 0;
		var path = compilerPath(document),
			module = ModulePath.fromFile(path);
		if (service.isCurrent(path))
			return;
		switch service.cachedAnalysisOutcome(module) {
			case Succeeded:
				return;
			case Failed(message):
				foregroundAnalysisFailure = message;
				return;
			case null:
		}
		var started = Sys.time();
		if (deferDiagnostics)
			token.check();
		try
			service.analyze(module, token)
		catch (cancelled:CancellationError)
			throw cancelled
		catch (error:CompileError) {
			foregroundAnalysisFailure = error.diagnostic.format();
		} catch (error:Dynamic) {
			foregroundAnalysisFailure = Std.string(error);
		}
		lastForegroundAnalysisMs = (Sys.time() - started) * 1000.0;
	}

	public function indexWorkspaceSymbolsChunk(limit:Int):Bool
		return service.indexWorkspaceSymbolsChunk(limit);

	public function workspaceSymbolsIndexNeedsWork():Bool
		return service.workspaceSymbolsIndexNeedsWork();

	function cancellable(id:Dynamic, query:CancellationToken->Dynamic):Array<String> {
		var token = new CancellationToken(), key = requestKey(id);
		requestMutex.acquire();
		activeRequests.set(key, token);
		requestMutex.release();
		try {
			var result = query(token);
			removeRequest(key);
			return [response(id, result)];
		} catch (failure:haxe.Exception) {
			removeRequest(key);
			throw failure;
		}
	}

	function cancel(request:Dynamic):Void {
		var id = Reflect.field(required(request, "params"), "id");
		if (id == null)
			return;
		requestMutex.acquire();
		var token = activeRequests.get(requestKey(id));
		if (token != null)
			token.cancel();
		requestMutex.release();
	}

	function removeRequest(key:String):Void {
		requestMutex.acquire();
		activeRequests.remove(key);
		requestMutex.release();
	}

	function clearDiagnosticToken(token:CancellationToken):Void {
		diagnosticMutex.acquire();
		if (diagnosticToken == token) {
			diagnosticToken = null;
			activeBackgroundPath = null;
			joinYieldToken = null;
		}
		diagnosticMutex.release();
	}

	static function requestKey(id:Dynamic):String
		return Json.stringify(id);

	function prepareRename(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			served = servedQuery(document, PrepareRename, offset, offset, token);
		if (served != null) {
			var target = served.target;
			return target == null ? null : {range: servedRangeJson(target), placeholder: served.placeholder ?? ""};
		}
		ensureAnalyzed(document, token);
		requireCurrent(document);
		requireResolved(document);
		var target = service.renameTarget(compilerPath(document), offset);
		return target == null ? null : {
			range: document.range(target.span.start, target.span.end),
			placeholder: target.name
		};
	}

	function rename(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request),
			offset = positionOffset(document, position(request)),
			newName = requiredString(required(request, "params"), "newName"),
			served = servedQuery(document, Rename, offset, offset, token, newName);
		if (served != null)
			return workspaceEditJson([for (edit in served.edits ?? [])
				{
					path: edit.range.path,
					range: servedRangeJson(edit.range),
					newText: edit.text
				}]);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		requireResolved(document);
		var edits:Array<ActionEdit> = [];
		for (edit in service.rename(compilerPath(document), offset, newName, token)) {
			if (edit.stale == true)
				throw new LspRequestError(-32801, "Rename result is based on stale source");
			edits.push(codeActionEdit(edit));
		}
		return workspaceEditJson(edits);
	}

	/** Whether `path` is a placeholder module's (`ModuleReachability.placeholder`), which no client can open. */
	static function placeholderPath(path:String):Bool
		return StringTools.startsWith(path, compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX);

	function locationJson(path:String, start:Int, end:Int, ?source:SourceFile):Dynamic {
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
		var state = service.compiler.moduleForPath(path);
		if (state == null && diskPath != path)
			state = service.compiler.moduleForPath(diskPath);
		if (state == null)
			throw new InternalError('Unknown source path: $path');
		return state.source;
	}

	static function sourceRange(source:SourceFile, start:Int, end:Int):Dynamic
		return {start: source.lspPosition(start), end: source.lspPosition(end)};

	function document(request:Dynamic):LspDocument
		return documents.get(documentUri(request));

	function requireNavigationSyntax(document:LspDocument):Void {
		var path = compilerPath(document);
		if (!service.isCurrent(path) && !service.hasCurrentSyntax(path))
			requireCurrent(document);
	}

	function requireCurrent(document:LspDocument):Void {
		if (!service.isCurrent(compilerPath(document)))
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
			current = service.compiler.modules.get(currentName);
		if (current != null)
			for (diagnostic in current.diagnostics)
				if (diagnostic.unresolvedName != null)
					throw new LspRequestError(-32801,
						"Rename needs every name of this file resolved: " + diagnostic.format());
		var others = [
			for (name => state in service.compiler.modules)
				if (name != currentName && state.isSourceFile()) name
		];
		others.sort(Reflect.compare);
		for (name in others) {
			var state = service.compiler.modules.get(name);
			if (state != null)
				for (diagnostic in state.diagnostics)
					if (diagnostic.unresolvedName != null)
						throw new LspRequestError(-32801,
							"Rename needs every name in the workspace resolved: " + diagnostic.format());
		}
	}

	function revalidateActiveConfiguration():Void {
		var configuration:Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration> = null,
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
		else {
			activeConfigurationId = null;
			service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
		}
	}

	function compilerPath(document:LspDocument):String
		return activateConfiguration(document.path);

	function activateConfiguration(path:String):String {
		configurationSource = path;
		var configuration = project.configurationFor(path, activeConfigurationId);
		if (configuration != null)
			configure(configuration);
		else {
			activeConfigurationId = null;
			service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
		}
		return project.compilerPath(path);
	}

	static final EMPTY_DIAGNOSTICS:Array<Diagnostic> = [];

	function pruneUnusedConfigurations():Void {
		var keep:Map<String, Bool> = [];
		for (openPath in openDocumentPaths.keys()) {
			var cfg = project.configurationFor(openPath, activeConfigurationId);
			if (cfg != null)
				keep.set(cfg.scopeId + "\n" + cfg.ffiIdentity, true);
			else
				keep.set("default\n", true);
		}
		service.pruneInactiveConfigurations(key -> keep.exists(key));
	}

	function configure(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration):Void {
		activeConfigurationId = configuration.id;
		var scope = project.sourceScopeOf(configuration);
		for (openPath in openDocumentPaths.keys())
			if (project.configurationFor(openPath, configuration.id) == configuration && scope.indexOf(openPath) < 0)
				scope.push(openPath);
		scope.sort(Reflect.compare);
		service.configure(configuration.id, configuration.scopeId, configuration.defines.copy(), configuration.ffi,
			configuration.ffiIdentity, configuration.nullSafety.copy(), configuration.sourcePackages.copy(),
			configuration.documentedPackage, configuration.warnings.copy(), configuration.escapingClosures.copy(),
			scope, [for (dir in configuration.buildCacheDirectories) dir]);
	}

	static function documentUri(request:Dynamic):String
		return requiredString(required(required(request, "params"), "textDocument"), "uri");

	static function workspaceFolderUris(raw:Dynamic):Array<String> {
		if (!(raw is Array))
			throw new LspRequestError(-32602, "Workspace folder changes must be arrays");
		return [for (folder in cast(raw, Array<Dynamic>)) requiredString(folder, "uri")];
	}

	static function position(request:Dynamic):Dynamic
		return required(required(request, "params"), "position");

	static function positionOffset(document:LspDocument, position:Dynamic):Int
		return document.offset(requiredInt(position, "line"), requiredInt(position, "character"));

	static function identifierStart(source:String, position:Int):Int {
		while (position > 0) {
			var code = StringTools.fastCodeAt(source, position - 1);
			if (!(code >= 65 && code <= 90 || code >= 97 && code <= 122 || code >= 48 && code <= 57 || code == 95))
				break;
			position--;
		}
		return position;
	}

	static function clientCompletionSnippets(params:Dynamic):Bool {
		var value:Dynamic = Reflect.field(params, "capabilities");
		for (name in ["textDocument", "completion", "completionItem"]) {
			if (value == null)
				return false;
			value = Reflect.field(value, name);
		}
		return value != null && Reflect.field(value, "snippetSupport") == true;
	}

	static function clientRefreshSupport(params:Dynamic, feature:String):Bool {
		var capabilities:Dynamic = Reflect.field(params, "capabilities"),
			workspace:Dynamic = capabilities == null ? null : Reflect.field(capabilities, "workspace"),
			options:Dynamic = workspace == null ? null : Reflect.field(workspace, feature);
		return options != null && Reflect.field(options, "refreshSupport") == true;
	}

	function refreshRequests():Array<String> {
		var result:Array<String> = [];
		for (feature in ["semanticTokens", "diagnostic", "inlayHint"])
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
		return serverRequest(id, method, null);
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

	static function appendSemanticToken(data:Array<Int>, line:Int, character:Int, length:Int, type:String,
			modifiers:Array<String>, previousLine:Int,
			previousCharacter:Int):Void {
		var modifierBits = 0;
		for (modifier in modifiers) {
			var modifierIndex = SEMANTIC_TOKEN_MODIFIERS.indexOf(modifier);
			if (modifierIndex >= 0)
				modifierBits |= 1 << modifierIndex;
		}
		data.push(line - previousLine);
		data.push(line == previousLine ? character - previousCharacter : character);
		data.push(length);
		data.push(SEMANTIC_TOKEN_TYPES.indexOf(type));
		data.push(modifierBits);
	}

	function rememberSemanticTokens(uri:String, data:Array<Int>):String {
		var document = documents.get(uri),
			context = semanticTokenContext(document);
		semanticTokenMutex.acquire();
		var id = context + ":" + document.version + ":" + semanticTokenSequence++;
		semanticTokenSnapshots.set(id, {uri: uri, context: context, data: data.copy()});
		semanticTokenOrder.push(id);
		while (semanticTokenOrder.length > 64) {
			var oldest = semanticTokenOrder.shift();
			if (oldest != null)
				semanticTokenSnapshots.remove(oldest);
		}
		semanticTokenMutex.release();
		return id;
	}

	function semanticTokenSnapshot(id:String):Null<SemanticTokenSnapshot> {
		semanticTokenMutex.acquire();
		var snapshot = semanticTokenSnapshots.get(id),
			result:Null<SemanticTokenSnapshot> = snapshot == null ? null : {
				uri: snapshot.uri,
				context: snapshot.context,
				data: snapshot.data.copy()
			};
		semanticTokenMutex.release();
		return result;
	}

	function semanticTokenContext(document:LspDocument):String {
		return diagnosticContext(document.path);
	}

	function diagnosticContext(path:String):String {
		var configuration = project.configurationFor(path, activeConfigurationId);
		return configuration == null ? "default" : configuration.id;
	}

	function clearSemanticTokenSnapshots(uri:String):Void {
		semanticTokenMutex.acquire();
		var retained = [];
		for (id in semanticTokenOrder) {
			var snapshot = semanticTokenSnapshots.get(id);
			if (snapshot != null && snapshot.uri == uri)
				semanticTokenSnapshots.remove(id);
			else
				retained.push(id);
		}
		semanticTokenOrder.truncate(0);
		for (id in retained)
			semanticTokenOrder.push(id);
		semanticTokenMutex.release();
	}

	function clearAllSemanticTokenSnapshots():Void {
		semanticTokenMutex.acquire();
		semanticTokenSnapshots.clear();
		semanticTokenOrder.truncate(0);
		semanticTokenMutex.release();
	}

	function clearPullDiagnosticSnapshot(uri:String):Void {
		pullDiagnosticMutex.acquire();
		pullDiagnosticSnapshots.remove(uri);
		pullDiagnosticMutex.release();
	}

	function clearAllPullDiagnosticSnapshots():Void {
		pullDiagnosticMutex.acquire();
		pullDiagnosticSnapshots.clear();
		pullDiagnosticMutex.release();
	}

	static function sameSemanticToken(left:Array<Int>, right:Array<Int>, leftIndex:Int, rightIndex:Int):Bool {
		var leftOffset = leftIndex * 5, rightOffset = rightIndex * 5;
		for (part in 0...5)
			if (left[leftOffset + part] != right[rightOffset + part])
				return false;
		return true;
	}

	static function diagnosticJson(diagnostic:Diagnostic):Dynamic {
		var json:Dynamic = {
			range: sourceRange(diagnostic.span.file, diagnostic.span.start, diagnostic.span.end),
			severity: Std.string(diagnostic.severity) == "Warning" ? 2 : 1,
			code: diagnostic.code,
			source: "haxeon",
			message: diagnostic.message
		};
		// LSP's `Unnecessary` tag: editors fade code that does nothing instead of underlining it.
		if (diagnostic.code == compiler.core.DiagnosticCode.UNUSED_LOCAL
			|| diagnostic.code == compiler.core.DiagnosticCode.UNUSED_PRIVATE
			|| diagnostic.code == compiler.core.DiagnosticCode.UNREACHABLE_AFTER_TRY)
			json.tags = [1];
		return json;
	}

	static function symbolKind(kind:String):Int
		return switch kind {
			case "class": 5;
			case "struct": 23;
			case "method": 6;
			case "field": 8;
			case "function": 12;
			case "enum": 10;
			case "interface": 11;
			case "type": 26;
			default: 13;
		};

	static function completionKind(kind:String):Int
		return switch kind {
			case "method": 2;
			case "function": 3;
			case "field": 5;
			case "class": 7;
			case "struct": 22;
			case "interface": 8;
			case "enum": 13;
			case "enumCase": 20;
			default: 6;
		};

	static function required(value:Dynamic, name:String):Dynamic {
		var field = Reflect.field(value, name);
		if (field == null)
			throw new InternalError('Missing field "$name"');
		return field;
	}

	static function requiredString(value:Dynamic, name:String):String {
		var field = required(value, name);
		if (!(field is String))
			throw new InternalError('Field "$name" must be a string');
		return cast field;
	}

	static function requiredInt(value:Dynamic, name:String):Int {
		var field = required(value, name);
		if (!(field is Int))
			throw new InternalError('Field "$name" must be an integer');
		return cast field;
	}

	static function response(id:Dynamic, result:Dynamic):String
		return Json.stringify({jsonrpc: "2.0", id: id, result: result});

	/** The version of the document an edit applies to, or null when that document is not open. */
	function versionOf(target:Null<LspDocument>):Null<Int>
		return target == null || documents.forPath(target.path) == null ? null : target.version;

	static function notification(method:String, params:Dynamic):String
		return Json.stringify({jsonrpc: "2.0", method: method, params: params});

	static function serverRequest(id:String, method:String, params:Dynamic):String {
		var request:Dynamic = {jsonrpc: "2.0", id: id, method: method};
		if (params != null)
			Reflect.setField(request, "params", params);
		return Json.stringify(request);
	}

	static function error(id:Dynamic, code:Int, message:String):String
		return Json.stringify({jsonrpc: "2.0", id: id, error: {code: code, message: message}});
}
