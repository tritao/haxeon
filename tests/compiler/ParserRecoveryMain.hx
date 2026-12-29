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
		assertTruncationRecovery();
		assertRepairedSyntaxTyping();
		Sys.println("PASS: incomplete member and type recovery support completion");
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
}
