package editor.lsp;

import editor.lsp.LspHostExtensions.LspDocumentLane;
import editor.lsp.LspProtocol.LspRequestError;
import editor.lsp.LspWire.LspJson;
import profiler.ProfilerService;
import runtime.DynamicAccess;
import std.thread.Thread;

/** The desktop server's extensions: `.hxon` documents (`LspHxon`) and the `haxeon.profiler.*` commands (`ProfilerService`). */
@:allow(editor.lsp)
class DesktopLspHostExtensions implements LspHostExtensions {
	final profiler = new ProfilerService();

	/** What answers for `.hxon` documents, in place of `documentSync`, `features` and the compiler. */
	final hxon = new LspHxon();

	/** Whether `hxon` is another thread's (`detachDocuments`), and nothing here touches it. */
	var detached = false;

	public function new() {}

	public function initialize(request:Dynamic):Void {
		if (!detached)
			hxon.initialize(request);
	}

	public function handles(method:String, request:Dynamic):Bool
		return !detached && hxon.handles(method, request);

	public function handle(protocol:LspProtocol, method:String, request:Dynamic, id:Dynamic):Array<String>
		return hxon.handle(protocol, method, request, id);

	public function watchedFiles(protocol:LspProtocol, request:Dynamic):Array<String>
		return detached ? [] : hxon.watchedFiles(protocol, request);

	public function changeFolders(protocol:LspProtocol, request:Dynamic):Array<String>
		return detached ? [] : hxon.changeFolders(protocol, request);

	public function hasPendingDiagnostics():Bool
		return !detached && hxon.pending;

	public function diagnosePending():Array<String>
		return detached ? [] : hxon.diagnosePending();

	public function detachDocuments(protocol:LspProtocol, @:escaping emit:(String) -> Void, debounceSeconds:Float,
			@:escaping handled:() -> Void):LspDocumentLane {
		detached = true;
		return new LspHxonLane(protocol, hxon, emit, debounceSeconds, handled);
	}

	public function executeCommand(command:String, arguments:Array<Dynamic>):LspJson {
		if (!command.startsWith("haxeon.profiler."))
			throw new LspRequestError(-32602, 'Unsupported command "$command"');
		return LspWire.untyped(profiler.execute(command, arguments));
	}

	public function enableNotifications(@:escaping emit:(String) -> Void):Void
		profiler.setEmitter(message -> {
			// The profiler names every message's method; one without is malformed, and dropped rather than sent.
			var method:Null<String> = DynamicAccess.field(message, "method");
			if (method != null)
				emit(LspProtocol.notification(method, LspWire.untyped(DynamicAccess.field(message, "params"))));
		});

	public function recoverStackOverflow():Void
		Thread.recoverStackOverflow();

	public function dispose():Void
		profiler.close();
}
