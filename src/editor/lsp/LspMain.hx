package editor.lsp;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.driver.ProcessMemory;
import haxe.io.Bytes;
import haxe.io.Eof;

/** Standard Language Server Protocol entry point over stdio: `haxeon lsp`. */
class LspMain {
	static function main():Void
		run(Sys.args());

	/**
	 * Serves one client on standard input and output until it exits. `--stdlib=PATH` names the standard library, as `haxeon lsp`
	 * does with its SDK's; without it, `stdlib` in the working directory. `--build-cache=PATH|off|on` (or `HAXEON_BUILD_CACHE`)
	 * and `--unit-cache=PATH|off` (or `HAXEON_UNIT_CACHE`) configure read-only warm-boot loading from disk caches.
	 * `--warm-projects=N` keeps the types of at most N projects (3 unless given), as `LanguageService.configurationCompilerLimit`.
	 * `--no-server` keeps every analysis in this process, off the sessions `haxeon check` keeps (`editor.lsp.CheckSessions`).
	 */
	public static function run(arguments:Array<String>):Int {
		ProcessMemory.languageServer();
		var stdlib = "stdlib",
			buildCache:Null<String> = null,
			unitCache:Null<String> = null,
			checkSessions = true,
			warmProjects:Null<Int> = null;
		for (argument in arguments)
			if (argument.startsWith("--stdlib=") && argument != "--stdlib=")
				stdlib = argument.removePrefix("--stdlib=");
			else if (argument.startsWith("--build-cache=") && argument != "--build-cache=")
				buildCache = argument.removePrefix("--build-cache=");
			else if (argument.startsWith("--unit-cache=") && argument != "--unit-cache=")
				unitCache = argument.removePrefix("--unit-cache=");
			else if (StringTools.startsWith(argument, "--warm-projects=")) {
				var count = Std.parseInt(argument.removePrefix("--warm-projects="));
				if (count == null || count < 1)
					throw new InternalError('$argument: the number of projects must be at least 1');
				warmProjects = count;
			} else if (argument == "--no-server")
				checkSessions = false;
			else
				throw new InternalError('Unexpected lsp argument "$argument"');
		std.io.Stdio.setBinary();
		final warmLimit = warmProjects;
		// The editor's own compiler, and any cache it loads, is made only when a request no check session serves needs it.
		var protocol = new LspProtocol(stdlib,
			() -> {
				var service = new compiler.service.LanguageService(stdlib, null, true, buildCache, unitCache);
				if (warmLimit != null)
					service.configurationCompilerLimit = warmLimit;
				service;
			}, checkSessions),
				input = Sys.stdin(),
				output = Sys.stdout(),
				outputMutex = new sys.thread.Mutex(),
				dispatcher = new LspDispatcher(protocol, response -> {
			var bytes = Bytes.ofString(escapeControlCharacters(response));
			outputMutex.acquire();
			try {
				output.writeString('Content-Length: ${bytes.length}\r\n\r\n');
				output.write(bytes);
				output.flush();
			} catch (error:Exception) {
				outputMutex.release();
				throw error;
			}
			outputMutex.release();
		});
		while (true) {
			var contentLength = -1;
			try {
				while (true) {
					var header = input.readLine();
					if (header.isEmpty())
						break;
					var lower = header.toLowerCase();
					if (lower.startsWith("content-length:"))
						contentLength = Std.parseInt(lower.removePrefix("content-length:").trim()) ?? -1;
				}
			} catch (_:Eof) {
				break;
			}
			if (contentLength < 0)
				continue;
			var message:String;
			try
				message = input.readString(contentLength)
			catch (_:Eof)
				break;
			if (dispatcher.dispatch(message))
				break;
		}
		dispatcher.finish();
		return 0;
	}

	/** Upstream Haxe's JSON printer leaves C0 controls raw; JSON strings require them escaped. */
	static function escapeControlCharacters(json:String):String {
		// A control character is one byte, which occurs in UTF-8 only as itself: most responses have none.
		var bytes = json.utf8Bytes(), escaped:Null<StringBuilder> = null, start = json.startIndex();
		for (offset in 0...bytes.length) {
			var code = bytes.get(offset);
			if (code >= 0x20)
				continue;
			if (escaped == null)
				escaped = new StringBuilder();
			var at = bytes.textIndex(offset);
			escaped.append(json.slice(start, at));
			escaped.append("\\u00" + StringTools.hex(code, 2));
			start = json.indexAfter(at);
		}
		if (escaped == null)
			return json;
		escaped.append(json.slice(start));
		return escaped.toString();
	}
}
