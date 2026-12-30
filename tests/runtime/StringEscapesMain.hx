using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import runtime.ValueText;
import std.code.LoadedModule;

/**
 * Both string decode paths, plain literals and single-quoted literals with interpolation, read \xHH, \uHHHH,
 * \u{...}, three-digit octal and \' as Haxe does, and reject malformed ones at compile time.
 */
class StringEscapesMain {
	static function main():Void {
		// Each entry is a function body returning an Int, and the value it must produce.
		var cases:Array<{body:String, expected:Int}> = [
			{body: '"\\x41".utf8Bytes().codePointAt(0)', expected: 65},
			{
				body: '"\\x7a\\x7A".utf8Bytes().codePointAt(1)',
				expected: 122
			},
			{
				body: '"\\xe9".utf8Bytes().codePointAt(0)',
				expected: 0xE9
			},
			{
				body: '"\\u0041".utf8Bytes().codePointAt(0)',
				expected: 65
			},
			{
				body: '"\\u00e9".utf8Bytes().codePointAt(0)',
				expected: 0xE9
			},
			{
				body: '"\\u20AC".utf8Bytes().codePointAt(0)',
				expected: 0x20AC
			},
			{
				body: '"\\u{41}".utf8Bytes().codePointAt(0)',
				expected: 65
			},
			{
				body: '"\\u{20AC}".utf8Bytes().codePointAt(0)',
				expected: 0x20AC
			},
			{
				body: '"\\u{1F600}".byteLength()',
				expected: 4
			},
			{
				body: '"\\u{1F600}".utf8Bytes().codePointAt(0)',
				expected: 0x1F600
			},
			{
				body: '"\\u{1F600}".utf8Bytes().get(0)',
				expected: 0xF0
			},
			{
				body: '"\\uD83D\\uDE00" == "\\u{1F600}" ? 1 : 0',
				expected: 1
			},
			{
				body: '"\\101".utf8Bytes().codePointAt(0)',
				expected: 65
			},
			{
				body: '"\\377".utf8Bytes().codePointAt(0)',
				expected: 255
			},
			{
				body: '"\\001x".byteLength()',
				expected: 2
			},
			{
				body: '"\\\'".utf8Bytes().codePointAt(0)',
				expected: 39
			},
			{
				body: '"a\\"b".byteLength()',
				expected: 3
			},
			// Single-quoted with interpolation takes the second path.
			{body: "'\\x41${1}\\u{42}'.byteLength()", expected: 3},
			{body: "'\\x41${1}\\u{42}'.utf8Bytes().codePointAt(2)", expected: 66},
			{
				body: "'\\101$$${2}'.utf8Bytes().codePointAt(0)",
				expected: 65
			},
			{
				body: "'\\u00e9${3}\\'\\u{1F600}'.byteLength()",
				expected: 8
			},
			{
				body: "'\\377${1}'.utf8Bytes().codePointAt(0)",
				expected: 255
			},
			{
				body: "'${4}\\uD83D\\uDE00' == '${4}\\u{1F600}' ? 1 : 0",
				expected: 1
			},
			// Text between escapes is copied in runs: escapes at either end, back to back, and between interpolations.
			{body: '"\\tab\\ncd\\x41".byteLength()', expected: 7},
			{body: '"ab\\ncd" == "ab" + "\\n" + "cd" ? 1 : 0', expected: 1},
			{
				body: '"x\\\\\\ty".utf8Bytes().codePointAt(2)',
				expected: 9
			},
			{
				body: '"no escapes here".byteLength()',
				expected: 15
			},
			{
				body: "'ab${1}cd\\nef$$gh${2}'.byteLength()",
				expected: 12
			},
			{
				body: "'ab${1}cd\\nef$$gh${2}' == 'ab1cd\\nef$$gh2' ? 1 : 0",
				expected: 1
			}
		];
		var source = "";
		for (index in 0...cases.length)
			// Each case is called by name, so it is kept; the build would otherwise inline it into main and drop it.
			source += '@:keep function case$index():Int return ${cases[index].body};\n';
		source += "function main():Int return " + [for (index in 0...cases.length) 'case$index()'].join(" + ") + ";";
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main"),
			live = LoadedModule.load(result.artifact.hashLink().hashLinkBytes().toBytes(),
				result.artifact.hashLink().runtimeIdentity).unwrap();
		for (index in 0...cases.length) {
			var actual = live.callInt(live.requireFunctionId('Main.case$index'));
			if (actual != cases[index].expected)
				throw '${cases[index].body} produced $actual, expected ${cases[index].expected}';
		}
		live.dispose();

		var malformed = [
			'"\\x4"',
			'"\\xZZ"',
			'"\\u12"',
			'"\\u{}"',
			'"\\u{110000}"',
			'"\\u{1234567}"',
			'"\\uD800"',
			'"\\12"',
			'"\\x00"',
			'"\\u0000"',
			'"\\u{0}"',
			'"\\000"',
			"'\\x00${1}'",
			'"\\18x"',
			"'\\x4${1}'",
			"'\\u{zz}${1}'",
			"'${1}\\12'"
		];
		for (literal in malformed) {
			var rejected = false;
			try {
				var checker = new Compiler("stdlib");
				checker.update("Main.hx", 'function main():Int { var s = $literal; return s.byteLength(); }');
				checker.compile("Main");
			} catch (error:Dynamic) {
				rejected = ValueText.of(error).contains("Invalid escape sequence");
			}
			if (!rejected)
				throw 'The malformed escape in $literal was not rejected';
		}
		println("PASS: string escapes decode \\x, \\u, \\u{...}, octal and \\' in both literal forms");
	}
}
