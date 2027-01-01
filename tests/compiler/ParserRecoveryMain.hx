import compiler.compilation.BodyLoading;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.service.LanguageService;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;

class ParserRecoveryMain {
	static function main():Void {
		var service = new LanguageService("stdlib"),
			source =
				"class Box { public var value:Int; public function read():Int return value; } function main():Int { var box:Box = new Box(); box.value; box.";
		service.update("Main.hx", source);
		try
			service.analyze("Main")
		catch (_:CompileError) {}
		var completion = service.complete("Main.hx", source.byteLength()),
			names = [for (item in completion) item.label];
		if (names.indexOf("value") < 0 || names.indexOf("read") < 0)
			throw "incomplete member access did not retain recovered receiver completion";
		for (item in completion)
			if ((item.label == "value" || item.label == "read") && item.stale == true)
				throw "recovered current completion was incorrectly marked stale";
		var boxDeclaration = source.utf8Bytes().indexOf("box:Box");
		if (service.hover("Main.hx", boxDeclaration + 1) != "box:Box")
			throw "recovered semantic model did not expose the current local type";
		var boxUse = source.utf8Bytes().lastIndexOf("box.");
		var definition = service.definition("Main.hx", boxUse + 1),
			references = service.references("Main.hx", boxUse + 1),
			rename = service.rename("Main.hx", boxUse + 1, "renamed"),
			highlights = service.documentHighlights("Main.hx", boxUse + 1);
		if (definition == null || definition.span.start != boxDeclaration || definition.stale == true)
			throw 'recovered local definition did not resolve to the current declaration: ${definition == null ? "null" : definition.span.start + ":" + definition.stale} expected $boxDeclaration';
		if (references.length < 2 || rename.length != references.length || highlights.length != references.length)
			throw "recovered local references, rename, or highlights were incomplete";
		for (edit in rename)
			if (edit.stale == true)
				throw "recovered rename produced stale edits";
		var valueUse = source.utf8Bytes().lastIndexOf("value;"),
			valueDeclaration = source.utf8Bytes().indexOf("value:Int"),
			memberDefinition = service.definition("Main.hx", valueUse + 1);
		if (memberDefinition == null
			|| valueDeclaration < memberDefinition.span.start
			|| valueDeclaration > memberDefinition.span.end
			|| memberDefinition.stale == true)
			throw "recovered member definition did not resolve to the current field";

		var typeService = new LanguageService("stdlib"),
			typeSource = "function main():Int { var unfinished:";
		typeService.update("Type.hx", typeSource);
		try
			typeService.analyze("Type")
		catch (_:CompileError) {}
		var locals = [for (item in typeService.complete("Type.hx", typeSource.byteLength())) item.label];
		if (locals.indexOf("unfinished") < 0)
			throw "unfinished type annotation discarded its local declaration";

		for (tail in ["consume(", "values[", "true ?", "if (", "switch (", "(item:Int) ->"])
			assertNestedRecovery(tail);
		assertBlocklessClosureTerminators();
		assertDeferSyntax();
		assertHeaderOnlyParsing();
		assertTruncationRecovery();
		assertRepairedSyntaxTyping();
		println("PASS: incomplete member and type recovery support completion");
	}

	static function assertDeferSyntax():Void {
		var source = "function main():Void { defer cleanup(); defer { cleanup(); cleanup(); } cleanup(); }";
		var program = new Parser(new Lexer(new SourceFile("Defer.hx", source)).tokenize()).parseProgram();
		var body = program.functions[0].body.decode();
		if (body.length != 3)
			throw "defer consumed a following statement";
		switch [body[0], body[1]] {
			case [Defer(first, _), Defer(second, _)] if (first.length == 1 && second.length == 2):
			default: throw "defer did not preserve its statement and block bodies";
		}
		var rejected = false;
		try {
			var unbraced = "function main():Void { if (true) defer cleanup(); }";
			new Parser(new Lexer(new SourceFile("UnbracedDefer.hx", unbraced)).tokenize()).parseProgram();
		} catch (_:CompileError) {
			rejected = true;
		}
		if (!rejected)
			throw "unbraced defer was accepted";
		var scoped = "function main():Void { scoped var resource:Null<File> = open(); resource.read(); }";
		var scopedProgram = new Parser(new Lexer(new SourceFile("Scoped.hx", scoped)).tokenize()).parseProgram();
		switch scopedProgram.functions[0].body.decode() {
			case [ScopedDeclaration("resource", _, _, _, _), Expression(_, _)]:
			default: throw "scoped binding did not retain its initializer or following statement";
		}
	}

