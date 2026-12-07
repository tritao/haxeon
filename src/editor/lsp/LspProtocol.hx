package editor.lsp;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.modules.ModulePath;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.service.LanguageService;
import editor.profiler.ProfilerService;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.ProjectWorkspace;
import haxe.Json;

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

/** Minimal standard LSP adapter over the compiler-owned language service. */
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
	var configurationSource:Null<String>;

	/** The id of the project configuration last given to the service: a file it shares with others stays with it. */
	var activeConfigurationId:Null<String>;
	final documents = new DocumentStore();
	final profiler = new ProfilerService();

	public final project = new ProjectWorkspace();

	final publishedDiagnostics:Map<String, String> = [];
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


	/**
		The configurations whose entries were warmed, by id: those of the documents opened. Nothing is warmed while no document is
		open, so an idle server holds no typed closure.
	**/
	final warmedConfigurations:Map<String, Bool> = [];

	/**
		Whether the client asked for warm starts (`initializationOptions.warmConfiguration`). Off by default: measured on Exosuit's
		ExosuitApp.hx, warming the opened document's configuration typed the entry's wider closure too (+3.7 s of background work,
		+280 MB) and the first request, which arrives with the didOpen, still had to type the document's own closure.
	**/
	var warmEnabled = false;
	var deferDiagnostics = false;
	var analysisGeneration = 0;
	var completionSnippets = false;

	public var lastForegroundAnalysisMs(default, null):Float = 0.0;

	var foregroundAnalysisFailure:Null<String>;

	/**
	 * The failures of foreground analyses since the workspace last changed (`analysisGeneration`), by compiler path. A request
	 * on a file whose analysis failed answers that failure again instead of repeating the analysis, which would fail the same
	 * way; any edit, watched-file change or configuration change analyses again. Only failures the sources decide are kept:
	 * compile errors and a stack overflow, not a failure that may not recur, such as a file that could not be read.
	 */
	final failedAnalyses:Map<String, String> = [];

	var failedAnalysesGeneration = -1;

	public var lastBackgroundAnalysisMs(default, null):Float = 0.0;

	var shutdownRequested = false;
	var exitRequested = false;

	public function new(service:LanguageService) {
		this.service = service;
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
		var method:String = Reflect.field(request, "method"),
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
		profiler.setEmitter(message -> emit(notification(Reflect.field(message, "method"),
			Reflect.field(message, "params"))));

	public function dispose():Void
		profiler.close();

	public function enableDeferredDiagnostics():Void
		deferDiagnostics = true;

	/** How long a request waits for the background pass it joined before cancelling it (`joinsBackgroundAnalysis`). */
	public static inline final JOIN_LIMIT_SECONDS = 30.0;

	/** Whether the client asked for warm starts, so `initialized` and configuration changes start the background pass. */
	public function warmsConfigurations():Bool
		return warmEnabled;

	/**
		Whether request `message` should wait for the running background analysis instead of cancelling it: the pass is
		currently analysing the request's own document, by its path on disk. Cancelling dropped all of the pass's work, and the
		request then did it again from the start. The wait is bounded via a deadline on the pass's `CancellationToken` (no
		helper thread spawned), and once the current target finishes the pass yields to the joined foreground request.
	**/
	public function joinsBackgroundAnalysis(message:String):Bool {
		diagnosticMutex.acquire();
		var active = activeBackgroundPath;
		diagnosticMutex.release();
		if (active == null)
			return false;
		var uri:Null<String> = null;
		try {
			var params:Dynamic = Reflect.field(Json.parse(message), "params"),
				textDocument:Dynamic = params == null ? null : Reflect.field(params, "textDocument");
			uri = textDocument == null ? null : Reflect.field(textDocument, "uri");
		} catch (_:Dynamic) {}
		if (uri == null)
			return false;
		var path = comparablePath(FileUri.toPath(uri));
		diagnosticMutex.acquire();
		var token = diagnosticToken,
			joins = token != null && activeBackgroundPath == path;
		if (joins && token != null) {
			joinYieldToken = token;
			token.cancelAfter(JOIN_LIMIT_SECONDS);
		}
		diagnosticMutex.release();
		return joins;
	}

	static function comparablePath(path:String):String {
		var normalized = haxe.io.Path.normalize(StringTools.replace(path, "\\", "/"));
		return Sys.systemName() == "Windows" ? normalized.toLowerCase() : normalized;
	}

	/**
		Queues the active configuration's entries for a background analysis (warm start), so that a first request on any document of
		their closure finds it typed. Called when the server initializes and when the configuration changes.
	**/
	function warmConfiguration():Void {
		if (!deferDiagnostics || !warmEnabled || !warmedConfigurations.keys().hasNext())
			return;
		warmedConfigurations.clear();
		var configuration = project.configurationFor("", activeConfigurationId);
		if (configuration != null)
			warmEntries(configuration);
	}

	/** Warms the configuration of a document being opened, once per configuration (`warmConfiguration`). */
	function warmDocumentConfiguration(path:String):Void {
		if (!deferDiagnostics || !warmEnabled)
			return;
		var configuration = project.configurationFor(path, activeConfigurationId);
		if (configuration != null && !warmedConfigurations.exists(configuration.id))
			warmEntries(configuration);
	}

	function warmEntries(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration):Void {
		warmedConfigurations.set(configuration.id, true);
		for (entry in configuration.entries) {
			pendingDiagnosticTargets.set(entry, true);
		}
	}

	/**
		Whether `message` opens a document with the text the compiler already holds in memory for that file, as an editor
		reopening its last session does: the sources the background pass types are the same, so it is not an edit, and does
		not cancel the pass (without doing synchronous disk I/O on the stdin reader thread).
	**/
	public function opensUnchangedDocument(message:String):Bool {
		if (message.indexOf('"textDocument/didOpen"') < 0)
			return false;
		try {
			var request:Dynamic = Json.parse(message);
			if (Reflect.field(request, "method") != "textDocument/didOpen")
				return false;
			var textDocument:Dynamic = Reflect.field(Reflect.field(request, "params"), "textDocument"),
				path = FileUri.toPath(Reflect.field(textDocument, "uri")),
				loaded = service.loadedSource(path);
			return loaded != null && loaded == Reflect.field(textDocument, "text");
		} catch (_:Dynamic) {
			return false;
		}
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
		targets.sort(Reflect.compare);
		var groups:Map<String, Array<String>> = [],
			configurations:Map<String, Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration>> = [],
			order:Array<String> = [];
		for (target in targets) {
			var state = service.compiler.modules.get(target),
				configuration = state == null ? project.configurationFor("", activeConfigurationId)
					: project.configurationFor(project.diskPath(state.source.path), activeConfigurationId),
				key = configuration == null ? "" : configuration.id;
			var group = groups.get(key);
			if (group == null) {
				group = [];
				groups.set(key, group);
				configurations.set(key, configuration);
				order.push(key);
			}
			group.push(target);
		}
		var active = activeConfigurationId ?? "";
		order.sort((left, right) -> left == active ? -1 : right == active ? 1 : Reflect.compare(left, right));
		var plan:Array<{configuration:Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration>, target:String}> = [];
		for (key in order) {
			var configuration = configurations.get(key),
				group = groups.get(key);
			if (group != null)
				for (target in group)
					plan.push({configuration: configuration, target: target});
		}
		var analysed:Map<String, compiler.modules.ModuleState> = [],
			started = Sys.time(),
			index = 0;
		try {
			while (index < plan.length) {
				token.check();
				var entry = plan[index],
					configuration = entry.configuration,
					target = entry.target;
				if (configuration != null) {
					if (activeConfigurationId != configuration.id)
						configure(configuration);
				} else if (activeConfigurationId != null) {
					activeConfigurationId = null;
					service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
				}
				// A document a request just analysed, with nothing changed since, has its diagnostics already.
				if (!service.isAnalysedUnchanged(target)) {
					var state = service.compiler.modules.get(target),
						targetPath = state == null ? null : comparablePath(state.source.physicalPath ?? state.source.path);
					diagnosticMutex.acquire();
					activeBackgroundPath = targetPath;
					diagnosticMutex.release();
					try
						service.analyze(target, token)
					catch (cancelled:CancellationError) {
						diagnosticMutex.acquire();
						activeBackgroundPath = null;
						diagnosticMutex.release();
						throw cancelled;
					} catch (_:CompileError) {} catch (_:Dynamic) {}
					diagnosticMutex.acquire();
					activeBackgroundPath = null;
					diagnosticMutex.release();
				}
				var updated = service.compiler.modules.get(target);
				if (updated != null)
					analysed.set(target, updated);
				index++;
				diagnosticMutex.acquire();
				var yieldNow = joinYieldToken == token;
				diagnosticMutex.release();
				if (yieldNow && index < plan.length) {
					for (remaining in index...plan.length)
						pendingDiagnosticTargets.set(plan[remaining].target, true);
					break;
				}
			}
		} catch (_:CancellationError) {
			for (remaining in index...plan.length)
				pendingDiagnosticTargets.set(plan[remaining].target, true);
			clearDiagnosticToken(token);
			lastBackgroundAnalysisMs = (Sys.time() - started) * 1000.0;
			return [];
		}
		clearDiagnosticToken(token);
		lastBackgroundAnalysisMs = (Sys.time() - started) * 1000.0;
		return generation == analysisGeneration ? diagnosticNotifications(generation, analysed) : [];
	}

	function initialize(request:Dynamic, id:Dynamic):Array<String> {
		var params = required(request, "params");
		completionSnippets = clientCompletionSnippets(params);
		refreshSupported.set("semanticTokens", clientRefreshSupport(params, "semanticTokens"));
		refreshSupported.set("diagnostic", clientRefreshSupport(params, "diagnostics"));
		refreshSupported.set("inlayHint", clientRefreshSupport(params, "inlayHint"));
		var options:Dynamic = Reflect.field(params, "initializationOptions");
		warmEnabled = options != null && Reflect.field(options, "warmConfiguration") == true;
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
		var configuration = project.configurationFor("");
		if (configuration != null)
			configure(configuration);
		warmConfiguration();
		analysisGeneration++;
		for (module => state in service.compiler.modules)
			if (!compiler.modules.ModuleReachability.isPlaceholder(state))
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
		if (opening)
			project.includeDocument(document.path, document.source, service, path -> documents.forPath(path) != null);
		var generation = ++analysisGeneration;
		var path = activateConfiguration(document.path);
		if (opening)
			warmDocumentConfiguration(document.path);
		service.update(path, document.source, document.path);
		var changedModule = ModulePath.fromFile(path),
			targets = service.compiler.dependentModules(changedModule);
		if (targets.length == 0)
			targets.push(changedModule);
		if (deferDiagnostics) {
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
			return [];
		}
		for (target in targets)
			try
				service.analyze(target)
			catch (_:CompileError) {}
		return generation == analysisGeneration ? diagnosticNotifications(generation) : [];
	}

	function closeDocument(request:Dynamic):Array<String> {
		var uri = documentUri(request),
			document = documents.get(uri),
			compilerPath = project.compilerPath(document.path),
			module = ModulePath.fromFile(compilerPath),
			targets = service.compiler.dependentModules(module);
		clearSemanticTokenSnapshots(uri);
		clearPullDiagnosticSnapshot(uri);
		documents.close(uri);
		service.forgetAnalysedEntry(module);
		var restored = project.restore(document.path, service);
		publishedDiagnostics.set(uri, "");
		var result = [notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []})];
		if (!restored)
			return result;
		var generation = ++analysisGeneration;
		if (targets.length == 0 && service.compiler.modules.exists(module))
			targets.push(module);
		if (deferDiagnostics)
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
		else {
			for (target in targets)
				try
					service.analyze(target)
				catch (_:Dynamic) {}
			if (generation == analysisGeneration)
				for (message in diagnosticNotifications(generation))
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
			if (!open && service.compiler.modules.exists(module))
				targets.set(module, true);
		}
		if (configurationChanged) {
			project.reload(service, path -> documents.forPath(path) != null);
			if (configurationSource != null)
				activateConfiguration(configurationSource);
			for (module => state in service.compiler.modules)
				if (!compiler.modules.ModuleReachability.isPlaceholder(state))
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
		for (target in targets.keys())
			try
				service.analyze(target)
			catch (_:Dynamic) {}
		var result = generation == analysisGeneration ? diagnosticNotifications(generation) : [];
		for (message in refreshRequests())
			result.push(message);
		return result;
	}

	function changeWorkspaceFolders(request:Dynamic):Array<String> {
		var event = required(required(request, "params"), "event"),
			added = workspaceFolderUris(required(event, "added")),
			removed = workspaceFolderUris(required(event, "removed")),
			previousUris:Map<String, Bool> = [];
		for (state in service.compiler.modules)
			previousUris.set(documents.uri(project.diskPath(state.source.path)), true);
		project.changeWorkspaceFolders(added, removed, service, path -> documents.forPath(path) != null);
		clearAllSemanticTokenSnapshots();
		clearAllPullDiagnosticSnapshots();
		var currentUris:Map<String, Bool> = [];
		for (state in service.compiler.modules)
			currentUris.set(documents.uri(project.diskPath(state.source.path)), true);
		var result:Array<String> = [];
		for (uri in previousUris.keys())
			if (!currentUris.exists(uri)) {
				publishedDiagnostics.set(uri, "");
				result.push(notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []}));
			}
		var generation = ++analysisGeneration,
			targets = [for (module => state in service.compiler.modules) if (!compiler.modules.ModuleReachability.isPlaceholder(state)) module];
		pendingDiagnosticTargets.clear();
		if (deferDiagnostics) {
			for (target in targets)
				pendingDiagnosticTargets.set(target, true);
			for (message in refreshRequests())
				result.push(message);
			return result;
		}
		var analysed = analyzeByConfiguration(targets);
		if (generation == analysisGeneration)
			for (message in diagnosticNotifications(generation, analysed))
				result.push(message);
		for (message in refreshRequests())
			result.push(message);
		return result;
	}

	/**
	 * Analyses `targets` one configuration at a time: the modules the active configuration owns first, then each other
	 * configuration's, so the service changes compilers once per configuration, not once per module (it keeps one compiler,
	 * `LanguageService.configurationCompilerLimit`, and a change types the configuration's closure again). Returns each
	 * module's state as the compiler of its configuration left it, so diagnostics read from it are that configuration's.
	 */
	function analyzeByConfiguration(targets:Array<String>, ?token:CancellationToken):Map<String, compiler.modules.ModuleState> {
		var groups:Map<String, Array<String>> = [],
			configurations:Map<String, Null<editor.lsp.ProjectWorkspace.HaxeProjectConfiguration>> = [],
			order:Array<String> = [],
			sorted = targets.copy();
		sorted.sort(Reflect.compare);
		for (target in sorted) {
			var state = service.compiler.modules.get(target);
			if (state == null)
				continue;
			var configuration = project.configurationFor(project.diskPath(state.source.path), activeConfigurationId),
				key = configuration == null ? "" : configuration.id;
			if (!groups.exists(key)) {
				groups.set(key, []);
				configurations.set(key, configuration);
				order.push(key);
			}
			groups.get(key).push(target);
		}
		var active = activeConfigurationId ?? "";
		order.sort((left, right) -> left == active ? -1 : right == active ? 1 : Reflect.compare(left, right));
		var analysed:Map<String, compiler.modules.ModuleState> = [];
		for (key in order) {
			var configuration = configurations.get(key);
			if (configuration != null)
				configure(configuration);
			else {
				activeConfigurationId = null;
				service.configure("default", "default", compiler.backend.BackendTargets.defines("hl"));
			}
			for (target in groups.get(key)) {
				if (token != null)
					token.check();
				try
					service.analyze(target, token)
				catch (cancelled:CancellationError)
					if (token != null) throw cancelled
				catch (_:CompileError) {} catch (_:Dynamic) {}
				var state = service.compiler.modules.get(target);
				if (state != null)
					analysed.set(target, state);
			}
		}
		return analysed;
	}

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

	function diagnosticNotifications(generation:Int, ?analysed:Map<String, compiler.modules.ModuleState>):Array<String> {
		var pending:Array<{uri:String, fingerprint:String, message:String}> = [],
			states = analysedStates(analysed);
		states.sort((left, right) -> Reflect.compare(left.source.path, right.source.path));
		for (state in states) {
			if (generation != analysisGeneration)
				return [];
			if (compiler.modules.ModuleReachability.isPlaceholder(state))
				continue;
			var diskPath = project.diskPath(state.source.path),
				uri = documents.uri(diskPath),
				open = documents.forPath(diskPath),
				// An open document also shows what its package requires documented; checking every module of a large
				// package on each analysis would cost more than the editor can spend.
				diagnostics = open == null ? state.diagnostics : service.moduleDiagnostics(state),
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
				fingerprint: fingerprint,
				message: notification("textDocument/publishDiagnostics", params)
			});
		}
		if (generation != analysisGeneration)
			return [];
		for (publication in pending)
			publishedDiagnostics.set(publication.uri, publication.fingerprint);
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
		var document = document(request);
		ensureAnalyzed(document, token);
		token.check();
		var path = compilerPath(document),
			state = service.compiler.modules.get(ModulePath.fromFile(path));
		if (state == null || state.source.text != document.source)
			throw new LspRequestError(-32801, "Diagnostic snapshot does not match the current document version");
		var previous:Dynamic = Reflect.field(required(request, "params"), "previousResultId");
		if (previous != null && !(previous is String))
			throw new LspRequestError(-32602, 'Field "previousResultId" must be a string');
		return diagnosticReport(document.uri, document.version, diagnosticContext(document.path), state.diagnostics,
			cast previous);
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
		var analysed = analyzeByConfiguration([for (name => state in service.compiler.modules) if (!compiler.modules.ModuleReachability.isPlaceholder(state)) name], token);
		var states = analysedStates(analysed);
		states.sort((left, right) -> Reflect.compare(project.diskPath(left.source.path),
			project.diskPath(right.source.path)));
		var items:Array<Dynamic> = [];
		for (state in states) {
			token.check();
			if (compiler.modules.ModuleReachability.isPlaceholder(state))
				continue;
			var diskPath = project.diskPath(state.source.path),
				uri = documents.uri(diskPath),
				open = documents.forPath(diskPath),
				version:Null<Int> = open == null ? null : open.version,
				report:Dynamic = diagnosticReport(uri, version, diagnosticContext(diskPath), state.diagnostics,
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
		var document = document(request);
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
		var query = requiredString(required(request, "params"), "query");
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
		var target = documentForPath(symbol.path);
		Reflect.setField(item, "location", {
			uri: documents.uri(project.diskPath(symbol.path)),
			range: target.range(symbol.span.start, symbol.span.end)
		});
		if (symbol.deprecated)
			Reflect.setField(item, "tags", [1]);
		return item;
	}

	function completion(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		ensureAnalyzed(document, token);
		var offset = positionOffset(document, position(request)),
			start = identifierStart(document.source, offset),
			completion = service.completeResult(compilerPath(document), offset, token, deferDiagnostics);
		return {isIncomplete: completion.isIncomplete,
			items: [for (item in completion.items) {
				var insertion = item.insertText == null ? item.label : item.insertText,
					snippet = completionSnippets && StringTools.endsWith(insertion, "("),
					result:Dynamic = {
						label: item.label,
						kind: completionKind(item.kind),
						detail: item.detail,
						sortText: item.sortText,
						insertTextFormat: snippet ? 2 : 1,
						textEdit: {
							range: document.range(start, offset),
							newText: snippet ? insertion + "${1})" : insertion
						}
					};
				if (item.identity != null) Reflect.setField(result, "data", {
					uri: document.uri,
					identity: item.identity,
					revision: item.revision,
					importPath: item.importPath
				});
				result;
			}]};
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
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (highlight in service.documentHighlights(compilerPath(document),
			positionOffset(document, position(request)), token))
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
		ensureAnalyzed(document, token);
		requireNavigationSyntax(document);
		var data:Array<Int> = [], previousLine = 0, previousCharacter = 0;
		for (semantic in service.semanticTokens(compilerPath(document), token)) {
			var start:Dynamic = document.position(semantic.span.start),
				end:Dynamic = document.position(semantic.span.end);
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
		return [for (action in service.codeActions(compilerPath(document), start, end)) {
			var changes:Map<String, Array<Dynamic>> = [],
				targets:Map<String, LspDocument> = [];
			for (edit in action.edits) {
				var uri = documents.uri(project.diskPath(edit.path)),
					target = documentForPath(edit.path),
					existing = changes.get(uri);
				if (existing == null)
					changes.set(uri, existing = []);
				targets.set(uri, target);
				existing.push({range: target.range(edit.span.start, edit.span.end), newText: edit.replacement});
			}
			{
				title:action.title,
					kind:"quickfix",
					diagnostics:[diagnosticJson(action.diagnostic)],
					isPreferred:action.preferred,
					edit:{documentChanges:[for (uri => edits in changes)
					{
						textDocument: {
							uri: uri,
							version: versionOf(targets.get(uri))
						},
						edits: edits
					}]}
			}
		}];
	}

	function inlayHints(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request),
			range = required(required(request, "params"), "range");
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [for (hint in service.inlayHints(compilerPath(document),
			positionOffset(document, required(range, "start")),
			positionOffset(document, required(range, "end")), token))
			{
				position: document.position(hint.position),
				label: hint.label,
				kind: hint.kind == "type" ? 1 : 2,
				paddingLeft: hint.paddingLeft,
				paddingRight: hint.paddingRight
			}];
	}

	function prepareCallHierarchy(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var item = service.prepareCallHierarchy(compilerPath(document), positionOffset(document, position(request)));
		return item == null || placeholderPath(item.path) ? null : [callHierarchyItem(item)];
	}

	function callHierarchyCalls(request:Dynamic, token:CancellationToken, incoming:Bool):Array<Dynamic> {
		var item:Dynamic = required(required(request, "params"), "item"),
			data = required(item, "data"),
			identity = requiredString(data, "identity"),
			revision = requiredInt(data, "revision");
		if (!service.isCallHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Call hierarchy item no longer matches its source revision");
		var relations = incoming ? service.incomingCalls(identity, revision, token) : service.outgoingCalls(identity,
			revision, token);
		relations = [for (relation in relations) if (!placeholderPath(relation.item.path)) relation];
		return incoming ? [for (relation in relations) {
			var target = documentForPath(relation.item.path);
			{
				from:callHierarchyItem(relation.item),
					fromRanges:[for (range in relation.ranges) target.range(range.start, range.end)]
			};
		}] : [for (relation in relations) {
			var target = documentForPath(relation.item.path);
			{
				to:callHierarchyItem(relation.item),
					fromRanges:[for (range in relation.ranges) target.range(range.start, range.end)]
			};
		}];
	}

	function callHierarchyItem(item:compiler.service.LanguageService.CallHierarchyItem):Dynamic {
		var target = documentForPath(item.path),
			range = target.range(item.span.start, item.span.end);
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
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var item = service.prepareTypeHierarchy(compilerPath(document), positionOffset(document, position(request)));
		return item == null || placeholderPath(item.path) ? null : [typeHierarchyItem(item)];
	}

	function typeHierarchyTypes(request:Dynamic, token:CancellationToken, supertypes:Bool):Array<Dynamic> {
		var item:Dynamic = required(required(request, "params"), "item"),
			data = required(item, "data"),
			identity = requiredString(data, "identity"),
			revision = requiredInt(data, "revision");
		if (!service.isTypeHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Type hierarchy item no longer matches its source revision");
		var related = supertypes ? service.typeSupertypes(identity, revision, token) : service.typeSubtypes(identity,
			revision, token);
		return [for (entry in related) if (!placeholderPath(entry.path)) typeHierarchyItem(entry)];
	}

	function typeHierarchyItem(item:compiler.service.LanguageService.TypeHierarchyItem):Dynamic {
		var target = documentForPath(item.path),
			range = target.range(item.span.start, item.span.end);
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
		var document = document(request);
		ensureAnalyzed(document, token);
		var offset = positionOffset(document, position(request)),
			value = service.hover(compilerPath(document), offset),
			documentation = service.hoverDocumentation(compilerPath(document), offset);
		// Without typed information, a name of an import line still shows the line that declares it.
		if (value == null) {
			var imported = importDefinition(document, position(request), true);
			return imported == NO_IMPORT_TARGET ? null : imported;
		}
		return value == null ? null : documentation == null
			|| documentation.markdown.length == 0 ? {
				contents: {kind: "plaintext", value: value}
			} : {
				contents: {kind: "markdown", value: "```haxe\n" + value + "\n```\n\n" + documentation.markdown}
			};
	}

	function signatureHelp(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		ensureAnalyzed(document, token);
		var value = service.signatureHelp(compilerPath(document), positionOffset(document, position(request)));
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
		var document = document(request);
		var imported = importDefinition(document, position(request));
		if (imported != null)
			return imported == NO_IMPORT_TARGET ? null : imported;
		// After the analysis, a module of an import line that is still not there is missing (its import has the diagnostic),
		// also when the analysis failed elsewhere in the file.
		ensureAnalyzed(document, token);
		imported = importDefinition(document, position(request), false, true);
		if (imported != null)
			return imported == NO_IMPORT_TARGET ? null : imported;
		requireNavigationSyntax(document);
		var location = service.definition(compilerPath(document), positionOffset(document, position(request)));
		if (location == null && !service.isCurrent(compilerPath(document)) && foregroundAnalysisFailure != null)
			throw new LspRequestError(-32801,
				"Definition could not be resolved because analysis failed: " + foregroundAnalysisFailure);
		return location == null || location.stale == true
			|| StringTools.startsWith(location.path,
				compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX) ? null : locationJson(location.path, location.span.start, location.span.end,
			location.span.file);
	}

	/**
		The declaration a name of an `import` or `using` line at `position` names, found from the module path alone: the module's
		file on the class paths, at the type, or the static member, the name is. No typing is needed, so it works in a file whose
		analysis fails. Null when the position is not on such a name, or the module is not known (a placeholder for a missing
		module is not one: its import has a diagnostic instead).
	**/
	/** What `importDefinition` answers for a name of an import line that names no declaration it knows. */
	static final NO_IMPORT_TARGET:Dynamic = {};

	function importDefinition(document:LspDocument, position:Dynamic, forHover = false, analyzed = false):Dynamic {
		// The document's own configuration decides which modules there are.
		compilerPath(document);
		var lineNumber = requiredInt(position, "line"), character = requiredInt(position, "character"),
			source = document.source, lineStart = 0;
		for (_ in 0...lineNumber) {
			var next = source.indexOf("\n", lineStart);
			if (next < 0)
				return null;
			lineStart = next + 1;
		}
		var lineEnd = source.indexOf("\n", lineStart),
			line = source.substring(lineStart, lineEnd < 0 ? source.length : lineEnd),
			pattern = ~/^(\s*(?:import|using)\s+)([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)/;
		if (!pattern.match(line))
			return null;
		var pathStart = pattern.matched(1).length, path = pattern.matched(2);
		if (character < pathStart || character > pathStart + path.length)
			return null;
		var segments = path.split("."), column = pathStart, index = -1;
		for (i in 0...segments.length) {
			if (character >= column && character <= column + segments[i].length) {
				index = i;
				break;
			}
			column += segments[i].length + 1;
		}
		if (index < 0)
			return null;
		var name = segments[index];
		var placeholder = false;
		function module(count:Int):Null<compiler.modules.ModuleState> {
			if (count <= 0)
				return null;
			var state = service.compiler.modules.get(segments.slice(0, count).join("."));
			if (state != null && compiler.modules.ModuleReachability.isPlaceholder(state)) {
				placeholder = true;
				return null;
			}
			return state;
		}
		var state = module(index + 1),
			declaration = name,
			ownerType:Null<String> = null,
			allowTopLevel = true,
			allowMembers = false;
		if (state == null) {
			state = module(index);
			if (state != null) {
				var dot = state.name.lastIndexOf(".");
				ownerType = dot < 0 ? state.name : state.name.substr(dot + 1);
				allowMembers = true;
			}
		}
		if (state == null && index >= 2 && ~/^[A-Z]/.match(segments[index - 1])) {
			state = module(index - 1);
			if (state != null) {
				ownerType = segments[index - 1];
				allowTopLevel = false;
				allowMembers = true;
			}
		}
		// A module there is not has its diagnostic on the import. One not loaded yet (a standard library module the analysis
		// reads lazily) is the typed path's to find.
		if (state == null)
			return placeholder || analyzed ? NO_IMPORT_TARGET : null;
		var start = 0,
			end = 0,
			summary = "module " + state.name,
			found = findImportDeclaration(state.source, declaration, ownerType, allowTopLevel, allowMembers);
		if (found != null) {
			start = found.start;
			end = found.end;
			summary = found.summary;
		}
		// Hovering the name shows the line that declares it, which needs no typing either.
		return forHover ? {contents: {kind: "plaintext", value: summary}} : locationJson(state.source.path, start, end,
			state.source);
	}

	/**
	 * Scans `source` skipping comments, strings, regex literals, metadata arguments and preprocessor directives to locate
	 * `declaration` as a top-level type, module-level function/field, static member, enum constructor or enum-abstract value.
	 */
	static function findImportDeclaration(source:compiler.core.Source.SourceFile, declaration:String,
			ownerType:Null<String>, allowTopLevel:Bool, allowMembers:Bool):Null<{start:Int, end:Int, summary:String}> {
		var text = source.text, length = text.length;
		inline function isIdentStart(c:Int):Bool
			return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
		inline function isIdentPart(c:Int):Bool
			return isIdentStart(c) || (c >= 48 && c <= 57);
		function skipQuoted(pos:Int, quote:Int):Int {
			pos++;
			while (pos < length) {
				var c = StringTools.fastCodeAt(text, pos);
				if (c == 92) {
					pos += 2;
					continue;
				}
				if (c == quote)
					return pos + 1;
				pos++;
			}
			return length;
		}
		function skipRegex(pos:Int):Int {
			pos += 2;
			while (pos < length) {
				var c = StringTools.fastCodeAt(text, pos);
				if (c == 92) {
					pos += 2;
					continue;
				}
				if (c == 47) {
					pos++;
					while (pos < length && isIdentStart(StringTools.fastCodeAt(text, pos)))
						pos++;
					return pos;
				}
				pos++;
			}
			return length;
		}
		function skipBalanced(pos:Int, open:Int, close:Int):Int {
			var depth = 0;
			while (pos < length) {
				var c = StringTools.fastCodeAt(text, pos);
				if (c == 34 || c == 39) {
					pos = skipQuoted(pos, c);
					continue;
				}
				if (c == 47 && pos + 1 < length) {
					var next = StringTools.fastCodeAt(text, pos + 1);
					if (next == 47) {
						pos += 2;
						while (pos < length && StringTools.fastCodeAt(text, pos) != 10)
							pos++;
						continue;
					}
					if (next == 42) {
						pos += 2;
						while (pos + 1 < length && !(StringTools.fastCodeAt(text, pos) == 42
							&& StringTools.fastCodeAt(text, pos + 1) == 47))
							pos++;
						pos = pos + 1 < length ? pos + 2 : length;
						continue;
					}
				}
				if (c == open)
					depth++;
				else if (c == close) {
					depth--;
					if (depth <= 0)
						return pos + 1;
				}
				pos++;
			}
			return length;
		}
		function skipTrivia(pos:Int):Int {
			while (pos < length) {
				var c = StringTools.fastCodeAt(text, pos);
				if (c <= 32) {
					pos++;
					continue;
				}
				if (c == 47 && pos + 1 < length) {
					var next = StringTools.fastCodeAt(text, pos + 1);
					if (next == 47) {
						pos += 2;
						while (pos < length && StringTools.fastCodeAt(text, pos) != 10)
							pos++;
						continue;
					}
					if (next == 42) {
						pos += 2;
						while (pos + 1 < length && !(StringTools.fastCodeAt(text, pos) == 42
							&& StringTools.fastCodeAt(text, pos + 1) == 47))
							pos++;
						pos = pos + 1 < length ? pos + 2 : length;
						continue;
					}
				}
				if (c == 35) {
					var directiveStart = pos + 1;
					var directiveEnd = directiveStart;
					while (directiveEnd < length && isIdentPart(StringTools.fastCodeAt(text, directiveEnd)))
						directiveEnd++;
					var directive = text.substring(directiveStart, directiveEnd);
					pos = directiveEnd;
					if (directive == "if" || directive == "elseif") {
						while (pos < length) {
							var ws = StringTools.fastCodeAt(text, pos);
							if (ws == 32 || ws == 9)
								pos++;
							else
								break;
						}
						if (pos < length && StringTools.fastCodeAt(text, pos) == 40)
							pos = skipBalanced(pos, 40, 41);
						else
							while (pos < length) {
								var ch = StringTools.fastCodeAt(text, pos);
								if (ch == 33 || ch == 46 || isIdentPart(ch))
									pos++;
								else
									break;
							}
					} else if (directive == "error" || directive == "line") {
						while (pos < length && StringTools.fastCodeAt(text, pos) != 10)
							pos++;
					}
					continue;
				}
				break;
			}
			return pos;
		}
		function skipMetadata(pos:Int):Int {
			pos++;
			if (pos < length && StringTools.fastCodeAt(text, pos) == 58)
				pos++;
			while (pos < length) {
				var c = StringTools.fastCodeAt(text, pos);
				if (isIdentPart(c) || c == 46)
					pos++;
				else
					break;
			}
			if (pos < length && StringTools.fastCodeAt(text, pos) == 40)
				pos = skipBalanced(pos, 40, 41);
			return pos;
		}
		function readIdent(pos:Int):Null<{word:String, start:Int, end:Int}> {
			if (pos >= length || !isIdentStart(StringTools.fastCodeAt(text, pos)))
				return null;
			var end = pos + 1;
			while (end < length && isIdentPart(StringTools.fastCodeAt(text, end)))
				end++;
			return {word: text.substring(pos, end), start: pos, end: end};
		}
		function makeMatch(nameAt:Int):{start:Int, end:Int, summary:String} {
			var from = text.lastIndexOf("\n", nameAt) + 1,
				to = text.indexOf("\n", nameAt);
			return {
				start: source.byteOffsetForStringOffset(nameAt),
				end: source.byteOffsetForStringOffset(nameAt + declaration.length),
				summary: StringTools.trim(text.substring(from, to < 0 ? length : to))
			};
		}
		var index = 0,
			braceDepth = 0,
			typeBraceDepth = -1,
			currentType:Null<String> = null,
			currentTypeIsEnum = false,
			currentTypeIsEnumAbstract = false,
			waitingForTypeBrace = false,
			pendingTypeName:Null<String> = null,
			pendingIsEnum = false,
			pendingIsEnumAbstract = false,
			memberStatic = false,
			expectEnumCase = false,
			fallbackMatchPos = -1;
		while (index < length) {
			index = skipTrivia(index);
			if (index >= length)
				break;
			var c = StringTools.fastCodeAt(text, index);
			if (c == 34 || c == 39) {
				index = skipQuoted(index, c);
				continue;
			}
			if (c == 126 && index + 1 < length && StringTools.fastCodeAt(text, index + 1) == 47) {
				index = skipRegex(index);
				continue;
			}
			if (c == 64) {
				index = skipMetadata(index);
				continue;
			}
			if (c == 123) {
				braceDepth++;
				if (braceDepth == 1 && waitingForTypeBrace) {
					waitingForTypeBrace = false;
					currentType = pendingTypeName;
					currentTypeIsEnum = pendingIsEnum;
					currentTypeIsEnumAbstract = pendingIsEnumAbstract;
					typeBraceDepth = 1;
					memberStatic = false;
					expectEnumCase = currentTypeIsEnum;
				}
				index++;
				continue;
			}
			if (c == 125) {
				if (braceDepth > 0)
					braceDepth--;
				if (braceDepth == 0) {
					currentType = null;
					currentTypeIsEnum = false;
					currentTypeIsEnumAbstract = false;
					typeBraceDepth = -1;
					memberStatic = false;
					expectEnumCase = false;
				} else if (braceDepth == typeBraceDepth) {
					memberStatic = false;
					expectEnumCase = currentTypeIsEnum;
				}
				index++;
				continue;
			}
			if (c == 59) {
				if (braceDepth == 0) {
					waitingForTypeBrace = false;
					memberStatic = false;
				} else if (braceDepth == typeBraceDepth) {
					memberStatic = false;
					expectEnumCase = currentTypeIsEnum;
				}
				index++;
				continue;
			}
			if (braceDepth == 0 && waitingForTypeBrace) {
				if (c == 40) {
					index = skipBalanced(index, 40, 41);
					continue;
				}
				if (c == 60) {
					index = skipBalanced(index, 60, 62);
					continue;
				}
			}
			var ident = readIdent(index);
			if (ident == null) {
				index++;
				continue;
			}
			index = ident.end;
			var word = ident.word;
			if (braceDepth == 0) {
				if (word == "class" || word == "struct" || word == "interface" || word == "enum" || word == "abstract"
					|| word == "typedef") {
					var isEnum = word == "enum",
						isEnumAbstract = false,
						isTypedef = word == "typedef",
						nextPos = skipTrivia(index),
						nextIdent = readIdent(nextPos);
					if (nextIdent != null) {
						if (isEnum && nextIdent.word == "abstract") {
							isEnum = false;
							isEnumAbstract = true;
							index = nextIdent.end;
							nextPos = skipTrivia(index);
							nextIdent = readIdent(nextPos);
						} else if (word == "abstract" && nextIdent.word == "class") {
							index = nextIdent.end;
							nextPos = skipTrivia(index);
							nextIdent = readIdent(nextPos);
						}
					}
					if (nextIdent != null) {
						index = nextIdent.end;
						if (allowTopLevel && nextIdent.word == declaration)
							return makeMatch(nextIdent.start);
						if (!isTypedef) {
							waitingForTypeBrace = true;
							pendingTypeName = nextIdent.word;
							pendingIsEnum = isEnum;
							pendingIsEnumAbstract = isEnumAbstract;
						}
					}
					continue;
				}
				if (!waitingForTypeBrace && (word == "function" || word == "var" || word == "final")) {
					var nextPos = skipTrivia(index),
						nextIdent = readIdent(nextPos);
					if (word == "final" && nextIdent != null
						&& (nextIdent.word == "class" || nextIdent.word == "struct" || nextIdent.word == "interface"
							|| nextIdent.word == "abstract" || nextIdent.word == "function"
							|| nextIdent.word == "public" || nextIdent.word == "private"
							|| nextIdent.word == "internal" || nextIdent.word == "static"
							|| nextIdent.word == "inline" || nextIdent.word == "extern"
							|| nextIdent.word == "dynamic"))
						continue;
					if (nextIdent != null) {
						index = nextIdent.end;
						if (allowTopLevel && nextIdent.word == declaration)
							return makeMatch(nextIdent.start);
					}
				}
				continue;
			}
			if (braceDepth == typeBraceDepth && allowMembers && (ownerType == null || currentType == ownerType)) {
				if (word == "static") {
					memberStatic = true;
					expectEnumCase = false;
					continue;
				}
				if (word == "public" || word == "private" || word == "internal" || word == "inline"
					|| word == "extern" || word == "override" || word == "dynamic" || word == "macro"
					|| word == "overload" || word == "abstract") {
					expectEnumCase = false;
					continue;
				}
				if (word == "function" || word == "var" || word == "final") {
					expectEnumCase = false;
					var nextPos = skipTrivia(index),
						nextIdent = readIdent(nextPos);
					if (word == "final" && nextIdent != null
						&& (nextIdent.word == "function" || nextIdent.word == "public" || nextIdent.word == "private"
							|| nextIdent.word == "internal" || nextIdent.word == "static"
							|| nextIdent.word == "inline" || nextIdent.word == "override"
							|| nextIdent.word == "extern" || nextIdent.word == "dynamic"))
						continue;
					if (nextIdent != null) {
						index = nextIdent.end;
						var eligible = memberStatic || (currentTypeIsEnumAbstract && (word == "var" || word == "final"));
						if (eligible && nextIdent.word == declaration) {
							if (!allowTopLevel)
								return makeMatch(nextIdent.start);
							if (fallbackMatchPos < 0)
								fallbackMatchPos = nextIdent.start;
						}
					}
					continue;
				}
				if (currentTypeIsEnum && expectEnumCase) {
					expectEnumCase = false;
					var after = skipTrivia(index),
						nextChar = after < length ? StringTools.fastCodeAt(text, after) : 0;
					if ((nextChar == 59 || nextChar == 40) && word == declaration) {
						if (!allowTopLevel)
							return makeMatch(ident.start);
						if (fallbackMatchPos < 0)
							fallbackMatchPos = ident.start;
					}
				}
			}
		}
		return fallbackMatchPos >= 0 ? makeMatch(fallbackMatchPos) : null;
	}

	function typeDefinition(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireNavigationSyntax(document);
		var location = service.typeDefinition(compilerPath(document), positionOffset(document, position(request)),
			token);
		if (location == null && !service.isCurrent(compilerPath(document)) && foregroundAnalysisFailure != null)
			throw new LspRequestError(-32801,
				"Type information is unavailable because analysis failed: " + foregroundAnalysisFailure);
		return location == null || location.stale == true
			|| StringTools.startsWith(location.path,
				compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX) ? null : locationJson(location.path, location.span.start, location.span.end,
			location.span.file);
	}

	function implementations(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		return [
			for (location in service.implementations(compilerPath(document),
				positionOffset(document, position(request)), token))
				if (!placeholderPath(location.path))
					locationJson(location.path, location.span.start, location.span.end)
		];
	}

	function references(request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		var locations = service.references(compilerPath(document), positionOffset(document, position(request)), token);
		return [
			for (location in locations)
				if (!placeholderPath(location.path))
					locationJson(location.path, location.span.start, location.span.end)
		];
	}

	function ensureAnalyzed(document:LspDocument, token:CancellationToken):Void {
		foregroundAnalysisFailure = null;
		lastForegroundAnalysisMs = 0;
		var path = compilerPath(document);
		if (service.isCurrent(path)) {
			// Typed as part of another document's closure: its own bodies are indexed now, once.
			service.indexBodiesOf(path);
			return;
		}
		if (failedAnalysesGeneration != analysisGeneration) {
			failedAnalyses.clear();
			failedAnalysesGeneration = analysisGeneration;
		}
		// A file left with syntax but not types by a failed analysis keeps that failure as the cause of what its answers lack:
		// the first request said "analysis failed", every later one a silent null. Key by configuration + path so switching
		// configurations never serves a stale failure from another configuration.
		var failedKey = (activeConfigurationId ?? "default") + "\n" + path;
		var failed = failedAnalyses.get(failedKey);
		if (failed != null || deferDiagnostics && service.hasCurrentSyntax(path)) {
			// A background analysis failed it: its first error is the cause.
			foregroundAnalysisFailure = failed ?? firstError(path);
			return;
		}
		var started = Sys.time(), repeatable = false;
		if (deferDiagnostics)
			token.check();
		try
			service.analyze(ModulePath.fromFile(path), token)
		catch (cancelled:CancellationError)
			throw cancelled
		catch (error:CompileError) {
			repeatable = true;
			if (foregroundAnalysisFailure == null)
				foregroundAnalysisFailure = error.diagnostic.format();
		} catch (error:Dynamic) {
			var text = Std.string(error);
			repeatable = text == "Stack overflow";
			if (foregroundAnalysisFailure == null)
				foregroundAnalysisFailure = text;
		}
		lastForegroundAnalysisMs = (Sys.time() - started) * 1000.0;
		if (repeatable && foregroundAnalysisFailure != null && failedAnalysesGeneration == analysisGeneration)
			failedAnalyses.set(failedKey, foregroundAnalysisFailure);
	}

	function firstError(path:String):Null<String> {
		var state = service.compiler.modules.get(ModulePath.fromFile(path));
		if (state != null)
			for (diagnostic in state.diagnostics)
				if (diagnostic.severity == compiler.core.Diagnostic.DiagnosticSeverity.Error)
					return diagnostic.format();
		return null;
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
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		requireResolved(document);
		var offset = positionOffset(document, position(request)),
			module = service.compiler.modules.get(ModulePath.fromFile(compilerPath(document)));
		if (module == null)
			return null;
		var tokens = module.tokens;
		for (token in tokens)
			if (offset >= tokens.start(token) && offset <= tokens.end(token)
				&& tokens.kind(token) == compiler.syntax.Token.TokenKind.Identifier)
				return {range: document.range(tokens.start(token), tokens.end(token)), placeholder: tokens.text(token)};
		return null;
	}

	function rename(request:Dynamic, token:CancellationToken):Dynamic {
		var document = document(request);
		ensureAnalyzed(document, token);
		requireCurrent(document);
		requireResolved(document);
		var params:Dynamic = required(request, "params"),
			edits = service.rename(compilerPath(document), positionOffset(document, position(request)),
				requiredString(params, "newName")),
			grouped:Map<String, Array<Dynamic>> = [],
			targets:Map<String, LspDocument> = [];
		for (edit in edits) {
			if (edit.stale == true)
				throw new LspRequestError(-32801, "Rename result is based on stale source");
			var uri = documents.uri(project.diskPath(edit.path)),
				target = documentForPath(edit.path),
				existing = grouped.get(uri);
			if (existing == null)
				grouped.set(uri, existing = []);
			targets.set(uri, target);
			existing.push({range: target.range(edit.span.start, edit.span.end), newText: edit.replacement});
		}
		return {documentChanges: [for (uri => textEdits in grouped)
			{
				textDocument: {
					uri: uri,
					version: versionOf(targets.get(uri))
				},
				edits: textEdits
			}]};
	}

	/** Whether `path` is a placeholder module's (`ModuleReachability.placeholder`), which no client can open. */
	static function placeholderPath(path:String):Bool
		return StringTools.startsWith(path, compiler.modules.ModuleReachability.PLACEHOLDER_PREFIX);

	function locationJson(path:String, start:Int, end:Int, ?source:compiler.core.Source.SourceFile):Dynamic {
		var target = source == null ? documentForPath(path) : new LspDocument(documents.uri(project.diskPath(path)),
			path, 0, source.text);
		return {uri: documents.uri(project.diskPath(path)), range: target.range(start, end)};
	}

	function documentForPath(path:String):LspDocument {
		var diskPath = project.diskPath(path),
			open = documents.forPath(diskPath);
		if (open != null)
			return open;
		var state = service.compiler.modules.get(ModulePath.fromFile(path));
		if (state == null)
			throw new InternalError('Unknown source path: $path');
		return new LspDocument(documents.uri(diskPath), diskPath, state.revision, state.source.text);
	}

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
		Requires that the file names only modules, types and variables there are: an editor's analysis types the others as
		Dynamic and goes on, but what they would have named is not known, so a rename could miss its uses.
	**/
	function requireResolved(document:LspDocument):Void {
		var state = service.compiler.modules.get(ModulePath.fromFile(compilerPath(document)));
		if (state != null)
			for (diagnostic in state.diagnostics)
				if (diagnostic.unresolvedName != null)
					throw new LspRequestError(-32801,
						"Rename needs every name of this file resolved: " + diagnostic.format());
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

	function configure(configuration:editor.lsp.ProjectWorkspace.HaxeProjectConfiguration):Void {
		activeConfigurationId = configuration.id;
		service.configure(configuration.id, configuration.scopeId, configuration.defines.copy(), configuration.ffi,
			configuration.ffiIdentity, configuration.nullSafety.copy(), configuration.sourcePackages.copy(),
			configuration.documentedPackage, configuration.warnings.copy(), configuration.escapingClosures.copy());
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
			var code = source.charCodeAt(position - 1);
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
		while (semanticTokenOrder.length > 64)
			semanticTokenSnapshots.remove(semanticTokenOrder.shift());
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
		semanticTokenOrder.resize(0);
		for (id in retained)
			semanticTokenOrder.push(id);
		semanticTokenMutex.release();
	}

	function clearAllSemanticTokenSnapshots():Void {
		semanticTokenMutex.acquire();
		semanticTokenSnapshots.clear();
		semanticTokenOrder.resize(0);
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
			range: new LspDocument("", diagnostic.span.file.path, 0,
				diagnostic.span.file.text).range(diagnostic.span.start, diagnostic.span.end),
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
