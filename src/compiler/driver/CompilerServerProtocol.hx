package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.InternalError;
import compiler.core.JsonText;
import std.bytes.Bytes;
import std.io.Reader;
import std.io.Writer;
import std.json.JsonValue;
import std.json.JsonWriter;

/**
 * How a client reaches a compile server: the rendezvous file the server publishes once it listens, replaced atomically and
 * removed when it exits.
 */
typedef CompilerServerState = {
	final port:Int;

	/** 32 random bytes as hex; every request must carry it. */
	final token:String;

	/** The server's process, so a client can measure it and tell when it is gone; null where the runtime cannot say. */
	final pid:Null<Int>;

	/**
	 * Seconds without a request after which the server exits. It also tells a client how often to ping, and that the server
	 * understands pings: it is 0 in the state of a server from before pings.
	 */
	final idleSeconds:Float;

	/** The worker can reject retirement while it has a live patch baseline. */
	final canRetire:Bool;
}

/** A file a typed lint rule reads: its absolute path, and the path as the command was given it, which its lines name. */
typedef LintedFile = {
	final absolute:String;
	final display:String;
}

/**
 * A read-only typed lint rule over files of a project (`lint.TypedLint.findInSession`), which a server reads from the session
 * its check of the project keeps.
 */
typedef LintRequest = {
	/** One of `CompilerServerProtocol.LINT_RULES`. */
	final rule:String;

	final files:Array<LintedFile>;
}

/**
 * A read-only typed lint rule over the projects of a workspace (`lint.TypedLint.findWorkspace`), or over files of any number of
 * projects (`lint.TypedLint.findFiles`), typed with the standard library at `stdlib`. Every path is absolute.
 */
typedef WorkspaceLintRequest = {
	/** One of `CompilerServerProtocol.PROJECT_LINT_RULES`, or with `files` of `WORKSPACE_LINT_RULES`. */
	final rule:String;

	final stdlib:String;

	/** The files to lint; null to lint the projects `workspace` lists. */
	final files:Null<Array<LintedFile>>;

	final workspace:Null<LintedWorkspace>;
}

/** The workspace a `WorkspaceLintRequest` lints: its file, the paths it is narrowed to, if any, and the file of its `[lint]` policy. */
typedef LintedWorkspace = {
	final file:String;
	final paths:Array<String>;
	final policy:Null<String>;
}

/** An editor's unsaved text of a file (`path`, absolute), which an analysis reads in place of the file's. */
typedef SourceOverlay = {
	final path:String;
	final text:String;
}

/**
 * What an editor asks of the session a project's check keeps (`Analyze`): the diagnostics of `files` (absolute paths), typed with
 * `overlays` in place of their files' text for that analysis only.
 */
typedef EditorAnalysis = {
	final files:Array<String>;
	final overlays:Array<SourceOverlay>;

	/** The typed lint rules to read of what the analysis typed, by file (`lint.ModuleLint`); a file left out is not linted. */
	final ?lint:Array<FileLint>;
}

/** The rules `EditorAnalysis.lint` asks for in `file`, one of its files. */
typedef FileLint = {
	final file:String;
	final rules:Array<String>;
}

/**
 * A diagnostic of an analysed file, as an editor shows it: its span as offsets into the text the analysis read (the overlay's,
 * else the file's), its severity (`Error` or `Warning`), its code and its message. A finding of a lint rule asked for
 * (`EditorAnalysis.lint`) has severity `CompilerServerProtocol.LINT_SEVERITY`, and the rule as its code.
 */
typedef ServedDiagnostic = {
	final start:Int;
	final end:Int;
	final severity:String;
	final code:String;
	final message:String;
}

/** What an editor asks at a position of a file (`Query`). */
enum abstract EditorQueryKind(String) to String {
	/** The declaration or type at the position, and its documentation. */
	var Hover = "hover";

	/** What may be written at the position. */
	var Completion = "completion";

	/** Where what the position names is declared. */
	var Definition = "definition";

	/** The file's declarations; the position is not read. */
	var DocumentSymbols = "documentSymbols";

	/** The call the position is in the arguments of: its signature, and the argument the position is in. */
	var SignatureHelp = "signatureHelp";

	/** Where in the file what the position names is declared and used. */
	var DocumentHighlights = "documentHighlights";

	/** The file's semantic tokens: those from the position to the query's `end`, or all of them when the end is not after it. */
	var SemanticTokens = "semanticTokens";

	/** The fixes of the diagnostics from the position to the query's `end`. */
	var CodeActions = "codeActions";

	/** The inlay hints from the position to the query's `end`. */
	var InlayHints = "inlayHints";

	/** Where the type of what the position names is declared. */
	var TypeDefinition = "typeDefinition";

	/** Where in the program what the position names is declared and used: every module's typed bodies are read. */
	var References = "references";

	/** The declarations in the program that implement or override what the position names. */
	var Implementations = "implementations";

	/** The name at the position a rename would change, if the program types. */
	var PrepareRename = "prepareRename";

	/** The edits that rename what the position names to the query's `text` across the program, if the program types. */
	var Rename = "rename";

	/** The program's declarations whose names contain the query's `text`; no file or position is read. */
	var WorkspaceSymbols = "workspaceSymbols";

	/** The function or method at the position, as the item of a call hierarchy. */
	var PrepareCallHierarchy = "prepareCallHierarchy";

	/** The calls in the program to the call hierarchy item `identity`; no file or position is read. */
	var IncomingCalls = "incomingCalls";

	/** The calls the call hierarchy item `identity` makes; no file or position is read. */
	var OutgoingCalls = "outgoingCalls";

	/** The class or interface at the position, as the item of a type hierarchy. */
	var PrepareTypeHierarchy = "prepareTypeHierarchy";

	/** The direct supertypes of the type hierarchy item `identity`; no file or position is read. */
	var Supertypes = "supertypes";

	/** The direct subtypes in the program of the type hierarchy item `identity`; no file or position is read. */
	var Subtypes = "subtypes";
}

