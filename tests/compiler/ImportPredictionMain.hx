import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.modules.ImportPrediction;

/**
 * An editor's first analysis parses the closure it predicts from the modules' texts before walking it (`ImportPrediction`). The
 * prediction must reach a chain of modules, and the analysis must report what it reports without it, a guess from a comment or a
 * string changing nothing.
 */
class ImportPredictionMain {
	static inline final LENGTH = 40;

	/** `p.U<n>` calls `p.U<n-1>`, by its full name, its short one or an import, and names a module nothing calls in a comment. */
	static function source(index:Int):String {
		var previous = 'U${index - 1}';
		var call = index == 0 ? "1" : index % 3 == 0 ? 'p.$previous.value()' : '$previous.value()';
		var imported = index % 3 == 2 ? 'import p.$previous;\n' : "";
		var error = index == 1 ? 'var wrong:Int = "text";\n' : "";
		return 'package p;\n$imported// Unused\nclass U$index {\n\tpublic static function value():Int {\n\t\t$error\t\treturn $call;\n\t}\n}\n';
	}

	static function compiler(analysisOnly:Bool):Compiler {
		var result = new Compiler("stdlib");
		result.analysisOnly = analysisOnly;
		for (index in 0...LENGTH)
			result.update('p/U$index.hx', source(index));
		result.update("p/Unused.hx", "package p;\nclass Unused {\n\tpublic static function value():Int return 0;\n}\n");
		return result;
	}

	static function errors(target:Compiler):Array<String> {
		try
			target.analyze('p.U${LENGTH - 1}', null, {tolerateUnresolved: true})
		catch (_:CompileError) {}
		var found:Array<String> = [];
		for (name => state in target.modules)
			for (diagnostic in state.diagnostics)
				found.push('$name ${diagnostic.span.start} ${diagnostic.message}');
		found.sort(Reflect.compare);
		return found;
	}

	static function check(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function main():Void {
		var editor = compiler(true);
		var predicted = [
			for (state in ImportPrediction.unparsed(editor.modules, ['p.U${LENGTH - 1}'], 4))
				state.name
		];
		for (index in 0...LENGTH)
			check(predicted.indexOf('p.U$index') >= 0, 'the chain is not predicted at p.U$index: $predicted');
		var fast = errors(editor), plain = errors(compiler(false));
		check(fast.length > 0, "the error of p.U1 is missing");
		check(fast.join("\n") == plain.join("\n"), 'diagnostics differ:\n$fast\n$plain');
		Sys.println("import prediction ok");
	}
}
