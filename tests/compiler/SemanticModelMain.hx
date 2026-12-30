import compiler.core.Source.SourceFile;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationKind;
import runtime.ValueText;
import std.time.Clock;

class SemanticModelMain {
	static function main():Void {
		var source = new SourceFile("Types.hx",
			"package demo; typedef Count = Missing; class Counter {} function make():Count return 1;");
		var tokens = new Lexer(source).tokenizeTable(),
			program = new Parser(tokens).parseProgram();
		var model = new SemanticModel(program, source, "Types", 7, tokens);

		expect(model.revision == 7, "semantic model should retain its source revision");
		expect(model.program == program, "semantic model should retain its parsed program");
		expect(model.declarations.symbol(DeclarationKind.Alias, "Count") != null,
			"semantic model should index aliases");
		expect(model.declarations.symbol(DeclarationKind.Class, "Counter") != null,
			"semantic model should index classes");
		expect(model.declarations.symbol(DeclarationKind.Function, "make") != null,
			"semantic model should index functions");
		var make = model.index.symbolAt(source.text.utf8Bytes().indexOf("make"));
		expect(make != null
			&& make.name == "make"
			&& ValueText.of(make.id) == "Types:function:make", "semantic model should bind declaration positions");

		var emptySource = new SourceFile("Empty.hx", "package demo;");
		var emptyTokens = new Lexer(emptySource).tokenizeTable(),
			emptyProgram = new Parser(emptyTokens).parseProgram();
		new SemanticModel(emptyProgram, emptySource, "Empty", 1, emptyTokens);

		keptResolutions();
		symbolsByPosition();
		manySymbolsByPosition();
		println("PASS: revision-bound semantic model");
	}

	/**
	 * An index that keeps its resolutions (`SemanticIndex.keepResolutions`, as `EditorModels` makes them) holds while each name it
	 * read resolves as it did, and not once one resolves to another symbol or to none, or resolved to two while it was indexed: a
	 * model kept across input revisions binds what one made again would.
	 */
	static function keptResolutions():Void {
		var source = new SourceFile("Square.hx", "package demo; class Square implements Shape {}");
		var tokens = new Lexer(source).tokenizeTable(),
			model = new SemanticModel(new Parser(tokens).parseProgram(), source, "Square", 1, tokens);
		expect(model.index.resolutions == null, "an index keeps no resolutions unless asked to");
		model.index.keepResolutions();
		var shape:SemanticSymbolId = "Shape:interface:Shape", moved:SemanticSymbolId = "Util:interface:Shape";
		model.index.indexTypeReferences(name -> name == "Shape" ? shape : null);
		expect(model.index.symbolIdAt(source.text.utf8Bytes().indexOf("Shape")) == shape,
			"a type reference binds what its name resolves to");
		var resolutions = model.index.resolutions;
		if (resolutions == null)
			throw "an index asked to keep its resolutions keeps them";
		var none = (_:String) -> (null:Null<SemanticSymbolId>),
			noCase = (_:String, _:Int) -> (null:Null<SemanticSymbolId>);
		expect(resolutions.hold(none, name -> name == "Shape" ? shape : null, noCase),
			"the resolutions hold while the name resolves as it did");
		expect(!resolutions.hold(none, name -> name == "Shape" ? moved : null, noCase),
			"the resolutions do not hold once the name resolves to another symbol");
		expect(!resolutions.hold(none, none, noCase), "the resolutions do not hold once the name resolves to none");
		model.index.indexTypeReferences(name -> name == "Shape" ? moved : null);
		expect(!resolutions.hold(none, name -> name == "Shape" ? moved : null, noCase),
			"the resolutions do not hold once a name resolved to two symbols while indexed");
	}

	static function emptyModel(source:SourceFile):SemanticModel {
		var tokens = new Lexer(source).tokenizeTable();
		return new SemanticModel(new Parser(tokens).parseProgram(), source, "Positions", 1, tokens);
	}

	/**
	 * `SemanticIndex.symbolIdAt` answers for every position what a walk of the bindings by start does, whose first that holds the
	 * position, its end included, wins: nested, overlapping, adjacent, empty and equal spans, bound in any order and between searches.
	 */
	static function symbolsByPosition():Void {
		var source = new SourceFile("Positions.hx", ""),
			model = emptyModel(source),
			seed = 12345,
			bound:Array<{start:Int, end:Int, id:SemanticSymbolId}> = [];
		function random(limit:Int):Int {
			seed = (seed * 1103515245 + 12345) & 0x3fffffff;
			return (seed >> 8) % limit;
		}
		for (round in 0...40) {
			for (_ in 0...1 + random(4)) {
				var start = random(200),
					end = start + (random(5) == 0 ? random(80) : random(6)),
					id:SemanticSymbolId = 'Positions:function:f${bound.length}';
				@:privateAccess model.index.bind(id, source.span(start, end));
				bound.push({start: start, end: end, id: id});
			}
			for (position in 0...290) {
				var expected:Null<{start:Int, end:Int, id:SemanticSymbolId}> = null;
				for (binding in bound)
					if (binding.start <= position && binding.end >= position
						&& (expected == null || binding.start < expected.start))
						expected = binding;
				var found = model.index.symbolIdAt(position);
				expect(found == (expected == null ? null : expected.id),
					'position $position after round $round is $found, not ${expected == null ? null : expected.id}');
			}
		}
	}

	/** Looking up every token of a very large file takes milliseconds; a walk of the bindings for each is ten billion steps. */
	static function manySymbolsByPosition():Void {
		var source = new SourceFile("Positions.hx", ""),
			model = emptyModel(source),
			count = 100000,
			id:SemanticSymbolId = "Positions:function:f";
		for (index in 0...count)
			@:privateAccess model.index.bind(id, source.span(index * 10, index * 10 + 5));
		var started = Clock.unixTime(), found = 0;
		for (index in 0...count) {
			if (model.index.symbolIdAt(index * 10 + 2) == id)
				found++;
			if (model.index.symbolIdAt(index * 10 + 7) != null)
				found--;
		}
		var seconds = Clock.unixTime() - started;
		expect(found == count, 'found $found of $count bindings');
		expect(seconds < 5, 'looking up ${count * 2} positions among $count bindings took $seconds s');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