	static function assertBlocklessClosureTerminators():Void {
		var source = "class ClosureHost {\n"
			+ "  var callback:Void->Void;\n"
			+ "  public function assign() { callback = function() refresh(); var after:Int = 1; }\n"
			+ "  public function declare() { var local = function() refresh(); var after:Int = 2; }\n"
			+ "  function refresh():Void {}\n"
			+ "}";
		var program = new Parser(new Lexer(new SourceFile("BlocklessClosure.hx", source)).tokenize()).parseProgram();
		if (program.classes.length != 1 || program.classes[0].methods.length != 3)
			throw "blockless closure terminators consumed the following declaration";
	}

	static function assertNestedRecovery(tail:String):Void {
		var service = new LanguageService("stdlib"),
			source =
				'function consume(value:Int):Int return value; function main():Int { var available:Int = 1; var values = [1]; $tail';
		service.update("Nested.hx", source);
		try
			service.analyze("Nested")
		catch (_:CompileError) {}
		var names = [for (item in service.complete("Nested.hx", source.byteLength())) item.label];
		if (names.indexOf("available") < 0)
			throw 'nested recovery discarded its enclosing function for "$tail"';
		if (service.diagnostics("Nested.hx").length > 20)
			throw 'nested recovery exceeded its diagnostic budget for "$tail"';
	}

	static function assertRepairedSyntaxTyping():Void {
		// Inferred types only the real typer knows: an initializer's type, a
		// nested block left open, and a statement that failed between valid ones.
		var service = new LanguageService("stdlib"),
			source =
				"class Box { public var value:Int; public function new() {} public function read():Int return value; }\n"
				+ "function wrong():Int return \"text\";\n"
				+ "function main():Int { var box = new Box(); var broken = box.missing + ; var after = box.read(); if (after > 0) { var inner = [after]; inner.";
		service.update("Repaired.hx", source);
		try
			service.analyze("Repaired")
		catch (_:CompileError) {}
		var names = [for (item in service.complete("Repaired.hx", source.byteLength())) item.label];
		if (names.indexOf("push") < 0 || names.indexOf("length") < 0)
			throw 'member access on an inferred local in an unclosed block did not complete its type: $names';
		var locals =
			[for (item in service.complete("Repaired.hx", source.utf8Bytes().indexOf("inner.") - 1)) item.label];
		for (name in ["box", "broken", "after", "inner"])
			if (locals.indexOf(name) < 0)
				throw 'repaired body lost local $name: $locals';
		var afterHover = service.hover("Repaired.hx", source.utf8Bytes().indexOf("after =") + 1);
		if (afterHover != "after:Int")
			throw 'a local after a failed statement was not typed by its initializer: $afterHover';
		var boxHover = service.hover("Repaired.hx", source.utf8Bytes().indexOf("box =") + 1);
		if (boxHover != "box:Box")
			throw 'an inferred local in a repaired body was not typed: $boxHover';
		var readDefinition = service.definition("Repaired.hx", source.utf8Bytes().indexOf("read();") + 1);
		if (readDefinition == null || readDefinition.span.start > source.utf8Bytes().indexOf("read():Int")
			|| readDefinition.span.end < source.utf8Bytes().indexOf("read():Int"))
			throw "a member call in a repaired body did not resolve to its declaration";
		var messages = [for (diagnostic in service.diagnostics("Repaired.hx")) diagnostic.message].join("\n");
		if (!messages.contains("missing"))
			throw 'the failed statement in a repaired body was not reported: $messages';
		if (!messages.contains("String"))
			throw 'a type error in a valid function next to repaired syntax was not reported: $messages';
	}

