package editor.lsp;

import editor.lsp.LspHostExtensions.LspDocumentLane;
import std.json.JsonValue;
import std.time.Clock;

private typedef HxonMessage = {
	final method:String;
	final message:JsonValue;

	/** The request's id, null for a notification. */
	final id:Null<JsonValue>;
}

/**
 * Answers for `.hxon` documents (`LspHxon`), which need no compiler, on a thread of its own: neither waits for the compiler's
 * worker, nor holds the requests of `LspSyntaxLane` up while it searches the workspace for schemas. Diagnostics come once no
 * message changed anything for the debounce, as the compiler's do.
 */
class LspHxonLane implements LspDocumentLane {
	final protocol:LspProtocol;
	final hxon:LspHxon;
	final emit:(String) -> Void;
	final debounceSeconds:Float;

	/** Called on the lane's thread after each message it handled. */
	final handled:() -> Void;

	/** The HXON documents open, by URI, as the reader thread routes messages by them. */
	final opened:Map<String, Bool> = [];

	var due:Null<Float> = null;
	final lane:LspLane<HxonMessage>;

	/** Made before the worker of `protocol` starts, whose HXON documents `hxon` it takes over. */
	public function new(protocol:LspProtocol, hxon:LspHxon, @:escaping emit:(String) -> Void, debounceSeconds:Float,
			@:escaping handled:() -> Void) {
		this.protocol = protocol;
		this.emit = emit;
		this.debounceSeconds = debounceSeconds;
		this.handled = handled;
		this.hxon = hxon;
		for (uri in hxon.opened.keys())
			opened.set(uri, true);
		if (hxon.pending)
			due = Clock.unixTime() + debounceSeconds;
		lane = new LspLane("haxeon.lsp.hxon", handle, () -> due, diagnose);
	}

	/** Whether `message` is about an HXON document. Called on the reader thread alone, with every message in order. */
	public function concerns(method:Null<String>, message:JsonValue):Bool {
		if (method == null || !method.startsWith("textDocument/"))
			return false;
		var uri = LspProtocol.namedDocument(message);
		if (uri == null || !(opened.exists(uri) || LspHxon.isHxon(uri, message)))
			return false;
		if (method == "textDocument/didOpen")
			opened.set(uri, true);
		else if (method == "textDocument/didClose")
			opened.remove(uri);
		return true;
	}

	/** Has `message` handled: a request `id` answered, or a notification followed when `id` is null. False once closed. */
	public function submit(method:String, message:JsonValue, id:Null<JsonValue>):Bool
		return lane.submit({method: method, message: message, id: id});

	/** Answers every request before, and ends the thread. */
	public function finish():Void
		lane.finish();

	function handle(task:HxonMessage):Void {
		var responses = protocol.guarded(task.id, () -> switch task.method {
			case "initialize": hxon.initialize(task.message);
			case "workspace/didChangeWorkspaceFolders": hxon.changeFolders(protocol, task.message);
			case "workspace/didChangeWatchedFiles": hxon.watchedFiles(protocol, task.message);
			case method: hxon.handle(protocol, method, task.message, task.id);
		});
		if (task.id != null)
			protocol.retireRequest(task.id);
		for (response in responses)
			emit(response);
		// Every change is a notification; a request leaves the diagnostics due when they were.
		if (!hxon.pending)
			due = null;
		else if (task.id == null || due == null)
			due = Clock.unixTime() + debounceSeconds;
		handled();
	}

	function diagnose():Void {
		due = null;
		for (message in protocol.guarded(null, () -> hxon.diagnosePending()))
			emit(message);
		handled();
	}
}
