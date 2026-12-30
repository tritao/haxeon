import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstChildren;
import compiler.syntax.AstChildren.AstChildVisitor;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.LocalBindingChecker;
import compiler.types.analysis.MapEscapeAnalysis;
import compiler.types.analysis.StorageRequirements;
import compiler.types.typing.SyntaxResolutions;
import runtime.ValueText;

/**
 * Analyses that read source before typing tell declarations apart by scope: the same name declared in two blocks, or
 * shadowed by a loop, catch, lambda or pattern variable, is a different variable each time.
 */
class BindingAnalysisMain {
	static function checkReferenceOrder():Void {
		var body = BodyResolution.empty();
		var first = body.recordDeclaration(10, "x", Local, null, null, 0);
		var last = body.recordDeclaration(20, "x", Local, null, null, 0);
		body.recordReference(PlaceWrite, "x", first, 3, null, 0, 0);
		body.recordReference(Use, "x", first, 9, null, 0, 0);
		body.recordReference(PathSet, "x", first, 4, null, 0, 0);
		body.recordReference(Use, "x", first, 2, null, 0, 0);
		body.recordReference(Use, "x.field", last, 9, null, 0, 0);
		expect(body.declarationAt(2, "x") == 10 && body.declarationAt(9, "x") == 20,
			"lookup preserves position and recording order");
		expect(body.declarationAt(3, "x") == BodyResolution.UNSEEN
			&& body.declarationAt(4, "x") == BodyResolution.UNSEEN,
			"lookup excludes writes to places and path sets");
	}

	static function checkReferenceReuse():Void {
		var session = new SyntaxResolutions();
		var fn =
			parse("function main():Void {
			var k = 1;
			inline function f() return k;
			{
				var k = 5;
				var g = () -> f() * 10 + k;
				g();
			}
		}");
		var expected = BodyResolution.ofBody(fn.arguments, fn.body);
		var cached = session.ofFunction(fn);
		var f = cached.declarationNames.indexOf("f");
		expect(f >= 0 && cached.callsThroughClosure(cached.declarationIdentities[f]),
			"shadowed capture requires another walk");
		// Force reuse with both an empty body and a different set of references.
		expect(session.resolveBody(parse("function main():Void {}")).length == 0, "empty body has no stale entries");
		var next = session.resolveBody(parse("function main():Int { var y = 2; return y; }"));
		expect(next.length == 1 && next.names[0] == "y", "new body starts at slot zero");
		expect(session.ofFunction(fn) == cached && cached.length == expected.length && cached.length > 1,
			"cached body keeps only the final walk");
		expect(cached.declarationNames.length == expected.declarationNames.length, "cached declaration count");
		var cachedInitIds = Needed.present(cached.declarationInitializerIds, "cached declarationInitializerIds");
		var expectedInitIds = Needed.present(expected.declarationInitializerIds, "expected declarationInitializerIds");
		for (i in 0...expected.declarationNames.length)
			expect(cached.declarationIdentities[i] == expected.declarationIdentities[i]
				&& cached.declarationNames[i] == expected.declarationNames[i]
				&& cached.declarationKinds[i] == expected.declarationKinds[i]
				&& cached.declarationLambdaDepths[i] == expected.declarationLambdaDepths[i]
				&& cachedInitIds[i] == expectedInitIds[i],
				"cached declarations survive later walks");
		for (i in 0...expected.length)
			expect(cached.names[i] == expected.names[i] && cached.declarations[i] == expected.declarations[i]
				&& cached.positions[i] == expected.positions[i] && cached.referenceAt(i) == expected.referenceAt(i)
				&& cached.lambdaDepthAt(i) == expected.lambdaDepthAt(i)
				&& cached.hasFlag(i, BodyResolution.CAPTURED) == expected.hasFlag(i, BodyResolution.CAPTURED),
				"cached references survive later walks");
	}