/**
 * What an editor asks of the session a project's check keeps (`Query`): `kind` at `position`, an offset into the text the query
 * reads of `file` (absolute): its overlay's, else the file's. `overlays` are the editor's unsaved buffers, as for `Analyze`.
 */
typedef EditorQuery = {
	final kind:EditorQueryKind;
	final file:String;
	final position:Int;

	/** Where the range of `CodeActions` and `InlayHints` that starts at `position` ends; the other kinds give `position`. */
	final end:Int;

	final overlays:Array<SourceOverlay>;

	/** The new name of `Rename`, and what the names of `WorkspaceSymbols` contain. */
	final ?text:String;

	/** The hierarchy item of `IncomingCalls`, `OutgoingCalls`, `Supertypes` and `Subtypes`, as the session's answer named it. */
	final ?identity:String;
}

/**
 * A range of a file in an answer to an editor (`EditorAnswer`): offsets into the text the query read (the overlay's, else the
 * file's), and the same as editor positions (a line, and UTF-16 units into it), so an editor that holds no copy of the file can
 * show it.
 */
typedef ServedRange = {
	final path:String;
	final start:Int;
	final end:Int;
	final startLine:Int;
	final startCharacter:Int;
	final endLine:Int;
	final endCharacter:Int;
}

/** A text edit of an answer: `range` replaced by `text`. */
typedef ServedEdit = {
	final range:ServedRange;
	final text:String;
}

/**
 * A completion candidate (`compiler.service.LanguageService.CompletionItem`), with the edits it makes beside its own text: the
 * import an item from another module adds, which an editor applies without resolving the item again.
 */
typedef ServedCompletionItem = {
	final label:String;
	final kind:String;
	final detail:String;
	final sortText:Null<String>;
	final insertText:Null<String>;
	final edits:Array<ServedEdit>;
}

/** A declaration of a file (`compiler.service.LanguageService.DocumentSymbol`). */
typedef ServedSymbol = {
	final name:String;
	final kind:String;
	final detail:String;
	final range:ServedRange;
}

/**
 * The signature of the call a position is in the arguments of (`compiler.service.LanguageService.SignatureHelp`): its label, its
 * parameters' labels, the one the position is in, and the documentation of the callee and of each parameter, as Markdown.
 */
typedef ServedSignature = {
	final label:String;
	final parameters:Array<String>;
	final activeParameter:Int;
	final documentation:Null<String>;
	final parameterDocumentation:Null<Array<Null<String>>>;
}

/** A declaration or use of what a position names (`compiler.service.LanguageService.DocumentHighlight`); `write` when it assigns. */
typedef ServedHighlight = {
	final range:ServedRange;
	final write:Bool;
}

/**
 * A semantic token of the queried file (`compiler.service.LanguageService.SemanticToken`): offsets into the text the query read,
 * which is the editor's own text of the file, so the editor encodes them as it encodes its own tokens.
 */
typedef ServedToken = {
	final start:Int;
	final end:Int;
	final type:String;
	final modifiers:Array<String>;
}

/**
 * A fix of a diagnostic of the queried file (`compiler.service.LanguageService.CodeAction`): `diagnostic` has offsets into the text
 * the query read, the edits name their files, and `preferred` says an editor may apply it without asking.
 */
typedef ServedCodeAction = {
	final title:String;
	final preferred:Bool;
	final ?kind:String;
	final diagnostic:Null<ServedDiagnostic>;
	final edits:Array<ServedEdit>;
}

/** An inlay hint of the queried file (`compiler.service.LanguageService.InlayHint`), at an offset into the text the query read. */
typedef ServedHint = {
	final position:Int;
	final label:String;
	final kind:String;
	final paddingLeft:Bool;
	final paddingRight:Bool;
	final ?location:ServedRange;
}

/**
 * A declaration of the program (`compiler.service.LanguageService.WorkspaceSymbol`): its name, its kind, the declaration it is a
 * member of, and whether it is deprecated.
 */
typedef ServedWorkspaceSymbol = {
	final name:String;
	final kind:String;
	final container:Null<String>;
	final deprecated:Bool;
	final range:ServedRange;
}

/**
 * An item of a call or type hierarchy (`compiler.service.LanguageService.CallHierarchyItem`, `TypeHierarchyItem`). `identity` names
 * it to the session in the queries that follow from it; it is a symbol's, so it holds across edits that keep the declaration.
 */
typedef ServedHierarchyItem = {
	final identity:String;
	final name:String;
	final kind:String;
	final detail:String;
	final range:ServedRange;
}

/** The calls between a call hierarchy item and `item` (`compiler.service.LanguageService.CallHierarchyRelation`). */
typedef ServedCall = {
	final item:ServedHierarchyItem;
	final ranges:Array<ServedRange>;
}

/**
 * What the session answers an editor's `Query`. `loaded` is false when its program has not loaded the file, and the editor answers
 * the query itself; otherwise the field of the query's kind holds the answer, null or empty for none, and the others are absent.
 */
