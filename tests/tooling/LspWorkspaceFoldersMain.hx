import LspTestClient.definitionTargets;
import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.watchedFileMessage;
import LspTestSupport.workspaceFolderChange;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import std.fs.FileTree;
import workspace.FileUri;

/** Watched files, build configurations and workspace folders. */
class LspWorkspaceFoldersMain {
	static function main():Void {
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
		handle(watchProtocol, Json.stringify({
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
		var buildSymbols = handle(watchProtocol, Json.stringify({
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
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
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
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
		watchMainSource = StringTools.replace(watchMainSource, "helper.answer", "helper.diskOnly");
		watchDocument = watchDocument.replaced(2, watchMainSource) ?? watchDocument;
		handle(watchProtocol, documentChangeMessage(watchMainUri, 2, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "diskOnly", 44, watchHelperUri))
			throw "external source edit did not refresh unopened navigation";
		var overlaySource =
			"package lib; class Helper { public function new() {} public function answer():Int return 4; public function overlayOnly():Int return 5; }";
		handle(watchProtocol, Json.stringify({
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
		handle(watchProtocol, documentChangeMessage(watchMainUri, 3, watchMainSource));
		sys.io.File.saveContent(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 6; public function newestDisk():Int return 7; }");
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "overlayOnly", 45, watchHelperUri))
			throw "disk watcher overrode an open document overlay";
		handle(watchProtocol, Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: watchHelperUri}}
		}));
		watchMainSource = StringTools.replace(watchMainSource, "helper.overlayOnly", "helper.newestDisk");
		watchDocument = watchDocument.replaced(4, watchMainSource) ?? watchDocument;
		handle(watchProtocol, documentChangeMessage(watchMainUri, 4, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 47, watchHelperUri))
			throw "closing an overlay did not restore the newest disk source";
		sys.FileSystem.deleteFile(watchHelperPath);
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 3));
		if (definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 48, watchHelperUri))
			throw "deleted source remained in semantic completion";
		var alternateRoot = Path.join([watchRoot, "alternate"]);
		sys.FileSystem.createDirectory(alternateRoot);
		sys.io.File.saveContent(Path.join([alternateRoot, "Alternate.hx"]), "class Alternate {}");
		sys.io.File.saveContent(watchConfigPath, '{"classPath":["alternate"]}');
		handle(watchProtocol, watchedFileMessage(FileUri.fromPath(watchConfigPath), 2));
		if (!watchProtocol.project.hasDiskSource(Path.join([alternateRoot, "Alternate.hx"])))
			throw "Haxe configuration change did not refresh source roots";
		var secondRoot = Path.join([watchRoot, "second"]),
			secondConfigPath = Path.join([watchRoot, "second.hxml"]);
		sys.FileSystem.createDirectory(secondRoot);
		sys.io.File.saveContent(Path.join([secondRoot, "Second.hx"]), "class Second {}");
		sys.io.File.saveContent(secondConfigPath, "-cp second\n-main Second\n");
		handle(watchProtocol, watchedFileMessage(FileUri.fromPath(secondConfigPath), 1));
		if (watchProtocol.project.configurations.length != 2
			|| watchProtocol.project.configurations[0].id == watchProtocol.project.configurations[1].id)
			throw "discovered Haxe builds did not receive stable distinct identities";
		handle(watchProtocol, Json.stringify({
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
		handle(folderProtocol, Json.stringify({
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
		handle(folderProtocol, workspaceFolderChange([{uri: FileUri.fromPath(folderB), name: "folder-b"}], [{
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
		handle(folderProtocol, Json.stringify({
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
		handle(folderProtocol, workspaceFolderChange([{uri: FileUri.fromPath(folderRoot), name: "parent"}], []));
		handle(folderProtocol, workspaceFolderChange([], [{uri: FileUri.fromPath(folderB), name: "folder-b"}]));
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
		Sys.println("PASS: LSP follows watched files, build configurations and workspace folders");
	}
}
