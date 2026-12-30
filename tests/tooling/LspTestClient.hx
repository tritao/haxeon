import compiler.core.DynamicJson;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.Console;
import runtime.DynamicAccess;
import std.process.Environment;
import std.thread.Semaphore;
import std.thread.Thread;

/**
 * How the focused LSP suites talk to the server: every call into it, and every wait for an answer from it, has a hard deadline,
 * so a protocol bug fails its suite instead of holding a test worker.
 *
 * The server runs in the suite's own process and a call into it cannot be abandoned, so the deadline ends the process.
 */
class LspTestClient {
	/** How long one request may take, in seconds. */
	public static inline final DEADLINE_SECONDS = 10;

	/** Runs `work`, ending the process with a report of `what` if it has not returned within the deadline. */
	static function within<T>(what:String, work:Void->T):T {
		var done = new Semaphore(),
			report = 'FAIL: LSP call exceeded its ${DEADLINE_SECONDS}s deadline: $what\n';
		Thread.spawn("test", () -> {
			if (!done.tryAcquire(DEADLINE_SECONDS)) {
				Console.writeError(report);
				Console.flushError();
				Environment.exit(1);
			}
		});
		try {
			var result = work();
			done.release();
			return result;
		} catch (error:Exception) {
			done.release();
			throw error;
		}
	}

	static function describe(message:String):String {
		var parsed:Dynamic = DynamicJson.parse(message);
		return '${DynamicAccess.field(parsed, "method")} (id ${DynamicAccess.field(parsed, "id")})';
	}

	/** Every message the server sends back for `message`. */
	public static function handle(protocol:LspProtocol, message:String):Array<String>
		return within(describe(message), () -> protocol.handle(message));

	/** The one successful response to the request `message`. */
	public static function request(protocol:LspProtocol, message:String):Dynamic
		return within(describe(message), () -> LspTestSupport.request(protocol, message));

	public static function definitionTargets(protocol:LspProtocol, uri:String, document:LspDocument, symbol:String,
			id:Int,
			expectedUri:String):Bool
		return within('textDocument/definition (id $id)',
			() -> LspTestSupport.definitionTargets(protocol, uri, document, symbol, id, expectedUri));

	public static function analyzePendingDiagnostics(protocol:LspProtocol):Array<String>
		return within("background diagnostics", () -> protocol.analyzePendingDiagnostics());

	/** Queues `message` on the server's worker, which blocks while its queue is full. */
	public static function dispatch(dispatcher:LspDispatcher, message:String):Bool
		return within(describe(message), () -> dispatcher.dispatch(message));

	/** Stops the server's worker once it has answered what it holds. */
	public static function finish(dispatcher:LspDispatcher):Void
		within("dispatcher shutdown", () -> {
			dispatcher.finish();
			return true;
		});

	/** Waits for `signal`, which a response callback or a test service releases. */
	public static function expectSignal(signal:Semaphore, what:String):Void
		if (!signal.tryAcquire(DEADLINE_SECONDS))
			throw 'timed out after ${DEADLINE_SECONDS}s waiting for $what';
}