typedef EditorAnswer = {
	final loaded:Bool;

	/** `Hover`: what the position names, as code, and its documentation as Markdown (empty for none). */
	final ?hover:String;

	final ?documentation:String;

	/** `Definition`: where the position's name is declared. */
	final ?definition:ServedRange;

	/** `Completion`: the candidates, and whether the list is incomplete (more typing asks again). */
	final ?items:Array<ServedCompletionItem>;

	final ?incomplete:Bool;

	/** `DocumentSymbols`: the file's declarations. */
	final ?symbols:Array<ServedSymbol>;

	/** `SignatureHelp`: the signature of the call the position is in. */
	final ?signature:ServedSignature;

	/** `DocumentHighlights`: the declaration and uses in the file of what the position names. */
	final ?highlights:Array<ServedHighlight>;

	/** `SemanticTokens`: the file's tokens, in order. */
	final ?tokens:Array<ServedToken>;

	/** `CodeActions`: the fixes of the range's diagnostics. */
	final ?actions:Array<ServedCodeAction>;

	/** `InlayHints`: the range's hints. */
	final ?hints:Array<ServedHint>;

	/** `References` and `Implementations`: where in the program. */
	final ?locations:Array<ServedRange>;

	/** `PrepareRename`: the name a rename changes, and its text. */
	final ?target:ServedRange;

	final ?placeholder:String;

	/** `Rename`: the edits, in every file they change. */
	final ?edits:Array<ServedEdit>;

	/**
	 * Why the session will not answer a rename (the program does not type) or a hierarchy item's query (the item is gone), which the
	 * editor reports instead of answering itself; null otherwise.
	 */
	final ?refused:String;

	/** `WorkspaceSymbols`: the program's declarations that match. */
	final ?workspaceSymbols:Array<ServedWorkspaceSymbol>;

	/** `PrepareCallHierarchy` and `PrepareTypeHierarchy`: the item at the position. */
	final ?item:ServedHierarchyItem;

	/** `IncomingCalls` and `OutgoingCalls`: the calls, by the item at their other end. */
	final ?calls:Array<ServedCall>;

	/** `Supertypes` and `Subtypes`: the related types. */
	final ?types:Array<ServedHierarchyItem>;
}

/** Keep an incoming analysis with its arguments through parsing, without changing the wire format. */
private typedef InvocationData = {
	final flags:Array<String>;
	final analysis:Null<EditorAnalysis>;
}

abstract CompilerInvocation(InvocationData) {
	public inline function new(flags:Array<String>, ?analysis:EditorAnalysis)
		this = {flags: flags, analysis: analysis};

	@:from static inline function ofFlags(flags:Array<String>):CompilerInvocation
		return new CompilerInvocation(flags);

	public inline function flags():Array<String>
		return this.flags;

	public inline function analysis():Null<EditorAnalysis>
		return this.analysis;

	public inline function concat(extra:Array<String>):CompilerInvocation
		return new CompilerInvocation(this.flags.concat(extra), this.analysis);
}

/** One request to a compile server. Each is sent on a connection of its own. */
enum CompilerServerRequest {
	/** Compiles with the compiler's own arguments (`CompilerArguments`); the answer is messages, then a status. */
	Compile(arguments:Array<String>);

	/**
	 * Compiles with nobody waiting: the server answers with a status at once and compiles after. A live run sends this to warm
	 * the session from a module it built before; later requests queue behind it.
	 */
	Background(arguments:Array<String>);

	/**
	 * Lints in the session a check with the compiler's own arguments (`--no-output`) prepares, which is the check's when they
	 * are a check's, so a project's check and lint share one warm session. The answer is the findings as messages and the errors
	 * that are not findings as diagnostics, then the status `haxeon lint` exits with.
	 */
	Lint(arguments:Array<String>, lint:LintRequest);

	/**
	 * Lints across projects, with the compilers the last such lint left (`lint.LintCompilers`), so that one rule after another
	 * types what the projects share once. The answer is as `Lint`'s, with status `LINT_OUTSIDE_PROGRAM` when the server cannot
	 * lint them, a workspace that does not load say, and the command's own process is to say why.
	 */
	LintWorkspace(lint:WorkspaceLintRequest);

	/**
	 * Analyses, as an editor asks, in the session a check with the compiler's own arguments (`--no-output`) prepares, which is the
	 * check's when they are a check's: the language server shares the warm session of `haxeon check` (`editor.lsp.CheckSessions`).
	 * The overlays are the session's text only while the analysis runs; the session keeps what is on disk. The answer is one
	 * `FileDiagnostics` for each file of the program, none for a file the program has not loaded, then status 0.
	 */
	Analyze(arguments:CompilerInvocation, analysis:EditorAnalysis);

	/**
	 * Answers an editor's query (`EditorQueryKind`: what one file's typing answers, and what reads the program's: references,
	 * rename, workspace symbols, call and type hierarchies) in the session a check with the compiler's own arguments (`--no-output`)
	 * prepares, as `Analyze` analyses in it: the query's file, or the program, is typed with the overlays in place of their files'
	 * text, and the semantic models the query reads are made on demand (`compiler.semantic.EditorModels`). The answer is one
	 * `QueryAnswer`, then status 0.
	 */
	Query(arguments:Array<String>, query:EditorQuery);

	/** Counts as activity, so the server does not idle out. It is not answered. */
	Ping;

	/** Stops a batch worker. Live workers keep their patch baseline until their idle timeout. */
	Retire;

	/** Stops the server and records any outstanding live history before replying. */
	Shutdown;
}

/**
 * One line of a compile server's answer: any number of messages, then one status, after which the server ends its side of the
 * connection. A compile's server then waits for the client to close before it collects (`CompilerServer.awaitRequesterClose`).
 */
enum CompilerServerResponse {
	Message(text:String);

	/** Diagnostics, as the request asked them printed: a client shows them on standard error. */
	Diagnostics(text:String);

	/** The diagnostics of one file an editor's analysis asked for (`Analyze`), every one it has, so none means it has none. */
	FileDiagnostics(file:String, diagnostics:Array<ServedDiagnostic>);

	/** The answer to an editor's query (`Query`). */
	QueryAnswer(answer:EditorAnswer);

	/** The status a one-shot compile would have exited with. */
	Status(code:Int);
}

/**
 * The wire format of `CompilerServer`, shared by every client (`build.execution.CompilerClient`, the test driver's compile
 * workers) so a change to it is checked on both sides. A request is a 32-bit length and that many bytes of JSON carrying the
 * token; each response is a line of JSON.
 */
class CompilerServerProtocol {
	/** The largest request a server reads. */
	public static inline final MAX_REQUEST_BYTES = 8 * 1024 * 1024;

	/** The severity of a `ServedDiagnostic` that is a finding of a typed lint rule. */
	public static inline final LINT_SEVERITY = "Lint";

