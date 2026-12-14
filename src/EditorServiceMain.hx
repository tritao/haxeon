import editor.LanguageServiceProtocol;
import haxe.io.Eof;

/** Standalone JSON-lines entry point for a Pragtical host process. */
@:nullSafety(Strict)
class EditorServiceMain {
	static function main():Void {
		var protocol = new LanguageServiceProtocol(new compiler.service.LanguageService("stdlib"));
		while (true) {
			var line:String;
			try {
				line = Sys.stdin().readLine();
			} catch (_:Eof) {
				break;
			}
			Sys.println(protocol.handle(line));
			Sys.stdout().flush();
		}
	}
}
