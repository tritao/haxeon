package tools.dev;

import compiler.core.Source.SourceFile;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon dev check-host-bindings`: fails when code under src/ binds a native (`@:hlNative`) or names a HashLink type
 * (`hl.*`). The compiler and its tools reach the host through the standard library, in code only Haxeon builds, or through
 * `lib/portable`, in the code stock Haxe builds too (ADR 0006, its 2026-12-09 amendment): each binding has one home there.
 * Strings and comments do not count, and every branch of a file's conditional compilation does, read once for each
 * combination of the defines the file tests.
 */
class HostBindings {
	static inline final ROOT = "src";

	public static function run(arguments:Array<String>, home:String):Int {
		if (arguments.length != 0) {
			Sys.stderr().writeString("Usage: haxeon dev check-host-bindings\n");
			return 2;
		}
		var files = [], problems = [];
		collect(Path.join([home, ROOT]), ROOT, files);
		files.sort(Reflect.compare);
		for (relative in files)
			for (problem in check(relative, File.getContent(Path.join([home, relative]))))
				problems.push(problem);
		for (problem in problems)
			Sys.stderr().writeString('FAIL: $problem\n');
		if (problems.length > 0) {
			Sys.stderr()
				.writeString('FAIL: reach the host through std.* (Haxeon-only code) or lib/portable (the compiler core)\n');
			return 1;
		}
		Sys.println('PASS: the ${files.length} files under $ROOT/ bind no natives and name no hl.* types');
		return 0;
	}

	/** The bindings in the file `path` holding `text`, under any combination of the defines it tests. */
	public static function check(path:String, text:String):Array<String> {
		var file = new SourceFile(path, text), found:Map<Int, String> = [];
		var tested = ConditionalCompilation.process(file, [], false).defines;
		for (combination in 0...1 << tested.length) {
			var defines:Map<String, String> = [];
			for (index in 0...tested.length)
				if (combination & (1 << index) != 0)
					defines.set(tested[index], "1");
			var tokens = new Lexer(new SourceFile(path,
				ConditionalCompilation.process(file, defines, false).text)).tokenize();
			for (index in 0...tokens.length) {
				var token = tokens[index];
				if (token.kind == At && index + 2 < tokens.length && tokens[index + 1].kind == Colon
					&& tokens[index + 2].kind == Identifier && tokens[index + 2].text == "hlNative")
					found.set(token.offset, '$path:${file.lineAt(token.offset)}: binds a native (@:hlNative)');
				else if (token.kind == Identifier && token.text == "hl" && (index == 0 || tokens[index - 1].kind != Dot)
					&& index + 2 < tokens.length && tokens[index + 1].kind == Dot
					&& tokens[index + 2].kind == Identifier
					&& isUpper(tokens[index + 2].text))
					found.set(token.offset,
						'$path:${file.lineAt(token.offset)}: names a HashLink type (hl.${tokens[index + 2].text})');
			}
		}
		var offsets = [for (offset in found.keys()) offset];
		offsets.sort(Reflect.compare);
		return [for (offset in offsets) found.get(offset)];
	}

	static function isUpper(name:String):Bool {
		var code = StringTools.fastCodeAt(name, 0);
		return code >= "A".code && code <= "Z".code;
	}

	static function collect(directory:String, relative:String, into:Array<String>):Void
		for (name in FileSystem.readDirectory(directory)) {
			var path = Path.join([directory, name]), child = '$relative/$name';
			if (FileSystem.isDirectory(path))
				collect(path, child, into);
			else if (StringTools.endsWith(name, ".hx"))
				into.push(child);
		}
}
