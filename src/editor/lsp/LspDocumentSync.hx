package editor.lsp;

import std.thread.Mutex;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.service.EditorMessages.FileLint;
import compiler.modules.ModulePath;
import compiler.service.LanguageService;
import editor.lsp.LspWire.LspDiagnostic;
import editor.lsp.LspWire.LspJson;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol.LspRequestError;
import std.json.JsonValue;
import std.time.Clock;
import workspace.FileUri;
import workspace.ProjectWorkspace;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;

private typedef DiagnosticSnapshot = {
	final context:String;
	final version:Null<Int>;
	final fingerprint:String;
	final resultId:String;
}

/** A module's diagnostics as a pass found them, in a check session or in the editor's own compiler. */
private typedef AnalysedModule = {
	final name:String;

	/** The module's compiler path (`ProjectWorkspace.compilerPath`). */
	final path:String;

	final diagnostics:Array<Diagnostic>;

	/** What the typed lint rules found, of an open document. */
	final lint:Array<LspLint.LintFinding>;
}

private typedef MultiConfigAnalysis = {
	final modules:Map<String, AnalysedModule>;
	final remaining:Array<String>;
	final cancelled:Bool;

	/** How many targets a check session analysed, and how many the editor's own compilers did. */
	final served:Int;

	final analysedHere:Int;
}

/** Document synchronization, watched files, workspace folder changes, and push/pull diagnostics for `LspProtocol`. */
@:allow(editor.lsp)
class LspDocumentSync {
	final dirtyDiagnosticTargets:Map<String, Bool> = [];
	static final EMPTY_DIAGNOSTICS:Array<Diagnostic> = [];
	static inline final WORKSPACE_DIAGNOSTIC_BUDGET_SECONDS = 2.5;

	final publishedDiagnostics:Map<String, String> = [];
	final publishedNonEmptyPaths:Map<String, Bool> = [];
	final diagnosticMutex = new Mutex();
	final pullDiagnosticMutex = new Mutex();
	final pendingDiagnosticTargets:Map<String, Bool> = [];
	final pullDiagnosticSnapshots:Map<String, DiagnosticSnapshot> = [];
	var pullDiagnosticSequence = 0;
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
	var supportsPullDiagnostics = false;
	var analysisGeneration = 0;

	function new() {}

