import LspTestClient.dispatch;
import LspTestClient.expectSignal;
import LspTestClient.finish;
import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.utf16Length;
import LspTestSupport.utf16OfLast;
import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import std.thread.Semaphore;
import std.time.Clock;

class BlockingLanguageService extends LanguageService {
	public final entered = new Semaphore();
	public final resume = new Semaphore();

	public override function complete(path:String, position:Int, ?token:CancellationToken):Array<CompletionItem> {
		entered.release();
		resume.acquire();
		return super.complete(path, position, token);
	}

	public override function completeResult(path:String, position:Int, ?token:CancellationToken,
			allowPartialWorkspaceIndex:Bool = false):compiler.service.LanguageService.CompletionResult {
		entered.release();
		resume.acquire();
		return super.completeResult(path, position, token, allowPartialWorkspaceIndex);
	}
}

class CancellableBlockingDiagnosticLanguageService extends LanguageService {
	public final entered = new Semaphore();
	public final cancellationObserved = new Semaphore();
	public final blockedAnalysisFinished = new Semaphore();
	public var block = false;
	public var cancelled = false;

	public override function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		var blocked = block;
		if (blocked) {
			entered.release();
			while (block && (token == null || !token.cancelled))
				Clock.sleep(0.001);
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

/** The dispatcher's priorities: cancellation, foreground requests against background diagnostics, and syntax tokens. */
class LspSchedulingMain {
	static function main():Void {
		var source = "function main():Int { var answer = 42; return answer; }",
			uri = "file:///workspace/Main.hx";
		var blockingService = new BlockingLanguageService("stdlib"),
			blockingProtocol = LspProtocol.over(blockingService),
			cancelledResponse:Null<String> = null,
			cancelledDone = new Semaphore(),
			navigationDone = new Semaphore(),
			coloringDone = new Semaphore(),
			priorityOrder:Array<Int> = [],
			navigationTiming:Dynamic = null;
		var dispatcher = new LspDispatcher(blockingProtocol, response -> {
			var parsed:Dynamic = DynamicJson.parse(response);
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
		dispatch(dispatcher, DynamicJson.stringify({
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
		dispatch(dispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 88,
			method: "textDocument/completion",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Length(source)}}
		}));
		expectSignal(blockingService.entered, "the blocked completion to start");
		dispatch(dispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 881,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		dispatch(dispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 882,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16OfLast(source, "answer") + 1}
			}
		}));
		dispatch(dispatcher, '{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":88}}');
		blockingService.resume.release();
		expectSignal(cancelledDone, "the cancelled completion's response");
		if (!navigationDone.tryAcquire(10) || !coloringDone.tryAcquire(10))
			throw "navigation/color priority test timed out";
		finish(dispatcher);
		if (priorityOrder.length != 2
			|| priorityOrder[0] != 882
			|| navigationTiming.queueMs < 0
			|| navigationTiming.analysisMs < 0
			|| navigationTiming.executionMs < navigationTiming.analysisMs)
			throw "navigation did not outrank coloring or report valid queue/analysis timing";
		if (DynamicJson.parse(Needed.present(cancelledResponse, "cancelledResponse")).error.code != -32800)
			throw "LSP did not cancel an active completion request";
		var foregroundService = new LanguageService("stdlib", null, true),
			foregroundProtocol = LspProtocol.over(foregroundService),
			foregroundResponse:Null<String> = null,
			foregroundDone = new Semaphore(),
			foregroundDispatcher = new LspDispatcher(foregroundProtocol, response -> {
				var parsed:Dynamic = DynamicJson.parse(response);
				if (parsed.id == 89) {
					foregroundResponse = response;
					foregroundDone.release();
				}
			}, 4, 5000);
		dispatch(foregroundDispatcher, DynamicJson.stringify({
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
		dispatch(foregroundDispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 89,
			method: "textDocument/completion",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Length(source)}}
		}));
		expectSignal(foregroundDone, "the first-open completion");
		finish(foregroundDispatcher);
		var foregroundCompletion:Dynamic = DynamicJson.parse(Needed.present(foregroundResponse, "foregroundResponse")),
			foregroundHasMain = false;
		for (item in cast(foregroundCompletion.result.items, Array<Dynamic>))
			if (item.label == "main")
				foregroundHasMain = true;
		if (!foregroundHasMain || foregroundProtocol.lastForegroundAnalysisMs < 0)
			throw "first-open completion did not demand a current semantic snapshot";
		var interruptedService = new CancellableBlockingDiagnosticLanguageService("stdlib"),
			interruptedProtocol = LspProtocol.over(interruptedService),
			interruptedCompletion:Dynamic = null,
			resumedDiagnostics = new Semaphore(),
			interruptedDone = new Semaphore();
		interruptedService.block = true;
		var interruptedDispatcher = new LspDispatcher(interruptedProtocol, response -> {
			var parsed:Dynamic = DynamicJson.parse(response);
			if (parsed.id == 883) {
				interruptedCompletion = parsed;
				interruptedDone.release();
			}
			if (parsed.method == "textDocument/publishDiagnostics")
				resumedDiagnostics.release();
		}, 4, 20);
		function edit(version:Int, method:String):Void
			dispatch(interruptedDispatcher, DynamicJson.stringify({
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
		if (!interruptedService.entered.tryAcquire(10))
			throw "background analysis did not start";
		// An edit cancels the background pass: its sources are stale.
		edit(2, "textDocument/didChange");
		if (!interruptedService.cancellationObserved.tryAcquire(10))
			throw "an edit did not cancel background diagnostics";
		if (!resumedDiagnostics.tryAcquire(10))
			throw "diagnostics did not resume after an edit cancelled them";
		// A request on a document the pass still has to analyse waits for the pass instead of cancelling it.
		interruptedService.cancelled = false;
		interruptedService.block = true;
		edit(3, "textDocument/didChange");
		if (!interruptedService.entered.tryAcquire(10))
			throw "background analysis did not start after the edit";
		dispatch(interruptedDispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 883,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16OfLast(source, "answer") + 3}
			}
		}));
		interruptedService.block = false;
		if (!interruptedDone.tryAcquire(10))
			throw "completion did not finish after joining background diagnostics";
		if (!interruptedService.blockedAnalysisFinished.tryAcquire(10))
			throw "the joined background pass did not finish";
		if (interruptedService.cancelled)
			throw "completion on a document the background pass analyses cancelled the pass";
		finish(interruptedDispatcher);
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
		println("PASS: an edit cancels background diagnostics, a completion on the analysed document joins them");
		var otherInterruptedService = new CancellableBlockingDiagnosticLanguageService("stdlib"),
			otherInterruptedProtocol = LspProtocol.over(otherInterruptedService),
			otherInterruptedCompletion:Dynamic = null,
			otherResumedDiagnostics = new Semaphore(),
			otherInterruptedDone = new Semaphore(),
			otherUri = "file:///workspace/Other.hx",
			otherSource = "function other():Int return 1;";
		handle(otherInterruptedProtocol, DynamicJson.stringify({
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
			var parsed:Dynamic = DynamicJson.parse(response);
			if (parsed.id == 8831) {
				otherInterruptedCompletion = parsed;
				otherInterruptedDone.release();
			}
			if (parsed.method == "textDocument/publishDiagnostics" && parsed.params.uri == otherUri)
				otherResumedDiagnostics.release();
		}, 4, 20);
		dispatch(otherInterruptedDispatcher, DynamicJson.stringify({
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
		if (!otherInterruptedService.entered.tryAcquire(10))
			throw "background analysis on another file did not start";
		dispatch(otherInterruptedDispatcher, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8831,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: uri},
				position: {line: 0, character: utf16OfLast(source, "answer") + 3}
			}
		}));
		if (!otherInterruptedService.cancellationObserved.tryAcquire(10))
			throw "completion did not cancel background diagnostics on another file";
		if (!otherInterruptedDone.tryAcquire(10))
			throw "completion did not finish after interrupting background diagnostics on another file";
		if (!otherResumedDiagnostics.tryAcquire(10))
			throw "completion interruption did not resume diagnostics on another file";
		finish(otherInterruptedDispatcher);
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
		println("PASS: foreground completion interrupts background diagnostics on another file and they resume afterward");
		var syntaxTokenService = new CountingDiagnosticLanguageService("stdlib"),
			syntaxTokenProtocol = LspProtocol.over(syntaxTokenService),
			syntaxTokenUri = "file:///workspace/SyntaxTokens.hx",
			syntaxTokenSource =
				'class SyntaxTokens { static function value():Int { var answer = 42; var wrong:String = "bad"; return answer; } }';
		syntaxTokenProtocol.enableDeferredDiagnostics();
		request(syntaxTokenProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 884,
			method: "initialize",
			params: {}
		}));
		handle(syntaxTokenProtocol, DynamicJson.stringify({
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
		var syntaxTokens = request(syntaxTokenProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 885,
			method: "textDocument/semanticTokens/full",
			params: {
				textDocument: {uri: syntaxTokenUri}
			}
		}));
		if (syntaxTokens.result.data.length == 0 || syntaxTokenService.analyzeCalls != 1)
			throw "semantic tokens did not use the recovered current syntax snapshot";
		request(syntaxTokenProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 886,
			method: "textDocument/semanticTokens/full",
			params: {
				textDocument: {uri: syntaxTokenUri}
			}
		}));
		if (syntaxTokenService.analyzeCalls != 1)
			throw "repeated semantic tokens reanalyzed an unchanged broken document";
		println("PASS: semantic tokens reuse recovered syntax while diagnostics are deferred");
		println("PASS: LSP requests are prioritized over and cancel background work");
	}
}
