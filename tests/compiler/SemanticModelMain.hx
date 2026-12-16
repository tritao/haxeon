import compiler.core.Source.SourceFile;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationKind;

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
		var make = model.index.symbolAt(source.text.indexOf("make"));
		expect(make != null
			&& make.name == "make"
			&& Std.string(make.id) == "Types:function:make", "semantic model should bind declaration positions");

		var emptySource = new SourceFile("Empty.hx", "package demo;");
		var emptyTokens = new Lexer(emptySource).tokenizeTable(),
			emptyProgram = new Parser(emptyTokens).parseProgram();
		new SemanticModel(emptyProgram, emptySource, "Empty", 1, emptyTokens);

		keptResolutions();
		Sys.println("PASS: revision-bound semantic model");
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
		expect(model.index.symbolIdAt(source.text.indexOf("Shape")) == shape,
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

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
