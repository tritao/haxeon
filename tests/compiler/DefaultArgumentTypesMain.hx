import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;

/**
 * An unannotated argument has its default value's type: a case of an enum, bare or qualified, a value of an enum abstract or a
 * static of a class has the constant's type, not Dynamic, so a call passing another type is rejected and strict code reads the
 * argument without W1009.
 */
class DefaultArgumentTypesMain {
	static final API = "enum DiagnosticSeverity { Error; Warning; }\n"
		+ "enum abstract Mode(String) { var Fast = \"fast\"; var Slow = \"slow\"; }\n"
		+ "class Limits { public static inline final MAX = 40; }\n"
		+ "@:nullSafety(Strict) class Api {\n"
		+ "\tstatic final STAGE = \"stage\";\n"
		+ "\tstatic function length(text:String):Int return text.byteLength();\n"
		+ "\tpublic static function f(?severity = Error):Int return severity == Warning ? 1 : 0;\n"
		+ "\tpublic static function g(stage = STAGE):Int return length(stage);\n"
		+ "\tpublic static function h(severity = DiagnosticSeverity.Warning):Int return severity == Warning ? 1 : 0;\n"
		+ "\tpublic static function mode(value = Fast):Int return length(cast value);\n"
		+ "\tpublic static function max(value = Limits.MAX):Int return value;\n"
		+ "\tpublic static function negative(value = -2):Int return value;\n"
		+ "}\n";

	static function main():Void {
		var built = compile(API + "function main():Int return Api.f() + Api.g() + Api.h() + Api.mode() + Api.max()\n"
			+ "\t+ Api.negative() + Api.g(\"ab\") - Api.f(Warning) + Api.h(Error);");
		if (built.failed)
			throw 'the defaults should compile, got ${describe(built.diagnostics)}';
		var dynamicWarnings = [for (warning in built.diagnostics) if (warning.code == "W1009") warning];
		if (dynamicWarnings.length > 0)
			throw 'strict code read a default-typed argument as Dynamic: ${describe(dynamicWarnings)}';

		rejects("an enum case", "Api.f(3)", "expected DiagnosticSeverity, got Int");
		rejects("a qualified enum case", "Api.h(\"x\")", "expected DiagnosticSeverity, got String");
		rejects("a static constant", "Api.g(4)", "expected String, got Int");
		rejects("an enum abstract value", "Api.mode(1)", "expected Mode, got Int");
		rejects("an inline constant of another class", "Api.max(\"x\")", "expected Int, got String");
		rejects("a negated literal", "Api.negative(1.5)", "expected Int, got Float");

		// A default read from the initializer whose type it gives is a cycle, reported as one.
		var cycle = compile("class Api {\n"
			+ "\tpublic static final LOOP = loop();\n"
			+ "\tpublic static function loop(value = LOOP):String return \"loop\";\n"
			+ "}\nfunction main():Int return Api.loop().byteLength();");
		if (!cycle.failed || !hasMessage(cycle.diagnostics, "depends on it; annotate one of them"))
			throw 'a default read from its own initializer should be a cycle, got ${describe(cycle.diagnostics)}';

		checkConstantTypeEdit();
		Sys.println("PASS: unannotated arguments have the type of a constant default value");
	}

	/** A call is checked again when the constant a default names changes type. */
	static function checkConstantTypeEdit():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Constants.hx", "class Constants { public static final STAGE = \"stage\"; }");
		compiler.update("Api.hx", "import Constants; function stage(value = Constants.STAGE):String return '$value';");
		compiler.update("Main.hx", "function main():Int return Api.stage(\"ab\").byteLength();");
		compiler.compile("Main");
		compiler.update("Constants.hx", "class Constants { public static final STAGE = 1; }");
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			if (hasMessage(error.diagnostics, "expected Int, got String"))
				return;
			throw 'the edited constant should reject the call, got ${describe(error.diagnostics)}';
		}
		throw "a call kept the type of a default whose constant changed type";
	}

	static function rejects(label:String, call:String, message:String):Void {
		var result = compile(API + 'function main():Int return $call;');
		if (!result.failed || !hasMessage(result.diagnostics, message))
			throw '$label: expected "$message", got ${describe(result.diagnostics)}';
	}

	static function compile(source:String):{failed:Bool, diagnostics:Array<Diagnostic>} {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		try {
			return {failed: false, diagnostics: compiler.warnings(compiler.compile("Main").moduleNames)};
		} catch (error:CompileError) {
			return {failed: true, diagnostics: error.diagnostics};
		}
	}

	static function hasMessage(diagnostics:Array<Diagnostic>, message:String):Bool {
		for (diagnostic in diagnostics)
			if (diagnostic.message.contains(message))
				return true;
		return false;
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[${[for (diagnostic in diagnostics) diagnostic.format()].join("; ")}]';
}