	/**
		Whether parsed request `request` should wait for the running background analysis instead of cancelling it: the pass is
		currently analysing the request's own document, by its path on disk. Cancelling would drop all of the pass's work, and
		the request would then repeat it from the start. Once the current target finishes, the pass yields to the joined
		foreground request.
	 **/
	function joinsBackgroundAnalysis(request:Null<JsonValue>):Bool {
		if (request == null)
			return false;
		diagnosticMutex.acquire();
		var active = activeBackgroundPath;
		diagnosticMutex.release();
		if (active == null)
			return false;
		var uri = LspProtocol.namedDocument(request);
		if (uri == null)
			return false;
		var path = comparablePath(FileUri.toPath(uri));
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
		Whether parsed notification `request` opens a document with the text the editor already holds for that file
		(`EditorSources.loadedText`), as an editor reopening its last session does: the sources the background pass types are the
		same, so it is not an edit, and does not cancel the pass (without doing synchronous disk I/O on the stdin reader thread).
	 **/
	function opensUnchangedDocument(protocol:LspProtocol, request:Null<JsonValue>):Bool {
		if (LspWire.text(LspWire.field(request, "method")) != "textDocument/didOpen")
			return false;
		var uri = LspWire.text(LspWire.dig(request, ["params", "textDocument", "uri"])),
			text = LspWire.text(LspWire.dig(request, ["params", "textDocument", "text"]));
		if (uri == null || text == null)
			return false;
		var path = FileUri.toPath(uri),
			loaded = protocol.sources.loadedText(path);
		return loaded != null && loaded == text;
	}

	/** Whether deferred diagnostics still have queued targets waiting to be analysed. */
	function hasPendingDiagnostics():Bool
		return pendingDiagnosticTargets.keys().hasNext();

	function cancelPendingDiagnostics():Void {
		diagnosticMutex.acquire();
		if (diagnosticToken != null)
			diagnosticToken.cancel();
		diagnosticMutex.release();
	}

	function analyzePendingDiagnostics(protocol:LspProtocol):Array<String> {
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
		var started = Clock.unixTime(),
			analysed = analyzeTargetsByConfiguration(protocol, targets, token, true, true);
		for (remaining in analysed.remaining)
			pendingDiagnosticTargets.set(remaining, true);
		protocol.lastBackgroundAnalysisMs = (Clock.unixTime() - started) * 1000.0;
		var published:Array<String> = [];
		if (!analysed.cancelled && generation == analysisGeneration)
			try
				published = diagnosticNotifications(protocol, generation, analysed.modules, token)
			catch (_:CancellationError) {
				// Given up while linting the open documents: nothing was published, and the pass after finds the analyses done.
				for (target in targets)
					pendingDiagnosticTargets.set(target, true);
			}
		clearDiagnosticToken(token);
		if (targets.length > 0 && !analysed.cancelled && protocol.coldColors.analysed())
			for (message in protocol.refreshRequests("semanticTokens"))
				published.push(message);
		return published;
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

	function synchronize(protocol:LspProtocol, request:JsonValue, opening:Bool):Array<String> {
		var document = protocol.documents.synchronize(request, opening);
		if (document == null)
			return [];
		protocol.lint.invalidate();
		var problems:Array<String> = [];
		if (opening) {
			var known = protocol.project.errors.copy();
			protocol.openDocumentPaths.set(document.path, true);
			protocol.project.includeDocument(document.path, document.source, protocol.sources,
				path -> protocol.documents.forPath(path) != null);
			for (message in protocol.project.errors)
				if (known.indexOf(message) < 0)
					problems.push(LspProtocol.projectProblem(message));
		}
		var path = protocol.activateConfiguration(document.path);
		if (opening)
			protocol.pruneUnusedConfigurations();
		var changed = !opening || !protocol.sources.holds(path, document.source, document.path),
			generation = changed ? ++analysisGeneration : analysisGeneration,
			changedModule = ModulePath.fromFile(path);
		if (deferDiagnostics) {
			protocol.sources.update(path, document.source, document.path);
			// The dependents the editor's compilers know, which are none until one analysed: a session analyses the document alone.
			pendingDiagnosticTargets.set(changedModule, true);
			for (target in protocol.dependentModulesAcrossConfigurations(changedModule))
				pendingDiagnosticTargets.set(target, true);
			return problems;
		}
		// Diagnostics not deferred are the editor's own compiler's, analysed as the document changes.
		var local = protocol.localService(),
			previousState = local.compiler.modules.get(changedModule),
			hadPreviousDiagnostics = previousState != null && previousState.diagnostics.length > 0;
		protocol.sources.update(path, document.source, document.path);
		local = protocol.localService();
		var targets = local.compiler.dependentModules(changedModule);
		if (targets.length == 0)
			targets.push(changedModule);
		else if (targets.indexOf(changedModule) < 0)
			targets.unshift(changedModule);
		var bodyOnlyClean = false;
		if (!opening && changed) {
			try {
				local.analyze(changedModule);
				var currentState = local.compiler.modules.get(changedModule);
				bodyOnlyClean = local.lastAnalysisBodyOnly && !hadPreviousDiagnostics
					&& currentState != null && currentState.diagnostics.length == 0;
			} catch (_:CompileError) {}
		}
		for (target in targets) {
			if (target == changedModule && !opening && changed)
				continue;
			if (bodyOnlyClean) {
				var depState = local.compiler.modules.get(target);
				if (depState != null && !depState.headerOnly && depState.ast != null
					&& depState.lastGoodRevision == depState.revision
					&& depState.diagnostics.length == 0)
					continue;
			}
			try
				local.analyze(target)
			catch (_:CompileError) {}
		}
		return generation == analysisGeneration
			? problems.concat(diagnosticNotifications(protocol, generation)) : problems;
	}

	function closeDocument(protocol:LspProtocol, request:JsonValue):Array<String> {
		var uri = LspProtocol.documentUri(request),
			document = protocol.documents.get(uri),
			compilerPath = protocol.project.compilerPath(document.path),
			module = ModulePath.fromFile(compilerPath),
			targets = protocol.dependentModulesAcrossConfigurations(module);
		protocol.features.clearSemanticTokenSnapshots(uri);
		clearPullDiagnosticSnapshot(uri);
		protocol.documents.close(uri);
		protocol.lint.invalidate();
		protocol.openDocumentPaths.remove(document.path);
		var closedText = document.source,
			restored = protocol.project.restore(document.path, protocol.sources),
			contentChanged = protocol.sources.loadedText(document.path) != closedText;
		if (protocol.configurationSource == document.path)
			protocol.configurationSource = null;
		var currentId = protocol.activeConfigurationId;
		if (currentId != null && protocol.project.configurationById(currentId) == null)
			protocol.revalidateActiveConfiguration();
		var result = [clearPublished(uri)];
		if (!restored) {
			protocol.pruneUnusedConfigurations();
			return result;
		}
		var generation = ++analysisGeneration;
		if (targets.length == 0 && protocol.sourcePhysicalPath(module) != null)
			targets.push(module);
		if (deferDiagnostics) {
			queueDiagnostics(targets, contentChanged);
			protocol.pruneUnusedConfigurations();
		} else {
			var analysed = analyzeTargetsByConfiguration(protocol, targets);
			if (generation == analysisGeneration)
				for (message in diagnosticNotifications(protocol, generation, analysed.modules))
					result.push(message);
		}
		return result;
	}

	function watchedFiles(protocol:LspProtocol, request:JsonValue):Array<String> {
		var changes = JsonValues.items(LspWire.required(LspWire.required(request, "params"), "changes")),
			targets:Map<String, Bool> = [],
			configurationChanged = false,
			mutated = false,
			createdOrRestored = false;
		protocol.lint.invalidate();
		for (change in changes) {
			var path = ProjectWorkspace.pathFromUri(LspWire.requiredString(change, "uri"));
			if (protocol.project.isConfiguration(path)) {
				configurationChanged = true;
				continue;
			}
			if (!path.endsWith(".hx"))
				continue;
			var open = protocol.documents.forPath(path) != null,
				compilerPath = protocol.project.compilerPath(path),
				module = ModulePath.fromFile(compilerPath),
				changeType = LspWire.field(change, "type")?.asNumber(),
				hadSource = protocol.sourcePhysicalPath(module) != null;
			if (!open) {
				for (dependent in protocol.dependentModulesAcrossConfigurations(module))
					targets.set(dependent, true);
				var local = protocol.answeredService();
				if (changeType == 1 || (!hadSource && local != null && !local.compiler.modules.exists(module)))
					createdOrRestored = true;
				mutated = true;
			}
			protocol.project.refresh(path, protocol.sources, open);
			if (!open && protocol.sourcePhysicalPath(module) != null)
				targets.set(module, true);
		}
		if (createdOrRestored) {
			var local = protocol.answeredService();
			for (openPath in protocol.openDocumentPaths.keys()) {
				var openModule = ModulePath.fromFile(protocol.project.compilerPath(openPath)),
					state = local == null ? null : local.compiler.modules.get(openModule);
				if (state == null || state.diagnostics.length > 0 || dirtyDiagnosticTargets.exists(openModule))
					targets.set(openModule, true);
			}
		}
		if (configurationChanged) {
			protocol.project.reload(protocol.sources, path -> protocol.documents.forPath(path) != null,
				protocol.activeConfigurationId);
			protocol.revalidateActiveConfiguration();
			for (module in protocol.diagnosedModules())
				targets.set(module, true);
			mutated = true;
		}
		if (!mutated)
			return [];
		var generation = ++analysisGeneration;
		if (deferDiagnostics) {
			queueDiagnostics([for (target in targets.keys()) target], true);
			return protocol.refreshRequests();
		}
		var analysed = analyzeTargetsByConfiguration(protocol, [for (target in targets.keys()) target]);
		var result = generation == analysisGeneration ? diagnosticNotifications(protocol, generation,
			analysed.modules) : [];
		for (message in protocol.refreshRequests())
			result.push(message);
		return result;
	}

	function changeWorkspaceFolders(protocol:LspProtocol, request:JsonValue):Array<String> {
		var event = LspWire.required(LspWire.required(request, "params"), "event"),
			added = LspProtocol.workspaceFolderUris(LspWire.required(event, "added")),
			removed = LspProtocol.workspaceFolderUris(LspWire.required(event, "removed")),
			previousUris:Map<String, Bool> = [];
		for (module in protocol.knownModules()) {
			var physical = protocol.sourcePhysicalPath(module);
			if (physical != null)
				previousUris.set(protocol.documents.uri(protocol.project.diskPath(physical)), true);
		}
		protocol.lint.invalidate();
		protocol.project.changeWorkspaceFolders(added, removed, protocol.sources,
			path -> protocol.documents.forPath(path) != null, protocol.activeConfigurationId);
		protocol.revalidateActiveConfiguration();
		protocol.features.clearAllSemanticTokenSnapshots();
		clearAllPullDiagnosticSnapshots();
		var currentUris:Map<String, Bool> = [],
			targets = protocol.diagnosedModules();
		for (module in protocol.knownModules()) {
			var physical = protocol.sourcePhysicalPath(module);
			if (physical != null)
				currentUris.set(protocol.documents.uri(protocol.project.diskPath(physical)), true);
		}
		var result:Array<String> = [];
		for (uri in previousUris.keys())
			if (!currentUris.exists(uri))
				result.push(clearPublished(uri));
		var generation = ++analysisGeneration;
		pendingDiagnosticTargets.clear();
		dirtyDiagnosticTargets.clear();
		if (deferDiagnostics) {
			queueDiagnostics(targets, true);
			for (message in protocol.refreshRequests())
				result.push(message);
			return result;
		}
		var analysed = analyzeTargetsByConfiguration(protocol, targets);
		if (generation == analysisGeneration)
			for (message in diagnosticNotifications(protocol, generation, analysed.modules))
				result.push(message);
		for (message in protocol.refreshRequests())
			result.push(message);
		return result;
	}

	/** The notification that takes back what was published for `uri`. */
	function clearPublished(uri:String):String {
		publishedDiagnostics.set(uri, "");
		return LspProtocol.notification("textDocument/publishDiagnostics", LspWire.publishDiagnostics(uri, []));
	}

	/** Leaves `targets` to the background pass; `dirty` when what was analysed of them no longer holds. */
	function queueDiagnostics(targets:Array<String>, dirty:Bool):Void {
		for (target in targets) {
			pendingDiagnosticTargets.set(target, true);
			if (dirty)
				dirtyDiagnosticTargets.set(target, true);
		}
	}

	/** The file of the module the background pass is analysing now (`activeBackgroundPath`). */
	function setActiveBackground(path:Null<String>):Void {
		diagnosticMutex.acquire();
		activeBackgroundPath = path;
		diagnosticMutex.release();
	}

	/**
	 * Analyses `targets` grouped one configuration at a time (the active configuration first), snapshots full closure
	 * diagnostics before switching away from each configuration, recovers stack overflows per target, and restores the
	 * user's `activeConfigurationId` afterward.
	 */
	function analyzeTargetsByConfiguration(protocol:LspProtocol, targets:Array<String>, ?token:CancellationToken,
			trackBackground:Bool = false,
			skipCached:Bool = false,
			?deadline:Float, ?onBatch:(Array<AnalysedModule>) -> Void):MultiConfigAnalysis {
		var savedConfigurationId = protocol.activeConfigurationId,
			savedConfiguration = savedConfigurationId == null
				? null : protocol.project.configurationById(savedConfigurationId),
			groups:Map<String, Array<String>> = [],
			configurations:Map<String, Null<HaxeProjectConfiguration>> = [],
			order:Array<String> = [],
			sorted = targets.copy();
		function colorless(target:String):Bool {
			var source = protocol.sourceOf(target);
			return source != null
				&& protocol.coldColors.awaits(protocol.documents.uri(protocol.project.diskPath(source.path)));
		}
		var waiting:Map<String, Bool> = [];
		if (trackBackground)
			for (target in targets)
				if (colorless(target))
					waiting.set(target, true);
		// The documents the editor shows without their analysis' colors come first.
		sorted.sort((left, right) -> waiting.exists(left) != waiting.exists(right) ? (waiting.exists(left) ? -1 : 1)
			: std.Comparison.compare(left, right));
		for (target in sorted) {
			var configuration = protocol.configurationForModule(target),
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
		order.sort((left, right) -> left == active ? -1 : right == active ? 1 : std.Comparison.compare(left, right));
		var modules:Map<String, AnalysedModule> = [],
			remaining:Array<String> = [],
			cancelled = false,
			servedCount = 0,
			analysedHere = 0;
		// What the editor's compiler holds once it analysed a group: the group's targets, and the modules no earlier group gave.
		function snapshotCurrent(local:LanguageService, groupTargets:Map<String, Bool>):Void {
			for (name => state in local.compiler.modules) {
				if (!state.isSourceFile())
					continue;
				if (!modules.exists(name) || groupTargets.exists(name)) {
					var diskPath = protocol.project.diskPath(state.source.path);
					if (!protocol.isDiagnosed(diskPath))
						continue;
					var open = protocol.documents.forPath(diskPath),
						key = LspProtocol.servedKey(protocol.activeConfigurationId, name),
						served = protocol.servedDiagnostics.get(key);
					modules.set(name, {
						name: name,
						path: state.source.path,
						diagnostics: served != null ? served : open == null
							? (state.diagnostics.length == 0 ? EMPTY_DIAGNOSTICS : state.diagnostics.copy())
							: local.moduleDiagnostics(state),
						lint: open == null ? LspLint.EMPTY_FINDINGS : served != null
							? protocol.servedLint.get(key) ?? LspLint.EMPTY_FINDINGS
							: protocol.lint.typedFindings(open, local.compiler, state, token)
					});
				}
			}
		}
		function restoreConfiguration():Void {
			if (protocol.activeConfigurationId == savedConfigurationId)
				return;
			var saved = savedConfiguration;
			if (saved != null)
				protocol.configure(saved);
			else
				protocol.configureDefault();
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
					if (protocol.activeConfigurationId != configuration.id)
						protocol.configure(configuration);
				} else if (protocol.activeConfigurationId != null)
					protocol.configureDefault();
				if (configuration != null) {
					var served = analyzeInCheckSession(protocol, configuration, group, modules, token);
					if (token != null)
						token.check();
					for (target in served.keys())
						dirtyDiagnosticTargets.remove(target);
					var before = group.length;
					group = [for (target in group) if (!served.exists(target)) target];
					servedCount += before - group.length;
					groups.set(key, group);
				}
				var groupTargets:Map<String, Bool> = [], yielded = false, analysedAnew = false;
				function isOpenTarget(module:String):Bool {
					var physical = protocol.sourcePhysicalPath(module);
					return physical != null && protocol.documents.forPath(protocol.project.diskPath(physical)) != null;
				}
				// Prioritize open documents and declared entry modules before closed workspace files so a
				// cooperative deadline never defers the active tab or app entry closure.
				if (group.length > 1) {
					var entrySet:Map<String, Bool> = [];
					if (configuration != null)
						for (entry in configuration.entries)
							entrySet.set(entry, true);
					group.sort((left, right) -> {
						var lr = isOpenTarget(left) ? 0 : entrySet.exists(left) ? 1 : 2,
							rr = isOpenTarget(right) ? 0 : entrySet.exists(right) ? 1 : 2;
						return lr != rr ? lr - rr : std.Comparison.compare(left, right);
					});
				}
				// Only what no session served makes the editor's own compiler answer, given its configuration and sources first.
				var local = group.length == 0 ? null : protocol.localService();
				// The documents waiting for colors stay first; the rest go dependents first, so most are answered by the
				// closure of one analysis (`LanguageService.dependentsFirst`).
				if (local != null && skipCached && deadline == null) {
					var rest = [for (target in group) if (!waiting.exists(target)) target];
					group =
						[for (target in group) if (waiting.exists(target)) target].concat(local.dependentsFirst(rest));
					groups.set(key, group);
				}
				targetIndex = 0;
				while (local != null && targetIndex < group.length) {
					if (token != null)
						token.check();
					var target = group[targetIndex];
					analysedHere++;
					groupTargets.set(target, true);
					var servedKey = LspProtocol.servedKey(protocol.activeConfigurationId, target);
					protocol.servedDiagnostics.remove(servedKey);
					protocol.servedLint.remove(servedKey);
					var targetState = local.compiler.modules.get(target),
						dirty = dirtyDiagnosticTargets.exists(target)
							|| (targetState != null && targetState.hasDeferredWork());
					if (!skipCached || dirty || local.cachedAnalysisOutcome(target) == null) {
						analysedAnew = analysedAnew || dirty || local.cachedAnalysisOutcome(target) == null;
						if (trackBackground) {
							var state = local.compiler.modules.get(target),
								targetPath = state == null
									? null : comparablePath(state.source.physicalPath ?? state.source.path);
							setActiveBackground(targetPath);
						}
						try {
							if (trackBackground && isOpenTarget(target))
								protocol.analyzeDocument(local, target, protocol.analysisRoots(target), token);
							else
								local.analyze(target, token);
							dirtyDiagnosticTargets.remove(target);
						} catch (cancel:CancellationError) {
							if (trackBackground)
								setActiveBackground(null);
							throw cancel;
						} catch (_:CompileError) {
							dirtyDiagnosticTargets.remove(target);
						} catch (_:Exception) {
							dirtyDiagnosticTargets.remove(target);
							#if !wasm
							std.thread.Thread.recoverStackOverflow();
							#end
						}
						if (trackBackground)
							setActiveBackground(null);
					}
					targetIndex++;
					if (trackBackground && token != null) {
						diagnosticMutex.acquire();
						var yieldNow = joinYieldToken == token || waiting.exists(target);
						diagnosticMutex.release();
						if (yieldNow && (targetIndex < group.length || groupIndex + 1 < order.length)) {
							collectRemaining(groupIndex, targetIndex);
							yielded = true;
							break;
						}
					}
					if (deadline != null && targetIndex > 0 && Clock.unixTime() >= deadline
						&& (targetIndex < group.length || groupIndex + 1 < order.length)) {
						var nextTarget = targetIndex < group.length ? group[targetIndex] : null;
						if (nextTarget == null || !isOpenTarget(nextTarget)) {
							collectRemaining(groupIndex, targetIndex);
							yielded = true;
							break;
						}
					}
				}
				// Push clients need a second pass for errors in closed imports. Pull clients request those
				// bodies by opening the file or asking for workspace diagnostics. Explicit targets above
				// (including a continued workspace sweep) are analysed in either mode.
				if (local != null && !yielded && (!trackBackground || !supportsPullDiagnostics)
					&& local.hasDeferredBodies()) {
					if (trackBackground && analysedAnew)
						remaining.push(group[0]);
					else
						local.typeDeferredBodies(token);
				}
				if (local != null)
					snapshotCurrent(local, groupTargets);
				if (onBatch != null) {
					// A later configuration's own targets are reported by its batch, not as an earlier one saw them.
					var later:Map<String, Bool> = [];
					for (index in groupIndex + 1...order.length)
						for (target in groups.get(order[index]) ?? [])
							later.set(target, true);
					onBatch([for (name => module in modules) if (!later.exists(name)) module]);
				}
				if (yielded)
					break;
				groupIndex++;
			}
		} catch (cancel:CancellationError) {
			restoreConfiguration();
			protocol.pruneUnusedConfigurations();
			if (!trackBackground)
				throw cancel;
			// Cancellation drops this pass without publishing, so re-queue every target;
			// already-completed targets hit `cachedAnalysisOutcome` in O(1) on resume and still get snapshotted.
			remaining = [];
			collectRemaining(0, 0);
			cancelled = true;
		}
		restoreConfiguration();
		protocol.pruneUnusedConfigurations();
		return {
			modules: modules,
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
	function analyzeInCheckSession(protocol:LspProtocol,
			configuration:HaxeProjectConfiguration, targets:Array<String>,
			modules:Map<String, AnalysedModule>, ?token:CancellationToken):Map<String, Bool> {
		var served:Map<String, Bool> = [],
			files:Array<String> = [],
			targetByFile:Map<String, String> = [],
			sourceByTarget:Map<String, SourceFile> = [],
			lint:Array<FileLint> = [];
		for (target in targets) {
			var source = protocol.sourceOf(target);
			if (source == null)
				continue;
			var file = protocol.project.diskPath(source.path);
			if (!Paths.isAbsolute(file) || targetByFile.exists(file))
				continue;
			files.push(file);
			targetByFile.set(file, target);
			sourceByTarget.set(target, source);
			var open = protocol.documents.forPath(file);
			if (open != null)
				lint.push({file: file, rules: protocol.lint.typedRules(open)});
		}
		var answer = protocol.checkSessions.analyze(configuration, files, protocol.openOverlays(configuration), lint,
			token);
		if (answer == null)
			return served;
		for (file => found in answer) {
			var known = targetByFile.get(file);
			if (known == null)
				continue;
			var target:String = known, source = sourceByTarget.get(target);
			if (source == null)
				continue;
			var shown = CheckSessions.diagnostics(source, found);
			var open = protocol.documents.forPath(file),
				findings = open == null
					? LspLint.EMPTY_FINDINGS : LspLint.typedFindingsOf(open.snapshot, CheckSessions.findings(found)),
				key = LspProtocol.servedKey(configuration.id, target);
			modules.set(target, {
				name: target,
				path: source.path,
				diagnostics: shown,
				lint: findings
			});
			protocol.servedDiagnostics.set(key, shown);
			protocol.servedLint.set(key, findings);
			served.set(target, true);
		}
		return served;
	}

	/**
	 * `document`'s diagnostics as the session of its configuration's check analyses it (`CheckSessions.analyze`, as the background
	 * diagnostics are), with the configuration's open documents as overlays: null when none serves it, and the caller analyses it
	 * here.
	 */
	function servedPull(protocol:LspProtocol, document:LspDocument, token:CancellationToken):Null<{
		diagnostics:Array<Diagnostic>,
		lint:Array<LspLint.LintFinding>
	}> {
		protocol.lastQueryServed = false;
		var configuration = protocol.project.configurationFor(document.path, protocol.activeConfigurationId);
		if (configuration == null)
			return null;
		var answer = protocol.checkSessions.analyze(configuration, [document.path],
			protocol.openOverlays(configuration),
			[{file: document.path, rules: protocol.lint.typedRules(document)}], token);
		token.check();
		var found = answer == null ? null : answer.get(document.path);
		if (found == null)
			return null;
		protocol.lastQueryServed = true;
		return {
			diagnostics: CheckSessions.diagnostics(document.snapshot, found),
			lint: LspLint.typedFindingsOf(document.snapshot, CheckSessions.findings(found))
		};
	}

	/**
	 * Each module of `analysed`, and the editor's compiler's for the modules its analysis added (the standard library's) while it
	 * answers in the active configuration.
	 */
	function analysedModules(protocol:LspProtocol, ?analysed:Map<String, AnalysedModule>,
			?token:CancellationToken):Array<AnalysedModule> {
		var modules = analysed == null ? [] : [for (module in analysed) module], local = protocol.answeredService();
		if (local == null || protocol.appliedConfigurationId != (protocol.activeConfigurationId ?? ""))
			return modules;
		for (name => state in local.compiler.modules)
			if (state.isSourceFile() && (analysed == null || !analysed.exists(name))) {
				// An open document also shows what its package requires documented; checking every module of a large
				// package on each analysis would cost more than the editor can spend.
				var diskPath = protocol.project.diskPath(state.source.path),
					open = protocol.documents.forPath(diskPath);
				if (!protocol.isDiagnosed(diskPath))
					continue;
				modules.push({
					name: name,
					path: state.source.path,
					diagnostics: open == null ? state.diagnostics : local.moduleDiagnostics(state),
					lint: open == null ? LspLint.EMPTY_FINDINGS
						: protocol.lint.typedFindings(open, local.compiler, state, token)
				});
			}
		return modules;
	}

	function diagnosticNotifications(protocol:LspProtocol, generation:Int,
			?analysed:Map<String, AnalysedModule>, ?token:CancellationToken):Array<String> {
		var pending:Array<{uri:String, path:String, fingerprint:String, message:String}> = [],
			candidates:Array<AnalysedModule> = [];
		for (module in analysedModules(protocol, analysed, token)) {
			if (generation != analysisGeneration)
				return [];
			if (module.diagnostics.length == 0 && !publishedNonEmptyPaths.exists(module.path)) {
				var diskPath = protocol.project.diskPath(module.path);
				if (protocol.documents.forPath(diskPath) == null)
					continue;
			}
			candidates.push(module);
		}
		candidates.sort((left, right) -> std.Comparison.compare(left.path, right.path));
		for (module in candidates) {
			if (generation != analysisGeneration)
				return [];
			var diskPath = protocol.project.diskPath(module.path),
				uri = protocol.documents.uri(diskPath),
				open = protocol.documents.forPath(diskPath),
				diagnostics = module.diagnostics,
				lintFindings = open != null ? LspLint.together(protocol.lint.findings(open, token), module.lint)
					: LspLint.EMPTY_FINDINGS,
				fingerprint = diagnosticFingerprint(diagnostics, lintFindings),
				published = publishedDiagnostics.get(uri);
			if (published == fingerprint)
				continue;
			// A client needs diagnostics for open documents and workspace files. Clean unopened modules
			// that have no previous publication need no empty notification.
			var hadPublished = published != null && !published.isEmpty();
			if (open == null && !hadPublished && (diagnostics.length == 0 || !protocol.project.hasDiskSource(diskPath)))
				continue;
			var items = diagnosticItems(diagnostics, open != null ? open.snapshot : null, lintFindings);
			var version:Null<Int> = open == null ? null : open.version,
				params = LspWire.publishDiagnostics(uri, items, version);
			pending.push({
				uri: uri,
				path: module.path,
				fingerprint: fingerprint,
				message: LspProtocol.notification("textDocument/publishDiagnostics", params)
			});
		}
		if (generation != analysisGeneration)
			return [];
		for (publication in pending) {
			publishedDiagnostics.set(publication.uri, publication.fingerprint);
			if (!publication.fingerprint.isEmpty())
				publishedNonEmptyPaths.set(publication.path, true);
			else
				publishedNonEmptyPaths.remove(publication.path);
		}
		return [for (publication in pending) publication.message];
	}

	static function diagnosticFingerprint(diagnostics:Array<Diagnostic>,
			?lintFindings:Array<LspLint.LintFinding>):String {
		var parts = [
			for (diagnostic in diagnostics)
				diagnostic.code
				+ ":"
				+ diagnostic.span.start
				+ ":"
				+ diagnostic.span.end
				+ ":"
				+ diagnostic.message
		];
		if (lintFindings != null)
			for (finding in lintFindings)
				parts.push("lint:" + finding.rule + ":" + finding.start + ":" + finding.end + ":" + finding.message);
		return parts.join("\n");
	}

	function documentDiagnostic(protocol:LspProtocol, request:JsonValue, token:CancellationToken):LspJson {
		var document = protocol.document(request),
			previousResult = LspWire.field(LspWire.required(request, "params"), "previousResultId"),
			previous = LspWire.text(previousResult);
		if (previousResult != null && previous == null)
			throw new LspRequestError(-32602, 'Field "previousResultId" must be a string');
		var lintFindings = protocol.lint.findings(document, token);
		var served = servedPull(protocol, document, token);
		if (served != null)
			return diagnosticReport(document.uri, document.version, protocol.diagnosticContext(document.path),
				served.diagnostics, previous, document.snapshot, LspLint.together(lintFindings, served.lint));
		protocol.ensureAnalyzed(document, token);
		token.check();
		var path = protocol.compilerPath(document),
			local = protocol.localService(),
			state = local.compiler.modules.get(ModulePath.fromFile(path));
		if (state == null || state.source.text != document.source)
			throw new LspRequestError(-32801, "Diagnostic snapshot does not match the current document version");
		// What the background pass publishes for an open document, as a session's pull answers it too.
		return diagnosticReport(document.uri, document.version, protocol.diagnosticContext(document.path),
			local.moduleDiagnostics(state), previous, document.snapshot,
			LspLint.together(lintFindings, protocol.lint.typedFindings(document, local.compiler, state, token)));
	}

	function workspaceDiagnostic(protocol:LspProtocol, request:JsonValue, token:CancellationToken,
			?progress:(Array<LspJson>) -> Void):LspJson {
		var params = LspWire.required(request, "params"),
			rawPrevious = LspWire.field(params, "previousResultIds"),
			previous:Map<String, String> = [];
		if (rawPrevious != null) {
			var items = rawPrevious.asList();
			if (items == null)
				throw new LspRequestError(-32602, 'Field "previousResultIds" must be an array');
			for (item in items)
				previous.set(LspWire.requiredString(item, "uri"), LspWire.requiredString(item, "value"));
		}
		// Analyse only open documents and the workspace project's own sources (excluding stdlib and
		// external dependency package roots whose unused modules would stall workspace/diagnostic).
		// Under deferred desktop LSP, bound each sweep cooperatively and queue remaining closed files
		// onto the cancellable background diagnostic lane.
		var reported:Map<String, Bool> = [],
			// A batch is reported while its own configuration is active; result ids name the one the user chose.
			chosen = protocol.activeConfigurationId;
		function reports(modules:Array<AnalysedModule>):Array<LspJson> {
			modules.sort((left, right) -> std.Comparison.compare(protocol.project.diskPath(left.path),
				protocol.project.diskPath(right.path)));
			var items:Array<LspJson> = [];
			for (module in modules) {
				token.check();
				if (reported.exists(module.name))
					continue;
				reported.set(module.name, true);
				var diskPath = protocol.project.diskPath(module.path),
					uri = protocol.documents.uri(diskPath),
					open = protocol.documents.forPath(diskPath),
					version:Null<Int> = open == null ? null : open.version,
					diagnostics = module.diagnostics,
					lintFindings = open != null ? LspLint.together(protocol.lint.findings(open, token), module.lint)
						: LspLint.EMPTY_FINDINGS;
				items.push(diagnosticReport(uri, version, protocol.diagnosticContext(diskPath, chosen), diagnostics,
					previous.get(uri), open != null ? open.snapshot : null, lintFindings, true));
			}
			return items;
		}
		var onBatch:Null<(Array<AnalysedModule>) -> Void> = null;
		if (progress != null)
			onBatch = modules -> {
				var items = reports(modules);
				if (items.length > 0)
					progress(items);
			};
		var targets = workspaceDiagnosticTargets(protocol),
			deadline:Null<Float> = deferDiagnostics ? Clock.unixTime() + WORKSPACE_DIAGNOSTIC_BUDGET_SECONDS : null,
			analysed = analyzeTargetsByConfiguration(protocol, targets, token, false, false, deadline, onBatch),
			modules = analysedModules(protocol, analysed.modules, token);
		if (deferDiagnostics && analysed.remaining.length > 0)
			for (remaining in analysed.remaining)
				pendingDiagnosticTargets.set(remaining, true);
		protocol.lastQueryServed = analysed.served > 0 && analysed.analysedHere == 0;
		var items = reports(modules);
		if (progress != null) {
			if (items.length > 0)
				progress(items);
			items = [];
		}
		return LspWire.json(out -> {
			out.beginObject();
			LspWire.writeList(out.name("items"), items);
			out.endObject();
		});
	}

	static function workspaceDiagnosticTargets(protocol:LspProtocol):Array<String> {
		var targets:Array<String> = [];
		for (module in protocol.sources.modules())
			if (isWorkspaceDiagnosticTarget(protocol, module))
				targets.push(module);
		return targets;
	}

	static function isWorkspaceDiagnosticTarget(protocol:LspProtocol, module:String):Bool {
		var physical = protocol.sources.physicalPathOf(module);
		if (physical == null)
			return true;
		var diskPath = protocol.project.diskPath(physical);
		if (protocol.documents.forPath(diskPath) != null)
			return true;
		if (!protocol.isDiagnosed(diskPath))
			return false;
		var configuration = protocol.project.configurationFor(diskPath, protocol.activeConfigurationId);
		if (configuration == null)
			return true;
		var projectDir = comparablePath(Paths.directory(configuration.file)),
			pathKey = comparablePath(diskPath);
		if (pathKey == projectDir || pathKey.startsWith(projectDir + "/"))
			return true;
		for (pkg in configuration.sourcePackages) {
			var rootKey = comparablePath(pkg.root);
			if (pathKey == rootKey || pathKey.startsWith(rootKey + "/"))
				return false;
		}
		return true;
	}

	function diagnosticReport(uri:String, version:Null<Int>, context:String, diagnostics:Array<Diagnostic>,
			previous:Null<String>, ?lintSource:SourceFile, ?lintFindings:Array<LspLint.LintFinding>,
			workspace = false):LspJson {
		var fingerprint = diagnosticFingerprint(diagnostics, lintFindings), resultId:String;
		pullDiagnosticMutex.acquire();
		var snapshot = pullDiagnosticSnapshots.get(uri);
		if (snapshot != null && snapshot.context == context && snapshot.version == version
			&& snapshot.fingerprint == fingerprint)
			resultId = snapshot.resultId;
		else {
			resultId = context + ":" + (version == null ? "disk" : '$version') + ":"
				+ pullDiagnosticSequence++;
			pullDiagnosticSnapshots.set(uri, {
				context: context,
				version: version,
				fingerprint: fingerprint,
				resultId: resultId
			});
		}
		pullDiagnosticMutex.release();
		final items = previous == resultId ? null : diagnosticItems(diagnostics, lintSource, lintFindings);
		return LspWire.json(out -> {
			out.beginObject().name("kind").string(items == null
				? "unchanged" : "full").name("resultId").string(resultId);
			var reported = items;
			if (reported != null)
				LspWire.writeList(out.name("items"), reported);
			// A report of the workspace names its document.
			if (workspace) {
				out.name("uri").string(uri).name("version");
				if (version == null)
					out.nil();
				else
					out.int(version);
			}
			out.endObject();
		});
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

	/**
	 * The LSP diagnostics of a document: the compiler's `diagnostics`, then what lint finds in `lintSource`. The compiler's
	 * `W1010` and lint's `throw-non-exception` say the same of one `throw`, which is shown once: as the finding, which `haxeon
	 * lint` prints too, unless the warning settings raise `W1010` to an error, which fails a build and so stays in its place.
	 */
	static function diagnosticItems(diagnostics:Array<Diagnostic>, lintSource:Null<SourceFile>,
			lintFindings:Null<Array<LspLint.LintFinding>>):Array<LspDiagnostic> {
		var found:Array<LspDiagnostic> = lintSource == null || lintFindings == null ? [] : [
			for (finding in lintFindings)
				LspLint.diagnosticJson(lintSource, finding)
		];
		var items:Array<LspDiagnostic> = [];
		for (diagnostic in diagnostics) {
			var json = diagnosticJson(diagnostic);
			if (diagnostic.code == compiler.core.DiagnosticCode.THROW_NON_EXCEPTION) {
				var same = found.find(finding -> finding.code == "throw-non-exception"
					&& finding.range.start.line == json.range.start.line
					&& finding.range.start.character == json.range.start.character);
				if (same != null) {
					if (diagnostic.severity.match(Warning))
						continue;
					found.remove(same);
				}
			}
			items.push(json);
		}
		return items.concat(found);
	}

	static function diagnosticJson(diagnostic:Diagnostic):LspDiagnostic {
		var code = diagnostic.code;
		// LSP's `Unnecessary` tag: editors fade code that does nothing instead of underlining it.
		var unnecessary = code == compiler.core.DiagnosticCode.UNUSED_LOCAL
			|| code == compiler.core.DiagnosticCode.UNUSED_PRIVATE
			|| code == compiler.core.DiagnosticCode.UNREACHABLE_AFTER_TRY;
		return new LspDiagnostic(LspProtocol.sourceRange(diagnostic.span.file, diagnostic.span.start,
			diagnostic.span.end), '${diagnostic.severity}' == "Warning" ? 2 : 1, "haxeon", diagnostic.message, code,
			unnecessary);
	}
}
