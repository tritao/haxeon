import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.byteOf;
import LspTestSupport.byteOfLast;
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
		var service = new compiler.service.BuildingLanguageService("stdlib"),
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
		testChainedAndInferredReceivers();
		testInterfaceAndInheritanceHierarchy();
		testUsingStaticExtensions();
		testPropertiesStructsAnonymousTypedefsEnumsTypeParams();
		testCrossModuleAliasesWildcardsAndQualifiedTypes();
		testLspProtocolEndToEndAndAbstracts();
		println("PASS: LSP navigation and rename map compiler language queries");
	}

	static function assertDefAt(service:LanguageService, path:String, pos:Int, expectedPath:String,
			expectedText:String, label:String):Void {
		var loc = service.definition(path, pos);
		if (loc == null || loc.path != expectedPath)
			throw '$label: expected definition in $expectedPath, got ${loc == null ? "null" : loc.path}';
		var slice = loc.span.file.slice(loc.span.start, loc.span.end);
		if (!slice.contains(expectedText))
			throw '$label: expected definition containing "$expectedText", got "$slice"';
	}

	static function assertTypeDefAt(service:LanguageService, path:String, pos:Int, expectedPath:String,
			expectedText:String, label:String):Void {
		var loc = service.typeDefinition(path, pos);
		if (loc == null || loc.path != expectedPath)
			throw '$label: expected typeDefinition in $expectedPath, got ${loc == null ? "null" : loc.path}';
		var slice = loc.span.file.slice(loc.span.start, loc.span.end);
		if (!slice.contains(expectedText))
			throw '$label: expected typeDefinition containing "$expectedText", got "$slice"';
	}

	static function testChainedAndInferredReceivers():Void {
		var service = new LanguageService("stdlib", null, true),
			source = 'interface Named { function label():String; }\n'
				+ 'class BaseItem { public var count:Int = 0; public function new() {} }\n'
				+ 'class Item extends BaseItem implements Named {\n'
				+ '  public var name:String;\n'
				+ '  public function new(name:String) { super(); this.name = name; }\n'
				+ '  public function label():String return name;\n'
				+ '  public function moved(dx:Int):Item return new Item(name);\n'
				+ '}\n'
				+ 'class Node {\n'
				+ '  public var node:Null<Node> = null;\n'
				+ '  public function new() {}\n'
				+ '  public function next():Node return this;\n'
				+ '}\n'
				+ 'class Box<T> {\n'
				+ '  public var value:T;\n'
				+ '  public function new(value:T) this.value = value;\n'
				+ '  public function get():T return value;\n'
				+ '}\n'
				+ 'function getItem():Item return new Item("a");\n'
				+ 'function runGeneric<T:Named>(x:T):String return x.label();\n'
				+ 'function main():Int {\n'
				+ '  var items:Array<Item> = [new Item("first")];\n'
				+ '  var a = items[0].label();\n'
				+ '  var b = getItem().name;\n'
				+ '  var c = items[0].moved(1).name;\n'
				+ '  var n = new Node();\n'
				+ '  var n2 = n.next().next();\n'
				+ '  var node = new Node();\n'
				+ '  var same = node.node;\n'
				+ '  var maybe:Null<Item> = items[0];\n'
				+ '  var safeField = maybe?.name;\n'
				+ '  var safeCall = maybe?.moved(2)?.label();\n'
				+ '  var box = new Box<Item>(items[0]);\n'
				+ '  var boxedName = box.value.name;\n'
				+ '  var boxedGet = box.get().name;\n'
				+ '  var labels = items.map(item -> item.name);\n'
				+ '  var child = new Item("c");\n'
				+ '  child.count = child.count + 1;\n'
				+ '  return a.byteLength() + b.byteLength() + c.byteLength() + boxedName.byteLength() + boxedGet.byteLength() + labels.length + child.count + (safeField == null ? 0 : 1) + (safeCall == null ? 0 : 1) + (n2 == same ? 0 : 1) + runGeneric(child).byteLength();\n'
				+ '}\n';
		service.update("Chained.hx", source);
		service.analyze("Chained");
		// 1. items[0].label()
		assertDefAt(service, "Chained.hx", byteOf(source, "items[0].label()") + "items[0].".byteLength() + 1,
			"Chained.hx", "label", "indexed receiver method");
		// 2. getItem().name
		assertDefAt(service, "Chained.hx", byteOf(source, "getItem().name") + "getItem().".byteLength() + 1,
			"Chained.hx", "name", "call return field");
		// 3. items[0].moved(1).name
		var chainStart = byteOf(source, "items[0].moved(1).name");
		assertDefAt(service, "Chained.hx", chainStart + "items[0].".byteLength() + 1, "Chained.hx", "moved",
			"chained method");
		assertDefAt(service, "Chained.hx", chainStart + "items[0].moved(1).".byteLength() + 1, "Chained.hx", "name",
			"chained field after method");
		// 4. n.next().next() (both first and second `next`)
		var nextChain = byteOf(source, "n.next().next()");
		assertDefAt(service, "Chained.hx", nextChain + "n.".byteLength() + 1, "Chained.hx", "next", "first next()");
		assertDefAt(service, "Chained.hx", nextChain + "n.next().".byteLength() + 1, "Chained.hx", "next",
			"second next()");
		var nextRefs = service.references("Chained.hx", nextChain + "n.next().".byteLength() + 1);
		if (nextRefs.length != 3)
			throw 'chained next() references expected 3 (decl + 2 calls), got ${nextRefs.length}';
		// 5. node.node (local vs field isolation!)
		var nodeNode = byteOf(source, "node.node");
		var localNodeDef = service.definition("Chained.hx", nodeNode + 1);
		var fieldNodeDef = service.definition("Chained.hx", nodeNode + "node.".byteLength() + 1);
		if (localNodeDef == null || fieldNodeDef == null || localNodeDef.span.start == fieldNodeDef.span.start)
			throw "node.node confused local variable and field declaration";
		var fieldNodeRefs = service.references("Chained.hx", nodeNode + "node.".byteLength() + 1);
		if (fieldNodeRefs.length != 2)
			throw 'Node.node field references expected 2 (decl + .node), got ${fieldNodeRefs.length}';
		var localNodeRefs = service.references("Chained.hx", nodeNode + 1);
		if (localNodeRefs.length != 2)
			throw 'local node references expected 2 (var node + receiver node), got ${localNodeRefs.length}';
		// 6. p?.field and p?.moved(2)?.label()
		var safeFieldPos = byteOf(source, "maybe?.name") + "maybe?.".byteLength() + 1;
		assertDefAt(service, "Chained.hx", safeFieldPos, "Chained.hx", "name", "safe-nav field");
		var safeCallStart = byteOf(source, "maybe?.moved(2)?.label()");
		assertDefAt(service, "Chained.hx", safeCallStart + "maybe?.".byteLength() + 1, "Chained.hx", "moved",
			"safe-nav method");
		assertDefAt(service, "Chained.hx", safeCallStart + "maybe?.moved(2)?.".byteLength() + 1, "Chained.hx", "label",
			"chained safe-nav method");
		// 7. Generic class Box<Item>: new Box<Item>, box.value.name, box.get().name, typeDefinition
		var newBoxPos = byteOf(source, "new Box<Item>") + "new ".byteLength() + 1;
		assertDefAt(service, "Chained.hx", newBoxPos, "Chained.hx", "class Box", "generic new Box<Item>");
		var boxValueStart = byteOf(source, "box.value.name");
		assertDefAt(service, "Chained.hx", boxValueStart + "box.".byteLength() + 1, "Chained.hx", "value",
			"generic field box.value");
		assertDefAt(service, "Chained.hx", boxValueStart + "box.value.".byteLength() + 1, "Chained.hx", "name",
			"generic instantiated member box.value.name");
		assertTypeDefAt(service, "Chained.hx", boxValueStart + 1, "Chained.hx", "class Box", "typeDef on box");
		assertTypeDefAt(service, "Chained.hx", boxValueStart + "box.".byteLength() + 1, "Chained.hx", "class Item",
			"typeDef on box.value");
		var boxGetStart = byteOf(source, "box.get().name");
		assertDefAt(service, "Chained.hx", boxGetStart + "box.".byteLength() + 1, "Chained.hx", "get",
			"generic method box.get()");
		assertDefAt(service, "Chained.hx", boxGetStart + "box.get().".byteLength() + 1, "Chained.hx", "name",
			"generic method return member box.get().name");
		assertTypeDefAt(service, "Chained.hx", boxGetStart + "box.".byteLength() + 1, "Chained.hx", "class Item",
			"typeDef on box.get()");
		// 8. Generic constrained type parameter member call
		assertDefAt(service, "Chained.hx", byteOf(source, "x.label()") + "x.".byteLength() + 1, "Chained.hx", "label",
			"constrained type parameter member");
		// 9. Lambda parameter members (`items.map(item -> item.name)`)
		var lambdaMember = byteOf(source, "item.name");
		assertDefAt(service, "Chained.hx", lambdaMember + "item.".byteLength() + 1, "Chained.hx", "name",
			"lambda parameter member");
		assertTypeDefAt(service, "Chained.hx", lambdaMember + 1, "Chained.hx", "class Item",
			"typeDef on lambda parameter");
		// 10. Inherited field read & write (`child.count = child.count + 1`)
		var inheritedWritePos = byteOf(source, "child.count =") + "child.".byteLength() + 1;
		var inheritedReadPos = byteOf(source, "= child.count") + "= child.".byteLength() + 1;
		assertDefAt(service, "Chained.hx", inheritedWritePos, "Chained.hx", "count", "inherited field write");
		assertDefAt(service, "Chained.hx", inheritedReadPos, "Chained.hx", "count", "inherited field read");
		var countRefs = service.references("Chained.hx", inheritedReadPos);
		if (countRefs.length != 4)
			throw 'inherited field count references expected 4 (decl + write + read + return read), got ${countRefs.length}';
		var countRename = service.rename("Chained.hx", inheritedWritePos, "total");
		if (countRename.length != 4)
			throw 'inherited field count rename expected 4 edits, got ${countRename.length}';
		println("PASS: chained, generic, safe-nav, lambda, and inherited-field navigation");
	}

	static function testInterfaceAndInheritanceHierarchy():Void {
		var service = new LanguageService("stdlib", null, true),
			workerSrc = "package api;\ninterface Worker { function work():Int; }\n",
			baseSrc =
				"package impl;\nimport api.Worker as W;\nclass Base implements W { public function new() {} public function work():Int return 1; }\n",
			derivedSrc =
				"package impl;\nclass Derived extends Base { override public function work():Int return super.work() + 1; }\n",
			siblingSrc =
				"package impl;\nimport api.Worker;\nclass Sibling implements Worker { public function new() {} public function work():Int return 10; public function clash():Int return 0; }\n",
			unrelatedSrc =
				"package other;\nclass Unrelated { public function new() {} public function work():Int return 99; }\n",
			sepSrc =
				"package sep;\nclass SharedRoot { public function new() {} }\nclass LeftBranch extends SharedRoot { public function ping():Int return 1; }\nclass RightBranch extends SharedRoot { public function ping():Int return 2; }\n",
			mainSrc =
				"package app;\nimport api.Worker;\nimport impl.Base;\nimport impl.Derived;\nimport impl.Sibling;\nimport other.Unrelated;\nimport sep.Branches.LeftBranch;\nimport sep.Branches.RightBranch;\n"
				+ "function main():Int {\n"
				+ "  var w:Worker = new Derived();\n"
				+ "  var b:Base = new Derived();\n"
				+ "  var d:Derived = new Derived();\n"
				+ "  var s:Sibling = new Sibling();\n"
				+ "  var u:Unrelated = new Unrelated();\n"
				+ "  var l = new LeftBranch();\n"
				+ "  var r = new RightBranch();\n"
				+ "  return w.work() + b.work() + d.work() + s.work() + u.work() + l.ping() + r.ping();\n"
				+ "}\n";
		service.update("api/Worker.hx", workerSrc);
		service.update("impl/Base.hx", baseSrc);
		service.update("impl/Derived.hx", derivedSrc);
		service.update("impl/Sibling.hx", siblingSrc);
		service.update("other/Unrelated.hx", unrelatedSrc);
		service.update("sep/Branches.hx", sepSrc);
		service.update("app/Main.hx", mainSrc);
		service.analyze("app.Main");
		// Go-to-definition per dispatch receiver & super.work()
		assertDefAt(service, "app/Main.hx", byteOf(mainSrc, "w.work()") + 2, "api/Worker.hx", "work",
			"interface call def");
		assertDefAt(service, "app/Main.hx", byteOf(mainSrc, "b.work()") + 2, "impl/Base.hx", "work", "base call def");
		assertDefAt(service, "app/Main.hx", byteOf(mainSrc, "d.work()") + 2, "impl/Derived.hx", "work",
			"derived call def");
		assertDefAt(service, "impl/Derived.hx", byteOf(derivedSrc, "super.work()") + "super.".byteLength() + 1,
			"impl/Base.hx", "work", "super.work() def");
		assertDefAt(service, "app/Main.hx", byteOf(mainSrc, "u.work()") + 2, "other/Unrelated.hx", "work",
			"unrelated call def");
		// Implementations from declaration AND from call sites (including alias `implements W`)
		var workerImpls = service.implementations("api/Worker.hx", byteOf(workerSrc, "work") + 1);
		var workerCallImpls = service.implementations("app/Main.hx", byteOf(mainSrc, "w.work()") + 2);
		if (workerImpls.length != 3 || workerCallImpls.length != 3)
			throw 'Worker.work implementations expected 3 (Base, Derived, Sibling), got decl=${workerImpls.length}, call=${workerCallImpls.length}';
		for (loc in workerImpls)
			if (loc.path == "other/Unrelated.hx")
				throw "Worker.work implementations leaked into Unrelated";
		var baseCallImpls = service.implementations("app/Main.hx", byteOf(mainSrc, "b.work()") + 2);
		if (baseCallImpls.length != 1 || baseCallImpls[0].path != "impl/Derived.hx")
			throw 'Base.work call implementations expected only impl/Derived.hx, got ${[for (l in baseCallImpls) l.path]}';
		// References across the full hierarchy from interface decl, override decl, and call site (isolated from Unrelated!)
		var fromInterface = service.references("api/Worker.hx", byteOf(workerSrc, "work") + 1);
		var fromOverride = service.references("impl/Derived.hx", byteOf(derivedSrc, "function work") + 10);
		var fromCall = service.references("app/Main.hx", byteOf(mainSrc, "d.work()") + 2);
		// 4 decls (Worker, Base, Derived, Sibling) + super.work() + 4 calls (w, b, d, s) = 9
		if (fromInterface.length != 9 || fromOverride.length != 9 || fromCall.length != 9)
			throw 'hierarchy references expected 9, got iface=${fromInterface.length}, override=${fromOverride.length}, call=${fromCall.length}';
		for (loc in fromInterface)
			if (loc.path == "other/Unrelated.hx")
				throw "hierarchy references leaked into Unrelated.hx";
		var unrelatedRefs = service.references("other/Unrelated.hx", byteOf(unrelatedSrc, "work") + 1);
		if (unrelatedRefs.length != 2)
			throw 'Unrelated.work references expected 2, got ${unrelatedRefs.length}';
		// Rename across hierarchy from override & from interface call site, isolated from Unrelated
		var renamed = service.rename("impl/Derived.hx", byteOf(derivedSrc, "function work") + 10, "execute");
		if (renamed.length != 9)
			throw 'hierarchy rename expected 9 edits, got ${renamed.length}';
		for (edit in renamed)
			if (edit.path == "other/Unrelated.hx")
				throw "hierarchy rename leaked into Unrelated.hx";
		// Rename collision against another member in the hierarchy (`Sibling.clash`)
		var collided = service.rename("api/Worker.hx", byteOf(workerSrc, "work") + 1, "clash");
		if (collided.length != 0)
			throw 'hierarchy rename did not detect collision with Sibling.clash: got ${collided.length} edits';
		// Sibling subclasses whose shared base does NOT declare `ping` stay completely isolated
		var leftPingRefs = service.references("app/Main.hx", byteOf(mainSrc, "l.ping()") + 2);
		if (leftPingRefs.length != 2)
			throw 'LeftBranch.ping references expected 2 (isolated from RightBranch.ping), got ${leftPingRefs.length}';
		println("PASS: interface and inheritance hierarchy dispatch, implementations, references, and rename");
	}

	static function testUsingStaticExtensions():Void {
		var service = new LanguageService("stdlib", null, true),
			toolsSrc =
				"package ext;\nclass IntTools {\n  public static function doubled(v:Int):Int return v * 2;\n  public static function plus(v:Int, n:Int):Int return v + n;\n}\n",
			mainSrc =
				"package app;\nusing ext.IntTools;\nimport ext.IntTools;\nfunction main():Int {\n  var x = 3;\n  return x.doubled().doubled().plus(IntTools.doubled(1));\n}\n";
		service.update("ext/IntTools.hx", toolsSrc);
		service.update("app/Main.hx", mainSrc);
		service.analyze("app.Main");
		var firstExt = byteOf(mainSrc, "x.doubled()") + "x.".byteLength() + 1,
			secondExt = byteOf(mainSrc, ".doubled().plus") + 2,
			plusExt = byteOf(mainSrc, ".plus(") + 2,
			staticCall = byteOf(mainSrc, "IntTools.doubled") + "IntTools.".byteLength() + 1;
		assertDefAt(service, "app/Main.hx", firstExt, "ext/IntTools.hx", "doubled", "first using call");
		assertDefAt(service, "app/Main.hx", secondExt, "ext/IntTools.hx", "doubled", "chained using call");
		assertDefAt(service, "app/Main.hx", plusExt, "ext/IntTools.hx", "plus", "chained using call 2");
		assertDefAt(service, "app/Main.hx", staticCall, "ext/IntTools.hx", "doubled", "direct static call");
		var extHover = service.hover("app/Main.hx", firstExt);
		if (extHover == null || !extHover.contains("doubled"))
			throw 'using extension hover failed: $extHover';
		var extRefs = service.references("ext/IntTools.hx", byteOf(toolsSrc, "doubled") + 1);
		if (extRefs.length != 4)
			throw 'using extension references expected 4 (decl + 2 using + 1 static), got ${extRefs.length}';
		var extRename = service.rename("app/Main.hx", secondExt, "twice");
		if (extRename.length != 4)
			throw 'using extension rename expected 4 edits, got ${extRename.length}';
		println("PASS: using static extension navigation, hover, references, and rename");
	}

	static function testPropertiesStructsAnonymousTypedefsEnumsTypeParams():Void {
		var service = new LanguageService("stdlib", null, true),
			source = 'typedef Point = { x:Int, y:Int };\n'
				+ 'struct Vec2 { public var x:Int; public var y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } }\n'
				+ 'class Meter {\n'
				+ '  var _v:Int = 0;\n'
				+ '  public var value(get, set):Int;\n'
				+ '  function get_value():Int return _v;\n'
				+ '  function set_value(v:Int):Int return _v = v;\n'
				+ '  public function new() {}\n'
				+ '}\n'
				+ 'enum Event { Click(pos:Int); Quit; }\n'
				+ 'class Pair<T> {\n'
				+ '  public var first:T;\n'
				+ '  public function new(first:T) this.first = first;\n'
				+ '  public function get():T return first;\n'
				+ '  public function swap<T>(other:T):T return other;\n'
				+ '}\n'
				+ 'function origin():Point return { x: 0, y: 0 };\n'
				+ 'function main():Int {\n'
				+ '  var m = new Meter();\n'
				+ '  m.value = 10;\n'
				+ '  var mv = m.value;\n'
				+ '  var v = new Vec2(1, 2);\n'
				+ '  var vx = v.x;\n'
				+ '  var p:Point = { x: 3, y: 4 };\n'
				+ '  var px = p.x + origin().x;\n'
				+ '  var ev = Event.Click(5);\n'
				+ '  var evVal = switch ev { case Event.Click(pos): pos; case Event.Quit: 0; };\n'
				+ '  var nums = [1, 2, 3];\n'
				+ '  var sum = 0;\n'
				+ '  for (entry in nums) sum += entry;\n'
				+ '  var doubled = [for (el in nums) el * 2];\n'
				+ '  return mv + vx + px + evVal + sum + doubled.length;\n'
				+ '}\n';
		service.update("Rich.hx", source);
		service.analyze("Rich");
		// 1. Property accessor read & write (`m.value = 10`, `m.value`)
		var propWritePos = byteOf(source, "m.value = 10") + 2,
			propReadPos = byteOf(source, "var mv = m.value") + "var mv = m.".byteLength() + 1;
		assertDefAt(service, "Rich.hx", propWritePos, "Rich.hx", "value", "property write def");
		assertDefAt(service, "Rich.hx", propReadPos, "Rich.hx", "value", "property read def");
		var propRefs = service.references("Rich.hx", propReadPos);
		if (propRefs.length != 3)
			throw 'property value references expected 3 (decl + write + read), got ${propRefs.length}';
		var propRename = service.rename("Rich.hx", propWritePos, "reading");
		if (propRename.length != 3)
			throw 'property value rename expected 3 edits, got ${propRename.length}';
		// 2. Struct field (`v.x`) isolated from `Point.x`
		var structXPos = byteOf(source, "v.x") + 2;
		assertDefAt(service, "Rich.hx", structXPos, "Rich.hx", "x:Int", "struct field def");
		assertTypeDefAt(service, "Rich.hx", byteOf(source, "var v = new Vec2") + 4, "Rich.hx", "struct Vec2",
			"struct typeDef");
		// 3. Anonymous structure fields & typedef Point
		var pVarPos = byteOf(source, "var p:Point") + 4;
		assertTypeDefAt(service, "Rich.hx", pVarPos, "Rich.hx", "typedef Point", "typedef Point typeDef");
		var pxPos = byteOf(source, "p.x +") + 2,
			originXPos = byteOf(source, "origin().x") + "origin().".byteLength();
		assertDefAt(service, "Rich.hx", pxPos, "Rich.hx", "x", "typedef anon field p.x def");
		assertDefAt(service, "Rich.hx", originXPos, "Rich.hx", "x", "typedef anon field origin().x def");
		var pxHover = service.hover("Rich.hx", pxPos);
		if (pxHover != "x:Int")
			throw 'anonymous field hover expected "x:Int", got "$pxHover"';
		var pointXRefs = service.references("Rich.hx", pxPos);
		// typedef { x:Int }, { x: 0 }, { x: 3 }, p.x, origin().x = 5 (NOT Vec2.x!)
		if (pointXRefs.length != 5)
			throw 'Point.x references expected 5 (isolated from Vec2.x), got ${pointXRefs.length}';
		var pointXRename = service.rename("Rich.hx", pxPos, "px");
		if (pointXRename.length != 5)
			throw 'Point.x rename expected 5 edits, got ${pointXRename.length}';
		// 4. Enum qualifier (`Event` in `Event.Click`) & switch pattern binding (`pos`)
		assertDefAt(service, "Rich.hx", byteOf(source, "Event.Click(5)") + 1, "Rich.hx", "enum Event",
			"enum qualifier def");
		assertDefAt(service, "Rich.hx", byteOf(source, "Event.Click(5)") + "Event.".byteLength() + 1, "Rich.hx",
			"Click", "enum case def");
		var patternPos = byteOf(source, "Click(pos): pos") + "Click(pos): ".byteLength() + 1;
		assertDefAt(service, "Rich.hx", patternPos, "Rich.hx", "pos", "switch pattern binding def");
		var patternRefs = service.references("Rich.hx", patternPos);
		if (patternRefs.length != 2)
			throw 'switch pattern binding references expected 2, got ${patternRefs.length}';
		// 5. Type parameters (`Pair<T>` vs shadowing `swap<T>`)
		var classTDecl = byteOf(source, "class Pair<T>") + "class Pair<".byteLength(),
			fieldTUse = byteOf(source, "first:T") + "first:".byteLength(),
			methodTDecl = byteOf(source, "swap<T>") + "swap<".byteLength(),
			methodTUse = byteOf(source, "other:T") + "other:".byteLength();
		var fieldTDef = service.definition("Rich.hx", fieldTUse),
			methodTDef = service.definition("Rich.hx", methodTUse);
		if (fieldTDef == null || fieldTDef.span.start != classTDecl)
			throw 'class type param ref did not jump to class <T>';
		if (methodTDef == null || methodTDef.span.start != methodTDecl)
			throw 'shadowing method type param ref did not jump to method <T>';
		var classTRefs = service.references("Rich.hx", fieldTUse);
		if (classTRefs.length != 4)
			throw 'Pair<T> references expected 4 (<T>, first:T, new(first:T), get():T), got ${classTRefs.length}';
		var methodTRefs = service.references("Rich.hx", methodTUse);
		if (methodTRefs.length != 3)
			throw 'swap<T> references expected 3 (<T>, other:T, :T), got ${methodTRefs.length}';
		var methodTRename = service.rename("Rich.hx", methodTUse, "U");
		if (methodTRename.length != 3)
			throw 'swap<T> rename expected 3 edits, got ${methodTRename.length}';
		// 6. `for`-in loop variable & array comprehension variable
		var forUse = byteOf(source, "sum += entry") + "sum += ".byteLength() + 1;
		assertDefAt(service, "Rich.hx", forUse, "Rich.hx", "entry", "for-in var def");
		if (service.references("Rich.hx", forUse).length != 2)
			throw 'for-in var references expected 2';
		var compUse = byteOf(source, "el * 2") + 1;
		assertDefAt(service, "Rich.hx", compUse, "Rich.hx", "el", "comprehension var def");
		if (service.references("Rich.hx", compUse).length != 2)
			throw 'comprehension var references expected 2';
		println("PASS: properties, structs, anonymous typedefs, enums, type params, and loop/pattern locals");
	}

	static function testCrossModuleAliasesWildcardsAndQualifiedTypes():Void {
		var service = new LanguageService("stdlib", null, true),
			leftWidget =
				"package left;\nclass Widget { public function new() {} public static function create():Widget return new Widget(); }\n",
			rightWidget =
				"package right;\nclass Widget { public function new() {} public static function create():Widget return new Widget(); }\n",
			useExplicit =
				"package app;\nimport left.Widget;\nclass UseLeft { public var w:Widget; public function new() w = Widget.create(); }\n",
			useAlias =
				"package app;\nimport left.Widget as LWidget;\nfunction makeAliased():LWidget { var a:LWidget = new LWidget(); return LWidget.create(); }\n",
			useWildcard =
				"package app;\nimport right.*;\nfunction makeWildcard():Widget return new Widget();\n",
			useQualified =
				"package app;\nfunction makeQualified():left.Widget return left.Widget.create();\n",
			mainSrc =
				"package app;\nimport app.UseLeft;\nimport app.UseAlias;\nimport app.UseWildcard;\nimport app.UseQualified;\n"
				+ "function main():Void { new UseLeft(); UseAlias.makeAliased(); UseWildcard.makeWildcard(); UseQualified.makeQualified(); }\n";
		service.update("left/Widget.hx", leftWidget);
		service.update("right/Widget.hx", rightWidget);
		service.update("app/UseLeft.hx", useExplicit);
		service.update("app/UseAlias.hx", useAlias);
		service.update("app/UseWildcard.hx", useWildcard);
		service.update("app/UseQualified.hx", useQualified);
		service.update("app/Main.hx", mainSrc);
		service.analyze("app.Main");
		// 1. Explicit `import left.Widget` disambiguated despite `right.Widget` existing!
		assertDefAt(service, "app/UseLeft.hx", byteOf(useExplicit, "w:Widget") + 3, "left/Widget.hx", "Widget",
			"explicit import type ref");
		assertDefAt(service, "app/UseLeft.hx", byteOf(useExplicit, "Widget.create") + 2, "left/Widget.hx", "Widget",
			"explicit import static qualifier");
		assertTypeDefAt(service, "app/UseLeft.hx", byteOf(useExplicit, "w = Widget") + 0, "left/Widget.hx", "Widget",
			"typeDef on field w");
		// 2. `import left.Widget as LWidget`
		assertDefAt(service, "app/UseAlias.hx", byteOf(useAlias, "):LWidget") + 3, "left/Widget.hx", "Widget",
			"alias return type");
		assertDefAt(service, "app/UseAlias.hx", byteOf(useAlias, "a:LWidget") + 3, "left/Widget.hx", "Widget",
			"alias local type");
		assertDefAt(service, "app/UseAlias.hx", byteOf(useAlias, "new LWidget") + 5, "left/Widget.hx", "Widget",
			"alias new expr");
		assertDefAt(service, "app/UseAlias.hx", byteOf(useAlias, "LWidget.create") + 2, "left/Widget.hx", "Widget",
			"alias static qualifier");
		assertTypeDefAt(service, "app/UseAlias.hx", byteOf(useAlias, "var a:LWidget") + 4, "left/Widget.hx", "Widget",
			"typeDef on aliased local");
		// 3. Wildcard `import right.*` disambiguated despite `left.Widget` existing!
		assertDefAt(service, "app/UseWildcard.hx", byteOf(useWildcard, "):Widget") + 3, "right/Widget.hx", "Widget",
			"wildcard return type");
		assertDefAt(service, "app/UseWildcard.hx", byteOf(useWildcard, "new Widget") + 5, "right/Widget.hx", "Widget",
			"wildcard new expr");
		// 4. Package-qualified `left.Widget` and `left.Widget.create()`
		assertDefAt(service, "app/UseQualified.hx", byteOf(useQualified, ":left.Widget") + ":left.".byteLength() + 1,
			"left/Widget.hx", "Widget", "package-qualified return type");
		assertDefAt(service, "app/UseQualified.hx",
			byteOf(useQualified, "left.Widget.create") + "left.".byteLength() + 1, "left/Widget.hx", "Widget",
			"package-qualified static qualifier");
		assertDefAt(service, "app/UseQualified.hx",
			byteOf(useQualified, "left.Widget.create") + "left.Widget.".byteLength() + 1, "left/Widget.hx", "create",
			"package-qualified static method");
		// 5. Cross-module references on `left.Widget` include explicit, aliased, and qualified uses — ZERO hits in `right/Widget.hx` or `UseWildcard.hx`!
		var leftRefs = service.references("left/Widget.hx", byteOf(leftWidget, "class Widget") + 7);
		var refPaths:Map<String, Int> = [];
		for (loc in leftRefs)
			refPaths.set(loc.path, (refPaths.get(loc.path) ?? 0) + 1);
		if (refPaths.exists("right/Widget.hx") || refPaths.exists("app/UseWildcard.hx"))
			throw 'left.Widget references leaked into right.Widget/UseWildcard: $refPaths';
		if ((refPaths.get("app/UseLeft.hx") ?? 0) < 3 || (refPaths.get("app/UseAlias.hx") ?? 0) < 4
			|| (refPaths.get("app/UseQualified.hx") ?? 0) < 2)
			throw 'left.Widget references missed cross-module uses: $refPaths';
		// 6. Rename `left.Widget` -> `Panel`: renames `left.Widget` and non-aliased uses, NEVER overwrites `LWidget`, NEVER touches `right.Widget`!
		var leftRename = service.rename("left/Widget.hx", byteOf(leftWidget, "class Widget") + 7, "Panel");
		if (leftRename.length < 7)
			throw 'left.Widget rename expected >= 7 edits, got ${leftRename.length}';
		for (edit in leftRename) {
			if (edit.path == "right/Widget.hx" || edit.path == "app/UseWildcard.hx")
				throw 'left.Widget rename leaked into ${edit.path}';
			var original = edit.span.file.slice(edit.span.start, edit.span.end);
			if (original != "Widget")
				throw 'left.Widget rename corrupted non-matching token "$original" in ${edit.path}';
		}
		println("PASS: cross-module aliases, wildcards, package-qualified types, references, and rename");
	}

	static function testLspProtocolEndToEndAndAbstracts():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/TypeAwareLsp.hx",
			source = 'package workspace;\n'
				+ 'using workspace.TypeAwareLsp.Ext;\n'
				+ 'abstract Meter(Float) {\n'
				+ '  public function new(v:Float) this = v;\n'
				+ '  public function toKm():Float return this / 1000.0;\n'
				+ '}\n'
				+ 'enum abstract Color(Int) {\n'
				+ '  var Red = 1;\n'
				+ '  var Blue = 2;\n'
				+ '}\n'
				+ 'class Ext {\n'
				+ '  public static function wrap<T>(v:T):Array<T> return [v];\n'
				+ '}\n'
				+ 'interface Greeter {\n'
				+ '  function greet():String;\n'
				+ '}\n'
				+ 'class Friendly implements Greeter {\n'
				+ '  public function new() {}\n'
				+ '  public function greet():String return "hi";\n'
				+ '}\n'
				+ 'class Loud extends Friendly {\n'
				+ '  override public function greet():String return super.greet() + "!";\n'
				+ '}\n'
				+ 'class UnrelatedGreeter {\n'
				+ '  public function new() {}\n'
				+ '  public function greet():String return "nope";\n'
				+ '}\n'
				+ 'function main():Int {\n'
				+ '  var m = new Meter(500.0);\n'
				+ '  var km = m.toKm();\n'
				+ '  var col = Color.Red;\n'
				+ '  var g:Greeter = new Loud();\n'
				+ '  var wrapped = g.wrap();\n'
				+ '  var u = new UnrelatedGreeter();\n'
				+ '  return wrapped[0].greet().byteLength() + u.greet().byteLength() + (km > 0 && col == Color.Red ? 1 : 0);\n'
				+ '}\n',
			doc = new LspDocument(uri, "/workspace/TypeAwareLsp.hx", 1, source);
		request(protocol, '{"jsonrpc":"2.0","id":950,"method":"initialize","params":{}}');
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		// 1. Abstract method definition + typeDefinition on abstract local
		var toKmDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 951,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: doc.position(ByteOffset.of(byteOf(source, "m.toKm()") + 3))}
		}));
		var meterTypeDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 952,
			method: "textDocument/typeDefinition",
			params: {textDocument: {uri: uri}, position: doc.position(ByteOffset.of(byteOf(source, "var m =") + 4))}
		}));
		if (toKmDef.result == null || toKmDef.result.range.start.line != 4)
			throw 'LSP abstract method definition failed: ${DynamicJson.stringify(toKmDef)}';
		if (meterTypeDef.result == null || meterTypeDef.result.range.start.line != 2)
			throw 'LSP abstract typeDefinition failed: ${DynamicJson.stringify(meterTypeDef)}';
		// 2. Enum abstract qualifier + value definition + typeDefinition
		var colorQualDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 953,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: doc.position(ByteOffset.of(byteOf(source, "Color.Red") + 1))}
		}));
		var colorValDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 954,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: doc.position(ByteOffset.of(byteOf(source, "Color.Red") + "Color.".byteLength() + 1))
			}
		}));
		if (colorQualDef.result == null || colorQualDef.result.range.start.line != 6)
			throw 'LSP enum abstract qualifier definition failed: ${DynamicJson.stringify(colorQualDef)}';
		if (colorValDef.result == null || colorValDef.result.range.start.line != 7)
			throw 'LSP enum abstract value definition failed: ${DynamicJson.stringify(colorValDef)}';
		// 3. Generic static extension (`g.wrap()`) + chained `wrapped[0].greet()`
		var wrapDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 955,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: doc.position(ByteOffset.of(byteOf(source, "g.wrap()") + 3))}
		}));
		var wrapHover = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 956,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: doc.position(ByteOffset.of(byteOf(source, "g.wrap()") + 3))}
		}));
		if (wrapDef.result == null || wrapDef.result.range.start.line != 11)
			throw 'LSP using generic extension definition failed: ${DynamicJson.stringify(wrapDef)}';
		if (wrapHover.result == null || !(cast wrapHover.result.contents.value:String).contains("wrap"))
			throw 'LSP using generic extension hover failed: ${DynamicJson.stringify(wrapHover)}';
		// 4. Chained indexed interface call `wrapped[0].greet()` -> definition, implementation, references, rename, highlights
		var chainedGreetPos = doc.position(ByteOffset.of(byteOf(source, "wrapped[0].greet()")
			+ "wrapped[0].".byteLength() + 2));
		var greetDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 957,
			method: "textDocument/definition",
			params: {textDocument: {uri: uri}, position: chainedGreetPos}
		}));
		var greetImpls = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 958,
			method: "textDocument/implementation",
			params: {textDocument: {uri: uri}, position: chainedGreetPos}
		}));
		var greetRefs = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 959,
			method: "textDocument/references",
			params: {textDocument: {uri: uri}, position: chainedGreetPos, context: {includeDeclaration: true}}
		}));
		var greetHighlights = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 960,
			method: "textDocument/documentHighlight",
			params: {textDocument: {uri: uri}, position: chainedGreetPos}
		}));
		var greetRename = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 961,
			method: "textDocument/rename",
			params: {textDocument: {uri: uri}, position: chainedGreetPos, newName: "salute"}
		}));
		if (greetDef.result == null || greetDef.result.range.start.line != 14)
			throw 'LSP chained interface call definition failed: ${DynamicJson.stringify(greetDef)}';
		if (greetImpls.result.length != 2)
			throw 'LSP chained interface call implementation expected 2 (Friendly, Loud), got ${greetImpls.result.length}';
		// Greeter.greet + Friendly.greet + Loud.greet + super.greet() + wrapped[0].greet() = 5 (NOT UnrelatedGreeter.greet or u.greet()!)
		if (greetRefs.result.length != 5)
			throw 'LSP chained interface call references expected 5 (isolated from UnrelatedGreeter), got ${greetRefs.result.length}';
		if (greetHighlights.result.length != 5)
			throw 'LSP chained interface call highlights expected 5, got ${greetHighlights.result.length}';
		if (greetRename.result.documentChanges[0].edits.length != 5)
			throw 'LSP chained interface call rename expected 5 edits, got ${greetRename.result.documentChanges[0].edits.length}';
		println("PASS: LSP end-to-end protocol navigation for abstracts, enum abstracts, @:using generics, and chained interface dispatch");
	}
}
