package editor.lsp;

import compiler.compilation.ProcessMemory;
import compiler.core.DiskFiles;
import compiler.core.InternalError;
import runtime.NumberText;
import std.bytes.Bytes;
import std.io.BufferedReader;
import std.io.Stdio;
import std.process.Environment;
import std.text.Format;
import std.text.StringBuilder;
import std.thread.Mutex;

/** Standard Language Server Protocol entry point over stdio: `haxeon lsp`. */
class LspMain {
	static function main():Void
		run(Environment.arguments());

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
			else if (argument.startsWith("--warm-projects=")) {
				var count = NumberText.parseIntPrefix(argument.removePrefix("--warm-projects="));
				if (count == null || count < 1)
					throw new InternalError('$argument: the number of projects must be at least 1');
				warmProjects = count;
			} else if (argument == "--no-server")
				checkSessions = false;
			else
				throw new InternalError('Unexpected lsp argument "$argument"');
		Stdio.setBinary();
		final warmLimit = warmProjects;
		// The editor's own compiler, and any cache it loads, is made only when a request no check session serves needs it.
		var protocol = new LspProtocol(stdlib,
			() -> {
				var service = new compiler.service.LanguageService(stdlib, null, true, buildCache, unitCache);
				if (warmLimit != null)
					service.configurationCompilerLimit = warmLimit;
				service;
			}, checkSessions, new DesktopLspHostExtensions()),
				input = BufferedReader(Stdio.stdin()),
				output = Stdio.stdout(),
				outputMutex = new Mutex(),
				dispatcher = new LspDispatcher(protocol, response -> {
			var bytes = Bytes.ofString(escapeControlCharacters(response));
			outputMutex.acquire();
			try {
				DiskFiles.written(output.writeText('Content-Length: ${bytes.length}\r\n\r\n'));
				DiskFiles.written(output.write(bytes));
				DiskFiles.written(output.flush());
			} catch (error:Exception) {
				outputMutex.release();
				throw error;
			}
			outputMutex.release();
		});
		while (true) {
			var contentLength = -1, ended = false;
			while (true) {
				// An input that ends or fails ends the session.
				var header = switch input.readLine() {
					case Ok(line): line;
					case Err(_): null;
				}
				if (header == null) {
					ended = true;
					break;
				}
				if (header.isEmpty())
					break;
				var lower = header.toLowerCase();
				if (lower.startsWith("content-length:"))
					contentLength = NumberText.parseIntPrefix(lower.removePrefix("content-length:").trim()) ?? -1;
			}
			if (ended)
				break;
			if (contentLength < 0)
				continue;
			var message = readMessage(input, contentLength);
			if (message == null)
				break;
			if (dispatcher.dispatch(message))
				break;
		}
		dispatcher.finish();
		return 0;
	}

	/** The next `length` bytes of input as a message, or null when the input ends or fails before them. */
	static function readMessage(input:BufferedReader, length:Int):Null<String> {
		var bytes = Bytes.alloc(length), done = 0;
		while (done < length) {
			var count = switch input.read(bytes, done, length - done) {
				case Ok(count): count;
				case Err(_): 0;
			}
			if (count == 0)
				return null;
			done += count;
		}
		return bytes.toString();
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
			escaped.append("\\u00" + Format.hex(code, 2).toUpperCase());
			start = json.indexAfter(at);
		}
		if (escaped == null)
			return json;
		escaped.append(json.slice(start));
		return escaped.toString();
	}
}
