package editor.lsp;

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
			if (StringTools.startsWith(argument, "--stdlib=") && argument.length > "--stdlib=".length)
				stdlib = argument.substr("--stdlib=".length);
			else if (StringTools.startsWith(argument, "--build-cache=") && argument.length > "--build-cache=".length)
				buildCache = argument.substr("--build-cache=".length);
			else if (StringTools.startsWith(argument, "--unit-cache=") && argument.length > "--unit-cache=".length)
				unitCache = argument.substr("--unit-cache=".length);
			else if (StringTools.startsWith(argument, "--warm-projects=")) {
				var count = Std.parseInt(argument.substr("--warm-projects=".length));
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
			} catch (error:haxe.Exception) {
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
					if (header.length == 0)
						break;
					if (StringTools.startsWith(header.toLowerCase(), "content-length:"))
						contentLength = Std.parseInt(StringTools.trim(header.substr(15))) ?? -1;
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
		var escaped:Null<StringBuf> = null, start = 0;
		for (index in 0...json.length) {
			var code = StringTools.fastCodeAt(json, index);
			if (code >= 0x20)
				continue;
			if (escaped == null)
				escaped = new StringBuf();
			escaped.addSub(json, start, index - start);
			escaped.add("\\u00" + StringTools.hex(code, 2));
			start = index + 1;
		}
		if (escaped == null)
			return json;
		escaped.addSub(json, start);
		return escaped.toString();
	}
}