	/**
	 * The typed lint rules a server lints in the session of a project's check (`Lint`): those that only read its typed program.
	 * `unreachable` reads each project that owns a file, whole, so a server lints it across projects alone (`LintWorkspace`), and the
	 * fixes write files and type them again, so those run in a lint process of their own (`LintMain`).
	 */
	public static final LINT_RULES = [
		"unbound-local",
		"module-namespace",
		"throw-non-exception",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release",
		"shared-mutable-static"
	];

	/**
	 * The typed lint rules that check the projects a workspace lists, each typed whole, and that a server lints over them
	 * (`LintWorkspace`).
	 */
	public static final PROJECT_LINT_RULES = LINT_RULES.concat(["unreachable"]);

	/**
	 * The typed lint rules a server lints over files of any project (`LintWorkspace`): `PROJECT_LINT_RULES`, and `missing-import`,
	 * which has nothing to say of the projects that type.
	 */
	public static final WORKSPACE_LINT_RULES = PROJECT_LINT_RULES.concat(["missing-import"]);

	/**
	 * The status a lint answers when a file it names is not a source of the program the session checks, without linting: the
	 * command lints the files in a process of its own, which finds each file's project (`lint.TypedLint`).
	 */
	public static inline final LINT_OUTSIDE_PROGRAM = 3;

	public static function encodeState(state:CompilerServerState):String {
		var out = JsonText.writer().beginObject();
		out.name("port").int(state.port);
		out.name("token").string(state.token);
		var pid = state.pid;
		out.name("pid");
		if (pid == null)
			out.nil();
		else
			out.int(pid);
		out.name("idleSeconds").float(state.idleSeconds);
		out.name("canRetire").bool(state.canRetire);
		return out.endObject().toString();
	}

	/** The state a rendezvous file holds, or null when it does not describe a server a client can reach. */
	public static function decodeState(text:String):Null<CompilerServerState> {
		var value = JsonText.read(text);
		if (value == null)
			return null;
		var port = JsonText.intOf(value.field("port")),
			token = JsonText.textOf(value.field("token"));
		if (port == null || token == null || port <= 0 || port > 65535 || token.byteLength() != 64)
			return null;
		var idle = get(value, "idleSeconds"),
			idleSeconds = idle == null ? null : idle.asNumber();
		return {
			port: port,
			token: token,
			pid: JsonText.intOf(get(value, "pid")),
			idleSeconds: idleSeconds == null ? 0.0 : idleSeconds,
			canRetire: isTrue(get(value, "canRetire"))
		};
	}

	public static function writeRequest(output:Writer, token:String, request:CompilerServerRequest):Void {
		var bytes = Bytes.ofString(encodeRequest(token, request));
		// In one write: on a socket each is a system call and a packet, and the server wakes for the first.
		var framed = Bytes.alloc(4 + bytes.length);
		framed.setInt32(0, bytes.length);
		framed.blit(4, bytes, 0, bytes.length);
		DiskFiles.written(output.write(framed));
		DiskFiles.written(output.flush());
	}

	static function encodeRequest(token:String, request:CompilerServerRequest):String {
		var out = JsonText.writer().beginObject();
		out.name("token").string(token);
		switch request {
			case Compile(arguments):
				out.name("arguments").strings(arguments);
			case Background(arguments):
				out.name("arguments").strings(arguments);
				out.name("background").bool(true);
			case Lint(arguments, lint):
				out.name("arguments").strings(arguments);
				out.name("lint").beginObject().name("files");
				writeLintedFiles(out, lint.files);
				out.name("rule").string(lint.rule).endObject();
			case LintWorkspace(lint):
				out.name("lintWorkspace");
				writeWorkspaceLint(out, lint);
			case Analyze(arguments, analysis):
				out.name("arguments").strings(arguments.flags());
				out.name("analyze");
				writeAnalysis(out, analysis);
			case Query(arguments, query):
				out.name("arguments").strings(arguments);
				out.name("query");
				writeQuery(out, query);
			case Ping:
				out.name("ping").bool(true);
			case Retire:
				out.name("retire").bool(true);
			case Shutdown:
				out.name("shutdown").bool(true);
		}
		return out.endObject().toString();
	}

	static function writeLintedFiles(out:JsonWriter, files:Array<LintedFile>):Void {
		out.beginArray();
		for (file in files)
			out.beginObject().name("absolute").string(file.absolute).name("display").string(file.display).endObject();
		out.endArray();
	}

	static function writeWorkspaceLint(out:JsonWriter, lint:WorkspaceLintRequest):Void {
		out.beginObject().name("files");
		var files = lint.files;
		if (files == null)
			out.nil();
		else
			writeLintedFiles(out, files);
		out.name("rule").string(lint.rule).name("stdlib").string(lint.stdlib).name("workspace");
		var workspace = lint.workspace;
		if (workspace == null)
			out.nil();
		else
			out.beginObject()
				.name("file")
				.string(workspace.file)
				.name("paths")
				.strings(workspace.paths)
				.name("policy")
				.string(workspace.policy)
				.endObject();
		out.endObject();
	}

	static function writeAnalysis(out:JsonWriter, analysis:EditorAnalysis):Void {
		out.beginObject().name("files").strings(analysis.files);
		var lint = analysis.lint;
		if (lint != null) {
			out.name("lint").beginArray();
			for (entry in lint)
				out.beginObject().name("file").string(entry.file).name("rules").strings(entry.rules).endObject();
			out.endArray();
		}
		out.name("overlays");
		writeOverlays(out, analysis.overlays);
		out.endObject();
	}

	static function writeOverlays(out:JsonWriter, overlays:Array<SourceOverlay>):Void {
		out.beginArray();
		for (overlay in overlays)
			out.beginObject().name("path").string(overlay.path).name("text").string(overlay.text).endObject();
		out.endArray();
	}

	static function writeQuery(out:JsonWriter, query:EditorQuery):Void {
		out.beginObject().name("end").int(query.end).name("file").string(query.file);
		var identity = query.identity, text = query.text;
		if (identity != null)
			out.name("identity").string(identity);
		out.name("kind").string(query.kind).name("overlays");
		writeOverlays(out, query.overlays);
		out.name("position").int(query.position);
		if (text != null)
			out.name("text").string(text);
		out.endObject();
	}

