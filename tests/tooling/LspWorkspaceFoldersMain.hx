import LspTestClient.definitionTargets;
import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.watchedFileMessage;
import LspTestSupport.workspaceFolderChange;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import platform.HostSystem;
import runtime.DynamicAccess;
import runtime.SystemRandom;
import runtime.ValueText;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;
import workspace.FileUri;

/** Watched files, build configurations and workspace folders. */
class LspWorkspaceFoldersMain {
	static function main():Void {
		// Outside the checkout: its build.hxml would make every folder below it part of the compiler's own project.
		var temporaryRoot = Environment.variable(HostSystem.systemName() == "Windows" ? "TEMP" : "TMPDIR");
		if (temporaryRoot == null || temporaryRoot.isEmpty())
			temporaryRoot = "/tmp";
		// Sys.time() in microseconds overflows Int on HashLink; a random suffix keeps concurrent runs apart.
		var runId = ValueText.of(Math.floor(Clock.unixTime() * 1000)) + "-" + SystemRandom.next(1000000);
		var watchRoot = Paths.join([temporaryRoot, "haxeon-lsp-watch-" + runId]),
			watchSourceRoot = Paths.join([watchRoot, "src"]),
			watchAppRoot = Paths.join([watchSourceRoot, "app"]),
			watchLibRoot = Paths.join([watchSourceRoot, "lib"]),
			watchMainPath = Paths.join([watchAppRoot, "Main.hx"]),
			watchHelperPath = Paths.join([watchLibRoot, "Helper.hx"]),
			watchConfigPath = Paths.join([watchRoot, "haxe.json"]),
			watchMainSource =
				"package app; import lib.Helper;\n#if watcher && !missing\nfunction buildSelected():Int return 1;\n#else\nfunction wrongBuild():Int return 0;\n#end\nstruct BuildPoint { public var x:Int; }\nfunction main():Int { var helper = new Helper(); return helper.answer(); }";
		HostFiles.createDirectory(watchRoot);
		HostFiles.createDirectory(watchSourceRoot);
		HostFiles.createDirectory(watchAppRoot);
		HostFiles.createDirectory(watchLibRoot);
		HostFiles.writeText(watchConfigPath, '{"classPath":["src"],"main":"app.Main","defines":["watcher"]}');
		HostFiles.writeText(watchMainPath, watchMainSource);
		HostFiles.writeText(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 1; }");
		var watchProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			watchMainUri = FileUri.fromPath(watchMainPath),
			watchHelperUri = FileUri.fromPath(watchHelperPath),
			watchDocument = new LspDocument(watchMainUri, watchMainPath, 1, watchMainSource);
		request(watchProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 43,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(watchRoot)}
		}));
		handle(watchProtocol, DynamicJson.stringify({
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
		var buildSymbols = handle(watchProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 430,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: watchMainUri}}
		})),
			hasSelectedBuild = false,
			hasWrongBuild = false,
			hasStruct = false;
		for (symbol in cast(DynamicJson.parse(buildSymbols[0]).result, Array<Dynamic>)) {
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
			DynamicJson.stringify({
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
			if (previousDiagnosticUri != "" && std.Comparison.compare(previousDiagnosticUri, report.uri) > 0)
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
		var unchangedWorkspaceDiagnostics = request(watchProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 432,
			method: "workspace/diagnostic",
			params: {previousResultIds: previousWorkspaceDiagnostics}
		}));
		for (report in cast(unchangedWorkspaceDiagnostics.result.items, Array<Dynamic>))
			if (report.kind != "unchanged")
				throw "workspace diagnostics did not reuse unchanged document results";
		HostFiles.writeText(watchHelperPath, "package lib; class Helper {");
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
		var changedWorkspaceDiagnostics = request(watchProtocol, DynamicJson.stringify({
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
		HostFiles.writeText(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 2; public function diskOnly():Int return 3; }");
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
		watchMainSource = watchMainSource.replace("helper.answer", "helper.diskOnly");
		watchDocument = watchDocument.replaced(2, watchMainSource) ?? watchDocument;
		handle(watchProtocol, documentChangeMessage(watchMainUri, 2, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "diskOnly", 44, watchHelperUri))
			throw "external source edit did not refresh unopened navigation";
		var overlaySource =
			"package lib; class Helper { public function new() {} public function answer():Int return 4; public function overlayOnly():Int return 5; }";
		handle(watchProtocol, DynamicJson.stringify({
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
		watchMainSource = watchMainSource.replace("helper.diskOnly", "helper.overlayOnly");
		watchDocument = watchDocument.replaced(3, watchMainSource) ?? watchDocument;
		handle(watchProtocol, documentChangeMessage(watchMainUri, 3, watchMainSource));
		HostFiles.writeText(watchHelperPath,
			"package lib; class Helper { public function new() {} public function answer():Int return 6; public function newestDisk():Int return 7; }");
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 2));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "overlayOnly", 45, watchHelperUri))
			throw "disk watcher overrode an open document overlay";
		handle(watchProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: watchHelperUri}}
		}));
		watchMainSource = watchMainSource.replace("helper.overlayOnly", "helper.newestDisk");
		watchDocument = watchDocument.replaced(4, watchMainSource) ?? watchDocument;
		handle(watchProtocol, documentChangeMessage(watchMainUri, 4, watchMainSource));
		if (!definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 47, watchHelperUri))
			throw "closing an overlay did not restore the newest disk source";
		HostFiles.deleteFile(watchHelperPath);
		handle(watchProtocol, watchedFileMessage(watchHelperUri, 3));
		if (definitionTargets(watchProtocol, watchMainUri, watchDocument, "newestDisk", 48, watchHelperUri))
			throw "deleted source remained in semantic completion";
		var alternateRoot = Paths.join([watchRoot, "alternate"]);
		HostFiles.createDirectory(alternateRoot);
		HostFiles.writeText(Paths.join([alternateRoot, "Alternate.hx"]), "class Alternate {}");
		HostFiles.writeText(watchConfigPath, '{"classPath":["alternate"]}');
		handle(watchProtocol, watchedFileMessage(FileUri.fromPath(watchConfigPath), 2));
		if (!watchProtocol.project.hasDiskSource(Paths.join([alternateRoot, "Alternate.hx"])))
			throw "Haxe configuration change did not refresh source roots";
		var secondRoot = Paths.join([watchRoot, "second"]),
			secondConfigPath = Paths.join([watchRoot, "second.hxml"]);
		HostFiles.createDirectory(secondRoot);
		HostFiles.writeText(Paths.join([secondRoot, "Second.hx"]), "class Second {}");
		HostFiles.writeText(secondConfigPath, "-cp second\n-main Second\n");
		handle(watchProtocol, watchedFileMessage(FileUri.fromPath(secondConfigPath), 1));
		if (watchProtocol.project.configurations.length != 2
			|| watchProtocol.project.configurations[0].id == watchProtocol.project.configurations[1].id)
			throw "discovered Haxe builds did not receive stable distinct identities";
		handle(watchProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeConfiguration",
			params: {settings: {haxeon: {configuration: secondConfigPath}}}
		}));
		if (Needed.present(watchProtocol.project.configurationFor(Paths.join([alternateRoot, "Alternate.hx"])),
			"watchProtocol.project.configurationFor(Path.join([alternateRoot, \"Alternate.hx\"]))").file
			!= secondConfigPath)
			throw "explicit Haxe build selection did not override path ownership";
		FileTree.removeAll(watchRoot).unwrap();
		var folderRoot = Paths.join([temporaryRoot, "haxeon-lsp-folders-" + runId]),
			folderA = Paths.join([folderRoot, "folder-a"]),
			folderB = Paths.join([folderRoot, "folder-b"]),
			folderASource = Paths.join([folderA, "src"]),
			folderBSource = Paths.join([folderB, "src"]),
			folderAPath = Paths.join([folderASource, "FolderA.hx"]),
			folderBPath = Paths.join([folderBSource, "FolderB.hx"]),
			folderAUri = FileUri.fromPath(folderAPath),
			folderBUri = FileUri.fromPath(folderBPath);
		for (path in [folderRoot, folderA, folderB, folderASource, folderBSource])
			HostFiles.createDirectory(path);
		HostFiles.writeText(Paths.join([folderA, "build.hxml"]), "-cp src\n-main FolderA\n");
		HostFiles.writeText(Paths.join([folderB, "build.hxml"]), "-cp src\n-main FolderB\n");
		HostFiles.writeText(folderAPath, "function main():Int return 1;");
		HostFiles.writeText(folderBPath, "function main():Int return 2;");
		var folderProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 434,
			method: "initialize",
			params: {workspaceFolders: [{uri: FileUri.fromPath(folderA), name: "folder-a"}]}
		}));
		if (!folderProtocol.project.hasDiskSource(folderAPath) || folderProtocol.project.hasDiskSource(folderBPath))
			throw "initial workspace folders were not indexed independently";
		handle(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: folderAUri,
					languageId: "haxe",
					version: 1,
					text: HostFiles.readText(folderAPath)
				}
			}
		}));
		var initialFolderTokens = request(folderProtocol, DynamicJson.stringify({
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
		var retainedSymbols = request(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 435,
			method: "textDocument/documentSymbol",
			params: {textDocument: {uri: folderAUri}}
		}));
		if (retainedSymbols.result.length == 0)
			throw "removing a workspace folder discarded its open document overlay";
		var refreshedFolderTokens = request(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 4351,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: folderAUri}, previousResultId: initialFolderTokens.result.resultId}
		}));
		if (!DynamicAccess.hasField(refreshedFolderTokens.result, "data"))
			throw "workspace folder changes did not invalidate semantic token history";
		handle(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: folderAUri}}
		}));
		var folderDiagnostics = request(folderProtocol, DynamicJson.stringify({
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
		var unconfiguredDiagnostics = request(folderProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 437,
			method: "workspace/diagnostic",
			params: {previousResultIds: []}
		})),
			unconfiguredUris =
				[for (report in cast(unconfiguredDiagnostics.result.items, Array<Dynamic>))(report.uri:String)];
		if (unconfiguredUris.indexOf(folderAUri) < 0 || unconfiguredUris.indexOf(folderBUri) < 0)
			throw "workspace diagnostics omitted the files of an unconfigured folder";
		var packagesUri = FileUri.fromPath(HostFiles.absolutePath("packages")) + "/";
		for (reported in unconfiguredUris)
			if (reported.startsWith(packagesUri))
				throw 'workspace diagnostics analysed a package of the SDK: $reported';
		FileTree.removeAll(folderRoot).unwrap();
		println("PASS: LSP follows watched files, build configurations and workspace folders");
	}
}
