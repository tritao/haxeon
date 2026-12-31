package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import runtime.ValueText;
import std.bytes.Bytes;
import std.io.Reader;
import std.io.Writer;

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

	public static function encodeState(state:CompilerServerState):String
		return DynamicJson.stringify({
			port: state.port,
			token: state.token,
			pid: state.pid,
			idleSeconds: state.idleSeconds,
			canRetire: state.canRetire
		});

	/** The state a rendezvous file holds, or null when it does not describe a server a client can reach. */
	public static function decodeState(text:String):Null<CompilerServerState> {
		var value:Dynamic = try DynamicJson.parse(text) catch (_:Exception) null;
		if (value == null || !(value.port is Int) || !(value.token is String))
			return null;
		var port:Int = value.port, token:String = cast value.token;
		if (port <= 0 || port > 65535 || token.byteLength() != 64)
			return null;
		var pid:Null<Int> = (value.pid is Int) ? value.pid : null,
			idleSeconds:Float = (value.idleSeconds is Float) ? value.idleSeconds : 0;
		return {
			port: port,
			token: token,
			pid: pid,
			idleSeconds: idleSeconds,
			canRetire: value.canRetire == true
		};
	}

	public static function writeRequest(output:Writer, token:String, request:CompilerServerRequest):Void {
		var bytes = Bytes.ofString(DynamicJson.stringify(switch request {
			case Compile(arguments): {token: token, arguments: arguments};
			case Background(arguments): {token: token, arguments: arguments, background: true};
			case Lint(arguments, lint): {token: token, arguments: arguments, lint: lint};
			case LintWorkspace(lint): {token: token, lintWorkspace: lint};
			case Analyze(arguments, analysis): {token: token, arguments: arguments.flags(), analyze: analysis};
			case Query(arguments, query): {token: token, arguments: arguments, query: query};
			case Ping: {token: token, ping: true};
			case Retire: {token: token, retire: true};
			case Shutdown: {token: token, shutdown: true};
		}));
		// In one write: on a socket each is a system call and a packet, and the server wakes for the first.
		var framed = Bytes.alloc(4 + bytes.length);
		framed.setInt32(0, bytes.length);
		framed.blit(4, bytes, 0, bytes.length);
		DiskFiles.written(output.write(framed));
		DiskFiles.written(output.flush());
	}

	/** Reads one request; throws when it is malformed or does not carry `token`. */
	public static function readRequest(input:Reader, token:String):CompilerServerRequest {
		var length = readExactly(input, 4).getInt32(0);
		if (length <= 0 || length > MAX_REQUEST_BYTES)
			throw new InternalError("Invalid compiler request length");
		var value:Dynamic = DynamicJson.parse(readExactly(input, length).toString());
		if (value.token != token)
			throw new InternalError("Invalid compiler session token");
		if (value.retire == true)
			return Retire;
		if (value.shutdown == true)
			return Shutdown;
		if (value.ping == true)
			return Ping;
		if (value.lintWorkspace != null)
			return LintWorkspace(readWorkspaceLint(value.lintWorkspace));
		var items:Null<Array<Dynamic>> = value.arguments;
		if (items == null)
			throw new InternalError("Invalid compiler request: no arguments");
		var arguments:Array<String> = [];
		for (item in items) {
			if (!(item is String))
				throw new InternalError("Invalid compiler request: an argument is not a string");
			arguments.push(item);
		}
		if (value.lint != null)
			return Lint(arguments, readLint(value.lint));
		if (value.analyze != null) {
			var analysis = readAnalysis(value.analyze);
			return Analyze(new CompilerInvocation(arguments, analysis), analysis);
		}
		if (value.query != null)
			return Query(arguments, readQuery(value.query));
		return value.background == true ? Background(arguments) : Compile(arguments);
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

	static function readLint(value:Dynamic):LintRequest {
		var rule:Dynamic = value.rule;
		if (!(rule is String) || LINT_RULES.indexOf(rule) < 0)
			throw new InternalError("Invalid lint request: not a rule a server lints");
		return {rule: rule, files: readLintedFiles(value.files)};
	}

	static function readWorkspaceLint(value:Dynamic):WorkspaceLintRequest {
		var rule = requiredString(value.rule), workspace:Dynamic = value.workspace, files:Dynamic = value.files;
		if ((files == null ? PROJECT_LINT_RULES : WORKSPACE_LINT_RULES).indexOf(rule) < 0)
			throw new InternalError("Invalid lint request: not a rule a server lints");
		if ((files == null) == (workspace == null))
			throw new InternalError("Invalid lint request: it takes files or a workspace");
		return {
			rule: rule,
			stdlib: requiredString(value.stdlib),
			files: files == null ? null : readLintedFiles(files),
			workspace: workspace == null ? null : {
				file: requiredString(workspace.file),
				paths: [for (path in readList(workspace.paths)) requiredString(path)],
				policy: optionalString(workspace.policy)
			}
		};
	}

	static function readLintedFiles(items:Dynamic):Array<LintedFile> {
		if (!(items is Array))
			throw new InternalError("Invalid lint request: no files");
		var entries:Array<Dynamic> = cast items, files:Array<LintedFile> = [];
		for (entry in entries) {
			var absolute:Dynamic = entry == null ? null : entry.absolute,
				display:Dynamic = entry == null ? null : entry.display;
			if (!(absolute is String) || !(display is String))
				throw new InternalError("Invalid lint request: a file is not two paths");
			files.push({absolute: absolute, display: display});
		}
		return files;
	}

	static function readAnalysis(value:Dynamic):EditorAnalysis {
		var items:Dynamic = value.files;
		if (!(items is Array))
			throw new InternalError("Invalid analysis request: no files");
		var paths:Array<Dynamic> = cast items, files:Array<String> = [];
		for (path in paths) {
			if (!(path is String))
				throw new InternalError("Invalid analysis request: a file is not a path");
			files.push(path);
		}
		var lint:Null<Array<Dynamic>> = (value.lint is Array) ? cast value.lint : null;
		return {
			files: files,
			overlays: readOverlays(value.overlays),
			lint: lint == null ? null : [for (entry in lint) {
				file: requiredString(entry.file),
				rules: [for (rule in readList(entry.rules)) requiredString(rule)]
			}]
		};
	}

	static function readOverlays(value:Dynamic):Array<SourceOverlay> {
		if (!(value is Array))
			throw new InternalError("Invalid editor request: no overlays");
		var given:Array<Dynamic> = cast value, overlays:Array<SourceOverlay> = [];
		for (entry in given) {
			var path:Dynamic = entry == null ? null : entry.path, text:Dynamic = entry == null ? null : entry.text;
			if (!(path is String) || !(text is String))
				throw new InternalError("Invalid editor request: an overlay is not a path and a text");
			overlays.push({path: path, text: text});
		}
		return overlays;
	}

	static function readQuery(value:Dynamic):EditorQuery {
		var given:Dynamic = value.kind, file:Dynamic = value.file, position:Dynamic = value.position;
		if (!(given is String) || !(file is String) || !(position is Int))
			throw new InternalError("Invalid query request: no kind, file or position");
		var kind:String = given, end:Dynamic = value.end;
		if (!(end is Int))
			throw new InternalError("Invalid query request: no end");
		var text:Dynamic = value.text, identity:Dynamic = value.identity;
		if ((text != null && !(text is String)) || (identity != null && !(identity is String)))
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
			overlays: readOverlays(value.overlays),
			text: text,
			identity: identity};
	}

	static function readAnswer(value:Dynamic):EditorAnswer {
		if (value == null || !(value.loaded is Bool))
			throw new InternalError("Invalid compiler response: an answer is malformed");
		var definition:Dynamic = value.definition,
			items:Dynamic = value.items,
			symbols:Dynamic = value.symbols,
			signature:Dynamic = value.signature,
			highlights:Dynamic = value.highlights,
			tokens:Dynamic = value.tokens,
			actions:Dynamic = value.actions,
			hints:Dynamic = value.hints,
			locations:Dynamic = value.locations,
			target:Dynamic = value.target,
			edits:Dynamic = value.edits,
			workspaceSymbols:Dynamic = value.workspaceSymbols,
			item:Dynamic = value.item,
			calls:Dynamic = value.calls,
			types:Dynamic = value.types;
		return {
			loaded: value.loaded,
			hover: optionalString(value.hover),
			documentation: optionalString(value.documentation),
			definition: definition == null ? null : readRange(definition),
			items: items == null ? null : [for (item in readList(items)) readCompletionItem(item)],
			incomplete: value.incomplete == true,
			symbols: symbols == null ? null : [for (symbol in readList(symbols)) {
				name: requiredString(symbol.name),
				kind: requiredString(symbol.kind),
				detail: requiredString(symbol.detail),
				range: readRange(symbol.range)
			}],
			signature: signature == null ? null : readSignature(signature),
			highlights: highlights == null ? null : [for (highlight in readList(highlights)) {
				range: readRange(highlight.range),
				write: highlight.write == true
			}],
			tokens: tokens == null ? null : [for (token in readList(tokens)) {
				start: requiredInt(token.start),
				end: requiredInt(token.end),
				type: requiredString(token.type),
				modifiers: [for (modifier in readList(token.modifiers)) requiredString(modifier)]
			}],
			actions: actions == null ? null : [for (action in readList(actions)) {
				title: requiredString(action.title),
				preferred: action.preferred == true,
				kind: optionalString(action.kind),
				diagnostic: action.diagnostic == null ? null : readDiagnostic(action.diagnostic),
				edits: [for (edit in readList(action.edits)) readEdit(edit)]
			}],
			hints: hints == null ? null : [for (hint in readList(hints)) {
				position: requiredInt(hint.position),
				label: requiredString(hint.label),
				kind: requiredString(hint.kind),
				paddingLeft: hint.paddingLeft == true,
				paddingRight: hint.paddingRight == true,
				location: hint.location == null ? null : readRange(hint.location)
			}],
			locations: locations == null ? null : [for (location in readList(locations)) readRange(location)],
			target: target == null ? null : readRange(target),
			placeholder: optionalString(value.placeholder),
			edits: edits == null ? null : [for (edit in readList(edits)) readEdit(edit)],
			refused: optionalString(value.refused),
			workspaceSymbols: workspaceSymbols == null ? null : [for (symbol in readList(workspaceSymbols)) {
				name: requiredString(symbol.name),
				kind: requiredString(symbol.kind),
				container: optionalString(symbol.container),
				deprecated: symbol.deprecated == true,
				range: readRange(symbol.range)
			}],
			item: item == null ? null : readHierarchyItem(item),
			calls: calls == null ? null : [for (call in readList(calls)) {
				item: readHierarchyItem(call.item),
				ranges: [for (range in readList(call.ranges)) readRange(range)]
			}],
			types: types == null ? null : [for (type in readList(types)) readHierarchyItem(type)]
		};
	}

	static function readHierarchyItem(value:Dynamic):ServedHierarchyItem {
		if (value == null)
			throw new InternalError("Invalid compiler response: a hierarchy item is missing");
		return {
			identity: requiredString(value.identity),
			name: requiredString(value.name),
			kind: requiredString(value.kind),
			detail: requiredString(value.detail),
			range: readRange(value.range)
		};
	}

	static function readEdit(value:Dynamic):ServedEdit {
		if (value == null)
			throw new InternalError("Invalid compiler response: an edit is missing");
		return {range: readRange(value.range), text: requiredString(value.text)};
	}

	static function readSignature(value:Dynamic):ServedSignature {
		var documented:Dynamic = value.parameterDocumentation;
		return {
			label: requiredString(value.label),
			parameters: [for (parameter in readList(value.parameters)) requiredString(parameter)],
			activeParameter: requiredInt(value.activeParameter),
			documentation: optionalString(value.documentation),
			parameterDocumentation: documented == null
				? null : [for (entry in readList(documented)) optionalString(entry)]
		};
	}

	static function readCompletionItem(value:Dynamic):ServedCompletionItem
		return {
			label: requiredString(value.label),
			kind: requiredString(value.kind),
			detail: requiredString(value.detail),
			sortText: optionalString(value.sortText),
			insertText: optionalString(value.insertText),
			edits: [for (edit in readList(value.edits)) readEdit(edit)]
		};

	static function readRange(value:Dynamic):ServedRange {
		if (value == null)
			throw new InternalError("Invalid compiler response: a range is missing");
		return {
			path: requiredString(value.path),
			start: requiredInt(value.start),
			end: requiredInt(value.end),
			startLine: requiredInt(value.startLine),
			startCharacter: requiredInt(value.startCharacter),
			endLine: requiredInt(value.endLine),
			endCharacter: requiredInt(value.endCharacter)
		};
	}

	static function readList(value:Dynamic):Array<Dynamic> {
		if (!(value is Array))
			throw new InternalError("Invalid compiler response: a list is malformed");
		return cast value;
	}

	static function requiredString(value:Dynamic):String {
		if (!(value is String))
			throw new InternalError("Invalid compiler response: a text is missing");
		return value;
	}

	static function optionalString(value:Dynamic):Null<String>
		return value is String ? value : null;

	static function requiredInt(value:Dynamic):Int {
		if (!(value is Int))
			throw new InternalError("Invalid compiler response: a number is missing");
		return value;
	}

	static function readDiagnostics(value:Dynamic):Array<ServedDiagnostic> {
		if (!(value is Array))
			throw new InternalError("Invalid compiler response: file diagnostics are not a list");
		var items:Array<Dynamic> = cast value;
		return [for (item in items) readDiagnostic(item)];
	}

	static function readDiagnostic(item:Dynamic):ServedDiagnostic {
		var start:Dynamic = item == null ? null : item.start,
			end:Dynamic = item == null ? null : item.end,
			severity:Dynamic = item == null ? null : item.severity,
			code:Dynamic = item == null ? null : item.code,
			message:Dynamic = item == null ? null : item.message;
		if (!(start is Int) || !(end is Int) || !(severity is String) || !(code is String) || !(message is String))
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
		DiskFiles.written(output.writeText(DynamicJson.stringify(switch response {
			case Message(text): {message: text};
			case Diagnostics(text): {diagnostics: text};
			case FileDiagnostics(file, diagnostics): {file: file, fileDiagnostics: diagnostics};
			case QueryAnswer(answer): {answer: answer};
			case Status(code): {status: code};
		}) + "\n"));
		DiskFiles.written(output.flush());
	}

	/** What a response line says; throws when it is neither a message nor a status. */
	@:allow(compiler.driver.CompilerServerResponses)
	static function parseResponse(line:String):CompilerServerResponse {
		var value:Dynamic = DynamicJson.parse(line);
		if (value.status != null)
			return Status(value.status);
		if (value.message != null)
			return Message(ValueText.of(value.message));
		if (value.diagnostics != null)
			return Diagnostics('${value.diagnostics}');
		if (value.file is String)
			return FileDiagnostics(cast value.file, readDiagnostics(value.fileDiagnostics));
		if (value.answer != null)
			return QueryAnswer(readAnswer(value.answer));
		throw new InternalError("Invalid compiler response");
	}
}