	static function assertTruncationRecovery():Void {
		var source =
			"package demo; class Box { public var value:Int; public function read(scale:Int):Int { if (scale > 0) return value * scale; return 0; } } function main():Int { var box:Box = new Box(); var values = [1, 2]; var read = (item:Int) -> item + box.value; return switch (values[0]) { case 1: read(41); default: 0; }; }";
		for (end in 0...source.byteLength() + 1) {
			var prefix = source.utf8Bytes().slice(0, end),
				file = new SourceFile("Truncated.hx", prefix);
			try {
				var recovered = new Parser(new Lexer(file).tokenize()).parseProgramRecovering();
				if (recovered.diagnostics.length > 20)
					throw 'recovery diagnostic budget exceeded at prefix $end';
			} catch (error:CompileError) {
				if (error.diagnostic.code != "E0001")
					throw 'recovering parser threw at prefix $end: ${error.diagnostic.message}';
			}
		}
		var errorFile = new SourceFile("ErrorNode.hx", "function main():Void { var incomplete ="),
			errorProgram = new Parser(new Lexer(errorFile).tokenize()).parseProgramRecovering().program;
		if (errorProgram.functions.length != 1)
			throw "error expression recovery discarded its function";
		switch errorProgram.functions[0].body.decode()[0] {
			case VarDeclaration(_, _, ErrorExpression(_), _, _):
			default:
				throw "incomplete initializer did not produce an ErrorExpression";
		}
		var typeFile = new SourceFile("ErrorType.hx", "function main():Void { var incomplete:"),
			typeProgram = new Parser(new Lexer(typeFile).tokenize()).parseProgramRecovering().program;
		switch typeProgram.functions[0].body.decode()[0] {
			case UninitializedDeclaration(_, ErrorType(_), _, _):
			default:
				throw "incomplete annotation did not produce an ErrorType";
		}
		var statementFile = new SourceFile("ErrorStatement.hx", "function main():Void { var = ; return; }"),
			statementProgram = new Parser(new Lexer(statementFile).tokenize()).parseProgramRecovering().program;
		switch statementProgram.functions[0].body.decode()[0] {
			case ErrorStatement(_):
			default:
				throw "malformed statement did not produce an ErrorStatement";
		}
	}

