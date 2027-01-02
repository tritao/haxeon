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
import LspTestSupport.utf16Of;
import LspTestSupport.utf16OfLast;
import LspTestSupport.watchedFileMessage;
import LspTestSupport.workspaceFolderChange;
import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.fs.FileTree;
import std.memory.Collector;
import std.process.Environment;
import workspace.FileUri;

class LspRecoveryNavigationMain {
	/**
	 * Bounded heap headroom above the worker's post-GC baseline for multi-config tests.
	 * Measured locally (3 standalone runs): ~5.2-5.5 MiB delta (~45-46 MiB total) for `scopedMultiConfigWorkspace` and
	 * ~0.5 MiB delta for `inMemoryImplicitSdkConfiguration`; in a shared worker after all other `Lsp*` mains: ~0.5 MiB
	 * delta (~258 MiB total). A 256 MiB ceiling above the worker baseline leaves generous headroom for Windows/macOS/Linux
	 * allocator variance without letting ambient heap from earlier mains trip configuration eviction or disabling the
	 * regression check with `Int64.MAX`.
	 */
	static final CONFIGURATION_HEAP_HEADROOM:Int64 = 256 * 1024 * 1024;

	static function main():Void {
		recoveredDefinitionNavigation();
		recoveredTypeNavigation();
		dependencyFixInvalidatesFailedCache();
		astBackedImportNavigation();
		scopedMultiConfigWorkspace();
		inMemoryImplicitSdkConfiguration();
		workspaceRenameRequiresResolved();
		hoverOnToleratedUnresolvedTypes();
		closedFileSourcePositions();
		partialBodyEditing();
		println("PASS: LSP recovery, navigation, hover, rename, and closed-file source positions");
	}