	/** Reads one request; throws when it is malformed or does not carry `token`. */
	public static function readRequest(input:Reader, token:String):CompilerServerRequest {
		var length = readExactly(input, 4).getInt32(0);
		if (length <= 0 || length > MAX_REQUEST_BYTES)
			throw new InternalError("Invalid compiler request length");
		var value = JsonText.read(readExactly(input, length).toString());
		if (value == null)
			throw new InternalError("Invalid compiler request: not JSON");
		if (JsonText.textOf(value.field("token")) != token)
			throw new InternalError("Invalid compiler session token");
		if (isTrue(get(value, "retire")))
			return Retire;
		if (isTrue(get(value, "shutdown")))
			return Shutdown;
		if (isTrue(get(value, "ping")))
			return Ping;
		var workspaceLint = get(value, "lintWorkspace");
		if (workspaceLint != null)
			return LintWorkspace(readWorkspaceLint(workspaceLint));
		var list = get(value, "arguments"),
			items = list == null ? null : list.asList();
		if (items == null)
			throw new InternalError("Invalid compiler request: no arguments");
		var arguments:Array<String> = [];
		for (item in items) {
			var argument = item.asText();
			if (argument == null)
				throw new InternalError("Invalid compiler request: an argument is not a string");
			arguments.push(argument);
		}
		var lint = get(value, "lint");
		if (lint != null)
			return Lint(arguments, readLint(lint));
		var analyze = get(value, "analyze");
		if (analyze != null) {
			var analysis = readAnalysis(analyze);
			return Analyze(new CompilerInvocation(arguments, analysis), analysis);
		}
		var query = get(value, "query");
		if (query != null)
			return Query(arguments, readQuery(query));
		return isTrue(get(value, "background")) ? Background(arguments) : Compile(arguments);
	}

	/** The next `length` bytes of a request; throws when the connection ends or fails before them. */
	static function readExactly(input:Reader, length:Int):Bytes {
		var bytes = Bytes.alloc(length), done = 0;
		while (done < length) {
			var count = switch input.read(bytes, done, length - done) {
				case Ok(count): count;
				case Err(error): throw new InternalError('Could not read a compiler request: ${error.describe()}');
			}
			if (count == 0)
				throw new InternalError("The compiler request ended early");
			done += count;
		}
		return bytes;
	}

	static function get(value:Null<JsonValue>, name:String):Null<JsonValue>
		return value == null ? null : JsonText.field(value, name);

	static function isTrue(value:Null<JsonValue>):Bool
		return value != null && value.asBool() == true;

	static function readLint(value:JsonValue):LintRequest {
		var rule = JsonText.textOf(get(value, "rule"));
		if (rule == null || LINT_RULES.indexOf(rule) < 0)
			throw new InternalError("Invalid lint request: not a rule a server lints");
		return {rule: rule, files: readLintedFiles(get(value, "files"))};
	}

	static function readWorkspaceLint(value:JsonValue):WorkspaceLintRequest {
		var rule = requiredString(get(value, "rule")),
			workspace = get(value, "workspace"),
			files = get(value, "files");
		if ((files == null ? PROJECT_LINT_RULES : WORKSPACE_LINT_RULES).indexOf(rule) < 0)
			throw new InternalError("Invalid lint request: not a rule a server lints");
		if ((files == null) == (workspace == null))
			throw new InternalError("Invalid lint request: it takes files or a workspace");
		return {
			rule: rule,
			stdlib: requiredString(get(value, "stdlib")),
			files: files == null ? null : readLintedFiles(files),
			workspace: workspace == null ? null : {
				file: requiredString(get(workspace, "file")),
				paths: [for (path in readList(get(workspace, "paths"))) requiredString(path)],
				policy: optionalString(get(workspace, "policy"))
			}
		};
	}

	static function readLintedFiles(value:Null<JsonValue>):Array<LintedFile> {
		var entries = value == null ? null : value.asList();
		if (entries == null)
			throw new InternalError("Invalid lint request: no files");
		var files:Array<LintedFile> = [];
		for (entry in entries) {
			var absolute = JsonText.textOf(get(entry, "absolute")),
				display = JsonText.textOf(get(entry, "display"));
			if (absolute == null || display == null)
				throw new InternalError("Invalid lint request: a file is not two paths");
			files.push({absolute: absolute, display: display});
		}
		return files;
	}

	static function readAnalysis(value:JsonValue):EditorAnalysis {
		var list = get(value, "files"),
			paths = list == null ? null : list.asList();
		if (paths == null)
			throw new InternalError("Invalid analysis request: no files");
		var files:Array<String> = [];
		for (path in paths) {
			var file = path.asText();
			if (file == null)
				throw new InternalError("Invalid analysis request: a file is not a path");
			files.push(file);
		}
		var given = get(value, "lint"),
			lint = given == null ? null : given.asList();
		return {
			files: files,
			overlays: readOverlays(get(value, "overlays")),
			lint: lint == null ? null : [for (entry in lint) {
				file: requiredString(get(entry, "file")),
				rules: [for (rule in readList(get(entry, "rules"))) requiredString(rule)]
			}]
		};
	}

	static function readOverlays(value:Null<JsonValue>):Array<SourceOverlay> {
		var given = value == null ? null : value.asList();
		if (given == null)
			throw new InternalError("Invalid editor request: no overlays");
		var overlays:Array<SourceOverlay> = [];
		for (entry in given) {
			var path = JsonText.textOf(get(entry, "path")),
				text = JsonText.textOf(get(entry, "text"));
			if (path == null || text == null)
				throw new InternalError("Invalid editor request: an overlay is not a path and a text");
			overlays.push({path: path, text: text});
		}
		return overlays;
	}