	static function assertHeaderOnlyParsing():Void {
		var source =
			"package demo;\n"
			+ "enum abstract Color(Int) {\n"
			+ "  var Red = 1;\n"
			+ "  var Blue = 2;\n"
			+ "}\n"
			+ "struct Point {\n"
			+ "  public var x:Int;\n"
			+ "  public function norm():Int { return x * x; }\n"
			+ "}\n"
			+ "class GenericBox<T> {\n"
			+ "  public var item:T;\n"
			+ "  public function new(item:T) { this.item = item; }\n"
			+ "  public function read():T { return item; }\n"
			+ "}\n"
			+ "class Sample {\n"
			+ "  public static inline final LIMIT = 42;\n"
			+ "  public static var inferredField = 10 + 20;\n"
			+ "  public var value:Int = 0;\n"
			+ "  public var computed(get, set):Int;\n"
			+ "  function get_computed():Int { return value + 1; }\n"
			+ "  function set_computed(next:Int):Int { value = next; return value; }\n"
			+ "  public function new() { value = 1; }\n"
			+ "  public static function explicit(x:Int):Int { var block = { a: x }; if (block.a > 0) { return block.a + LIMIT; } return 0; }\n"
			+ "  public static function inferredReturn(x:Int) { return x + LIMIT; }\n"
			+ "  public static function inferredParam(x):Int { return x + 1; }\n"
			+ "  public static inline function inlined(x:Int):Int { return x * 2; }\n"
			+ "  public static function genericFn<T>(v:T):T { return v; }\n"
			+ "  @:noGc public static function noGcFn(x:Int):Int { return x; }\n"
			+ "  public static function main():Int { return explicit(1); }\n"
			+ "}\n";
		var file = new SourceFile("demo/Sample.hx", source),
			tokens = new Lexer(file).tokenizeTable(),
			full = new Parser(tokens).parseProgram(),
			semanticParser = new Parser(tokens);
		semanticParser.skipBodies = true;
		var header = semanticParser.parseProgram(),
			declOnly = new Parser(tokens).parseDeclarationsOnly();
		if (!semanticParser.skippedAnyBody)
			throw "semantic skipBodies did not skip any explicit braced body";
		if (header.classes.length != full.classes.length || declOnly.classes.length != full.classes.length)
			throw "header-only parsing changed the number of parsed classes";
		if (header.abstracts.length != 1 || header.abstracts[0].values == null
			|| header.abstracts[0].values.length != 2)
			throw "header-only parsing lost enum abstract values";
		function findClass(program:compiler.syntax.Ast.AstProgram, name:String):compiler.syntax.Ast.AstClass {
			for (decl in program.classes)
				if (decl.name == name)
					return decl;
			throw 'missing class $name';
		}
		function findMethod(decl:compiler.syntax.Ast.AstClass, name:String):compiler.syntax.Ast.AstFunction {
			for (method in decl.methods)
				if (method.name == name)
					return method;
			throw 'missing method ${decl.name}.$name';
		}
		function findField(decl:compiler.syntax.Ast.AstClass, name:String):compiler.syntax.Ast.AstField {
			for (field in decl.fields)
				if (field.name == name)
					return field;
			throw 'missing field ${decl.name}.$name';
		}
		var fullSample = findClass(full, "Sample"),
			headerSample = findClass(header, "Sample"),
			declSample = findClass(declOnly, "Sample");
		// Field initializers (static inline final and inferred var) must remain intact.
		for (fieldName in ["LIMIT", "inferredField", "value"])
			if (findField(headerSample, fieldName).initializer == null
				|| findField(declSample, fieldName).initializer == null)
				throw 'header-only parsing dropped initializer for $fieldName';
		// Explicit braced bodies and accessors must be skipped with identical spans.
		for (skipped in ["explicit", "get_computed", "set_computed"]) {
			var fullM = findMethod(fullSample, skipped),
				headerM = findMethod(headerSample, skipped),
				declM = findMethod(declSample, skipped);
			if (!headerM.body.isEmpty() || !declM.body.isEmpty())
				throw 'header-only parsing did not skip explicit body of $skipped';
			if (headerM.span.start != fullM.span.start || headerM.span.end != fullM.span.end
				|| declM.span.start != fullM.span.start || declM.span.end != fullM.span.end)
				throw 'header-only parsing altered span of $skipped';
		}
		// Semantically significant bodies must be retained under skipBodies, but skipped under parseDeclarationsOnly.
		for (kept in ["new", "inferredReturn", "inferredParam", "inlined", "genericFn", "noGcFn", "main"]) {
			var headerM = findMethod(headerSample, kept),
				declM = findMethod(declSample, kept);
			if (headerM.body.isEmpty())
				throw 'semantic skipBodies wrongly skipped $kept';
			if (!declM.body.isEmpty())
				throw 'parseDeclarationsOnly did not skip $kept';
		}
		// Struct and generic class methods must keep their bodies under semantic skipBodies.
		if (findMethod(findClass(header, "Point"), "norm").body.isEmpty())
			throw "semantic skipBodies wrongly skipped struct method";
		if (findMethod(findClass(header, "GenericBox"), "read").body.isEmpty())
			throw "semantic skipBodies wrongly skipped generic class method";

		// Deferred body token slices: parseDeclarationsOnly(true) records slices over TokenTable so
		// individual bodies materialize on demand via AstFunctions.ensureBody without re-parsing the file.
		var sliced = new Parser(tokens).parseDeclarationsOnly(true),
			slicedSample = findClass(sliced, "Sample");
		for (name in ["explicit", "get_computed", "set_computed", "new", "main"]) {
			var fullM = findMethod(fullSample, name),
				slicedM = findMethod(slicedSample, name);
			if (!slicedM.body.isEmpty())
				throw 'parseDeclarationsOnly(true) eagerly parsed body of $name';
			if (slicedM.bodySlice == null)
				throw 'parseDeclarationsOnly(true) did not record bodySlice for $name';
			var lazyBody = compiler.syntax.AstFunctions.ensureBody(slicedM);
			if (lazyBody.isEmpty() != fullM.body.isEmpty() || lazyBody.rootCount != fullM.body.rootCount)
				throw 'ensureBody rootCount mismatch for $name: ${lazyBody.rootCount} vs ${fullM.body.rootCount}';
		}
		// Existing parseDeclarationsOnly() without recording slices must leave bodySlice null.
		if (findMethod(declSample, "explicit").bodySlice != null)
			throw "parseDeclarationsOnly() unexpectedly recorded bodySlice";

		// Verify seamless upgrade from header-only parse to full parse on full compilation.
		var compiler = new compiler.Compiler("stdlib");
		compiler.update("Helper.hx",
			"class Helper {\n"
			+ "  public static inline final BASE = 10;\n"
			+ "  public static function explicit(x:Int):Int { return x + BASE; }\n"
			+ "  public static function inferred(x:Int) { return x + 1; }\n"
			+ "}\n");
		compiler.update("Main.hx",
			"import Helper;\n"
			+ "class Main {\n"
			+ "  public static function main():Int {\n"
			+ "    var a:Int = Helper.explicit(5);\n"
			+ "    var b:Int = Helper.inferred(a);\n"
			+ "    return b + Helper.BASE;\n"
			+ "  }\n"
			+ "}\n");
		compiler.analyze("Main", null, {
			tolerateUnresolved: true,
			indexedBodyModules: ["Main" => true],
			bodyLoading: HeaderOnlyImports
		});
		var helperState = compiler.modules.get("Helper"),
			mainState = compiler.modules.get("Main");
		if (helperState == null || !helperState.headerOnly)
			throw "deferring analysis did not parse closed Helper header-only";
		if (mainState == null || mainState.headerOnly || mainState.diagnostics.length != 0)
			throw "deferring analysis did not type Main cleanly against header-only Helper";
		// Full compile must seamlessly upgrade Helper from headerOnly to full parse.
		var compiled = compiler.compile("Main");
		var upgradedHelper = compiler.modules.get("Helper");
		if (compiled.ir == null || upgradedHelper == null || upgradedHelper.headerOnly
			|| upgradedHelper.ast == null || upgradedHelper.ast.classes[0].methods[0].body.isEmpty())
			throw "full compile did not upgrade header-only Helper to a full parse";
		testCallSiteTypedBodiesSurviveHeaderOnly();
		testBodyLoadingModes();
	}

