package editor.lsp;

import compiler.core.Source.SourceFile;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspSyntax.SyntaxProjects;
import std.json.JsonValue;

private typedef SyntaxRequest = {
	final id:JsonValue;
	final method:String;
	final message:JsonValue;

	/** The document as the messages before the request left it. */
	final document:LspDocument;

	/** The last message before the request that changes the projects, which its answer is to know. */
	final projects:Int;

	/** The message that opened the document. */
	final opened:Int;
}

private enum SyntaxMessage {
	/** The notification `message` opens, edits or closes a document; `sequence` numbers it. */
	Document(method:String, message:JsonValue, sequence:Int);

	/** The message numbered `sequence` changes the projects, once the compiler's worker handles it. */
	ProjectsChange(sequence:Int);

	Request(id:JsonValue, method:String, message:JsonValue);

	/** The projects as the compiler's worker has them now. */
	Projects(projects:SyntaxProjects);

	/** No more `Projects` come: what waits for them is answered without. */
	Abandon;
}

/**
 * Answers the requests that read only a document's syntax (`LspSyntax`) on a thread of its own, so none waits for the compiler's
 * worker, which a cold analysis may hold for seconds.
 *
 * The documents' notifications and the requests come here in the order the client sent them, and the lane keeps documents of its
 * own: a request reads its document with every edit sent before it and none sent after. Of the projects the lane has what the
 * worker last published (`SyntaxProjects`). A request whose answer depends on them (`LspSyntax.readsProject`) waits, and no other
 * with it, while the worker has not handled what would decide it: a change of the projects, or the opening of a document that no
 * loaded project already settles.
 */
class LspSyntaxLane {
	final protocol:LspProtocol;
	final emit:(String) -> Void;
	final documents = new DocumentStore();

	/** The message that opened each document, by URI. */
	final opened:Map<String, Int> = [];

	final waiting:Array<SyntaxRequest> = [];
	var projects = new SyntaxProjects(0, [], []);
	var projectsChange = 0;
	var abandoned = false;
	final lane:LspLane<SyntaxMessage>;

	/** Made before the worker of `protocol` starts, whose open documents it takes over. */
	public function new(protocol:LspProtocol, @:escaping emit:(String) -> Void) {
		this.protocol = protocol;
		this.emit = emit;
		projects = protocol.syntaxProjects(0);
		for (document in protocol.documents) {
			documents.adopt(document);
			opened.set(document.uri, 0);
		}
		lane = new LspLane("haxeon.lsp.syntax", handle, () -> null, () -> {});
	}

	public function documentChanged(method:String, message:JsonValue, sequence:Int):Void
		lane.submit(Document(method, message, sequence));

	public function projectsWillChange(sequence:Int):Void
		lane.submit(ProjectsChange(sequence));

	/** Has the request `id` answered. False once the lane is closed. */
	public function request(id:JsonValue, method:String, message:JsonValue):Bool
		return lane.submit(Request(id, method, message));

	public function publish(projects:SyntaxProjects):Void
		lane.submit(Projects(projects));

	/** Answers every request before, and ends the thread, once the worker publishes no more. */
	public function finish():Void {
		lane.submit(Abandon);
		lane.finish();
	}

	function handle(message:SyntaxMessage):Void
		switch message {
			case Document(method, notification, sequence):
				// One that is malformed is the worker's to report, and changes nothing here either.
				protocol.guarded(null, () -> {
					follow(method, notification, sequence);
					[];
				});
			case ProjectsChange(sequence):
				projectsChange = sequence;
			case Request(id, method, request):
				receive(id, method, request);
			case Projects(published):
				projects = published;
				answerWaiting();
			case Abandon:
				abandoned = true;
				answerWaiting();
		}

	function follow(method:String, notification:JsonValue, sequence:Int):Void {
		var uri = LspProtocol.documentUri(notification);
		switch method {
			case "textDocument/didClose":
				documents.close(uri);
				opened.remove(uri);
			case "textDocument/didOpen":
				documents.synchronize(notification, true);
				opened.set(uri, sequence);
			case _:
				documents.synchronize(notification, false);
		}
	}

	function receive(id:JsonValue, method:String, message:JsonValue):Void {
		var document:Null<LspDocument> = null, failure = protocol.guarded(id, () -> {
			document = documents.get(LspProtocol.documentUri(message));
			[];
		});
		var found = document;
		if (found == null) {
			protocol.retireRequest(id);
			for (response in failure)
				emit(response);
			return;
		}
		var request:SyntaxRequest = {
			id: id,
			method: method,
			message: message,
			document: found,
			projects: projectsChange,
			opened: opened.get(found.uri) ?? 0
		};
		if (!answer(request))
			waiting.push(request);
	}

	function answerWaiting():Void {
		var requests = waiting.copy();
		waiting.truncate(0);
		for (request in requests)
			if (!answer(request))
				waiting.push(request);
	}

	/** Answers `request`, or returns false while its answer is to wait for the projects. */
	function answer(request:SyntaxRequest):Bool {
		var document = request.document, defines:Null<Map<String, String>> = null;
		if (LspSyntax.readsProject(request.method, document)) {
			if (projects.sequence >= request.projects)
				defines = projects.sequence >= request.opened ? projects.definesOf(document.path)
					?? LspSyntax.definesOf(null) : projects.expectedDefines(document.path);
			if (defines == null && !abandoned)
				return false;
		}
		var known = defines ?? LspSyntax.definesOf(null);
		// The answer is text: no span of what the request lexed outlives it.
		SourceFile.trackTransients();
		var responses = protocol.guarded(request.id, () -> protocol.cancellable(request.id,
			token -> LspSyntax.answer(request.method, request.message, document, known, documents, protocol.sources,
			protocol.stdlib, token)));
		SourceFile.discardTransients(document.snapshot);
		protocol.retireRequest(request.id);
		for (response in responses)
			emit(response);
		return true;
	}
}
