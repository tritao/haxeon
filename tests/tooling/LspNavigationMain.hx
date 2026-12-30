import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.byteOf;
import LspTestSupport.utf16OfLast;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.DynamicAccess;
import workspace.FileUri;

/** Symbols, definitions, rename, implementations and type hierarchy, in a project and in open documents. */
class LspNavigationMain {
	static function main():Void {
		var fixtureRoot = HostFiles.absolutePath("tests/fixtures/pragtical"),
			fixtureMainPath = Paths.join([fixtureRoot, "pragtical/app/LspFixture.hx"]),
			fixtureMainUri = FileUri.fromPath(fixtureMainPath),
			fixtureSource = HostFiles.readText(fixtureMainPath),
			fixtureDocument = new LspDocument(fixtureMainUri, fixtureMainPath, 1, fixtureSource),
			projectProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true));
		request(projectProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 40,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(fixtureRoot)}
		}));
		if (projectProtocol.project.configurations.length != 1
			|| !projectProtocol.project.hasDiskSource(Paths.join([
				fixtureRoot,
				"pragtical/plugins/SearchPlugin.hx"
			])))
			throw "LSP initialization did not discover the Haxe project";
		var workspaceMatches = request(projectProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 401,
			method: "workspace/symbol",
			params: {query: "SearchPlugin"}
		}));
		var searchPluginSymbol:Dynamic = null;
		for (symbol in cast(workspaceMatches.result, Array<Dynamic>))
			if (symbol.name == "SearchPlugin")
				searchPluginSymbol = symbol;
		if (searchPluginSymbol == null || DynamicAccess.hasField(searchPluginSymbol.location, "range"))
			throw "workspace symbols did not index an unopened project source lazily";
		var resolvedWorkspace = request(projectProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 402,
			method: "workspaceSymbol/resolve",
			params: searchPluginSymbol
		}));
		if (!(cast resolvedWorkspace.result.location.uri:String).endsWith("/pragtical/plugins/SearchPlugin.hx")
			|| resolvedWorkspace.result.location.range == null)
			throw "workspace symbol resolve did not map the exact disk location";
		handle(projectProtocol, DynamicJson.stringify({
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
			DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 403,
				method: "textDocument/documentLink",
				params: {textDocument: {uri: fixtureMainUri}}
			})),
			importStart = fixtureDocument.position(ByteOffset.of(byteOf(fixtureSource, "pragtical.api.Document"))),
			importEnd = fixtureDocument.position(ByteOffset.of(byteOf(fixtureSource, "pragtical.api.Document")
				+ "pragtical.api.Document".byteLength()));
		if (documentLinks.result.length != 1
			|| !(cast documentLinks.result[0].target:String).endsWith("/pragtical/api/Document.hx")
			|| documentLinks.result[0].range.start.line != importStart.line
			|| documentLinks.result[0].range.start.character != importStart.character
			|| documentLinks.result[0].range.end.character != importEnd.character)
			throw "LSP document links did not resolve the exact import path span";
		var importedTypeOffset = byteOf(fixtureSource, "Document"),
			importedDefinition = request(projectProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 41,
				method: "textDocument/definition",
				params: {
					textDocument: {uri: fixtureMainUri},
					position: fixtureDocument.position(ByteOffset.of(importedTypeOffset + 2))
				}
			}));
		if (importedDefinition.result == null
			|| !(cast importedDefinition.result.uri:String).endsWith("/pragtical/api/Document.hx"))
			throw "project-backed definition did not resolve an unopened dependency";
		var parameterTypeUse = byteOf(fixtureSource, "Document"),
			parameterTypeDefinition = request(projectProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 411,
				method: "textDocument/typeDefinition",
				params: {
					textDocument: {uri: fixtureMainUri},
					position: fixtureDocument.position(ByteOffset.of(parameterTypeUse + 2))
				}
			}));
		if (parameterTypeDefinition.result == null
			|| !(cast parameterTypeDefinition.result.uri:String).endsWith("/pragtical/api/Document.hx"))
			throw "LSP type definition did not resolve an unopened project type";
		var memberOffset = byteOf(fixtureSource, "document.selection") + "document.".byteLength(),
			projectCompletion = request(projectProtocol, DynamicJson.stringify({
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
		var service = new LanguageService("stdlib", null, false, null, null, null,
			compiler.compilation.AllBackendsRegistry.instance),
			protocol = LspProtocol.over(service);
		service.compiler.enablePublicationTracking();
		var initialized = request(protocol,
			'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}');
		var source = "function main():Int { var answer = 42; return answer; }",
			uri = "file:///workspace/Main.hx";
		var opened = handle(protocol, DynamicJson.stringify({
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
			var notification:Dynamic = DynamicJson.parse(message);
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
		var definition = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 3,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16OfLast(source, "answer") + 2}}
		}));
		if (definition.result == null || definition.result.uri != uri)
			throw "LSP definition did not return a location";
		var renamed = request(protocol, DynamicJson.stringify({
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
		var staleChange = handle(protocol, DynamicJson.stringify({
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
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: 2}, contentChanges: [{text: broken}]}
		}));
		var staleRename = handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 5,
			method: "textDocument/rename",
			params: {textDocument: {uri: uri}, position: {line: 0, character: 10}, newName: "other"}
		}));
		if (staleRename.length != 1 || DynamicJson.parse(staleRename[0]).error.code != -32801)
			throw "LSP rename did not reject a stale semantic snapshot";
		var implementationProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			implementationUri = "file:///workspace/Implementation.hx",
			implementationSource =
				"interface Worker { function work():Int; } class First implements Worker { public function new() {} public function work():Int return 1; } class Second implements Worker { public function work():Int return 2; } function main():Int return new First().work();",
			implementationDocument = new LspDocument(implementationUri, "/workspace/Implementation.hx", 1,
				implementationSource);
		request(implementationProtocol, '{"jsonrpc":"2.0","id":893,"method":"initialize","params":{}}');
		handle(implementationProtocol, DynamicJson.stringify({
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
		var implementationLocations = request(implementationProtocol, DynamicJson.stringify({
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
		handle(typeHierarchyProtocol, DynamicJson.stringify({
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
		var preparedBranchType = request(typeHierarchyProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 896,
			method: "textDocument/prepareTypeHierarchy",
			params: {
				textDocument: {uri: typeHierarchyUri},
				position: typeHierarchyDocument.position(ByteOffset.of(byteOf(typeHierarchySource, "Branch") + 2))
			}
		})),
			preparedRootType = request(typeHierarchyProtocol, DynamicJson.stringify({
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
		var branchSupertypes = request(typeHierarchyProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 898,
			method: "typeHierarchy/supertypes",
			params: {item: preparedBranchType.result[0]}
		})),
			branchSubtypes = request(typeHierarchyProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 899,
				method: "typeHierarchy/subtypes",
				params: {item: preparedBranchType.result[0]}
			})),
			rootSubtypes = request(typeHierarchyProtocol, DynamicJson.stringify({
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
			throw 'LSP type hierarchy did not map direct class and interface relationships: super=${DynamicJson.stringify(branchSupertypes.result)}, branch=${DynamicJson.stringify(branchSubtypes.result)}, root=${DynamicJson.stringify(rootSubtypes.result)}';
		println("PASS: LSP navigation and rename map compiler language queries");
	}
}
