import LspTestClient.analyzePendingDiagnostics;
import LspTestClient.dispatch;
import LspTestClient.expectSignal;
import LspTestClient.finish;
import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.documentChangeMessage;
import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.service.LanguageService;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.thread.Semaphore;
import std.time.Clock;
import workspace.FileUri;

class BlockingDiagnosticLanguageService extends LanguageService {
	public final entered = new Semaphore();
	public final resume = new Semaphore();
	public var block = false;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		if (block) {
			entered.release();
			resume.acquire();
		}
		return super.analyze(entryModule, token, roots);
	}
}

/** Published and pulled diagnostics: dependents, debouncing, cancellation, deferred bodies and the no-GC audit. */
class LspDiagnosticsMain {
	static inline final NO_PAUSE_MS = 3600000;

	static function main():Void {
		var diagnosticService = new LanguageService("stdlib", null, true),
			diagnosticProtocol = LspProtocol.over(diagnosticService),
			choiceUri = "file:///workspace/shape/Choice.hx",
			consumerUri = "file:///workspace/shapeapp/Main.hx",
			choiceSource = "package workspace.shape; enum Choice { One; }",
			consumerSource =
				"package workspace.shapeapp; import workspace.shape.Choice; function read(value:Choice):Int return switch value { case Choice.One: 1; }; function main():Int return read(Choice.One);";
		handle(diagnosticProtocol, DynamicJson.stringify({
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
		handle(diagnosticProtocol, DynamicJson.stringify({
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
		var invalidated = handle(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: choiceUri, version: 2},
				contentChanges: [{text: "package workspace.shape; enum Choice { One; Two; }"}]
			}
		}));
		if (invalidated.length != 1)
			throw 'expected one dependent diagnostic publication, got ${invalidated.length}';
		var invalidatedMessage:Dynamic = DynamicJson.parse(invalidated[0]);
		if (invalidatedMessage.params.uri != consumerUri
			|| invalidatedMessage.params.version != 1
			|| invalidatedMessage.params.diagnostics.length == 0)
			throw "dependent enum change did not publish versioned consumer diagnostics";
		var recovered = handle(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: choiceUri, version: 3}, contentChanges: [{text: choiceSource}]}
		}));
		if (recovered.length != 1)
			throw "diagnostic recovery did not publish exactly one clearing notification";
		var recoveredMessage:Dynamic = DynamicJson.parse(recovered[0]);
		if (recoveredMessage.params.uri != consumerUri || recoveredMessage.params.diagnostics.length != 0)
			throw "diagnostic recovery did not clear the dependent module";
		var duplicate = handle(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: choiceUri, version: 4}, contentChanges: [{text: choiceSource}]}
		}));
		if (duplicate.length != 0)
			throw "unchanged diagnostics were published more than once";
		handle(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: consumerUri}}
		}));
		var closedDependent = handle(diagnosticProtocol, DynamicJson.stringify({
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
			scheduledDiagnostics = new Semaphore(),
			scheduledDispatcher = new LspDispatcher(scheduledProtocol, response -> {
				scheduledMessages.push(response);
				var parsed:Dynamic = DynamicJson.parse(response);
				if (parsed.method == "textDocument/publishDiagnostics" && parsed.params.uri == consumerUri)
					scheduledDiagnostics.release();
			}, 16, NO_PAUSE_MS);
		// Hold the worker while queueing edits, hover, and flushed background diagnostics together so queue priority is
		// verified deterministically without depending on a wall-clock debounce timer.
		scheduledDispatcher.setWorkerPaused(true);
		try {
			dispatch(scheduledDispatcher, DynamicJson.stringify({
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
			dispatch(scheduledDispatcher, DynamicJson.stringify({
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
			dispatch(scheduledDispatcher, DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didChange",
				params: {
					textDocument: {uri: choiceUri, version: 2},
					contentChanges: [{text: "package workspace.shape; enum Choice { One; Two; }"}]
				}
			}));
			// Flush a diagnostic task before hover (superseded by hover's scheduleDiagnostics) and after hover so a ready
			// diagnostic task for the latest generation competes directly with hover in the worker's queues.
			scheduledDispatcher.flushPendingDiagnostics();
			dispatch(scheduledDispatcher, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 90,
				method: "textDocument/hover",
				params: {textDocument: {uri: consumerUri}, position: {line: 0, character: 10}}
			}));
			scheduledDispatcher.flushPendingDiagnostics();
		} catch (error:Exception) {
			scheduledDispatcher.setWorkerPaused(false);
			finish(scheduledDispatcher);
			throw error;
		}
		scheduledDispatcher.setWorkerPaused(false);
		expectSignal(scheduledDiagnostics, "the scheduled diagnostics");
		finish(scheduledDispatcher);
		var interactiveIndex = -1,
			diagnosticIndex = -1,
			latestChoiceVersion = -1,
			scheduledConsumerDiagnostics = -1;
		for (index in 0...scheduledMessages.length) {
			var parsed:Dynamic = DynamicJson.parse(scheduledMessages[index]);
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
		var diagnosticProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			diagnosticUri = "file:///workspace/PullDiagnostic.hx",
			diagnosticSource = "function main():Int return 0;";
		request(diagnosticProtocol, '{"jsonrpc":"2.0","id":86,"method":"initialize","params":{}}');
		handle(diagnosticProtocol, DynamicJson.stringify({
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
		var firstDiagnostics = request(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 87,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: diagnosticUri}}
		})),
			unchangedDiagnostics = request(diagnosticProtocol, DynamicJson.stringify({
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
		handle(diagnosticProtocol, documentChangeMessage(diagnosticUri, 2, "function main():String return \"broken"));
		var changedDiagnostics = request(diagnosticProtocol, DynamicJson.stringify({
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
		var streamed = handle(diagnosticProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 890,
			method: "workspace/diagnostic",
			params: {previousResultIds: [], partialResultToken: "sweep"}
		})),
			streamedItems = 0;
		if (streamed.length < 2)
			throw "workspace pull diagnostics sent no partial result";
		for (index in 0...streamed.length - 1) {
			var progress:Dynamic = DynamicJson.parse(streamed[index]);
			if (progress.method != "$/progress" || progress.params.token != "sweep")
				throw "workspace pull diagnostics sent an unexpected partial result";
			streamedItems += progress.params.value.items.length;
		}
		var streamedResponse:Dynamic = DynamicJson.parse(streamed[streamed.length - 1]);
		if (streamedItems == 0 || streamedResponse.id != 890 || streamedResponse.result.items.length != 0)
			throw "workspace pull diagnostics did not stream its reports";
		var blockingDiagnosticService = new BlockingDiagnosticLanguageService("stdlib"),
			blockingDiagnosticProtocol = LspProtocol.over(blockingDiagnosticService),
			workspaceCancellation:Null<String> = null,
			workspaceCancellationDone = new Semaphore();
		request(blockingDiagnosticProtocol, '{"jsonrpc":"2.0","id":891,"method":"initialize","params":{}}');
		handle(blockingDiagnosticProtocol, DynamicJson.stringify({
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
			var parsed:Dynamic = DynamicJson.parse(response);
			if (parsed.id == 892) {
				workspaceCancellation = response;
				workspaceCancellationDone.release();
			}
		}, 4);
		dispatch(diagnosticDispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 892,
			method: "workspace/diagnostic",
			params: {previousResultIds: []}
		}));
		expectSignal(blockingDiagnosticService.entered, "the blocked workspace diagnostics to start");
		dispatch(diagnosticDispatcher, '{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":892}}');
		blockingDiagnosticService.resume.release();
		expectSignal(workspaceCancellationDone, "the cancelled workspace diagnostics");
		finish(diagnosticDispatcher);
		if (DynamicJson.parse(Needed.present(workspaceCancellation, "workspaceCancellation")).error.code != -32800)
			throw "workspace pull diagnostics did not honor cancellation";
		checkNoGcAudit();
		checkDeferredBodies();
		checkDeferredBodies(true);
		checkHeaderOnlyLazyAndDidOpenUpgrade();
		println("PASS: LSP publishes and answers current diagnostics");
	}

	/**
	 * Push clients get closed import errors on the next background pass. Pull clients get them
	 * on demand when they ask for workspace diagnostics.
	 */
	static function checkDeferredBodies(pull:Bool = false):Void {
		// Real files: a server publishes a file it has not opened only when it is on the disk.
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			"haxeon-lsp-deferred-" + Math.floor(Clock.unixTime() * 1000) + "-" + SystemRandom.next(1000000)
		]),
			openedPath = Paths.join([root, "Opened.hx"]),
			importedPath = Paths.join([root, "Imported.hx"]),
			source = "import Imported; class Opened { static function main():Void trace(Imported.value()); }";
		HostFiles.createDirectory(root);
		HostFiles.writeText(openedPath, source);
		HostFiles.writeText(importedPath, 'class Imported { public static function value():Int { return "wrong"; } }');
		defer {
			HostFiles.deleteFile(openedPath);
			HostFiles.deleteFile(importedPath);
			HostFiles.deleteDirectory(root);
		}
		var service = new LanguageService("stdlib", null, true),
			protocol = LspProtocol.over(service),
			uri = FileUri.fromPath(openedPath);
		protocol.enableDeferredDiagnostics();
		request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 950,
			method: "initialize",
			params: {
				rootUri: FileUri.fromPath(root),
				capabilities: pull ? {textDocument: {diagnostic: {}}} : null
			}
		}));
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: source}}
		}));
		var opened = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 951,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: uri}}
		}));
		if (opened.result.items.length != 0 || !service.hasDeferredBodies())
			throw 'the first analysis did not answer for the open file alone: ${DynamicJson.stringify(opened)}';
		var imported = service.compiler.modules.get("Imported");
		if (imported == null || imported.headerOnly != pull)
			throw "only pull diagnostics should request header-only imports";
		var published:Array<String> = [];
		for (pass in 0...4)
			if (protocol.hasPendingDiagnostics())
				published = published.concat(analyzePendingDiagnostics(protocol));
		if (pull) {
			if (!service.hasDeferredBodies() || protocol.hasPendingDiagnostics())
				throw "a document pull should leave closed imports deferred without scheduling another pass";
			var workspace = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 952,
				method: "workspace/diagnostic",
				params: {previousResultIds: []}
			}));
			for (item in cast(workspace.result.items, Array<Dynamic>))
				if (item.uri == FileUri.fromPath(importedPath) && item.items.length == 1)
					return;
			throw 'workspace diagnostics missed the closed import error: ${DynamicJson.stringify(workspace)}';
		}
		if (service.hasDeferredBodies() || protocol.hasPendingDiagnostics())
			throw "the background diagnostics left bodies untyped";
		for (message in published) {
			var notification:Dynamic = DynamicJson.parse(message);
			if (notification.method == "textDocument/publishDiagnostics"
				&& (cast notification.params.uri:String).endsWith("Imported.hx")
				&& notification.params.diagnostics.length == 1)
				return;
		}
		throw 'the imported file\'s error was not published: $published';
	}

	/**
	 * Closed workspace files stay unread on initialize, directly referenced closed files parse header-only on cold
	 * `textDocument/diagnostic` without loading transitive closed-body dependencies or unrelated files, `didOpen`
	 * seamlessly upgrades a header-only file to a full parse, and `workspace/symbol` materializes lazy files on demand.
	 */
	static function checkHeaderOnlyLazyAndDidOpenUpgrade():Void {
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			"haxeon-lsp-lazy-hdr-" + Math.floor(Clock.unixTime() * 1000) + "-" + SystemRandom.next(1000000)
		]),
			entryPath = Paths.join([root, "Entry.hx"]),
			directPath = Paths.join([root, "Direct.hx"]),
			transitivePath = Paths.join([root, "Transitive.hx"]),
			unrelatedPath = Paths.join([root, "Unrelated.hx"]),
			entrySource =
				"import Direct;\nclass Entry {\n\tpublic static function main():Int {\n\t\treturn Direct.value() + Direct.OFFSET;\n\t}\n}\n",
			directSource =
				"class Direct {\n\tpublic static inline final OFFSET = 3;\n\tpublic static function value():Int {\n\t\tvar bad:Int = \"wrong\";\n\t\treturn Transitive.leaf();\n\t}\n}\n",
			transitiveSource =
				"class Transitive {\n\tpublic static function leaf():Int {\n\t\treturn 42;\n\t}\n}\n",
			unrelatedSource =
				"class Unrelated {\n\tpublic static function untouched():Int {\n\t\treturn 99;\n\t}\n}\n";
		HostFiles.createDirectory(root);
		try {
			HostFiles.writeText(entryPath, entrySource);
			HostFiles.writeText(directPath, directSource);
			HostFiles.writeText(transitivePath, transitiveSource);
			HostFiles.writeText(unrelatedPath, unrelatedSource);
			var service = new LanguageService("stdlib", null, true),
				protocol = LspProtocol.over(service),
				entryUri = FileUri.fromPath(entryPath),
				directUri = FileUri.fromPath(directPath);
			protocol.enableDeferredDiagnostics();
			request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 960,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(root), capabilities: {textDocument: {diagnostic: {}}}}
			}));
			function isTextLoaded(uri:String, text:String):Bool
				return protocol.opensUnchangedDocument(JsonValues.parse(DynamicJson.stringify({
					method: "textDocument/didOpen",
					params: {textDocument: {uri: uri, text: text}}
				})));
			if (isTextLoaded(directUri, directSource)
				|| isTextLoaded(FileUri.fromPath(unrelatedPath), unrelatedSource))
				throw "initialize eagerly read closed plain-root workspace files";
			handle(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: entryUri, languageId: "haxe", version: 1, text: entrySource}}
			}));
			var entryDiag = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 961,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: entryUri}}
			}));
			if (entryDiag.result.items.length != 0)
				throw 'cold diagnostic on Entry failed: ${DynamicJson.stringify(entryDiag)}';
			analyzePendingDiagnostics(protocol);
			var directState = service.compiler.modules.get("Direct");
			if (directState == null || !directState.headerOnly)
				throw "Direct was not parsed header-only during cold Entry diagnostic";
			if (service.compiler.modules.exists("Unrelated")
				|| isTextLoaded(FileUri.fromPath(unrelatedPath), unrelatedSource))
				throw "Unrelated closed workspace file was loaded during cold Entry diagnostic";
			if (service.compiler.modules.exists("Transitive"))
				throw "Transitive closed-body dependency was loaded while Direct was header-only";
			// Opening Direct upgrades it from header-only to full parse and reports its body error.
			handle(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: directUri, languageId: "haxe", version: 1, text: directSource}}
			}));
			var directDiag = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 962,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: directUri}}
			}));
			var upgradedDirect = service.compiler.modules.get("Direct");
			if (upgradedDirect == null || upgradedDirect.hasDeferredWork())
				throw "didOpen did not upgrade Direct from header-only to full parse";
			if (directDiag.result.items.length == 0)
				throw 'didOpen on Direct did not report its body type error: ${DynamicJson.stringify(directDiag)}';
			analyzePendingDiagnostics(protocol);
			var transitive = service.compiler.modules.get("Transitive");
			if (transitive == null || !transitive.headerOnly)
				throw "opening Direct should leave the closed Transitive dependency header-only";
			if (isTextLoaded(FileUri.fromPath(unrelatedPath), unrelatedSource))
				throw "Unrelated file was read before workspace/symbol requested it";
			// A signature change in Direct must reach Entry without expanding Transitive.
			handle(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didChange",
				params: {
					textDocument: {uri: directUri, version: 2},
					contentChanges: [{text: directSource.replace("value():Int", "value():String")}]
				}
			}));
			var changed = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 964,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: entryUri}}
			}));
			if (changed.result.items.length == 0)
				throw "Entry missed the changed signature in Direct";
			analyzePendingDiagnostics(protocol);
			transitive = service.compiler.modules.get("Transitive");
			if (transitive == null || !transitive.headerOnly)
				throw "editing Direct expanded Transitive";
			// workspace/symbol materializes lazy sources on demand.
			var symbols = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 963,
				method: "workspace/symbol",
				params: {query: "Unrelated"}
			}));
			var foundUnrelated = false;
			for (symbol in cast(symbols.result, Array<Dynamic>))
				if (symbol.name == "Unrelated")
					foundUnrelated = true;
			if (!foundUnrelated)
				throw 'workspace/symbol did not materialize lazy Unrelated file: ${DynamicJson.stringify(symbols)}';
		} catch (failure:Exception) {
			for (file in [entryPath, directPath, transitivePath, unrelatedPath])
				if (HostFiles.exists(file))
					HostFiles.deleteFile(file);
			if (HostFiles.exists(root))
				HostFiles.deleteDirectory(root);
			throw failure;
		}
		for (file in [entryPath, directPath, transitivePath, unrelatedPath])
			HostFiles.deleteFile(file);
		HostFiles.deleteDirectory(root);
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
				var notification:Dynamic = DynamicJson.parse(message);
				if (notification.method == "textDocument/publishDiagnostics" && notification.params.uri == uri)
					return notification.params.diagnostics;
			}
			throw 'nothing published for the island: $published';
		}
		var found = errors(handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: kept}}
		})));
		if (found.length != 1 || found[0].code != "E1038" || found[0].severity != 1 || found[0].range.start.line != 3
			|| found[0].range.start.character != 8)
			throw 'an object the optimizer leaves in an island must be an error of its file: ${DynamicJson.stringify(found)}';
		found = errors(handle(protocol, documentChangeMessage(uri, 2, mended)));
		if (found.length != 0)
			throw 'a mended island still has errors: ${DynamicJson.stringify(found)}';
		found = errors(handle(protocol, documentChangeMessage(uri, 3, kept)));
		if (found.length != 1 || found[0].code != "E1038")
			throw 'the island broken again has no error: ${DynamicJson.stringify(found)}';
	}
}
