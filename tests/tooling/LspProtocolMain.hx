import compiler.core.CancellationToken;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.FileUri;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import portable.io.FileTree;

class BlockingLanguageService extends LanguageService {
	public final entered = new sys.thread.Lock();
	public final resume = new sys.thread.Lock();

	public override function complete(path:String, position:Int, ?token:CancellationToken):Array<CompletionItem> {
		entered.release();
		resume.wait();
		return super.complete(path, position, token);
	}

	public override function completeResult(path:String, position:Int, ?token:CancellationToken,
			?allowPartialWorkspaceIndex:Bool = false):compiler.service.LanguageService.CompletionResult {
		entered.release();
		resume.wait();
		return super.completeResult(path, position, token, allowPartialWorkspaceIndex);
	}
}

class BlockingDiagnosticLanguageService extends LanguageService {
	public final entered = new sys.thread.Lock();
	public final resume = new sys.thread.Lock();
	public var block = false;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		if (block) {
			entered.release();
			resume.wait();
		}
		return super.analyze(entryModule, token, roots);
	}
}

class CancellableBlockingDiagnosticLanguageService extends LanguageService {
	public final entered = new sys.thread.Lock();
	public final cancellationObserved = new sys.thread.Lock();
	public final blockedAnalysisFinished = new sys.thread.Lock();
	public var block = false;
	public var cancelled = false;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		var blocked = block;
		if (blocked) {
			entered.release();
			while (block && (token == null || !token.cancelled))
				Sys.sleep(0.001);
			block = false;
			if (token != null && token.cancelled) {
				cancelled = true;
				cancellationObserved.release();
				token.check();
			}
		}
		var result = super.analyze(entryModule, token, roots);
		if (blocked)
			blockedAnalysisFinished.release();
		return result;
	}
}

class CountingDiagnosticLanguageService extends LanguageService {
	public var analyzeCalls = 0;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		analyzeCalls++;
		return super.analyze(entryModule, token, roots);
	}
}

