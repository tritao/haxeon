package compiler.driver;

import compiler.core.InternalError;
import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Input;
import haxe.io.Output;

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
 * A read-only typed lint rule over files of a project (`cli.TypedLint.findInSession`), which a server reads from the session
 * its check of the project keeps.
 */
typedef LintRequest = {
	/** One of `CompilerServerProtocol.LINT_RULES`. */
	final rule:String;

	final files:Array<LintedFile>;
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
}

/**
 * A diagnostic of an analysed file, as an editor shows it: its span as offsets into the text the analysis read (the overlay's,
 * else the file's), its severity (`Error` or `Warning`), its code and its message.
 */
typedef ServedDiagnostic = {
	final start:Int;
	final end:Int;
	final severity:String;
	final code:String;
	final message:String;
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
	 * Analyses, as an editor asks, in the session a check with the compiler's own arguments (`--no-output`) prepares, which is the
	 * check's when they are a check's: the language server shares the warm session of `haxeon check` (`editor.lsp.CheckSessions`).
	 * The overlays are the session's text only while the analysis runs; the session keeps what is on disk. The answer is one
	 * `FileDiagnostics` for each file of the program, none for a file the program has not loaded, then status 0.
	 */
	Analyze(arguments:Array<String>, analysis:EditorAnalysis);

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

	/** The status a one-shot compile would have exited with. */
	Status(code:Int);
}

/**
 * The wire format of `CompilerServer`, shared by every client (`build.execution.CompilerClient`, the test driver's compile
 * workers) so a change to it is checked on both sides. A request is a 32-bit length and that many bytes of JSON carrying the
 * token; each response is a line of JSON.
 */
@:nullSafety(Strict)
class CompilerServerProtocol {
	/** The largest request a server reads. */
	public static inline final MAX_REQUEST_BYTES = 8 * 1024 * 1024;

	/**
	 * The typed lint rules a server lints (`Lint`): those that only read a typed program. `unreachable` compiles each of a
	 * file's projects whole, without inlining, and the fixes write files and type them again, so those run in a lint process
	 * of their own (`LintMain`).
	 */
	public static final LINT_RULES = ["unbound-local", "module-namespace", "throw-non-exception", "integer-text"];

	/**
	 * The status a lint answers when a file it names is not a source of the program the session checks, without linting: the
	 * command lints the files in a process of its own, which finds each file's project (`cli.TypedLint`).
	 */
	public static inline final LINT_OUTSIDE_PROGRAM = 3;

	public static function encodeState(state:CompilerServerState):String
		return Json.stringify({
			port: state.port,
			token: state.token,
			pid: state.pid,
			idleSeconds: state.idleSeconds,
			canRetire: state.canRetire
		});

