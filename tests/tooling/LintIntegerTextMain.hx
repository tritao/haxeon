import cli.lint.LintCommand;
import cli.lint.TypedLint;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only integer-text` names each use of String's integer positions and sizes (ADR 0012), in every function and
 * method of the file whether or not the program reaches or calls it (an abstract's member, a generic function, an interface's
 * default, which are typed for their errors alone), and not the TextIndex API that replaces them. A standard-library
 * file, which is package code, is read the same way. The rule is opt-in and has no fix.
 */
class LintIntegerTextMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-integer-text-" + Std.random(0x7fffffff)]);
		// The program uses StringBuf, a Haxe compatibility module, whose addSub the rule names.
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\ncompat = ["haxe"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'import std.text.StringBuilder;',
			'',
			'class Reader {',
			'	public function new() {}',
			'',
			'	public function head(text:String):String',
			'		return text.substr(0, 1) + text.charAt(0);',
			'}',
			'',
			'function unused(text:String):Int',
			'	return text.lastIndexOf("/") + text.indexOf("a", 1);',
			'',
			'function main() {',
			'	var text = "a/b";',
			'	var size = text.length + text.charCodeAt(0) + text.indexOf("/");',
			'	var buffer = new StringBuilder();',
			'	buffer.append(text);',
			'	var found = text.find("/");',
			'	trace(found == null ? text : text.slice(found) + text.substring(1));',
			'}',
			'',
			'abstract Name(String) {',
			'	public function size():Int',
			'		return this.length;',
			'}',
			'',
			'function firstOf<T>(items:Array<T>, text:String):Int',
			'	return text.charCodeAt(0);',
			'',
			'interface Named {',
			'	function name():String;',
			'',
			'	function size():Int',
			'		return name().length;',
			'}',
			''
		].join("\n"));
		var mainPath = Path.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("integer-text", [mainPath], "/");
		function use(line:Int, what:String):String
			return '$mainPath:$line: $what reads a String by integer position or size: use TextIndex, a view or a search';
		expect("Main.hx", report.lines, [
			use(9, "substr/substring"),
			use(9, "charAt"),
			use(13, "lastIndexOf"),
			use(13, "indexOf"),
			use(17, "length"),
			use(17, "charCodeAt"),
			use(17, "indexOf"),
			use(21, "substr/substring"),
			use(26, "length"),
			use(30, "charCodeAt"),
			use(36, "length")
		]);
		if (report.failed)
			throw "Main.hx types, but the rule says it failed";

		// A standard-library source, package code that nothing here reaches, is typed as a root and read whole. Storage is
		// the module that reads text at storage offsets, so it always has some.
		var std = TypedLint.find("integer-text", ["stdlib/std/text/Storage.hx"], Sys.getCwd());
		if (std.lines.length == 0 || std.failed)
			throw 'A standard-library file was not read (failed ${std.failed}): ${std.lines.join("\n")}';

		var ran:Null<String> = null;
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran = rule;
			return 1;
		}
		var status = LintCommand.run(["--exclude", "redundant-new", mainPath], null, typedRules);
		if (ran != null || status != 0)
			throw 'A plain lint ran the opt-in rule (status $status)';
		status = LintCommand.run(["--only", "integer-text", mainPath], null, typedRules);
		if (status != 1 || ran != "integer-text")
			throw '--only integer-text did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "integer-text", mainPath], null, typedRules),
			"has no fix");
		Sys.println("PASS: haxeon lint --only integer-text names each use of String's integer API, reached or not");
	}

	static function expect(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join("\n") != expected.join("\n"))
			throw '$label: expected\n${expected.join("\n")}\ngot\n${actual.join("\n")}';

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = Std.string(error);
		if (message == null || message.indexOf(fragment) < 0)
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}
}