class LspProtocolMain {
	static function main():Void {
		fileUris();
		pathsNormalization();
		haxeonManifestWorkspace();
		hxmlOutputDirectories();
		offlineManifestDependency();
		documentedManifestWorkspace();
		internalAcrossPackages();
		linkedManifestWorkspace();
		recoveredDefinitionNavigation();
		recoveredTypeNavigation();
		dependencyFixInvalidatesFailedCache();
		astBackedImportNavigation();
		scopedMultiConfigWorkspace();
		inMemoryImplicitSdkConfiguration();
		workspaceRenameRequiresResolved();
		hoverOnToleratedUnresolvedTypes();
		closedFileSourcePositions();
		var positions = new LspDocument("file:///workspace/Lines.hx", "/workspace/Lines.hx", 1, "one\nthree");
		var converted:Dynamic = positions.position(ByteOffset.of(6));
		if (positions.offset(1, 2).toInt() != 6 || converted.line != 1 || converted.character != 2)
			throw "LSP document position conversion is inconsistent";
		var decoded = new DocumentStore().open("file:///workspace/My%20File.hx", 1, "");
		if (decoded.path != "/workspace/My File.hx")
			throw "LSP file URI was not decoded";
		var incrementalStore = new DocumentStore(),
			incrementalDocument = incrementalStore.open("file:///workspace/Incremental.hx", 1, "one\n😀two\nthree");
		incrementalStore.applyChanges(incrementalDocument.uri, 2, [
			{range: {start: {line: 1, character: 2}, end: {line: 1, character: 5}}, rangeLength: 3, text: "TWO"},
			{range: {start: {line: 1, character: 5}, end: {line: 1, character: 5}}, rangeLength: 0, text: "!"},
			{range: {start: {line: 0, character: 0}, end: {line: 0, character: 3}}, rangeLength: 3, text: "ONE"}
		]);
		if (incrementalDocument.source != "ONE\n😀TWO!\nthree"
			|| incrementalDocument.position(incrementalDocument.offset(1, 2)).character != 2)
			throw "incremental LSP edits did not apply sequentially with UTF-16 positions";
		var beforeRejectedSource = incrementalDocument.source,
			rejectedIncrementalBatch = false;
		try
			incrementalStore.applyChanges(incrementalDocument.uri, 3, [
				{range: {start: {line: 0, character: 0}, end: {line: 0, character: 0}}, text: "discarded"},
				{range: {start: {line: 99, character: 0}, end: {line: 99, character: 0}}, text: "invalid"}
			])
		catch (_:Dynamic)
			rejectedIncrementalBatch = true;
		if (!rejectedIncrementalBatch || incrementalDocument.version != 2
			|| incrementalDocument.source != beforeRejectedSource)
			throw "failed incremental LSP edit batch was not rolled back transactionally";
		incrementalStore.applyChanges(incrementalDocument.uri, 3, [{text: "replacement"}]);
		if (incrementalDocument.source != "replacement")
			throw "incremental synchronization rejected a compatible full-document change";
		var service = new LanguageService("stdlib"),
			protocol = LspProtocol.over(service);
		service.compiler.enablePublicationTracking();
		var initialized = request(protocol,
			'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}');
		if (!initialized.result.capabilities.hoverProvider
			|| initialized.result.capabilities.signatureHelpProvider == null
			|| !initialized.result.capabilities.typeDefinitionProvider
			|| !initialized.result.capabilities.implementationProvider
			|| !initialized.result.capabilities.documentFormattingProvider
			|| !initialized.result.capabilities.documentRangeFormattingProvider
			|| !initialized.result.capabilities.typeHierarchyProvider
			|| initialized.result.capabilities.textDocumentSync.change != 2
			|| !initialized.result.capabilities.documentHighlightProvider
			|| initialized.result.capabilities.diagnosticProvider.identifier != "haxeon"
			|| !initialized.result.capabilities.diagnosticProvider.interFileDependencies
			|| !initialized.result.capabilities.diagnosticProvider.workspaceDiagnostics
			|| initialized.result.capabilities.semanticTokensProvider.legend.tokenTypes[12] != "function"
			|| !initialized.result.capabilities.semanticTokensProvider.full.delta
			|| initialized.result.capabilities.codeActionProvider.codeActionKinds[0] != "quickfix"
			|| !initialized.result.capabilities.workspaceSymbolProvider.resolveProvider
			|| !initialized.result.capabilities.inlayHintProvider
			|| !initialized.result.capabilities.callHierarchyProvider
			|| !initialized.result.capabilities.foldingRangeProvider
			|| !initialized.result.capabilities.selectionRangeProvider
			|| initialized.result.capabilities.documentLinkProvider.resolveProvider)
			throw "LSP initialization capabilities are incomplete";
		var watcherRegistration = protocol.handle('{"jsonrpc":"2.0","method":"initialized","params":{}}');
		if (watcherRegistration.length != 1
			|| Json.parse(watcherRegistration[0]).method != "client/registerCapability"
			|| Json.parse(watcherRegistration[0]).params.registrations[0].registerOptions.watchers.length != 7)
			throw "LSP did not register project and source file watchers";
		if (protocol.handle('{"jsonrpc":"2.0","id":"haxeon/register-watchers","result":null}').length != 0)
			throw "LSP did not accept the client watcher-registration response";
		var refreshProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(refreshProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 11,
			method: "initialize",
			params: {
				capabilities: {
					workspace: {
						semanticTokens: {refreshSupport: true},
						diagnostics: {refreshSupport: true},
						inlayHint: {refreshSupport: true}
					}
				}
			}
		}));
		var refreshChange = Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeConfiguration",
			params: {settings: {}}
		}),
			firstRefreshes = refreshProtocol.handle(refreshChange),
			refreshMethods:Map<String, String> = [];
		for (message in firstRefreshes) {
			var parsed:Dynamic = Json.parse(message);
			refreshMethods.set(parsed.method, Std.string(parsed.id));
		}
		if (firstRefreshes.length != 3
			|| !refreshMethods.exists("workspace/semanticTokens/refresh")
			|| !refreshMethods.exists("workspace/diagnostic/refresh")
			|| !refreshMethods.exists("workspace/inlayHint/refresh"))
			throw "LSP did not emit supported workspace refresh requests";
		if (refreshProtocol.handle(refreshChange).length != 0)
			throw "LSP did not coalesce in-flight workspace refresh requests";
		for (method => refreshId in refreshMethods) {
			var repeated = refreshProtocol.handle(Json.stringify({jsonrpc: "2.0", id: refreshId, result: null}));
			if (repeated.length != 1 || Json.parse(repeated[0]).method != method
				|| Std.string(Json.parse(repeated[0]).id) == refreshId)
				throw "LSP did not replay a coalesced refresh after its response";
			if (refreshProtocol.handle(Json.stringify({jsonrpc: "2.0", id: Json.parse(repeated[0]).id, result: null}))
				.length != 0)
				throw "LSP retained a completed refresh request";
		}
		var unsupportedRefreshProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(unsupportedRefreshProtocol,
			'{"jsonrpc":"2.0","id":12,"method":"initialize","params":{"capabilities":{}}}');
		if (unsupportedRefreshProtocol.handle(refreshChange).length != 0)
			throw "LSP sent refresh requests without client support";
		var fixtureRoot = sys.FileSystem.absolutePath("tests/fixtures/pragtical"),
			fixtureMainPath = Path.join([fixtureRoot, "pragtical/app/LspFixture.hx"]),
			fixtureMainUri = FileUri.fromPath(fixtureMainPath),
			fixtureSource = sys.io.File.getContent(fixtureMainPath),
			fixtureDocument = new LspDocument(fixtureMainUri, fixtureMainPath, 1, fixtureSource),
			projectProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(projectProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 40,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(fixtureRoot)}
		}));
		if (projectProtocol.project.configurations.length != 1
			|| !projectProtocol.project.hasDiskSource(Path.join([
				fixtureRoot,
				"pragtical/plugins/SearchPlugin.hx"
			])))
			throw "LSP initialization did not discover the Haxe project";
		var workspaceMatches = request(projectProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 401,
			method: "workspace/symbol",
			params: {query: "SearchPlugin"}
		}));
		var searchPluginSymbol:Dynamic = null;
		for (symbol in cast(workspaceMatches.result, Array<Dynamic>))
			if (symbol.name == "SearchPlugin")
				searchPluginSymbol = symbol;
		if (searchPluginSymbol == null || Reflect.hasField(searchPluginSymbol.location, "range"))
			throw "workspace symbols did not index an unopened project source lazily";
		var resolvedWorkspace = request(projectProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 402,
			method: "workspaceSymbol/resolve",
			params: searchPluginSymbol
		}));
		if (!StringTools.endsWith(resolvedWorkspace.result.location.uri, "/pragtical/plugins/SearchPlugin.hx")
			|| resolvedWorkspace.result.location.range == null)
			throw "workspace symbol resolve did not map the exact disk location";
		projectProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: fixtureMainUri,
					languageId: "haxe",
					version: 1,
					text: fixtureSource
				}
			}
		}));
		var documentLinks = request(projectProtocol,
			Json.stringify({
				jsonrpc: "2.0",
				id: 403,
				method: "textDocument/documentLink",
				params: {textDocument: {uri: fixtureMainUri}}
			})),
			importStart = fixtureDocument.position(ByteOffset.of(fixtureSource.indexOf("pragtical.api.Document"))),
			importEnd = fixtureDocument.position(ByteOffset.of(fixtureSource.indexOf("pragtical.api.Document")
				+ "pragtical.api.Document".length));
		if (documentLinks.result.length != 1
			|| !StringTools.endsWith(documentLinks.result[0].target, "/pragtical/api/Document.hx")
			|| documentLinks.result[0].range.start.line != importStart.line
			|| documentLinks.result[0].range.start.character != importStart.character
			|| documentLinks.result[0].range.end.character != importEnd.character)
			throw "LSP document links did not resolve the exact import path span";
		var importedTypeOffset = fixtureSource.indexOf("Document"),
			importedDefinition = request(projectProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 41,
				method: "textDocument/definition",
				params: {
					textDocument: {uri: fixtureMainUri},
					position: fixtureDocument.position(ByteOffset.of(importedTypeOffset + 2))
				}
			}));
		if (importedDefinition.result == null
			|| !StringTools.endsWith(importedDefinition.result.uri, "/pragtical/api/Document.hx"))
			throw "project-backed definition did not resolve an unopened dependency";
		var parameterTypeUse = fixtureSource.indexOf("Document"),
			parameterTypeDefinition = request(projectProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 411,
				method: "textDocument/typeDefinition",
				params: {
					textDocument: {uri: fixtureMainUri},
					position: fixtureDocument.position(ByteOffset.of(parameterTypeUse + 2))
				}
			}));
		if (parameterTypeDefinition.result == null
			|| !StringTools.endsWith(parameterTypeDefinition.result.uri, "/pragtical/api/Document.hx"))
			throw "LSP type definition did not resolve an unopened project type";
		var memberOffset = fixtureSource.indexOf("document.selection") + "document.".length,
			projectCompletion = request(projectProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 42,
				method: "textDocument/completion",
				params: {
					textDocument: {uri: fixtureMainUri},
					position: fixtureDocument.position(ByteOffset.of(memberOffset))
				}
			})),
			hasUnopenedMember = false;
		for (item in cast(projectCompletion.result.items, Array<Dynamic>))
			if (item.label == "name")
				hasUnopenedMember = true;
		if (!hasUnopenedMember)
			throw "project-backed completion omitted members from unopened dependencies";
		// Outside the checkout: its build.hxml would make every folder below it part of the compiler's own project.
		var temporaryRoot = Sys.getEnv(Sys.systemName() == "Windows" ? "TEMP" : "TMPDIR");
		if (temporaryRoot == null || temporaryRoot.length == 0)
			temporaryRoot = "/tmp";
		// Sys.time() in microseconds overflows Int on HashLink; a random suffix keeps concurrent runs apart.
		var runId = Std.string(Math.floor(Sys.time() * 1000)) + "-" + Std.random(1000000);
		var watchRoot = Path.join([temporaryRoot, "haxeon-lsp-watch-" + runId]),
			watchSourceRoot = Path.join([watchRoot, "src"]),
			watchAppRoot = Path.join([watchSourceRoot, "app"]),
			watchLibRoot = Path.join([watchSourceRoot, "lib"]),
			watchMainPath = Path.join([watchAppRoot, "Main.hx"]),
			watchHelperPath = Path.join([watchLibRoot, "Helper.hx"]),
			watchConfigPath = Path.join([watchRoot, "haxe.json"]),
			watchMainSource =
				"package app; import lib.Helper;\n#if watcher && !missing\nfunction buildSelected():Int return 1;\n#else\nfunction wrongBuild():Int return 0;\n#end\nstruct BuildPoint { public var x:Int; }\nfunction main():Int { var helper = new Helper(); return helper.answer(); }";
		sys.FileSystem.createDirectory(watchRoot);
		sys.FileSystem.createDirectory(watchSourceRoot);
		sys.FileSystem.createDirectory(watchAppRoot);
		sys.FileSystem.createDirectory(watchLibRoot);
		sys.io.File.saveContent(watchConfigPath, '{"classPath":["src"],"main":"app.Main","defines":["watcher"]}');
		sys.io.File.saveContent(watchMainPath, watchMainSource);
		sys.io.File.saveContent(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 1; }");
		var watchProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			watchMainUri = FileUri.fromPath(watchMainPath),
			watchHelperUri = FileUri.fromPath(watchHelperPath),
			watchDocument = new LspDocument(watchMainUri, watchMainPath, 1, watchMainSource);
		request(watchProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 43,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(watchRoot)}
		}));
		watchProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: watchMainUri,
					languageId: "haxe",
					version: 1,
					text: watchMainSource
				}
			}
		}));
		var buildSymbols = watchProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 430,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: watchMainUri}}
		})),
			hasSelectedBuild = false,
			hasWrongBuild = false,
			hasStruct = false;
		for (symbol in cast(Json.parse(buildSymbols[0]).result, Array<Dynamic>)) {
			if (symbol.name == "buildSelected")
				hasSelectedBuild = true;
			if (symbol.name == "wrongBuild")
				hasWrongBuild = true;
			if (symbol.name == "BuildPoint" && symbol.kind == 23)
				hasStruct = true;
		}
		if (!hasSelectedBuild || hasWrongBuild || !hasStruct)
			throw "selected build defines did not control LSP symbols";
		var firstWorkspaceDiagnostics = request(watchProtocol,
			Json.stringify({
				jsonrpc: "2.0",
				id: 431,
				method: "workspace/diagnostic",
				params: {previousResultIds: []}
			})),
			previousWorkspaceDiagnostics:Array<Dynamic> = [],
			unopenedDiagnostic:Dynamic = null,
			openedDiagnostic:Dynamic = null,
			previousDiagnosticUri = "";
		for (report in cast(firstWorkspaceDiagnostics.result.items, Array<Dynamic>)) {
			if (previousDiagnosticUri != "" && Reflect.compare(previousDiagnosticUri, report.uri) > 0)
				throw "workspace diagnostics were not ordered deterministically";
			previousDiagnosticUri = report.uri;
			previousWorkspaceDiagnostics.push({uri: report.uri, value: report.resultId});
			if (report.uri == watchHelperUri)
				unopenedDiagnostic = report;
			if (report.uri == watchMainUri)
				openedDiagnostic = report;
		}
		if (unopenedDiagnostic == null || unopenedDiagnostic.kind != "full" || unopenedDiagnostic.version != null
			|| openedDiagnostic == null
			|| openedDiagnostic.version != 1)
			throw "workspace diagnostics omitted open or indexed unopened sources";
		var unchangedWorkspaceDiagnostics = request(watchProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 432,
			method: "workspace/diagnostic",
			params: {previousResultIds: previousWorkspaceDiagnostics}
		}));
		for (report in cast(unchangedWorkspaceDiagnostics.result.items, Array<Dynamic>))
			if (report.kind != "unchanged")
				throw "workspace diagnostics did not reuse unchanged document results";
		sys.io.File.saveContent(watchHelperPath, "package lib; class Helper {");
		watchProtocol.handle(watchedFileMessage(watchHelperUri, 2));
		var changedWorkspaceDiagnostics = request(watchProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 433,
			method: "workspace/diagnostic",
			params: {previousResultIds: previousWorkspaceDiagnostics}
		})),
			changedUnopened:Dynamic = null;
		for (report in cast(changedWorkspaceDiagnostics.result.items, Array<Dynamic>))
			if (report.uri == watchHelperUri)
				changedUnopened = report;
		if (changedUnopened == null
			|| changedUnopened.kind != "full"
			|| changedUnopened.items.length == 0
			|| changedUnopened.resultId == unopenedDiagnostic.resultId)
			throw "workspace diagnostics did not invalidate an edited unopened source";
		sys.io.File.saveContent(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 2; public function diskOnly():Int return 3; }");
		watchProtocol.handle(watchedFileMessage(watchHelperUri, 2));
		watchMainSource = StringTools.replace(watchMainSource, "helper.answer", "helper.diskOnly");
		watchDocument.replace(2, watchMainSource);
		watchProtocol.handle(documentChangeMessage(watchMainUri, 2, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "diskOnly", 44, watchHelperUri))
			throw "external source edit did not refresh unopened navigation";
		var overlaySource =
			"package lib; class Helper { public function new() {} public function answer():Int return 4; public function overlayOnly():Int return 5; }";
		watchProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: watchHelperUri,
					languageId: "haxe",
					version: 1,
					text: overlaySource
				}
			}
		}));
		watchMainSource = StringTools.replace(watchMainSource, "helper.diskOnly", "helper.overlayOnly");
		watchDocument.replace(3, watchMainSource);
		watchProtocol.handle(documentChangeMessage(watchMainUri, 3, watchMainSource));
		sys.io.File.saveContent(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 6; public function newestDisk():Int return 7; }");
		watchProtocol.handle(watchedFileMessage(watchHelperUri, 2));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "overlayOnly", 45, watchHelperUri))
			throw "disk watcher overrode an open document overlay";
		watchProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: watchHelperUri}}
		}));
		watchMainSource = StringTools.replace(watchMainSource, "helper.overlayOnly", "helper.newestDisk");
		watchDocument.replace(4, watchMainSource);
		watchProtocol.handle(documentChangeMessage(watchMainUri, 4, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 47, watchHelperUri))
			throw "closing an overlay did not restore the newest disk source";
		sys.FileSystem.deleteFile(watchHelperPath);
		watchProtocol.handle(watchedFileMessage(watchHelperUri, 3));
		if (definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 48, watchHelperUri))
			throw "deleted source remained in semantic completion";
		var alternateRoot = Path.join([watchRoot, "alternate"]);
		sys.FileSystem.createDirectory(alternateRoot);
		sys.io.File.saveContent(Path.join([alternateRoot, "Alternate.hx"]), "class Alternate {}");
		sys.io.File.saveContent(watchConfigPath, '{"classPath":["alternate"]}');
		watchProtocol.handle(watchedFileMessage(FileUri.fromPath(watchConfigPath), 2));
		if (!watchProtocol.project.hasDiskSource(Path.join([alternateRoot, "Alternate.hx"])))
			throw "Haxe configuration change did not refresh source roots";
		var secondRoot = Path.join([watchRoot, "second"]),
			secondConfigPath = Path.join([watchRoot, "second.hxml"]);
		sys.FileSystem.createDirectory(secondRoot);
		sys.io.File.saveContent(Path.join([secondRoot, "Second.hx"]), "class Second {}");
		sys.io.File.saveContent(secondConfigPath, "-cp second\n-main Second\n");
		watchProtocol.handle(watchedFileMessage(FileUri.fromPath(secondConfigPath), 1));
		if (watchProtocol.project.configurations.length != 2
			|| watchProtocol.project.configurations[0].id == watchProtocol.project.configurations[1].id)
			throw "discovered Haxe builds did not receive stable distinct identities";
		watchProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeConfiguration",
			params: {settings: {haxeon: {configuration: secondConfigPath}}}
		}));
		if (Needed.present(watchProtocol.project.configurationFor(Path.join([alternateRoot, "Alternate.hx"])),
			"watchProtocol.project.configurationFor(Path.join([alternateRoot, \"Alternate.hx\"]))").file
			!= secondConfigPath)
			throw "explicit Haxe build selection did not override path ownership";
		FileTree.remove(watchRoot);
		var folderRoot = Path.join([temporaryRoot, "haxeon-lsp-folders-" + runId]),
			folderA = Path.join([folderRoot, "folder-a"]),
			folderB = Path.join([folderRoot, "folder-b"]),
			folderASource = Path.join([folderA, "src"]),
			folderBSource = Path.join([folderB, "src"]),
			folderAPath = Path.join([folderASource, "FolderA.hx"]),
			folderBPath = Path.join([folderBSource, "FolderB.hx"]),
			folderAUri = FileUri.fromPath(folderAPath),
			folderBUri = FileUri.fromPath(folderBPath);
		for (path in [folderRoot, folderA, folderB, folderASource, folderBSource])
			sys.FileSystem.createDirectory(path);
		sys.io.File.saveContent(Path.join([folderA, "build.hxml"]), "-cp src\n-main FolderA\n");
		sys.io.File.saveContent(Path.join([folderB, "build.hxml"]), "-cp src\n-main FolderB\n");
		sys.io.File.saveContent(folderAPath, "function main():Int return 1;");
		sys.io.File.saveContent(folderBPath, "function main():Int return 2;");
		var folderProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 434,
			method: "initialize",
			params: {workspaceFolders: [{uri: FileUri.fromPath(folderA), name: "folder-a"}]}
		}));
		if (!folderProtocol.project.hasDiskSource(folderAPath) || folderProtocol.project.hasDiskSource(folderBPath))
			throw "initial workspace folders were not indexed independently";
		folderProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: folderAUri,
					languageId: "haxe",
					version: 1,
					text: sys.io.File.getContent(folderAPath)
				}
			}
		}));
		var initialFolderTokens = request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 4341,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: folderAUri}}
		}));
		folderProtocol.handle(workspaceFolderChange([{uri: FileUri.fromPath(folderB), name: "folder-b"}], [{
			uri: FileUri.fromPath(folderA),
			name: "folder-a"
		}]));
		if (folderProtocol.project.hasDiskSource(folderAPath) || !folderProtocol.project.hasDiskSource(folderBPath))
			throw "workspace folder replacement did not update indexed disk sources";
		var retainedSymbols = request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 435,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: folderAUri}}
		}));
		if (retainedSymbols.result.length == 0)
			throw "removing a workspace folder discarded its open document overlay";
		var refreshedFolderTokens = request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 4351,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: folderAUri}, previousResultId: initialFolderTokens.result.resultId}
		}));
		if (!Reflect.hasField(refreshedFolderTokens.result, "data"))
			throw "workspace folder changes did not invalidate semantic token history";
		folderProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: folderAUri}}
		}));
		var folderDiagnostics = request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 436,
			method: "workspace/diagnostic",
			params: {previousResultIds: []}
		})),
			foundRemovedFolder = false,
			foundRetainedFolder = false;
		for (report in cast(folderDiagnostics.result.items, Array<Dynamic>)) {
			if (report.uri == folderAUri)
				foundRemovedFolder = true;
			if (report.uri == folderBUri)
				foundRetainedFolder = true;
		}
		if (foundRemovedFolder || !foundRetainedFolder)
			throw "workspace diagnostics retained a closed removed folder or omitted the active root";
		folderProtocol.handle(workspaceFolderChange([{uri: FileUri.fromPath(folderRoot), name: "parent"}], []));
		folderProtocol.handle(workspaceFolderChange([], [{uri: FileUri.fromPath(folderB), name: "folder-b"}]));
		if (!folderProtocol.project.hasDiskSource(folderAPath) || !folderProtocol.project.hasDiskSource(folderBPath))
			throw "removing an overlapping child folder discarded files still owned by its parent";
		FileTree.remove(folderRoot);
		var source = "function main():Int { var answer = 42; return answer; }",
			uri = "file:///workspace/Main.hx";
		var opened = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		var openedDocumentDiagnostics = false;
		for (message in opened) {
			var notification:Dynamic = Json.parse(message);
			if (notification.method == "textDocument/publishDiagnostics") {
				if (notification.params.uri == uri)
					openedDocumentDiagnostics = true;
				else
					throw "LSP didOpen published diagnostics for a file outside the open document and workspace";
			}
		}
		if (!openedDocumentDiagnostics)
			throw "LSP didOpen did not publish diagnostics";
		if (service.compiler.publicationStatus().hasPendingRevision)
			throw "LSP document analysis published a runtime candidate";
		var hover = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 2,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.indexOf("main") + 4}}
		}));
		if (hover.result == null || hover.result.contents.value != "function main():Int")
			throw "LSP hover did not use the compiler language service";
		var highlights = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 5,
			method: "textDocument/documentHighlight",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.lastIndexOf("answer") + 2}}
		}));
		if (highlights.result.length != 2 || highlights.result[0].kind != 3 || highlights.result[1].kind != 2)
			throw "LSP document highlights did not classify declaration and read occurrences";
		var localHints = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 50,
			method: "textDocument/inlayHint",
			params: {
				textDocument: {uri: uri},
				range: {start: {line: 0, character: 0}, end: {line: 0, character: source.length}}
			}
		})),
			inferredLocal = false;
		for (hint in cast(localHints.result, Array<Dynamic>))
			if (hint.kind == 1 && hint.label == ": Int"
				&& hint.position.character == source.indexOf("answer") + "answer".length)
				inferredLocal = true;
		if (!inferredLocal)
			throw "LSP inlay hints omitted an inferred local type";
		var semantic = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 51,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		if (!hasSemanticToken(semantic.result.data, 0, source.indexOf("main"), 12, 1)
			|| !hasSemanticToken(semantic.result.data, 0, source.indexOf("answer"), 8, 1)
			|| !hasSemanticToken(semantic.result.data, 0, source.lastIndexOf("answer"), 8, 0)
			|| !hasSemanticToken(semantic.result.data, 0, source.indexOf("42"), 19, 0))
			throw "LSP semantic tokens omitted typed declarations, references, or literals";
		var brokenUri = "file:///workspace/BrokenString.hx",
			brokenSource = "function main():String return \"broken";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: brokenUri,
					languageId: "haxe",
					version: 1,
					text: brokenSource
				}
			}
		}));
		var actions = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 52,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: brokenUri},
				range: {start: {line: 0, character: 0}, end: {line: 0, character: brokenSource.length}},
				context: {diagnostics: []}
			}
		}));
		if (actions.result.length != 1
			|| actions.result[0].title != "Close string literal"
			|| actions.result[0].kind != "quickfix"
			|| actions.result[0].diagnostics[0].code != "E0001"
			|| actions.result[0].edit.documentChanges[0].textDocument.version != 1
			|| actions.result[0].edit.documentChanges[0].edits[0].newText != "\"")
			throw "LSP code actions did not expose the compiler-authored lexical fix";
		var callSource =
			"/** Adds values.\n * @param left First value.\n * @param right Second value.\n * @return the sum.\n * @deprecated Use sum.\n */\nfunction add(left:Int, right:Int):Int return left + right; function main():Int return add(20, 22) + add(1, 2);",
			callUri = "file:///workspace/Call.hx",
			callDocument = new LspDocument(callUri, "/workspace/Call.hx", 1, callSource);
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: callUri,
					languageId: "haxe",
					version: 1,
					text: callSource
				}
			}
		}));
		var callFolds = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 59,
			method: "textDocument/foldingRange",
			params: {textDocument: {uri: callUri}}
		})),
			hasDocumentationFold = false;
		for (fold in cast(callFolds.result, Array<Dynamic>))
			if (fold.kind == "comment" && fold.startLine == 0 && fold.endLine == 5)
				hasDocumentationFold = true;
		if (!hasDocumentationFold)
			throw "LSP folding ranges omitted a multiline documentation comment";
		var valuePosition = callDocument.position(ByteOffset.of(callSource.indexOf("20"))),
			declarationPosition = callDocument.position(ByteOffset.of(callSource.indexOf("add") + 1)),
			selections = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 60,
				method: "textDocument/selectionRange",
				params: {textDocument: {uri: callUri}, positions: [valuePosition, declarationPosition]}
			}));
		if (selections.result.length != 2
			|| selections.result[0].range.start.character > valuePosition.character
			|| selections.result[0].range.end.character < valuePosition.character
			|| selectionDepth(selections.result[0]) < 3
			|| selectionDepth(selections.result[1]) < 2)
			throw "LSP selection ranges did not return nested token, declaration, and document spans";
		var signature = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 6,
			method: "textDocument/signatureHelp",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(callSource.indexOf("22") + 1))
			}
		}));
		if (
			signature.result == null
				|| signature.result.signatures[0].label != "function add(left:Int, right:Int):Int" // Typed: HashLink rejects dynamic calls that omit String.indexOf's optional argument.
				|| (signature.result.signatures[0].documentation.value:String).indexOf("Adds values") < 0
				|| signature.result.signatures[0].parameters[0].documentation.value != "First value."
				|| signature.result.activeParameter != 1
		)
			throw "LSP signature help did not use compiler signature information";
		var callHints = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 61,
			method: "textDocument/inlayHint",
			params: {
				textDocument: {uri: callUri},
				range: {start: {line: 0, character: 0}, end: callDocument.position(ByteOffset.of(callSource.length))}
			}
		})),
			hasLeftHint = false,
			hasRightHint = false;
		for (hint in cast(callHints.result, Array<Dynamic>)) {
			if (hint.kind == 2
				&& hint.label == "left:"
				&& hint.position.character == callDocument.position(ByteOffset.of(callSource.indexOf("20"))).character)
				hasLeftHint = true;
			if (hint.kind == 2
				&& hint.label == "right:"
				&& hint.position.character == callDocument.position(ByteOffset.of(callSource.indexOf("22"))).character)
				hasRightHint = true;
		}
		if (!hasLeftHint || !hasRightHint)
			throw "LSP inlay hints omitted resolved call parameter names";
		var preparedAdd = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 62,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(callSource.indexOf("add") + 1))
			}
		})),
			preparedMain = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 63,
				method: "textDocument/prepareCallHierarchy",
				params: {
					textDocument: {uri: callUri},
					position: callDocument.position(ByteOffset.of(callSource.indexOf("main") + 1))
				}
			}));
		if (preparedAdd.result == null || preparedMain.result == null)
			throw "LSP did not prepare callable hierarchy items";
		var incoming = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 64,
			method: "callHierarchy/incomingCalls",
			params: {item: preparedAdd.result[0]}
		})),
			outgoing = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 65,
				method: "callHierarchy/outgoingCalls",
				params: {item: preparedMain.result[0]}
			}));
		if (incoming.result.length != 1
			|| incoming.result[0].from.name != "main"
			|| incoming.result[0].fromRanges.length != 2
			|| outgoing.result.length != 1
			|| outgoing.result[0].to.name != "add"
			|| outgoing.result[0].fromRanges.length != 2)
			throw "LSP call hierarchy did not aggregate repeated incoming and outgoing call sites";
		var completion = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 7,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(callSource.lastIndexOf("add") + 2))
			}
		})),
			foundRankedCall = false,
			addCompletionItem:Dynamic = null;
		for (item in cast(completion.result.items, Array<Dynamic>))
			if (item.label == "add"
				&& item.sortText != null
				&& item.insertTextFormat == 2
				&& item.textEdit.newText == "add(${1})"
				&& item.textEdit.range.start.character
				== callDocument.position(ByteOffset.of(callSource.lastIndexOf("add"))).character
				&& item.textEdit.range.end.character
				== callDocument.position(ByteOffset.of(callSource.lastIndexOf("add") + 2)).character) {
				foundRankedCall = true;
				addCompletionItem = item;
			}
		if (!foundRankedCall)
			throw "LSP completion omitted compiler ranking or insertion metadata";
		var plainCompletionItem:Dynamic = {label: "while", kind: 14},
			resolvedPlain = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 79,
				method: "completionItem/resolve",
				params: plainCompletionItem
			}));
		if (resolvedPlain.result.label != "while" || resolvedPlain.result.kind != 14)
			throw "completion resolve did not preserve an item without deferred data";
		var resolvedAdd = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 76,
			method: "completionItem/resolve",
			params: addCompletionItem
		}));
		if (resolvedAdd.result.documentation.kind != "markdown"
			|| (resolvedAdd.result.documentation.value:String).indexOf("**Deprecated.** Use sum.") < 0)
			throw "completion resolve did not reuse compiler-owned documentation";
		var addHoverPosition = callDocument.position(ByteOffset.of(callSource.indexOf("add") + 1)),
			documentedHover = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 77,
				method: "textDocument/hover",
				params: {textDocument: {uri: callUri}, position: addHoverPosition}
			}));
		if (documentedHover.result.contents.kind != "markdown"
			|| (documentedHover.result.contents.value:String).indexOf("Adds values") < 0)
			throw "hover did not reuse compiler-owned documentation";
		var callSemantic = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 78,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: callUri}}
		})),
			addDeclaration = callDocument.position(ByteOffset.of(callSource.indexOf("add")));
		if (!hasSemanticToken(callSemantic.result.data, addDeclaration.line, addDeclaration.character, 12, 17))
			throw "deprecated documentation did not annotate the semantic declaration token";
		var importService = new LanguageService("stdlib", null, true),
			importProtocol = LspProtocol.over(importService),
			helperPath = "/workspace/tools/Helper.hx",
			_ = FileUri.fromPath(helperPath),
			importUri = "file:///workspace/ImportMain.hx",
			importSource = "function main():Int return 0; // Hel";
		importService.update(helperPath,
			"class Helper { public static function answer():Int return 42; } function main():Int return 0;");
		request(importProtocol, '{"jsonrpc":"2.0","id":70,"method":"initialize","params":{}}');
		importProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: importUri,
					languageId: "haxe",
					version: 1,
					text: importSource
				}
			}
		}));
		var importCompletion = request(importProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 71,
			method: "textDocument/completion",
			params: {textDocument: {uri: importUri}, position: {line: 0, character: importSource.length}}
		})),
			helperItem:Dynamic = null;
		for (item in cast(importCompletion.result.items, Array<Dynamic>))
			if (item.label == "Helper")
				helperItem = item;
		if (helperItem == null || helperItem.data == null || helperItem.data.importPath != "workspace.tools.Helper")
			throw "completion omitted a unique auto-import candidate or its opaque resolve data";
		var resolvedHelper = request(importProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 72,
			method: "completionItem/resolve",
			params: helperItem
		}));
		if ((resolvedHelper.result.documentation.value:String).indexOf(helperPath) < 0
			|| resolvedHelper.result.additionalTextEdits.length != 1
			|| resolvedHelper.result.additionalTextEdits[0].newText != "import workspace.tools.Helper;\n")
			throw "completion resolve omitted documentation or the deterministic import edit";
		var importedSource = "import workspace.tools.Helper;\nfunction main():Int return 0; // Hel";
		importProtocol.handle(documentChangeMessage(importUri, 2, importedSource));
		var importedCompletion = request(importProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 74,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: importUri},
				position: {line: 1, character: "function main():Int return 0; // Hel".length}
			}
		})),
			importedHelper:Dynamic = null;
		for (item in cast(importedCompletion.result.items, Array<Dynamic>))
			if (item.label == "Helper")
				importedHelper = item;
		if (importedHelper == null)
			throw "completion omitted an already imported workspace symbol";
		var resolvedImported = request(importProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 75,
			method: "completionItem/resolve",
			params: importedHelper
		}));
		if (importedHelper.data.importPath != null || resolvedImported.result.additionalTextEdits.length != 0)
			throw "completion resolve proposed a duplicate import";
		var staleResolve = importProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 73,
			method: "completionItem/resolve",
			params: helperItem
		}));
		if (staleResolve.length != 1 || Json.parse(staleResolve[0]).error.code != -32801)
			throw "completion resolve accepted stale candidate data";
		var blockingService = new BlockingLanguageService("stdlib"),
			blockingProtocol = LspProtocol.over(blockingService),
			cancelledResponse:Null<String> = null,
			cancelledDone = new sys.thread.Lock(),
			navigationDone = new sys.thread.Lock(),
			coloringDone = new sys.thread.Lock(),
			priorityOrder:Array<Int> = [],
			navigationTiming:Dynamic = null;
		var dispatcher = new LspDispatcher(blockingProtocol, response -> {
			var parsed:Dynamic = Json.parse(response);
			if (parsed.id == 881 || parsed.id == 882)
				priorityOrder.push(parsed.id);
			if (parsed.id == 881)
				coloringDone.release();
			if (parsed.method == "$/haxeon/requestTiming" && parsed.params.id == 882) {
				navigationTiming = parsed.params;
				navigationDone.release();
			}
			if (parsed.id == 88) {
				cancelledResponse = response;
				cancelledDone.release();
			}
		}, 4);
		dispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		dispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 88,
			method: "textDocument/completion",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.length}}
		}));
		blockingService.entered.wait();
		dispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 881,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		dispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 882,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.lastIndexOf("answer") + 1}
			}
		}));
		dispatcher.dispatch('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":88}}');
		blockingService.resume.release();
		cancelledDone.wait();
		if (!navigationDone.wait(10) || !coloringDone.wait(10))
			throw "navigation/color priority test timed out";
		dispatcher.finish();
		if (priorityOrder.length != 2
			|| priorityOrder[0] != 882
			|| navigationTiming.queueMs < 0
			|| navigationTiming.analysisMs < 0
			|| navigationTiming.executionMs < navigationTiming.analysisMs)
			throw "navigation did not outrank coloring or report valid queue/analysis timing";
		if (Json.parse(Needed.present(cancelledResponse, "cancelledResponse")).error.code != -32800)
			throw "LSP did not cancel an active completion request";
		var foregroundService = new LanguageService("stdlib", null, true),
			foregroundProtocol = LspProtocol.over(foregroundService),
			foregroundResponse:Null<String> = null,
			foregroundDone = new sys.thread.Lock(),
			foregroundDispatcher = new LspDispatcher(foregroundProtocol, response -> {
				var parsed:Dynamic = Json.parse(response);
				if (parsed.id == 89) {
					foregroundResponse = response;
					foregroundDone.release();
				}
			}, 4, 5000);
		foregroundDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		foregroundDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 89,
			method: "textDocument/completion",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.length}}
		}));
		foregroundDone.wait();
		foregroundDispatcher.finish();
		var foregroundCompletion:Dynamic = Json.parse(Needed.present(foregroundResponse, "foregroundResponse")),
			foregroundHasMain = false;
		for (item in cast(foregroundCompletion.result.items, Array<Dynamic>))
			if (item.label == "main")
				foregroundHasMain = true;
		if (!foregroundHasMain || foregroundProtocol.lastForegroundAnalysisMs < 0)
			throw "first-open completion did not demand a current semantic snapshot";
		var interruptedService = new CancellableBlockingDiagnosticLanguageService("stdlib"),
			interruptedProtocol = LspProtocol.over(interruptedService),
			interruptedCompletion:Dynamic = null,
			resumedDiagnostics = new sys.thread.Lock(),
			interruptedDone = new sys.thread.Lock();
		interruptedService.block = true;
		var interruptedDispatcher = new LspDispatcher(interruptedProtocol, response -> {
			var parsed:Dynamic = Json.parse(response);
			if (parsed.id == 883) {
				interruptedCompletion = parsed;
				interruptedDone.release();
			}
			if (parsed.method == "textDocument/publishDiagnostics")
				resumedDiagnostics.release();
		}, 4, 20);
		function edit(version:Int, method:String):Void
			interruptedDispatcher.dispatch(Json.stringify({
				jsonrpc: "2.0",
				method: method,
				params: method == "textDocument/didOpen" ? {
					textDocument: {
						uri: uri,
						languageId: "haxe",
						version: version,
						text: source
					}
				} : {
					textDocument: {uri: uri, version: version},
					// Each version differs at its end, after every position the test asks about, so it is a real edit.
					contentChanges: [{text: source + [for (_ in 1...version) "\n"].join("")}]
				}
			}));
		edit(1, "textDocument/didOpen");
		if (!interruptedService.entered.wait(10))
			throw "background analysis did not start";
		// An edit cancels the background pass: its sources are stale.
		edit(2, "textDocument/didChange");
		if (!interruptedService.cancellationObserved.wait(10))
			throw "an edit did not cancel background diagnostics";
		if (!resumedDiagnostics.wait(10))
			throw "diagnostics did not resume after an edit cancelled them";
		// A request on a document the pass still has to analyse waits for the pass instead of cancelling it.
		interruptedService.cancelled = false;
		interruptedService.block = true;
		edit(3, "textDocument/didChange");
		if (!interruptedService.entered.wait(10))
			throw "background analysis did not start after the edit";
		interruptedDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 883,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.lastIndexOf("answer") + 3}
			}
		}));
		interruptedService.block = false;
		if (!interruptedDone.wait(10))
			throw "completion did not finish after joining background diagnostics";
		if (!interruptedService.blockedAnalysisFinished.wait(10))
			throw "the joined background pass did not finish";
		if (interruptedService.cancelled)
			throw "completion on a document the background pass analyses cancelled the pass";
		interruptedDispatcher.finish();
		var interruptedCompletionHasAnswer = false;
		if (interruptedCompletion != null && interruptedCompletion.result != null)
			for (item in cast(interruptedCompletion.result.items, Array<Dynamic>))
				if (item.label == "answer")
					interruptedCompletionHasAnswer = true;
		if (interruptedCompletion == null
			|| interruptedCompletion.result == null
			|| interruptedCompletion.error != null
			|| !interruptedCompletionHasAnswer)
			throw "completion did not return locals after joining background diagnostics";
		Sys.println("PASS: an edit cancels background diagnostics, a completion on the analysed document joins them");
		var otherInterruptedService = new CancellableBlockingDiagnosticLanguageService("stdlib"),
			otherInterruptedProtocol = LspProtocol.over(otherInterruptedService),
			otherInterruptedCompletion:Dynamic = null,
			otherResumedDiagnostics = new sys.thread.Lock(),
			otherInterruptedDone = new sys.thread.Lock(),
			otherUri = "file:///workspace/Other.hx",
			otherSource = "function other():Int return 1;";
		otherInterruptedProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		otherInterruptedService.block = true;
		var otherInterruptedDispatcher = new LspDispatcher(otherInterruptedProtocol, response -> {
			var parsed:Dynamic = Json.parse(response);
			if (parsed.id == 8831) {
				otherInterruptedCompletion = parsed;
				otherInterruptedDone.release();
			}
			if (parsed.method == "textDocument/publishDiagnostics" && parsed.params.uri == otherUri)
				otherResumedDiagnostics.release();
		}, 4, 20);
		otherInterruptedDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: otherUri,
					languageId: "haxe",
					version: 1,
					text: otherSource
				}
			}
		}));
		if (!otherInterruptedService.entered.wait(10))
			throw "background analysis on another file did not start";
		otherInterruptedDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 8831,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.lastIndexOf("answer") + 3}
			}
		}));
		if (!otherInterruptedService.cancellationObserved.wait(10))
			throw "completion did not cancel background diagnostics on another file";
		if (!otherInterruptedDone.wait(10))
			throw "completion did not finish after interrupting background diagnostics on another file";
		if (!otherResumedDiagnostics.wait(10))
			throw "completion interruption did not resume diagnostics on another file";
		otherInterruptedDispatcher.finish();
		var otherInterruptedCompletionHasAnswer = false;
		if (otherInterruptedCompletion != null && otherInterruptedCompletion.result != null)
			for (item in cast(otherInterruptedCompletion.result.items, Array<Dynamic>))
				if (item.label == "answer")
					otherInterruptedCompletionHasAnswer = true;
		if (otherInterruptedCompletion == null
			|| otherInterruptedCompletion.result == null
			|| otherInterruptedCompletion.error != null
			|| !otherInterruptedCompletionHasAnswer)
			throw "completion did not return locals after interrupting background diagnostics";
		Sys.println("PASS: foreground completion interrupts background diagnostics on another file and they resume afterward");
		var syntaxTokenService = new CountingDiagnosticLanguageService("stdlib"),
			syntaxTokenProtocol = LspProtocol.over(syntaxTokenService),
			syntaxTokenUri = "file:///workspace/SyntaxTokens.hx",
			syntaxTokenSource =
				'class SyntaxTokens { static function value():Int { var answer = 42; var wrong:String = "bad"; return answer; } }';
		syntaxTokenProtocol.enableDeferredDiagnostics();
		request(syntaxTokenProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 884,
			method: "initialize",
			params: {}
		}));
		syntaxTokenProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: syntaxTokenUri,
					version: 1,
					languageId: "haxe",
					text: syntaxTokenSource
				}
			}
		}));
		var syntaxTokens = request(syntaxTokenProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 885,
			method: "textDocument/semanticTokens/full",
			params: {
				textDocument: {uri: syntaxTokenUri}
			}
		}));
		if (syntaxTokens.result.data.length == 0 || syntaxTokenService.analyzeCalls != 1)
			throw "semantic tokens did not use the recovered current syntax snapshot";
		request(syntaxTokenProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 886,
			method: "textDocument/semanticTokens/full",
			params: {
				textDocument: {uri: syntaxTokenUri}
			}
		}));
		if (syntaxTokenService.analyzeCalls != 1)
			throw "repeated semantic tokens reanalyzed an unchanged broken document";
		Sys.println("PASS: semantic tokens reuse recovered syntax while diagnostics are deferred");
		var diagnosticService = new LanguageService("stdlib", null, true),
			diagnosticProtocol = LspProtocol.over(diagnosticService),
			choiceUri = "file:///workspace/shape/Choice.hx",
			consumerUri = "file:///workspace/shapeapp/Main.hx",
			choiceSource = "package workspace.shape; enum Choice { One; }",
			consumerSource =
				"package workspace.shapeapp; import workspace.shape.Choice; function read(value:Choice):Int return switch value { case Choice.One: 1; }; function main():Int return read(Choice.One);";
		diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: choiceUri,
					languageId: "haxe",
					version: 1,
					text: choiceSource
				}
			}
		}));
		diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: consumerUri,
					languageId: "haxe",
					version: 1,
					text: consumerSource
				}
			}
		}));
		var invalidated = diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: choiceUri, version: 2},
				contentChanges: [{text: "package workspace.shape; enum Choice { One; Two; }"}]
			}
		}));
		if (invalidated.length != 1)
			throw 'expected one dependent diagnostic publication, got ${invalidated.length}';
		var invalidatedMessage:Dynamic = Json.parse(invalidated[0]);
		if (invalidatedMessage.params.uri != consumerUri
			|| invalidatedMessage.params.version != 1
			|| invalidatedMessage.params.diagnostics.length == 0)
			throw "dependent enum change did not publish versioned consumer diagnostics";
		var recovered = diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: choiceUri, version: 3}, contentChanges: [{text: choiceSource}]}
		}));
		if (recovered.length != 1)
			throw "diagnostic recovery did not publish exactly one clearing notification";
		var recoveredMessage:Dynamic = Json.parse(recovered[0]);
		if (recoveredMessage.params.uri != consumerUri || recoveredMessage.params.diagnostics.length != 0)
			throw "diagnostic recovery did not clear the dependent module";
		var duplicate = diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: choiceUri, version: 4}, contentChanges: [{text: choiceSource}]}
		}));
		if (duplicate.length != 0)
			throw "unchanged diagnostics were published more than once";
		diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: consumerUri}}
		}));
		var closedDependent = diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: choiceUri, version: 5},
				contentChanges: [{text: "package workspace.shape; enum Choice { One; Two; }"}]
			}
		}));
		if (closedDependent.length != 0)
			throw "LSP published diagnostics for a closed file outside the workspace";
		var scheduledService = new LanguageService("stdlib", null, true),
			scheduledProtocol = LspProtocol.over(scheduledService),
			scheduledMessages:Array<String> = [],
			scheduledDiagnostics = new sys.thread.Lock(),
			scheduledDispatcher = new LspDispatcher(scheduledProtocol, response -> {
				scheduledMessages.push(response);
				var parsed:Dynamic = Json.parse(response);
				if (parsed.method == "textDocument/publishDiagnostics" && parsed.params.uri == consumerUri)
					scheduledDiagnostics.release();
			}, 16, 20);
		scheduledDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: choiceUri,
					languageId: "haxe",
					version: 1,
					text: choiceSource
				}
			}
		}));
		scheduledDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: consumerUri,
					languageId: "haxe",
					version: 1,
					text: consumerSource
				}
			}
		}));
		scheduledDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: choiceUri, version: 2},
				contentChanges: [{text: "package workspace.shape; enum Choice { One; Two; }"}]
			}
		}));
		scheduledDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 90,
			method: "textDocument/hover",
			params: {textDocument: {uri: consumerUri}, position: {line: 0, character: 10}}
		}));
		scheduledDiagnostics.wait();
		scheduledDispatcher.finish();
		var interactiveIndex = -1,
			diagnosticIndex = -1,
			latestChoiceVersion = -1,
			scheduledConsumerDiagnostics = -1;
		for (index in 0...scheduledMessages.length) {
			var parsed:Dynamic = Json.parse(scheduledMessages[index]);
			if (parsed.id == 90)
				interactiveIndex = index;
			if (parsed.method == "textDocument/publishDiagnostics") {
				if (parsed.params.uri == choiceUri)
					latestChoiceVersion = parsed.params.version;
				if (parsed.params.uri == consumerUri) {
					diagnosticIndex = index;
					scheduledConsumerDiagnostics = parsed.params.diagnostics.length;
				}
			}
		}
		if (interactiveIndex < 0 || diagnosticIndex <= interactiveIndex)
			throw "interactive LSP request was not prioritized over pending diagnostics";
		if (latestChoiceVersion != 2 || scheduledConsumerDiagnostics == 0
			|| scheduledProtocol.lastBackgroundAnalysisMs < 0)
			throw "debounced diagnostics did not publish only the latest document generation";
		var definition = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 3,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.lastIndexOf("answer") + 2}}
		}));
		if (definition.result == null || definition.result.uri != uri)
			throw "LSP definition did not return a location";
		var renamed = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 4,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.lastIndexOf("answer") + 2},
				newName: "result"
			}
		}));
		var documentChanges:Array<Dynamic> = renamed.result.documentChanges;
		if (documentChanges.length != 1
			|| documentChanges[0].textDocument.uri != uri
			|| documentChanges[0].textDocument.version != 1
			|| documentChanges[0].edits.length != 2)
			throw "LSP rename did not return a workspace edit";
		var staleChange = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: 1}, contentChanges: [{text: "invalid"}]}
		}));
		if (staleChange.length != 0)
			throw "LSP accepted an out-of-order document version";
		var state = Needed.present(service.compiler.modules.get("workspace.Main"), "workspace.Main");
		if (!state.units.irPending("workspace.Main.main"))
			throw 'Language analysis did not defer IR: pending=${[for (name in state.units.pendingNames()) name]}, typed=${[for (name in state.units.typedNames()) name]}';
		var build = service.compile("workspace.Main");
		state = Needed.present(service.compiler.modules.get("workspace.Main"), "workspace.Main");
		if (build.regenerated.indexOf("workspace.Main.main") < 0
			|| Needed.present(state, "state").units.irPending("workspace.Main.main"))
			throw 'Runtime build did not lower deferred IR: regenerated=${build.regenerated}, pending=${[for (name in Needed.present(state, "state").units.pendingNames()) name]}';
		var broken = "function main(:Int { return 0; }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: 2}, contentChanges: [{text: broken}]}
		}));
		var staleRename = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 5,
			method: "textDocument/rename",
			params: {textDocument: {uri: uri}, position: {line: 0, character: 10}, newName: "other"}
		}));
		if (staleRename.length != 1 || Json.parse(staleRename[0]).error.code != -32801)
			throw "LSP rename did not reject a stale semantic snapshot";
		var deltaProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			deltaUri = "file:///workspace/Delta.hx",
			deltaSource =
				"function main():Int { var a:Dynamic = 1; var b:Dynamic = 2; var c:Dynamic = 3; var d:Dynamic = 4; var e:Dynamic = 5; return 0; }";
		request(deltaProtocol, '{"jsonrpc":"2.0","id":80,"method":"initialize","params":{}}');
		deltaProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: deltaUri,
					languageId: "haxe",
					version: 1,
					text: deltaSource
				}
			}
		}));
		var firstTokens = request(deltaProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 81,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: deltaUri}}
		})),
			unchangedDelta = request(deltaProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 82,
				method: "textDocument/semanticTokens/full/delta",
				params: {textDocument: {uri: deltaUri}, previousResultId: firstTokens.result.resultId}
			}));
		if (unchangedDelta.result.edits.length != 0)
			throw "unchanged semantic tokens produced a non-empty delta";
		var changedDeltaSource = StringTools.replace(deltaSource, "= 3", "= \"three\"");
		deltaProtocol.handle(documentChangeMessage(deltaUri, 2, changedDeltaSource));
		var changedDelta = request(deltaProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 83,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: deltaUri}, previousResultId: unchangedDelta.result.resultId}
		})),
			changedFull = request(deltaProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 84,
				method: "textDocument/semanticTokens/full",
				params: {textDocument: {uri: deltaUri}}
			}));
		if (!Reflect.hasField(changedDelta.result, "edits")
			|| changedDelta.result.edits.length != 1
			|| !sameInts(applySemanticEdits(firstTokens.result.data, changedDelta.result.edits),
			changedFull.result.data))
			throw "semantic token delta did not reconstruct the current full token stream";
		var unknownHistory = request(deltaProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 85,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: deltaUri}, previousResultId: "unknown"}
		}));
		if (!Reflect.hasField(unknownHistory.result, "data"))
			throw "unknown semantic token history did not fall back to a full result";
		var diagnosticProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			diagnosticUri = "file:///workspace/PullDiagnostic.hx",
			diagnosticSource = "function main():Int return 0;";
		request(diagnosticProtocol, '{"jsonrpc":"2.0","id":86,"method":"initialize","params":{}}');
		diagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: diagnosticUri,
					languageId: "haxe",
					version: 1,
					text: diagnosticSource
				}
			}
		}));
		var firstDiagnostics = request(diagnosticProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 87,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: diagnosticUri}}
		})),
			unchangedDiagnostics = request(diagnosticProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 88,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: diagnosticUri}, previousResultId: firstDiagnostics.result.resultId}
			}));
		if (firstDiagnostics.result.kind != "full"
			|| firstDiagnostics.result.items.length != 0
			|| unchangedDiagnostics.result.kind != "unchanged"
			|| unchangedDiagnostics.result.resultId != firstDiagnostics.result.resultId)
			throw "document pull diagnostics did not reuse an unchanged result";
		diagnosticProtocol.handle(documentChangeMessage(diagnosticUri, 2, "function main():String return \"broken"));
		var changedDiagnostics = request(diagnosticProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 89,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: diagnosticUri}, previousResultId: firstDiagnostics.result.resultId}
		}));
		if (changedDiagnostics.result.kind != "full"
			|| changedDiagnostics.result.resultId == firstDiagnostics.result.resultId
			|| changedDiagnostics.result.items.length != 1
			|| changedDiagnostics.result.items[0].code != "E0001")
			throw "document pull diagnostics did not invalidate after an edit";
		var blockingDiagnosticService = new BlockingDiagnosticLanguageService("stdlib"),
			blockingDiagnosticProtocol = LspProtocol.over(blockingDiagnosticService),
			workspaceCancellation:Null<String> = null,
			workspaceCancellationDone = new sys.thread.Lock();
		request(blockingDiagnosticProtocol, '{"jsonrpc":"2.0","id":891,"method":"initialize","params":{}}');
		blockingDiagnosticProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: diagnosticUri,
					languageId: "haxe",
					version: 1,
					text: diagnosticSource
				}
			}
		}));
		blockingDiagnosticService.block = true;
		var diagnosticDispatcher = new LspDispatcher(blockingDiagnosticProtocol, response -> {
			var parsed:Dynamic = Json.parse(response);
			if (parsed.id == 892) {
				workspaceCancellation = response;
				workspaceCancellationDone.release();
			}
		}, 4);
		diagnosticDispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: 892,
			method: "workspace/diagnostic",
			params: {previousResultIds: []}
		}));
		blockingDiagnosticService.entered.wait();
		diagnosticDispatcher.dispatch('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":892}}');
		blockingDiagnosticService.resume.release();
		workspaceCancellationDone.wait();
		diagnosticDispatcher.finish();
		if (Json.parse(Needed.present(workspaceCancellation, "workspaceCancellation")).error.code != -32800)
			throw "workspace pull diagnostics did not honor cancellation";
		var incrementalProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			incrementalUri = "file:///workspace/ProtocolIncremental.hx",
			incrementalSource = "function main():Int return 1;";
		request(incrementalProtocol, '{"jsonrpc":"2.0","id":8921,"method":"initialize","params":{}}');
		incrementalProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: incrementalUri,
					languageId: "haxe",
					version: 1,
					text: incrementalSource
				}
			}
		}));
		var numberOffset = incrementalSource.indexOf("1");
		incrementalProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: incrementalUri, version: 2},
				contentChanges: [
					{
						range: {start: {line: 0, character: numberOffset}, end: {line: 0, character: numberOffset + 1}},
						rangeLength: 1,
						text: "42"
					}
				]
			}
		}));
		var incrementallyUpdatedTokens = request(incrementalProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 8922,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: incrementalUri}}
		}));
		if (!hasSemanticToken(incrementallyUpdatedTokens.result.data, 0, numberOffset, 19, 0)
			|| semanticTokenLength(incrementallyUpdatedTokens.result.data, 0, numberOffset, 19) != 2)
			throw "incremental document change did not reach compiler-backed LSP queries";
		var formattingProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			formattingUri = "file:///workspace/Formatting.hx",
			formattingSource =
				"function main():Int {\nvar text = \"{ literal }\"; // }\nif (true) {\nreturn 42;   \n}\n}\n",
			formattingDocument = new LspDocument(formattingUri, "/workspace/Formatting.hx", 1, formattingSource);
		request(formattingProtocol, '{"jsonrpc":"2.0","id":8923,"method":"initialize","params":{}}');
		formattingProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: formattingUri,
					languageId: "haxe",
					version: 1,
					text: formattingSource
				}
			}
		}));
		var formattingResponse = request(formattingProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 8924,
			method: "textDocument/formatting",
			params: {textDocument: {uri: formattingUri}, options: {tabSize: 2, insertSpaces: true}}
		}));
		// The editor's options ask for two spaces, but the project setting decides (ProjectFormat): no haxeon.toml here, so tabs.
		if (formattingResponse.result.length != 1
			|| applyLspEdit(formattingDocument, formattingResponse.result[0]).indexOf("\n\t\treturn 42;\n") < 0)
			throw "LSP document formatting did not map the compiler edit";
		var rangeFormattingResponse = request(formattingProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 8925,
			method: "textDocument/rangeFormatting",
			params: {
				textDocument: {uri: formattingUri},
				options: {tabSize: 2, insertSpaces: true},
				range: {start: {line: 3, character: 0}, end: {line: 4, character: 0}}
			}
		})),
			rangeFormattedSource = applyLspEdit(formattingDocument, rangeFormattingResponse.result[0]);
		if (rangeFormattedSource.indexOf("\nvar text") < 0 || rangeFormattedSource.indexOf("\n\t\treturn 42;\n") < 0)
			throw "LSP range formatting changed lines outside its requested range";
		var implementationProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			implementationUri = "file:///workspace/Implementation.hx",
			implementationSource =
				"interface Worker { function work():Int; } class First implements Worker { public function new() {} public function work():Int return 1; } class Second implements Worker { public function work():Int return 2; } function main():Int return new First().work();",
			implementationDocument = new LspDocument(implementationUri, "/workspace/Implementation.hx", 1,
				implementationSource);
		request(implementationProtocol, '{"jsonrpc":"2.0","id":893,"method":"initialize","params":{}}');
		implementationProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: implementationUri,
					languageId: "haxe",
					version: 1,
					text: implementationSource
				}
			}
		}));
		var implementationLocations = request(implementationProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 894,
			method: "textDocument/implementation",
			params: {
				textDocument: {uri: implementationUri},
				position: implementationDocument.position(ByteOffset.of(implementationSource.indexOf("Worker") + 2))
			}
		}));
		if (implementationLocations.result.length != 2 || implementationLocations.result[0].uri != implementationUri)
			throw "LSP implementation navigation did not map multiple compiler locations";
		var typeHierarchyProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			typeHierarchyUri = "file:///workspace/TypeHierarchy.hx",
			typeHierarchySource =
				"class Root {} interface Named {} class Branch extends Root implements Named {} class Leaf extends Branch {} function main():Int return 0;",
			typeHierarchyDocument = new LspDocument(typeHierarchyUri, "/workspace/TypeHierarchy.hx", 1,
				typeHierarchySource);
		request(typeHierarchyProtocol, '{"jsonrpc":"2.0","id":895,"method":"initialize","params":{}}');
		typeHierarchyProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: typeHierarchyUri,
					languageId: "haxe",
					version: 1,
					text: typeHierarchySource
				}
			}
		}));
		var preparedBranchType = request(typeHierarchyProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 896,
			method: "textDocument/prepareTypeHierarchy",
			params: {
				textDocument: {uri: typeHierarchyUri},
				position: typeHierarchyDocument.position(ByteOffset.of(typeHierarchySource.indexOf("Branch") + 2))
			}
		})),
			preparedRootType = request(typeHierarchyProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 897,
				method: "textDocument/prepareTypeHierarchy",
				params: {
					textDocument: {uri: typeHierarchyUri},
					position: typeHierarchyDocument.position(ByteOffset.of(typeHierarchySource.indexOf("Root") + 1))
				}
			}));
		if (preparedBranchType.result == null || preparedRootType.result == null)
			throw "LSP did not prepare type hierarchy items";
		var branchSupertypes = request(typeHierarchyProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 898,
			method: "typeHierarchy/supertypes",
			params: {item: preparedBranchType.result[0]}
		})),
			branchSubtypes = request(typeHierarchyProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 899,
				method: "typeHierarchy/subtypes",
				params: {item: preparedBranchType.result[0]}
			})),
			rootSubtypes = request(typeHierarchyProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 900,
				method: "typeHierarchy/subtypes",
				params: {item: preparedRootType.result[0]}
			}));
		if (branchSupertypes.result.length != 2
			|| branchSupertypes.result[0].name != "Named"
			|| branchSupertypes.result[1].name != "Root"
			|| branchSubtypes.result.length != 1
			|| branchSubtypes.result[0].name != "Leaf"
			|| rootSubtypes.result.length != 1
			|| rootSubtypes.result[0].name != "Branch")
			throw 'LSP type hierarchy did not map direct class and interface relationships: super=${Json.stringify(branchSupertypes.result)}, branch=${Json.stringify(branchSubtypes.result)}, root=${Json.stringify(rootSubtypes.result)}';
		if (protocol.handle('{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":999}}').length != 0)
			throw "LSP cancellation notification produced a response";
		var lifecycle = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			shutdown = lifecycle.handle('{"jsonrpc":"2.0","id":20,"method":"shutdown"}');
		if (shutdown.length != 1 || Json.parse(shutdown[0]).result != null)
			throw "LSP shutdown did not return a null result";
		var afterShutdown = lifecycle.handle('{"jsonrpc":"2.0","id":21,"method":"textDocument/hover","params":{}}');
		if (afterShutdown.length != 1 || Json.parse(afterShutdown[0]).error.code != -32600)
			throw "LSP accepted a request after shutdown";
		if (lifecycle.handle('{"jsonrpc":"2.0","method":"exit"}').length != 0 || !lifecycle.shouldExit())
			throw "LSP exit lifecycle was not recorded";
		Sys.println("PASS: standard LSP adapter maps compiler language queries");
	}

	static function recoveredTypeNavigation():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///app/Holder.hx";
		service.update("left/Widget.hx", "package left; class Widget {}");
		service.update("right/Widget.hx", "package right; class Widget {}");
		var source =
			"package app; import left.Widget; import missing.Dependency; class Holder { final view:Widget; public function new(view:Widget) { this.view = view; } public function get():Widget return this.view; }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		for (offset in [
			source.indexOf("view:Widget") + 1,
			source.indexOf("= view") + 3,
			source.lastIndexOf("this.view") + 6,
			source.indexOf("get()") + 1
		]) {
			var response = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 8811,
				method: "textDocument/typeDefinition",
				params: {
					textDocument: {uri: uri},
					position: {line: 0, character: offset}
				}
			}));
			if (response.result == null || response.result.uri != "file://left/Widget.hx")
				throw "type navigation did not use the declared import during dependency failure: "
					+ Json.stringify(response);
		}
		var unknown = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 8812,
			method: "textDocument/typeDefinition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: 0}
			}
		}));
		// A missing import no longer fails the file: it is a diagnostic on the import, and the position names no type.
		var failure:Dynamic = Json.parse(unknown[0]);
		if (failure.error != null || failure.result != null)
			throw "type navigation on a declaration-free position of a file with a missing import: "
				+ Json.stringify(failure);
		var rename = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 8813,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.lastIndexOf("this.view") + 6},
				newName: "renamed"
			}
		}));
		var renameFailure:Dynamic = Json.parse(rename[0]);
		var renameMessage:String = renameFailure.error == null ? "" : renameFailure.error.message;
		if (renameFailure.error == null || renameMessage.indexOf("Missing module") < 0)
			throw "rename failure did not explain incomplete analysis";
		// Two imports with the same short name cannot safely identify a declaration.
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [
					{text: StringTools.replace(source, "import left.Widget;",
						"import left.Widget; import right.Widget;")}
				]
			}
		}));
		var ambiguous = service.typeDefinition("/app/Holder.hx",
			StringTools.replace(source, "import left.Widget;",
			"import left.Widget; import right.Widget;").lastIndexOf("this.view") + 6);
		if (ambiguous != null)
			throw "recovered type navigation guessed between ambiguous imports";
		var genericSource =
			"package app; import left.Widget; import missing.Dependency; class Holder { public function take<Widget>(value:Widget):Widget return value; }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 3},
				contentChanges: [{text: genericSource}]
			}
		}));
		if (service.typeDefinition("/app/Holder.hx", genericSource.lastIndexOf("value") + 1) != null)
			throw "recovered type navigation confused a generic parameter with an imported class";
		Sys.println("PASS: declared type navigation survives dependency errors, imports stay unambiguous and failures report their cause");
	}

	static function recoveredDefinitionNavigation():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/Active.hx";
		var source =
			"import missing.Dependency; class Active { final view:Int; public function new(view:Int) { this.view = view; } public function read():Int return this.view; }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		// A missing import is a diagnostic on the import; the rest of the file is typed.
		if (!service.isCurrent("/workspace/Active.hx"))
			throw "a missing dependency failed the analysis of the rest of the file";
		for (offset in [source.indexOf("this.view") + 6, source.lastIndexOf("this.view") + 6]) {
			var response = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 8801,
				method: "textDocument/definition",
				params: {
					textDocument: {uri: uri},
					position: {line: 0, character: offset}
				}
			}));
			if (response.error != null
				|| response.result == null
				|| response.result.uri != uri
				|| response.result.range.start.character != source.indexOf("view:Int"))
				throw "this.member navigation failed with a broken dependency: " + Json.stringify(response);
		}
		var local = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 8802,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: source.indexOf("= view") + 3}
			}
		}));
		if (local.result == null || local.result.range.start.character != source.indexOf("new(view") + 4)
			throw "recovered member lookup confused a shadowing parameter with the field";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: "\n\n" + source}]
			}
		}));
		var moved = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 8803,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 2, character: source.indexOf("this.view") + 6}
			}
		}));
		if (moved.result == null || moved.result.range.start.line != 2)
			throw "recovered navigation reused pre-edit declaration spans";
		var renameResponses = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 8804,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 2, character: source.indexOf("this.view") + 6},
				newName: "renamed"
			}
		}));
		var rename:Dynamic = Json.parse(renameResponses[0]);
		if (rename.error == null || rename.error.code != -32801)
			throw "navigation fallback weakened rename freshness protection";
		Sys.println("PASS: current recovered this.member definitions, shadowing and edits with broken dependencies; rename remains protected");
	}

	/**
	 * Fixing a dependency while diagnostics are deferred advances `inputRevision`, so a previously failed dependent
	 * re-analyses on the next request instead of being skipped as having current syntax.
	 */
	static function dependencyFixInvalidatesFailedCache():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			depUri = "file:///workspace/dep/Dep.hx",
			mainUri = "file:///workspace/dep/UseDep.hx",
			brokenDep = "package workspace.dep; class Dep { public static function value():String return \"bad\"; }",
			fixedDep = "package workspace.dep; class Dep { public static function value():Int return 42; }",
			mainSource =
				"package workspace.dep; class UseDep { public static function read():Int { var n:Int = Dep.value(); return n; } }";
		protocol.enableDeferredDiagnostics();
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: depUri, languageId: "haxe", version: 1, text: brokenDep}}
		}));
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: mainUri, languageId: "haxe", version: 1, text: mainSource}}
		}));
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 9101,
			method: "textDocument/hover",
			params: {textDocument: {uri: mainUri}, position: {line: 0, character: mainSource.lastIndexOf("n;") + 1}}
		}));
		if (service.isCurrent("/workspace/dep/UseDep.hx"))
			throw "broken dependency unexpectedly produced a current dependent snapshot";
		protocol.handle(documentChangeMessage(depUri, 2, fixedDep));
		var recovered = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9102,
			method: "textDocument/hover",
			params: {textDocument: {uri: mainUri}, position: {line: 0, character: mainSource.lastIndexOf("n;") + 1}}
		}));
		if (!service.isCurrent("/workspace/dep/UseDep.hx") || recovered.result == null)
			throw "fixing a dependency did not invalidate the dependent's failed analysis cache";
		Sys.println("PASS: fixing a dependency invalidates a previously failed dependent under deferred diagnostics");
	}

	/** Import and using lines resolve via the compiler's typed index and real-AST fallback without hand-rolled lexing. */
	static function astBackedImportNavigation():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			helperUri = "file:///workspace/imp/Helper.hx",
			helperSource =
				"package workspace.imp;\nclass Helper {\n\tpublic static function answer():Int return 42;\n}\n",
			mainUri = "file:///workspace/imp/BrokenUser.hx",
			brokenSource =
				"package workspace.imp;\nimport workspace.imp.Helper as H;\nimport workspace.imp.Helper.answer;\nclass BrokenUser { function bad(:Int {} }\n",
			brokenDoc = new LspDocument(mainUri, "/workspace/imp/BrokenUser.hx", 1, brokenSource);
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: helperUri, languageId: "haxe", version: 1, text: helperSource}}
		}));
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: mainUri, languageId: "haxe", version: 1, text: brokenSource}}
		}));
		var aliasDef = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9110,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(brokenSource.indexOf("as H") + 3))
			}
		}));
		if (aliasDef.result == null || aliasDef.result.uri != helperUri || aliasDef.result.range.start.line != 1)
			throw "AST-backed import alias definition failed: " + Json.stringify(aliasDef);
		var memberDef = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9111,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(brokenSource.indexOf(".answer") + 2))
			}
		}));
		if (memberDef.result == null || memberDef.result.uri != helperUri || memberDef.result.range.start.line != 2)
			throw "AST-backed static import member definition failed: " + Json.stringify(memberDef);
		var memberHover = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9112,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(brokenSource.indexOf(".answer") + 2))
			}
		}));
		if (memberHover.result == null
			|| (memberHover.result.contents.value:String).indexOf("answer") < 0)
			throw "AST-backed import hover failed: " + Json.stringify(memberHover);
		Sys.println("PASS: AST-backed import definition and hover resolve aliases and static members even in broken files");
	}

	/** Two-project workspaces keep both compilers cached and isolate each project's sources. */
	static function scopedMultiConfigWorkspace():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-scoped-multi-"
			+ Std.random(0x7fffffff);
		try {
			sys.FileSystem.createDirectory(base + "/proj-a/src");
			sys.FileSystem.createDirectory(base + "/proj-b/src");
			sys.io.File.saveContent(base + "/proj-a/build.hxml", "-cp src\n-main AppA\n");
			sys.io.File.saveContent(base + "/proj-b/build.hxml", "-cp src\n-main AppB\n");
			var pathA = base + "/proj-a/src/AppA.hx",
				pathB = base + "/proj-b/src/AppB.hx",
				sourceA = "class AppA { public static function main():Int return 1; }",
				sourceB = "class AppB { public static function main():Int return 2; }";
			sys.io.File.saveContent(pathA, sourceA);
			sys.io.File.saveContent(pathB, sourceB);
			var service = new LanguageService("stdlib", null, true),
				protocol = LspProtocol.over(service);
			if (service.configurationCompilerLimit != 2)
				throw 'expected configurationCompilerLimit == 2, got ${service.configurationCompilerLimit}';
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 9120,
				method: "initialize",
				params: {
					workspaceFolders: [
						{uri: FileUri.fromPath(base + "/proj-a"), name: "proj-a"},
						{uri: FileUri.fromPath(base + "/proj-b"), name: "proj-b"}
					]
				}
			}));
			// The editor's compiler is given the active configuration and the sources only when it answers.
			if (service.compiler.modules.exists("AppA"))
				throw "the editor's compiler loaded sources before it answered";
			@:privateAccess protocol.localService();
			if (service.compiler.modules.exists("AppB"))
				throw "proj-a compiler was polluted with proj-b sources";
			if (protocol.project.configurationFor("") != null)
				throw "empty-path configurationFor matched a project in a multi-config workspace";
			var wsDiag = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 9121,
				method: "workspace/diagnostic",
				params: {previousResultIds: []}
			}));
			var uris = [for (item in cast(wsDiag.result.items, Array<Dynamic>)) Std.string(item.uri)];
			if (uris.indexOf(FileUri.fromPath(pathA)) < 0 || uris.indexOf(FileUri.fromPath(pathB)) < 0)
				throw "multi-config workspace/diagnostic omitted a project's module: " + uris;
			@:privateAccess protocol.localService();
			if (!service.compiler.modules.exists("AppA") || service.compiler.modules.exists("AppB"))
				throw "multi-config workspace/diagnostic did not restore the user's active configuration";
		} catch (failure:Dynamic) {
			FileTree.remove(base);
			throw failure;
		}
		FileTree.remove(base);
		Sys.println("PASS: two-project workspaces scope sources per configuration and restore active configuration");
	}

	/** Loose unconfigured workspaces build their implicit SDK configuration purely in memory without touching TEMP. */
	static function inMemoryImplicitSdkConfiguration():Void {
		var tempRoot = Sys.getEnv("TEMP") ?? Sys.getEnv("TMP") ?? Sys.getEnv("TMPDIR") ?? "/tmp",
			base = haxe.io.Path.normalize(sys.FileSystem.fullPath(tempRoot)) + "/lsp-implicit-sdk-"
				+ Std.random(0x7fffffff);
		try {
			sys.FileSystem.createDirectory(base + "/loose");
			sys.FileSystem.createDirectory(base + "/sdk/packages/demo/src/demo");
			sys.io.File.saveContent(base + "/sdk/packages/demo/haxeon.toml",
				'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n');
			sys.io.File.saveContent(base + "/sdk/packages/demo/src/demo/Thing.hx",
				"package demo; class Thing { public static function ok():Int return 7; }");
			var loosePath = base + "/loose/Main.hx",
				looseUri = FileUri.fromPath(loosePath),
				looseSource = "import demo.Thing; class Main { public static function main():Int return Thing.ok(); }";
			sys.io.File.saveContent(loosePath, looseSource);
			var service = new LanguageService("stdlib", null, true),
				protocol = LspProtocol.over(service);
			protocol.project.bundledPackages = base + "/sdk/packages";
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 9130,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base + "/loose")}
			}));
			var implicit = protocol.project.implicitConfiguration;
			if (implicit == null || implicit.file.indexOf("haxeon-lsp-implicit") >= 0
				|| sys.FileSystem.exists(implicit.file))
				throw "implicit SDK configuration was missing or wrote a manifest to disk";
			protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: looseUri, languageId: "haxe", version: 1, text: looseSource}}
			}));
			if (!service.isCurrent(protocol.project.compilerPath(loosePath)))
				throw "in-memory implicit SDK configuration did not resolve bundled package";
		} catch (failure:Dynamic) {
			FileTree.remove(base);
			throw failure;
		}
		FileTree.remove(base);
		Sys.println("PASS: loose-file implicit SDK configuration resolves bundled packages purely in memory");
	}

	/** Rename refuses when another loaded workspace module has a tolerated unresolved name that could hide a use. */
	static function workspaceRenameRequiresResolved():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			cleanUri = "file:///workspace/ren/Clean.hx",
			cleanSource = "package workspace.ren; class Clean { public static function target():Int return 1; }",
			unresolvedUri = "file:///workspace/ren/Unresolved.hx",
			unresolvedSource =
				"package workspace.ren; import missing.Gone; class Unresolved { public static function call():Int return Clean.target(); }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: cleanUri, languageId: "haxe", version: 1, text: cleanSource}}
		}));
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: unresolvedUri, languageId: "haxe", version: 1, text: unresolvedSource}}
		}));
		var renameResponses = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 9140,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: cleanUri},
				position: {line: 0, character: cleanSource.indexOf("target") + 2},
				newName: "renamedTarget"
			}
		}));
		var rename:Dynamic = Json.parse(renameResponses[0]);
		if (rename.error == null || rename.error.code != -32801)
			throw "rename proceeded despite an unresolved name in another workspace module: " + renameResponses[0];
		Sys.println("PASS: rename refuses when another workspace module has a tolerated unresolved name");
	}

	static function hoverOnToleratedUnresolvedTypes():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/Foo.hx",
			source = "class Foo extends MissingBase { public function bar(x:UnknownType):Int return 1; }";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var classHover = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9150,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.indexOf("Foo") + 1}}
		}));
		if (classHover.result == null)
			throw "hover on class with tolerated missing supertype returned null: " + Json.stringify(classHover);
		var methodHover = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9151,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: source.indexOf("bar") + 1}}
		}));
		if (methodHover.result == null)
			throw "hover on method with tolerated unresolved parameter type returned null: "
				+ Json.stringify(methodHover);
		Sys.println("PASS: hover on declarations with tolerated unresolved types succeeds without internal error");
	}

	/**
	 * Closed-file range conversions reuse `ModuleState.source` directly and must produce exact UTF-16 positions across
	 * CRLF line endings, multi-byte BMP characters, non-BMP surrogate pairs, and repeated lookups.
	 */
	static function closedFileSourcePositions():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-closed-positions-"
			+ Std.random(0x7fffffff);
		try {
			closedFileSourcePositionsAt(base);
		} catch (failure:Dynamic) {
			FileTree.remove(base);
			throw failure;
		}
		FileTree.remove(base);
	}

	static function closedFileSourcePositionsAt(base:String):Void {
		var openPath = base + "/src/OpenEntry.hx",
			closedPath = base + "/src/ClosedTarget.hx",
			openUri = FileUri.fromPath(openPath),
			closedUri = FileUri.fromPath(closedPath),
			openSource =
				"class OpenEntry {\n\tpublic static function entry():Int return ClosedTarget.target();\n\tpublic static function main():Int return entry();\n}\n",
			closedSource =
				"class ClosedTarget {\r\n"
				+ "\t/* caf\u00e9 😀 */ public static function target():Int return 1;\r\n"
				+ "\t/* caf\u00e9 😀 */ public static function invoke():Int return OpenEntry.entry() + OpenEntry.entry();\r\n"
				+ "}\r\n";
		sys.FileSystem.createDirectory(base + "/src");
		sys.io.File.saveContent(base + "/haxeon.toml",
			'version = 1\nentry = "OpenEntry"\nsourceRoots = ["src"]\n\n[package]\nname = "closedpos"\n');
		sys.io.File.saveContent(openPath, openSource);
		sys.io.File.saveContent(closedPath, closedSource);
		var closedDoc = new LspDocument(closedUri, closedPath, 0, closedSource),
			openDoc = new LspDocument(openUri, openPath, 1, openSource);
		function sliceDoc(doc:LspDocument, range:Dynamic):String {
			var start = doc.offset(range.start.line, range.start.character),
				end = doc.offset(range.end.line, range.end.character);
			return doc.snapshot.slice(start.toInt(), end.toInt());
		}
		function sliceClosed(range:Dynamic):String
			return sliceDoc(closedDoc, range);
		if (closedDoc.snapshot.slice(closedDoc.offset(1, 38).toInt(), closedDoc.offset(1, 44).toInt()) != "target"
			|| closedDoc.snapshot.slice(closedDoc.offset(2, 68).toInt(), closedDoc.offset(2, 73).toInt()) != "entry"
			|| closedDoc.snapshot.slice(closedDoc.offset(2, 88).toInt(), closedDoc.offset(2, 93).toInt()) != "entry"
			|| openDoc.snapshot.slice(openDoc.offset(1, 56).toInt(), openDoc.offset(1, 62).toInt()) != "target")
			throw "closed-file UTF-16/CRLF reference oracle columns are inconsistent";
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9200,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base)}
		}));
		// Repeated workspaceSymbol/resolve lookups against an unopened CRLF + non-ASCII + surrogate-pair file.
		var symbols = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9201,
			method: "workspace/symbol",
			params: {query: "target"}
		}));
		var targetSymbol:Dynamic = null;
		for (symbol in cast(symbols.result, Array<Dynamic>))
			if (symbol.name == "target")
				targetSymbol = symbol;
		if (targetSymbol == null)
			throw "workspace/symbol did not find ClosedTarget.target: " + Json.stringify(symbols.result);
		var resolvedFirst = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9202,
			method: "workspaceSymbol/resolve",
			params: targetSymbol
		})),
			resolvedSecond = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 9203,
				method: "workspaceSymbol/resolve",
				params: targetSymbol
			})),
			resolvedRange = resolvedFirst.result.location.range,
			resolvedSlice = sliceClosed(resolvedRange);
		if (Paths.key(FileUri.toPath(resolvedFirst.result.location.uri)) != Paths.key(closedPath)
			|| resolvedRange.start.line != 1
			|| resolvedRange.end.line != 1
			|| !((resolvedSlice == "target" && resolvedRange.start.character == 38 && resolvedRange.end.character == 44)
			|| (StringTools.startsWith(resolvedSlice, "function target")
			&& resolvedRange.start.character == 29))
			|| Json.stringify(resolvedSecond.result.location) != Json.stringify(resolvedFirst.result.location))
			throw "workspaceSymbol/resolve returned wrong closed-file UTF-16/CRLF range: "
				+ Json.stringify(resolvedFirst.result) + " slice=" + resolvedSlice;
		// Open only OpenEntry.hx; ClosedTarget.hx stays closed for definition, references, call hierarchy, and rename.
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: openUri,
					languageId: "haxe",
					version: 1,
					text: openSource
				}
			}
		}));
		var definition = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9204,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(openSource.indexOf("target") + 2))
			}
		}));
		var definitionRange = definition.result.range,
			definitionSlice = sliceClosed(definitionRange);
		if (Paths.key(FileUri.toPath(definition.result.uri)) != Paths.key(closedPath)
			|| definitionRange.start.line != 1
			|| !((definitionSlice == "target" && definitionRange.start.character == 38
			&& definitionRange.end.character == 44)
			|| (StringTools.startsWith(definitionSlice, "function target")
			&& definitionRange.start.character == 29)))
			throw "textDocument/definition returned wrong closed-file UTF-16/CRLF range: "
				+ Json.stringify(definition.result) + " slice=" + definitionSlice;
		var prepared = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9205,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(openSource.indexOf("entry") + 2))
			}
		}));
		if (prepared.result == null || prepared.result.length != 1)
			throw "prepareCallHierarchy did not return OpenEntry.entry";
		var incomingFirst = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9206,
			method: "callHierarchy/incomingCalls",
			params: {item: prepared.result[0]}
		})),
			incomingSecond = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 9207,
				method: "callHierarchy/incomingCalls",
				params: {item: prepared.result[0]}
			}));
		var closedIncoming:Dynamic = null;
		for (entry in cast(incomingFirst.result, Array<Dynamic>))
			if (Paths.key(FileUri.toPath(entry.from.uri)) == Paths.key(closedPath) && entry.from.name == "invoke")
				closedIncoming = entry;
		if (closedIncoming == null
			|| closedIncoming.from.range.start.line != 2
			|| closedIncoming.fromRanges.length != 2
			|| Json.stringify(incomingSecond.result) != Json.stringify(incomingFirst.result))
			throw "callHierarchy/incomingCalls returned inconsistent closed-file results: "
				+ Json.stringify(incomingFirst.result);
		var fromSlice = sliceClosed(closedIncoming.from.range),
			fromRanges:Array<Dynamic> = cast closedIncoming.fromRanges,
			firstCallSlice = sliceClosed(fromRanges[0]),
			secondCallSlice = sliceClosed(fromRanges[1]);
		if (!((fromSlice == "invoke" && closedIncoming.from.range.start.character == 38)
			|| (StringTools.startsWith(fromSlice, "function invoke")
			&& closedIncoming.from.range.start.character == 29))
			|| fromRanges[0].start.line != 2
			|| fromRanges[1].start.line != 2
			|| !((firstCallSlice == "OpenEntry.entry()" && fromRanges[0].start.character == 58)
			|| (firstCallSlice == "entry" && fromRanges[0].start.character == 68))
			|| !((secondCallSlice == "OpenEntry.entry()" && fromRanges[1].start.character == 78)
			|| (secondCallSlice == "entry" && fromRanges[1].start.character == 88)))
			throw "callHierarchy/incomingCalls returned wrong closed-file UTF-16/CRLF fromRanges: "
				+ Json.stringify(fromRanges) + ' slices=[$firstCallSlice, $secondCallSlice]';
		// Cross-file callHierarchy/outgoingCalls: open OpenEntry.entry -> closed ClosedTarget.target.
		var openOutgoing = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9210,
			method: "callHierarchy/outgoingCalls",
			params: {item: prepared.result[0]}
		}));
		var openToClosed:Dynamic = null;
		for (entry in cast(openOutgoing.result, Array<Dynamic>))
			if (Paths.key(FileUri.toPath(entry.to.uri)) == Paths.key(closedPath) && entry.to.name == "target")
				openToClosed = entry;
		if (openToClosed == null || openToClosed.to.range.start.line != 1 || openToClosed.fromRanges.length != 1)
			throw "callHierarchy/outgoingCalls (open->closed) returned unexpected result: "
				+ Json.stringify(openOutgoing.result);
		var openToClosedToSlice = sliceClosed(openToClosed.to.range),
			openToClosedRanges:Array<Dynamic> = cast openToClosed.fromRanges,
			openCallSlice = sliceDoc(openDoc, openToClosedRanges[0]);
		if (!((openToClosedToSlice == "target" && openToClosed.to.range.start.character == 38)
			|| (StringTools.startsWith(openToClosedToSlice, "function target")
			&& openToClosed.to.range.start.character == 29))
			|| openToClosedRanges[0].start.line != 1
			|| !((openCallSlice == "target" && openToClosedRanges[0].start.character == 56
			&& openToClosedRanges[0].end.character == 62)
			|| (openCallSlice == "ClosedTarget.target()" && openToClosedRanges[0].start.character == 43)))
			throw "callHierarchy/outgoingCalls (open->closed) returned wrong caller/callee ranges: "
				+ Json.stringify(openToClosed) + ' toSlice=$openToClosedToSlice callSlice=$openCallSlice';
		// Cross-file callHierarchy/outgoingCalls: closed ClosedTarget.invoke -> open OpenEntry.entry.
		var closedOutgoing = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9211,
			method: "callHierarchy/outgoingCalls",
			params: {item: closedIncoming.from}
		}));
		var closedToOpen:Dynamic = null;
		for (entry in cast(closedOutgoing.result, Array<Dynamic>))
			if (Paths.key(FileUri.toPath(entry.to.uri)) == Paths.key(openPath) && entry.to.name == "entry")
				closedToOpen = entry;
		if (closedToOpen == null || closedToOpen.to.range.start.line != 1 || closedToOpen.fromRanges.length != 2)
			throw "callHierarchy/outgoingCalls (closed->open) returned unexpected result: "
				+ Json.stringify(closedOutgoing.result);
		var closedOutRanges:Array<Dynamic> = cast closedToOpen.fromRanges,
			closedOutFirst = sliceClosed(closedOutRanges[0]),
			closedOutSecond = sliceClosed(closedOutRanges[1]);
		if (closedOutRanges[0].start.line != 2
			|| closedOutRanges[1].start.line != 2
			|| !((closedOutFirst == "OpenEntry.entry()" && closedOutRanges[0].start.character == 58)
			|| (closedOutFirst == "entry" && closedOutRanges[0].start.character == 68
			&& closedOutRanges[0].end.character == 73))
			|| !((closedOutSecond == "OpenEntry.entry()" && closedOutRanges[1].start.character == 78)
			|| (closedOutSecond == "entry" && closedOutRanges[1].start.character == 88
			&& closedOutRanges[1].end.character == 93)))
			throw "callHierarchy/outgoingCalls (closed->open) returned wrong closed-file UTF-16/CRLF fromRanges: "
				+ Json.stringify(closedOutRanges) + ' slices=[$closedOutFirst, $closedOutSecond]';
		var references = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9208,
			method: "textDocument/references",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(openSource.indexOf("entry") + 2)),
				context: {includeDeclaration: true}
			}
		}));
		var closedReferences:Array<Dynamic> = [
			for (location in cast(references.result, Array<Dynamic>))
				if (Paths.key(FileUri.toPath(location.uri)) == Paths.key(closedPath)) location
		];
		closedReferences.sort((left,
			right) -> Std.int(left.range.start.character) - Std.int(right.range.start.character));
		if (closedReferences.length != 2
			|| closedReferences[0].range.start.line != 2
			|| closedReferences[0].range.start.character != 68
			|| closedReferences[0].range.end.character != 73
			|| sliceClosed(closedReferences[0].range) != "entry"
			|| closedReferences[1].range.start.line != 2
			|| closedReferences[1].range.start.character != 88
			|| closedReferences[1].range.end.character != 93
			|| sliceClosed(closedReferences[1].range) != "entry")
			throw "textDocument/references returned wrong closed-file UTF-16/CRLF ranges: "
				+ Json.stringify(closedReferences);
		var renamed = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 9209,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(openSource.indexOf("entry") + 2)),
				newName: "renamedEntry"
			}
		}));
		var openChange:Dynamic = null, closedChange:Dynamic = null;
		for (change in cast(renamed.result.documentChanges, Array<Dynamic>)) {
			var changeKey = Paths.key(FileUri.toPath(change.textDocument.uri));
			if (changeKey == Paths.key(openPath))
				openChange = change;
			else if (changeKey == Paths.key(closedPath))
				closedChange = change;
		}
		if (openChange == null || openChange.textDocument.version != 1 || closedChange == null
			|| closedChange.textDocument.version != null)
			throw "textDocument/rename did not preserve open version and null closed version: "
				+ Json.stringify(renamed.result.documentChanges);
		var closedEdits:Array<Dynamic> = cast closedChange.edits;
		closedEdits.sort((left, right) -> Std.int(left.range.start.character) - Std.int(right.range.start.character));
		if (closedEdits.length != 2
			|| closedEdits[0].range.start.line != 2
			|| closedEdits[0].range.start.character != 68
			|| closedEdits[0].range.end.character != 73
			|| sliceClosed(closedEdits[0].range) != "entry"
			|| closedEdits[1].range.start.line != 2
			|| closedEdits[1].range.start.character != 88
			|| closedEdits[1].range.end.character != 93
			|| sliceClosed(closedEdits[1].range) != "entry")
			throw "textDocument/rename returned wrong closed-file UTF-16/CRLF edit ranges: "
				+ Json.stringify(closedEdits);
		Sys.println("PASS: closed-file LSP lookups reuse SourceFile with exact UTF-16 and CRLF positions");
	}

	/** `file:` URIs are percent-encoded, never form-encoded: a `+` in a path is a plus. */
	static function fileUris():Void {
		if (Sys.systemName() == "Windows")
			return;
		for (check in [
			{uri: "file:///work/c++/Main.hx", path: "/work/c++/Main.hx"},
			{uri: "file:///work/c%2B%2B/My%20Main.hx", path: "/work/c++/My Main.hx"},
			{uri: "file://localhost/work/Main.hx", path: "/work/Main.hx"},
			{uri: "file:///work/caf%C3%A9/100%.hx", path: "/work/caf\u00e9/100%.hx"}
		])
			if (FileUri.toPath(check.uri) != check.path)
				throw 'file URI ${check.uri} read as ${FileUri.toPath(check.uri)}';
		var path = "/work/c++/My Main#1?.hx";
		if (FileUri.fromPath(path) != "file:///work/c%2B%2B/My%20Main%231%3F.hx"
			|| FileUri.toPath(FileUri.fromPath(path)) != path)
			throw 'path $path written as ${FileUri.fromPath(path)}';
		Sys.println("PASS: file URIs decode percent escapes only and round-trip paths");
	}

	/** `Paths.normalize` preserves UNC/device prefixes and collapses drive-relative dots; `keyContains` rejects empty roots. */
	static function pathsNormalization():Void {
		for (check in [
			{input: "\\\\server\\share\\src\\Main.hx", expected: "//server/share/src/Main.hx"},
			{input: "//server/share/src/Main.hx", expected: "//server/share/src/Main.hx"},
			{input: "\\\\server\\share\\a\\..\\b\\Main.hx", expected: "//server/share/b/Main.hx"},
			{
				input: "\\\\wsl.localhost\\Ubuntu\\home\\user\\Main.hx",
				expected: "//wsl.localhost/Ubuntu/home/user/Main.hx"
			},
			{input: "\\\\?\\C:\\work\\a\\..\\Main.hx", expected: "//?/C:/work/Main.hx"},
			{input: "\\\\.\\pipe\\haxeon", expected: "//./pipe/haxeon"},
			{input: "\\\\.\\C:\\a\\..\\b", expected: "//./C:/b"},
			{input: "///root/a//b/", expected: "/root/a/b"},
			{input: "C:./foo", expected: "C:foo"},
			{input: "C:.", expected: "C:"},
			{input: "C:a/../foo", expected: "C:foo"},
			{input: "C:a/./b", expected: "C:a/b"}
		])
			if (Paths.normalize(check.input) != check.expected)
				throw 'Paths.normalize(${check.input}) returned ${Paths.normalize(check.input)}, expected ${check.expected}';
		if (Paths.keyContains("", "/foo")
			|| Paths.keyContains("", "foo")
			|| !Paths.keyContains("", "")
			|| !Paths.keyContains("/", "/foo")
			|| !Paths.keyContains("//server/share", "//server/share/Main.hx")
			|| Paths.keyContains("//server/share", "//server/share2/Main.hx"))
			throw "Paths.keyContains failed boundary checks";
		Sys.println("PASS: Paths normalizes UNC/device and drive-relative paths and rejects empty roots in keyContains");
	}

	/** Package discovery resolves symbolic links; a workspace opened through a link must still own its manifest sources. */
	static function linkedManifestWorkspace():Void {
		if (Sys.systemName() == "Windows")
			return;
		var target = sys.FileSystem.absolutePath("out/lsp-linked-workspace-target"),
			base = sys.FileSystem.absolutePath("out/lsp-linked-workspace");
		if (Sys.command("rm", ["-f", base]) != 0)
			throw "could not remove the previous workspace link";
		FileTree.remove(target);
		for (directory in [
			target,
			target + "/app",
			target + "/app/src",
			target + "/app/src/app",
			target + "/lib",
			target + "/lib/code"
		])
			sys.FileSystem.createDirectory(directory);
		if (Sys.command("ln", ["-s", target, base]) != 0)
			throw "could not link the workspace";
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "demo"\n\n[dependencies]\nhelper = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["code"]\n\n[package]\nname = "helper"\n');
		sys.io.File.saveContent(base + "/lib/code/Value.hx",
			"class Value { public static function answer():Int return 42; }");
		var mainPath = base + "/app/src/app/Main.hx",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(mainPath,
			"package app; class Main { public static function main():Int return Value.answer(); }");
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 851,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app"}
		}));
		if (protocol.project.configurations.length != 1
			|| protocol.project.compilerPath(mainPath) != "app/Main.hx"
			|| !protocol.project.hasDiskSource(mainPath)
			|| !protocol.project.hasDiskSource(base + "/lib/code/Value.hx"))
			throw "a manifest workspace opened through a symbolic link lost its sources";
		// A dependency's root is scoped to its package (scopeSourceRoots, on by default), as the build passes it, and its files are
		// the modules their package declarations name: `Value.hx` declares none, so it is `Value`, as the build names it.
		if (protocol.project.compilerPath(base + "/lib/code/Value.hx") != "Value.hx")
			throw 'a dependency module is named ${protocol.project.compilerPath(base + "/lib/code/Value.hx")}, not Value.hx';
		Sys.println("PASS: a manifest workspace opened through a symbolic link keeps its sources and dependencies");
	}

	/** The editor reports a use of another package's `internal` declaration as `haxeon check` does (E1031). */
	static function internalAcrossPackages():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-internal-" + Std.random(0x7fffffff);
		sys.FileSystem.createDirectory(base + "/app/src");
		sys.FileSystem.createDirectory(base + "/lib/src/lib");
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\nlib = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "lib"\n');
		sys.io.File.saveContent(base + "/lib/src/lib/Cache.hx",
			"package lib; internal class Cache { public static function size():Int return 1; }");
		var mainPath = base + "/app/src/Main.hx",
			uri = FileUri.fromPath(mainPath),
			source = "class Main { public static function main():Int return lib.Cache.size(); }",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			codes:Array<String> = [];
		sys.io.File.saveContent(mainPath, source);
		try {
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 881,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base + "/app")}
			}));
			for (raw in protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: uri, version: 1, languageId: "haxe", text: source}}
			}))) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					var diagnostics:Array<Dynamic> = message.params.diagnostics;
					codes = [for (diagnostic in diagnostics) Std.string(diagnostic.code)];
				}
			}
		} catch (error:Dynamic) {
			FileTree.remove(base);
			throw error;
		}
		FileTree.remove(base);
		if (codes.indexOf("E1031") < 0)
			throw 'a use of another package\'s internal class was not reported: $codes';
		Sys.println("PASS: the language server reports a use of another package's internal declaration");
	}

	/**
	 * A project that requires its documentation (`package.documentation`) has the editor report each undocumented public
	 * declaration of an open file as `haxeon check` does (E1032), and nothing once it is documented.
	 */
	static function documentedManifestWorkspace():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-documented-" + Std.random(0x7fffffff);
		sys.FileSystem.createDirectory(base + "/src");
		sys.io.File.saveContent(base + "/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\ndocumentation = "required"\n');
		var main =
			"/** The program. */ class Main { /** Runs it. */ public static function main():Int return Tool.answer(); }",
			undocumented = "/** A tool. */ class Tool { public static function answer():Int return 42; }",
			documented =
				"/** A tool. */ class Tool { /** The answer. */ public static function answer():Int return 42; }",
			toolPath = base + "/src/Tool.hx",
			uri = FileUri.fromPath(toolPath),
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(base + "/src/Main.hx", main);
		sys.io.File.saveContent(toolPath, undocumented);
		function codes(messages:Array<String>):Null<Array<String>> {
			var found:Null<Array<String>> = null;
			for (raw in messages) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					var diagnostics:Array<Dynamic> = message.params.diagnostics;
					found = [for (diagnostic in diagnostics) Std.string(diagnostic.code)];
				}
			}
			return found;
		}
		try {
			request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 871,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base)}
			}));
			var opened = codes(protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: uri, version: 1, languageId: "haxe", text: undocumented}}
			})));
			if (opened == null || opened.join(",") != "E1032")
				throw 'an undocumented method of a project that requires documentation was not reported: $opened';
			var changed = codes(protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didChange",
				params: {textDocument: {uri: uri, version: 2}, contentChanges: [{text: documented}]}
			})));
			if (changed == null || changed.length != 0)
				throw 'a documented file still reports: $changed';
		} catch (error:Dynamic) {
			FileTree.remove(base);
			throw error;
		}
		FileTree.remove(base);
		Sys.println("PASS: the language server reports an undocumented declaration of a project that requires documentation");
	}

	/**
	 * The editor resolves a project offline: a Git dependency that is not in the source cache is reported on the workspace, as
	 * something to install, and nothing is fetched.
	 */
	static function offlineManifestDependency():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-offline-" + Std.random(0x7fffffff),
			previousCache = Sys.getEnv("HAXEON_SOURCE_CACHE");
		sys.FileSystem.createDirectory(base + "/src");
		sys.io.File.saveContent(base + "/haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\ndep = { git = "https://example.invalid/dep.git", rev = "0123456789012345678901234567890123456789" }\n');
		sys.io.File.saveContent(base + "/src/Main.hx", "class Main { public static function main():Int return 0; }");
		Sys.putEnv("HAXEON_SOURCE_CACHE", base + "/cache");
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			messages:Array<String> = [];
		try {
			messages = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				id: 861,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base)}
			}));
		} catch (error:Dynamic) {
			Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
			FileTree.remove(base);
			throw error;
		}
		Sys.putEnv("HAXEON_SOURCE_CACHE", previousCache == null ? "" : previousCache);
		var reported = false;
		for (raw in messages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method != "window/showMessage")
				continue;
			var text:String = message.params.message;
			if (text.indexOf("not in the source cache") >= 0 && text.indexOf("haxeon install") >= 0)
				reported = true;
		}
		FileTree.remove(base);
		if (!reported || sys.FileSystem.exists(base + "/cache/git"))
			throw 'an uncached Git dependency was not reported offline: $messages';
		Sys.println("PASS: the language server resolves a project offline and reports a dependency to install");
	}

	/**
	 * Without a haxeon.toml, `build` and `out` are presumed to be outputs only in a project's own directory: here a class path
	 * that is the HXML's directory (an unconfigured workspace root is one too). Below a class path such as `-cp src` they are packages
	 * (this repository's src/build), and the outputs there are the targets the HXML names.
	 */
	static function hxmlOutputDirectories():Void {
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out")) + "/lsp-hxml-outputs-"
			+ Std.random(0x7fffffff);
		try {
			hxmlOutputDirectoriesAt(base);
		} catch (failure:Dynamic) {
			FileTree.remove(base);
			throw failure;
		}
		FileTree.remove(base);
	}

	static function hxmlOutputDirectoriesAt(base:String):Void {
		var files = [
			// A class path below the HXML: its build and out directories are packages, and the named target is skipped.
			"nested/build.hxml" => "-cp src\n-main app.Main\n-js src/www/app.js\n",
			"nested/src/app/Main.hx" => "package app; class Main { public static function main() {} }",
			"nested/src/build/Tool.hx" => "package build; class Tool {}",
			"nested/src/out/Writer.hx" => "package out; class Writer {}",
			"nested/src/www/Generated.hx" => "generated output",
			"nested/build/Stale.hx" => "outside the class path",
			// The HXML's own directory as class path: build and out are presumed outputs, and the named target is one too.
			"flat/flat.hxml" => "-cp .\n-main Flat\n-hl bin/app.hl\n",
			"flat/Flat.hx" => "class Flat { public static function main() {} }",
			"flat/build/Generated.hx" => "generated output",
			"flat/out/Generated.hx" => "generated output",
			"flat/bin/Generated.hx" => "generated output"
		];
		for (relative => text in files) {
			var path = base + "/" + relative;
			sys.FileSystem.createDirectory(haxe.io.Path.directory(path));
			sys.io.File.saveContent(path, text);
		}
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 811,
			method: "initialize",
			params: {workspaceFolders: [for (root in ["nested", "flat"]) {
				uri: FileUri.fromPath(base + "/" + root), name: root
			}]}
		}));
		var loaded = [
			"nested/src/app/Main.hx",
			"nested/src/build/Tool.hx",
			"nested/src/out/Writer.hx",
			"flat/Flat.hx"
		],
			skipped = [
				"nested/src/www/Generated.hx",
				"nested/build/Stale.hx",
				"flat/build/Generated.hx",
				"flat/out/Generated.hx",
				"flat/bin/Generated.hx"
			];
		for (relative in loaded)
			if (!protocol.project.hasDiskSource(base + "/" + relative))
				throw 'the workspace did not load the source $relative';
		for (relative in skipped)
			if (protocol.project.hasDiskSource(base + "/" + relative))
				throw 'the workspace loaded the output $relative';
		if (protocol.project.compilerPath(base + "/nested/src/build/Tool.hx") != "build/Tool.hx")
			throw "a build package below a class path is not a module of that class path";
		Sys.println("PASS: build and out are outputs only in a project's own directory, or where an HXML names its target");
	}

	static function haxeonManifestWorkspace():Void {
		// The `+` checks that workspace URIs are percent-decoded, not form-decoded (which reads it as a space).
		// Normalized: the server reports paths with forward slashes, and Windows gives fullPath with back ones.
		var base = haxe.io.Path.normalize(sys.FileSystem.fullPath("out"))
			+ "/lsp-haxeon-workspace+"
			+ Std.int(Date.now().getTime() / 1000)
			+ "-"
			+ Std.random(0x7fffffff);
		try {
			haxeonManifestWorkspaceAt(base);
		} catch (failure:Dynamic) {
			FileTree.remove(base);
			throw failure;
		}
		FileTree.remove(base);
	}

	static function haxeonManifestWorkspaceAt(base:String):Void {
		for (directory in [
			base,
			base + "/app",
			base + "/app/src",
			base + "/app/src/app",
			base + "/app/src/build",
			base + "/app/src/generated",
			base + "/lib",
			base + "/lib/code",
			base + "/lib/code/dep",
			base + "/lib/code/build"
		])
			sys.FileSystem.createDirectory(directory);
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\noutputDir = "src/generated"\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n\n[dependencies]\nhelper = { path = "../lib" }\n');
		sys.io.File.saveContent(base + "/lib/haxeon.toml",
			'version = 1\nsourceRoots = ["code"]\nsources = ["code/dep/Value.hx"]\nscopeSourceRoots = false\n\n[package]\nname = "helper"\n');
		// A package directory named build is source when the manifest names its output elsewhere, even beside listed sources.
		sys.io.File.saveContent(base + "/lib/code/build/Digest.hx", "package build; class Digest {} ");
		sys.io.File.saveContent(base + "/lib/code/dep/Value.hx",
			"package dep; class Value { public static function answer():Int return 42; }");
		sys.io.File.saveContent(base + "/app/src/build/BuildDiagnostic.hx", "package build; class BuildDiagnostic {} ");
		sys.io.File.saveContent(base + "/app/src/generated/Artifact.hx", "invalid generated output");
		var mainPath = base + "/app/src/app/Main.hx",
			uri = FileUri.fromPath(mainPath),
			source =
				"package app; import dep.Value; class Main { public static function main():Int { var answer = Value.answer(); return answer; } }",
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		sys.io.File.saveContent(mainPath, source);
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 801,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app"}
		}));
		if (protocol.project.configurations.length != 1
			|| protocol.project.compilerPath(mainPath) != "app/Main.hx"
			|| !protocol.project.hasDiskSource(base + "/lib/code/dep/Value.hx")
			|| !protocol.project.hasDiskSource(base + "/app/src/build/BuildDiagnostic.hx")
			|| !protocol.project.hasDiskSource(base + "/lib/code/build/Digest.hx")
			|| protocol.project.hasDiskSource(base + "/app/src/generated/Artifact.hx"))
			throw "haxeon.toml source roots and local package dependencies were not discovered";
		var broken = StringTools.replace(source, "var answer = Value.answer()", 'var answer:Int = "wrong"'),
			messages = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {
					textDocument: {
						uri: uri,
						version: 1,
						languageId: "haxe",
						text: broken
					}
				}
			})),
			foundDiagnostic = false;
		for (raw in messages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method == "textDocument/publishDiagnostics") {
				if (!StringTools.startsWith(FileUri.toPath(message.params.uri), base + "/"))
					throw "LSP published diagnostics for a file outside the workspace";
				if (message.params.uri == uri && message.params.diagnostics.length > 0)
					foundDiagnostic = true;
			}
		}
		if (!foundDiagnostic)
			throw "manifest-backed document did not diagnose a type error";
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: source}]
			}
		}));
		var symbols = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 802,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: uri}}
		}));
		if (symbols.error != null || symbols.result.length == 0)
			throw "manifest-backed symbols did not recover after a fix";
		for (roots in [
			[base + "/app/src/app"],
			[base + "/app", base + "/app/src", base + "/app/src/app"],
			[base]
		]) {
			var nested = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
			request(nested, Json.stringify({
				jsonrpc: "2.0",
				id: 803,
				method: "initialize",
				params: {workspaceFolders: [for (root in roots) {
					uri: FileUri.fromPath(root), name: root
				}]}
			}));
			var published = nested.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {
					textDocument: {
						uri: uri,
						version: 1,
						languageId: "haxe",
						text: source
					}
				}
			}));
			if (nested.project.compilerPath(mainPath) != "app/Main.hx"
				|| !nested.project.hasDiskSource(base + "/lib/code/dep/Value.hx"))
				throw "source-folder or nested workspace lost owning manifest dependencies";
			var clean = false;
			for (raw in published) {
				var message:Dynamic = Json.parse(raw);
				if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
					if (message.params.diagnostics.length > 0)
						throw "nested workspace published false import diagnostics: " + raw;
					clean = true;
				}
			}
			if (!clean)
				throw "nested workspace did not publish document diagnostics";
			if (roots.length == 3 && nested.project.configurations.length != 1)
				throw "overlapping source folders duplicated the manifest configuration";
			if (!nested.project.isConfiguration(base + "/app/haxeon.toml"))
				throw "manifest edits are not watched";
		}
		var deferred = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			dependencyPath = base + "/lib/code/dep/Value.hx",
			deferredSource = StringTools.replace(source, "var answer =",
				'var expression = std.regex.Regex.compile("x"); var answer =');
		deferred.enableDeferredDiagnostics();
		request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 809,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base)}
		}));
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					version: 1,
					languageId: "haxe",
					text: deferredSource
				}
			}
		}));
		deferred.analyzePendingDiagnostics();
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: FileUri.fromPath(dependencyPath),
					version: 1,
					languageId: "haxe",
					text: sys.io.File.getContent(dependencyPath)
				}
			}
		}));
		deferred.analyzePendingDiagnostics();
		var returnedDefinition = request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 810,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: deferredSource.lastIndexOf("answer") + 1}
			}
		}));
		if (returnedDefinition.result == null || returnedDefinition.result.uri != uri)
			throw "definition failed after switching configurations with drained diagnostics: "
				+ Json.stringify(returnedDefinition);
		var editedSource = StringTools.replace(StringTools.replace(deferredSource, "var answer =",
			"var newAnswerValue ="), "return answer;",
			"return newAnswerValue;");
		deferred.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: editedSource}]
			}
		}));
		deferred.analyzePendingDiagnostics();
		request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 811,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: FileUri.fromPath(dependencyPath)}}
		}));
		var editedDefinition = request(deferred, Json.stringify({
			jsonrpc: "2.0",
			id: 812,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: editedSource.lastIndexOf("newAnswerValue") + 1}
			}
		}));
		if (editedDefinition.result == null
			|| editedDefinition.result.uri != uri
			|| editedDefinition.result.range.start.character != editedSource.indexOf("newAnswerValue"))
			throw "configuration cache lost unsaved edits or returned a stale definition";
		Sys.println("PASS: foreground definition reanalyzes its document after configuration switches");
		Sys.println("PASS: ancestor manifests, overlapping source folders and lazy nested project dependencies");
		// Project FFI metadata supplies virtual Haxe modules, without native builds.
		sys.io.File.saveContent(base + "/app/fixture.hxi",
			'interface fixture @target("portable-abi64") @library("fixture") { const VALUE = 17; }');
		sys.io.File.saveContent(base + "/app/fixture.hxmap",
			'{"interface":"fixture","package":"projected","modules":{"functions":"Fixture","types":"FixtureTypes","constants":"FixtureConstants"}}');
		sys.io.File.saveContent(base + "/app/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n\n[ffi]\ninterfaces = ["fixture.hxi"]\nprojections = ["fixture.hxmap"]\n');
		var ffiProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			ffiSource =
				"package app; import projected.FixtureConstants; class Main { public static function main():Int { var value = FixtureConstants.VALUE; return value; } }";
		request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 804,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base) + "/app/src"}
		}));
		var ffiMessages = ffiProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					version: 1,
					languageId: "haxe",
					text: ffiSource
				}
			}
		}));
		for (raw in ffiMessages) {
			var message:Dynamic = Json.parse(raw);
			if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri
				&& message.params.diagnostics.length > 0)
				throw "manifest FFI projection did not resolve: " + raw;
		}
		var ffiHover = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 805,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.lastIndexOf("value") + 1}
			}
		}));
		if (ffiHover.result == null)
			throw "FFI projection did not produce a current semantic snapshot";
		var ffiDefinition = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 813,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.indexOf(".VALUE") + 2}
			}
		}));
		if (ffiDefinition.result == null || FileUri.toPath(ffiDefinition.result.uri) != base + "/app/fixture.hxi")
			throw "projected FFI constant definition did not reach its ABI declaration: "
				+ Json.stringify(ffiDefinition);
		var oldConfiguration = ffiProtocol.project.configurations[0].id;
		sys.io.File.saveContent(base + "/app/fixture.hxi",
			'// Updated ABI\ninterface fixture @target("portable-abi64") @library("fixture") { const VALUE = 19; }');
		ffiProtocol.handle(watchedFileMessage(FileUri.fromPath(base) + "/app/fixture.hxi", 2));
		if (ffiProtocol.project.configurations[0].id == oldConfiguration)
			throw "FFI edits did not invalidate project configuration";
		var afterFfiEdit = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 806,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: uri}}
		}));
		if (afterFfiEdit.result.length == 0)
			throw "FFI reconfiguration lost the unsaved document overlay";
		var afterFfiHover = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 807,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.lastIndexOf("value") + 1}
			}
		}));
		if (afterFfiHover.result == null)
			throw "FFI edit did not restore semantic analysis";
		var reloadedDefinition = request(ffiProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 814,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: ffiSource.indexOf(".VALUE") + 2}
			}
		}));
		if (reloadedDefinition.result == null
			|| FileUri.toPath(reloadedDefinition.result.uri) != base + "/app/fixture.hxi"
			|| reloadedDefinition.result.range.start.line != 1)
			throw "FFI reload reused stale declaration provenance: " + Json.stringify(reloadedDefinition);

		Sys.println("PASS: manifest FFI interfaces, projections and reload preserve unsaved overlays");

		// Call hierarchy on a stdlib function loaded by ModuleSourceLoader must normalize Windows separators and resolve incoming calls.
		var stdlibProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			stdlibCallerUri = "file:///workspace/StdlibCaller.hx",
			stdlibCallerSource =
				"import std.StackTrace;\nclass StdlibCaller {\n  public static function main():Int {\n    var stack = StackTrace.callStack();\n    return stack.length;\n  }\n}\n",
			stdlibCallerDoc = new LspDocument(stdlibCallerUri, "/workspace/StdlibCaller.hx", 1, stdlibCallerSource);
		request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 901,
			method: "initialize",
			params: {}
		}));
		stdlibProtocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: stdlibCallerUri,
					version: 1,
					languageId: "haxe",
					text: stdlibCallerSource
				}
			}
		}));
		var preparedStdlib = request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 902,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: stdlibCallerUri},
				position: stdlibCallerDoc.position(ByteOffset.of(stdlibCallerSource.indexOf("callStack") + 2))
			}
		}));
		if (preparedStdlib.result == null || preparedStdlib.result.length != 1)
			throw "LSP did not prepare call hierarchy item for stdlib std.StackTrace.callStack";
		var stdlibItemUri:String = preparedStdlib.result[0].uri;
		if (stdlibItemUri.indexOf("\\") >= 0 || stdlibItemUri.indexOf("%5C") >= 0 || stdlibItemUri.indexOf("%5c") >= 0)
			throw "stdlib call hierarchy URI contained unnormalized backslashes: " + stdlibItemUri;
		var stdlibIncoming = request(stdlibProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 903,
			method: "callHierarchy/incomingCalls",
			params: {item: preparedStdlib.result[0]}
		}));
		var foundStdlibCaller = false;
		for (entry in cast(stdlibIncoming.result, Array<Dynamic>))
			if (entry.from.uri == stdlibCallerUri && entry.from.name == "main")
				foundStdlibCaller = true;
		if (!foundStdlibCaller)
			throw "callHierarchy/incomingCalls on stdlib item did not return StdlibCaller.main: "
				+ Json.stringify(stdlibIncoming.result);
		Sys.println("PASS: stdlib call hierarchy normalizes Windows paths and resolves incoming calls");
	}

	static function request(protocol:LspProtocol, message:String):Dynamic {
		var responses = protocol.handle(message);
		if (responses.length != 1)
			throw 'Expected one LSP response to ${message.substr(0, 200)}, got ${responses.length}; after the first: ${responses.slice(1).join(" | ").substr(0, 1200)}';
		var result:Dynamic = Json.parse(responses[0]);
		if (result.error != null)
			throw result.error.message;
		return result;
	}

	static function watchedFileMessage(uri:String, type:Int):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWatchedFiles",
			params: {changes: [{uri: uri, type: type}]}
		});

	static function workspaceFolderChange(added:Array<Dynamic>, removed:Array<Dynamic>):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWorkspaceFolders",
			params: {event: {added: added, removed: removed}}
		});

	static function documentChangeMessage(uri:String, version:Int, source:String):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: source}]}
		});

	static function definitionTargets(protocol:LspProtocol, uri:String, document:LspDocument, symbol:String, id:Int,
			expectedUri:String):Bool {
		var responses = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: document.position(ByteOffset.of(document.source.indexOf(symbol) + 2))
			}
		}));
		if (responses.length != 1)
			return false;
		var response:Dynamic = Json.parse(responses[0]);
		return response.error == null && response.result != null && response.result.uri == expectedUri;
	}

	static function hasSemanticToken(raw:Dynamic, expectedLine:Int, expectedCharacter:Int, expectedType:Int,
			expectedModifiers:Int):Bool {
		var data:Array<Int> = cast raw, line = 0, character = 0, index = 0;
		while (index < data.length) {
			line += data[index];
			character = data[index] == 0 ? character + data[index + 1] : data[index + 1];
			if (line == expectedLine && character == expectedCharacter && data[index + 3] == expectedType
				&& data[index + 4] == expectedModifiers)
				return true;
			index += 5;
		}
		return false;
	}

	static function semanticTokenLength(raw:Dynamic, expectedLine:Int, expectedCharacter:Int, expectedType:Int):Int {
		var data:Array<Int> = cast raw, line = 0, character = 0, index = 0;
		while (index < data.length) {
			line += data[index];
			character = data[index] == 0 ? character + data[index + 1] : data[index + 1];
			if (line == expectedLine && character == expectedCharacter && data[index + 3] == expectedType)
				return data[index + 2];
			index += 5;
		}
		return -1;
	}

	static function applyLspEdit(document:LspDocument, edit:Dynamic):String {
		var start = document.offset(edit.range.start.line, edit.range.start.character),
			end = document.offset(edit.range.end.line, edit.range.end.character);
		return document.snapshot.slice(0, start.toInt()) + edit.newText + document.snapshot.slice(end.toInt(),
			document.snapshot.byteLength);
	}

	static function selectionDepth(value:Dynamic):Int {
		var depth = 0;
		while (value != null) {
			depth++;
			value = Reflect.field(value, "parent");
		}
		return depth;
	}

	static function applySemanticEdits(original:Dynamic, rawEdits:Dynamic):Array<Int> {
		var result:Array<Int> = cast original;
		result = result.copy();
		for (edit in cast(rawEdits, Array<Dynamic>)) {
			var replacement:Array<Int> = cast edit.data;
			result.splice(edit.start, edit.deleteCount);
			for (index in 0...replacement.length)
				result.insert(edit.start + index, replacement[index]);
		}
		return result;
	}

	static function sameInts(left:Array<Int>, rawRight:Dynamic):Bool {
		var right:Array<Int> = cast rawRight;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

}
