package cli.dev;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token;
import haxe.io.Path;
import sys.io.File;
import sys.io.Process;

/**
 * `haxeon dev check-host-bindings`: fails when a Haxe file of the checkout binds a native (`@:hlNative`) or names a
 * HashLink type (`hl.*`) outside the places that own them. The compiler, its tools, the packages and the scripts reach the
 * host through the standard library, in code only Haxeon builds, or through `lib/portable`, in the code stock Haxe builds
 * too (ADR 0006, its 2026-12-09 amendment): each binding has one home there. The files are those git tracks; strings and
 * comments do not count, and every branch of a file's conditional compilation does, read once for each combination of
 * the defines the file tests.
 */
@:nullSafety(Strict)
class HostBindings {
	/** The places a binding may be, by path prefix, and why. */
	static final EXEMPT = [
		"stdlib/" => "the standard library, where bindings live",
		"lib/portable/" => "the bridges the compiler core takes under both compilers",
		"vendor/" => "third-party sources",
		"tests/compiler/" => "tests of the compiler, natives and their rules among them",
		"tests/differential/" => "programs compared across targets, the HashLink-only parts included",
		"tests/ffi/" => "tests of the native bindings",
		"tests/fixtures/" => "fixture programs and native libraries the tests bind",
		"tests/formatter/" => "formatter inputs that spell HashLink types",
		"tests/native/" => "tests of native libraries",
		"tests/programs/" => "test programs, which exercise the VM and the collector directly",
		"tests/runtime/" => "tests of the VM and the collector",
		"tests/TestMain.hx" => "the compiler's tests, natives and their rules among them"
	];

	public static function run(arguments:Array<String>, home:String):Int {
		if (arguments.length != 0) {
			Sys.stderr().writeString("Usage: haxeon dev check-host-bindings\n");
			return 2;
		}
		var files = [for (path in tracked(home)) if (!exempt(path)) path], problems = [];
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
		Sys.println('PASS: the ${files.length} checked Haxe files bind no natives and name no hl.* types');
		return 0;
	}

	static function exempt(path:String):Bool {
		for (prefix in EXEMPT.keys())
			if (StringTools.startsWith(path, prefix))
				return true;
		return false;
	}

	/** The Haxe files git tracks in the checkout at `home`, relative to it and sorted. */
	static function tracked(home:String):Array<String> {
		var process = new Process("git", ["-C", home, "ls-files", "--", "*.hx"]);
		var output = process.stdout.readAll().toString(), status = process.exitCode();
		process.close();
		if (status != 0)
			throw new InternalError('git ls-files failed in $home (status $status)');
		var files = output.split("\n").filter(path -> path != "");
		files.sort(Reflect.compare);
		return files;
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
		var messages:Array<String> = [];
		for (offset in offsets) {
			var message = found.get(offset);
			if (message != null)
				messages.push(message);
		}
		return messages;
	}

	static function isUpper(name:String):Bool {
		var code = StringTools.fastCodeAt(name, 0);
		return code >= "A".code && code <= "Z".code;
	}
}
