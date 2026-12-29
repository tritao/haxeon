import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic;

/**
 * An editor's analysis after an edit inside function bodies, which types the edited bodies alone
 * (`AnalysisTransaction.trySingleFileBodyFastPath`), reports the null-safety errors and warnings a build of the edited sources
 * reports, in the same order, and none once the edit is taken back.
 */
class AnalyzeNullSafetyMain {
	static final CLEAN = "package app;\n"
		+ "class Box {\n"
		+ "\tpublic var name:String;\n"
		+ "\tpublic function new(name:String) this.name = name;\n"
		+ "\tpublic function rename(next:Null<String>):Void { if (next != null) name = next; }\n"
		+ "\tpublic static function size(text:Null<String>):Int { return text == null ? 0 : text.byteLength(); }\n"
		+ "\t@:nullSafety(Off) public static function loose(text:Null<String>):Int { return 0; }\n"
		+ "}\n"
		+ "function pick(text:Null<String>):String { return text ?? \"none\"; }\n"
		+ "function apply(text:Null<String>):Int { var f = () -> 1; return f(); }\n"
		+ "function main():Int { new Box(\"a\").rename(null); return Box.size(pick(null)) + apply(null) + Box.loose(null); }\n";

	static final RENAME = {from: "{ if (next != null) name = next; }", to: "{ name = next; }"};
	static final SIZE = {from: "{ return text == null ? 0 : text.byteLength(); }", to: "{ return text.byteLength(); }"};
	static final PICK = {from: "{ return text ?? \"none\"; }", to: "{ return text; }"};

	/** Each edit of `CLEAN`, and how many errors a build reports of it. */
	static final EDITS:Array<{name:String, errors:Int, replacements:Array<{from:String, to:String}>}> = [
		{name: "a method", errors: 1, replacements: [RENAME]},
		{name: "a static method", errors: 1, replacements: [SIZE]},
		{name: "a module function", errors: 1, replacements: [PICK]},
		{name: "a lambda", errors: 1, replacements: [{from: "() -> 1", to: "() -> text.byteLength()"}]},
		{
			name: "several errors in one body",
			errors: 2,
			replacements: [
				{from: "{ return text ?? \"none\"; }", to: "{ var size:Int = text.byteLength(); return text; }"}
			]
		},
		{name: "several bodies", errors: 3, replacements: [RENAME, SIZE, PICK]},
		{
			name: "a body with a type error beside one with a null-safety error",
			errors: 2,
			replacements: [
				RENAME,
				{from: "{ return text ?? \"none\"; }", to: "{ return 5; }"}
			]
		},
		{
			name: "a null-safety error before a type error in one body",
			errors: 1,
			replacements: [
				{from: "{ return text ?? \"none\"; }", to: "{ var size:Int = text.byteLength(); return 5; }"}
			]
		},
		{
			name: "a body that is not checked",
			errors: 0,
			replacements: [
				{from: "{ return 0; }", to: "{ var unchecked:String = text; return 0; }"}
			]
		}
	];

	static function main():Void {
		for (edit in EDITS) {
			strict(edit.name, edited(edit.replacements), edit.errors);
			strictThreaded(edit.name, edited(edit.replacements));
		}
		consecutiveEdits();
		Sys.println("PASS: an analysis after a body edit reports the null-safety diagnostics a build reports");
	}

	static function strict(name:String, source:String, errors:Int):Void {
		var expected = outcome(session(source, []), true);
		expect(expected.length == errors,
			'$name: a build reported ${expected.length} errors, not $errors:\n${expected.join("\n")}');
		var editor = session(CLEAN, []);
		expectClean(name, editor);
		editor.update("app/Main.hx", source);
		expectSame('$name: the analysis after the edit', expected, outcome(editor, false));
		expectSame('$name: a second analysis of the edit', expected, outcome(editor, false));
		editor.update("app/Main.hx", CLEAN);
		expectClean('$name, taken back', editor);
	}

	/** A package whose null safety is `strict-threaded` reports the same diagnostics from either request. */
	static function strictThreaded(name:String, source:String):Void {
		var rules = [new NullSafetyRule("", StrictThreaded)], built = session(source, rules);
		var expected = outcome(built, true).concat(warnings(built));
		var editor = session(CLEAN, rules);
		expectClean('$name, strict-threaded', editor);
		editor.update("app/Main.hx", source);
		var found = outcome(editor, false).concat(warnings(editor));
		expectSame('$name: the analysis of a strict-threaded package', expected, found);
	}

	/** An error stands while another body is edited, and each is reported until it is fixed. */
	static function consecutiveEdits():Void {
		var editor = session(CLEAN, []);
		expectClean("consecutive edits", editor);
		for (replacements in [[SIZE], [SIZE, PICK], [PICK], [], [RENAME]]) {
			var source = edited(replacements);
			editor.update("app/Main.hx", source);
			expectSame("consecutive edits", outcome(session(source, []), true), outcome(editor, false));
		}
	}

	static function edited(replacements:Array<{from:String, to:String}>):String {
		var source = CLEAN;
		for (replacement in replacements) {
			expect(source.contains(replacement.from), 'the source has no ${replacement.from}');
			source = StringTools.replace(source, replacement.from, replacement.to);
		}
		return source;
	}

	static function session(source:String, rules:Array<NullSafetyRule>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: rules});
		compiler.update("app/Main.hx", source);
		return compiler;
	}

	/** The errors a build, or an editor's analysis, of `compiler`'s sources fails with, none when it succeeds. */
	static function outcome(compiler:Compiler, build:Bool):Array<String> {
		try {
			if (build)
				compiler.compile("app.Main", null, false);
			else
				compiler.analyze("app.Main");
			return [];
		} catch (error:CompileError)
			return describe(error.diagnostics);
	}

	static function warnings(compiler:Compiler):Array<String>
		return describe(compiler.warnings(["app.Main"]));

	static function describe(diagnostics:Array<Diagnostic>):Array<String>
		return [for (diagnostic in diagnostics)
			'${diagnostic.code} ${diagnostic.span.start}-${diagnostic.span.end}: ${diagnostic.message}'];

	static function expectClean(name:String, compiler:Compiler):Void
		expectSame('$name: the clean source', [], outcome(compiler, false));

	static function expectSame(name:String, expected:Array<String>, actual:Array<String>):Void
		expect(expected.join("\n") == actual.join("\n"),
			'$name reported\n${actual.join("\n")}\nand a build\n${expected.join("\n")}');

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;
}