	static function readQuery(value:JsonValue):EditorQuery {
		var kind = JsonText.textOf(get(value, "kind")),
			file = JsonText.textOf(get(value, "file")),
			position = JsonText.intOf(get(value, "position"));
		if (kind == null || file == null || position == null)
			throw new InternalError("Invalid query request: no kind, file or position");
		var end = JsonText.intOf(get(value, "end"));
		if (end == null)
			throw new InternalError("Invalid query request: no end");
		var givenText = get(value, "text"),
			givenIdentity = get(value, "identity"),
			text = JsonText.textOf(givenText),
			identity = JsonText.textOf(givenIdentity);
		if ((givenText != null && text == null) || (givenIdentity != null && identity == null))
			throw new InternalError("Invalid query request: a text or identity is not a string");
		return {kind: switch kind {
			case "hover": Hover;
			case "completion": Completion;
			case "definition": Definition;
			case "documentSymbols": DocumentSymbols;
			case "signatureHelp": SignatureHelp;
			case "documentHighlights": DocumentHighlights;
			case "semanticTokens": SemanticTokens;
			case "codeActions": CodeActions;
			case "inlayHints": InlayHints;
			case "typeDefinition": TypeDefinition;
			case "references": References;
			case "implementations": Implementations;
			case "prepareRename": PrepareRename;
			case "rename": Rename;
			case "workspaceSymbols": WorkspaceSymbols;
			case "prepareCallHierarchy": PrepareCallHierarchy;
			case "incomingCalls": IncomingCalls;
			case "outgoingCalls": OutgoingCalls;
			case "prepareTypeHierarchy": PrepareTypeHierarchy;
			case "supertypes": Supertypes;
			case "subtypes": Subtypes;
			case _: throw new InternalError("Invalid query request: unknown kind " + kind);
		},
			file: file,
			position: position,
			end: end,
			overlays: readOverlays(get(value, "overlays")),
			text: text,
			identity: identity};
	}

	static function readAnswer(value:JsonValue):EditorAnswer {
		var loaded = get(value, "loaded"),
			isLoaded = loaded == null ? null : loaded.asBool();
		if (isLoaded == null)
			throw new InternalError("Invalid compiler response: an answer is malformed");
		var definition = get(value, "definition"),
			items = get(value, "items"),
			symbols = get(value, "symbols"),
			signature = get(value, "signature"),
			highlights = get(value, "highlights"),
			tokens = get(value, "tokens"),
			actions = get(value, "actions"),
			hints = get(value, "hints"),
			locations = get(value, "locations"),
			target = get(value, "target"),
			edits = get(value, "edits"),
			workspaceSymbols = get(value, "workspaceSymbols"),
			item = get(value, "item"),
			calls = get(value, "calls"),
			types = get(value, "types");
		return {
			loaded: isLoaded,
			hover: optionalString(get(value, "hover")),
			documentation: optionalString(get(value, "documentation")),
			definition: definition == null ? null : readRange(definition),
			items: items == null ? null : [for (item in readList(items)) readCompletionItem(item)],
			incomplete: isTrue(get(value, "incomplete")),
			symbols: symbols == null ? null : [for (symbol in readList(symbols)) {
				name: requiredString(get(symbol, "name")),
				kind: requiredString(get(symbol, "kind")),
				detail: requiredString(get(symbol, "detail")),
				range: readRange(get(symbol, "range"))
			}],
			signature: signature == null ? null : readSignature(signature),
			highlights: highlights == null ? null : [for (highlight in readList(highlights)) {
				range: readRange(get(highlight, "range")),
				write: isTrue(get(highlight, "write"))
			}],
			tokens: tokens == null ? null : [for (token in readList(tokens)) {
				start: requiredInt(get(token, "start")),
				end: requiredInt(get(token, "end")),
				type: requiredString(get(token, "type")),
				modifiers: [for (modifier in readList(get(token, "modifiers"))) requiredString(modifier)]
			}],
			actions: actions == null ? null : [for (action in readList(actions)) {
				title: requiredString(get(action, "title")),
				preferred: isTrue(get(action, "preferred")),
				kind: optionalString(get(action, "kind")),
				diagnostic: get(action, "diagnostic") == null ? null : readDiagnostic(get(action, "diagnostic")),
				edits: [for (edit in readList(get(action, "edits"))) readEdit(edit)]
			}],
			hints: hints == null ? null : [for (hint in readList(hints)) {
				position: requiredInt(get(hint, "position")),
				label: requiredString(get(hint, "label")),
				kind: requiredString(get(hint, "kind")),
				paddingLeft: isTrue(get(hint, "paddingLeft")),
				paddingRight: isTrue(get(hint, "paddingRight")),
				location: get(hint, "location") == null ? null : readRange(get(hint, "location"))
			}],
			locations: locations == null ? null : [for (location in readList(locations)) readRange(location)],
			target: target == null ? null : readRange(target),
			placeholder: optionalString(get(value, "placeholder")),
			edits: edits == null ? null : [for (edit in readList(edits)) readEdit(edit)],
			refused: optionalString(get(value, "refused")),
			workspaceSymbols: workspaceSymbols == null ? null : [for (symbol in readList(workspaceSymbols)) {
				name: requiredString(get(symbol, "name")),
				kind: requiredString(get(symbol, "kind")),
				container: optionalString(get(symbol, "container")),
				deprecated: isTrue(get(symbol, "deprecated")),
				range: readRange(get(symbol, "range"))
			}],
			item: item == null ? null : readHierarchyItem(item),
			calls: calls == null ? null : [for (call in readList(calls)) {
				item: readHierarchyItem(get(call, "item")),
				ranges: [for (range in readList(get(call, "ranges"))) readRange(range)]
			}],
			types: types == null ? null : [for (type in readList(types)) readHierarchyItem(type)]
		};
	}

	static function readHierarchyItem(value:Null<JsonValue>):ServedHierarchyItem {
		if (value == null)
			throw new InternalError("Invalid compiler response: a hierarchy item is missing");
		return {
			identity: requiredString(get(value, "identity")),
			name: requiredString(get(value, "name")),
			kind: requiredString(get(value, "kind")),
			detail: requiredString(get(value, "detail")),
			range: readRange(get(value, "range"))
		};
	}

