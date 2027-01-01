package editor.lsp;

import editor.lsp.LspWire.LspJson;
import std.json.JsonValue;

/** A lane beside the dispatcher's worker, on a thread of its own, answering for the documents a host answers for. */
interface LspDocumentLane {
	/** Whether `message` is about one of the lane's documents. Called on the reader thread alone, with every message in order. */
	function concerns(method:Null<String>, message:JsonValue):Bool;

	/** Has `message` handled: a request `id` answered, or a notification followed when `id` is null. False once closed. */
	function submit(method:String, message:JsonValue, id:Null<JsonValue>):Bool;

	/** Answers every request before, and ends the thread. */
	function finish():Void;
}

/**
 * What a host adds to `LspProtocol`: documents it answers for in place of the compiler, commands, notifications of its own, and
 * what only its target can do. A host with none (the browser's, `WebLspMain`) passes no extensions, and links none of it.
 * `DesktopLspHostExtensions` is the desktop's.
 */
interface LspHostExtensions {
	/** Follows the `initialize` request. */
	function initialize(request:JsonValue):Void;

	/** Whether `request` is about a document of the host, which the compiler's handlers must not see. */
	function handles(method:String, request:JsonValue):Bool;

	/** Answers a `request` the host `handles`. */
	function handle(protocol:LspProtocol, method:String, request:JsonValue, id:Null<JsonValue>):Array<String>;

	/** Follows a `workspace/didChangeWatchedFiles`, after the compiler's documents did. */
	function watchedFiles(protocol:LspProtocol, request:JsonValue):Array<String>;

	/** Follows a `workspace/didChangeWorkspaceFolders`, after the compiler's documents did. */
	function changeFolders(protocol:LspProtocol, request:JsonValue):Array<String>;

	/** Whether a change to the host's documents has not been diagnosed yet. */
	function hasPendingDiagnostics():Bool;

	function diagnosePending():Array<String>;

	/**
	 * Moves the host's documents to a lane of their own. Only the lane's thread touches them from then on: the methods above
	 * answer that the host has none.
	 */
	function detachDocuments(protocol:LspProtocol, @:escaping emit:(String) -> Void, debounceSeconds:Float,
			@:escaping handled:() -> Void):LspDocumentLane;

	/** The result of `workspace/executeCommand`, failing the request for a command the host does not have. */
	function executeCommand(command:String, arguments:Array<JsonValue>):LspJson;

	/** Has the host's own notifications go to `emit`, each as a JSON-RPC message. */
	function enableNotifications(@:escaping emit:(String) -> Void):Void;

	/** Restores what a stack overflow caught on this thread left behind, so that the next one is caught too. */
	function recoverStackOverflow():Void;

	function dispose():Void;
}