	static function recoveredTypeNavigation():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///app/Holder.hx";
		service.update("left/Widget.hx", "package left; class Widget {}");
		service.update("right/Widget.hx", "package right; class Widget {}");
		var source =
			"package app; import left.Widget; import missing.Dependency; class Holder { final view:Widget; public function new(view:Widget) { this.view = view; } public function get():Widget return this.view; }";
		protocol.handle(DynamicJson.stringify({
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
			utf16Of(source, "view:Widget") + 1,
			utf16Of(source, "= view") + 3,
			utf16OfLast(source, "this.view") + 6,
			utf16Of(source, "get()") + 1
		]) {
			var response = request(protocol, DynamicJson.stringify({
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
					+ DynamicJson.stringify(response);
		}
		var unknown = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8812,
			method: "textDocument/typeDefinition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: 0}
			}
		}));
		// A missing import no longer fails the file: it is a diagnostic on the import, and the position names no type.
		var failure:Dynamic = DynamicJson.parse(unknown[0]);
		if (failure.error != null || failure.result != null)
			throw "type navigation on a declaration-free position of a file with a missing import: "
				+ DynamicJson.stringify(failure);
		var rename = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8813,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16OfLast(source, "this.view") + 6},
				newName: "renamed"
			}
		}));
		var renameFailure:Dynamic = DynamicJson.parse(rename[0]);
		var renameMessage:String = renameFailure.error == null ? "" : renameFailure.error.message;
		if (renameFailure.error == null || !renameMessage.contains("Missing module"))
			throw "rename failure did not explain incomplete analysis";
		// Two imports with the same short name cannot safely identify a declaration.
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [
					{text: source.replace("import left.Widget;", "import left.Widget; import right.Widget;")}
				]
			}
		}));
		var ambiguous = service.typeDefinition("/app/Holder.hx",
			byteOfLast(source.replace("import left.Widget;", "import left.Widget; import right.Widget;"),
			"this.view") + 6);
		if (ambiguous != null)
			throw "recovered type navigation guessed between ambiguous imports";
		var genericSource =
			"package app; import left.Widget; import missing.Dependency; class Holder { public function take<Widget>(value:Widget):Widget return value; }";
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 3},
				contentChanges: [{text: genericSource}]
			}
		}));
		if (service.typeDefinition("/app/Holder.hx", byteOfLast(genericSource, "value") + 1) != null)
			throw "recovered type navigation confused a generic parameter with an imported class";
		println("PASS: declared type navigation survives dependency errors, imports stay unambiguous and failures report their cause");
	}

	static function recoveredDefinitionNavigation():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/Active.hx";
		var source =
			"import missing.Dependency; class Active { final view:Int; public function new(view:Int) { this.view = view; } public function read():Int return this.view; }";
		protocol.handle(DynamicJson.stringify({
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
		for (offset in [utf16Of(source, "this.view") + 6, utf16OfLast(source, "this.view") + 6]) {
			var response = request(protocol, DynamicJson.stringify({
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
				|| response.result.range.start.character != utf16Of(source, "view:Int"))
				throw "this.member navigation failed with a broken dependency: " + DynamicJson.stringify(response);
		}
		var local = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8802,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16Of(source, "= view") + 3}
			}
		}));
		if (local.result == null || local.result.range.start.character != utf16Of(source, "new(view") + 4)
			throw "recovered member lookup confused a shadowing parameter with the field";
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: 2},
				contentChanges: [{text: "\n\n" + source}]
			}
		}));
		var moved = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8803,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 2, character: utf16Of(source, "this.view") + 6}
			}
		}));
		if (moved.result == null || moved.result.range.start.line != 2)
			throw "recovered navigation reused pre-edit declaration spans";
		var renameResponses = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8804,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: uri},
				position: {line: 2, character: utf16Of(source, "this.view") + 6},
				newName: "renamed"
			}
		}));
		var rename:Dynamic = DynamicJson.parse(renameResponses[0]);
		if (rename.error == null || rename.error.code != -32801)
			throw "navigation fallback weakened rename freshness protection";
		println("PASS: current recovered this.member definitions, shadowing and edits with broken dependencies; rename remains protected");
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
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: depUri, languageId: "haxe", version: 1, text: brokenDep}}
		}));
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: mainUri, languageId: "haxe", version: 1, text: mainSource}}
		}));
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9101,
			method: "textDocument/hover",
			params: {textDocument: {uri: mainUri}, position: {line: 0, character: utf16OfLast(mainSource, "n;") + 1}}
		}));
		if (service.isCurrent("/workspace/dep/UseDep.hx"))
			throw "broken dependency unexpectedly produced a current dependent snapshot";
		protocol.handle(documentChangeMessage(depUri, 2, fixedDep));
		var recovered = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9102,
			method: "textDocument/hover",
			params: {textDocument: {uri: mainUri}, position: {line: 0, character: utf16OfLast(mainSource, "n;") + 1}}
		}));
		if (!service.isCurrent("/workspace/dep/UseDep.hx") || recovered.result == null)
			throw "fixing a dependency did not invalidate the dependent's failed analysis cache";
		println("PASS: fixing a dependency invalidates a previously failed dependent under deferred diagnostics");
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
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: helperUri, languageId: "haxe", version: 1, text: helperSource}}
		}));
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: mainUri, languageId: "haxe", version: 1, text: brokenSource}}
		}));
		var aliasDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9110,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(byteOf(brokenSource, "as H") + 3))
			}
		}));
		if (aliasDef.result == null || aliasDef.result.uri != helperUri || aliasDef.result.range.start.line != 1)
			throw "AST-backed import alias definition failed: " + DynamicJson.stringify(aliasDef);
		var memberDef = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9111,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(byteOf(brokenSource, ".answer") + 2))
			}
		}));
		if (memberDef.result == null || memberDef.result.uri != helperUri || memberDef.result.range.start.line != 2)
			throw "AST-backed static import member definition failed: " + DynamicJson.stringify(memberDef);
		var memberHover = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9112,
			method: "textDocument/hover",
			params: {
				textDocument: {uri: mainUri},
				position: brokenDoc.position(ByteOffset.of(byteOf(brokenSource, ".answer") + 2))
			}
		}));
		if (memberHover.result == null
			|| !(memberHover.result.contents.value:String).contains("answer"))
			throw "AST-backed import hover failed: " + DynamicJson.stringify(memberHover);
		println("PASS: AST-backed import definition and hover resolve aliases and static members even in broken files");
	}

	/** Two-project workspaces keep both compilers cached and isolate each project's sources. */
	static function scopedMultiConfigWorkspace():Void {
		var base = Paths.normalize(HostFiles.fullPath("out")) + "/lsp-scoped-multi-"
			+ SystemRandom.next(0x7fffffff);
		try {
			HostFiles.createDirectory(base + "/proj-a/src");
			HostFiles.createDirectory(base + "/proj-b/src");
			HostFiles.writeText(base + "/proj-a/build.hxml", "-cp src\n-main AppA\n");
			HostFiles.writeText(base + "/proj-b/build.hxml", "-cp src\n-main AppB\n");
			var pathA = base + "/proj-a/src/AppA.hx",
				pathB = base + "/proj-b/src/AppB.hx",
				sourceA = "class AppA { public static function main():Int return 1; }",
				sourceB = "class AppB { public static function main():Int return 2; }";
			HostFiles.writeText(pathA, sourceA);
			HostFiles.writeText(pathB, sourceB);
			var service = new LanguageService("stdlib", null, true),
				protocol = LspProtocol.over(service);
			Collector.collectFully();
			var heapBaseline = Collector.heapBytes();
			service.configurationHeapBudget = heapBaseline + CONFIGURATION_HEAP_HEADROOM;
			if (service.configurationCompilerLimit != 3)
				throw 'expected configurationCompilerLimit == 3, got ${service.configurationCompilerLimit}';
			request(protocol, DynamicJson.stringify({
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
			var wsDiag = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 9121,
				method: "workspace/diagnostic",
				params: {previousResultIds: []}
			}));
			var uris = [for (item in cast(wsDiag.result.items, Array<Dynamic>)) ValueText.of(item.uri)];
			if (uris.indexOf(FileUri.fromPath(pathA)) < 0 || uris.indexOf(FileUri.fromPath(pathB)) < 0)
				throw "multi-config workspace/diagnostic omitted a project's module: " + uris;
			@:privateAccess protocol.localService();
			var heapAfter = Collector.heapBytes();
			if (heapAfter > service.configurationHeapBudget)
				throw 'scopedMultiConfigWorkspace exceeded heap budget: $heapAfter > ${service.configurationHeapBudget} (baseline=$heapBaseline)';
			if (!service.compiler.modules.exists("AppA") || service.compiler.modules.exists("AppB"))
				throw "multi-config workspace/diagnostic did not restore the user's active configuration";
		} catch (failure:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw failure;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: two-project workspaces scope sources per configuration and restore active configuration");
	}

	/** Loose unconfigured workspaces build their implicit SDK configuration purely in memory without touching TEMP. */
	static function inMemoryImplicitSdkConfiguration():Void {
		var tempRoot = Environment.variable("TEMP") ?? Environment.variable("TMP") ?? Environment.variable("TMPDIR")
			?? "/tmp",
			base = Paths.normalize(HostFiles.fullPath(tempRoot)) + "/lsp-implicit-sdk-"
				+ SystemRandom.next(0x7fffffff);
		try {
			HostFiles.createDirectory(base + "/loose");
			HostFiles.createDirectory(base + "/sdk/packages/demo/src/demo");
			HostFiles.writeText(base + "/sdk/packages/demo/haxeon.toml",
				'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "demo"\n');
			HostFiles.writeText(base + "/sdk/packages/demo/src/demo/Thing.hx",
				"package demo; class Thing { public static function ok():Int return 7; }");
			var loosePath = base + "/loose/Main.hx",
				looseUri = FileUri.fromPath(loosePath),
				looseSource = "import demo.Thing; class Main { public static function main():Int return Thing.ok(); }";
			HostFiles.writeText(loosePath, looseSource);
			var service = new LanguageService("stdlib", null, true),
				protocol = LspProtocol.over(service);
			Collector.collectFully();
			var heapBaseline = Collector.heapBytes();
			service.configurationHeapBudget = heapBaseline + CONFIGURATION_HEAP_HEADROOM;
			protocol.project.bundledPackages = base + "/sdk/packages";
			request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 9130,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(base + "/loose")}
			}));
			var implicit = protocol.project.implicitConfiguration;
			if (implicit == null || implicit.file.contains("haxeon-lsp-implicit")
				|| HostFiles.exists(implicit.file))
				throw "implicit SDK configuration was missing or wrote a manifest to disk";
			protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: looseUri, languageId: "haxe", version: 1, text: looseSource}}
			}));
			if (!service.isCurrent(protocol.project.compilerPath(loosePath)))
				throw "in-memory implicit SDK configuration did not resolve bundled package";
			var heapAfter = Collector.heapBytes();
			if (heapAfter > service.configurationHeapBudget)
				throw 'inMemoryImplicitSdkConfiguration exceeded heap budget: $heapAfter > ${service.configurationHeapBudget} (baseline=$heapBaseline)';
		} catch (failure:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw failure;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: loose-file implicit SDK configuration resolves bundled packages purely in memory");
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
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: cleanUri, languageId: "haxe", version: 1, text: cleanSource}}
		}));
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: unresolvedUri, languageId: "haxe", version: 1, text: unresolvedSource}}
		}));
		var renameResponses = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9140,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: cleanUri},
				position: {line: 0, character: utf16Of(cleanSource, "target") + 2},
				newName: "renamedTarget"
			}
		}));
		var rename:Dynamic = DynamicJson.parse(renameResponses[0]);
		if (rename.error == null || rename.error.code != -32801)
			throw "rename proceeded despite an unresolved name in another workspace module: " + renameResponses[0];
		println("PASS: rename refuses when another workspace module has a tolerated unresolved name");
	}

	static function hoverOnToleratedUnresolvedTypes():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/Foo.hx",
			source = "class Foo extends MissingBase { public function bar(x:UnknownType):Int return 1; }";
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var classHover = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9150,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Of(source, "Foo") + 1}}
		}));
		if (classHover.result == null)
			throw "hover on class with tolerated missing supertype returned null: " + DynamicJson.stringify(classHover);
		var methodHover = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9151,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Of(source, "bar") + 1}}
		}));
		if (methodHover.result == null)
			throw "hover on method with tolerated unresolved parameter type returned null: "
				+ DynamicJson.stringify(methodHover);
		println("PASS: hover on declarations with tolerated unresolved types succeeds without internal error");
	}

	/**
	 * Closed-file range conversions reuse `ModuleState.source` directly and must produce exact UTF-16 positions across
	 * CRLF line endings, multi-byte BMP characters, non-BMP surrogate pairs, and repeated lookups.
	 */
	static function closedFileSourcePositions():Void {
		var base = Paths.normalize(HostFiles.fullPath("out")) + "/lsp-closed-positions-"
			+ SystemRandom.next(0x7fffffff);
		try {
			closedFileSourcePositionsAt(base);
		} catch (failure:Dynamic) {
			FileTree.removeAll(base).unwrap();
			throw failure;
		}
		FileTree.removeAll(base).unwrap();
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
		HostFiles.createDirectory(base + "/src");
		HostFiles.writeText(base + "/haxeon.toml",
			'version = 1\nentry = "OpenEntry"\nsourceRoots = ["src"]\n\n[package]\nname = "closedpos"\n');
		HostFiles.writeText(openPath, openSource);
		HostFiles.writeText(closedPath, closedSource);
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
		request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9200,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(base)}
		}));
		// Repeated workspaceSymbol/resolve lookups against an unopened CRLF + non-ASCII + surrogate-pair file.
		var symbols = request(protocol, DynamicJson.stringify({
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
			throw "workspace/symbol did not find ClosedTarget.target: " + DynamicJson.stringify(symbols.result);
		var resolvedFirst = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9202,
			method: "workspaceSymbol/resolve",
			params: targetSymbol
		})),
			resolvedSecond = request(protocol, DynamicJson.stringify({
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
			|| (resolvedSlice.startsWith("function target")
			&& resolvedRange.start.character == 29))
			|| DynamicJson.stringify(resolvedSecond.result.location)
			!= DynamicJson.stringify(resolvedFirst.result.location))
			throw "workspaceSymbol/resolve returned wrong closed-file UTF-16/CRLF range: "
				+ DynamicJson.stringify(resolvedFirst.result) + " slice=" + resolvedSlice;
		// Open only OpenEntry.hx; ClosedTarget.hx stays closed for definition, references, call hierarchy, and rename.
		protocol.handle(DynamicJson.stringify({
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
		var definition = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9204,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(byteOf(openSource, "target") + 2))
			}
		}));
		var definitionRange = definition.result.range,
			definitionSlice = sliceClosed(definitionRange);
		if (Paths.key(FileUri.toPath(definition.result.uri)) != Paths.key(closedPath)
			|| definitionRange.start.line != 1
			|| !((definitionSlice == "target" && definitionRange.start.character == 38
			&& definitionRange.end.character == 44)
			|| (definitionSlice.startsWith("function target")
			&& definitionRange.start.character == 29)))
			throw "textDocument/definition returned wrong closed-file UTF-16/CRLF range: "
				+ DynamicJson.stringify(definition.result) + " slice=" + definitionSlice;
		var prepared = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9205,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(byteOf(openSource, "entry") + 2))
			}
		}));
		if (prepared.result == null || prepared.result.length != 1)
			throw "prepareCallHierarchy did not return OpenEntry.entry";
		var incomingFirst = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9206,
			method: "callHierarchy/incomingCalls",
			params: {item: prepared.result[0]}
		})),
			incomingSecond = request(protocol, DynamicJson.stringify({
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
			|| DynamicJson.stringify(incomingSecond.result) != DynamicJson.stringify(incomingFirst.result))
			throw "callHierarchy/incomingCalls returned inconsistent closed-file results: "
				+ DynamicJson.stringify(incomingFirst.result);
		var fromSlice = sliceClosed(closedIncoming.from.range),
			fromRanges:Array<Dynamic> = cast closedIncoming.fromRanges,
			firstCallSlice = sliceClosed(fromRanges[0]),
			secondCallSlice = sliceClosed(fromRanges[1]);
		if (!((fromSlice == "invoke" && closedIncoming.from.range.start.character == 38)
			|| (fromSlice.startsWith("function invoke")
			&& closedIncoming.from.range.start.character == 29))
			|| fromRanges[0].start.line != 2
			|| fromRanges[1].start.line != 2
			|| !((firstCallSlice == "OpenEntry.entry()" && fromRanges[0].start.character == 58)
			|| (firstCallSlice == "entry" && fromRanges[0].start.character == 68))
			|| !((secondCallSlice == "OpenEntry.entry()" && fromRanges[1].start.character == 78)
			|| (secondCallSlice == "entry" && fromRanges[1].start.character == 88)))
			throw "callHierarchy/incomingCalls returned wrong closed-file UTF-16/CRLF fromRanges: "
				+ DynamicJson.stringify(fromRanges) + ' slices=[$firstCallSlice, $secondCallSlice]';
		// Cross-file callHierarchy/outgoingCalls: open OpenEntry.entry -> closed ClosedTarget.target.
		var openOutgoing = request(protocol, DynamicJson.stringify({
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
				+ DynamicJson.stringify(openOutgoing.result);
		var openToClosedToSlice = sliceClosed(openToClosed.to.range),
			openToClosedRanges:Array<Dynamic> = cast openToClosed.fromRanges,
			openCallSlice = sliceDoc(openDoc, openToClosedRanges[0]);
		if (!((openToClosedToSlice == "target" && openToClosed.to.range.start.character == 38)
			|| (openToClosedToSlice.startsWith("function target")
			&& openToClosed.to.range.start.character == 29))
			|| openToClosedRanges[0].start.line != 1
			|| !((openCallSlice == "target" && openToClosedRanges[0].start.character == 56
			&& openToClosedRanges[0].end.character == 62)
			|| (openCallSlice == "ClosedTarget.target()" && openToClosedRanges[0].start.character == 43)))
			throw "callHierarchy/outgoingCalls (open->closed) returned wrong caller/callee ranges: "
				+ DynamicJson.stringify(openToClosed) + ' toSlice=$openToClosedToSlice callSlice=$openCallSlice';
		// Cross-file callHierarchy/outgoingCalls: closed ClosedTarget.invoke -> open OpenEntry.entry.
		var closedOutgoing = request(protocol, DynamicJson.stringify({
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
				+ DynamicJson.stringify(closedOutgoing.result);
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
				+ DynamicJson.stringify(closedOutRanges) + ' slices=[$closedOutFirst, $closedOutSecond]';
		var references = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9208,
			method: "textDocument/references",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(byteOf(openSource, "entry") + 2)),
				context: {includeDeclaration: true}
			}
		}));
		var closedReferences:Array<Dynamic> = [
			for (location in cast(references.result, Array<Dynamic>))
				if (Paths.key(FileUri.toPath(location.uri)) == Paths.key(closedPath)) location
		];
		closedReferences.sort((left,
			right) -> Math.trunc(left.range.start.character) - Math.trunc(right.range.start.character));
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
				+ DynamicJson.stringify(closedReferences);
		var renamed = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 9209,
			method: "textDocument/rename",
			params: {
				textDocument: {uri: openUri},
				position: openDoc.position(ByteOffset.of(byteOf(openSource, "entry") + 2)),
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
				+ DynamicJson.stringify(renamed.result.documentChanges);
		var closedEdits:Array<Dynamic> = cast closedChange.edits;
		closedEdits.sort((left,
			right) -> Math.trunc(left.range.start.character) - Math.trunc(right.range.start.character));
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
				+ DynamicJson.stringify(closedEdits);
		println("PASS: closed-file LSP lookups reuse SourceFile with exact UTF-16 and CRLF positions");
	}

	/** `file:` URIs are percent-encoded, never form-encoded: a `+` in a path is a plus. */

	static final PARTIAL_HEAD = "package app;\n"
		+ "class Point { public var x:Int; public function new(x:Int) this.x = x; public function norm():Int return x; public function moved(d:Int):Point return new Point(x + d); }\n"
		+ "class Box<T> { public var value:T; public function new(value:T) this.value = value; public function get():T return value; }\n"
		+ "class Util { public static function points():Array<Point> return [new Point(1)]; public static function take(p:Point, n:Int):Int return n; }\n";

	/**
	 * A function body as it is being written: what its statements, around and inside the one that does not parse or type, give
	 * completion, hover, definition and signature help. Each body is an edit of the open document; `|` is the cursor.
	 */
	static function partialBodyEditing():Void {
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = "file:///workspace/app/Partial.hx",
			version = 1;
		request(protocol, '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}');
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: version,
					text: PARTIAL_HEAD + "class Partial { static function run():Void {} }\n"
				}
			}
		}));

		function edit(body:String):{source:String, at:Int} {
			var parts = (PARTIAL_HEAD + "class Partial { static function run():Void {\n" + body + "\n} }\n").split("|"),
				source = parts[0] + parts[1];
			version++;
			protocol.handle(documentChangeMessage(uri, version, source));
			return {source: source, at: parts[0].byteLength()};
		}
		function query(method:String, source:String, at:Int):Dynamic {
			var position = new LspDocument(uri, "/workspace/app/Partial.hx", version,
				source).position(ByteOffset.of(at)),
				response = request(protocol, DynamicJson.stringify({
					jsonrpc: "2.0",
					id: 9000 + version,
					method: 'textDocument/$method',
					params: {textDocument: {uri: uri}, position: {line: position.line, character: position.character}}
				}));
			if (response.error != null)
				throw '$method failed: ' + DynamicJson.stringify(response);
			return response.result;
		}
		function labels(body:String):Array<String> {
			var edited = edit(body),
				result:Dynamic = query("completion", edited.source, edited.at);
			return [for (item in cast(result.items, Array<Dynamic>))(item.label:String)];
		}
		function completes(name:String, body:String, expected:String):Void {
			var found = labels(body);
			// Only members follow a dot: a type of the program among them is the scope's list, the receiver lost.
			if (found.indexOf(expected) < 0 || found.indexOf("Partial") >= 0)
				throw '$name: completion after the dot did not give the members ("$expected"): ' + found.join(",");
		}
		var point = "var p = new Point(1);\n",
			items = "var items = Util.points();\n";

		// A local is offered inside its block only, whether the body types or not.
		function scoped(name:String, body:String, visible:Array<String>, hidden:Array<String>):Void {
			var found = labels(body);
			for (label in visible)
				if (found.indexOf(label) < 0)
					throw '$name: completion lost the local "$label": ' + found.join(",");
			for (label in hidden)
				if (found.indexOf(label) >= 0)
					throw '$name: completion offered the local "$label" outside its block: ' + found.join(",");
		}
		var flag = "var flag = true;\n";
		for (broken in ["", "p.nope;\n"]) {
			var head = flag + point + broken, kind = broken == "" ? "typed" : "recovered";
			scoped('$kind if', head + "if (flag) {\nvar inside = 1;\n}\n|", ["flag"], ["inside"]);
			scoped('$kind inside if', head + "if (flag) {\nvar inside = 1;\n|\n}", ["inside"], []);
			scoped('$kind else', head + "if (flag) {\nvar inside = 1;\n} else {\n|\n}", ["flag"], ["inside"]);
			scoped('$kind after else', head + "if (flag) {} else {\nvar other = 1;\n}\n|", ["flag"], ["other"]);
			scoped('$kind braceless if', head + "if (flag) trace(1);\nelse trace(2);\n|", ["flag"], []);
			scoped('$kind block', head + "{\nvar inside = 1;\n}\n|", ["flag"], ["inside"]);
			scoped('$kind while', head + "while (flag) {\nvar inside = 1;\n}\n|", ["flag"], ["inside"]);
			scoped('$kind do', head + "do {\nvar inside = 1;\n} while (flag);\n|", ["flag"], ["inside"]);
			scoped('$kind for', head + "for (item in [1]) {\nvar inside = item;\n}\n|", ["flag"], ["item", "inside"]);
			scoped('$kind try', head + "try {\nvar inside = 1;\n} catch (e:Exception) {\n|\n}", ["flag", "e"],
				["inside"]);
			scoped('$kind after catch', head + "try {} catch (e:Exception) {\nvar caught = 1;\n}\n|", ["flag"],
				["e", "caught"]);
			scoped('$kind switch', head + "switch (p.x) {\ncase 1:\nvar one = 1;\ncase _:\n|\n}", ["flag"], ["one"]);
			scoped('$kind after switch', head + "switch (p.x) {\ncase _:\nvar one = 1;\n}\n|", ["flag"], ["one"]);
			scoped('$kind lambda', head + "var f = function(arg:Int) {\nvar inside = arg;\n};\n|", ["flag", "f"],
				["arg", "inside"]);
			scoped('$kind block value', head + "var v = {\nvar inside = 1;\ninside;\n};\n|", ["flag", "v"],
				["inside"]);
		}

		// A built-in method's call that fails still gives its local what the method returns.
		completes("failed map", items + "var out = items.map(missing);\nout.|", "push");
		completes("failed filter element", items + "var out = items.filter(1);\nout[0].|", "moved");
		completes("failed join", items + "var out = items.join(1);\nout.|", "contains");
		completes("failed nested map", items + "var out = items.filter(1).map(missing);\nout.|", "push");

		// The receiver of a dot is the expression before it, whatever shape it has.
		completes("local", point + "p.|", "norm");
		completes("statements after the dot", point + "p.|\nvar q = p.x;", "norm");
		completes("index", items + "items[0].|", "moved");
		completes("call of an index", items + "items[0].moved(1).|", "norm");
		completes("generic result", "var b = new Box(new Point(1));\nb.get().|", "norm");
		completes("generic field", "var b = new Box(new Point(1));\nb.value.|", "norm");
		completes("nested generic field", "var b = new Box(new Box(new Point(1)));\nvar value = 1;\nb.value.value.|",
			"norm");
		completes("map value", "var m = new Map<String, Point>();\nm.get(\"k\").|", "norm");
		completes("construction", "new Point(1).|", "norm");
		completes("parentheses", point + "(p.moved(1)).|", "norm");
		completes("string literal", "\"abc\".|", "contains");
		completes("dot on the next line", point + "p.moved(1)\n  .|", "norm");
		completes("safe navigation", "var p:Null<Point> = null;\np?.|", "norm");
		completes("argument of an unclosed call", items + "Util.take(items[0].|", "norm");
		completes("unclosed call before a declaration", point + "Util.take(p.|\nvar z = 1;", "norm");
		completes("unclosed block", point + "if (p.x > 0) {\np.|", "norm");
		completes("interpolation", point + "var s = '${p.|}';", "norm");

		// A member name half written does not type; what is before it still does.
		completes("member prefix", point + "p.mo|", "moved");
		completes("member prefix of an index", items + "items[0].mo|", "moved");
		completes("member prefix of a call", point + "p.moved(1).mo|", "moved");
		completes("member prefix in an argument", point + "Util.take(p.moved(1).mo|, 1);", "moved");

		// Arrow functions, whose parameter's scope ends before the dot.
		completes("arrow parameter", items + "var all = items.map(a -> a.|);", "norm");
		completes("arrow parameter in an unclosed call", items + "items.filter(a -> a.|", "norm");

		// An error elsewhere in the body, or in the header of the block the cursor is in.
		// A built-in method that takes a lambda, whose call does not type.
		completes("failed built-in call with a lambda", items + point + "var bad = items.map(a -> a.nope);\np.|",
			"norm");
		completes("after a type error", point + "var s:String = 1;\np.|", "norm");
		completes("failed if condition", point + "if (p.nope) {\nvar m = p.moved(1);\nm.|\n}", "norm");
		completes("failed else", point + "if (p.nope) {} else {\nvar m = p.moved(1);\nm.|\n}", "norm");
		completes("failed while condition", point + "while (p.nope) {\nvar m = p.moved(1);\nm.|\n}", "norm");
		completes("failed switch subject", point + "switch (p.nope) { default:\nvar m = p.moved(1);\nm.|\n}", "norm");
		completes("failed iterable", point + "for (q in Util.nothing()) {\nvar m = p.moved(1);\nm.|\n}", "norm");
		completes("failed arguments keep the local's type", point + "var k = p.moved(\"s\");\nk.|", "norm");
		completes("failed construction keeps the local's type", "var p = new Point();\np.|", "norm");

		// A failed condition reports its own error, not one for each name the block reads.
		var edited = edit(point + "if (p.nope) {\nvar m = p.moved(1);\nm.norm();\n}\n|");
		var messages = [for (diagnostic in service.diagnostics("/workspace/app/Partial.hx")) diagnostic.message];
		if (messages.length != 1 || !messages[0].contains("nope"))
			throw "a failed condition cascaded: " + messages.join(" / ");

		// Hover and definition inside the statement that fails.
		for (body in [
			point + "Util.take(p.mov|ed(1), \"x\");",
			point + "var s:String = p.mov|ed(1);",
			point + "if (p.nope) { p.mov|ed(1); }",
			point + "p.mov|ed(\"x\");",
			point + "p.mov|ed(1, 2\nvar q = 1;",
			items + "items[0].mov|ed(1);\nitems[0].\n",
		]) {
			edited = edit(body);
			var definition:Dynamic = query("definition", edited.source, edited.at),
				expected = new LspDocument(uri, "/workspace/app/Partial.hx", version,
					edited.source).position(ByteOffset.of(byteOf(edited.source, "moved(d:Int)")));
			if (definition == null || definition.range.start.line != expected.line
				|| definition.range.start.character > expected.character
				|| definition.range.end.character < expected.character)
				throw 'definition was lost in "$body": ' + DynamicJson.stringify(definition);
			var hover:Dynamic = query("hover", edited.source, edited.at);
			if (hover == null || !DynamicJson.stringify(hover).contains("moved(d:Int):Point"))
				throw 'hover was lost in "$body": ' + DynamicJson.stringify(hover);
		}

		// Signature help in a call that is not closed, or does not type yet.
		for (entry in [
			{body: point + "Util.take(p, |", label: "take(p:Point, n:Int)", active: 1},
			{body: point + "p.moved(|", label: "moved(d:Int)", active: 0},
			{body: point + "p.moved(|\nvar q = 1;", label: "moved(d:Int)", active: 0},
			{body: items + "items[0].moved(|", label: "moved(d:Int)", active: 0},
			{body: "var q = new Point(|", label: "new(x:Int)", active: 0}
		]) {
			edited = edit(entry.body);
			var help:Dynamic = query("signatureHelp", edited.source, edited.at);
			if (help == null || !(help.signatures[0].label:String).contains(entry.label)
				|| help.activeParameter != entry.active)
				throw 'signature help in "${entry.body}": ' + DynamicJson.stringify(help);
		}
		// The service's own queries, of a file that is already broken when it is first read.
		var cold = new LanguageService("stdlib", null, true),
			path = "/workspace/app/Partial.hx",
			body = PARTIAL_HEAD
				+ "class Partial { static function run():Void {\nvar items = Util.points();\nif (items.nope) {\nvar first = items[0].moved(1);\nfirst.norm();\n}\nitems[0].\n} }\n",
			state = cold.update(path, body);
		try cold.analyze(state.name) catch (_:compiler.core.Diagnostic.CompileError) {}
		var members = [for (item in cold.complete(path, byteOfLast(body, "items[0].") + 9)) item.label];
		if (members.indexOf("moved") < 0 || members.indexOf("Partial") >= 0)
			throw "service completion after an index in a broken file: " + members.join(",");
		var use = byteOf(body, "first.norm") + 1,
			hover = cold.hover(path, use),
			definition = cold.definition(path, use);
		if (hover == null || !hover.contains("first:app.Point"))
			throw "service hover lost a local under a failed condition: " + hover;
		if (definition == null || definition.span.start > byteOf(body, "first = ")
			|| definition.span.end < byteOf(body, "first = "))
			throw "service definition lost a local under a failed condition";
		if (cold.references(path, byteOf(body, "moved(1)") + 1).length < 2)
			throw "service references lost a call under a failed condition";
		println("PASS: completion, hover, definition and signature help inside a partially written function body");
	}
}