	/** Collecting representation types must preserve the alias-only walk, including late writes. */
	static function checkContractInputs():Void {
		var fn =
			parse('function mixed<T>(a:Int,b:Bool,c:Float):Int {
			var local = a;
			var typed:String = "x";
			b = false;
			var number:Int = cast(c,Int);
			return local;
		}');
		var types:Array<compiler.syntax.Ast.AstType> = [];
		var cache = new SyntaxResolutions();
		var combined = new compiler.types.analysis.MutableIterationAliases(fn, cache, types);
		var aliases = new compiler.types.analysis.MutableIterationAliases(fn, cache);
		expect(types.length == 6 && types[0].match(IntType) && types[1].match(BoolType)
			&& types[2].match(FloatType) && types[3].match(StringType) && types[4].match(IntType)
			&& types[5].match(IntType), "contract types preserve order and repeated occurrences");
		for (i in 0...fn.arguments.length) {
			var id = compiler.types.analysis.BindingWalker.parameterIdentity(fn.arguments[i]);
			expect(combined.contains(id) == (i < 2) && combined.contains(id) == aliases.contains(id),
				"only an inferred local alias or assignment prevents narrowing");
			expect(combined.assignments.exists(id) == (i == 1), "parameter assignment after a written type");
		}
	}

	static function checkContractResolution():Void {
		var source = "function pick<T>(a:T,b:T):T { a = b; return a; }";
		var fn = parse(source);
		var readOnly = parse("function first<T>(a:T,b:T):T return a;");
		var cache = new CountingResolutions();
		var facts = new compiler.semantic.DeclarationFacts(new compiler.query.QueryDatabase());
		facts.beginBuild(true);
		compiler.semantic.DeclarationPrints.update(facts, null, {
			aliases: [], enums: [], abstracts: [], interfaces: [], classes: [], functions: [
				fn,
				readOnly
			]
		}, false, null, cache);
		expect(cache.walks == 1, "only the contract with a possible write needs resolution");
		var session = new compiler.types.typing.TypingSession(null, null, null, null, cache);
		var shared = session.syntaxResolutions.ofFunction(fn);
		expect(cache.walks == 1
			&& shared.writes().exists(compiler.types.analysis.BindingWalker.parameterIdentity(fn.arguments[0])),
			"the primary typer reuses the contract resolution");
		var worker = session.workerClone();
		expect(worker.syntaxResolutions.ofFunction(fn) != shared, "workers own their lazy indexes");
		expect(session.syntaxResolutions.ofFunction(parse(source)) != shared && cache.walks == 2,
			"a reparsed body resolves independently");
	}

	static function checkDeclarationSyntax():Void {
		var session = new SyntaxResolutions();
		var fn =
			parse("function main(p:Int):Int {
			var a = p;
			var b:Int = a;
			inline function twice(x:Int) return x + x;
			var c = twice(42);
			var d = c;
			return d;
		}");
		var body = session.ofFunction(fn);
		session.resolveBody(parse("function main():Void { var unrelated:Bool = true; }"));
		var b = body.declarationNames.indexOf("b"), d = body.declarationNames.indexOf("d");
		var copy = parse("function main(p:Bool):Void {}");
		expect(body.declarationType(0, fn.arguments).match(IntType)
			&& body.declarationType(0, copy.arguments).match(BoolType), "parameter type comes from the caller");
		expect(b > 1 && body.declarationType(b, fn.arguments).match(IntType)
			&& body.declarationType(b - 1, fn.arguments) == null && body.declarationType(d, fn.arguments) == null,
			"absent types before and after an annotation");
		var x = d - 1;
		while (x > b && body.declarationNames[x] != "x")
			x--;
		expect(x > b && x < d && body.treeInitializerAt(x).match(IntegerLiteral(42, _)),
			"inline argument keeps its tree initializer");
		expect(body.treeInitializerAt(b) == null && body.treeInitializerAt(d) == null,
			"columnar initializers do not inherit inline syntax");
	}