	static function readEdit(value:Null<JsonValue>):ServedEdit {
		if (value == null)
			throw new InternalError("Invalid compiler response: an edit is missing");
		return {range: readRange(get(value, "range")), text: requiredString(get(value, "text"))};
	}

	static function readSignature(value:Null<JsonValue>):ServedSignature {
		var documented = get(value, "parameterDocumentation");
		return {
			label: requiredString(get(value, "label")),
			parameters: [for (parameter in readList(get(value, "parameters"))) requiredString(parameter)],
			activeParameter: requiredInt(get(value, "activeParameter")),
			documentation: optionalString(get(value, "documentation")),
			parameterDocumentation: documented == null
				? null : [for (entry in readList(documented)) optionalString(entry)]
		};
	}

	static function readCompletionItem(value:Null<JsonValue>):ServedCompletionItem
		return {
			label: requiredString(get(value, "label")),
			kind: requiredString(get(value, "kind")),
			detail: requiredString(get(value, "detail")),
			sortText: optionalString(get(value, "sortText")),
			insertText: optionalString(get(value, "insertText")),
			edits: [for (edit in readList(get(value, "edits"))) readEdit(edit)]
		};

	static function readRange(value:Null<JsonValue>):ServedRange {
		if (value == null)
			throw new InternalError("Invalid compiler response: a range is missing");
		return {
			path: requiredString(get(value, "path")),
			start: requiredInt(get(value, "start")),
			end: requiredInt(get(value, "end")),
			startLine: requiredInt(get(value, "startLine")),
			startCharacter: requiredInt(get(value, "startCharacter")),
			endLine: requiredInt(get(value, "endLine")),
			endCharacter: requiredInt(get(value, "endCharacter"))
		};
	}

	static function readList(value:Null<JsonValue>):Array<JsonValue> {
		var items = value == null ? null : value.asList();
		if (items == null)
			throw new InternalError("Invalid compiler response: a list is malformed");
		return items;
	}

	static function requiredString(value:Null<JsonValue>):String {
		var text = JsonText.textOf(value);
		if (text == null)
			throw new InternalError("Invalid compiler response: a text is missing");
		return text;
	}

	static function optionalString(value:Null<JsonValue>):Null<String>
		return JsonText.textOf(value);

	static function requiredInt(value:Null<JsonValue>):Int {
		var number = JsonText.intOf(value);
		if (number == null)
			throw new InternalError("Invalid compiler response: a number is missing");
		return number;
	}

	static function readDiagnostics(value:Null<JsonValue>):Array<ServedDiagnostic> {
		var items = value == null ? null : value.asList();
		if (items == null)
			throw new InternalError("Invalid compiler response: file diagnostics are not a list");
		return [for (item in items) readDiagnostic(item)];
	}

	static function readDiagnostic(item:Null<JsonValue>):ServedDiagnostic {
		var start = JsonText.intOf(get(item, "start")),
			end = JsonText.intOf(get(item, "end")),
			severity = JsonText.textOf(get(item, "severity")),
			code = JsonText.textOf(get(item, "code")),
			message = JsonText.textOf(get(item, "message"));
		if (start == null || end == null || severity == null || code == null || message == null)
			throw new InternalError("Invalid compiler response: a diagnostic is malformed");
		return {
			start: start,
			end: end,
			severity: severity,
			code: code,
			message: message
		};
	}

	public static function writeResponse(output:Writer, response:CompilerServerResponse):Void {
		DiskFiles.written(output.writeText(encodeResponse(response) + "\n"));
		DiskFiles.written(output.flush());
	}

	static function encodeResponse(response:CompilerServerResponse):String {
		var out = JsonText.writer().beginObject();
		switch response {
			case Message(text):
				out.name("message").string(text);
			case Diagnostics(text):
				out.name("diagnostics").string(text);
			case FileDiagnostics(file, diagnostics):
				out.name("file").string(file);
				out.name("fileDiagnostics").beginArray();
				for (diagnostic in diagnostics)
					writeDiagnostic(out, diagnostic);
				out.endArray();
			case QueryAnswer(answer):
				out.name("answer");
				writeAnswer(out, answer);
			case Status(code):
				out.name("status").int(code);
		}
		return out.endObject().toString();
	}

