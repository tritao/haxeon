import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;

class StructSyntaxMain {
	static function main():Void {
		var source = "package demo;\n"
			+ "struct Pair<T:Portable> implements Component implements Serializable<T> {\n"
			+ "  public var x:Int;\n"
			+ "  public function new(x:Int) this.x = x;\n"
			+ "}\n",
			file = new SourceFile("Struct.hx", source),
			program = new Parser(new Lexer(file).tokenize()).parseProgram();
		if (program.classes.length != 1)
			throw "struct syntax did not produce a nominal declaration";
		var declaration = program.classes[0],
			structStart = source.utf8Bytes().indexOf("struct Pair"),
			structEnd = source.utf8Bytes().lastIndexOf("}") + 1;
		if (declaration.isStruct != true
			|| declaration.name != "Pair"
			|| declaration.span.start != structStart
			|| declaration.span.end != structEnd)
			throw "struct declaration did not preserve its identity and full source span";
		if (declaration.typeParameters.length != 1 || declaration.interfaces.length != 2 || declaration.base != null)
			throw "struct generic parameters or interface list were parsed incorrectly";
		if (!source.utf8Bytes().slice(declaration.fields[0].span.start,
			declaration.fields[0].span.end).contains("x:Int"))
			throw "struct field source span did not cover its declaration";
		var enumSource = "enum Message<T> implements Equatable implements Hashable { Text(value:T); Empty; }",
			enumProgram =
				new Parser(new Lexer(new SourceFile("EnumConformance.hx", enumSource)).tokenize()).parseProgram();
		if (enumProgram.enums.length != 1 || enumProgram.enums[0].conformances == null
			|| enumProgram.enums[0].conformances.length != 2)
			throw "enum conformances must survive parsing";
		var annotationSource = "@:annotation enum abstract Replicate(Int) { var all; var owner; }",
			annotationProgram =
				new Parser(new Lexer(new SourceFile("Annotation.hx", annotationSource)).tokenize()).parseProgram();
		var annotationMetadata = annotationProgram.abstracts.length == 1
			? annotationProgram.abstracts[0].metadata : null;
		if (annotationProgram.abstracts.length != 1 || annotationProgram.abstracts[0].values == null
			|| annotationMetadata == null
			|| annotationMetadata.length != 1
			|| annotationMetadata[0].name != "annotation")
			throw "metadata on an annotation enum abstract must survive parsing";
		var valueSource = "enum abstract Op(Int) { @:deprecated(\"use B\") var A; var B; }",
			values = new Parser(new Lexer(new SourceFile("Values.hx", valueSource)).tokenize()).parseProgram()
				.abstracts[0].values;
		if (values == null || values.length != 2 || values[0].metadata.length != 1
			|| values[0].metadata[0].name != "deprecated" || values[1].metadata.length != 0)
			throw "metadata on an enum abstract value must survive parsing";

		expectError("struct Point extends Base {}", "cannot extend a class", "extends");
		expectError("struct Point : Located {}", 'use "implements"', ":");
		expectError("enum Message : Equatable { Empty; }", 'use "implements"', ":");
		expectError("struct Point implements Located, Other {}", 'repeat "implements"', ",");
		expectError("enum Message implements Equatable, Hashable { Empty; }", 'repeat "implements"', ",");
		expectError("class Point implements Located, Other {}", 'repeat "implements"', ",");
		expectError("extern struct Point {}", "cannot be declared extern", "struct");
		expectError("struct Point { public var x; }", "requires a type or initializer", ";");
		expectError("struct { public var x:Int; }", "Expected Identifier", "{");
		// A generic struct's bound holds where it is instantiated.
		expectTypingError("interface Sized { function size():Int; } struct Generic<T:Sized> { public var value:T; "
			+ "public function new(value:T) this.value = value; } function main():Int { new Generic(1); return 0; }",
			'does not satisfy constraint');
		expectTypingError('@:value class Point { public var x:Int; } function main():Int return 0;',
			"@:value has been replaced by 'struct'; declare 'struct Point' instead");
		expectTypingError('@:repr("C") struct Point { public var x:Int; } function main():Int return 0;',
			'does not use @:repr');
		expectTypingError("interface HasX { function xValue():Int; } struct Missing implements HasX { public var value:Int; } function main():Int return 0;",
			'does not implement "HasX.xValue"');
		expectTypingError("interface HasX { function xValue():Int; } struct Missing { public function xValue():Int return 42; } "
			+ "function read<T:HasX>(value:T):Int return value.xValue(); function main():Int return read(new Missing());",
			'does not satisfy constraint "interface:HasX');
		var boxed = compiler.Frontend
			.compile("interface HasX { function xValue():Int; } struct Point implements HasX { public function xValue():Int return 42; } "
			+ "function take(value:HasX):Int return value.xValue(); function main():Int return take(new Point());");
		if (new compiler.ir.inspect.IrInterpreter(boxed).run("Main.main") != 42)
			throw "struct interface conversion did not dispatch";
		for (operation in ["indexOf", "contains", "remove"])
			expectTypingError('struct Point { public var x:Int; public function new(x:Int) this.x=x; } '
				+ 'function main():Int { var points = [new Point(1)]; points.$operation(new Point(1)); return 0; }',
				'does not conform to Equatable');
		println("PASS: struct declarations retain spans and report malformed forms");
	}

	static function expectError(source:String, fragment:String, marker:String):Void {
		try {
			new Parser(new Lexer(new SourceFile("InvalidStruct.hx", source)).tokenize()).parseProgram();
			throw 'expected a diagnostic containing "$fragment"';
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(fragment))
				throw 'expected "$fragment", got "${error.diagnostic.message}"';
			var expectedStart = source.utf8Bytes().indexOf(marker);
			if (error.diagnostic.span.start != expectedStart)
				throw 'expected diagnostic at $expectedStart, got ${error.diagnostic.span.start}';
		}
	}

	static function expectTypingError(source:String, fragment:String):Void {
		try {
			compiler.Frontend.type(source);
			throw 'expected a type diagnostic containing "$fragment"';
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(fragment))
				throw 'expected "$fragment", got "${error.diagnostic.message}"';
		}
	}
}
