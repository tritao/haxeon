import LspTestSupport.applyLspEdit;
import LspTestSupport.applySemanticEdits;
import LspTestSupport.byteOf;
import LspTestSupport.byteOfLast;
import LspTestSupport.definitionTargets;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.request;
import LspTestSupport.sameInts;
import LspTestSupport.selectionDepth;
import LspTestSupport.semanticTokenLength;
import LspTestSupport.utf16Length;
import LspTestSupport.utf16Of;
import LspTestSupport.utf16OfLast;
import LspTestSupport.watchedFileMessage;
import LspTestSupport.workspaceFolderChange;
import compiler.core.CancellationToken;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import std.fs.FileTree;
import workspace.FileUri;

class BlockingLanguageService extends LanguageService {
	public final entered = new sys.thread.Lock();
	public final resume = new sys.thread.Lock();

	public override function complete(path:String, position:Int, ?token:CancellationToken):Array<CompletionItem> {
		entered.release();
		resume.wait();
		return super.complete(path, position, token);
	}

	public override function completeResult(path:String, position:Int, ?token:CancellationToken,
			allowPartialWorkspaceIndex:Bool = false):compiler.service.LanguageService.CompletionResult {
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
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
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
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
		if (!rejectedIncrementalBatch || incrementalDocument.version != 2
			|| incrementalDocument.source != beforeRejectedSource)
			throw "failed incremental LSP edit batch was not rolled back transactionally";
		incrementalStore.applyChanges(incrementalDocument.uri, 3, [{text: "replacement"}]);
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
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
			|| !initialized.result.capabilities.semanticTokensProvider.range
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
			|| Json.parse(watcherRegistration[0]).params.registrations[0].registerOptions.watchers.length != 9)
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
			importStart = fixtureDocument.position(ByteOffset.of(byteOf(fixtureSource, "pragtical.api.Document"))),
			importEnd = fixtureDocument.position(ByteOffset.of(byteOf(fixtureSource, "pragtical.api.Document")
				+ "pragtical.api.Document".byteLength()));
		if (documentLinks.result.length != 1
			|| !StringTools.endsWith(documentLinks.result[0].target, "/pragtical/api/Document.hx")
			|| documentLinks.result[0].range.start.line != importStart.line
			|| documentLinks.result[0].range.start.character != importStart.character
			|| documentLinks.result[0].range.end.character != importEnd.character)
			throw "LSP document links did not resolve the exact import path span";
		var importedTypeOffset = byteOf(fixtureSource, "Document"),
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
		var parameterTypeUse = byteOf(fixtureSource, "Document"),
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
		var memberOffset = byteOf(fixtureSource, "document.selection") + "document.".byteLength(),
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
		if (temporaryRoot == null || temporaryRoot.isEmpty())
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
		watchDocument = watchDocument.replaced(2, watchMainSource) ?? watchDocument;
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
		watchDocument = watchDocument.replaced(3, watchMainSource) ?? watchDocument;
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
		watchDocument = watchDocument.replaced(4, watchMainSource) ?? watchDocument;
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
		FileTree.removeAll(watchRoot).unwrap();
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
		// No folder is a project any more, so names resolve in the SDK's packages; diagnosing those took two minutes.
		if (folderProtocol.project.implicitConfiguration == null)
			throw "an unconfigured workspace did not get the SDK's packages";
		var unconfiguredDiagnostics = request(folderProtocol, Json.stringify({
			jsonrpc: "2.0",
			id: 437,
			method: "workspace/diagnostic",
			params: {previousResultIds: []}
		})),
			unconfiguredUris =
				[for (report in cast(unconfiguredDiagnostics.result.items, Array<Dynamic>))(report.uri:String)];
		if (unconfiguredUris.indexOf(folderAUri) < 0 || unconfiguredUris.indexOf(folderBUri) < 0)
			throw "workspace diagnostics omitted the files of an unconfigured folder";
		var packagesUri = FileUri.fromPath(sys.FileSystem.absolutePath("packages")) + "/";
		for (reported in unconfiguredUris)
			if (StringTools.startsWith(reported, packagesUri))
				throw 'workspace diagnostics analysed a package of the SDK: $reported';
		FileTree.removeAll(folderRoot).unwrap();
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
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Of(source, "main") + 4}}
		}));
		if (hover.result == null || hover.result.contents.value != "function main():Int")
			throw "LSP hover did not use the compiler language service";
		var highlights = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 5,
			method: "textDocument/documentHighlight",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16OfLast(source, "answer") + 2}}
		}));
		if (highlights.result.length != 2 || highlights.result[0].kind != 3 || highlights.result[1].kind != 2)
			throw "LSP document highlights did not classify declaration and read occurrences";
		var localHints = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 50,
			method: "textDocument/inlayHint",
			params: {
				textDocument: {uri: uri},
				range: {start: {line: 0, character: 0}, end: {line: 0, character: utf16Length(source)}}
			}
		})),
			inferredLocal = false;
		for (hint in cast(localHints.result, Array<Dynamic>))
			if (hint.kind == 1 && hint.label == ": Int"
				&& hint.position.character == utf16Of(source, "answer") + utf16Length("answer"))
				inferredLocal = true;
		if (!inferredLocal)
			throw "LSP inlay hints omitted an inferred local type";
		var semantic = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 51,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		if (!hasSemanticToken(semantic.result.data, 0, utf16Of(source, "main"), 12, 1)
			|| !hasSemanticToken(semantic.result.data, 0, utf16Of(source, "answer"), 8, 1)
			|| !hasSemanticToken(semantic.result.data, 0, utf16OfLast(source, "answer"), 8, 0)
			|| !hasSemanticToken(semantic.result.data, 0, utf16Of(source, "42"), 19, 0))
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
				range: {start: {line: 0, character: 0}, end: {line: 0, character: utf16Length(brokenSource)}},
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
		var valuePosition = callDocument.position(ByteOffset.of(byteOf(callSource, "20"))),
			declarationPosition = callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1)),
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
				position: callDocument.position(ByteOffset.of(byteOf(callSource, "22") + 1))
			}
		}));
		if (
			signature.result == null
				|| signature.result.signatures[0].label != "function add(left:Int, right:Int):Int" // Typed: HashLink rejects dynamic calls that omit String.indexOf's optional argument.
				|| !(signature.result.signatures[0].documentation.value:String).contains("Adds values")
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
				range: {
					start: {line: 0, character: 0},
					end: callDocument.position(ByteOffset.of(callSource.byteLength()))
				}
			}
		})),
			hasLeftHint = false,
			hasRightHint = false;
		for (hint in cast(callHints.result, Array<Dynamic>)) {
			if (hint.kind == 2
				&& hint.label == "left:"
				&& hint.position.character == callDocument.position(ByteOffset.of(byteOf(callSource, "20"))).character)
				hasLeftHint = true;
			if (hint.kind == 2
				&& hint.label == "right:"
				&& hint.position.character == callDocument.position(ByteOffset.of(byteOf(callSource, "22"))).character)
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
				position: callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1))
			}
		})),
			preparedMain = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 63,
				method: "textDocument/prepareCallHierarchy",
				params: {
					textDocument: {uri: callUri},
					position: callDocument.position(ByteOffset.of(byteOf(callSource, "main") + 1))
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
				position: callDocument.position(ByteOffset.of(byteOfLast(callSource, "add") + 2))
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
				== callDocument.position(ByteOffset.of(byteOfLast(callSource, "add"))).character
				&& item.textEdit.range.end.character
				== callDocument.position(ByteOffset.of(byteOfLast(callSource, "add") + 2)).character) {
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
			|| !(resolvedAdd.result.documentation.value:String).contains("**Deprecated.** Use sum."))
			throw "completion resolve did not reuse compiler-owned documentation";
		var addHoverPosition = callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1)),
			documentedHover = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: 77,
				method: "textDocument/hover",
				params: {textDocument: {uri: callUri}, position: addHoverPosition}
			}));
		if (documentedHover.result.contents.kind != "markdown"
			|| !(documentedHover.result.contents.value:String).contains("Adds values"))
			throw "hover did not reuse compiler-owned documentation";
		var callSemantic = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 78,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: callUri}}
		})),
			addDeclaration = callDocument.position(ByteOffset.of(byteOf(callSource, "add")));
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
			params: {textDocument: {uri: importUri}, position: {line: 0, character: utf16Length(importSource)}}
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
		if (!(resolvedHelper.result.documentation.value:String).contains(helperPath)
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
				position: {line: 1, character: utf16Length("function main():Int return 0; // Hel")}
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
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Length(source)}}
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
				position: {line: 0, character: utf16OfLast(source, "answer") + 1}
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
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Length(source)}}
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
				position: {line: 0, character: utf16OfLast(source, "answer") + 3}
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
				position: {line: 0, character: utf16OfLast(source, "answer") + 3}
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
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16OfLast(source, "answer") + 2}}
		}));
		if (definition.result == null || definition.result.uri != uri)
			throw "LSP definition did not return a location";
		var renamed = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 4,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16OfLast(source, "answer") + 2},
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
		var numberOffset = utf16Of(incrementalSource, "1");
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
			|| !applyLspEdit(formattingDocument, formattingResponse.result[0]).contains("\n\t\treturn 42;\n"))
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
		if (!rangeFormattedSource.contains("\nvar text") || !rangeFormattedSource.contains("\n\t\treturn 42;\n"))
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
				position: implementationDocument.position(ByteOffset.of(byteOf(implementationSource, "Worker") + 2))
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
				position: typeHierarchyDocument.position(ByteOffset.of(byteOf(typeHierarchySource, "Branch") + 2))
			}
		})),
			preparedRootType = request(typeHierarchyProtocol, Json.stringify({
				jsonrpc: "2.0",
				id: 897,
				method: "textDocument/prepareTypeHierarchy",
				params: {
					textDocument: {uri: typeHierarchyUri},
					position: typeHierarchyDocument.position(ByteOffset.of(byteOf(typeHierarchySource, "Root") + 1))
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
		checkPhysicalQuantities();
		checkNoGcAudit();
		checkDeferredBodies();
		Sys.println("PASS: standard LSP adapter maps compiler language queries");
	}

	/**
	 * A server that diagnoses in the background answers for the open file before it types the other files' bodies, and then
	 * types them and publishes what they have wrong.
	 */
	static function checkDeferredBodies():Void {
		// Real files: a server publishes a file it has not opened only when it is on the disk.
		var root = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			"haxeon-lsp-deferred-" + Math.floor(Sys.time() * 1000) + "-" + Std.random(1000000)
		]),
			openedPath = Path.join([root, "Opened.hx"]),
			importedPath = Path.join([root, "Imported.hx"]),
			source = "import Imported; class Opened { static function main():Void trace(Imported.value()); }";
		sys.FileSystem.createDirectory(root);
		sys.io.File.saveContent(openedPath, source);
		sys.io.File.saveContent(importedPath, 'class Imported { public static function value():Int return "wrong"; }');
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = FileUri.fromPath(openedPath);
		protocol.enableDeferredDiagnostics();
		request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 950,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(root)}
		}));
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var opened = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: 951,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: uri}}
		}));
		if (opened.result.items.length != 0 || !service.hasDeferredBodies())
			throw 'the first analysis did not answer for the open file alone: ${Json.stringify(opened)}';
		var published:Array<String> = [];
		for (pass in 0...4)
			if (protocol.hasPendingDiagnostics())
				published = published.concat(protocol.analyzePendingDiagnostics());
		sys.FileSystem.deleteFile(openedPath);
		sys.FileSystem.deleteFile(importedPath);
		sys.FileSystem.deleteDirectory(root);
		if (service.hasDeferredBodies() || protocol.hasPendingDiagnostics())
			throw "the background diagnostics left bodies untyped";
		for (message in published) {
			var notification:Dynamic = Json.parse(message);
			if (notification.method == "textDocument/publishDiagnostics"
				&& StringTools.endsWith(notification.params.uri, "Imported.hx")
				&& notification.params.diagnostics.length == 1)
				return;
		}
		throw 'the imported file\'s error was not published: $published';
	}

	/** What only the optimized code of a `@:noGc` function shows is a diagnostic of its file, until the edit that mends it. */
	static function checkNoGcAudit():Void {
		var protocol = LspProtocol.over(new LanguageService("stdlib", null, true)),
			uri = "file:///workspace/Island.hx",
			kept =
				"enum List { End; Cons(value:Int, next:List); }\n\n@:noGc function f(tail:List):List\n\treturn Cons(1, tail);\n",
			mended = kept.split("return Cons(1, tail)").join("return tail");
		request(protocol, '{"jsonrpc":"2.0","id":940,"method":"initialize","params":{}}');
		function errors(published:Array<String>):Array<Dynamic> {
			for (message in published) {
				var notification:Dynamic = Json.parse(message);
				if (notification.method == "textDocument/publishDiagnostics" && notification.params.uri == uri)
					return notification.params.diagnostics;
			}
			throw 'nothing published for the island: $published';
		}
		var found = errors(protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: kept}}
		})));
		if (found.length != 1 || found[0].code != "E1038" || found[0].severity != 1 || found[0].range.start.line != 3
			|| found[0].range.start.character != 8)
			throw 'an object the optimizer leaves in an island must be an error of its file: ${Json.stringify(found)}';
		found = errors(protocol.handle(documentChangeMessage(uri, 2, mended)));
		if (found.length != 0)
			throw 'a mended island still has errors: ${Json.stringify(found)}';
		found = errors(protocol.handle(documentChangeMessage(uri, 3, kept)));
		if (found.length != 1 || found[0].code != "E1038")
			throw 'the island broken again has no error: ${Json.stringify(found)}';
	}

	static function checkPhysicalQuantities():Void {
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			uri = "file:///workspace/QuantitiesLsp.hx",
			source = [
				"import std.units.*;",
				"",
				"/** Screen pixel base dimension. */",
				"dimension Pixel;",
				"",
				"/** Screen pixels. */",
				"abstract Pixels(Float) dimension Pixel {",
				"\t/** Canonical screen pixel (`1 px`). */",
				"\tunit px = 1.0;",
				"\t/** Half pixel (`0.5 px`). */",
				"\tunit halfpx = 0.5;",
				"}",
				"",
				"function beam(width:Length, height:Length):Float {",
				"\tfinal bore = 14mm;",
				"\tfinal power = 400W;",
				"\tfinal sweep = 30deg;",
				"\tfinal torque = 1.27Nm;",
				"\tfinal inertia = width * height * height * height / 12.0;",
				"\tfinal dpi = 96px / 25.4mm;",
				"\treturn (bore / 1m) + (power / 1W) + (sweep / 1rad) + (torque / 1Nm) + (inertia / (1m * 1m * 1m * 1m)) + (dpi / (1px / 1m));",
				"}"
			].join("\n"),
			document = new LspDocument(uri, "/workspace/QuantitiesLsp.hx", 1, source);
		request(protocol, '{"jsonrpc":"2.0","id":910,"method":"initialize","params":{}}');
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var nextId = 911;
		function hoverAt(needle:String, offsetInNeedle:Int = 1):String {
			var idx = byteOf(source, needle);
			if (idx < 0)
				throw 'Missing needle "$needle"';
			var response = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: nextId++,
				method: "textDocument/hover",
				params: {
					textDocument: {uri: uri},
					position: document.position(ByteOffset.of(idx + offsetInNeedle))
				}
			}));
			if (response.result == null || response.result.contents == null)
				throw 'Expected hover for "$needle", got null';
			return Std.string(response.result.contents.value);
		}
		function expectContains(label:String, actual:String, expected:String):Void
			if (!actual.contains(expected))
				throw 'Quantity hover "$label": expected "$expected" in:\n$actual';

		// 1. Quantity literal hovers show resolved type, canonical SI value, and unit doc comment.
		var boreHover = hoverAt("14mm");
		expectContains("14mm type+value", boreHover, "Length (0.014 m)");
		expectContains("14mm doc", boreHover, "Millimetre");
		expectContains("400W", hoverAt("400W"), "Power (400 W)");
		expectContains("30deg", hoverAt("30deg"), "Angle (0.523599 rad)");
		expectContains("1.27Nm", hoverAt("1.27Nm"), "Torque (1.27 Nm)");

		// 2. Anonymous sparse TQuantity(dims) expressions show readable canonical dimension notation.
		var inertiaHover = hoverAt("inertia =");
		expectContains("inertia local", inertiaHover, "inertia:Length^4 (m^4)");
		if (inertiaHover.contains("TQuantity"))
			throw 'Inertia hover leaked internal TQuantity enum: $inertiaHover';
		var dpiHover = hoverAt("dpi =");
		expectContains("dpi local", dpiHover, "dpi:Pixel / Length (px / m)");
		var exprSlashHover = hoverAt("96px / 25.4mm", 5);
		expectContains("px / mm expr", exprSlashHover, "Pixel / Length (px / m)");

		// 3. dimension declarations, unit members, and dimension clauses show clean signature + doc comment.
		var dimDeclHover = hoverAt("dimension Pixel;", 11);
		expectContains("dimension Pixel sig", dimDeclHover, "dimension Pixel");
		expectContains("dimension Pixel doc", dimDeclHover, "Screen pixel base dimension.");
		var dimClauseHover = hoverAt("dimension Pixel {", 11);
		expectContains("dimension clause sig", dimClauseHover, "dimension Pixel");
		expectContains("dimension clause doc", dimClauseHover, "Screen pixel base dimension.");
		var unitDeclHover = hoverAt("unit px = 1.0;", 6);
		expectContains("unit px sig", unitDeclHover, "unit px = 1.0 (1 px)");
		expectContains("unit px doc", unitDeclHover, "Canonical screen pixel");
		var halfUnitHover = hoverAt("unit halfpx = 0.5;", 6);
		expectContains("unit halfpx sig", halfUnitHover, "unit halfpx = 0.5 (0.5 px)");
		expectContains("unit halfpx doc", halfUnitHover, "Half pixel");

		// 4. Semantic tokens classify quantity literals as "number" (index 19), dimension/unit keywords as "keyword" (15),
		// dimension name as "type" (1) + declaration (1), and unit name as "property" (9) + declaration|readonly (5).
		var tokensResponse = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: nextId++,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		var tokenData:Dynamic = tokensResponse.result.data;
		function expectToken(needle:String, expectedType:Int, expectedModifiers:Int, expectedLen:Int):Void {
			var idx = byteOf(source, needle);
			if (idx < 0)
				throw 'Missing token needle "$needle"';
			var pos:Dynamic = document.position(ByteOffset.of(idx));
			if (!hasSemanticToken(tokenData, pos.line, pos.character, expectedType, expectedModifiers))
				throw 'Expected semantic token for "$needle" at ${pos.line}:${pos.character} type=$expectedType mods=$expectedModifiers';
			var actualLen = semanticTokenLength(tokenData, pos.line, pos.character, expectedType);
			if (actualLen != expectedLen)
				throw 'Expected semantic token length $expectedLen for "$needle", got $actualLen';
		}
		expectToken("14mm", 19, 0, 4);
		expectToken("400W", 19, 0, 4);
		expectToken("30deg", 19, 0, 5);
		expectToken("1.27Nm", 19, 0, 6);
		expectToken("dimension Pixel;", 15, 0, 9);
		var pixelNameIdx = byteOf(source, "dimension Pixel;") + 10;
		var pixelNamePos:Dynamic = document.position(ByteOffset.of(pixelNameIdx));
		if (!hasSemanticToken(tokenData, pixelNamePos.line, pixelNamePos.character, 1, 1))
			throw "Expected semantic token type+declaration for dimension Pixel";
		expectToken("unit px = 1.0;", 15, 0, 4);
		var pxNameIdx = byteOf(source, "unit px = 1.0;") + 5;
		var pxNamePos:Dynamic = document.position(ByteOffset.of(pxNameIdx));
		if (!hasSemanticToken(tokenData, pxNamePos.line, pxNamePos.character, 9, 5))
			throw "Expected semantic token property+declaration+readonly for unit px";

		// 5. Dimensional mismatch diagnostics show clear human-readable names (Length, Torque, Energy, Length^4).
		function expectDiagnostic(label:String, badBody:String, expectedParts:Array<String>):Void {
			var badUri = 'file:///workspace/BadQuant_$nextId.hx',
				badSource = "import std.units.*;\nfunction bad(w:Length, h:Length):Void {\n" + badBody + "\n}\n";
			protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: badUri, languageId: "haxe", version: 1, text: badSource}}
			}));
			var report = request(protocol, Json.stringify({
				jsonrpc: "2.0",
				id: nextId++,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: badUri}}
			}));
			var items:Array<Dynamic> = cast report.result.items;
			if (items.length == 0)
				throw 'Expected diagnostic for "$label", got none';
			var message = Std.string(items[0].message);
			for (part in expectedParts)
				if (!message.contains(part))
					throw 'Diagnostic for "$label" missing "$part": $message';
			if (message.contains("Length^4 (Length^4)"))
				throw 'Diagnostic for "$label" duplicated dimension text: $message';
		}
		expectDiagnostic("Length + Angle", "\tfinal x = 14mm + 30deg;", ["Length", "Angle"]);
		expectDiagnostic("Torque + Energy", "\tfinal x = 1.27Nm + 1.27J;", ["Torque", "Energy"]);
		expectDiagnostic("Length^4 + Length",
			"\tfinal inertia = w * h * h * h / 12.0;\n\tfinal x = inertia + 14mm;", ["Length^4", "Length"]);
	}

}