	/** Writes `answer`, leaving out the optional fields it does not have; fields are in name order. */
	static function writeAnswer(out:JsonWriter, answer:EditorAnswer):Void {
		out.beginObject();
		var actions = answer.actions;
		if (actions != null) {
			out.name("actions").beginArray();
			for (action in actions) {
				out.beginObject().name("diagnostic");
				var diagnostic = action.diagnostic;
				if (diagnostic == null)
					out.nil();
				else
					writeDiagnostic(out, diagnostic);
				out.name("edits");
				writeEdits(out, action.edits);
				var kind = action.kind;
				if (kind != null)
					out.name("kind").string(kind);
				out.name("preferred").bool(action.preferred).name("title").string(action.title).endObject();
			}
			out.endArray();
		}
		var calls = answer.calls;
		if (calls != null) {
			out.name("calls").beginArray();
			for (call in calls) {
				out.beginObject().name("item");
				writeHierarchyItem(out, call.item);
				out.name("ranges");
				writeRanges(out, call.ranges);
				out.endObject();
			}
			out.endArray();
		}
		var definition = answer.definition;
		if (definition != null) {
			out.name("definition");
			writeRange(out, definition);
		}
		var documentation = answer.documentation;
		if (documentation != null)
			out.name("documentation").string(documentation);
		var edits = answer.edits;
		if (edits != null) {
			out.name("edits");
			writeEdits(out, edits);
		}
		var highlights = answer.highlights;
		if (highlights != null) {
			out.name("highlights").beginArray();
			for (highlight in highlights) {
				out.beginObject().name("range");
				writeRange(out, highlight.range);
				out.name("write").bool(highlight.write).endObject();
			}
			out.endArray();
		}
		var hints = answer.hints;
		if (hints != null) {
			out.name("hints").beginArray();
			for (hint in hints) {
				out.beginObject().name("kind").string(hint.kind).name("label").string(hint.label);
				var location = hint.location;
				if (location != null) {
					out.name("location");
					writeRange(out, location);
				}
				out.name("paddingLeft").bool(hint.paddingLeft).name("paddingRight").bool(hint.paddingRight);
				out.name("position").int(hint.position).endObject();
			}
			out.endArray();
		}
		var hover = answer.hover;
		if (hover != null)
			out.name("hover").string(hover);
		var incomplete = answer.incomplete;
		if (incomplete != null)
			out.name("incomplete").bool(incomplete);
		var item = answer.item;
		if (item != null) {
			out.name("item");
			writeHierarchyItem(out, item);
		}
		var items = answer.items;
		if (items != null) {
			out.name("items").beginArray();
			for (candidate in items) {
				out.beginObject().name("detail").string(candidate.detail).name("edits");
				writeEdits(out, candidate.edits);
				out.name("insertText").string(candidate.insertText).name("kind").string(candidate.kind);
				out.name("label").string(candidate.label).name("sortText").string(candidate.sortText).endObject();
			}
			out.endArray();
		}
		out.name("loaded").bool(answer.loaded);
		var locations = answer.locations;
		if (locations != null) {
			out.name("locations");
			writeRanges(out, locations);
		}
		var placeholder = answer.placeholder;
		if (placeholder != null)
			out.name("placeholder").string(placeholder);
		var refused = answer.refused;
		if (refused != null)
			out.name("refused").string(refused);
		var signature = answer.signature;
		if (signature != null) {
			out.name("signature").beginObject().name("activeParameter").int(signature.activeParameter);
			out.name("documentation").string(signature.documentation).name("label").string(signature.label);
			out.name("parameterDocumentation");
			var documented = signature.parameterDocumentation;
			if (documented == null)
				out.nil();
			else {
				out.beginArray();
				for (entry in documented)
					out.string(entry);
				out.endArray();
			}
			out.name("parameters").strings(signature.parameters).endObject();
		}
		var symbols = answer.symbols;
		if (symbols != null) {
			out.name("symbols").beginArray();
			for (symbol in symbols) {
				out.beginObject().name("detail").string(symbol.detail).name("kind").string(symbol.kind);
				out.name("name").string(symbol.name).name("range");
				writeRange(out, symbol.range);
				out.endObject();
			}
			out.endArray();
		}
		var target = answer.target;
		if (target != null) {
			out.name("target");
			writeRange(out, target);
		}
		var tokens = answer.tokens;
		if (tokens != null) {
			out.name("tokens").beginArray();
			for (token in tokens) {
				out.beginObject().name("end").int(token.end).name("modifiers").strings(token.modifiers);
				out.name("start").int(token.start).name("type").string(token.type).endObject();
			}
			out.endArray();
		}
		var types = answer.types;
		if (types != null) {
			out.name("types").beginArray();
			for (type in types)
				writeHierarchyItem(out, type);
			out.endArray();
		}
		var workspaceSymbols = answer.workspaceSymbols;
		if (workspaceSymbols != null) {
			out.name("workspaceSymbols").beginArray();
			for (symbol in workspaceSymbols) {
				out.beginObject().name("container").string(symbol.container);
				out.name("deprecated").bool(symbol.deprecated).name("kind").string(symbol.kind);
				out.name("name").string(symbol.name).name("range");
				writeRange(out, symbol.range);
				out.endObject();
			}
			out.endArray();
		}
		out.endObject();
	}

	static function writeDiagnostic(out:JsonWriter, diagnostic:ServedDiagnostic):Void {
		out.beginObject().name("code").string(diagnostic.code).name("end").int(diagnostic.end);
		out.name("message").string(diagnostic.message).name("severity").string(diagnostic.severity);
		out.name("start").int(diagnostic.start).endObject();
	}

	static function writeRange(out:JsonWriter, range:ServedRange):Void {
		out.beginObject().name("end").int(range.end).name("endCharacter").int(range.endCharacter);
		out.name("endLine").int(range.endLine).name("path").string(range.path).name("start").int(range.start);
		out.name("startCharacter").int(range.startCharacter).name("startLine").int(range.startLine).endObject();
	}

	static function writeRanges(out:JsonWriter, ranges:Array<ServedRange>):Void {
		out.beginArray();
		for (range in ranges)
			writeRange(out, range);
		out.endArray();
	}

	static function writeEdits(out:JsonWriter, edits:Array<ServedEdit>):Void {
		out.beginArray();
		for (edit in edits) {
			out.beginObject().name("range");
			writeRange(out, edit.range);
			out.name("text").string(edit.text).endObject();
		}
		out.endArray();
	}

	static function writeHierarchyItem(out:JsonWriter, item:ServedHierarchyItem):Void {
		out.beginObject().name("detail").string(item.detail).name("identity").string(item.identity);
		out.name("kind").string(item.kind).name("name").string(item.name).name("range");
		writeRange(out, item.range);
		out.endObject();
	}

	/** What a response line says; throws when it is neither a message nor a status. */
	@:allow(compiler.driver.CompilerServerResponses)
	static function parseResponse(line:String):CompilerServerResponse {
		var value = JsonText.read(line);
		if (value == null)
			throw new InternalError("Invalid compiler response: not JSON");
		var status = get(value, "status");
		if (status != null)
			return Status(requiredInt(status));
		var message = get(value, "message");
		if (message != null)
			return Message(requiredString(message));
		var diagnostics = get(value, "diagnostics");
		if (diagnostics != null)
			return Diagnostics(requiredString(diagnostics));
		var file = JsonText.textOf(get(value, "file"));
		if (file != null)
			return FileDiagnostics(file, readDiagnostics(get(value, "fileDiagnostics")));
		var answer = get(value, "answer");
		if (answer != null)
			return QueryAnswer(readAnswer(answer));
		throw new InternalError("Invalid compiler response");
	}
}