	/** The state a rendezvous file holds, or null when it does not describe a server a client can reach. */
	public static function decodeState(text:String):Null<CompilerServerState> {
		var value:Dynamic = try Json.parse(text) catch (_:Dynamic) null;
		if (value == null || !(value.port is Int) || !(value.token is String))
			return null;
		var port:Int = value.port, token:String = value.token;
		if (port <= 0 || port > 65535 || token.length != 64)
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

	public static function writeRequest(output:Output, token:String, request:CompilerServerRequest):Void {
		var bytes = Bytes.ofString(Json.stringify(switch request {
			case Compile(arguments): {token: token, arguments: arguments};
			case Background(arguments): {token: token, arguments: arguments, background: true};
			case Lint(arguments, lint): {token: token, arguments: arguments, lint: lint};
			case Analyze(arguments, analysis): {token: token, arguments: arguments, analyze: analysis};
			case Ping: {token: token, ping: true};
			case Retire: {token: token, retire: true};
			case Shutdown: {token: token, shutdown: true};
		}));
		output.writeInt32(bytes.length);
		output.write(bytes);
		output.flush();
	}

	/** Reads one request; throws when it is malformed or does not carry `token`. */
	public static function readRequest(input:Input, token:String):CompilerServerRequest {
		var length = input.readInt32();
		if (length <= 0 || length > MAX_REQUEST_BYTES)
			throw new InternalError("Invalid compiler request length");
		var value:Dynamic = Json.parse(input.readString(length));
		if (value.token != token)
			throw new InternalError("Invalid compiler session token");
		if (value.retire == true)
			return Retire;
		if (value.shutdown == true)
			return Shutdown;
		if (value.ping == true)
			return Ping;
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
		if (value.analyze != null)
			return Analyze(arguments, readAnalysis(value.analyze));
		return value.background == true ? Background(arguments) : Compile(arguments);
	}

	static function readLint(value:Dynamic):LintRequest {
		var rule:Dynamic = value.rule, items:Dynamic = value.files;
		if (!(rule is String) || LINT_RULES.indexOf(rule) < 0)
			throw new InternalError("Invalid lint request: not a rule a server lints");
		if (!(items is Array))
			throw new InternalError("Invalid lint request: no files");
		var entries:Array<Dynamic> = items, files:Array<LintedFile> = [];
		for (entry in entries) {
			var absolute:Dynamic = entry == null ? null : entry.absolute,
				display:Dynamic = entry == null ? null : entry.display;
			if (!(absolute is String) || !(display is String))
				throw new InternalError("Invalid lint request: a file is not two paths");
			files.push({absolute: absolute, display: display});
		}
		return {rule: rule, files: files};
	}

	static function readAnalysis(value:Dynamic):EditorAnalysis {
		var items:Dynamic = value.files, entries:Dynamic = value.overlays;
		if (!(items is Array) || !(entries is Array))
			throw new InternalError("Invalid analysis request: no files or overlays");
		var paths:Array<Dynamic> = items, files:Array<String> = [];
		for (path in paths) {
			if (!(path is String))
				throw new InternalError("Invalid analysis request: a file is not a path");
			files.push(path);
		}
		var given:Array<Dynamic> = entries, overlays:Array<SourceOverlay> = [];
		for (entry in given) {
			var path:Dynamic = entry == null ? null : entry.path, text:Dynamic = entry == null ? null : entry.text;
			if (!(path is String) || !(text is String))
				throw new InternalError("Invalid analysis request: an overlay is not a path and a text");
			overlays.push({path: path, text: text});
		}
		return {files: files, overlays: overlays};
	}

	static function readDiagnostics(value:Dynamic):Array<ServedDiagnostic> {
		if (!(value is Array))
			throw new InternalError("Invalid compiler response: file diagnostics are not a list");
		var items:Array<Dynamic> = value, diagnostics:Array<ServedDiagnostic> = [];
		for (item in items) {
			var start:Dynamic = item.start,
				end:Dynamic = item.end,
				severity:Dynamic = item.severity,
				code:Dynamic = item.code,
				message:Dynamic = item.message;
			if (!(start is Int) || !(end is Int) || !(severity is String) || !(code is String) || !(message is String))
				throw new InternalError("Invalid compiler response: a diagnostic is malformed");
			diagnostics.push({
				start: start,
				end: end,
				severity: severity,
				code: code,
				message: message
			});
		}
		return diagnostics;
	}

	public static function writeResponse(output:Output, response:CompilerServerResponse):Void {
		output.writeString(Json.stringify(switch response {
			case Message(text): {message: text};
			case Diagnostics(text): {diagnostics: text};
			case FileDiagnostics(file, diagnostics): {file: file, fileDiagnostics: diagnostics};
			case Status(code): {status: code};
		}) + "\n");
		output.flush();
	}

	/** Reads one response line; throws when the line is neither a message nor a status. */
	public static function readResponse(input:Input):CompilerServerResponse {
		var value:Dynamic = Json.parse(input.readLine());
		if (value.status != null)
			return Status(value.status);
		if (value.message != null)
			return Message(Std.string(value.message));
		if (value.diagnostics != null)
			return Diagnostics(Std.string(value.diagnostics));
		if (value.file is String)
			return FileDiagnostics(value.file, readDiagnostics(value.fileDiagnostics));
		throw new InternalError("Invalid compiler response");
	}
}