	static function main():Void {
		checkReferenceOrder();
		checkReferenceReuse();
		checkContractResolution();
		checkContractInputs();
		checkDeclarationSyntax();
		var span = new SourceFile("PrivateAccess.hx", "binding").span(0, 7);
		var inner:AstExpression = Variable("binding", span);
		var wrapped:AstExpression = AnnotatedExpression(PrivateAccess, inner, span);
		var statement:AstStatement = AnnotatedStatement(PrivateAccess, Expression(inner, span), span);
		var collector = new ChildCollector();
		AstChildren.visit(wrapped, collector);
		expect(collector.children.length == 1
			&& ValueText.of(collector.children[0]) == ValueText.of(AstChildren.expressions(wrapped)[0]),
			"private-access expression visitor must match expressions");
		collector.children.truncate(0);
		AstChildren.visitStatement(statement, collector);
		expect(collector.children.length == 1
			&& ValueText.of(collector.children[0]) == ValueText.of(AstChildren.statementExpressions(statement)[0]),
			"private-access statement visitor must match statementExpressions");
		var privateCapture =
			parse('function main():Void { var captured = 0; var f = function():Int return @:privateAccess captured; captured = 1; }');
		var privateStorage = storageOf(privateCapture);
		expect(privateStorage.mutableCaptures.exists(declaration(privateCapture, "captured", 0)),
			"binding walker must see a captured binding inside private access");
		// Cells: a local needs one when a lambda captures it and it is written.
		var fn =
			parse("function main():Void {
			var counter = 0;
			var untouched = 1;
			var read = function():Int return counter + untouched;
			var bump = function():Void { for (i in [1, 2]) { counter++; } };
		}");
		var storage = storageOf(fn);
		expect(storage.mutableCaptures.exists(declaration(fn, "counter", 0)),
			"a captured, written local needs a cell, even written in a loop inside the lambda");
		expect(!storage.mutableCaptures.exists(declaration(fn, "untouched", 0)),
			"a captured local that is never written does not");

		// Sibling declarations of one name are separate variables.
		fn =
			parse("function main():Void {
			var flag = true;
			if (flag) { var x = 0; var f = function():Void { x++; }; } else { var x = 1; var g = function():Int return x; }
		}");
		storage = storageOf(fn);
		expect(storage.mutableCaptures.exists(declaration(fn, "x", 0)), "the first x is captured and written");
		expect(!storage.mutableCaptures.exists(declaration(fn, "x", 1)),
			"the second x, in a sibling block, is only read by its lambda");

		// A lambda parameter of the same name shadows the local.
		fn =
			parse("function main():Void {
			var total = 0;
			total = 1;
			var f = function(total:Int):Int { total = total + 1; return total; };
		}");
		storage = storageOf(fn);
		expect(!storage.mutableCaptures.exists(declaration(fn, "total", 0)),
			"a lambda's own parameter is not a capture of the outer local");

		// Exception edges: written inside a try, declared outside it.
		fn =
			parse("function main():Void {
			var seen = 0;
			var later = 0;
			try { seen = 1; var inside = 2; inside = 3; } catch (e:Dynamic) { later = 1; }
		}");
		storage = storageOf(fn);
		expect(storage.exceptionCells.exists(declaration(fn, "seen", 0)),
			"a local written in a try needs a cell for the exception edge");
		expect(!storage.exceptionCells.exists(declaration(fn, "inside", 0)), "one declared inside the try does not");
		expect(!storage.exceptionCells.exists(declaration(fn, "later", 0)), "nor one written only in the handler");

		// A local function that calls itself lives in a cell.
		fn =
			parse("function main():Int {
			function fact(n:Int):Int { return n <= 1 ? 1 : n * fact(n - 1); }
			return fact(5);
		}");
		storage = storageOf(fn);
		expect(storage.mutableCaptures.exists(declaration(fn, "fact", 0)), "a recursive local function needs a cell");

		// Private maps: per declaration, not per name.
		fn =
			parse("function main():Void {
			var flag = true;
			if (flag) { var parts:Map<String, Int> = new Map(); parts.set(\"a\", 1); } else { var parts:Map<String, Int> = new Map(); leak(parts); }
			for (parts in [1, 2]) { trace(parts); }
		}");
		var privacy = MapEscapeAnalysis.analyze(fn.arguments, fn.body.decode());
		expect(privacy.isPrivate(declaration(fn, "parts", 0)), "a map only used through its operations is private");
		expect(!privacy.isPrivate(declaration(fn, "parts", 1)),
			"a same-named map in a sibling block that escapes is not");

		fn =
			parse("function main():Void {
			var m:Map<String, Int> = new Map();
			var f = function(m:Int):Int return m;
			try { m.set(\"a\", 1); } catch (m:Dynamic) { trace(m); }
			switch (1) { case m: trace(m); default: }
		}");
		privacy = MapEscapeAnalysis.analyze(fn.arguments, fn.body.decode());
		expect(privacy.isPrivate(declaration(fn, "m", 0)),
			"lambda, catch and pattern variables named m do not touch the map");

		fn =
			parse("function main():Void {
			var m:Map<String, Int> = new Map();
			var f = function():Void { m.remove(\"a\"); };
			var g:Map<String, Int> = new Map();
			var h = function():Int return g.size();
			var e:Map<String, Int> = [];
		}");
		privacy = MapEscapeAnalysis.analyze(fn.arguments, fn.body.decode());
		expect(!privacy.isPrivate(declaration(fn, "m", 0)), "a lambda that removes entries makes the map reachable");
		expect(privacy.isPrivate(declaration(fn, "g", 0)), "a lambda that only reads does not");
		expect(privacy.isPrivate(declaration(fn, "e", 0)), "an empty literal typed as a map is a map");

		// Assigned declarations: a write counts for the variable it resolves to, whichever name it shares.
		fn =
			parse("function main():Void {
			var x = 1;
			var y = 1;
			var box = {n: 0};
			if (true) { var x = 2; x = 3; }
			var f = function():Void { y++; box.n = 4; };
		}");
		var assigned = BodyResolution.of(fn.arguments, fn.body.decode()).writes();
		expect(!assigned.exists(declaration(fn, "x", 0)), "writing an inner x does not write the outer one");
		expect(assigned.exists(declaration(fn, "x", 1)), "but it writes the inner one");
		expect(assigned.exists(declaration(fn, "y", 0)), "an increment inside a lambda writes the captured local");
		expect(!assigned.exists(declaration(fn, "box", 0)), "assigning a field of a local does not write the local");

		// Two declarations get one identity only from syntax built wrongly: the check refuses it rather than merging them.
		var file = new SourceFile("Identity.hx", "first second"), at = file.span(0, 5);
		var merged = try {
			LocalBindingChecker.check([], [
				VarDeclaration("first", null, IntegerLiteral(1, at), at, at),
				VarDeclaration("second", null, IntegerLiteral(2, at), at, at)
			], [], file);
			false;
		} catch (_:InternalError) true;
		expect(merged, "two names declared with one identity are an internal error");
		LocalBindingChecker.check([], [
			VarDeclaration("first", null, IntegerLiteral(1, at), at, at),
			VarDeclaration("second", null, IntegerLiteral(2, at), at, file.span(6, 12))
		], [], file);

		println("PASS: binding-aware analyses");
	}

	static function parse(source:String):AstFunction
		return new Parser(new Lexer(new SourceFile("Binding.hx", source)).tokenize()).parseProgram().functions[0];

	/** The identity of the `index`th declaration of `name` in source order. */
	static function declaration(fn:AstFunction, name:String, index:Int):Int {
		var found:Array<SourceSpan> = [];
		collect(fn.body.decode(), name, found);
		if (index >= found.length)
			throw 'no declaration ${index} of "$name"';
		return found[index].start;
	}

	static function collect(statements:Array<AstStatement>, name:String, found:Array<SourceSpan>):Void {
		for (statement in statements)
			switch statement {
				case VarDeclaration(declared, _, _, _, nameSpan) if (declared == name):
					found.push(nameSpan);
				case If(_, yes, no, _):
					collect(yes, name, found);
					collect(no, name, found);
				case Try(tryBranch, catches, _):
					collect(tryBranch, name, found);
					for (caught in catches)
						collect(caught.statements, name, found);
				default:
			}
	}

	static function storageOf(fn:AstFunction):StorageRequirements
		return StorageRequirements.ofBody(BodyResolution.of(fn.arguments, fn.body.decode()), fn.arguments, null,
			null);

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}

private class ChildCollector implements AstChildVisitor {
	public final children:Array<AstExpression> = [];
	public function new() {}
	public function visitChild(child:AstExpression):Void children.push(child);
}

private class CountingResolutions extends SyntaxResolutions {
	public var walks = 0;

	override public function resolveBody(fn:AstFunction):BodyResolution {
		walks++;
		return super.resolveBody(fn);
	}
}
