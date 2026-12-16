import compiler.core.InternalError;
import compiler.driver.ProcessMemory;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.io.Bytes;
import haxe.io.Eof;

/** Standard Language Server Protocol entry point over stdio: `haxeon lsp`. */
@:nullSafety(Strict)
class LspMain {
	static function main():Void
		run(Sys.args());

	/**
	 * Serves one client on standard input and output until it exits. `--stdlib=PATH` names the standard library, as `haxeon lsp`
	 * does with its SDK's; without it, `stdlib` in the working directory. `--build-cache=PATH|off|on` (or `HAXEON_BUILD_CACHE`)
	 * and `--base-cache=PATH|off` (or `HAXEON_BASE_CACHE`) configure read-only warm-boot loading from disk build caches.
	 * `--no-server` keeps every analysis in this process, off the sessions `haxeon check` keeps (`editor.lsp.CheckSessions`).
	 */
	public static function run(arguments:Array<String>):Int {
		ProcessMemory.languageServer();
		var stdlib = "stdlib", buildCache:Null<String> = null, baseCache:Null<String> = null, checkSessions = true;
		for (argument in arguments)
			if (StringTools.startsWith(argument, "--stdlib=") && argument.length > "--stdlib=".length)
				stdlib = argument.substr("--stdlib=".length);
			else if (StringTools.startsWith(argument, "--build-cache=") && argument.length > "--build-cache=".length)
				buildCache = argument.substr("--build-cache=".length);
			else if (StringTools.startsWith(argument, "--query-store=") && argument.length > "--query-store=".length)
				buildCache = argument.substr("--query-store=".length);
			else if (StringTools.startsWith(argument, "--base-cache=") && argument.length > "--base-cache=".length)
				baseCache = argument.substr("--base-cache=".length);
			else if (StringTools.startsWith(argument, "--query-store-base=")
				&& argument.length > "--query-store-base=".length)
				baseCache = argument.substr("--query-store-base=".length);
			else if (argument == "--no-server")
				checkSessions = false;
			else
				throw new InternalError('Unexpected lsp argument "$argument"');
		std.io.Stdio.setBinary();
		// The editor's own compiler, and any cache it loads, is made only when a request no check session serves needs it.
		var protocol = new LspProtocol(stdlib,
			() -> new compiler.service.LanguageService(stdlib, null, true, buildCache, baseCache), checkSessions),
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
				} catch (error:Dynamic) {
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