	/** What each `BodyLoading` leaves of a module whose bodies are not indexed: nothing without `indexedBodyModules`. */
	static function testBodyLoadingModes():Void {
		function left(bodyLoading:BodyLoading, ?indexed:Map<String, Bool>):String {
			var compiler = new compiler.Compiler("stdlib");
			compiler.update("Helper.hx", "function twice(x:Int):Int { return x * 2; }");
			compiler.update("Main.hx", "import Helper; function main():Int { return Helper.twice(1); }");
			compiler.analyze("Main", null, {indexedBodyModules: indexed, bodyLoading: bodyLoading});
			var helper = compiler.modules.get("Helper");
			if (helper == null)
				throw "analysis lost Helper";
			return (helper.headerOnly ? "header" : "parsed") + (helper.deferredBodies == null ? "" : " deferred");
		}
		for (mode in [Full, DeferTyping, HeaderOnlyImports])
			if (left(mode) != "parsed")
				throw 'an analysis without indexed modules left bodies under $mode';
		if (left(Full, ["Main" => true]) != "parsed")
			throw "a full analysis left bodies";
		if (left(DeferTyping, ["Main" => true]) != "parsed deferred")
			throw "DeferTyping did not parse Helper whole and leave its body untyped";
		if (left(HeaderOnlyImports, ["Main" => true]) != "header deferred")
			throw "HeaderOnlyImports did not leave Helper a header";
	}

	/**
	 * A String method and an enum method are typed from their bodies at each call, so a deferring analysis that reads them from a
	 * closed import must not parse those bodies away.
	 */
	static function testCallSiteTypedBodiesSurviveHeaderOnly():Void {
		var compiler = new compiler.Compiler("stdlib");
		compiler.update("Shade.hx",
			"enum Shade {\n  Dark;\n  Light;\n\n  public function code():Int {\n    return this == Dark ? 1 : 2;\n  }\n}\n");
		compiler.update("Main.hx",
			"import Shade;\n"
			+ "function main():Int {\n"
			+ "  return \"7\".padStart(3, \"0\").codePointCount() + Shade.Dark.code();\n"
			+ "}\n");
		compiler.analyze("Main", null, {
			tolerateUnresolved: true,
			indexedBodyModules: ["Main" => true],
			bodyLoading: HeaderOnlyImports
		});
		var mainState = compiler.modules.get("Main");
		if (mainState == null || mainState.diagnostics.length != 0)
			throw "deferring analysis lost a body that a call is typed from";
		// A warm analysis keeps the program over header-only imports: it has no skipped body to type.
		compiler.update("Helper.hx", "class Helper { public static function twice(x:Int):Int { return x * 2; } }");
		for (body in ["return Helper.twice(1);", "return Helper.twice(extra()); } function extra():Int { return 2;"]) {
			compiler.update("Main.hx", "import Helper; function main():Int { " + body + " }");
			compiler.analyze("Main", null, {
				tolerateUnresolved: true,
				indexedBodyModules: ["Main" => true],
				bodyLoading: HeaderOnlyImports
			});
			var helper = compiler.modules.get("Helper"), warm = compiler.modules.get("Main");
			if (helper == null || !helper.headerOnly || warm == null || warm.diagnostics.length != 0)
				throw "warm deferring analysis typed a skipped body";
		}
	}
}
