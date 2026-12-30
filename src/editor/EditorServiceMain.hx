package editor;

import platform.Console;
import std.io.BufferedReader;
import std.io.Stdio;

/** Standalone JSON-lines entry point for a Pragtical host process. */
class EditorServiceMain {
	static function main():Void {
		var protocol = new LanguageServiceProtocol(new compiler.service.LanguageService("stdlib", null, false, null,
			null, null, compiler.compilation.AllBackendsRegistry.instance));
		var input = new BufferedReader(Stdio.stdin());
		while (true) {
			var line = switch input.readLine() {
				case Ok(read): read;
				case Err(error): throw new Exception(error.describe());
			}
			if (line == null)
				break;
			println(protocol.handle(line));
			Console.flush();
		}
	}
}
