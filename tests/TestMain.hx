import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Frontend;
import compiler.NullSafetyRule;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlOpcode;
import compiler.backend.hl.HlSectionPatch;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.incremental.HlFunctionCache;
import compiler.backend.hl.incremental.HlModuleAssembler;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.persistence.HlAssemblerStateCodec;
import compiler.backend.hl.persistence.HlFunctionCacheStateCodec;
import compiler.backend.hl.persistence.HlSymbolStateCodec;
import compiler.backend.hl.persistence.HlTypeDefStateCodec;
import compiler.compilation.BackendArtifacts;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Symbol.SymbolTable;
import compiler.doc.Documentation.DocumentationTools;
import compiler.driver.CompilerArguments;
import compiler.ffi.clang.CHeaderEmitter;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.SourceProvenance;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.gen.IrGenerator;
import compiler.ir.inspect.IrInterpreter;
import compiler.modules.ModuleReachability;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.TypeRegistry;
import compiler.types.TypeRegistry.TypeCompatibility;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.Typer;
import compiler.types.typing.TypingSession;
import platform.HostFiles;
import runtime.ValueText;
import std.Exception;
import std.bytes.Bytes as HaxeBytes;

class TestMain {
	static function main():Void {
		for (modifiers in [
			"override public",
			"public override",
			"private override",
			"public inline override",
			"override public inline"
		])
			new Parser(new Lexer(new SourceFile("override-modifiers.hx",
				'class Child { $modifiers function dispose():Void {} }')).tokenize()).parseProgram();
		var lexicalForms = new Lexer(new SourceFile("lexical-forms.hx", "// line\n/* block */ 'text' ? @")).tokenize();
		if (lexicalForms.length != 4
			|| lexicalForms[0].kind != compiler.syntax.Token.TokenKind.StringLiteral
			|| lexicalForms[1].kind != compiler.syntax.Token.TokenKind.Question
			|| lexicalForms[2].kind != compiler.syntax.Token.TokenKind.At)
			throw "Common Haxe lexical forms were not tokenized";
		new Parser(new Lexer(new SourceFile("nested-interpolation.hx",
			"function nested():String return 'value ${true ? 'nested' : 'other'}';")).tokenize()).parseProgram();
		for (compilerSource in [
			"src/compiler/ffi/hxi/HxiHaxeEmitter.hx",
			"src/compiler/ir/gen/IrGenerator.hx",
			"src/compiler/backend/wasm/lower/WasmFunctionLower.hx",
			"src/compiler/backend/wasm/WasmRepresentation.hx",
			"src/compiler/types/typing/BodyTyper.hx",
			"src/compiler/types/typing/TypeRepresentation.hx"
		])
			try
				new Parser(new Lexer(new SourceFile(compilerSource, HostFiles.readText(compilerSource))).tokenize())
					.parseProgram()
			catch (error:CompileError)
				throw 'Could not parse $compilerSource at ${error.diagnostic.span.start}: ${error.diagnostic.message}';
		var unicodeSource = new SourceFile("unicode.hx", "é\nx");
		if (unicodeSource.bytes.length != 4
			|| unicodeSource.slice(0, 2) != "é"
			|| unicodeSource.lineAt(3) != 2
			|| unicodeSource.byteOffsetAt(1, 1) != 4
			|| unicodeSource.lspPosition(4).character != 1)
			throw "Unicode source indexing did not preserve byte and LSP offsets";
		for (size in [65535, 65536]) {
			var source = new SourceFile("boundary.hx", "a\nb\n".padEnd(size - 1, "x") + "\n");
			if (source.lineAt(size - 1) != 3 || source.lineAtFrom(size, 4) != 4
				|| source.byteOffsetAt(3, 0) != size || source.lineColumnAt(4).column != 1)
				throw "Source line offsets lost precision at the 16-bit boundary";
		}
		var diagnosticLines:Array<String> = [],
			line32 = "//" + "".padEnd(30, "x"),
			line20 = "//" + "".padEnd(18, "x");
		for (_ in 0...24)
			diagnosticLines.push(line32);
		diagnosticLines.push(line20);
		var diagnosticSource = new SourceFile("line-813.hx", diagnosticLines.join("\n") + "\n#\n"),
			lineDiagnostic:Null<compiler.core.Diagnostic.Diagnostic> = null;
		try
			new Lexer(diagnosticSource).tokenize()
		catch (error:CompileError)
			lineDiagnostic = error.diagnostic;
		if (lineDiagnostic == null
			|| lineDiagnostic.span.start != 813
			|| lineDiagnostic.span.file.lineAt(813) != 26
			|| lineDiagnostic.format() != 'line-813.hx:26:1: E0001: Unexpected character "#"')
			throw "Diagnostic formatting reported byte offset 813 instead of line 26, column 1";
		var unicodeTokens = new Lexer(new SourceFile("unicode-token.hx", "\"é\"")).tokenize();
		if (unicodeTokens[0].text != "\"é\"" || unicodeTokens[0].span.end != 4)
			throw "Unicode tokenization did not preserve UTF-8 byte spans";
		var hexTokens = new Lexer(new SourceFile("hex.hx", "0x2A 0Xff")).tokenize();
		if (hexTokens[0].text != "0x2A" || hexTokens[1].text != "0Xff")
			throw "Hexadecimal integer literals were not tokenized";
		var scientificTokens = new Lexer(new SourceFile("scientific.hx", "1e3 1.5E-2")).tokenize();
		if (scientificTokens[0].kind != compiler.syntax.Token.TokenKind.Float
			|| scientificTokens[1].kind != compiler.syntax.Token.TokenKind.Float
			|| scientificTokens[0].text != "1e3"
			|| scientificTokens[1].text != "1.5E-2")
			throw "Scientific-notation literals were not tokenized";
		var separatedTokens = new Lexer(new SourceFile("numeric-separators.hx",
			"1_000 0x10_FF 1_5.2_5e+1_0")).tokenize();
		if (separatedTokens[0].text != "1_000" || separatedTokens[1].text != "0x10_FF"
			|| separatedTokens[2].text != "1_5.2_5e+1_0")
			throw "Numeric separators were not preserved in token spelling";
		var invalidSeparator = false;
		try {
			new Lexer(new SourceFile("invalid-numeric-separator.hx", "1__0")).tokenize();
		} catch (error:CompileError)
			invalidSeparator = error.diagnostic.message.utf8Bytes().indexOf("Numeric separator") >= 0;
		if (!invalidSeparator)
			throw "Invalid numeric separators did not produce a lexical diagnostic";
		var nullCoalesceTokens = new Lexer(new SourceFile("null-coalesce.hx", "value ?? fallback")).tokenize();
		if (nullCoalesceTokens[1].kind != compiler.syntax.Token.TokenKind.NullCoalesce)
			throw "Null-coalescing operator was not tokenized";
		Frontend.compile('function main():Int return "=".code;');
		Frontend.compile('function ordered(a:String, b:String):Bool return a < b || a <= b || a > b || a >= b; function main():Int return ordered("a", "z") ? 42 : 0;');
		expectCompileError('function main():Int return "a" < 1 ? 42 : 0;',
			"Comparison requires matching numeric operands");
		expectCompileError('function main():Int return true >= false ? 42 : 0;',
			"Comparison requires matching numeric operands");
		println("PASS: String ordering accepts matching strings without weakening mixed or boolean ordering");
		// A type's path is its package and name: a `std.Math` beside a module's main type is the standard library's, which
		// Haxe rejects whether or not anything uses it; one in another package is a different path.
		var redefinedMath = new Compiler("stdlib");
		redefinedMath.update("std/Main.hx",
			"package std; class Math { public static function add(a:Int, b:Int):Int return a + b; } function main():Int return Math.add(20, 22);");
		try {
			redefinedMath.compile("std.Main");
			throw 'compiler accepted invalid source; expected "Type name std.Math is redefined from module std.Main"';
		} catch (error:CompileError) {
			if (error.diagnostic.message != "Type name std.Math is redefined from module std.Main")
				throw error;
		}
		var packagedMath = new Compiler("stdlib");
		packagedMath.update("app/Main.hx",
			"package app; class Math { public static function add(a:Int, b:Int):Int return a + b; } function main():Int return Math.add(20, 22);");
		packagedMath.compile("app.Main");
		println("PASS: a type at a standard library type's path is a redefinition on every target");
		Frontend.compile('function main():Int { return 0x2A; }');
		var separatedInteger =
			new IrInterpreter(Frontend.compile('function main():Int return 1_000 + 0x10_FF;')).run("Main.main");
		if (separatedInteger != 5351)
			throw "Numeric separators did not preserve integer literal values";
		var separatedFloat =
			new IrInterpreter(Frontend.compile('function value():Float return 1_5.2_5e-1_0; function main():Int return value() == 1.525e-9 ? 42 : 0;'))
			.run("Main.main");
		if (separatedFloat != 42)
			throw "Numeric separators did not preserve float literal values";
		// The interpreter boxes a sized number at its width and reads it as the targets do (ADR 0024 decision 5).
		var sizedBoxes = new IrInterpreter(Frontend.compile('function main():Int { var huge:UInt64 = 0; huge -= 1; '
			+ 'var small:Int8 = -5, single:Float32 = 1.5; var boxedHuge:Dynamic = huge, ones:Dynamic = (-1:Int64), '
			+ 'boxedSmall:Dynamic = small, boxedSingle:Dynamic = single, minusFive:Dynamic = -5; '
			+ 'if (!(boxedHuge is UInt64) || (boxedHuge is Int64) || boxedHuge == ones) return 1; '
			+ 'if (!(boxedSmall is Int8) || !(boxedSmall is Int) || (boxedSmall is UInt8) || boxedSmall != minusFive) return 2; '
			+ 'if (!(boxedSingle is Float32) || !(boxedSingle is Float) || (minusFive is Float32)) return 3; '
			+ 'var back:UInt64 = boxedHuge, untested:Dynamic = huge, number:Float = untested, backSmall:Int8 = boxedSmall; '
			+ 'if (back != huge || number != 18446744073709551615.0 || backSmall != small) return 4; '
			+ 'return runtime.ValueText.of(boxedHuge) == "18446744073709551615" ? 42 : 5; }')).run("Main.main");
		if (sizedBoxes != 42)
			throw 'The interpreter did not box a sized number at its width (check $sizedBoxes)';
		println("PASS: the interpreter boxes a sized number at its width and reads it as the targets do");
		var signedMinimumProgram = Frontend.compile('function main():Int return -2147483648;');
		if (new IrInterpreter(signedMinimumProgram).run("Main.main") != -2147483648)
			throw "The signed 32-bit minimum integer literal did not preserve its value";
		var hexSignBitProgram = Frontend.compile('function main():Int return 0x80000000;');
		if (new IrInterpreter(hexSignBitProgram).run("Main.main") != -2147483648)
			throw "Hexadecimal sign-bit integer literals did not use two's-complement Int semantics";
		var outOfRangeInteger = false;
		try {
			Frontend.compile('function main():Int return 2147483648;');
		} catch (error:CompileError)
			outOfRangeInteger =
				error.diagnostic.message.utf8Bytes().indexOf("outside the 32-bit range of Int: it is an Int64")
				>= 0;
		if (!outOfRangeInteger)
			throw "A literal beyond 32 bits where an Int is expected did not say it is an Int64";
		var oversizedInteger = false;
		try {
			Frontend.compile('function main():Int return 999999999999999999999999999999999999999999;');
		} catch (error:CompileError)
			oversizedInteger = error.diagnostic.message.utf8Bytes().indexOf("outside the supported range") >= 0;
		if (!oversizedInteger)
			throw "Oversized integer literals did not produce a parser diagnostic";
		var scientificLiteralProgram = Frontend.compile('function main():Int return 1.0e3 == 1000 ? 42 : 0;');
		if (new IrInterpreter(scientificLiteralProgram).run("Main.main") != 42)
			throw "Scientific-notation literals did not parse or type as Float values";
		Frontend.compile('class NullableIntegerField { public var value:Null<Int>; public function new(value:Null<Int>) this.value = value; } function main():Int { var box = new NullableIntegerField(42); if (box.value != null) { var required:Int = box.value; return required; } return 0; }');
		var nullableComprehension =
			Frontend.compile('@:nullSafety(Off) function twice(values:Null<Array<Int>>):Int { var doubled = [for (value in values) value * 2]; return doubled[0]; } function main():Int return twice([21]);');
		if (new IrInterpreter(nullableComprehension).run("Main.main") != 42)
			throw "Nullable array comprehensions did not follow ordinary for-loop iteration";
		var nullableIteratorComprehension =
			Frontend.compile('class NullableItems { public function new() {} public function iterator():Null<Iterator<Int>> return [21].iterator(); } @:nullSafety(Off) function main():Int { var doubled = [for (value in new NullableItems()) value * 2]; return doubled[0]; }');
		if (new IrInterpreter(nullableIteratorComprehension).run("Main.main") != 42)
			throw "Comprehensions did not unwrap nullable iterator results";
		var grownArray =
			Frontend.compile('function main():Int { var values:Array<Int> = []; values[2] = 42; return values[0] + values[2]; }');
		if (new IrInterpreter(grownArray).run("Main.main") != 42)
			throw "IR array writes did not grow with zero-filled integer gaps";
		var grownBoolArray =
			Frontend.compile('function main():Int { var values:Array<Bool> = []; values[2] = true; return values[0] ? 0 : 42; }');
		if (new IrInterpreter(grownBoolArray).run("Main.main") != 42)
			throw "IR array writes did not grow with false-filled boolean gaps";
		var nullableFieldAssignmentProgram =
			Frontend.compile('class NullableFieldCache { public var value:Null<Int>; public function new() {} public function get():Int { if (value == null) value = 42; return value; } } function main():Int return new NullableFieldCache().get();');
		if (new IrInterpreter(nullableFieldAssignmentProgram).run("Main.main") != 42)
			throw "Nullable field assignment did not preserve its non-null flow refinement";
		Frontend.compile('typedef NullableTagState = { tag:Int }; class NullableTagContext { public final exceptionTag:Null<Int>; public var state:Null<NullableTagState>; public function new(tag:Null<Int>) this.exceptionTag = tag; public function touch():Int return 1; } function main():Int { var context = new NullableTagContext(42); if (context.exceptionTag != null) { context.touch(); context.state = { tag: context.exceptionTag }; } return context.state == null ? 0 : context.state.tag; }');
		Frontend.compile('typedef NestedTagState = { tag:Int }; class NestedTagContext { public final exceptionTag:Null<Int>; public var state:Null<NestedTagState>; public function new(tag:Null<Int>) this.exceptionTag = tag; public function touch():Int return 1; } class NestedTagOwner { public final context:NestedTagContext; public function new(tag:Null<Int>) this.context = new NestedTagContext(tag); public function populate():Void { if (context.exceptionTag != null) { context.touch(); context.state = { tag: context.exceptionTag }; } } } function main():Int { var owner = new NestedTagOwner(42); owner.populate(); return owner.context.state == null ? 0 : owner.context.state.tag; }');
		var optionalMetadataProgram =
			Frontend.compile('typedef OptionalMetadata = { @:optional value:Int; } function read(item:OptionalMetadata):Int return item.value == null ? 42 : 0; function main():Int return read({});');
		if (new IrInterpreter(optionalMetadataProgram).run("Main.main") != 42)
			throw "@:optional metadata did not make an omitted anonymous field nullable";
		var nullableOptionalDefaultProgram =
			Frontend.compile('function read(?value:Int = null):Int return value == null ? 42 : value; function main():Int return read();');
		if (new IrInterpreter(nullableOptionalDefaultProgram).run("Main.main") != 42)
			throw "Optional parameters with an explicit null default were not nullable";
		var nullableArrayFieldProgram =
			Frontend.compile('typedef AssemblyPhysicalPart = { var id:String; @:optional var collisionHull:Array<Float>; } function hullLength(source:Array<AssemblyPhysicalPart>, definitionId:String):Int { var parts = [for (part in source) if (part.id == definitionId) part]; if (parts.length != 1 || parts[0].collisionHull == null || parts[0].collisionHull.length < 3 || parts[0].collisionHull.length % 3 != 0) throw "bad hull"; var vertices = parts[0].collisionHull; return vertices.length; } function main():Int return hullLength([{id: "part", collisionHull: [1.0, 2.0, 3.0]}], "part");');
		if (new IrInterpreter(nullableArrayFieldProgram).run("Main.main") != 3)
			throw "A null-checked optional field on a constant-indexed array element was not narrowed";
		var nullableImportedArrayFieldCompiler = new Compiler("stdlib");
		nullableImportedArrayFieldCompiler.update("cadbridge/AssemblySimulationBridge.hx",
			"package cadbridge; typedef AssemblyPhysicalPart = { var id:String; @:optional var collisionHull:Array<Float>; }");
		nullableImportedArrayFieldCompiler.update("Main.hx",
			'import cadbridge.AssemblySimulationBridge.AssemblyPhysicalPart; function hullLength(source:Array<AssemblyPhysicalPart>, definitionId:String):Int { var parts = [for (part in source) if (part.id == definitionId) part]; if (parts.length != 1 || parts[0].collisionHull == null || parts[0].collisionHull.length < 3 || parts[0].collisionHull.length % 3 != 0) throw "bad hull"; var vertices = parts[0].collisionHull; return vertices.length; } function main():Int return hullLength([{id: "part", collisionHull: [1.0, 2.0, 3.0]}], "part");');
		nullableImportedArrayFieldCompiler.compile("Main");
		var packageScopedSourceCompiler = new Compiler("stdlib");
		packageScopedSourceCompiler.addPackageSourceRoot("app", "tests");
		packageScopedSourceCompiler.update("app/RobotArm.hx", "class RobotArm { public function new() {} }");
		packageScopedSourceCompiler.update("app/Main.hx",
			"package app; import app.RobotArm; function main():Int { new RobotArm(); return 42; }");
		packageScopedSourceCompiler.compile("app.Main");
		var enumDependencyCompiler = new Compiler("stdlib");
		enumDependencyCompiler.update("std/Equatable.hx", "package std;\n\ninterface Equatable {}");
		enumDependencyCompiler.update("app/Item.hx",
			"package app; enum Item implements Equatable { Value(value:Int); }");
		enumDependencyCompiler.update("app/Main.hx",
			"package app; import app.Item; function main():Int return Value(1) == Value(1) ? 42 : 0;");
		if (new IrInterpreter(enumDependencyCompiler.compile("app.Main").ir).run("app.Main.main") != 42)
			throw "the prelude's Equatable did not load for a packaged declaration";
		println("PASS: package-scoped roots assign their package to package-less source modules");
		expectCompileError(
			'typedef OptionalHull = { @:optional hull:Array<Float>; } function hullLength(parts:Array<OptionalHull>, alias:Array<OptionalHull>):Int { if (parts[0].hull == null) return 0; alias[0] = {}; return parts[0].hull.length; } function main():Int return 0;',
			// Strict by default: the refinement the store expired leaves a nullable read, which null safety rejects.
			'Null safety: Cannot access "length" of a nullable value.'
		);
		println("PASS: array-element field refinements work and expire after indexed stores");
		var switchExpressionBlockProgram =
			Frontend.compile('function main():Int return switch (1) { case 1: { var prefix = 1; { var value = 1; prefix + value + 40; }; } default: 0; };');
		if (new IrInterpreter(switchExpressionBlockProgram).run("Main.main") != 42)
			throw "A switch expression block after preceding statements lost its result";
		var expressionBodyLambdaProgram =
			Frontend.compile('function apply(callback:Int->Int):Int return callback(42); function main():Int return apply(function(value) value);');
		if (new IrInterpreter(expressionBodyLambdaProgram).run("Main.main") != 42)
			throw "An expression-bodied anonymous function did not return its expression";
		var voidSwitchLambdaProgram =
			Frontend.compile('function consume(callback:Int->Void):Void callback(1); function main():Int { var ready = false; consume(function(value) switch value { case 1: ready = true; case _: }); return ready ? 42 : 0; }');
		if (new IrInterpreter(voidSwitchLambdaProgram).run("Main.main") != 42)
			throw "A void switch expression did not discard non-void arms while preserving side effects";
		var nullCoalesceProgram =
			Frontend.compile('function fallback(value:Null<Int>):Int return value ?? 42; function main():Int return fallback(null) + fallback(17);');
		if (new IrInterpreter(nullCoalesceProgram).run("Main.main") != 59)
			throw "Null-coalescing did not preserve its left value or evaluate the fallback for null";
		var nullableSwitchProgram =
			Frontend.compile('function choose(value:Null<String>):Int return switch (value) { case null: 1; case "hl": 2; case target: 3; } function statement(value:Null<String>):Int { var result = 0; switch value { case null: result = 1; case "hl": result = 2; case target: result = 3; } return result; } function main():Int return choose(null) == 1 && choose("hl") == 2 && choose("other") == 3 && statement(null) == 1 && statement("hl") == 2 && statement("other") == 3 ? 42 : 0;');
		if (new IrInterpreter(nullableSwitchProgram).run("Main.main") != 42)
			throw "Nullable string switches did not match null, literal, and binding cases";
		Frontend.compile('function main():Int return true ? 42 : { var fallback = 0; fallback; };');
		var ternaryObjectProgram =
			Frontend.compile('function project(flag:Bool):Int return (flag ? { answer: 42 } : { answer: 0 }).answer; function main():Int return project(true);');
		if (new IrInterpreter(ternaryObjectProgram).run("Main.main") != 42)
			throw "Ternary object literals were parsed as blocks or evaluated incorrectly";
		var arrayPatternProgram =
			Frontend.compile('function classify(values:Array<Int>):Int return switch values { case [1, 2]: 42; case [left, right]: left + right; default: 0; } function classifyStatement(values:Array<Int>):Int { var result = 0; switch values { case [1, 2]: result = 42; case [left, right]: result = left + right; default: result = 0; } return result; } function main():Int return classify([1, 2]) == 42 && classify([20, 22]) == 42 && classifyStatement([1, 2]) == 42 && classifyStatement([20, 22]) == 42 ? 42 : 0;');
		if (new IrInterpreter(arrayPatternProgram).run("Main.main") != 42)
			throw "Fixed-length array patterns did not match constants or bind elements";
		var arrayPatternAlternativesProgram =
			Frontend.compile('enum PatternKind { I32; Bool; I64; F64; TypeRef; Dyn; } function classify(left:PatternKind, right:PatternKind):Int return switch [left, right] { case [I32 | Bool | I64 | F64 | TypeRef, Dyn]: 42; default: 0; } function main():Int return classify(I32, Dyn);');
		if (new IrInterpreter(arrayPatternAlternativesProgram).run("Main.main") != 42)
			throw "Array pattern alternatives were not expanded before typing";
		var enumArrayPatternProgram =
			Frontend.compile('enum Kind { Single; Pair(value:Int); } function classify(values:Array<Kind>):Int return switch values { case [Kind.Pair(left), Kind.Pair(right)]: left + right; case [Kind.Single, Kind.Single]: 42; default: 0; } function main():Int return classify([Kind.Pair(20), Kind.Pair(22)]) == 42 && classify([Kind.Single, Kind.Single]) == 42 ? 42 : 0;');
		if (new IrInterpreter(enumArrayPatternProgram).run("Main.main") != 42)
			throw "Array patterns did not match enum constructors or bind constructor payloads";
		var repeatedArrayPatternSwitches =
			Frontend.compile('enum FirstTag { First; } enum SecondTag { Second; } function classify(first:Array<FirstTag>, second:Array<SecondTag>):Int { var firstResult = switch first { case [First]: 1; default: 0; }; var secondResult = switch second { case [Second]: 2; default: 0; }; return firstResult + secondResult; } function main():Int return classify([First], [Second]);');
		if (new IrInterpreter(repeatedArrayPatternSwitches).run("Main.main") != 3)
			throw "Array-pattern temporaries from separate switches aliased each other";
		var nullableBlockSwitchProgram =
			Frontend.compile('function choose(flag:Int):Null<String> return switch flag { case 1: { null; } default: "value"; } function main():Int return choose(1) == null && choose(0) == "value" ? 42 : 0;');
		if (new IrInterpreter(nullableBlockSwitchProgram).run("Main.main") != 42)
			throw "A nullable block-expression result was not coerced through its contextual type";
		Frontend.compile('function zero():Int64 return 0; function negative():Int64 return -1; function main():Int return 0;');
		var int64Widening =
			Frontend.compile('function widen(value:Int):Int64 return value; function main():Int return 0;'),
			wideningLowered = false;
		for (fn in int64Widening.functions)
			if (fn.name == Frontend.functionName("widen"))
				if (IrRows.has(fn, IrOpcode.IntToInt64))
					wideningLowered = true;
		if (!wideningLowered)
			throw "Int-to-Int64 widening was not preserved through IR lowering";
		Frontend.compile('function main():Int return ~0;');
		Frontend.compile('enum Kind { Void; Float; } function main():Int { var value:Kind = Kind.Float; return switch value { case Kind.Void: 0; case Kind.Float: 42; }; }');
		Frontend.compile('enum Kind { First; Second; } function main():Int { var value:Kind = Second; return switch value { case First: 0; case Second: 42; }; }');
		Frontend.compile('enum InferredLiteral { Zero; One; } function choose(flag:Int):InferredLiteral return switch flag { case 1: Zero; default: One; } function main():Int return choose(1) == Zero ? 42 : 0;');
		var inferredEnumSwitchProgram =
			Frontend.compile('enum IrType { Iterator(element:Int); Abstract(name:String); } function main():Int { var type:IrType = Iterator(1); var identity = switch type { case Iterator(_): Abstract("hx_iterator"); default: type; }; return switch identity { case Abstract(name): name.byteLength(); case Iterator(_): 0; }; }');
		if (new IrInterpreter(inferredEnumSwitchProgram).run("Main.main") != 11)
			throw "An inferred switch result did not contextualize enum constructors in its earlier branches";
		var abstractEnumSwitchProgram =
			Frontend.compile('enum LoweringKind { Handled(values:Array<Int>); UseDefault; } abstract LoweringResult(LoweringKind) from LoweringKind {} function handled(value:LoweringResult):Int return switch value { case Handled(items): items.length; case UseDefault: 42; } function main():Int return handled(UseDefault);');
		if (new IrInterpreter(abstractEnumSwitchProgram).run("Main.main") != 42)
			throw "Switching on an enum-backed abstract did not match and bind its underlying constructors";
		Frontend.compile('enum LoweringKind { Handled(values:Array<Int>); } abstract LoweringResult(LoweringKind) from LoweringKind { @:from static function fromInstructions(instructions:Array<Int>):LoweringResult return Handled(instructions); } function build():LoweringResult return [1, 2]; function main():Int return 42;');
		var enumPayloadConstantProgram =
			Frontend.compile('enum NumberKind { I32; I64; F32; F64; } enum Storage { Value(kind:NumberKind); } function size(value:Storage):Int return switch value { case Value(I32): 4; case Value(I64): 8; case Value(F32): 4; case Value(F64): 8; default: 0; } function main():Int return size(Value(I32)) + size(Value(F64));');
		if (new IrInterpreter(enumPayloadConstantProgram).run("Main.main") != 12)
			throw "Bare enum constructors inside enum payload patterns were treated as bindings instead of constants";
		var nestedEnumPayloadProgram =
			Frontend.compile('enum ReferenceKind { NullRef; TypeRef(index:Int); } enum Storage { Value(reference:ReferenceKind); } function index(value:Storage):Int return switch value { case Value(TypeRef(number)): number; default: 0; } function main():Int return index(Value(TypeRef(42)));');
		if (new IrInterpreter(nestedEnumPayloadProgram).run("Main.main") != 42)
			throw "Nested enum constructor patterns did not check the tag and bind the nested payload";
		var partialAnonymousEnumPatternProgram =
			Frontend.compile('enum HeapKind { Any; Type(index:Int); } enum Reference { Ref(value:{nullable:Bool, heap:HeapKind}); } function classify(value:Reference):Int return switch value { case Ref({heap:Any}): 42; default: 0; } function main():Int return classify(Ref({nullable: false, heap: Any}));');
		if (new IrInterpreter(partialAnonymousEnumPatternProgram).run("Main.main") != 42)
			throw "Partial anonymous-object enum payload patterns did not type and lower their field path";
		var exhaustiveNestedEnumSwitchProgram =
			Frontend.compile('enum NumberKind { I32; I64; F32; F64; Ref(index:Int); } enum Storage { Value(kind:NumberKind); I8; I16; } function classify(value:Storage):Int return switch value { case I8: 8; case I16: 16; case Value(I32): 1; case Value(I64): 2; case Value(F32): 3; case Value(F64): 4; case Value(Ref(_)): 5; } function main():Int return classify(Value(Ref(42)));');
		if (new IrInterpreter(exhaustiveNestedEnumSwitchProgram).run("Main.main") != 5)
			throw "Exhaustive nested enum patterns were rejected or lowered incorrectly";
		var guardedEnumSwitchProgram =
			Frontend.compile('enum Storage { Value(value:Int); I8; I16; } function unpack(value:Storage, mode:Int):Int return switch value { case Value(number) if (mode == 0): number; case I8 if (mode == 1): 1; case I16 if (mode == 2): 2; case I8: 3; case I16: 4; case Value(_): 42; } function main():Int return unpack(Value(0), 3);');
		if (new IrInterpreter(guardedEnumSwitchProgram).run("Main.main") != 42)
			throw "Guarded enum cases incorrectly hid an unguarded fallback constructor pattern";
		Frontend.compile('enum Reply { Value(value:Int, ?message:String); } function main():Int { var result:Reply = Reply.Value(42); switch result { case Reply.Value(value): return value; } }');
		Frontend.compile('enum Reply { Values(values:Array<Int>); } function main():Int { var result:Reply = Values([40, 2]); return switch result { case Values([first, second]): first + second; default: 0; }; }');
		Frontend.compile('enum Severity { Error; Warning; } function severity(?value:Severity = Error):Severity return value; function main():Int { var value = severity(); return 42; }');
		Frontend.compile('enum Value { Present(value:Int); } function main():Int { var value:Null<Value> = true ? null : Present(42); return 42; }');
		Frontend.compile('enum Value { Present(value:Int); } function main():Int { var value:Value = Present(1); value = Present(42); return 42; }');
		Frontend.compile('enum Value { Present(value:Null<String>); } function identity(value:Value):Value return value; function build():Value { var value = null; return identity(Present(value)); } function main():Int { build(); return 42; }');
		Frontend.compile('typedef Value = { number:Int }; function main():Int { var values:Array<Value> = [{ number: 1 }]; values[0] = { number: 42 }; var value:Null<Value> = switch 0 { case 0: values[0]; default: null; }; return 42; }');
		Frontend.compile('enum Mixed { Value(?first:String, second:Int); } function main():Int { var value:Mixed = Mixed.Value(null, 42); return 42; }');
		Frontend.compile('typedef Options = { final ?name:String; ?final count:Int; } function main():Int { return 42; }');
		Frontend.compile('enum Value { Present; } typedef Options = { ?value:Value }; function main():Int { var options:Options = { value: null }; return 42; }');
		Frontend.compile('function main():Int { var values = [20, 22]; var empty:Array<Int> = []; return values[0] + values[1] + empty.length; }');
		Frontend.compile('class Callback { public var run:(value:Int) -> Int; public function new() run = value -> value + 1; public function invoke():Int return run(41); } function main():Int return new Callback().invoke();');
		Frontend.compile('function main():Int { var values = [20, 22]; values.insert(1, 1); return values[1] + 41; }');
		Frontend.compile('function main():Int { var values:Map<String, Int> = []; values.set("answer", 42); if (!values.exists("answer")) return 0; return values.get("answer"); }');
		Frontend.compile('function main():Int { var values:Map<String, Int> = []; values.set("answer", 42); return values.get("answer"); }');
		Frontend.compile('function main():Int { var values:Map<String, Int> = []; values["answer"] = 42; return values["answer"]; }');
		Frontend.compile('function main():Int { var values:Map<String, Bool> = []; values["answer"] = true; values.clear(); values["answer"] = true; return values.get("answer") ? 42 : 0; }');
		Frontend.compile('function main():Int { var values:Map<String, Int> = ["answer" => 42]; var copied = values.copy(); copied.set("other", 17); return values.exists("answer") && copied.exists("answer") && !values.exists("other") && copied.exists("other") && values.size() == 1 && copied.size() == 2 ? 42 : 0; }');
		Frontend.compile('function consume(values:Iterator<Int>):Int { var total = 0; while (values.hasNext()) total += values.next(); return total; } function main():Int { var values:Map<String, Int> = ["answer" => 42]; return consume(values.iterator()); }');
		var enumEqProgram =
			Frontend.compile('enum Marker { One(value:Int); } function same(left:Marker, right:Marker):Bool return runtime.EnumOf.enumEq(left, right); function main():Int return same(One(1), One(1)) ? 42 : 0;');
		if (new IrInterpreter(enumEqProgram).run("Main.main") != 42)
			throw "Type.enumEq did not lower through the dynamic equality intrinsic";
		Frontend.compile('class GenericMap { public static function has<T>(values:Map<String, T>):Bool return values.keys().hasNext(); } function main():Int { var values:Map<String, Int> = ["answer" => 42]; return GenericMap.has(values) ? 42 : 0; }');
		Frontend.compile('enum InferredConstructor implements Equatable { Value(value:Int); } function make():InferredConstructor { var result = Value(42); return result; } function main():Int return make() == Value(42) ? 42 : 0;');
		Frontend.compile('function main():Int { var values:Map<String, Int> = ["answer" => 42]; for (key in values.keys()) return values.get(key); return 0; }');
		Frontend.compile('function main():Int { var values:Map<String, Int> = ["answer" => 42]; var result = [for (key in values.keys()) values.get(key) ?? 0]; return result[0]; }');
		Frontend.compile('class MapPlan { public var wrapperTypeIndex:Int; public function new(index:Int) this.wrapperTypeIndex = index; } function main():Int { var values:Map<String, MapPlan> = []; var result = [for (key in values.keys()) values.get(key).wrapperTypeIndex]; return result.length; }');
		Frontend.compile('class MapPlan { public var wrapperTypeIndex:Int; public function new(index:Int) this.wrapperTypeIndex = index; } class MapOwner { public var values:Map<String, MapPlan>; public function new(values:Map<String, MapPlan>) this.values = values; public function collect():Array<Int> return [for (key in values.keys()) values.get(key).wrapperTypeIndex]; } function main():Int return new MapOwner([]).collect().length;');
		Frontend.compile('function consume(values:Iterator<Int>):Int { var total = 0; while (values.hasNext()) total += values.next(); return total; } function main():Int return consume([20, 22].iterator());');
		// A missing map value read as Int is 0, as in Haxe: outside null safety (strict rejects the
		// read) Null<Int> converts to Int with null as the default.
		for (source in [
			'@:nullSafety(Off) function main():Int { var values:Map<String, Int> = []; return values.get("answer"); }',
			'@:nullSafety(Off) function main():Int { var values:Map<String, Int> = ["answer" => 42]; if (values.exists("answer")) { values.remove("answer"); return values.get("answer"); } return 1; }',
			'@:nullSafety(Off) function main():Int { var values:Map<String, Int> = ["answer" => 42]; for (key in values.keys()) { values.remove(key); return values.get(key); } return 1; }'
		])
			if (new IrInterpreter(Frontend.compile(source)).run("Main.main") != 0)
				throw "a missing Map<String, Int> value did not read as 0";
		Frontend.compile('function value(flag:Bool):Int { var result:Null<Int> = flag ? 1 : null; if (result == null) result = 2; return result; } function main():Int return value(false);');
		Frontend.compile('function main():Int { return "A".utf8Bytes().get(0); }');
		Frontend.compile('function main():Int { return "A".utf8Bytes().slice(0, 1) == "A" ? 42 : 0; }');
		Frontend.compile('function main():Int { return String.fromCharCode(65) == "A" ? 42 : 0; }');
		Frontend.compile('class Value { public function new() { } } function main():Int { var value = true ? new Value() : null; return value == null ? 0 : 42; }');
		Frontend.compile('class Value { public final number:Int = 42; public function new() { } } @:noReturn function fail():Void throw "missing"; function main():Int { var value:Null<Value> = new Value(); if (value == null) fail(); return value.number; }');
		Frontend.compile('class Value { public final number:Int = 42; public function new() { } } function main():Int { var value:Null<Value> = new Value(); if (value != null && value.number == 42) return value.number; return 0; }');
		Frontend.compile('class Value { public final number:Int = 42; public function new() { } } class Holder { public var value:Null<Value> = null; public function new(value:Null<Value>) { this.value = value; } } function main():Int { var holder = new Holder(new Value()); if (holder.value != null) return holder.value.number; return 0; }');
		expectUncheckedError('class Value { public final number:Int = 42; public function new() { } } class Holder { public var value:Null<Value> = null; public function new(value:Null<Value>) { this.value = value; } } function main():Int { var holder = new Holder(new Value()); if (holder.value != null) { holder.value = null; return holder.value.number; } return 0; }',
			'Field "number" requires an object: the null check on "holder.value" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		// With no check to lose, the read is rejected because the value may be null, not because a check stopped holding.
		expectUncheckedError('class Value { public final number:Int = 42; public function new() { } } class Holder { public var value:Null<Value> = null; public function new(value:Null<Value>) { this.value = value; } } function main():Int { var holder = new Holder(new Value()); return holder.value.number; }',
			'Field "number" requires an object: "holder.value" may be null. Check it first ("if (value != null) ...").');
		// A generic struct may bound its type parameters (tests/programs/generic-struct-bounds.hx runs them).
		Frontend.compile('struct Key<T:Equatable> { public final value:T; public function new(value:T) this.value = value; } function main():Int return 42;');
		// A write through a value that may be null needs the same check as a read, for a class and for a struct held inline.
		expectUncheckedError('class Value { public var number:Int = 0; public function new() { } } class Holder { public var value:Null<Value> = null; public function new() { } } function main():Int { var holder = new Holder(); holder.value.number = 1; return 42; }',
			'Field "number" requires an object: "holder.value" may be null. Check it first ("if (value != null) ...").');
		expectUncheckedError('struct Value { public var number:Int; public function new() number = 0; } class Holder { public final value:Null<Value>; public function new(?value:Value) { this.value = value; this.value.number = 1; } } function main():Int { new Holder(); return 42; }',
			'Field "number" requires an object: the null check on "this.value" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		Frontend.compile('struct Value { public var number:Int; public function new() number = 0; } class Holder { public var value:Null<Value> = null; public function new() { } } function main():Int { var holder = new Holder(); if (holder.value != null) holder.value.number = 1; return 42; }');
		Frontend.compile('function make():String return "value"; function main():Int { var value = null; if (true) value = make(); return value == null ? 0 : 42; }');
		Frontend.compile('function make():String return "value"; function main():Int { var values = []; values.push(make()); return values.length; }');
		Frontend.compile('function main():Int { var values = [3, 1, 2]; values.sort(function(left, right) return left - right); return values[0] + values[1] + values[2] + 36; }');
		expectCompileError('function invalid():Void return 42; function main():Int return 0;',
			'Type mismatch for return: expected Void, got Int');
		Frontend.compile('function main():Int { var values = ["a", "b"]; return values.join(",") == "a,b" ? 42 : 0; }');
		Frontend.compile('function apply(callback:(Int, Int)->Int):Int return callback(1, 2); function main():Int return apply(function(_, _) return 42);');
		Frontend.compile('function choose<T>(value:T, enabled:Bool = true):T return value; function main():Int return choose(42);');
		Frontend.compile('function choose<T>(value:T, ?message:String):T return value; function main():Int return choose(42);');
		Frontend.compile('class GenericDefaults { public static function same<T>(expected:T, actual:T, message:String = ""):Bool return expected == actual; } function main():Int return GenericDefaults.same(42, 42) ? 42 : 0;');
		Frontend.compile('class GenericNominalResult<T> { public function new() {} public function ready():Bool return true; } function main():Int { var value:GenericNominalResult<Int> = new GenericNominalResult<Int>(); return value.ready() ? 42 : 0; }');
		Frontend.compile('class GenericInstance { public function new() {} public function keep<T>(value:T):T return value; } function main():Int return new GenericInstance().keep(42);');
		Frontend.compile('function main():Int { var remainder = 5.5 % 2.0; return remainder == 1.5 ? 42 : 0; }');
		expectCompileError('function choose<T>(value:T, enabled:Bool = true):T return value; function main():Int return choose();',
			'Function "Main.choose" expects 1 to 2 arguments, got 0');
		Frontend.compile('@:noReturn function fail():Void throw "failure"; function value():String { fail(); return null; } function main():Int return 42;');
		Frontend.compile('@:noReturn function fail():Void throw "failure"; function value():String return if (true) "value" else { fail(); null; }; function main():Int return 42;');
		typeSource(new SourceFile("infinite-loop.hx",
			"function parse():Int { while (true) { continue; } }"), true);
		var selectedMain:Map<String, Bool> = ["dynamicText" => true, "main" => true],
			runtimeDependencyProgram = new Parser(new Lexer(new SourceFile("runtime-dependency.hx",
				'function dynamicText(value:Dynamic):String return "value: " + value; function main():Int { dynamicText("typed"); return 0; }'))
				.tokenize())
				.parseProgram(),
			runtimeDependencyResult = Typer.type(compiler.semantic.SemanticProgram.analyze(runtimeDependencyProgram),
				{selected: selectedMain}),
			plainProgram = new Parser(new Lexer(new SourceFile("plain-session.hx",
				"function main():Int return 0;")).tokenize()).parseProgram(),
			plainResult = Typer.type(compiler.semantic.SemanticProgram.analyze(plainProgram), {selected: selectedMain});
		if (runtimeDependencyResult.runtimeDependencies.length != 1
			|| runtimeDependencyResult.runtimeDependencies[0].functionName != "dynamicText"
			|| runtimeDependencyResult.runtimeDependencies[0].target != "runtime.ValueText"
			|| plainResult.runtimeDependencies.length != 0)
			throw "Typing session runtime dependencies were incorrect or leaked between programs";
		Frontend.compile('function values():Array<Int> { var result = []; result.push(42); return result; } function main():Int { return values()[0]; }');
		Frontend.compile('typedef Reply = { values:Array<Int> }; function values():Reply { var values = []; return { values: values }; } function main():Int return values().values.length;');
		new Parser(new Lexer(new SourceFile("expression-block-statements.hx",
			'function main():Int return if (true) { var value = 0; if (true) value = 21; else value = 0; value + 21; } else 0;'))
			.tokenize()).parseProgram();
		Frontend.compile('class PollingQueue { public function new() {} public function poll():Bool return false; } function main():Int { var events = new PollingQueue(); if (false) {} else {} while (events.poll()) {} for (value in [0]) {} return 42; }');
		Frontend.compile('function main():Int return switch 0 { case 0: if (false) {} else return 1; 42; default: 42; };');
		var privateAlias = new Parser(new Lexer(new SourceFile("private-alias.hx",
			"private typedef Internal = Int;")).tokenize()).parseProgram();
		if (privateAlias.aliases[0].visibility != compiler.syntax.Ast.AstVisibility.Private)
			throw "Private type alias visibility was not preserved";
		new Parser(new Lexer(new SourceFile("terminating-switch-expression.hx",
			'function main():Int { var value = switch 0 { case 0: return 42; default: 0; }; return value; }'))
			.tokenize()).parseProgram();
		Frontend.compile('function main():Int { switch 0 { case 0: return 42; default: return 0; }; }');
		Frontend.compile('function main():Int { var values = []; return values.length; }');
		Frontend.compile('function main():Int { var value:Int; do { value = 42; } while (false); return value; }');
		expectCompileError('function main():Int { do { return 1; } while (1); }', 'Do-while condition must be Bool');
		Frontend.compile('function main():Int { do { break; } while (true); return 0; }');
		Frontend.compile('function main():Int { var i = 0; do { i++; continue; } while (i < 3); return i; }');
		expectCompileError('function main():Int { break; return 0; }', 'break is only valid inside a loop');
		var values = [
			-0x1FFFFFFF,
			-0x2000,
			-0x1FFF,
			-0x80,
			-1,
			0,
			1,
			0x7F,
			0x80,
			0x1FFF,
			0x2000,
			0x1FFFFFFF,
		];
		for (value in values) {
			var decoded = decodeIndex(new std.bytes.BytesReader(HlWriter.encodeIndex(value)));
			if (decoded != value)
				throw 'index round trip failed: $value became $decoded';
		}
		println("PASS: signed HLB index boundary cases round trip");

		var invalid = new HlCode();
		invalid.types = [Simple(HlType.Void), Function([], 0)];
		invalid.functions = [new HlFunction(1, 0, [0], [Return(0)])];
		invalid.entryPoint = 1;
		expectError(invalid, "Entry point 1 is not a function");

		var unknownLabel = baseControlFlowModule();
		unknownLabel.functions = [
			new HlFunction(2, 0, [1, 1], [JumpSignedLessOrEqual(0, 1, 2), Return(0),])
		];
		expectError(unknownLabel, 'Unknown label 2 in function 0');

		var duplicateLabel = baseControlFlowModule();
		duplicateLabel.functions = [new HlFunction(2, 0, [1], [Label(0), Label(0), Return(0),])];
		expectError(duplicateLabel, 'Duplicate label 0 in function 0');
		println("PASS: malformed module is rejected before serialization");

		var testModuleId = std.bytes.Bytes.alloc(16),
			patchBytes = HlSectionPatch.encode(testModuleId, 7, 8, {
				replaced: [{path: "app.Main", bytes: std.bytes.Bytes.ofString("section")}],
				removed: ["app.Gone"],
				renames: [{module: "app.Main", from: "app.Main.run", to: "app.Main.run~retired8"}],
				guards: [{
					key: {module: "app.Main", member: "app.Main.run~retired8"},
					description: "run changed signature"
				}],
				migrations: [{
					type: {module: "app.Main", member: "app.Main"},
					initializer: {module: "app.Main", member: "app.Main.__liveinit"}
				}]
			}),
			patch = HlSectionPatch.decode(patchBytes);
		if (patch.baseRevision != 7 || patch.revision != 8 || patch.moduleId.compare(testModuleId) != 0)
			throw "HLP round trip lost the module or its revisions";
		var content = patch.content;
		if (content.replaced.length != 1 || content.replaced[0].path != "app.Main"
			|| content.replaced[0].bytes.toString() != "section" || content.removed.join(",") != "app.Gone"
			|| content.renames.length != 1 || content.renames[0].to != "app.Main.run~retired8"
			|| content.guards.length != 1 || content.guards[0].description != "run changed signature"
			|| content.migrations.length != 1 || content.migrations[0].initializer.member != "app.Main.__liveinit")
			throw "HLP round trip lost its sections, renames, guards or migrations";
		try {
			HlSectionPatch.decode(patchBytes.sub(0, patchBytes.length - 1));
			throw "truncated HLP was accepted";
		} catch (error:InternalError) {
			if (error.message != "Truncated HLP 14 patch")
				throw error;
		}
		println("PASS: HLP 14 sections, renames, guards and migrations round trip strictly");

		var ir = new IrProgram("main");
		var builder = new IrBuilder();
		builder.constInt(7);
		var repeated = builder.constInt(7);
		builder.returnValue(repeated);
		ir.functions.push(builder.finish("main", IrType.I32, Ordinary));
		var lowered = HlLower.lower(ir);
		if (lowered.ints.length != 1 || lowered.ints[0] != 7)
			throw "IR lowering did not deduplicate integer constants";
		if (lowered.functions[0].registers.length != 2)
			throw "IR lowering did not allocate registers for temporary values";
		println("PASS: IR lowering allocates registers and deduplicates constants");

		expectCompileError('function main():Int { return missing; }', 'Unknown variable "missing"');
		Frontend.compile('class Defaults { public static inline final WIDTH = 220; public function new(width:Int = WIDTH) {} } function main():Int { new Defaults(); return Defaults.WIDTH; }');
		expectCompileError('class Defaults { public static function read(value:Int = caller):Int return value; } function main():Int { var caller = 42; return Defaults.read(); }',
			'Unknown variable "caller"');
		Frontend.compile('interface Reader { public function read():Int; } class Source implements Reader { public function new() {} public function read():Int return 42; } function consume(reader:Reader):Int return reader.read(); function main():Int return consume(new Source());');
		Frontend.compile('class Entry { public final value:String; public function new(value:String) this.value = value; } function invoke(callback:Null<Entry>->Void):Void callback(new Entry("ok")); function main():Int { invoke(function(entry) { if (entry != null) { var value = entry.value; } }); return 0; }');
		expectCompileError('function add(a:Int, b:Int):Int { return a+b; } function main():Int { return add(1); }',
			'Function "Main.add" expects 2 arguments, got 1');
		expectCompileError('function main():Int { if (1 < 2) return 1; }',
			'Function Main.main does not return on every path');
		expectCompileError('function main():Int { if (1) return 1; else return 2; }', 'If condition must be Bool');
		expectCompileError('function main():Int { return 1 ? 2 : 3; }',
			'Conditional expression requires a Bool condition');
		Frontend.compile('typedef Holder = { value:Null<String> }; function read(holder:Holder):Int return holder.value != null && holder.value.byteLength() > 0 ? 1 : 0; function main():Int return 0;');
		Frontend.compile('typedef Location = { path:String, start:Null<Int> }; function contains(location:Location, path:String, minimum:Int):Bool return location.path == path && location.start != null && location.start >= minimum; function main():Int return 0;');
		Frontend.compile('function nullablePrimitive(value:Int):Null<Int> return value; function main():Int return nullablePrimitive(42) == null ? 0 : 42;');
		// The capture tests check a captured nullable's storage; strict null safety trusts no narrowing of a captured local
		// in a lambda that may run later (TypingContext.nullSafetyClosure), so they are compiled outside it.
		var nullablePrimitiveCaptureProgram =
			Frontend.compile('@:nullSafety(Off) function capture(value:Null<Int>):Int { var callback = function() { return value == null ? 0 : value; }; return callback(); } function main():Int return capture(42);');
		if (new IrInterpreter(nullablePrimitiveCaptureProgram).run("Main.main") != 42)
			throw "A flow-narrowed nullable primitive capture used the wrong closure storage type";
		var nullableMutableCaptureProgram =
			Frontend.compile('function main():Int { var value:Null<Int> = null; var set = function() { value = 42; }; set(); if (value == null) return 0; return value; }');
		if (new IrInterpreter(nullableMutableCaptureProgram).run("Main.main") != 42)
			throw "A flow-narrowed nullable mutable capture used the wrong cell storage type";
		Frontend.compile('@:nullSafety(Off) function invoke(?done:Void->Void):Void { var outer = function() { var inner = function() { if (done != null) done(); }; inner(); }; outer(); } function main():Int { invoke(); return 0; }');
		Frontend.compile('function main():Int { var value = 0; var update = function() { value = 42; }; update(); return value; }');
		expectUncheckedError('function invoke(?done:Void->Void):Void { var outer = function() { done(); }; outer(); } function main():Int { invoke(); return 0; }',
			'Cannot call non-function "done"');
		Frontend.compile('function main():Int { var values:Map<String, Array<Int>> = []; var found = values.get("key"); return found == null ? 0 : found.length; }');
		Frontend.compile('function main():Int { var dynamicValue:Dynamic = "value"; var text:String = dynamicValue; dynamicValue = 42; var integer:Int = dynamicValue; return text.byteLength() + integer; }');
		Frontend.compile('function accept(value:Float):Float return value; function main():Int { var dynamicValue:Dynamic = 40; return Math.trunc(accept(dynamicValue + 2)); }');
		Frontend.compile('function wait(?seconds:Float):Float return seconds == null ? 0.0 : seconds; function main():Int return Math.trunc(wait(10));');
		Frontend.compile('class NullableDefaults { public var value:Null<Float>; public function new(value:Null<Float> = null) this.value = value; public function optional(?value:Null<Float> = null):Null<Float> return value; } function main():Int return new NullableDefaults().value == null ? 0 : 1;');
		Frontend.compile('function main():Int return "abcabc".utf8Bytes().lastIndexOf("abc");');
		Frontend.compile('function main():Int { var start:Dynamic = 1; return "abc".utf8Bytes().drop(start).byteLength(); }');
		Frontend.compile('enum Choice { First; Second; } function choose(flag:Bool, other:Choice):Choice return flag ? First : other; function reverse(flag:Bool, other:Choice):Choice return flag ? other : Second; function main():Int return 0;');
		Frontend.compile('function choose(value:Null<String>):Int { var chosen = value == null ? (true ? "fallback" : "unused") : value; return chosen.byteLength(); } function main():Int return choose(null);');
		Frontend.compile('function text(value:Dynamic):String return "value"; function choose(value:Dynamic):Null<String> return value == null ? null : text(value); function main():Int return choose(null) == null ? 0 : 1;');
		Frontend.compile('function lookup(values:Map<String, Int>, key:Null<String>):Int { var found = key == null ? null : values.get(key); if (found == null) return 0; return found; } function main():Int return lookup([], null);');
		Frontend.compile('class Values { public var items:Null<Array<Int>>; public function new(items:Null<Array<Int>>) { this.items = items; } } function choose(values:Values):Array<Int> { var result = values.items == null ? [] : values.items; return result; } function main():Int return choose(new Values(null)).length;');
		Frontend.compile('typedef ValuesRecord = { items:Null<Array<Int>> }; function choose(values:ValuesRecord):Array<Int> { var result = values.items == null ? [] : values.items; return result; } function main():Int return 0;');
		Frontend.compile('typedef OptionalValues = { ?items:Array<Int> }; function choose(values:OptionalValues):Array<Int> { var result = values.items == null ? [] : values.items; return result; } function main():Int return 0;');
		Frontend.compile('function choose(value:Null<String>):Int { switch 1 { case 1 if (value != null): return value.byteLength(); default: return 0; } } function main():Int return choose(null);');
		Frontend.compile('function choose(value:Null<String>):Int return switch 1 { case 1 if (value != null): value.byteLength(); default: 0; }; function main():Int return choose(null);');
		expectCompileError('function main():Int { var value = true ? 1 : "wrong"; return 0; }',
			'Conditional branches must have matching types');
		// A lambda's typed argument must take what its context passes: Haxe rejects both.
		expectCompileError('function choose(flag:Bool):Void { var f = flag ? (x:String) -> {} : (y:Int) -> {}; } function main():Int return 0;',
			'Lambda argument type does not match its context');
		expectCompileError('function main():Int { var f:Int->Void = (x:String) -> {}; return 0; }',
			'Lambda argument type does not match its context');
		// An Int argument takes a Float in a function type, never the other way round, as in Haxe.
		expectCompileError('function main():Int { var f:Float->Void = (x:Int) -> {}; return 0; }',
			'Lambda argument type does not match its context');
		expectCompileError('function main():Int { return switch 1 { case 1: 42; }; }',
			'Switch expression requires a default branch');
		expectCompileError('enum abstract Shape(Int) { var Circle = 1; var Square = 2; var Triangle = 3; } function main():Int { var shape = Shape.Square; return switch shape { case Circle: 0; case Square: 42; }; }',
			'Enum abstract switch is missing values: Triangle');
		expectCompileError('enum abstract Shape(Int) { var Circle = 1; var Square = 2; } function main():Int { var shape = Shape.Square; switch shape { case Circle: return 0; } return 42; }',
			'Enum abstract switch is missing values: Square');
		expectCompileError('enum abstract Kind(Int) { var A = 1; var B = 2; } function pick(k:Null<Kind>):Int return switch k { case A: 1; }; function main():Int return pick(null);',
			'Enum abstract switch is missing values: B');
		expectCompileError('function pick(n:Null<Float>):Int return switch n { case 1.5: 1; default: 0; }; function main():Int return pick(null);',
			'Switch requires an Int, String, Bool, array, or enum value');
		// E1021 names the missing case as the switch wrote it: a tuple, a structure of the fields its patterns read, or one value.
		expectCompileError('enum E { A; B; } function main():Int { var a = A, b = B; return switch [a, b] { case [A, _]: 1; case [B, A]: 2; }; }',
			'Tuple switch is missing cases: [B, B]');
		expectCompileError('enum E { A; B; } function main():Int { var item = {e: A, n: 1, at: {e: B}}; return switch item { case {e: A, at: {e: _}}: 1; case {e: B, at: {e: A}}: 2; }; }',
			'Structure switch is missing cases: {e: B, at: {e: B}}');
		expectCompileError('class P { public function new() {} } function main():Int { var p:Null<P> = new P(); return switch p { case null: 1; }; }',
			'Switch is missing cases: _');
		// Nested patterns cover a case only when they cover every value below it, at any depth.
		expectCompileError('enum I { A; B(x:Int); } enum O { W(i:I); P; } function main():Int { var o = P; return switch o { case W(A): 1; case P: 2; }; }',
			'Enum switch is missing cases: W');
		expectCompileError('enum I { A; B(x:Int); } enum O { W(i:I); P(v:Int); } enum R<T, E> { G(v:T); F(e:E); } function main():Int { var r:R<Int, O> = G(1); return switch r { case G(_): 1; case F(W(A)): 2; case F(P(_)): 3; }; }',
			'Enum switch is missing cases: F');
		// Growing an array with no value for the new elements is E1035 on an element type with no natural default (ADR 0030),
		// whether the call would grow at run time or not, and in a generic body too.
		function noDefault(type:String):String
			return 'Array<$type>.resize(length) would make elements no code wrote: use truncate(length) to shorten, '
				+ 'resize(length, fill) to grow, or Array<Null<T>> for slots filled later';
		var growth =
			'class Box { public function new() {} } struct Point { public final x:Int; public function new(x:Int) this.x = x; } '
			+ 'enum Shade { Light; } enum abstract Level(Int) { var High = 1; }';
		expectCompileError(growth + ' function main():Int { var names:Array<String> = []; names.resize(0); return 0; }',
			noDefault("String"), true);
		expectCompileError(growth + ' function main():Int { var boxes:Array<Box> = []; boxes.resize(2); return 0; }',
			noDefault("Box"), true);
		expectCompileError(growth
			+ ' function main():Int { var points:Array<Point> = []; points.resize(2); return 0; }',
			noDefault("Point"), true);
		expectCompileError(growth + ' function main():Int { var shades = [Light]; shades.resize(2); return 0; }',
			noDefault("Shade"), true);
		expectCompileError(growth
			+ ' function main():Int { var levels:Array<Level> = []; levels.resize(2); return 0; }',
			noDefault("Level"), true);
		expectCompileError(growth
			+ ' function grow<T>(values:Array<T>):Void values.resize(2); function main():Int { grow([1]); return 0; }',
			noDefault("T"), true);
		expectCompileError(growth
			+ ' function main():Int { var names:Array<String> = []; names.resize(2, 5); return 0; }',
			'Type mismatch for argument 2 to "Array.resize": expected String, got Int', true);
		// A class's and an enum's type parameters are themselves in their methods and initializers, as a generic function's are
		// (ADR 0032): misusing one is an error in the generic body, whatever the instances. A `cast` from `Dynamic` stays allowed.
		var box = 'class Box<T> { var value:T; public function new(value:T) this.value = value; ';
		expectCompileError(box + 'public function text():String return value; } function main():Int return 0;',
			'Type mismatch for return: expected String, got T', true);
		expectCompileError('class Box<T> { public function new() {} public function grow(values:Array<T>):Void values.resize(2); } '
			+ 'function main():Int return 0;', noDefault("T"), true);
		expectCompileError(box
			+ 'public function twice():Int return double(value); } function double(x:Int):Int return x * 2; '
			+ 'function main():Int return 0;',
			'Type mismatch for argument 1 to "Main.double": expected Int, got T', true);
		expectCompileError('class Box<T> { public var value:T = 0; public function new() {} } function main():Int return 0;',
			'Type mismatch for field "Box.value": expected T, got Int', true);
		expectCompileError('enum Opt<T> { Some(v:T); None; public function text():String return switch this { '
			+ 'case Some(v): v; case None: ""; }; } function main():Int return 0;',
			'Type mismatch for switch branch: expected String, got T', true);
		Frontend.compile('class Box<T> { var kept:Dynamic; public function new(value:T) kept = value; '
			+ 'public function get():T return cast kept; } function main():Int return new Box(42).get();');
		// `new Array<T>(length)` makes `length` elements, so it follows the same rule unless the length is the literal 0.
		var newArrayError =
			'new Array<String>(length) would make elements no code wrote: start from [] and push, or use '
			+ 'Array<Null<T>> for slots filled later';
		expectCompileError('function main():Int { var names = new Array<String>(3); return names.length; }',
			newArrayError,
			true);
		Frontend.compile('function main():Int { var names = new Array<String>(0); var counts = new Array<Int>(3); '
			+ 'var slots = new Array<Null<String>>(3); return names.length + counts.length + slots.length; }');
		// `@:overload` gives a built-in method another parameter list; a call takes the form its argument count fits.
		expectCompileError('function main():Int { var values = [1]; values.resize(1, 2, 3); return 0; }',
			'Array.resize expects 1 or 2 arguments, got 3', true);
		expectCompileError('@:overload(function(x:Int) {}) function shown():Void {} function main():Int { shown(); return 0; }',
			'@:overload is only for a built-in method the compiler implements', true);
		// A Result is must-use: dropping one is E1033 unless `_ = value;` drops it on purpose, which is a statement only.
		var mustUse =
			'enum SaveError { Full; } function save():Result<Int, SaveError> return Ok(1); function each(f:Int->Void):Void f(1);';
		var dropped = 'A value of type Result<Int, SaveError> must be used: handle it, or drop it with "_ = value;"';
		expectCompileError(mustUse + ' function main():Int { save(); return 0; }', dropped, true);
		expectCompileError(mustUse + ' function main():Int { each(n -> save()); return 0; }', dropped, true);
		expectCompileError(mustUse + ' function main():Int { each(n -> { save(); }); return 0; }', dropped, true);
		expectCompileError(mustUse + ' function main():Int { var x = (_ = save()); return 0; }',
			'"_ = value" drops a value, so it is a statement, not a value', true);
		// `try value` takes a Result and returns its Err from a function that returns the same error type.
		var propagating = mustUse + ' enum LoadError { Missing; }';
		expectCompileError(propagating + ' function main():Int { var x = try 5; return 0; }',
			'"try" without "catch" takes a Result, got Int', true);
		expectCompileError(propagating
			+ ' function load():Result<Int, LoadError> return Ok(try save()); function main():Int return 0;',
			'"try" passes on an error of type SaveError, but the function returns errors of type LoadError; convert it with mapErr',
			true);
		expectCompileError(propagating + ' function main():Int return try save();',
			'"try" without "catch" returns its error from the function, which must return a Result, not Int', true);
		expectCompileError(propagating + ' function main():Int { each(n -> try save()); return 0; }',
			'"try" without "catch" returns its error from the function, which must return a Result, not Void', true);
		// A call names its callee's own type arguments, all of them (docs/design/CALL_TYPE_ARGUMENTS.md).
		var generic = 'function make<T>():Array<T> return []; function plain(x:Int):Int return x;';
		expectCompileError(generic + ' function main():Int return make<String, Int>().length;',
			'"make" takes 1 type argument (T), got 2');
		expectCompileError(generic + ' function main():Int return plain<Int>(1);',
			'"plain" takes no type arguments of its own');
		// A built-in type's own method comes before a static extension of its name; a call written for the extension says how
		// to reach it.
		try {
			var ported = new Compiler("stdlib");
			ported.update("Folds.hx",
				'class Folds { public static function fold(values:Array<Int>, f:(Int, Int)->Int, first:Int):Int return first; }');
			ported.update("Main.hx",
				'using Folds; function main():Int return [1, 2].fold((x, total) -> x + total, 0);');
			ported.compile("Main");
			throw "compiler took Folds.fold over the array's own fold";
		} catch (error:CompileError) {
			if (error.diagnostic.notes.indexOf("Array's own fold comes before the static extension Folds.fold; "
				+ "to call the extension, write Folds.fold(value, ...)") < 0)
				throw 'the error of a call written for Folds.fold does not name it: ${error.diagnostic.format()}';
		}
		// Haxe reads `f(a < b, c > (d))` as two comparisons; read as type arguments it fails, saying how to keep them.
		try {
			Frontend.compile(generic
				+ ' function main():Int { var a = 1, b = 2, c = 3, d = 4; var both = [a < b, c > (d)]; return 0; }');
			throw "compiler accepted comparisons read as type arguments";
		} catch (error:CompileError) {
			if (error.diagnostic.message != 'Unknown type "b"'
				|| error.diagnostic.notes.indexOf('if "<" and ">" compare here, put each comparison in parentheses')
				< 0)
				throw error;
		}
		// A generic enum's case used as a function takes its type arguments from the expected function type.
		expectCompileError('enum R<T> { G(v:T); } function main():Int { var f = R.G; return 0; }',
			'Cannot infer the type arguments of "R.G" used as a function; give it an expected function type or call it');
		// A capture still matches its pattern, so it neither ends the switch nor binds outside it.
		expectCompileError('enum E { A(value:Int); B; } function main():Int { var e = A(1); return switch e { case all = A(_): 1; }; }',
			'Enum switch is missing cases: B');
		expectCompileError('function main():Int { var x = 1; return switch x { case a = b = 1: 1; default: 0; }; }',
			'A case value can be captured by only one name');
		// As in Haxe, the pattern of `.match` binds no names.
		expectCompileError('enum E { A(value:Int); } function main():Int { var e = A(1); return e.match(A(x = 1)) ? x : 0; }',
			'Pattern variables are not allowed in .match patterns');
		expectCompileError('function main():Int { return switch 1 { case 1: 42; default: "wrong"; }; }',
			'Type mismatch for switch branch: expected Int, got String');
		expectCompileError('function main():Int { return switch 1 { case 1: 40; case 1: 2; default: 0; }; }',
			'Duplicate switch case');
		Frontend.compile('function main():Int { var value = switch 2 { case 1, 2: 42; default: 0; }; switch (value) { case 41, 42: return value; default: return 0; } }');
		Frontend.compile('function number(value:Int):Float return switch value { case 0: 0; default: 1.5; }; function main():Int return Math.trunc(number(0));');
		Frontend.compile('function main():Int { switch 42 { case 42: return 42; default: return 0; } }');
		expectCompileError('function text():String { return "hello"; } function main():Int { var value:Float = 1.25; var wrong:String = value; return 0; }',
			'Type mismatch for local "wrong": expected String, got Float');
		expectCompileError('function main():Int { missing = 1; return 0; }', 'Unknown variable "missing"');
		expectCompileError('function main():Int { var value:Int; return value; }',
			'Local "value" may be used before assignment');
		// A literal-true condition always runs its body (as a bare block, which parses to `if (true)`, must), a literal-false one never does.
		Frontend.compile('function main():Int { var value:Int; if (true) value = 42; return value; }');
		expectCompileError('function main():Int { var value:Int; if (false) value = 42; return value; }',
			'Local "value" may be used before assignment');
		expectCompileError('function main():Int { var value:Int; value++; return value; }',
			'Local "value" may be used before assignment');
		Frontend.compile('class Box { public var value:Int; public function new() { this.value = 1; } } function main():Int { var box = new Box(); var old = box.value++; return old + box.value; }');
		Frontend.compile('class Callbacks { public final callback:Int->Int; public function new(@:escaping callback:Int->Int) this.callback = callback; } function invoke(value:Null<Callbacks>):Int { if (value != null) return value.callback(41); return 0; } function main():Int return invoke(new Callbacks(value -> value + 1));');
		Frontend.compile('class Owner { public function value():Int return 42; public function callback():Void->Int { return function() { return value(); }; } public function empty():Void->Void { return function() {}; } } function main():Int return 0;');
		expectCompileError('class Values { public final value:Int; public function new(value:Int) this.value = value; } function main():Int return new Values(1).value();',
			'Cannot call non-function field "value"');
		expectCompileError('function main():Int { var text = "x"; return text++; }',
			'Postfix increment requires a numeric target');
		Frontend.compile('function main():Int { var value; var nothing = null; return nothing == null ? 0 : 1; }');
		expectCompileError('function main():Int { var value; value = 1; value = "text"; return 0; }',
			'Type mismatch for local "value": expected Int, got String');
		expectUncheckedError('class S { public static var cur:Null<P>; } class P { public var v = 1; public function new() {} } function f():Int { if (S.cur != null) { S.cur = null; return S.cur.v; } return 0; } function main():Int return f();',
			'Field "v" requires an object');
		expectUncheckedError('class S { public static var cur:Null<P>; public static function clear():Void { cur = null; } } class P { public var v = 1; public function new() {} } function f():Int { if (S.cur != null) { S.clear(); return S.cur.v; } return 0; } function main():Int return f();',
			'Field "v" requires an object');
		expectCompileError('function main():Int { var x:Int; var read = () -> x; x = 1; return read(); }',
			'Local "x" may be used before assignment');
		expectCompileError('function main():Int { var scores = new Map(); return 0; }',
			'Cannot infer the key type of this empty map: nothing after it fixes it; give it a type');
		expectCompileError('class Invalid { static final value; } function main():Int { return 0; }',
			'Field "value" requires a type or initializer');
		Frontend.compile('class Constants { public static final integer = 4 * 10 + 2; static final fraction = 4 / 2; static final bits = (1 << 5) | 10; } function main():Int return Constants.integer;');
		Frontend.compile('class Constants { public static final names = ["a", "b"]; } function main():Int return Constants.names.length;');
		Frontend.compile('class InferredCallValue { public static function make():Int return 0; } class InferredCallField { public static final count = InferredCallValue.make(); } function main():Int return InferredCallField.count;');
		// A static is not inherited, as in Haxe: it is reached through the class that declares it.
		Frontend.compile('class InferredCallBase { public static function inherited():Int return 1; } class InferredCallDerived extends InferredCallBase {} class InferredCallInheritedField { public static final count = InferredCallBase.inherited(); } function main():Int return InferredCallInheritedField.count;');
		expectCompileError('class InferredCallBase { public static function inherited():Int return 1; } class InferredCallDerived extends InferredCallBase {} class InferredCallInheritedField { public static final count = InferredCallDerived.inherited(); } function main():Int return InferredCallInheritedField.count;',
			'Class<InferredCallDerived> has no field inherited');
		// A call of a method the receiver's type does not have reports the missing field as Haxe does, for every kind of receiver.
		for (missing in [
			{source: 'function main():Int { var n = 1; n.huh(); return 0; }', message: 'Int has no field huh'},
			{source: 'function main():Int { "x".nada(); return 0; }', message: 'String has no field nada'},
			{source: 'function main():Int { [1].nix(); return 0; }', message: 'Array<Int> has no field nix'},
			{
				source: 'function main():Int { var m = new Map<Int, String>(); m.nil(); return 0; }',
				message: 'haxe.ds.Map<Int, String> has no field nil'
			},
			{
				source: 'function main():Int { var o = {x: 1}; o.no(); return 0; }',
				message: '{ x : Int } has no field no'
			},
			{
				source: 'enum Color { Red; } function main():Int { Color.no(); return 0; }',
				message: 'Enum<Color> has no field no'
			},
			{
				source: 'enum Color { Red; } function main():Int { Red.no(); return 0; }',
				message: 'Color has no field no'
			}
		])
			expectCompileError(missing.source, missing.message);
		expectCompileError('class StaticBase { public static var count = 1; } class StaticDerived extends StaticBase { public static function read():Int return count; } function main():Int return StaticDerived.read();',
			'Unknown variable "count"');
		expectCompileError('class StaticBase { public static var count = 1; } class StaticDerived extends StaticBase {} function main():Int return StaticDerived.count;',
			'Unknown static field "StaticDerived.count"');
		Frontend.compile('enum Value { Number(value:Int); Empty; } function main():Int { var bits = 1; bits |= 2; bits &= 3; bits ^= 1; bits *= 4; bits %= 5; var fraction = 8.0; fraction /= 2; var recovered = try 1 catch (_:Dynamic) 2; var input:Value = Number(2); var selected = switch input { case Number(1) | Number(2): 3; case _: 0; }; var flat = [for (left in [1, 2]) for (right in [3, 4]) left + right]; return bits + recovered + selected + flat.length + (flat.contains(6) ? 1 : 0); }');
		Frontend.compile("class Defaults { public static final integer = -1; static final fraction = -0.5; static final prefix = '$' + 'abstract-' + 'result'; } function main():Int { return Defaults.integer; }");
		Frontend.compile('class Base { public static inline final WIDTH = 220; } class Derived { public static inline final WIDTH = Base.WIDTH; } function main():Int return Derived.WIDTH;');
		var inlineTyped = typeSource(new SourceFile("inline-constant.hx",
			'class Constants { public static inline final BASE:Int = 16; public static inline final TOTAL:Int = BASE + 4; } function main():Int return Constants.TOTAL;')),
			storedInlineValue = false;
		for (classDecl in [sourceClass(inlineTyped, "Constants")])
			for (field in classDecl.fields)
				if (field.name == "TOTAL" && field.inlineValue != null)
					switch field.inlineValue.expression {
						case compiler.types.TypedAst.TypedExpressionKind.TIntLiteral(20):
							storedInlineValue = true;
						default:
					}
		if (!storedInlineValue)
			throw "Typed inline fields did not retain their evaluated constant value";
		var textTyped = typeSource(new SourceFile("inline-text-constant.hx",
			'class Constants { public static inline final COUNT = 64; public static inline final LABEL = "n=" + (COUNT - 1) + true; } function main():Int return Constants.LABEL.byteLength();')),
			foldedText = false;
		for (field in sourceClass(textTyped, "Constants").fields)
			if (field.name == "LABEL" && field.inlineValue != null)
				switch field.inlineValue.expression {
					case compiler.types.TypedAst.TypedExpressionKind.TStringLiteral("n=63true"):
						foldedText = true;
					default:
				}
		if (!foldedText)
			throw "An Int or Bool constant concatenated to a String did not fold to constant text";
		var ieeeTyped = typeSource(new SourceFile("inline-ieee-constant.hx",
			'class Constants { public static inline final UP:Float = 1.0 / 0.0; public static inline final DOWN:Float = -1 / 0; public static inline final MISSING:Float = 0.0 / 0.0; } function main():Int return 0;')),
			foldedIeee = 0;
		for (classDecl in [sourceClass(ieeeTyped, "Constants")])
			for (field in classDecl.fields)
				if (field.inlineValue != null)
					switch field.inlineValue.expression {
						case compiler.types.TypedAst.TypedExpressionKind.TFloatLiteral(value):
							if ((field.name == "UP" && value > 0.0 && !Math.isFinite(value))
								|| (field.name == "DOWN" && value < 0.0 && !Math.isFinite(value))
								|| (field.name == "MISSING" && Math.isNaN(value)))
								foldedIeee++;
						default:
					}
		if (foldedIeee != 3)
			throw "Inline float division by zero did not fold to its IEEE value";
		expectCompileError('class Invalid { public static inline final VALUE:Int = read(); } function read():Int return 16; function main():Int return 0;',
			'Inline field "Invalid.VALUE" requires a compile-time constant initializer');
		expectCompileError('class Invalid { public static inline final VALUE:Int = 16; public static function mutate():Void VALUE = 20; } function main():Int return 0;',
			'Cannot assign to inline field "Invalid.VALUE"');
		expectCompileError('class Invalid { public static inline final VALUE:Int = Invalid.VALUE; } function main():Int return 0;',
			'Cyclic inline constant reference through "Invalid.VALUE"');
		expectCompileError('class First { static final value = Second.value; } class Second { static final value = First.value; } function main():Int return 0;',
			'Field "First.value" needs a type annotation: its type depends on "Second.value", which depends on it; annotate one of them');
		expectCompileError('class Constants { public static final TEXT = "text"; public static final NUMBER = 1; } class Invalid { static final values = [Constants.TEXT, Constants.NUMBER]; } function main():Int return 0;',
			'Array elements have incompatible types; use Array<Dynamic> for a mixed-type array');
		expectCompileError('class First { public static final values = [Second.values]; } class Second { public static final values = [First.values]; } function main():Int return 0;',
			'Field "First.values" needs a type annotation: its type depends on "Second.values", which depends on it; annotate one of them');

		// An unannotated field's type is its typed initializer's, as in Haxe.
		Frontend.compile('class Valid { public static final value = "count: " + 1; public static final rest = Other.F % 2; } '
			+ 'class Other { public static final F = 3.5; } '
			+ 'function main():Int { var text:String = Valid.value; var rest:Float = Valid.rest; return 0; }');
		// `@:hlNative` binds a function with a body to the native, as Haxe does on HashLink; a class's instance method is not bound
		// (Haxe leaves it null there).
		expectCompileError('class Lock { public function new() {} @:hlNative("std", "mutex_acquire") public function acquire():Void {} } function main():Int return 0;',
			'Extern instance method "Lock.acquire" is not supported yet');
		// A C native binding on a function with a body would silently run the body instead.
		expectCompileError('class Lock { @:cNative("c", "acquire", "v()") public static function acquire():Void {} } function main():Int return 0;',
			'@:cNative binds only an extern function; "Lock.acquire" has a body, which would run instead');
		expectCompileError('@:cNative("c", "pick", "p(p)") extern function pick<T>(value:T):T; function main():Int return 0;',
			'Extern function "Main.pick" has type parameters, which a @:cNative function cannot: its ABI signature gives each argument its C type');
		// Operator initializers may name static fields: qualified, bare in the owning class, or across classes.
		Frontend.compile('class Units { public static final RADIAN = Other.F / 180; public static final TURN = RADIAN * 360; '
			+ 'public static final COUNT = Other.N + 1; public static final BACK = -Other.N; public static final HALF = Other.N / 2; '
			+ 'public static final MASK = Other.N | 1; public static final NAME = "a" + Other.S; } '
			+ 'class Other { public static final N:Int = 4; public static final F = 3.5; public static final S = "b"; } '
			+ 'function main():Int { var radian:Float = Units.TURN; var count:Int = Units.COUNT + Units.BACK + Units.MASK; '
			+ 'var half:Float = Units.HALF; var name:String = Units.NAME; return count; }');
		expectCompileError('class Units { public static final HALF = Other.N / 2; } class Other { public static final N:Int = 4; } '
			+ 'function main():Int { var half:Int = Units.HALF; return half; }',
			'Type mismatch for local "half": expected Int, got Float');
		expectCompileError('class Invalid { static final value = Other.S * 2; } class Other { public static final S = "b"; } function main():Int { return 0; }',
			'Arithmetic requires matching numeric operands');
		// A Float32 widens to a Float implicitly; narrowing a Float or an Int into one is explicit (ADR 0024).
		expectCompileError('function main():Int { var wide = 0.5; var single:Float32 = wide; return 0; }',
			'Type mismatch for local "single": expected Float32, got Float');
		expectCompileError('function main():Int { var count = 3; var single:Float32 = count; return 0; }',
			'Type mismatch for local "single": expected Float32, got Int');
		expectCompileError('function main():Int { var single:Float32 = 0.5; var big:Int64 = 1; var sum = big + single; return 0; }',
			'Int64 and Float arithmetic requires an explicit conversion');
		expectCompileError('function main():Int { var single:Float32 = 0.5; var wide = 2.0; var narrowed:Float32 = single * wide; return 0; }',
			'Type mismatch for local "narrowed": expected Float32, got Float');
		// A narrow integer literal must fit its type, and narrowing an Int into one is explicit (ADR 0024).
		expectCompileError('function main():Int { var byte:UInt8 = 300; return 0; }',
			'Integer literal 300 is outside the range of UInt8 (0 to 255)');
		expectCompileError('function main():Int { var small:Int8 = -129; return 0; }',
			'Integer literal -129 is outside the range of Int8 (-128 to 127)');
		expectCompileError('function main():Int { var count = 3; var byte:UInt8 = count; return 0; }',
			'Type mismatch for local "byte": expected UInt8, got Int');
		expectCompileError('function main():Int { var byte:UInt8 = 1; var count = 3; var sum:UInt8 = byte + count; return 0; }',
			'Type mismatch for local "sum": expected UInt8, got Int');
		// An unsigned integer holds no negative literal, and no integer type holds both an Int64 and a UInt64 (ADR 0024).
		expectCompileError('function main():Int { var count:UInt32 = -1; return 0; }',
			'Integer literal -1 is outside the range of UInt32 (0 to 4294967295)');
		expectCompileError('function main():Int { var count:UInt32 = 1; var narrowed:Int = count; return 0; }',
			'Type mismatch for local "narrowed": expected Int, got UInt32');
		expectCompileError('function main():Int { var big:UInt64 = 1; var signed:Int64 = 1; var sum = big + signed; return 0; }',
			'UInt64 and Int64 have no integer type that holds both: convert one explicitly');
		expectCompileError('function main():Int { var big:UInt64 = 1; var half = big * 0.5; return 0; }',
			'UInt64 and Float arithmetic requires an explicit conversion');
		expectCompileError('class Invalid { static final value:Int = "wrong"; } function main():Int { return 0; }',
			'Type mismatch for static field "Invalid.value": expected Int, got String');
		expectCompileError('function main():Int { var value:Int = 1; value = "wrong"; return value; }',
			'Type mismatch for local "value": expected Int, got String');
		expectCompileError('function main():Int { throw; }', 'Expected expression');
		expectCompileError('function noop():Void { return; } function main():Int { throw noop(); }',
			'Cannot throw a Void value');
		expectCompileError('function noop():Void {} function main():Int { var result = noop(); return 0; }',
			'Local "result" cannot hold a Void value');
		expectCompileError('function noop():Void {} function main():Int { var result:Void = noop(); return 0; }',
			'Local "result" cannot be of type Void');
		Frontend.compile('@:nullSafety(Off) function main():Int { try { throw null; } catch (error:Dynamic) { return error == null ? 42 : 0; } }');
		expectCompileError('function main():Int { try { return 42; } catch (error:Array<Int>) { return 0; } }',
			'Unsupported catch binding type');
		expectCompileError('function main():Int { try { return 42; } catch (error:Dynamic) { return 0; } catch (text:String) { return 1; } }',
			'Dynamic catch must be the final catch clause');
		Frontend.compile('class Box { public function values():Array<Int> { return new Array<Int>(0); } public function add():Void { this.values().push(1); } } function main():Int { return 0; }');
		expectCompileError('function main():Int { return 1; var unreachable = 2; }', 'Unreachable statement');
		expectCompileError('enum Color { Red; Blue; } function main():Int { var color:Color = Color.Red; switch (color) { case Color.Red: return 1; case Color.Red: return 2; case Color.Blue: return 3; } }',
			"Duplicate switch case");
		expectCompileError('enum Color { Red; Blue; } function main():Int { var color:Color = Color.Red; switch (color) { case Color.Red: return 1; } return 0; }',
			"Enum switch is missing cases: Blue");
		expectCompileError('enum Color { Red; Blue; } function choose(color:Color):Int { switch (color) { case Color.Red: return 1; default: } } function main():Int { return choose(Color.Red); }',
			'Function Main.choose does not return on every path');
		var ssa =
			Frontend.compile('function main():Int { var value = 0; while (value < 2) { value = value + 1; } return value; }'),
			hasPhi = false;
		for (fn in ssa.functions)
			if (IrRows.has(fn, IrOpcode.Phi))
				hasPhi = true;
		if (!hasPhi)
			throw "Mutable loop did not construct an SSA phi";
		var conditional = Frontend.compile('function main():Int { var value = true ? 40 : 2; return value; }'),
			conditionalHasPhi = false;
		for (fn in conditional.functions)
			if (IrRows.has(fn, IrOpcode.Phi))
				conditionalHasPhi = true;
		if (!conditionalHasPhi)
			throw "Conditional expression did not merge branch values through SSA";
		Frontend.compile('function main():Int { var sideEffect = 0; var value = if (true) { sideEffect++; 40; } else { 2; }; return value + sideEffect; }');
		Frontend.compile('function main():Int { return switch 1 { case 1: 42; default: throw "unexpected"; }; }');
		Frontend.compile('function main():Int { return if (true) 42 else throw "unexpected"; }');
		Frontend.compile('function main():Int { var value = switch 1 { case 1: 42; default: 0; } return value; }');
		Frontend.compile('function main():Int { var values:Array<Int> = [42]; do values.push(0) while (false); return values[0]; }');
		Frontend.compile('function main():Int { return if (true) 42; else { 0; }; }');
		Frontend.compile('function main():Int { return if (true) { var value = 42; value; } else 0; }');
		new Parser(new Lexer(new SourceFile("contextual-expression-name.hx",
			'function main():Int { return String.fromCharCode(42).byteLength(); }')).tokenize()).parseProgram();
		var inferredSignatures = new Parser(new Lexer(new SourceFile("inferred-signatures.hx",
			'class Value { public function new(value) {} public function read() { return 42; } }')).tokenize())
			.parseProgram();
		if (inferredSignatures.classes[0].methods[0].arguments[0].type != compiler.syntax.Ast.AstType.InferredType
			|| inferredSignatures.classes[0].methods[1].result != compiler.syntax.Ast.AstType.InferredType)
			throw "Missing function annotations were not preserved for semantic inference";
		var mutableSource =
			'function main():Int { var outer = 0; while (outer < 2) { var inner = 0; while (inner < 2) { inner = inner + 1; } outer = outer + inner; } return outer; }';
		var typed = typeSource(new SourceFile("ssa.hx", mutableSource)),
			built = IrGenerator.forProgram(typed).generateFunction(sourceFunction(typed, "main")),
			phis = IrRows.count(built, IrOpcode.Phi);
		if (phis != 2)
			throw 'Pruned SSA expected two live loop phis, got $phis';
		println("PASS: locals lower directly to pruned SSA with one phi per live loop variable");

		var nullableEnum =
			Frontend.compile('enum DropZone { Center; Left; } class Target { public function new() {} public function zoneAt():Null<DropZone> return Center; } function main():Int { var zone = new Target().zoneAt(); return zone != null ? 42 : 1; }'),
			nullableEnumHl = HlLower.lower(nullableEnum),
			nullableEnumHasJump = false;
		for (fn in nullableEnumHl.functions)
			for (opcode in fn.opcodes)
				switch opcode {
					case JumpNull(_, _):
						nullableEnumHasJump = true;
					default:
				}
		if (!nullableEnumHasJump)
			throw "Nullable enum null checks must lower through HashLink's dedicated null branch";
		HlWriter.encode(nullableEnumHl);
		println("PASS: nullable enum null checks use dedicated HashLink null branches");

		// A local stored in the entry and read at the end of a long chain: the read looks through every block.
		var deepBlockCount = 2048, deepBuilder = new IrBuilder(new IrBuilderScratch());
		var deepValue = new TypedLocal("value");
		deepBuilder.store(deepValue, deepBuilder.constInt(42));
		for (_ in 1...deepBlockCount) {
			var next = deepBuilder.createBlock();
			deepBuilder.jump(next);
			deepBuilder.select(next);
		}
		deepBuilder.returnValue(deepBuilder.load(deepValue, I32));
		var deepSsa = deepBuilder.finish("deep-chain", I32, Ordinary);
		var deepGraph = new IrBodyGraph().reset(deepSsa.encodedBody());
		if (deepSsa.encodedBody().blockCount() != deepBlockCount || deepGraph.order.length != deepBlockCount)
			throw "Deep CFG traversal lost blocks";
		var deepProgram = new IrProgram("deep-chain");
		deepProgram.functions = [deepSsa];
		var deepHl = HlLower.lower(deepProgram);
		if (deepHl.functions.length != 1)
			throw "Deep CFG did not lower to HashLink";
		println("PASS: deep CFG traversals remain stack-safe");

		// An edge into a block that a read already looked through would change what the read saw.
		expectBuilderError(builder -> {
			var join = builder.createBlock();
			var x = new TypedLocal("x");
			builder.store(x, builder.constInt(1));
			builder.jump(join);
			builder.select(join);
			builder.load(x, I32);
			var late = builder.createBlock();
			builder.branch(builder.constBool(true), late, late);
			builder.select(late);
			builder.jump(join);
		}, "Edge from SSA block 2 into block 1, which was sealed and read through");
		expectBuilderError(builder -> {
			var join = builder.createBlock(), other = builder.createBlock();
			var x = new TypedLocal("x"), y = new TypedLocal("y");
			builder.store(x, builder.constInt(1));
			builder.branch(builder.constBool(true), join, other);
			builder.select(other);
			builder.jump(join);
			builder.select(join);
			builder.returnValue(builder.load(y, I32));
		}, 'Local "y" used before definition');
		// A loop header made open gets its back edge after the body read the variable, and the phi closes the loop.
		var loopBuilder = new IrBuilder(new IrBuilderScratch());
		var counter = new TypedLocal("i");
		loopBuilder.store(counter, loopBuilder.constInt(0));
		var header = loopBuilder.createOpenBlock(), body = loopBuilder.createBlock(), done = loopBuilder.createBlock();
		loopBuilder.jump(header);
		loopBuilder.select(header);
		loopBuilder.branch(loopBuilder.less(loopBuilder.load(counter, I32), loopBuilder.constInt(10)), body, done);
		loopBuilder.select(body);
		loopBuilder.store(counter, loopBuilder.add(loopBuilder.load(counter, I32), loopBuilder.constInt(1)));
		loopBuilder.jump(header);
		loopBuilder.select(done);
		loopBuilder.returnValue(loopBuilder.load(counter, I32));
		var loopFunction = loopBuilder.finish("loop", I32, Ordinary), loopPhis = 0;
		for (row in IrRows.of(loopFunction, IrOpcode.Phi)) {
			if (loopFunction.body.operandCount(row) != 2)
				throw "A loop phi must have one input per predecessor";
			loopPhis++;
		}
		if (loopPhis != 1)
			throw 'An open loop header expected one phi, got $loopPhis';
		println("PASS: the builder with locals rejects late edges and undefined locals, and closes loops");
		expectStringError(() -> new IrBuilder().load(new TypedLocal("x"), I32),
			"This IR builder was made without locals");
		println("PASS: a builder made without locals rejects reads of locals");
		var mismatched = new IrBuilder(),
			mismatchedIterator = mismatched.argument("iterator", Iterator(I32)),
			wrongIteratorElement = mismatched.freshValue("wrongElement", Bytes);
		mismatched.rowsIn(mismatched.currentBlock())
			.unary(compiler.ir.IrOpcode.IteratorNext, wrongIteratorElement, mismatchedIterator,
			compiler.ir.IrPosition.generated("test"));
		mismatched.returnValue(wrongIteratorElement);
		var mismatchedIteratorProgram = new IrProgram("main");
		mismatchedIteratorProgram.functions.push(mismatched.finish("main", Bytes, Ordinary));
		expectIrError(mismatchedIteratorProgram, "IR verification failed for main: IR value 1 has the wrong type");
		println("PASS: IR verifier rejects iterator element type mismatches");
		var persistedType = Function([
			I32,
			Array(Obj(SymbolTable.intern("demo.Box"))),
			Function([Bytes, ManagedBytes], Bool),
			Iterator(I32)
		], Virtual(SymbolTable.intern("demo.Plugin"))),
			persistedTypeBytes = IrTypeCodec.encode(persistedType);
		if (ValueText.of(IrTypeCodec.decode(persistedTypeBytes)) != ValueText.of(persistedType)
			|| persistedTypeBytes.compare(IrTypeCodec.encode(persistedType)) != 0)
			throw "IR type state did not round trip deterministically";
		if (IrTypeCodec.decode(IrTypeCodec.encode(I64)) != I64)
			throw "64-bit IR type state did not round trip";
		if (IrTypeCodec.decode(IrTypeCodec.encode(ManagedBytes)) != ManagedBytes)
			throw "managed byte IR type state did not round trip";
		if (ValueText.of(IrTypeCodec.decode(IrTypeCodec.encode(Iterator(Array(I32)))))
			!= ValueText.of(Iterator(Array(I32))))
			throw "generic iterator IR type state did not round trip";
		var legacyTypeState = new std.bytes.BytesWriter();
		legacyTypeState.writeString("IRT");
		legacyTypeState.writeUInt8(1);
		legacyTypeState.writeUInt8(1);
		if (IrTypeCodec.decode(legacyTypeState.toBytes()) != I32)
			throw "legacy IR type state did not remain readable";
		var trailingType = HaxeBytes.alloc(persistedTypeBytes.length + 1);
		trailingType.blit(0, persistedTypeBytes, 0, persistedTypeBytes.length);
		expectStringError(() -> IrTypeCodec.decode(trailingType), "Trailing IR type state data");
		var unknownType = persistedTypeBytes.sub(0, persistedTypeBytes.length);
		unknownType.set(4, 255);
		expectStringError(() -> IrTypeCodec.decode(unknownType), "Unknown IR type tag");
		println("PASS: IR types persist deterministically and reject malformed state");
		var instructionProgram =
			Frontend.compile("function add(a:Int, b:Int):Int { var sum = a + b; return sum; } function widen(value:Int):Int64 return value; function iterate(values:Array<Int>):Int { var sum = 0; for (value in values.iterator()) sum += value; return sum; } function main():Int { return add(20, 22); }");
		var decodedFunctions = [];
		for (fn in instructionProgram.functions) {
			var encodedFunction = IrBodyCodec.encode(fn),
				decodedFunction = IrBodyCodec.decode(encodedFunction);
			if (decodedFunction.name != fn.name
				|| decodedFunction.body.blockCount() != fn.body.blockCount()
				|| encodedFunction.compare(IrBodyCodec.encode(decodedFunction)) != 0)
				throw "IR function state did not round trip deterministically";
			decodedFunctions.push(decodedFunction);
		}
		compiler.ir.IrVerifier.verifyIn(instructionProgram, decodedFunctions);
		// Malformed bytes are rejected, never read as some other body.
		var sampleBytes = IrBodyCodec.encode(instructionProgram.functions[0]);
		expectStringError(() -> IrBodyCodec.decode(sampleBytes.sub(0, sampleBytes.length - 1)), "Truncated IR body");
		var trailingBody = std.bytes.Bytes.alloc(sampleBytes.length + 1);
		trailingBody.blit(0, sampleBytes, 0, sampleBytes.length);
		expectStringError(() -> IrBodyCodec.decode(trailingBody), "Trailing IR body data");
		var futureBody = sampleBytes.sub(0, sampleBytes.length);
		futureBody.set(4, 255);
		expectStringError(() -> IrBodyCodec.decode(futureBody), "Unsupported IR body version");
		var fingerprintBody = sampleBytes.sub(0, sampleBytes.length);
		fingerprintBody.set(8, 1);
		expectStringError(() -> IrBodyCodec.decode(fingerprintBody), "An IR body fingerprint cannot be decoded");
		// A try whose every path returns or throws leaves its continuation block unreachable and open. It must encode, or the
		// live compiler's comparison fails and the function counts as changed on every edit.
		var guardedProgram =
			Frontend.compile("function read(value:Int):Int { try { return value; } catch (error:Dynamic) { throw error; } } function main():Int { return read(42); }"),
			openBlocks = 0;
		for (fn in guardedProgram.functions) {
			var open = [
				for (block in 0...fn.body.blockCount()) if (fn.body.terminatorRow(block) < 0) fn.body.blockId(block)
			];
			if (open.length == 0)
				continue;
			openBlocks += open.length;
			var encodedFunction = IrBodyCodec.encode(fn),
				decodedFunction = IrBodyCodec.decode(encodedFunction);
			var decodedBody = decodedFunction.body;
			if ([
				for (block in 0...decodedBody.blockCount()) if (decodedBody.terminatorRow(block) < 0)
					decodedBody.blockId(block)
			].join(",")
				!= open.join(",")
				|| encodedFunction.compare(IrBodyCodec.encode(decodedFunction)) != 0)
				throw "IR function state with an open block did not round trip";
		}
		if (openBlocks == 0)
			throw "A try that always exits no longer leaves an open block; this test needs another source of one";
		println("PASS: IR function state round trips unreachable open blocks");
		var provenanceProgram = Frontend.compileFile(new SourceFile("debug-lines.hx",
			"function main():Int {\n  var value = 41;\n  return value + 1;\n}")),
			provenanceLines:Map<Int, Bool> = [];
		for (fn in provenanceProgram.functions)
			if (fn.name == "Main.main")
				for (row in fn.body.rows()) {
					var location = fn.body.provenance(row).location;
					if (location == null)
						continue;
					if (fn.body.opcode(row).isTerminator())
						provenanceLines.set(location.line, true);
					else if (compiler.core.SourceAnchor.at(location.anchor).path == "debug-lines.hx")
						provenanceLines.set(location.line + 1, true);
				}
		if (!provenanceLines.exists(2) || !provenanceLines.exists(3))
			throw "SSA IR did not retain expression and statement source lines";
		var debugCode = HlLower.lower(provenanceProgram),
			debugBytes = HlWriter.encode(debugCode);
		if (debugBytes.get(4) != 1)
			throw "HLB writer did not enable function debug metadata";
		for (fn in debugCode.functions)
			if (fn.debugLocations.length != fn.opcodes.length)
				throw "HashLink opcode debug locations are not total";
		println("PASS: source provenance survives SSA and covers every lowered HashLink opcode");
		var functionCache = new HlFunctionCache();
		functionCache.update(instructionProgram.functions);
		var functionCacheBytes = HlFunctionCacheStateCodec.encode(functionCache.exportState()),
			restoredFunctionCache = HlFunctionCacheStateCodec.restore(functionCacheBytes);
		if (functionCacheBytes.compare(HlFunctionCacheStateCodec.encode(restoredFunctionCache.exportState())) != 0
			|| restoredFunctionCache.slots.length != functionCache.slots.length)
			throw "HashLink function cache did not round trip deterministically";
		var persistedAssembler = new HlModuleAssembler();
		persistedAssembler.livePatching = true;
		persistedAssembler.assemble(instructionProgram, [for (fn in instructionProgram.functions) fn.name], Patch);
		var assemblerBytes = HlAssemblerStateCodec.encode(persistedAssembler),
			restoredAssembler = HlAssemblerStateCodec.decode(assemblerBytes);
		if (assemblerBytes.compare(HlAssemblerStateCodec.encode(restoredAssembler)) != 0)
			throw "HashLink assembler baseline did not round trip deterministically";
		println("PASS: complete IR functions persist deterministically");
		var symbolTable = new HlSymbolTable();
		var intIndex = symbolTable.internInt(42),
			stringIndex = symbolTable.internString("stable"),
			typeIndex = symbolTable.internType(I32),
			managedBytesIndex = symbolTable.internType(ManagedBytes);
		if (managedBytesIndex != symbolTable.internType(Abstract(SymbolTable.intern("hx_bytes"))))
			throw "Managed bytes and the runtime abstract did not share their HashLink type";
		var restoredSymbols = HlSymbolTable.fromState(symbolTable.exportState());
		if (restoredSymbols.internInt(42) != intIndex
			|| restoredSymbols.internString("stable") != stringIndex
			|| restoredSymbols.internType(I32) != typeIndex)
			throw "Restored HashLink symbol lookup changed persistent indices";
		var encodedTypes = HlTypeDefStateCodec.encode(symbolTable.types),
			decodedTypes = HlTypeDefStateCodec.decode(encodedTypes, symbolTable.stringCount,
				symbolTable.globalCount);
		if (ValueText.of(decodedTypes) != ValueText.of(symbolTable.types)
			|| encodedTypes.compare(HlTypeDefStateCodec.encode(decodedTypes)) != 0)
			throw "HashLink type definitions did not round trip deterministically";
		var parameterizedTypes = [Simple(HlType.I32), Parameterized(HlType.Ref, 0), Parameterized(HlType.Null, 1)],
			parameterizedState = HlTypeDefStateCodec.encode(parameterizedTypes);
		if (parameterizedState.compare(HlTypeDefStateCodec.encode(HlTypeDefStateCodec.decode(parameterizedState, 0, 0)))
			!= 0)
			throw "Parameterized HashLink type state did not round trip deterministically";
		var symbolBytes = HlSymbolStateCodec.encode(symbolTable.exportState()),
			binarySymbols = HlSymbolStateCodec.restore(symbolBytes);
		if (symbolBytes.compare(HlSymbolStateCodec.encode(binarySymbols.exportState())) != 0
			|| binarySymbols.internInt(42) != intIndex)
			throw "HashLink symbol binary state did not round trip deterministically";
		println("PASS: HashLink symbol state restores canonical lookup indices");
		var types = new TypeRegistry();
		var firstType = types.declareClass("demo.Box", null, [{name: "value", type: "Int"}], [{
			name: "get",
			signature: "():Int"
		}]);
		if (firstType.compatibility != NewType || firstType.descriptor.fields[0].slot != 0)
			throw "Initial type declaration was not classified or laid out correctly";
		var stableTypeId = firstType.descriptor.id,
			stableFieldId = firstType.descriptor.fields[0].id,
			stableMethodId = firstType.descriptor.methods[0].id;
		var compatible = types.declareClass("demo.Box", null, [{name: "value", type: "Int"}], [{
			name: "get",
			signature: "():Int"
		}]);
		var candidateTypes = types.copy(), savedIds = types.exportState();
		candidateTypes.declareClass("demo.Box", null, [], []);
		if (types.get("demo.Box") != firstType.descriptor)
			throw "Candidate layout escaped into the previous registry";
		candidateTypes.stableId("type", "demo.New");
		if (savedIds.compare(types.exportState()) != 0)
			throw "Candidate identity escaped into the previous registry";
		var siblingTypes = types.copy();
		types.forget("demo.Box");
		if (siblingTypes.get("demo.Box") != firstType.descriptor || savedIds.compare(siblingTypes.exportState()) != 0)
			throw "Removing a type changed an earlier snapshot";
		types = siblingTypes;
		if (compatible.compatibility != Compatible || compatible.descriptor != firstType.descriptor)
			throw "Unchanged type was not classified as compatible";
		if (types.declareClass("demo.Box", null, [{name: "value", type: "Int"}],
			[{name: "get", signature: "():String"}])
			.compatibility != MethodSignatureChanged)
			throw "Method signature change was not classified as reload-incompatible";
		if (types.declareClass("demo.Box", null, [{name: "value", type: "Int"}],
			[{name: "get", signature: "():String"}, {name: "set", signature: "(Int):Void"}])
			.compatibility != MethodsChanged)
			throw "An added method was not classified as a change of the class's methods";
		if (types.declareClass("demo.Box", null, [{name: "value", type: "String"}],
			[{name: "get", signature: "():Int"}]).compatibility != LayoutChanged)
			throw "Field layout change was not classified as reload-incompatible";
		var restored = new TypeRegistry(types.exportState()),
			restoredType = restored.declareClass("demo.Box", null, [{name: "value", type: "Int"}], [{
				name: "get",
				signature: "():Int"
			}]).descriptor;
		if (restoredType.id != stableTypeId || restoredType.fields[0].id != stableFieldId
			|| restoredType.methods[0].id != stableMethodId)
			throw "Type identities did not survive persistence and restart";
		var identityCompiler = new Compiler("stdlib");
		var identityDeclaration = identityCompiler.types.declareClass("demo.Persistent", null, [{
			name: "value",
			type: "Int"
		}], []);
		var resumedTypes = new Compiler("stdlib", identityCompiler.exportIdentityState()).types;
		if (resumedTypes.declareClass("demo.Persistent", null, [{name: "value", type: "Int"}], []).descriptor.id
			!= identityDeclaration.descriptor.id)
			throw "Compiler identity state did not preserve nominal type IDs";
		var abiCompiler = new Compiler("stdlib");
		abiCompiler.livePatching = true;
		abiCompiler.update("Main.hx", "class Box { public var value:Int = 0; } function main():Int { return 42; }");
		abiCompiler.compile("Main");
		var abiState = abiCompiler.exportIdentityState();
		if (abiState.compare(abiCompiler.exportIdentityState()) != 0)
			throw "Published ABI persistence was not deterministic";
		var resumedAbiCompiler = new Compiler("stdlib", abiState);
		resumedAbiCompiler.update("Main.hx",
			"class Box { public var value:String = \"\"; } function main():Int { return 42; }");
		if (!resumedAbiCompiler.compile("Main").requiresReload)
			throw "Compiler restart lost the published ABI compatibility baseline";
		var trailingAbiState = HaxeBytes.alloc(abiState.length + 1);
		trailingAbiState.blit(0, abiState, 0, abiState.length);
		expectIdentityError(trailingAbiState, "Trailing compiler identity data");
		var unsupportedAbiState = HaxeBytes.alloc(abiState.length);
		unsupportedAbiState.blit(0, abiState, 0, abiState.length);
		unsupportedAbiState.set(3, 2);
		expectIdentityError(unsupportedAbiState, "Invalid compiler identity state");
		println("PASS: stable nominal identities and layout compatibility survive restart");
		var packaged = new Parser(new Lexer(new SourceFile("pkg.hx",
			"package editor.core; import editor.util; import haxe.io.Bytes as HaxeBytes; function main():Int { return 42; }"))
			.tokenize()).parseProgram();
		if (packaged.packageName != "editor.core"
			|| packaged.imports.length != 2
			|| packaged.imports[0].path != "editor.util"
			|| packaged.imports[0].alias != null
			|| packaged.imports[1].path != "haxe.io.Bytes"
			|| packaged.imports[1].alias != "HaxeBytes")
			throw "Package and import declarations were not preserved in the AST";
		println("PASS: package and import declarations are represented in the frontend");
		var nestedTypeCompiler = new Compiler("stdlib");
		nestedTypeCompiler.update("sample/Types.hx", "package sample; typedef Inner = Int;");
		nestedTypeCompiler.update("Main.hx",
			"import sample.Types.Inner; function main():Int { var value:Inner = 42; return value; }");
		nestedTypeCompiler.compile("Main");
		var moduleImportCompiler = new Compiler("stdlib");
		moduleImportCompiler.update("sample/Types.hx",
			"package sample; class Types {} class Inner { public function new() {} }");
		moduleImportCompiler.update("Main.hx", "import sample.Types; function main():Int { new Inner(); return 0; }");
		moduleImportCompiler.compile("Main");
		var methodDependencyCompiler = new Compiler("stdlib");
		methodDependencyCompiler.update("sample/Failure.hx",
			"package sample; class Failure { public function new() {} }");
		methodDependencyCompiler.update("sample/Service.hx",
			"package sample; import sample.Failure as Problem; class Service { static final VALUES:Map<String, Bool> = [\"known\" => true]; public static function create():Failure return new Problem(); public static function known():Bool return VALUES.exists(\"known\"); public static function character():String return String.fromCharCode(65); }");
		methodDependencyCompiler.update("Main.hx",
			"import sample.Service; function main():Int { Service.create(); return 0; }");
		methodDependencyCompiler.compile("Main");
		var platformTypeFile = new SourceFile("Platform.hx",
			"function size(value:std.bytes.Bytes):Int return 0;");
		typeSource(platformTypeFile, true);
		println("PASS: nested module and platform type names resolve canonically");
		Frontend.compile("class InferredConstructor { public final value:Int; public function new(value) { this.value = value; } } function main():Int return new InferredConstructor(42).value;");
		Frontend.compile("class InferredConditionalConstructor { public final values:Array<Int>; public function new(?values) { this.values = values == null ? [] : values; } } function main():Int return new InferredConditionalConstructor([42]).values[0];");
		Frontend.compile("class InferredCalls { public function new() {} function target(value:Int):Int return value; public function forward(value):Int return this.target(value); } function main():Int return new InferredCalls().forward(42);");
		Frontend.compile("class OptionalConstructor { public function new(?value:String) {} } function main():Int { new OptionalConstructor(); return 42; }");
		var voidEntryCompiler = new Compiler("stdlib");
		voidEntryCompiler.update("Main.hx", "class Main { public static function main():Void {} }");
		voidEntryCompiler.compile("Main");
		println("PASS: constructor parameters infer from declared field constraints");
		expectDependentAnswerInvalidated([
			{
				path: "Helper.hx",
				source: "class Helper { public static function check(v:Float):Bool return v > 0; }"
			},
			{
				path: "Main.hx",
				// A nullable reference keeps its null check only while nothing can change it, so the impure call ends it.
				source: "class Bound { public final value:Float; public function new(value:Float) this.value = value; } typedef Limits = {var lower:Null<Bound>;}; function ok(l:Limits):Bool return l.lower != null && Helper.check(l.lower.value) && l.lower.value < 10; function main():Int return ok({lower: new Bound(1.0)}) ? 42 : 0;"
			}
		],
			{
				path: "Helper.hx",
				source: "class Helper { public static var count = 0; public static function check(v:Float):Bool { count++; return v > 0; } }"
			},
			"Cannot access \"value\" of a nullable value", "a pure helper's body gaining a field write");
		expectDependentAnswerInvalidated([
			{
				path: "Base.hx",
				source: "class Bound { public final value:Float; public function new(value:Float) this.value = value; } typedef Limits = {var lower:Null<Bound>;}; class Base { public function new() {} public function m(v:Float):Bool return v > 0; public function ok(l:Limits):Bool return l.lower != null && this.m(l.lower.value) && l.lower.value < 10; }"
			},
			{path: "Sub.hx", source: "class Sub extends Base {}"},
			{
				path: "Main.hx",
				source: "import Sub; import Base.Bound; function main():Int return new Sub().ok({lower: new Bound(1.0)}) ? 42 : 0;"
			}
		], {
			path: "Sub.hx",
			source: "class Sub extends Base { var c = 0; override public function m(v:Float):Bool { c++; return true; } }"
		}, "Cannot access \"value\" of a nullable value",
			"a subclass overriding a previously-pure base method with an impure one");
		expectDependentAnswerInvalidated([{
			path: "Guard.hx",
			source: "class Guard { @:noReturn public static function fail():Void throw \"no\"; }"
		},
			{
		// A nullable reference keeps its null check only while the guard never returns.
		path: "Main.hx",
			source: "import Guard; class Bound { public final value:Float; public function new(value:Float) this.value = value; } function get(v:Null<Bound>):Float { if (v == null) Guard.fail(); return v.value + 1; } function main():Int return Math.trunc(get(new Bound(41.0)));"}],
			{
				path: "Guard.hx",
				source: "class Guard { public static function fail():Void {} }"
			}, "Cannot access \"value\" of a nullable value",
			"a static helper no longer declared @:noReturn");
		println("PASS: incremental recompiles retype callers whose purity or no-return dependency changed");
		// A call never returns only when its target is declared @:noReturn, whatever its body: whether a caller type-checks
		// depends on signatures, not on another function's body or on which subclasses a program contains.
		for (subclass in [
			"",
			"class Sub extends Base { override public function fail():Void throw \"sub\"; }"
		])
			expectUncheckedError('class Bound { public final value:Float; public function new(value:Float) this.value = value; } class Base { public function new() {} public function fail():Void throw "no"; public function get(v:Null<Bound>):Float { if (v == null) this.fail(); return v.value + 1; } } $subclass function main():Int return Math.trunc(new Base().get(new Bound(41.0)));',
				'Field "value" requires an object');
		Frontend.compile('class Bound { public final value:Float; public function new(value:Float) this.value = value; } class Base { public function new() {} @:noReturn public function fail():Void throw "no"; public function get(v:Null<Bound>):Float { if (v == null) this.fail(); return v.value + 1; } } class Sub extends Base { @:noReturn override public function fail():Void throw "sub"; } function main():Int return Math.trunc(new Sub().get(new Bound(41.0)));');
		expectCompileError('class Base { public function new() {} @:noReturn public function fail():Void throw "no"; } class Sub extends Base { override public function fail():Void {} } function main():Int { new Sub().fail(); return 0; }',
			"Method fail overrides or implements @:noReturn Base.fail and must be declared @:noReturn too");
		expectCompileError('interface Guard { @:noReturn function fail():Void; } class Lenient implements Guard { public function new() {} public function fail():Void {} } function main():Int { var guard:Guard = new Lenient(); guard.fail(); return 0; }',
			"Method fail overrides or implements @:noReturn Guard.fail and must be declared @:noReturn too");
		Frontend.compile('class Bound { public final value:Float; public function new(value:Float) this.value = value; } interface Guard { @:noReturn function fail():Void; } class Strict implements Guard { public function new() {} @:noReturn public function fail():Void throw "no"; } function get(guard:Guard, v:Null<Bound>):Float { if (v == null) guard.fail(); return v.value; } function main():Int return Math.trunc(get(new Strict(), new Bound(42.0)));');
		expectCompileError('@:noReturn function fail(flag:Bool):Void { if (flag) throw "no"; } function main():Int { fail(true); return 0; }',
			"Function Main.fail is declared @:noReturn but can finish without throwing");
		expectCompileError('@:noReturn function fail(flag:Bool):Void { if (flag) return; throw "no"; } function main():Int { fail(true); return 0; }',
			"Function Main.fail is declared @:noReturn but returns");
		println("PASS: only @:noReturn declarations make calls never return, checked against their bodies and overrides");
		// Comparing with a constructor without arguments needs no Equatable, by what an operand holds: a local that is reassigned
		// may hold anything, so comparing with it is comparing two values.
		expectCompileError('enum Shape { Dot; Circle(r:Int); } function main():Int { var k = Dot; k = Circle(1); var v = Circle(2); return v == k ? 1 : 42; }',
			'Enum "Shape" does not conform to Equatable');
		// A base method is pure only once every concrete override is also pure - never merely
		// because none happens to exist yet. A single impure override is enough to reject it, in
		// one fresh compile, with no incremental edit involved.
		expectUncheckedError("class Bound { public final value:Float; public function new(value:Float) this.value = value; } typedef Limits = {var lower:Null<Bound>;} class Base { public function new() {} public function m():Bool return true; public function ok(l:Limits):Bool return l.lower != null && this.m() && l.lower.value < 10; } class Sub extends Base { var c = 0; override public function m():Bool { c++; return true; } } function main():Int { var l:Limits = {lower: new Bound(1.0)}; return new Sub().ok(l) ? 42 : 0; }",
			'Field "value" requires an object: the null check on "l.lower" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		println("PASS: a base method's purity requires every concrete override to also be pure");
		var metadataProgram = new Parser(new Lexer(new SourceFile("Native.hx",
			'@:hlNative("sample") private class Native { @:id(7) public var id:Int; @:noCompletion public static function read():Int return @:privateAccess 42; } @:wire enum MetadataStatus { @:id(5) Ready; }'))
			.tokenize()).parseProgram();
		if (metadataProgram.classes[0].visibility != compiler.syntax.Ast.AstVisibility.Private
			|| metadataProgram.classes[0].metadata[0].name != "hlNative"
			|| metadataProgram.classes[0].metadata[0].arguments.length != 1
			|| metadataProgram.classes[0].fields[0].metadata[0].name != "id"
			|| metadataProgram.classes[0].fields[0].metadata[0].arguments.length != 1
			|| metadataProgram.enums[0].metadata[0].name != "wire"
			|| metadataProgram.enums[0].cases[0].metadata[0].name != "id")
			throw "Class metadata and top-level visibility were not preserved";
		var wireCollisionCompiler = new Compiler("stdlib");
		wireCollisionCompiler.update("foo/Bar.hx",
			"package foo; @:wire class Bar { public function new() {} @:id(1) public var value:Int = 0; }");
		wireCollisionCompiler.update("foo_Bar.hx",
			"@:wire class foo_Bar { public function new() {} @:id(1) public var value:Int = 0; }");
		wireCollisionCompiler.update("Main.hx",
			"import foo.Bar; function main():Int { var left:Bar = new Bar(); var right:foo_Bar = new foo_Bar(); return std.wire.MessagePack.encode(left).length + std.wire.MessagePack.encode(right).length; }");
		wireCollisionCompiler.compile("Main");
		expectUncheckedError('@:wire class MissingId { public function new() {} @:id(1) public var numbered:Int; public var id:Int; } function main():Int { return std.wire.MessagePack.encode(new MissingId()).length; }',
			'Wire member "MissingId.id" needs @:id(n): cannot mix named and numbered members');
		expectCompileError('typedef Mixed = { @:id(1) var first:Int; var second:Int; } function main():Int { var value:Mixed = {first: 1, second: 2}; return std.wire.MessagePack.encode(value).length; }',
			'Wire member "Mixed.second" needs @:id(n): cannot mix named and numbered members', true);
		expectCompileError('typedef Bad = { var content:Dynamic; } function main():Int { var value:Bad = {content: null}; return std.wire.MessagePack.encode(value).length; }',
			'Wire record field "Bad.content" has unsupported type "TDynamic"', true);
		expectCompileError('@:wire typedef First = { @:id(1) var value:Int; } @:wire typedef Second = { @:id(2) var value:Int; } function main():Int { var value:First = {value: 1}; return std.wire.MessagePack.encode(value).length; }',
			'Wire typedefs "First" and "Second" have the same structural type', true);
		expectUncheckedError('@:wire class DuplicateId { public function new() {} @:id(1) public var left:Int; @:id(1) public var right:Int; } function main():Int { return std.wire.MessagePack.encode(new DuplicateId()).length; }',
			'MessagePack record fields "DuplicateId.left" and "DuplicateId.right" use duplicate @:id(1)');
		expectCompileError('@:wire class UnsupportedWireDefault { public function new() {} @:id(1) public var value:Int = 1 + 2; } function main():Int { return std.wire.MessagePack.encode(new UnsupportedWireDefault()).length; }',
			'MessagePack record field "UnsupportedWireDefault.value" has an unsupported wire default; use a literal, null, enum constructor, or simple array/map literal',
			true);
		expectCompileError('@:wire class RecursiveWire { public function new() {} @:id(1) public var child:Null<RecursiveWire>; } function main():Int { return std.wire.MessagePack.encode(new RecursiveWire()).length; }',
			'MessagePack record schema cannot be recursive (class_RecursiveWire -> nullable_19:class_RecursiveWire -> class_RecursiveWire)',
			true);
		expectUncheckedError('@:wire class RecursiveArrayWire { public function new() {} @:id(1) public var children:Array<RecursiveArrayWire>; } function main():Int { return std.wire.MessagePack.encode(new RecursiveArrayWire()).length; }',
			'MessagePack record schema cannot be recursive (class_RecursiveArrayWire -> array_24:class_RecursiveArrayWire -> class_RecursiveArrayWire)');
		expectUncheckedError('@:wire class RecursiveMapWire { public function new() {} @:id(1) public var children:Map<String, RecursiveMapWire>; } function main():Int { return std.wire.MessagePack.encode(new RecursiveMapWire()).length; }',
			'MessagePack record schema cannot be recursive (class_RecursiveMapWire -> map_string_22:class_RecursiveMapWire -> class_RecursiveMapWire)');
		expectCompileError('function main():Int { var values:Map<Bool, Int> = []; return std.wire.MessagePack.encode(values).length; }',
			'MessagePack does not support type "TMap(TBool,TInt)" in the current wire profile', true);
		expectCompileError('abstract BadPair({a:Int, b:Int}) { public inline function new(a:Int, b:Int) this = {a: a, b: b}; } function main():Int { return std.wire.MessagePack.encode(new BadPair(1, 2)).length; }',
			'Wire abstract "BadPair" cannot wrap multi-field anonymous type "{a:Int,b:Int}"; use a scalar underlying type or a @:wire record',
			true);
		expectCompileError('abstract BadFn(Int->Int) { public inline function new(f:Int->Int) this = f; } @:wire struct WrapFn { public final f:BadFn; } function main():Int { return std.wire.MessagePack.encode(new WrapFn(new BadFn(x -> x))).length; }',
			'Wire abstract "BadFn" has unsupported underlying type "(Int)->Int"', true);
		expectCompileError('abstract BadDyn(Dynamic) {} typedef Holder = { var value:BadDyn; } function main():Int { var h:Holder = {value: cast null}; return std.wire.JsonWire.encode(h).byteLength(); }',
			'Wire abstract "BadDyn" has unsupported underlying type "Dynamic"', true);
		expectCompileError('@:wire enum MissingEnumId { @:id(1) First; Value; } function main():Int { return std.wire.MessagePack.encode(Value).length; }',
			'Wire member "MissingEnumId.Value" needs @:id(n): cannot mix named and numbered members', true);
		expectCompileError('@:wire enum DuplicateEnumId { @:id(1) Left; @:id(1) Right; } function main():Int { return std.wire.MessagePack.encode(Left).length; }',
			'MessagePack enum "DuplicateEnumId" constructors "Left" and "Right" use duplicate @:id(1)', true);
		expectCompileError('function main():Int { std.wire.MessagePack.decode(std.wire.MessagePack.encode(1)); return 0; }',
			'MessagePack.decode needs the type it decodes: write it, MessagePack.decode<T>(input), or expect a Result<T, WireError>',
			true);
		// Decoding returns a Result, so the expected type is one: a bare value type is not taken as the decoded type.
		expectCompileError('function main():Int { var n:Int = std.wire.MessagePack.decode(std.wire.MessagePack.encode(1)); return n; }',
			'MessagePack.decode gives a Result<T, WireError>; expect one, or take its value with try', true);
		expectCompileError('struct Thing { public var value:Int; public function new(value:Int) this.value = value; } function main():Int { var a = new Thing(1); var b = new Thing(1); return a == b ? 1 : 0; }',
			'Struct "Thing" does not conform to Equatable');
		var temporaryStruct =
			'struct Value implements Diffable { public var x:Int; public function new(x:Int) this.x = x; public function bump():Void { x++; } public function read():Int return x; } '
			+ 'struct Nested { public var value:Value; public function new() value = new Value(1); } '
			+ 'class Holder { public var value(get, never):Value; public var nested(get, never):Nested; public function new() {} '
			+ 'function get_value():Value return new Value(1); function get_nested():Nested return new Nested(); } '
			+ 'function make():Value return new Value(1); function nest():Nested return new Nested(); ';
		for (test in [
			{write: 'make().x = 2', origin: 'make()'},
			{write: 'make().x += 2', origin: 'make()'},
			{write: 'make().x++', origin: 'make()'},
			{write: '++make().x', origin: 'make()'},
			{write: 'make().bump()', origin: 'make()'},
			{write: 'nest().value.x = 2', origin: 'nest()'},
			{write: 'nest().value.bump()', origin: 'nest()'},
			{write: 'holder.value.x = 2', origin: 'holder.value'},
			{write: 'holder.nested.value.x++', origin: 'holder.nested'},
			{write: 'holder.value.bump()', origin: 'holder.value'},
			{write: 'new Value(1).bump()', origin: 'new Value(1)'}
		]) {
			expectCompileError(temporaryStruct
				+ 'function main():Int { var holder = new Holder(); ${test.write}; return 0; }',
				'Cannot mutate temporary struct copy produced by "${test.origin}"; bind it to a local first');
		}
		expectCompileError('class Global { public static var calls:Int = 0; } struct V { public var x:Int; public function new() x = 0; public function update():Void { Global.calls++; x++; } } function make():V return new V(); function main():Int { make().update(); return 0; }',
			'Cannot mutate temporary struct copy produced by "make()"; bind it to a local first');
		expectCompileError('struct Node { public var next:Null<Node>; } function main():Int return 42;',
			'Value layout contains a by-value cycle: Node -> Node');
		expectCompileError('struct A { public var b:Null<B>; } struct B { public var a:A; } function main():Int return 42;',
			'Value layout contains a by-value cycle: A -> B -> A');
		// Through a type argument that a generic struct holds in place, and through ever larger instances, which never end.
		expectCompileError('struct Bad<T> { public var next:Bad<T>; } function main():Int return 42;',
			'Value layout contains a by-value cycle: Bad -> Bad<T>');
		expectCompileError('struct Bad<T> { public var value:T; public var next:Null<Bad<Int>>; } function main():Int return 42;',
			'Value layout contains a by-value cycle: Bad<Int> -> Bad<Int>');
		expectCompileError('struct Box<T> { public var value:T; } struct Node { public var box:Box<Node>; } function main():Int return 42;',
			'Value layout contains a by-value cycle: Node -> Box<Node> -> Node');
		expectCompileError('struct Box<T> { public var value:T; } struct Grow<T> { public var next:Grow<Box<T>>; } function main():Int return 42;',
			'Value layout contains a by-value cycle: Grow -> Grow<Box<T>> -> Grow<Box<Box<T>>> -> Grow<Box<Box<Box<T>>>> -> ...');
		// An instance that holds another of the same struct ends, and a reference ends any.
		Frontend.compile('struct Box<T> { public var value:T; } struct Deep { public var box:Box<Box<Box<Int>>>; public var kids:Array<Box<Deep>>; } function main():Int return 42;');
		Frontend.compile('class Link { public var next:Null<Link>; } struct Node { public var link:Link; public var children:Array<Node>; } function main():Int return 42;');
		expectCompileError('struct Fixed { public final x:Int; public function new(x:Int) this.x = x; } function main():Int { var copy = new Fixed(1); copy.x = 2; return 0; }',
			'Final field "Fixed.x" can only be assigned through this in the constructor of "Fixed"');
		expectCompileError('struct Fixed { public final x:Int; public function new(x:Int) this.x = x; } class Holder { public var value:Null<Fixed>; public function new() value = new Fixed(1); } function main():Int { var h = new Holder(); if (h.value != null) h.value.x = 2; return 0; }',
			'Final field "Fixed.x" can only be assigned through this in the constructor of "Fixed"');
		// A bare name writes the field through `this`, in a method, a closure, a compound assignment or an increment.
		for (write in ['value = 2;', 'var f = function() value = 3; f();', 'value += 1;', 'value++;'])
			expectCompileError('class Box { public final value:Int; public function new() value = 1; public function change():Void { $write } } function main():Int { new Box().change(); return 0; }',
				'Final field "Box.value" can only be assigned through this in the constructor of "Box"');
		Frontend.compile('class Box { public final value:Int; public final other:Int; public function new() { value = 1; other = value + 1; } } function main():Int return new Box().other;');
		var observablePlace =
			'struct Point { public var x:Int; public function new(x:Int) this.x = x; public function move():Void x++; } class Model implements Observable { public var pos:Point; public function new() pos = new Point(1); } ';
		for (operation in [
			'm.pos.x = 2;',
			'm.pos.x += 1;',
			'm.pos.x++;',
			'm.pos.move();',
			'var move = m.pos.move; move();'
		])
			expectCompileError(observablePlace + 'function main():Int { var m = new Model(); $operation return 42; }',
				'Cannot mutate a struct inside Observable field "pos"; copy the value, mutate it, and assign it back');
		expectCompileError(observablePlace
			+ 'class Child extends Model { public function new() super(); } function main():Int { var m = new Child(); m.pos.x = 2; return 42; }',
			'Cannot mutate a struct inside Observable field "pos"; copy the value, mutate it, and assign it back');
		expectCompileError('struct Point { public var x:Int; public function new() x = 1; } class Model implements Observable { public var pos:Null<Point>; public function new() pos = new Point(); } function main():Int { var m = new Model(); if (m.pos != null) m.pos.x = 2; return 42; }',
			'Cannot mutate a struct inside Observable field "pos"; copy the value, mutate it, and assign it back');
		expectCompileError('struct Point { public var x:Int; public function new() x = 1; } struct Nested { public var point:Point; public function new() point = new Point(); } class Model implements Observable { public var pos:Nested; public function new() pos = new Nested(); } function main():Int { var m = new Model(); m.pos.point.x = 2; return 42; }',
			'Cannot mutate a struct inside Observable field "pos"; copy the value, mutate it, and assign it back');
		expectCompileError('struct Point implements Diffable { public var x:Int; public function new(x:Int) this.x = x; } class Model implements Observable { public var pos:Point; public function new() pos = new Point(1); } function main():Int { var m = new Model(); return std.Diff.apply(m.pos, new Point(1), new Point(2)); }',
			'Cannot mutate a struct inside Observable field "pos"; copy the value, mutate it, and assign it back');
		expectCompileError('struct Fixed implements Diffable { public final x:Int; public function new(x:Int) this.x = x; } function main():Int { var a = new Fixed(1); var b = new Fixed(2); return std.Diff.apply(a, a, b); }',
			'std.Diff.apply cannot assign immutable field "x" of "Fixed"');
		expectCompileError('struct Inner { public var x:Int; public function new(x:Int) this.x = x; } struct Fixed { public final child:Inner; public function new() this.child = new Inner(1); } function main():Int { var a = new Fixed(); a.child.x = 2; return 0; }',
			'Final field "Fixed.child" can only be assigned through this in the constructor of "Fixed"');
		expectCompileError(temporaryStruct
			+ 'function main():Int { std.Diff.apply(make(), new Value(1), new Value(2)); return 0; }',
			'Cannot mutate temporary struct copy produced by "make()"; bind it to a local first');
		expectCompileError('class Thing { public function new() {} } function main():Int return std.Hashing.hash(new Thing());',
			'Type "Thing" does not conform to Hashable');
		// Comparable: classes, fields and payloads without an order, written orders of the wrong shape.
		expectCompileError('class Thing { public function new() {} } function main():Int return std.Comparison.compare(new Thing(), new Thing());',
			'Type "Thing" does not conform to Comparable');
		expectCompileError('function main():Int return std.Comparison.compare({x: 1}, {x: 2});',
			'Type "{x:Int}" does not conform to Comparable (a structure compares by identity; use a struct that implements Comparable)');
		expectCompileError('class Ranked implements Comparable { public var value:Int; public function new() value = 1; } function main():Int return 42;',
			'Class "Ranked" cannot conform to Comparable; use a struct for value equality');
		expectCompileError('struct Bag implements Comparable { public var items:Array<Int>; public function new() items = []; } function main():Int return 42;',
			'Cannot synthesize Comparable for "Bag": field "items" does not conform to Comparable');
		expectCompileError('struct Score implements Comparable { public var value:Int; public function new() value = 1; public function compare(other:Score):Bool return true; } function main():Int return 42;',
			'Method "Score.compare" must have signature compare(other:Score):Int');
		expectCompileError('enum Holder implements Comparable { Items(values:Array<Int>); } function main():Int return 42;',
			'Cannot synthesize Comparable for "Holder": Items.values does not conform to Comparable');
		expectCompileError('enum Key implements Hashable { Item(value:Int); } function main():Int { var erased:Dynamic = Key.Item(7); return std.Hashing.hash(erased); }',
			'Type "Dynamic" does not conform to Hashable');
		expectCompileError('class MutableKey implements Hashable { public var value:Int; public function new() value = 1; } function main():Int return 42;',
			'Class "MutableKey" cannot conform to Hashable; use a struct for value equality');
		expectCompileError('class Base { public var value:Int; public function new() value = 1; } class Derived extends Base implements Hashable { public function new() super(); } function main():Int return 42;',
			'Class "Derived" cannot conform to Hashable; use a struct for value equality');
		expectCompileError('class Base { public function new() {} public function equals():Int return 0; } class Derived extends Base implements Equatable { public function new() super(); } function main():Int return 42;',
			'Class "Derived" cannot conform to Equatable; use a struct for value equality');
		// ADR 0013: only a class, or an interface extending Reference, satisfies T:Reference; only a class conforms to it.
		var shared =
			'struct Shared<T:Reference> { public final value:T; public function new(value:T) this.value = value; } ';
		for (rejected in [
			{
				argument: 'new Point(1)',
				declarations: 'struct Point implements Equatable { public final x:Int; public function new(x:Int) this.x = x; }',
				type: 'Point'
			},
			{argument: '"text"', declarations: '', type: 'String'},
			{argument: 'Red', declarations: 'enum Color { Red; }', type: 'Color'},
			{argument: '(null : Plain)', declarations: 'interface Plain {}', type: 'Plain'}
		])
			expectCompileError(shared + rejected.declarations + ' function main():Int { var s = new Shared('
				+ rejected.argument + '); return 42; }',
				'Type argument for "T" on "Shared" does not satisfy constraint "interface:std.Reference<>": '
				+ rejected.type
				+ ' has no identity: only a class, or an interface that extends Reference, does');
		expectCompileError(shared + 'function main():Int { var f = () -> 1; var s = new Shared(f); return 42; }',
			'Type argument for "T" on "Shared" does not satisfy constraint "interface:std.Reference<>": ()->Int has no identity: only a class, or an interface that extends Reference, does');
		expectCompileError('interface Owned extends Reference {} struct Bad implements Owned { public function new() {} } function main():Int return 42;',
			'Struct "Bad" cannot conform to Reference: only a class has identity');
		expectCompileError('enum E implements Reference { A; } function main():Int return 42;',
			'Enum "E" cannot conform to Reference: only a class has identity');
		// Only an enum satisfies T:EnumValue, and only an enum value is an EnumValue: no class can declare it.
		var named = 'function name<T:EnumValue>(value:T):String return runtime.EnumOf.enumConstructor(value); ';
		expectCompileError(named + 'function main():Int return name(3) == "" ? 1 : 42;',
			'Type argument for "T" does not satisfy constraint "interface:std.EnumValue<>": Int is no enum');
		expectCompileError('class Fake implements EnumValue { public function new() {} } function main():Int return 42;',
			'Class "Fake" cannot implement EnumValue: only an enum value is one');
		expectCompileError('interface Tagged extends EnumValue {} class Fake implements Tagged { public function new() {} } function main():Int return 42;',
			'Class "Fake" cannot implement EnumValue: only an enum value is one');
		expectCompileError('function main():Int { var value:EnumValue = 3; return 42; }',
			'Type mismatch for local "value": expected EnumValue, got Int');
		// It is the type of every enum's values, no runtime type of its own: neither a test's type nor a value.
		for (written in ['var held:Dynamic = 1; return held is EnumValue ? 1 : 42;',
			'var type = EnumValue; return 42;'])
			expectCompileError('function main():Int { $written }',
				'"EnumValue" is the type of every enum\'s values, which has no runtime type of its own: test runtime.EnumOf.enumOf(value) != null');
		// A function on an enum value takes an enum, or Dynamic whose enum is found at run time; another type is no enum value.
		expectCompileError('function main():Int return runtime.EnumOf.enumIndex(5);',
			'runtime.EnumOf.enumIndex requires an enum value, got "Int"');
		expectCompileError('function main():Int return runtime.EnumOf.enumEq("a", "b") ? 1 : 42;',
			'EnumOf.enumEq requires an enum value, got "String"');
		expectCompileError('enum abstract Access(Int) implements Reference { var Read = 1; } function main():Int return 42;',
			'Abstract "Access" cannot conform to Reference: only a class has identity');
		// It is not yet a type a value can have: a class converts to it only as a bound.
		expectCompileError('class Thing { public function new() {} } function main():Int { var r:Reference = new Thing(); return 42; }',
			'Type mismatch for local "r": expected Reference, got Thing');
		expectCompileError('class Base implements Equatable { public final x:Int; public function new(x:Int) this.x = x; public function equals(other:Base):Bool return x % 10 == other.x % 10; } class Derived extends Base implements Hashable { public function new(x:Int) super(x); } function main():Int return 42;',
			'Class "Base" cannot conform to Equatable; use a struct for value equality');
		expectCompileError('class Named implements Diffable { public var a:Int = 0; public function new() {} } function main():Int return std.Diff.bit(\\Named.b);',
			'Type "Named" has no stored field "b"');
		expectCompileError('class Fixed implements Diffable { public final a:Int = 1; public function new() {} } function main():Int return std.Diff.copy(new Fixed()).a;',
			'std.Diff.copy cannot copy immutable field "a" of "Fixed"');
		expectCompileError('class Box<T> { public function new() {} } function main():Int return std.Hashing.hash(new Box<Int>());',
			'Type "Box<Int>" does not conform to Hashable');
		expectCompileError('class Box<T> { public function new() {} } function main():Int return std.Diff.mask(new Box<Int>(), new Box<Int>());',
			'std.Diff.mask requires Diffable conformance for "Box<Int>"');
		expectCompileError('class Box<T> implements Diffable { public var value:T; public function new() {} } function main():Int return std.Diff.copy(new Box<Int>()).value;',
			'std.Diff.copy does not support generic class "Box<Int>"');
		expectCompileError('struct Opaque implements Equatable { public function new() {} public function equals(other:Opaque):Bool return true; } struct Holder implements Hashable { public var value:Opaque; public function new() { value = new Opaque(); } } function main():Int return std.Hashing.hash(new Holder());',
			'Cannot synthesize Hashable for "Holder": field "value" does not conform to Hashable');
		expectCompileError('class Fixed implements Diffable { @:isVar public var value(get, never):Int; public function new() {} function get_value():Int return 1; } function main():Int { var a = new Fixed(); var b = new Fixed(); return std.Diff.apply(a, a, b); }',
			'std.Diff.apply cannot assign immutable field "value" of "Fixed"');
		expectCompileError('class Opaque {} struct Bad implements Equatable { public var item:Opaque; } function main():Int return 42;',
			'Cannot synthesize Equatable for "Bad": field "item" does not conform to Equatable');
		expectCompileError('struct Bad implements Equatable { public function equals(other:Int):Bool return true; } function main():Int return 42;',
			'Method "Bad.equals" must have signature equals(other:Bad):Bool');
		expectCompileError('struct Bad implements Hashable { public function equals(other:Bad):Bool return true; } function main():Int return 42;',
			'Cannot synthesize Hashable for "Bad" with a handwritten equals; provide hash():Int');
		expectCompileError('struct Fixed implements Diffable { public final x:Int; public function new(x:Int) this.x = x; } function main():Int { var a = new Fixed(1); var b = new Fixed(2); return std.Diff.apply(a, a, b); }',
			'std.Diff.apply cannot assign immutable field "x" of "Fixed"');
		expectCompileError('class Plain { public function new() {} } function main():Int return std.Diff.mask(new Plain(), new Plain());',
			'std.Diff.mask requires Diffable conformance for "Plain"');
		expectCompileError('struct Unhashable {} class Snapshot implements Diffable { public var value:Unhashable; public function new() {} } function main():Int return std.Diff.fingerprint(new Snapshot());',
			'Cannot synthesize Diff.fingerprint for "Snapshot": field "value" does not conform to Hashable');
		expectCompileError('@:wire enum RecursiveEnumWire { @:id(1) Node(value:Null<RecursiveEnumWire>); } function main():Int { return std.wire.MessagePack.encode(Node(null)).length; }',
			'MessagePack enum schema cannot be recursive (enum_RecursiveEnumWire -> nullable_22:enum_RecursiveEnumWire -> enum_RecursiveEnumWire)',
			true);
		expectCompileError('enum PayloadMapKey { Left(value:Int); Right; } function main():Int { var values:Map<PayloadMapKey, Int> = new Map<PayloadMapKey, Int>(); return values.size(); }',
			'Type "PayloadMapKey" does not conform to Hashable');
		println("PASS: declaration and expression metadata parse explicitly");
		var externProgram =
			Frontend.compile('@:hlNative("std", "sys_time") extern function nativeTime():Float; function main():Int { nativeTime(); return 42; }');
		var nativeTime = null;
		for (native in externProgram.natives)
			if (native.name == Frontend.functionName("nativeTime"))
				nativeTime = native;
		var emittedExternBody = false;
		for (fn in externProgram.functions)
			if (fn.name == Frontend.functionName("nativeTime"))
				emittedExternBody = true;
		if (nativeTime == null || nativeTime.library != "std" || nativeTime.symbol != "sys_time" || emittedExternBody)
			throw "Source extern native binding was not preserved without emitting a body";
		var ffiHeader = CHeaderEmitter.emit([
			{
				name: "sample.read",
				library: "sample",
				symbol: "read",
				arguments: [I32, Bytes],
				result: Bool
			},
			{
				name: "sample.run",
				library: "sample",
				symbol: "run",
				arguments: [Function([I32], Bytes), ManagedBytes],
				result: Void
			},
			{
				name: "other.skip",
				library: "other",
				symbol: "skip",
				arguments: [],
				result: I32
			}
		], "sample");
		if (ffiHeader.utf8Bytes().indexOf("HL_PRIM bool sample_read(int arg0, vbyte * arg1);") < 0
			|| ffiHeader.utf8Bytes().indexOf("HL_PRIM void sample_run(vclosure * arg0, void * arg1);") < 0
			|| ffiHeader.utf8Bytes().indexOf("DEFINE_PRIM(_BOOL, read, _I32 _BYTES);") < 0
			|| ffiHeader.utf8Bytes().indexOf("DEFINE_PRIM(_VOID, run, _FUN(_BYTES, _I32) _ABSTRACT(hx_bytes));") < 0
			|| ffiHeader.utf8Bytes().indexOf("other_skip") >= 0
			|| ffiHeader.utf8Bytes().indexOf("SAMPLE_FFI_H_SIGNATURE") < 0
			|| ffiHeader != CHeaderEmitter.emit([
				{
					name: "sample.read",
					library: "sample",
					symbol: "read",
					arguments: [I32, Bytes],
					result: Bool
				},
				{
					name: "sample.run",
					library: "sample",
					symbol: "run",
					arguments: [Function([I32], Bytes), ManagedBytes],
					result: Void
				}
			], "sample"))
			throw "Typed native declarations did not emit a deterministic C FFI contract";
		var compilerRequest = CompilerArguments.parse([
			"--target=wasm32",
			"--output=out/sample.hl",
			"--ir-output=out/sample.hir",
			"--entry=sample.Main",
			"--root=source",
			"--package-root=library=vendor/library/src",
			"--define=feature",
			"--define=version=3.0",
			"--dump-function=42",
			"--wasm-memory-stats",
			"--wasm-gc-stress",
			"--wasm-runtime-neutral",
			"--ffi-header=out/sample.h",
			"--ffi-library=sample",
			"--ffi-interface=generated/nativekit.hxi",
			"--ffi-interface=generated/system.hxi",
			"source/Main.hx"
		]);
		if (compilerRequest.target != "wasm32"
			|| compilerRequest.defines.join(",") != "feature,version=3.0"
			|| compilerRequest.output != "out/sample.hl"
			|| compilerRequest.irOutput != "out/sample.hir"
			|| compilerRequest.entry != "sample.Main"
			|| compilerRequest.dumpFunction != 42
			|| !compilerRequest.wasmMemoryStats
			|| !compilerRequest.wasmGcStress
			|| !compilerRequest.wasmRuntimeNeutral
			|| compilerRequest.roots.length != 1
			|| compilerRequest.packageRoots.length != 1
			|| compilerRequest.packageRoots[0].packageName != "library"
			|| compilerRequest.packageRoots[0].path != "vendor/library/src"
			|| compilerRequest.paths.length != 1
			|| compilerRequest.ffiInterfaces.join(",") != "generated/nativekit.hxi,generated/system.hxi"
			|| compilerRequest.ffiLibrary != "sample")
			throw "Compiler CLI did not produce a typed build request";
		var defaultGcAllocationCount = CompilerArguments.parse(["--target=wasm-gc", "source/Main.hx"]);
		if (defaultGcAllocationCount.wasmGcAllocationCount)
			throw "Wasm GC allocation counting must be disabled by default";
		var gcAllocationCountRequest = CompilerArguments.parse([
			"--target=wasm-gc",
			"--wasm-gc-allocation-count",
			"source/Main.hx"
		]);
		if (!gcAllocationCountRequest.wasmGcAllocationCount)
			throw "Compiler CLI did not enable Wasm GC allocation counting";
		var wasm64Error:Null<String> = null;
		try {
			CompilerArguments.parse(["--target=wasm64", "source/Main.hx"]);
		} catch (error:Dynamic) {
			wasm64Error = ValueText.of(error);
		}
		if (wasm64Error == null || wasm64Error.utf8Bytes().indexOf("not implemented") < 0)
			throw "Compiler CLI did not reject wasm64 as not implemented: " + wasm64Error;
		var gcAllocationCountRejectedForWasm32 = false;
		try {
			CompilerArguments.parse(["--target=wasm32", "--wasm-gc-allocation-count", "source/Main.hx"]);
		} catch (_:Dynamic) {
			gcAllocationCountRejectedForWasm32 = true;
		}
		if (!gcAllocationCountRejectedForWasm32)
			throw "Compiler CLI accepted Wasm GC allocation counting for wasm32";
		var runtimeNeutralRejectedForHashLink = false;
		try {
			CompilerArguments.parse(["--wasm-runtime-neutral", "source/Main.hx"]);
		} catch (_:Dynamic) {
			runtimeNeutralRejectedForHashLink = true;
		}
		var runtimeNeutralRejectedForWasmGc = false;
		try {
			CompilerArguments.parse(["--target=wasm-gc", "--wasm-runtime-neutral", "source/Main.hx"]);
		} catch (_:Dynamic) {
			runtimeNeutralRejectedForWasmGc = true;
		}
		if (!runtimeNeutralRejectedForHashLink || !runtimeNeutralRejectedForWasmGc)
			throw "Compiler CLI accepted the runtime-neutral profile outside wasm32";
		var manifestRequest = CompilerArguments.parse(["--sources-file=tests/fixtures/compiler-source-manifest.txt"]);
		if (manifestRequest.paths.join(",") != "source/Main.hx,source/Library.hx")
			throw "Compiler CLI did not load the explicit source manifest file";
		var memoryStatsRejectedForHashLink = false;
		try {
			CompilerArguments.parse(["--wasm-memory-stats", "source/Main.hx"]);
		} catch (_:Dynamic) {
			memoryStatsRejectedForHashLink = true;
		}
		var gcStressRejectedForHashLink = false;
		try {
			CompilerArguments.parse(["--wasm-gc-stress", "source/Main.hx"]);
		} catch (_:Dynamic) {
			gcStressRejectedForHashLink = true;
		}
		if (!gcStressRejectedForHashLink)
			throw "Wasm GC stress mode was accepted for HashLink";
		if (!memoryStatsRejectedForHashLink)
			throw "Compiler CLI accepted Wasm allocator statistics for a non-Wasm target";
		var gcExportRequest = CompilerArguments.parse([
			"--target=wasm-gc",
			"--export=wasm-float-text.stringifyFloat",
			"source/Main.hx"
		]);
		if (gcExportRequest.exports.join(",") != "wasm-float-text.stringifyFloat")
			throw "Compiler CLI rejected a Wasm GC function export";
		var exportsRejectedForHashLink = false;
		try {
			CompilerArguments.parse(["--export=Main.run", "source/Main.hx"]);
		} catch (_:Dynamic) {
			exportsRejectedForHashLink = true;
		}
		if (!exportsRejectedForHashLink)
			throw "Compiler CLI accepted function exports for HashLink";
		var wasmDefines = BackendTargets.defines("wasm32"),
			hlDefines = BackendTargets.defines("hl");
		if (wasmDefines.join(",") != "haxeon,target=wasm32,wasm,wasm32"
			|| hlDefines.join(",") != "haxeon,target=hl,hl,sys,target.sys,target.threaded")
			throw "Compiler targets did not expose their canonical conditional defines";
		var apiRequest = CompilerArguments.parse(["--no-output", "--api-json", "out/api.json", "source/Main.hx"]),
			equalsApiRequest = CompilerArguments.parse([
				"--no-output",
				"--api-json=out/equals.json",
				"--entry=app.Main",
				"source/Main.hx"
			]);
		var packagedRequest = CompilerArguments.parse([
			"--no-output",
			"--api-json=out/api.json",
			"--source-package=haxeon-ui=/work/packages/ui",
			"source/Main.hx"
		]);
		var packages = packagedRequest.options.sourcePackages;
		if (packages.length != 1 || packages[0].name != "haxeon-ui" || packages[0].root != "/work/packages/ui")
			throw "Compiler CLI did not read --source-package NAME=DIRECTORY";
		if (apiRequest.apiJsonOutput != "out/api.json" || apiRequest.entry != ModuleReachability.NO_ENTRY
			|| equalsApiRequest.apiJsonOutput != "out/equals.json" || equalsApiRequest.entry != "app.Main")
			throw "Compiler CLI did not read --api-json, with or without an entry";
		// The standard library's description has no sources of its own.
		var standardLibraryRequest = CompilerArguments.parse([
			"--no-output",
			"--api-json=out/std.json",
			"--api-standard-library"
		]);
		if (!standardLibraryRequest.apiStandardLibrary || standardLibraryRequest.paths.length != 0
			|| apiRequest.apiStandardLibrary)
			throw "Compiler CLI did not read --api-standard-library";
		for (rejected in [
			["source/Main.hx", "--no-output", "--api-json"],
			["--api-json=out/api.json", "source/Main.hx"],
			["--no-output", "--api-source=src", "source/Main.hx"],
			["--no-output", "--api-standard-library"],
			["--no-output", "--api-json=out/std.json", "--api-standard-library", "--api-source=src"]
		]) {
			var refused = false;
			try {
				CompilerArguments.parse(rejected);
			} catch (_:Dynamic) {
				refused = true;
			}
			if (!refused)
				throw 'Compiler CLI accepted ${rejected.join(" ")}: --api-json needs a path and --no-output, --api-source and --api-standard-library need --api-json, and not both';
		}
		var normalizedDocumentation =
			DocumentationTools.normalize(" Adds values.\n * @param left First value.\n * @returns the sum.\n * @throws Overflow on failure.\n * @since 1.0");
		if (normalizedDocumentation.parameters.get("left") != "First value."
			|| normalizedDocumentation.markdown.utf8Bytes().indexOf("**Returns:** the sum.") < 0
			|| normalizedDocumentation.markdown.utf8Bytes().indexOf("**Throws:** Overflow on failure.") < 0
			|| normalizedDocumentation.raw.utf8Bytes().indexOf("@since 1.0") < 0)
			throw "Haxe documentation normalization lost structured or raw content";
		var documentationSource = new SourceFile("documentation-index.hx",
			"var label = \"é /** not documentation */\";\n/* block */ /** Widget docs. */\npublic class Widget {}\n/** Main docs. */\nfunction main():Int return 0;\n/** Later docs. */\npublic static async function later():Future<Int> return 0;");
		var documentationComments = DocumentationTools.scan(documentationSource),
			widgetStart =
				documentationSource.text.utf8Bytes().indexOf("class Widget"),
			mainStart =
				documentationSource.text.utf8Bytes().indexOf("function main"),
			widgetDocumentation = DocumentationTools.forSpan(documentationSource, documentationComments,
				documentationSource.span(widgetStart, widgetStart + 5)),
			mainDocumentation = DocumentationTools.forSpan(documentationSource, documentationComments,
				documentationSource.span(mainStart, mainStart + 8)),
			laterStart = documentationSource.text.utf8Bytes().indexOf("later()"),
			laterDocumentation = DocumentationTools.forSpan(documentationSource, documentationComments,
				documentationSource.span(laterStart, laterStart + 5));
		if (documentationComments.length != 3 || laterDocumentation.raw != "Later docs."
			|| widgetDocumentation.raw != "Widget docs."
			|| mainDocumentation.raw != "Main docs.")
			throw "Haxe documentation scanning or indexed association lost comments";
		// A source root that is not a directory is the command line's mistake, a usage error, not a compiler failure.
		var rejectedRoot = false;
		try
			new compiler.modules.ModuleSourceLoader().addRoot("no-such-root")
		catch (error:compiler.core.UsageError) {
			rejectedRoot = error.message.endsWith('"no-such-root" is not a directory');
		}
		if (!rejectedRoot)
			throw new Exception("A missing source root was not a usage error");
		var rejectedFfiPair = false;
		try {
			CompilerArguments.parse(["--ffi-header=out/sample.h", "source/Main.hx"]);
		} catch (_:Dynamic) {
			rejectedFfiPair = true;
		}
		if (!rejectedFfiPair)
			throw "Compiler CLI accepted an incomplete FFI output request";
		var nativeStubProgram =
			Frontend.compile('@:hlNative("sample") private class Native { public static function read():Int return 0; } function main():Int { Native.read(); return 42; }');
		var nativeStub = false,
			emittedStub = false,
			privateNative = compiler.semantic.ModuleCanonicalizer.typePath(Frontend.ENTRY, null, "Native",
				compiler.syntax.Ast.AstVisibility.Private) + ".read";
		for (native in nativeStubProgram.natives)
			if (native.name == privateNative && native.library == "sample" && native.symbol == "read")
				nativeStub = true;
		for (fn in nativeStubProgram.functions)
			if (fn.name == privateNative)
				emittedStub = true;
		if (!nativeStub || emittedStub)
			throw "Class-level native metadata did not replace Haxe stub bodies";
		// Every static of such a class is a native, so code in one would be silently replaced: only a stub may stand there.
		expectCompileError('@:hlNative("sample") private class Native { public static function read():Int return 0; '
			+ 'public static function helper():Int { var value = read(); return value + 1; } } function main():Int return Native.helper();',
			'Function "helper" is a native of its class\'s @:hlNative library, so its body never runs; move it out of the class, '
			+ 'or leave only a stub (`return null;`, another literal, or nothing)');
		expectCompileError('extern function missing():Int; function main():Int return 42;',
			'Extern function "Main.missing" requires @:hlNative(library, symbol)');
		expectCompileError('@:hlNative("std") extern function malformed():Int; function main():Int return 42;',
			"@:hlNative requires a library and symbol string");
		// An intrinsic is declared without a body, and the compiler expands each call, so it has no function value.
		expectCompileError('function main():Int { var hash = std.Hashing.hash; return 0; }',
			'"std.Hashing.hash" is expanded by the compiler at each call and has no function value; call it in a lambda',
			true);
		// So is an intrinsic instance method, which no subclass can replace either: its calls are expanded where they are typed.
		expectCompileError('import runtime.memory.RawPtr; import runtime.memory.Span; '
			+ 'unsafe function main():Int { var span = new Span<Int32>(RawPtr.nullPtr(), 0, RawPtr.nullPtr()); var read = span.get; return 0; }',
			'"runtime.memory.Span.get" is expanded by the compiler at each call and has no function value; call it in a lambda',
			true);
		expectCompileError('import runtime.memory.RawPtr; import runtime.memory.Span; '
			+ 'class Other extends Span<Int32> { override public function get(index:Int):Int32 return 1; } '
			+ 'unsafe function main():Int return new Other(RawPtr.nullPtr(), 0, RawPtr.nullPtr()).get(0);',
			'Method "Other.get" cannot replace "runtime.memory.Span.get", which the compiler expands at each call',
			true);
		expectCompileError('import runtime.memory.RawPtr; import runtime.memory.Span; interface Readable { function get(index:Int):Int32; } '
			+ 'class Cells extends Span<Int32> implements Readable { public unsafe function new() super(RawPtr.nullPtr(), 0, RawPtr.nullPtr()); } '
			+ 'unsafe function main():Int { var cells:Readable = new Cells(); return 0; }',
			'"runtime.memory.Span.get" cannot implement "Readable.get": the compiler expands each call of it, so it has no body to call',
			true);
		// A generic class's own methods see its parameters erased, so they cannot read a span of one.
		expectCompileError('import runtime.memory.RawPtr; import runtime.memory.Span; '
			+ 'class Box<T> { public var span:Span<T>; public function new(span:Span<T>) this.span = span; '
			+ 'public function first():T return span.get(0); } '
			+ 'unsafe function main():Int return new Box<Int32>(new Span<Int32>(RawPtr.nullPtr(), 0, RawPtr.nullPtr())).first();',
			'Type "Dynamic" has no fixed native memory layout; in a generic class\'s own methods its type parameters are erased, so use the memory where its type is known',
			true);
		// The fields a span is read by are written only by the span and its subclasses.
		expectCompileError('import runtime.memory.RawPtr; import runtime.memory.Span; '
			+ 'unsafe function main():Int { var span = new Span<Int32>(RawPtr.nullPtr(), 0, RawPtr.nullPtr()); span.length = 4; return 0; }',
			'This expression cannot be accessed for writing', true);
		// An abstract's @:arrayAccess methods are checked where they are declared.
		expectCompileError('abstract Cells(Array<Int>) { public function new() this = []; '
			+ '@:arrayAccess static function at(cells:Cells, index:Int):Int return 0; } function main():Int return 0;',
			'@:arrayAccess method "Cells.at" must be an instance method: it indexes `this`');
		expectCompileError('abstract Cells(Array<Int>) { public function new() this = []; '
			+ '@:arrayAccess function at():Int return 0; } function main():Int return 0;',
			'@:arrayAccess method "Cells.at" takes the index, and for a store the value: 1 or 2 arguments');
		expectCompileError('abstract Cells(Array<Int>) { public function new() this = []; '
			+ '@:arrayAccess function at(index:Int):Int return this[index]; '
			+ '@:arrayAccess function cell(index:Int):Int return this[index]; } function main():Int return 0;',
			'Cells declares two @:arrayAccess methods for a read (at and cell)');
		expectCompileError('abstract Cells(Array<Int>) { public function new() this = [0]; '
			+ '@:arrayAccess function at(index:Int):Int return this[index]; } '
			+ 'function main():Int { var cells = new Cells(); cells[0] = 1; return 0; }',
			'"Cells" is indexed for reads only: a store needs an @:arrayAccess method taking the index and the value');
		try {
			var compiler = new Compiler("stdlib");
			compiler.update("std/Diff.hx",
				"package std; class Diff { public static function copy<T>(value:T):T return value; }");
			compiler.update("Main.hx", "function main():Int return std.Diff.copy(1);");
			compiler.compile("Main");
			throw "compiler accepted an intrinsic with a body";
		} catch (error:CompileError) {
			if (error.diagnostic.message
				!= 'Intrinsic "std.Diff.copy" must be declared extern, without a body: the compiler expands each call')
				throw error;
		}
		expectCompileError('@:hlNative("one", "two") extern class Native { public static function read():Int; } function main():Int return 42;',
			"Declaration @:hlNative requires one library string");
		expectCompileError('@:hlNative(42) extern class Native { public static function read():Int; } function main():Int return 42;',
			"Declaration @:hlNative library must be a string literal");
		var modularExtern = new Compiler("stdlib");
		modularExtern.update("Main.hx",
			'@:hlNative("std", "sys_time") extern function nativeTime():Float; function main():Int { nativeTime(); return 42; }');
		modularExtern.compile("Main");
		var externClass = new Compiler("stdlib");
		externClass.update("Clock.hx",
			'extern class Clock { @:hlNative("std", "sys_time") public static function now():Float; }');
		externClass.update("Main.hx", 'import Clock; function main():Int { Clock.now(); return 42; }');
		externClass.compile("Main");
		var externAbstract = new Compiler("stdlib");
		externAbstract.update("Clock.hx",
			'extern abstract Clock(Float) { @:hlNative("std", "sys_time") public static function now():Float; }');
		externAbstract.update("Main.hx", 'import Clock; function main():Int { Clock.now(); return 42; }');
		externAbstract.compile("Main");
		println("PASS: extern functions lower through validated HashLink native bindings");
		var nativeHandleProgramFile = new SourceFile("NativeHandle.hx",
			'function identity(value:runtime.NativeHandle<"module">):runtime.NativeHandle<"module"> { return value; }'),
			nativeHandleTyped = typeSource(nativeHandleProgramFile, true),
			nativeHandleIdentity = sourceFunction(nativeHandleTyped, "identity"),
			nativeHandleType = compiler.types.Type.CompilerType.TNativeAbstract("module");
		if (!compiler.types.TypeRelations.equals(nativeHandleIdentity.arguments[0].type, nativeHandleType)
			|| !compiler.types.TypeRelations.equals(nativeHandleIdentity.result, nativeHandleType))
			throw "Tagged native abstract type was not preserved semantically";
		expectCompileError('function invalid(value:UserHandle<"module">):Int return 0;',
			'Type "UserHandle" does not accept a native ABI tag');
		var aliasProgramFile = new SourceFile("aliases.hx",
			"typedef Number = Int; function add(value:Number):Number { return value; } function main():Int { return add(42); }"),
			aliasProgram = parseFile(aliasProgramFile);
		if (aliasProgram.aliases.length != 1
			|| sourceFunction(typeSource(aliasProgramFile), "add").arguments[0].type
			!= compiler.types.Type.CompilerType.TInt)
			throw "Type aliases were not resolved by the typer";
		println("PASS: primitive type aliases resolve through the typed AST");
		var genericAliasProgramFile = new SourceFile("generic-aliases.hx",
			"typedef Pair<T> = { left:T, right:T }; function main():Int { var value:Pair<Int> = { left: 20, right: 22 }; return value.left + value.right; }");
		var genericAliasTyped = typeSource(genericAliasProgramFile);
		if (sourceFunction(genericAliasTyped, "main").result != compiler.types.Type.CompilerType.TInt)
			throw "Generic type aliases were not substituted by the typer";
		println("PASS: generic type aliases substitute their arguments");
		var underlyingThisProgram = Frontend.compile(HostFiles.readText("tests/programs/abstract-underlying-this.hx"));
		if (new IrInterpreter(underlyingThisProgram).run("Main.main") != 42)
			throw "Abstract receivers did not expose their underlying values inside their implementation";
		expectCompileError('abstract Voltage(Float) { public function new(value:Float) this = value; } function read(value:Voltage):Float return value; function main():Int return 42;',
			"Type mismatch for return: expected Float, got Voltage");
		expectCompileError('abstract Voltage(Float) { public function new(value:Float) this = value; } function main():Int { var value:Voltage = 48.0; return 42; }',
			'Type mismatch for local "value": expected Voltage, got Float');
		expectCompileError('abstract DcVoltage(Float) { public function new(value:Float) this = value; } abstract AcVoltage(Float) { public function new(value:Float) this = value; } function read(value:DcVoltage):Int return 42; function main():Int return read(new AcVoltage(400.0));',
			'Type mismatch for argument 1 to "Main.read": expected DcVoltage, got AcVoltage');
		expectCompileError('abstract Voltage(Float) { public function new(value:Float) this = value; public function same():Voltage return this; } function main():Int { var value = new Voltage(1.0).same(); return 42; }',
			"Type mismatch for return: expected Voltage, got Float");
		println("PASS: abstract underlying receivers preserve nominal boundaries outside their implementation");
		var genericAbstractProgramFile = new SourceFile("generic-abstracts.hx",
			"abstract Identity<T>(T) from T to T { public function new(value:T) { this = value; } public static function wrap(value:T):Identity<T> return value; public function unwrap():T return this; } function read(value:Identity<Int>):Int return value; function main():Int return read(Identity.wrap(42)) + new Identity<Int>(0).unwrap();"),
			genericAbstractProgram = parseFile(genericAbstractProgramFile);
		var boundedProgramFile = new SourceFile("bounded-generics.hx",
			"interface Readable { function read():Int; } class Value implements Readable { public function new() {} public function read():Int return 42; } function consume<T:Readable>(value:T):Int return value.read(); function main():Int return consume(new Value());"),
			boundedProgram = parseFile(boundedProgramFile);
		if (boundedProgram.functions[0].typeConstraints == null
			|| boundedProgram.functions[0].typeConstraints.length != 1)
			throw "Bounded generic constraint was not preserved by the parser";
		var boundedTyped = typeSource(boundedProgramFile),
			boundedPolicyFound = false;
		for (fn in boundedTyped.functions)
			if (fn.origin == Frontend.functionName("consume") && fn.name.utf8Bytes().indexOf("[constrained]") >= 0)
				boundedPolicyFound = true;
		if (!boundedPolicyFound)
			throw "Bounded specialization did not persist its concrete policy";
		Frontend.compile("interface Readable { function read():Int; } interface Writable { function write():Int; } class Both implements Readable implements Writable { public function new() {} public function read():Int return 40; public function write():Int return 2; } function consume<T:(Readable, Writable)>(value:T):Int return value.read() + value.write(); function main():Int return consume(new Both());");
		expectCompileError('interface Readable { function read():Int; } interface Writable { function write():Int; } class OnlyRead implements Readable {public function new() {} public function read():Int return 42;} class Reader {public function new(?v:Readable) {}} class Writer {public function new(?v:Writable) {}} function test(flag:Bool):Int {var v=flag ? new OnlyRead() : null;var r=new Reader(v);var w=new Writer(v);return 0;} function main():Int return test(true);',
			'Type mismatch for argument 1 to "Writer.new": expected Null<Writable>, got Null<OnlyRead>');
		Frontend.compile("interface Readable { function read():Int; } class Value implements Readable { public function new() {} public function read():Int return 42; } class Pair<T, U:T> {} function main():Int { var pair:Pair<Readable, Value>; return 42; }");
		Frontend.compile("interface Readable { function read():Int; } class Value implements Readable { public function new() {} public function read():Int return 42; } class Box<T:Readable> { public function new() {} } function main():Int { var box:Box<Value> = new Box<Value>(); return 42; }");
		expectCompileError("interface Readable { function read():Int; } class Box<T:Readable> {} function main():Int { var box:Box<Int>; return 0; }",
			'Type argument for "T" on "Box" does not satisfy constraint "interface:Readable<>"');
		expectCompileError("interface Readable { function read():Int; } function consume<T:Readable>(value:T):Int return value.read(); function main():Int return consume(42);",
			'Type argument for "T" does not satisfy constraint "interface:Readable<>"');
		if (genericAbstractProgram.abstracts[0].typeParameters.join(",") != "T")
			throw "Generic abstract type parameters were not preserved";
		var genericAbstractTyped = typeSource(genericAbstractProgramFile);
		switch sourceFunction(genericAbstractTyped, "read").arguments[0].type {
			case compiler.types.Type.CompilerType.TAbstract(declaration, [compiler.types.Type.CompilerType.TInt],
				compiler.types.Type.CompilerType.TInt) if (declaration.name == "Identity"):
			default:
				throw "Applied generic abstract did not preserve its identity and instantiated representation";
		}
		expectCompileError("abstract Identity<T>(T) {} function main():Int { var value:Identity = 42; return value; }",
			'Type "Identity" expects 1 type arguments, got 0');
		expectCompileError("abstract Identity<T>(T) {} function main():Int { var value:Identity<Int, String> = 42; return value; }",
			'Type "Identity" expects 1 type arguments, got 2');
		expectCompileError("abstract Wrapped<T>(T) {} function main():Int { var value:Wrapped<Int> = 42; return 0; }",
			'Type mismatch for local "value": expected Wrapped<Int>, got Int');
		expectCompileError("abstract Wrapped<T>(T) from T {} function unwrap(value:Wrapped<Int>):Int return value; function main():Int return 0;",
			'Type mismatch for return: expected Int, got Wrapped<Int>');
		expectCompileError("abstract Wrapped<T>(T) from T from T {} function main():Int return 0;",
			'Duplicate from conversion "type-parameter:Wrapped:T" on abstract "Wrapped"');
		expectCompileError("abstract A(Int) from B {} abstract B(Int) from A {} function main():Int return 0;",
			'Cyclic from conversion involving "A"');
		expectCompileError("abstract A(Int) to B {} abstract B(Int) to A {} function main():Int return 0;",
			'Cyclic to conversion involving "A"');
		expectCompileError("abstract A(Int) to B to C {} abstract B(Int) to D {} abstract C(Int) to D {} abstract D(Int) {} function main():Int return 0;",
			'Ambiguous to conversion paths from "A" to "D"');
		expectCompileError("abstract A(Int) from B from C {} abstract B(Int) from D {} abstract C(Int) from D {} abstract D(Int) {} function main():Int return 0;",
			'Ambiguous from conversion paths from "D" to "A"');
		Frontend.compile("abstract A<T>(T) to B<T> to B<Array<T>> {} abstract B<T>(T) {} function main():Int return 0;");
		expectCompileError("abstract A(Int) from Int to B {} abstract B(Int) from A to Int {} function read(value:A):Int return value; function main():Int return 0;",
			"Type mismatch for return: expected Int, got A");
		expectCompileError("abstract Bad(Int) { public function new(value:String) { this = value; } } function main():Int { new Bad(\"bad\"); return 0; }",
			'Type mismatch for abstract constructor "Bad.new"');
		var computedAbstractFile = new SourceFile("computed-abstract.hx",
			"abstract Offset(Int) { public function new(value:Int, offset:Int) { var computed = value + offset; this = computed; } } function main():Int { new Offset(40, 2); return 0; }");
		var computedAbstractTyped = typeSource(computedAbstractFile),
			computedConstructors = [
				for (fn in computedAbstractTyped.functions)
					if (fn.name.startsWith("$generic:Offset.new")) fn
			];
		if (computedConstructors.length != 1 || computedConstructors[0].result != compiler.types.Type.CompilerType.TInt)
			throw "Computed abstract constructor was not normalized to a representation-returning function";
		var branchingAbstractFile = new SourceFile("branching-abstract.hx",
			"abstract Choice(Int) { public function new(value:Int, fallback:Int, useValue:Bool) { if (useValue) { this = value; return; } else { this = fallback; } } } function main():Int { new Choice(42, 0, true); return 0; }");
		typeSource(branchingAbstractFile);
		expectCompileError("abstract Bad(Int) { public function new(value:Int, assign:Bool) { if (assign) this = value; } } function main():Int { new Bad(1, true); return 0; }",
			'Abstract constructor "Bad.new" does not initialize this on every path');
		expectCompileError("abstract Bad(Int) { public function new(value:Int) { return value; } } function main():Int { new Bad(1); return 0; }",
			"Abstract constructors cannot return a value");
		expectCompileError("abstract Loop<T>(Loop<T>) {} function main():Int return 0;",
			'Cyclic abstract representation involving "Loop"');
		var modularAbstract = new Compiler("stdlib");
		modularAbstract.livePatching = true;
		var modularAbstractDeclaration =
			"abstract Identity<T>(T) from T to T { public function new(value:T) { this = value; } public static function wrap(value:T):Identity<T> return value; public function unwrap():T return this; }",
			modularAbstractMain =
				"import Identity; function main():Int return Identity.wrap(new Identity<Int>(42).unwrap()).unwrap();";
		modularAbstract.update("Identity.hx", modularAbstractDeclaration);
		modularAbstract.update("Main.hx", modularAbstractMain);
		var modularAbstractBuild = modularAbstract.compile("Main"),
			modularAbstractBodies = [
				for (fn in modularAbstractBuild.ir.functions)
					if (fn.name.startsWith("$generic:Identity.")) fn.name
			];
		var resumedAbstract = new Compiler("stdlib", modularAbstract.exportIdentityState());
		resumedAbstract.update("Identity.hx", modularAbstractDeclaration);
		resumedAbstract.update("Main.hx", modularAbstractMain);
		var resumedAbstractBuild = resumedAbstract.compile("Main"),
			resumedAbstractBodies = [
				for (fn in resumedAbstractBuild.ir.functions)
					if (fn.name.startsWith("$generic:Identity.")) fn.name
			];
		std.Comparison.sort(modularAbstractBodies);
		std.Comparison.sort(resumedAbstractBodies);
		if (modularAbstractBodies.length != 3 || modularAbstractBodies.join(",") != resumedAbstractBodies.join(","))
			throw "Generic abstract method specializations did not survive compiler restart";
		println("PASS: generic abstracts resolve instantiated representations across modules");
		var callEffectCompiler = new Compiler("stdlib");
		callEffectCompiler.update("Main.hx",
			'class Service { public var failure:Null<String>; public function new() { failure = null; } function mutate():Void { failure = "changed"; } public function update():Void { if (failure != null) return; mutate(); if (failure != null) return; } } function main():Int { new Service().update(); return 42; }');
		callEffectCompiler.compile("Main");
		println("PASS: calls invalidate stale nullable field refinements before IR lowering");
		var knownNullFields = Frontend.compile(HostFiles.readText("tests/programs/known-null-field.hx"));
		if (new IrInterpreter(knownNullFields).run("Main.main") != 42)
			throw "Known-null instance, static and record fields must retain their nullable ABI and invalidate on mutation";
		println("PASS: known-null field reads preserve nullable storage without casts to Void");
		var finalFieldFlow = Frontend.compile(HostFiles.readText("tests/programs/final-field-branch-flow.hx"));
		if (new IrInterpreter(finalFieldFlow).run("Main.main") != 42)
			throw "Final-field facts must survive continuing branch joins and later calls";
		println("PASS: final-field facts preserve stability across guards, if, switch and loop joins");
		expectUncheckedError('class Part { public var value:Int = 7; public function new() {} } class Machine { public var part:Null<Part>; var count:Int = 0; public function new() part = new Part(); function change():Void part = null; public function check(flag:Bool):Int { if (part == null) return 0; if (flag) count++ else count += 2; change(); return part.value; } } function main():Int return new Machine().check(true);',
			'Field "value" requires an object: the null check on "this.part" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		println("PASS: branch joins do not promote mutable-field facts to call-stable facts");
		expectUncheckedError('class Service { public static var calls = 0; public static function touch(value:Float):Bool { calls++; return value > 0; } } class Bound { public final value:Float; public function new(value:Float) this.value = value; } typedef Limits = {var lower:Null<Bound>;}; function valid(limits:Limits):Bool return limits.lower != null && (Service.touch(limits.lower.value) || limits.lower.value < 0); function main():Int return valid({lower: new Bound(1.0)}) ? 1 : 0;',
			'Field "value" requires an object: the null check on "limits.lower" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		println("PASS: impure calls invalidate nullable field refinements");
		expectUncheckedError('class Service { public static var calls = 0; public static function touch(value:Float):Bool { calls++; return value > 0; } } class Bound { public final value:Float; public function new(value:Float) this.value = value; } typedef Limits = {var lower:Null<Bound>;}; function valid(limits:Limits):Bool return limits.lower != null && Service.touch(limits.lower.value) && limits.lower.value < 0; function main():Int return valid({lower: new Bound(1.0)}) ? 1 : 0;',
			'Field "value" requires an object: the null check on "limits.lower" no longer holds after an assignment or call that may have changed it. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		println("PASS: an impure right operand invalidates facts from the left side of a condition");
		var branchingSuperCompiler = new Compiler("stdlib");
		branchingSuperCompiler.update("Main.hx",
			'class Base { public final code:Int; function new(code:Int) this.code = code; } class Child extends Base { public function new(flag:Bool, other:Bool) super(flag ? (other ? 40 : 41) : 1); } function main():Int return new Child(true, true).code + 2;');
		branchingSuperCompiler.compile("Main");
		println("PASS: branching super-constructor arguments lower without cross-block receiver values");
		var overriddenNoReturnCompiler = new Compiler("stdlib");
		overriddenNoReturnCompiler.update("Main.hx",
			'class Part { public function new() {} public function size():Int return 42; } class Base { public function new() {} public function make():Part throw "abstract"; function fail():Int throw "failed"; public function guarded(flag:Bool):Int { if (flag) return 1; return fail(); } } class Child extends Base { public function new() super(); override public function make():Part return new Part(); } function main():Int { var base:Base = new Child(); var part = base.make(); return part.size() + base.guarded(true) - 1; }');
		overriddenNoReturnCompiler.compile("Main");
		println("PASS: overridden throwing methods return values");
		var assignmentConversionCompiler = new Compiler("stdlib");
		assignmentConversionCompiler.update("Main.hx",
			'enum Resize { Changed(width:Int, height:Int); } class View { public function new() {} public function setViewport(width:Float, height:Float):Void {} } function main():Int { var view = new View(); var width = 900.0; var height = 650.0; switch Resize.Changed(1200, 800) { case Resize.Changed(nextWidth, nextHeight): width = nextWidth; height = nextHeight; } view.setViewport(width, height); return 42; }');
		assignmentConversionCompiler.compile("Main");
		println("PASS: flow refinement preserves coerced local types after numeric assignments");
		var initializerLambdaCompiler = new Compiler("stdlib");
		initializerLambdaCompiler.update("Main.hx",
			'class Callbacks { public var callback:Void->Void = function() {}; public function new() {} } function main():Int { new Callbacks().callback(); return 42; }');
		initializerLambdaCompiler.compile("Main");
		println("PASS: closure-valued field initializers retain source-module ownership");
		var invalidTypeTestCompiler = new Compiler("stdlib");
		invalidTypeTestCompiler.update("Main.hx",
			'function main():Int { var name = "String"; return ("value" is name) ? 1 : 0; }');
		var invalidTypeTestRejected = false;
		try
			invalidTypeTestCompiler.compile("Main")
		catch (error:compiler.core.Diagnostic.CompileError)
			invalidTypeTestRejected = error.diagnostic.code == "E1007";
		if (!invalidTypeTestRejected)
			throw "`is` accepted a runtime value as its type operand";
		println("PASS: `is` requires a compile-time type operand");
		// An abstract has no runtime type to test against, named itself or through a typedef, as Haxe reports it.
		expectCompileError('enum abstract Role(Int) { var Button = 1; } function main():Int { var value:Dynamic = 1; '
			+ 'return (value is Role) ? 1 : 0; }', '"Role" is an abstract, which has no runtime type');
		expectCompileError('enum abstract Role(Int) { var Button = 1; } typedef RoleAlias = Role; function main():Int { '
			+ 'var value:Dynamic = 1; return (value is RoleAlias) ? 1 : 0; }',
			'"Role" is an abstract, which has no runtime type');
		println("PASS: `is` rejects an abstract, and one a typedef names, as Haxe does");
		// A class named as a value is its descriptor (tests/programs/class-values.hx); an abstract has none, wherever the value
		// goes.
		for (use in ['trace(Role);', 'var type:Dynamic = Role;', 'var all:Array<Dynamic> = [Role];'])
			expectCompileError('enum abstract Role(Int) { var Button = 1; } function main():Int { $use return 0; }',
				'"Role" is an abstract, which has no runtime type', true);
		// A C type's width is the target's, so no type test names one (ADR 0024, decision 5). A sized number is a runtime
		// type, but no value yet, as a core type is not.
		expectCompileError('function main():Int { var value:Dynamic = 1; return (value is CInt) ? 1 : 0; }',
			'"CInt" is a C type, which has no runtime type');
		expectCompileError('function main():Int { var type = UInt64; return 0; }',
			'"UInt64" is a number type, which is not a value yet');
		expectCompileError('typedef Point = {x:Int}; function main():Int { var value:Dynamic = 1; '
			+ 'return (value is Point) ? 1 : 0; }', '"Point" is a structure type, which has no runtime type');
		println("PASS: a C type and a structure type have no runtime type, and a number width is no value");
		// An enum's members follow a class's rules (docs/design/ENUM_MEMBERS.md).
		expectCompileError('enum Kind { A; B; public function A():Int return 1; } function main():Int return 0;',
			'Enum "Kind" declares both a case and a method named "A"');
		expectCompileError('enum Kind { A; static function hidden():Int return 1; } function main():Int return Kind.hidden();',
			"Cannot access private field hidden");
		expectCompileError('enum Kind { A; private function hidden():Int return 1; } function main():Int { var k:Kind = A; '
			+ 'return k.hidden(); }', "Cannot access private field hidden");
		expectCompileError('enum Kind { A; public static function make():Kind return A; } function main():Int { var k:Kind = A; '
			+ 'k.make(); return 0; }', 'Static method "Kind.make" is called on the enum, not a value');
		expectCompileError('enum Kind { A; public final function f():Int return 1; } function main():Int return 0;',
			'Method "Kind.f" cannot be final');
		// A name goes to the most specific import that gives it, wherever it is: a named or aliased import, then a whole
		// module's types, then a package wildcard's. Two at the same rank make the name ambiguous where it is used.
		for (entry in [
			['import a.A;\nimport b.B;', ""],
			['import b.B;\nimport a.A;', ""],
			['import b.B.X;\nimport a.A;', "b"],
			['import a.A;\nimport b.B.X;', "b"],
			['import b.B.X;\nimport a.A.X;', ""],
			['import a.A.X as X;\nimport b.B;', "a"],
			['import b.B;\nimport a.A.X as X;', "a"],
			['import a.*;\nimport b.B;', "b"],
			['import b.B;\nimport a.*;', "b"]
		])
			importedNameCase(entry[0], entry[1]);
		println("PASS: the most specific import gives a name, whatever the order, and a tie is reported where used");
		println("PASS: enum members are checked as a class's are");
		// Per-case constants are set by every case, once, to a compile-time constant of their type, and never assigned.
		var constantErrors = [
			['public final n:Int; A {n: 1}; B;', 'Case "E.B" must set per-case constant "n"'],
			['public final n:Int; A {m: 1};', 'Enum "E" declares no per-case constant "m"'],
			['public final n:Int; A {n: 1, n: 2};', 'Case "E.A" sets "n" twice'],
			[
				'public final n:Int; A {n: Math.trunc(Math.random() * 3)};',
				'Per-case constant "E.n" needs a compile-time constant value'
			],
			['public final n:Int; A {n: "x"};', 'Per-case constant "E.n" is Int, not String'],
			[
				'public final n:Array<Int>; A {n: 1};',
				'Per-case constant "E.n" must be Int, Float, Bool, String, an enum without payloads, or Null of one'
			],
			['public var n:Int; A;', 'Enum "E": a per-case constant is final, and a variable is static'],
			[
				'public final n:Int; A {n: 1}; public function n():Int return 1;',
				'Enum "E" declares both a method and a per-case constant named "n"'
			],
			['public final A:Int = 1; A;', 'Enum "E" declares both a case and a per-case constant named "A"']
		];
		for (entry in constantErrors)
			expectCompileError('enum E { ${entry[0]} } function main():Int return 0;', entry[1], true);
		expectCompileError('enum E { final n:Int; A {n: 1}; } function main():Int return A.n;',
			"Cannot access private field n", true);
		expectCompileError('enum E { public final n:Int; A {n: 1}; } function main():Int { var e:E = A; e.n = 2; return 0; }',
			'Per-case constant "E.n" cannot be assigned', true);
		println("PASS: per-case constants are checked at the declaration and read only");
		// A raw-value enum's cases are payload-free, with distinct constant codes of its Int or String raw type, and it
		// converts to and from the code only through rawValue and fromRaw().
		var rawErrors = [
			['enum E:Int { A = 1; B = 1; }', 'Enum case E.B has the raw value of E.A'],
			['enum E:Int { A(x:Int); }', 'Enum case A has a raw value, so it takes no payload'],
			['enum E:Float { A = 1.5; }', 'Enum "E": a raw value is an Int or a String'],
			['enum E:Int { public A = 1; }', 'Enum case A takes no modifiers'],
			['enum E<T>:Int { A; }', 'Enum "E": a raw-value enum takes no type parameters'],
			[
				'enum E:Int { A = Math.trunc(Math.random() * 3); }',
				'Enum case E.A needs a compile-time constant raw value'
			],
			[
				'enum E:Int { A; B; } function f():Int return switch E.A { case A: 1; };',
				'Enum switch is missing cases: B'
			],
			['enum E:Int { A = 1; } function f():Int return E.A;', 'Type mismatch for return: expected Int, got E'],
			['enum E:Int { A = 1; } function f():E return 1;', 'Type mismatch for return: expected E, got Int'],
			[
				'enum E:Int { A = 1; public function rawValue():Int return 0; }',
				'Enum "E" synthesizes rawValue; it cannot declare one'
			],
			[
				'enum E:Int { A = 1; public static function fromRaw(raw:Int):Null<E> return A; }',
				'Enum "E" synthesizes fromRaw; it cannot declare one'
			],
			[
				'enum E:Int { A = 1; } function f():Int return E.A.rawValue();',
				'rawValue is a property: read it as `value.rawValue`'
			]
		];
		for (entry in rawErrors)
			expectCompileError('${entry[0]} function main():Int return 0;', entry[1], true);
		println("PASS: raw-value enums are checked at the declaration and convert only explicitly");
		println("PASS: a class used as a value is reported as unsupported, not a crash");
		// A type's visibility is part of its declaration: making it internal is checked again in a session that analyzed it
		// public, not taken for an edit of bodies alone.
		var exposureCompiler = new Compiler("stdlib");
		exposureCompiler.update("Helper.hx", "class Helper { public function new() {} }");
		exposureCompiler.update("Main.hx",
			"class Api { public static function make():Helper return new Helper(); } function main():Int return Api.make() == null ? 1 : 0;");
		exposureCompiler.compile("Main");
		exposureCompiler.update("Helper.hx", "internal class Helper { public function new() {} }");
		var exposureReported = false;
		try
			exposureCompiler.compile("Main")
		catch (error:CompileError)
			exposureReported = error.diagnostic.code == "E1031";
		if (!exposureReported)
			throw "a session that analyzed a type public did not check it again once internal";
		println("PASS: making a type internal is a declaration change a session checks again");
		Frontend.compile('function read(value:Dynamic):Int { if ((value is String)) return value.byteLength(); return 0; } function convert(value:Dynamic):Int return Math.trunc(value); function main():Int return read("haxeon") + convert(42.5);');
		println("PASS: Dynamic type tests refine locals and Std.int accepts numeric Dynamic values");
		var nullObjectCompiler = new Compiler("stdlib");
		nullObjectCompiler.update("Main.hx",
			'function main():Int { var value = { optional: null }; value.optional; return 42; }');
		nullObjectCompiler.compile("Main");
		println("PASS: unconstrained null object fields retain a storable runtime representation");
		var conversionCompiler = new Compiler("stdlib");
		conversionCompiler.update("Value.hx", "abstract Value(Int) from Int to Int {}");
		conversionCompiler.update("Main.hx",
			"import Value; function read(value:Value):Int return value; function main():Int return read(42);");
		conversionCompiler.compile("Main");
		conversionCompiler.update("Value.hx", "abstract Value(Int) from Int {}");
		try {
			conversionCompiler.compile("Main");
			throw "Removing an abstract conversion did not retype its cross-module consumer";
		} catch (error:CompileError) {
			if (error.diagnostic.message != "Type mismatch for return: expected Int, got Value")
				throw error;
		}
		println("PASS: abstract conversion edits invalidate cross-module consumers");
		var genericNominalProgram = new Parser(new Lexer(new SourceFile("generic-nominals.hx",
			"interface Source<T> { function get():T; } class Box<T> { var value:T; public function new(value:T) { this.value = value; } public function get():T return value; } function consume(value:Box<Int>):Int return 42; function main():Int return 42;"))
			.tokenize()).parseProgram();
		var genericNominalModel = compiler.semantic.SemanticProgram.analyze(genericNominalProgram);
		var genericNominalType =
			genericNominalModel.declarations.resolve(genericNominalProgram.functions[0].arguments[0].type);
		switch genericNominalType {
			case compiler.types.Type.CompilerType.TInstance(Class, declaration, [compiler.types.Type.CompilerType.TInt])
				if (declaration.name == "Box"):
			default:
				throw "Generic nominal arguments were not preserved semantically";
		}
		println("PASS: generic class and interface arguments resolve semantically");
		Frontend.compile('interface Source<T> { function get():T; } class IntSource implements Source<Int> { public function new() {} public function get():Int return 42; } function consume<T>(source:Source<T>):T return source.get(); function main():Int return consume(new IntSource());');
		println("PASS: generic function arguments infer through implemented interfaces");
		expectCompileError("interface Source<T> { function get():T; } class TextSource implements Source<String> { public function new() {} public function get():String return \"no\"; } function consume(value:Source<Int>):Int return 42; function main():Int return consume(new TextSource());",
			'Type mismatch for argument 1 to "Main.consume": expected Source<Int>, got TextSource');
		var genericReloadCompiler = new Compiler("stdlib");
		genericReloadCompiler.livePatching = true;
		genericReloadCompiler.update("Main.hx",
			"class Box<T> { public function new() {} } function main():Int { var value:Box<Int> = new Box<Int>(); return 42; }");
		genericReloadCompiler.compile("Main");
		genericReloadCompiler.update("Main.hx",
			"class Box<T> { public function new() {} } function main():Int { var value:Box<String> = new Box<String>(); return 42; }");
		if (genericReloadCompiler.compile("Main").requiresReload)
			throw "Semantic-only generic argument change required runtime reload";
		println("PASS: erased generic argument edits remain hot-patch compatible");
		expectCompileError("function consume(value:Missing):Int { return 0; } function main():Int { return 0; }",
			'Unknown type "Missing"');
		expectCompileError("function consume(value:Missing<Int>):Int { return 0; } function main():Int { return 0; }",
			'Unknown type "Missing"');
		expectCompileError("typedef Loop = Loop; function main():Int { return 0; }",
			'Cyclic type alias involving "Loop"');
		expectCompileError("class Loop extends Loop { } function main():Int { return 0; }",
			'Cyclic class inheritance involving "Loop"');
		expectCompileError("class Loop<T> extends Loop<Array<T>> { } function main():Int { return 0; }",
			'Cyclic class inheritance involving "Loop"');
		expectCompileError("interface Root<T> {} interface Left extends Root<Int> {} interface Right extends Root<String> {} interface Diamond extends Left, Right {} function main():Int return 0;",
			'Conflicting inherited interface instantiations for "Root": Root<Int> and Root<String>');
		Frontend.compile("interface Root<T> {} interface Left<T> extends Root<T> {} interface Right<T> extends Root<T> {} interface Diamond<T> extends Left<T>, Right<T> {} function main():Int return 42;");
		var modularDiamond = new Compiler("stdlib");
		modularDiamond.update("Root.hx", "interface Root<T> { function value():T; }");
		modularDiamond.update("Left.hx", "import Root; interface Left<T> extends Root<T> {}");
		modularDiamond.update("Right.hx", "import Root; interface Right<T> extends Root<T> {}");
		modularDiamond.update("Main.hx",
			"import Left; import Right; interface Diamond<T> extends Left<T>, Right<T> {} class Value implements Diamond<Int> { public function new() {} public function value():Int return 42; } function main():Int return new Value().value();");
		modularDiamond.compile("Main");
		var modularDiamondBaseline = modularDiamond.exportIdentityState();
		modularDiamond.update("Right.hx", "import Root; interface Right<T> extends Root<String> {}");
		try {
			modularDiamond.compile("Main");
			throw "Cross-module conflicting generic diamond was accepted";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1020"
				|| error.diagnostic.message.utf8Bytes()
				.indexOf('Conflicting inherited interface instantiations for "Root"') < 0)
				throw error;
		}
		if (modularDiamond.exportIdentityState().compare(modularDiamondBaseline) != 0)
			throw "Rejected cross-module generic diamond changed committed compiler identity";
		Frontend.compile("class Parent { public function new() {} } class Child extends Parent { } function consume(value:Parent):Int { return 42; } function main():Int { return consume(new Child()); }");
		Frontend.compile("class Counter { public function new() { } function value():Int return 42; public function read():Int return value(); } function main():Int return new Counter().read();");
		Frontend.compile("class Counter { var value:Int = 40; public function new() { value += 2; } public function read():Int return value; } function main():Int return new Counter().read();");
		Frontend.compile("class Parent { public function new(value:Int) { } } class Child extends Parent { public function new() { super(42); } } function main():Int { var child = new Child(); return 42; }");
		Frontend.compile("typedef Score = Int; interface Rated { function rate(value:Score):Score; } class Item implements Rated { public function new() {} public function rate(value:Int):Int { return value; } } function main():Int { return new Item().rate(42); }");
		var semanticSignatureCompiler = new Compiler("stdlib");
		semanticSignatureCompiler.update("Main.hx",
			"typedef Score = Int; function consume(value:Score):Score { return value; } function main():Int { return consume(42); }");
		semanticSignatureCompiler.compile("Main");
		semanticSignatureCompiler.update("Main.hx",
			"typedef Score = Int; function consume(value:Int):Int { return value; } function main():Int { return consume(42); }");
		if (semanticSignatureCompiler.compile("Main").requiresReload)
			throw "Alias-equivalent function spelling changed the semantic ABI";
		var semanticFieldCompiler = new Compiler("stdlib");
		semanticFieldCompiler.update("Main.hx",
			"typedef Score = Int; class Item { public var score:Score = 0; } function main():Int { return 42; }");
		semanticFieldCompiler.compile("Main");
		semanticFieldCompiler.update("Main.hx",
			"typedef Score = Int; class Item { public var score:Int = 0; } function main():Int { return 42; }");
		if (semanticFieldCompiler.compile("Main").requiresReload)
			throw "Alias-equivalent field spelling changed the semantic layout";
		Frontend.compile("function main():Int { var value = 40; var read = () -> { var value = 2; return value; }; return read() + value; }");
		Frontend.compile("function main():Int { var value = 40; var outer = () -> { var inner = () -> { return value + 2; }; return inner(); }; return outer(); }");
		Frontend.compile("function main():Int { var left = 20, right:Int = 22; return left + right; }");
		Frontend.compile("function main():Int { var value:Int; if (true) value = 40; else value = 2; return value; }");
		Frontend.compile("function main():Int { var value:Int; switch (1) { case 1: value = 40; default: value = 2; } return value; }");
		Frontend.compile('function main():Int { var value:Int; try { value = 42; } catch (error:Dynamic) { throw "failed"; } return value; }');
		Frontend.compile('function read():String { var value:Null<String> = null; if (value == null) { try value = "ready" catch (error:Dynamic) return "failed"; } return value; } function main():Int return read().byteLength();');
		Frontend.compile('function fallback():Bool return false; function read(values:Array<String>):String { var value:Null<String> = null, other:Null<String> = null; for (candidate in values) if (candidate == "ready") { value = candidate; break; } if (value == null) { try value = "fallback" catch (error:Dynamic) { fallback(); return "failed"; } } return value; } function main():Int return read([]).byteLength();');
		Frontend.compile('function load():String return "fallback"; function fallback():Bool return false; function read(values:Array<String>):String { var value:Null<String> = null, other:Null<String> = null; for (candidate in values) if (candidate == "ready") { value = candidate; break; } if (value == null) { try value = load() catch (error:Dynamic) { fallback(); return "failed"; } } return value; } function main():Int return read([]).byteLength();');
		Frontend.compile('interface Reader { function read(path:String):String; } class Owner { public final reader:Reader; public function new(reader:Reader) this.reader = reader; public function run(paths:Array<String>):Int { var value:Null<String> = null, other:Null<String> = null; for (path in paths) if (path == "ready") { value = path; break; } if (value == null) { try value = reader.read("file") catch (error:Dynamic) { consume(error); return 0; } } return value.byteLength(); } function consume(value:Dynamic):Void {} } class Concrete implements Reader { public function new() {} public function read(path:String):String return path; } function main():Int return new Owner(new Concrete()).run([]);');
		expectUncheckedError('function load():String return "ready"; function consume(value:Dynamic):Void {} function main():Int { var value:Null<String> = null; if (value == null) { try value = load() catch (error:Dynamic) consume(error); } return value.length; }',
			'Field "length" requires an object');
		Frontend.compile('function main():Int { while (true) { var value:Int; try { value = 42; } catch (error:Dynamic) { break; } return value; } return 0; }');
		expectCompileError("package std; class Math { public static function answer():Int return 42; } function main():Int return Math.answer();",
			"Type name std.Math is redefined from module Main");
		Frontend.compile('class Constants { public static inline final ANSWER = 42; static inline final LABEL = "answer"; static final VALUES = new Array<Int>(0); } function main():Int return Constants.ANSWER;');
		Frontend.compile('typedef Pair = { final left:Int; final right:Int; }; function sum(pair:Pair):Int return pair.left + pair.right; function main():Int return sum({left: 20, right: 22});');
		Frontend.compile('typedef Entry = {name:String, ?count:Int}; function read(entry:Entry):String return entry.name; function main():Int return 0;');
		var genericAst = new Parser(new Lexer(new SourceFile("generic.hx",
			"function identity<T>(value:T):T return value;")).tokenize()).parseProgram();
		if (genericAst.functions[0].typeParameters == null || genericAst.functions[0].typeParameters.join(",") != "T")
			throw "Generic function type parameters were not preserved";
		expectParserError("function invalid<T,T>(value:T):T return value;", 'Duplicate type parameter "T"');
		Frontend.compile('function identity<T>(value:T):T return value; function first<T>(values:Array<T>):T return values[0]; function main():Int { var values = new Array<Int>(1); values[0] = 42; return identity(first(values)); }');
		Frontend.compile('class GenericMethods { public static function identity<T>(value:T):T return value; public static function answer():Int return identity(42); } function main():Int return GenericMethods.answer();');
		Frontend.compile('class GenericMethodStore { public function new() {} } class GenericMethodBox<T> { public var value:T; public function new(store:GenericMethodStore, value:T) this.value = value; } class GenericMethodFactory { public static function make<T>(store:GenericMethodStore, value:T):GenericMethodBox<T> return new GenericMethodBox<T>(store, value); } function main():Int return GenericMethodFactory.make(new GenericMethodStore(), 42).value;');
		Frontend.compile('class GenericProperty<T> { var stored:T; public var value(get, never):T; public function new(value:T) this.stored = value; public function update(value:T):Void this.stored = value; function get_value():T return stored; } function main():Int { var box:GenericProperty<Int> = new GenericProperty<Int>(42); box.update(43); return box.value; }');
		Frontend.compile('class RepresentationBox<T> { var value:T; public var ready(get, never):Bool; public function new(value:T) this.value = value; function get_ready():Bool return true; public function generic():T return value; } function main():Int { var box:RepresentationBox<Int> = new RepresentationBox<Int>(42); return box.ready ? box.generic() : 0; }');
		Frontend.compile('class RepresentationBase<T> { var value:T; public function new(value:T, label:String, enabled:Bool) { this.value = value; } public function ready():Bool return true; public function generic():T return value; } class RepresentationDerived extends RepresentationBase<Int> { public function new(value:Int) super(value, "ready", true); public function inherited():Int return generic(); } function main():Int { var value = new RepresentationDerived(42); return value.ready() ? value.inherited() : 0; }');
		Frontend.compile('interface RepresentationReader<T> { function read():T; } class RepresentationReaderImpl implements RepresentationReader<Int> { public function new() {} public function read():Int return 42; } function readValue(reader:RepresentationReader<Int>):Int return reader.read(); function main():Int return readValue(new RepresentationReaderImpl());');
		Frontend.compile('class NullableRepresentation<T> { var value:Null<T>; public function new(value:Null<T>) this.value = value; public function read():Null<T> return value; } function main():Int { var box:NullableRepresentation<Int> = new NullableRepresentation<Int>(null); var value:Null<Int> = box.read(); return value == null ? 42 : 0; }');
		Frontend.compile('abstract NestedRepresentation<T>(T) { public function new(value:T) this = value; public function unwrap():T return this; } function makeNested<T>(value:T):NestedRepresentation<T> return new NestedRepresentation<T>(value); function main():Int { var value:NestedRepresentation<Int> = makeNested(42); return 42; }');
		var representationProgram = new Parser(new Lexer(new SourceFile("representation-service.hx",
			'interface RepresentationProbeReader<T> { function read():T; } class RepresentationProbeReaderImpl implements RepresentationProbeReader<Int> { public function new() {} public function read():Int return 42; } class RepresentationProbe<T> { var value:T; public var ready(get, never):Bool; public var genericProperty(get, never):T; public var nullable(get, never):Null<T>; public function new(value:T) this.value = value; function get_ready():Bool return true; function get_genericProperty():T return value; function get_nullable():Null<T> return value; public function generic():T return value; } function inspect(value:RepresentationProbe<Int>):Int return value.generic(); function inspectReader(value:RepresentationProbeReader<Int>):Int return value.read(); function main():Int return inspect(new RepresentationProbe<Int>(42));'))
			.tokenize()).parseProgram(),
			representationModel = compiler.semantic.SemanticProgram.analyze(representationProgram),
			representationSession = new TypingSession(null, null);
		representationSession.bindSemantic(representationModel);
		representationSession.bindNominalDeclarations();
		var probeType = representationModel.declarations.resolve(representationProgram.functions[0].arguments[0].type),
			readerType = representationModel.declarations.resolve(representationProgram.functions[1].arguments[0].type),
			genericMethod = representationModel.signatures.get("RepresentationProbe.generic"),
			readyMethod = representationModel.signatures.get("RepresentationProbe.get_ready"),
			propertyMethod = representationModel.signatures.get("RepresentationProbe.get_genericProperty"),
			nullableMethod = representationModel.signatures.get("RepresentationProbe.get_nullable"),
			constructor = representationModel.signatures.get("RepresentationProbe.new"),
			readerMethod = representationModel.signatures.get("RepresentationProbeReader.read");
		if (genericMethod == null || readyMethod == null || propertyMethod == null || nullableMethod == null
			|| constructor == null || readerMethod == null)
			throw "Representation service fixture methods were not indexed";
		var genericResult = representationSession.representation.resolveMethodResult(probeType, "RepresentationProbe",
			genericMethod),
			readyResult = representationSession.representation.resolveMethodResult(probeType, "RepresentationProbe",
				readyMethod),
			propertyResult = representationSession.representation.resolveMethodResult(probeType, "RepresentationProbe",
				propertyMethod),
			nullableResult = representationSession.representation.resolveMethodResult(probeType, "RepresentationProbe",
				nullableMethod),
			readerResult = representationSession.representation.resolveMethodResult(readerType,
				"RepresentationProbeReader", readerMethod),
			constructorArgument = representationSession.representation.resolveMethodArgument(probeType,
				"RepresentationProbe", constructor.arguments[0]),
			fieldResult = representationSession.representation.resolveField(probeType, "value",
				representationProgram.classes[0].span);
		if (genericResult.semantic != compiler.types.Type.CompilerType.TInt
			|| genericResult.physical != compiler.types.Type.CompilerType.TDynamic
			|| readyResult.semantic != compiler.types.Type.CompilerType.TBool
			|| readyResult.physical != compiler.types.Type.CompilerType.TBool
			|| propertyResult.semantic != compiler.types.Type.CompilerType.TInt
			|| propertyResult.physical != compiler.types.Type.CompilerType.TDynamic
			|| !compiler.types.TypeRelations.equals(nullableResult.semantic,
			compiler.types.Type.CompilerType.TNullable(compiler.types.Type.CompilerType.TInt))
			|| !compiler.types.TypeRelations.equals(nullableResult.physical,
			compiler.types.Type.CompilerType.TNullable(compiler.types.Type.CompilerType.TDynamic))
			|| readerResult.semantic != compiler.types.Type.CompilerType.TInt
			|| readerResult.physical != compiler.types.Type.CompilerType.TInt
			|| constructorArgument.semantic != compiler.types.Type.CompilerType.TInt
			|| constructorArgument.physical != compiler.types.Type.CompilerType.TDynamic
			|| fieldResult.semantic != compiler.types.Type.CompilerType.TInt
			|| fieldResult.physical != compiler.types.Type.CompilerType.TDynamic)
			throw "Representation service did not preserve semantic and physical type pairs";
		println("PASS: semantic and physical generic representation matrix");
		var genericAbiSource =
			'function identity<T>(value:T):T return value; function main():Int { var text:String = identity("text"); return identity(42); }',
			genericAbiProgramFile = new SourceFile("generic-abi.hx", genericAbiSource),
			genericAbiTyped = typeSource(genericAbiProgramFile),
			genericAbiMains = [for (fn in genericAbiTyped.functions) if (fn.name == "Main.main") fn];
		if (genericAbiMains.length != 1)
			throw "Generic ABI fixture did not produce one main function";
		var genericAbiExpressions:Array<TypedExpression> = [];
		var genericAbiMainBody = genericAbiMains[0].body;
		if (genericAbiMainBody != null)
			for (statement in genericAbiMainBody.decode())
				switch statement {
					case TVar(_, initializer, _), TReturn(initializer, _):
						genericAbiExpressions.push(initializer);
					default:
				}
		if (genericAbiExpressions.length != 2)
			throw "Generic ABI fixture did not preserve both call expressions";
		var textPhysical:Null<TypedExpression> = switch genericAbiExpressions[0].expression {
			case TAbiCast(inner): inner;
			default: null;
		};
		if (textPhysical == null
			|| genericAbiExpressions[0].type != compiler.types.Type.CompilerType.TString
			|| textPhysical.type != compiler.types.Type.CompilerType.TDynamic)
			throw "Typed AST did not preserve the generic call semantic/physical result boundary";
		switch textPhysical.expression {
			case TCall(_,
				arguments) if (arguments.length == 1 && arguments[0].type == compiler.types.Type.CompilerType.TDynamic):
			default:
				throw "Typed AST did not adapt the generic call argument to its physical representation";
		}
		if (genericAbiExpressions[1].type != compiler.types.Type.CompilerType.TInt)
			throw "Typed AST changed the concrete generic call result representation";
		switch genericAbiExpressions[1].expression {
			case TCall(_,
				arguments) if (arguments.length == 1 && arguments[0].type == compiler.types.Type.CompilerType.TInt):
			default:
				throw "Typed AST did not preserve the concrete generic call argument representation";
		}
		var genericAbiCompiler = new Compiler("stdlib");
		genericAbiCompiler.update("Main.hx", genericAbiSource);
		// This test reads the calls in the IR, which the inliner would remove.
		genericAbiCompiler.options = new CompileOptions({inlining: false});
		var genericAbiBuild = genericAbiCompiler.compile("Main"),
			dynamicIdentity:Null<IrFunction> = null,
			intIdentity:Null<IrFunction> = null,
			genericAbiMain:Null<IrFunction> = null;
		for (fn in genericAbiBuild.ir.functions) {
			if (fn.name == "Main.main")
				genericAbiMain = fn;
			if (fn.name.utf8Bytes().indexOf("$generic:Main.identity") == 0)
				if (fn.arguments.length == 1 && fn.arguments[0].type == IrType.Dyn && fn.result == IrType.Dyn)
					dynamicIdentity = fn;
				else if (fn.arguments.length == 1 && fn.arguments[0].type == IrType.I32 && fn.result == IrType.I32)
					intIdentity = fn;
		}
		if (dynamicIdentity == null || intIdentity == null || genericAbiMain == null)
			throw "IR did not preserve distinct generic function ABI specializations: " + [
				for (fn in genericAbiBuild.ir.functions)
					fn.name + " (" + fn.arguments.length + "," + fn.result + ")"
			].join("; ");
		var dynamicCallFound = false, intCallFound = false;
		var genericAbiBody = genericAbiMain.body;
		for (row in IrRows.of(genericAbiMain, IrOpcode.Call))
			if (genericAbiBody.symbol(row).name.utf8Bytes().indexOf("$generic:Main.identity") == 0
				&& genericAbiBody.operandCount(row) == 1) {
				var output = genericAbiBody.valueType(genericAbiBody.output(row)),
					argument = genericAbiBody.valueType(genericAbiBody.operand(row, 0));
				if (output == IrType.Dyn && argument == IrType.Dyn)
					dynamicCallFound = true;
				if (output == IrType.I32 && argument == IrType.I32)
					intCallFound = true;
			}
		if (!dynamicCallFound || !intCallFound)
			throw "IR call operands did not match their generic specialization ABI types";
		println("PASS: generic function typed AST and IR ABI representations");
		var shapedGenericProgramFile = new SourceFile("generic-shapes.hx",
			'class Box { public function new() {} } function identity<T>(value:T):T return value; function main():Int { identity("text"); identity(new Box()); return identity(42); }'),
			shapedGeneric = typeSource(shapedGenericProgramFile),
			identityBodies = [
				for (fn in shapedGeneric.functions)
					if (fn.origin == Frontend.functionName("identity")
					&& fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization) fn
			];
		if (identityBodies.length != 2)
			throw "Generic reference instantiations did not share one representation body";
		var identityShapes = [
			for (fn in identityBodies)
				SemanticSignature.type(Needed.present(fn.typeArguments, "fn.typeArguments")[0])
		];
		std.Comparison.sort(identityShapes);
		if (identityShapes.join(",") != "Dynamic,Int")
			throw "Generic bodies were not partitioned by runtime representation";
		var layoutGenericProgramFile = new SourceFile("generic-layout.hx",
			"function first<T>(values:Array<T>):T return values[0]; function main():Int { var values = new Array<Int>(1); values[0] = 42; return first(values); }"),
			layoutGeneric = typeSource(layoutGenericProgramFile);
		if ([for (fn in layoutGeneric.functions) if (fn.origin == Frontend.functionName("first")
			&& fn.name.utf8Bytes().indexOf("[layout]") >= 0) fn].length == 0)
			throw "Nested generic representation did not select the layout policy";
		var incrementalGeneric = new Compiler("stdlib");
		incrementalGeneric.livePatching = true;
		incrementalGeneric.update("Main.hx",
			'class Box {} function identity<T>(value:T):T return value; function main():Int { identity("text"); return 42; }');
		var firstGenericBuild = incrementalGeneric.compile("Main"),
			firstGenericBodies = [
				for (fn in firstGenericBuild.ir.functions)
					if (fn.name.startsWith("$generic:")) fn.name
			];
		incrementalGeneric.update("Main.hx",
			'class Box { public function new() {} } function identity<T>(value:T):T return value; function main():Int { identity(new Box()); return 42; }');
		var sharedShapeBuild = incrementalGeneric.compile("Main"),
			sharedGenericBodies = [
				for (fn in sharedShapeBuild.ir.functions)
					if (fn.name.startsWith("$generic:")) fn.name
			];
		std.Comparison.sort(firstGenericBodies);
		std.Comparison.sort(sharedGenericBodies);
		if (sharedShapeBuild.requiresReload || firstGenericBodies.join(",") != sharedGenericBodies.join(","))
			throw "Equivalent generic reference shapes did not preserve incremental identity";
		var specializationRegistry = new GenericSpecializationRegistry(),
			initialSpecialization = specializationRegistry.request("identity",
				[compiler.types.Type.CompilerType.TDynamic]),
			restoredRegistry = new GenericSpecializationRegistry(specializationRegistry.exportState()),
			restoredSpecialization = restoredRegistry.request("identity", [compiler.types.Type.CompilerType.TDynamic]);
		if (!initialSpecialization.isNew || restoredSpecialization.isNew
			|| restoredSpecialization.name != initialSpecialization.name)
			throw "Generic specialization identity did not survive registry persistence";
		// The program's generic bodies include the standard library's (HashMap's members, named "[layout,layout]"), which sort first.
		if (initialSpecialization.name.utf8Bytes().indexOf("[legacy]") < 0
			|| !firstGenericBodies.any(name -> name.startsWith("$generic:Main.identity[shape]")))
			throw "Generic specialization policy was not encoded in stable identity";
		var corruptSpecializations = new std.bytes.BytesWriter();
		corruptSpecializations.writeString("GSR");
		corruptSpecializations.writeUInt8(1);
		corruptSpecializations.writeInt32(2);
		for (key in ["first", "second"]) {
			var keyBytes = std.bytes.Bytes.ofString(key),
				nameBytes = std.bytes.Bytes.ofString("collision");
			corruptSpecializations.writeInt32(keyBytes.length);
			corruptSpecializations.writeBytes(keyBytes);
			corruptSpecializations.writeInt32(nameBytes.length);
			corruptSpecializations.writeBytes(nameBytes);
		}
		try {
			new GenericSpecializationRegistry(corruptSpecializations.toBytes());
			throw "Generic specialization registry accepted colliding restored names";
		} catch (error:InternalError) {
			if (error.message != "Generic specialization name collision")
				throw error;
		}
		var resumedGeneric = new Compiler("stdlib", incrementalGeneric.exportIdentityState());
		resumedGeneric.update("Main.hx",
			'class Box { public function new() {} } function identity<T>(value:T):T return value; function main():Int { identity(new Box()); return 42; }');
		var resumedGenericBuild = resumedGeneric.compile("Main"),
			resumedGenericBodies = [
				for (fn in resumedGenericBuild.ir.functions)
					if (fn.name.startsWith("$generic:")) fn.name
			];
		std.Comparison.sort(resumedGenericBodies);
		if (resumedGenericBuild.requiresReload || resumedGenericBodies.join(",") != sharedGenericBodies.join(","))
			throw "Generic specialization identity did not survive compiler restart";
		var pruningCompiler = new Compiler("stdlib");
		pruningCompiler.update("Library.hx",
			"class Library { public static function identity<T>(value:T):T return value; }");
		pruningCompiler.update("Main.hx", "import Library; function main():Int return Library.identity(42);");
		pruningCompiler.compile("Main");
		pruningCompiler.update("Main.hx", "function main():Int return 42;");
		var prunedBuild = pruningCompiler.compile("Main");
		for (fn in prunedBuild.ir.functions)
			if (fn.name.startsWith("$generic:") && fn.name.utf8Bytes().indexOf("identity") >= 0)
				throw "Unreachable module retained a stale generic specialization";
		println("PASS: generic specialization identity survives compiler restart");
		Frontend.compile('enum Value<T> { Value(value:T); } function intValue(value:Value<Int>):Int return switch value { case Value(item): item; }; function stringValue(value:Value<String>):String return switch value { case Value(item): item; }; function main():Int return intValue(Value(40)) + stringValue(Value("ok")).byteLength();');
		expectCompileError('function choose<T>(left:T, right:T):T return left; function main():Int return choose(42, "wrong");',
			'Conflicting types inferred for generic parameter "T"');
		expectCompileError('typedef Invalid = { value:Int; value:String; }; function main():Int return 0;',
			'Duplicate anonymous field "value"');
		expectCompileError('typedef Pair = {left:Int, right:Int}; function consume(pair:Pair):Int return pair.left; function main():Int return consume({left: 42});',
			'Missing object field "right"');
		Frontend.compile("function main():Int { var convert:(Int) -> Dynamic = (value:Int) -> { return value; }; convert(42); return 42; }");
		Frontend.compile("function main():Int { var convert:(Int) -> Int = (value) -> { return value; }; return convert(42); }");
		expectUncheckedError("class Box { public function new() {} public var value:Int; } function main():Int { var box:Null<Box> = new Box(); var clear = () -> { box = null; }; if (box != null) { clear(); return box.value; } return 0; }",
			'Field "value" requires an object: "box" is assigned by a closure, so a call that may run an escaped closure clears its null check. Copy the checked value into a local ("var copy = value; if (copy != null) ...") and use the copy.');
		expectUncheckedError("class Box { public function new() {} public var value:Int; } function main():Int { var box:Null<Box> = new Box(); if (box != null) { box = null; return box.value; } return 0; }",
			'Field "value" requires an object');
		var captureProgramFile = new SourceFile("capture.hx",
			"function main():Int { var value = 40; var read = () -> { return value + 2; }; return read(); }"),
			captureTyped = typeSource(captureProgramFile),
			captureEnvironments = sourceEnvironments(captureTyped),
			captureObjects = compiler.ir.pipeline.IrProgramAssembler.objectsFrom(IrGenerator.forProgram(captureTyped),
				captureTyped);
		if (sourceClasses(captureTyped).length != 0 || captureEnvironments.length != 1)
			throw "Semantic typing manufactured a runtime helper class";
		if ([for (object in captureObjects) object.name].indexOf(captureEnvironments[0].name) < 0)
			throw "Lowering did not materialize the capture environment";
		var exceptionStorage = typeSource(new SourceFile("exception-storage.hx",
			"function main():Int { var value = 1; try { value = 42; throw \"stop\"; } catch (error:String) { return value; } }"));
		var exceptionCells = sourceStorage(exceptionStorage);
		if (exceptionCells.length != 1
			|| exceptionCells[0].kind != compiler.types.TypedAst.CellStorageKind.ExceptionEdge)
			throw "Exception-edge storage was confused with mutable capture storage";
		println("PASS: declaration resolution rejects unknown types and cycles and resolves semantic signatures");
		var classProgramFile = new SourceFile("Box.hx",
			"package demo; class Box { public final value:Int; public var offset(get, never):Int; public function new(value:Int) { this.value = value; } public function get():Int { return 42; } function get_offset():Int { return value; } } function main():Int { return 42; }"),
			classProgram = parseFile(classProgramFile);
		if (classProgram.classes.length != 1
			|| classProgram.classes[0].fields[0].name != "value"
			|| classProgram.classes[0].fields[1].readAccess != compiler.syntax.Ast.AstFieldAccess.GetAccess
			|| classProgram.classes[0].fields[1].writeAccess != compiler.syntax.Ast.AstFieldAccess.NeverAccess
			|| classProgram.classes[0].methods.length != 3
			|| classProgram.classes[0].methods[0].name != "new")
			throw "Minimal class declarations were not preserved in the AST";
		var typedClass = typeSource(classProgramFile), typedBox = sourceClass(typedClass, "demo.Box");
		if (sourceClasses(typedClass).length != 1
			|| typedBox.fields[0].type != compiler.types.Type.CompilerType.TInt
			|| typedBox.fields[1].readAccess != compiler.syntax.Ast.AstFieldAccess.GetAccess
			|| typedBox.methods[1].result != compiler.types.Type.CompilerType.TInt)
			throw "Minimal class declarations were not type checked";
		var libraryProgramFile = new SourceFile("Library.hx",
			"class LibraryBox { public function get():Int { return 42; } } function helper(value:Int):Int { return value; }");
		var typedLibrary = typeSource(libraryProgramFile, true),
			hasHelper = false;
		for (fn in typedLibrary.functions)
			if (fn.name == Frontend.functionName("helper"))
				hasHelper = true;
		if (sourceClasses(typedLibrary).length != 1 || !hasHelper)
			throw "Library modules were not type checked without an executable main";
		var interfaceSource =
			"interface Plugin { function activate():Void; function score(value:Int):Int; } class SearchPlugin implements Plugin { public function new() {} public function activate():Void { } public function score(value:Int):Int { return value; } } function consume(plugin:Plugin):Int { plugin.activate(); return plugin.score(42); } function main():Int { var plugin:Plugin = new SearchPlugin(); return consume(plugin); }",
			interfaceProgram =
				parseFile(new SourceFile("Plugin.hx", interfaceSource));
		if (interfaceProgram.interfaces.length != 1
			|| compiler.semantic.ModuleCanonicalizer.astTypeName(interfaceProgram.classes[0].interfaces[0]) != "Plugin")
			throw "Interface declarations were not preserved in the AST";
		var interfaceTyped = typeSource(new SourceFile("Plugin.hx", interfaceSource));
		if (sourceClass(interfaceTyped, "SearchPlugin").interfaces.length != 1)
			throw "Class interface contracts were not retained in the typed AST";
		expectCompileError("interface Plugin { function activate():Void; } class Missing implements Plugin { } function main():Int { return 0; }",
			'Class "Missing" does not implement "Plugin.activate"');
		var interfaceCompiler = new Compiler("stdlib"),
			interfaceV1 =
				"interface Plugin { function score(value:Int):Int; } class SearchPlugin implements Plugin { public function new() {} public function score(value:Int):Int { return value; } } function consume(plugin:Plugin):Int { return plugin.score(42); } function main():Int { return consume(new SearchPlugin()); }";
		interfaceCompiler.update("Main.hx", interfaceV1);
		interfaceCompiler.compile("Main");
		interfaceCompiler.update("Main.hx",
			"interface Plugin { function changed(value:Int):Int; } class SearchPlugin implements Plugin { public function score(value:Int):Int { return value; } } function main():Int { return 0; }");
		try {
			interfaceCompiler.compile("Main");
			throw "incompatible interface edit was accepted";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1007")
				throw error;
		}
		interfaceCompiler.update("Main.hx", interfaceV1);
		if (interfaceCompiler.compile("Main").requiresReload)
			throw "Restoring an unpublished invalid interface contract required reload";
		var importedEnumCompiler = new Compiler("stdlib");
		importedEnumCompiler.update("Kinds.hx", "enum Choice { Bytes(value:Int); Empty; }");
		importedEnumCompiler.update("Data.hx", "class Bytes { public function new() {} }");
		importedEnumCompiler.update("Main.hx",
			"import Kinds.Choice; import Data.Bytes; function consume(value:Bytes):Int return 0; function main():Int { var payload:Bytes = new Bytes(); var choice:Choice = Bytes(42); return consume(payload) + switch choice { case Bytes(value): value; case Empty: 0; }; }");
		importedEnumCompiler.compile("Main");
		var ambiguousConstructorCompiler = new Compiler("stdlib");
		ambiguousConstructorCompiler.update("First.hx", "enum FirstChoice { Same(value:Int); }");
		ambiguousConstructorCompiler.update("Second.hx", "enum SecondChoice { Same(value:String); }");
		ambiguousConstructorCompiler.update("Main.hx",
			"import First.FirstChoice; import Second.SecondChoice; function main():Int { var first:FirstChoice = Same(42); var second:SecondChoice = Same(\"value\"); return switch first { case Same(value): value; }; }");
		ambiguousConstructorCompiler.compile("Main");
		var staticClass =
			Frontend.compile("class Calc { public static function add(a:Int, b:Int):Int { return a + b; } } function main():Int { return Calc.add(20, 22); }");
		var foundStatic = false;
		for (fn in staticClass.functions)
			if (fn.name == "Calc.add")
				foundStatic = true;
		if (!foundStatic)
			throw "Static class method was not lowered as a callable function";
		Frontend.compile("class Box { public function new() {} public function get():Int { return 42; } } class Holder { public static var box:Box = new Box(); public static function read():Int { return box.get(); } } function main():Int { return Holder.read(); }");
		println("PASS: static object fields retain receiver types for instance calls");
		var objectCode = new HlCode();
		objectCode.ints = [42];
		objectCode.strings = ["Box", "value"];
		objectCode.types = [
			Simple(HlType.Void), Simple(HlType.I32),
			compiler.backend.hl.HlCode.HlTypeDef.Object(0, -1, 0, [{
				name: 1,
				type: 1
			}], [], [], -1, []), Function([], 1)
		];
		objectCode.functions = [new HlFunction(3, 0, [1], [LoadInt(0, 0), Return(0)])];
		objectCode.entryPoint = 0;
		if (HlWriter.encode(objectCode).length == 0)
			throw "HashLink object type did not serialize";
		var incrementalClass = new Compiler("stdlib");
		incrementalClass.livePatching = true;
		incrementalClass.update("Main.hx",
			"class Arith { public static function add(a:Int, b:Int):Int { return a + b; } } function main():Int { return Arith.add(20, 22); }");
		var incrementalResult = incrementalClass.compile("Main");
		if (!BackendArtifacts.hashLink(incrementalResult.artifact).functionIndices.exists("Arith.add")
			|| incrementalResult.retyped.indexOf("Arith.add") < 0 || incrementalResult.retyped.indexOf("Main.main") < 0)
			throw "Incremental compiler did not retain the static class method as a function";
		println("PASS: class fields, methods, and constructors parse as nominal declarations");
		println("PASS: typer rejects invalid names, calls, conditions, and return paths");

		try {
			Frontend.compileFile(new SourceFile("broken.hx", "function main():Int { return #; }"));
			throw "compiler accepted invalid character";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E0001" || error.diagnostic.span.file.path != "broken.hx"
				|| error.diagnostic.span.start != 29)
				throw "structured source diagnostic has the wrong code or span";
		}
		println("PASS: syntax diagnostics retain file-aware source spans");
	}

	static function baseControlFlowModule():HlCode {
		var code = new HlCode();
		code.types = [Simple(HlType.Void), Simple(HlType.I32), Function([], 1)];
		code.entryPoint = 0;
		return code;
	}

	static function expectError(code:HlCode, expected:String):Void {
		try {
			HlWriter.encode(code);
			throw 'writer accepted invalid module; expected "$expected"';
		} catch (error:InternalError) {
			if (error.message != expected)
				throw error;
		}
	}

	/** With `modules`, `source` is module Main of a build with the standard library, whose own modules are in reach. */
	/**
	 * Compiles `imports` over two modules that both declare `X`, and requires that `X` is the one in package `winner`, or with
	 * an empty `winner` that using `X` reports it as ambiguous.
	 */
	static function importedNameCase(imports:String, winner:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("a/A.hx", "package a; class A {} class X { public static function fromA():Int return 1; }");
		compiler.update("b/B.hx", "package b; class B {} class X { public static function fromB():Int return 2; }");
		if (winner == "") {
			compiler.update("Main.hx", '$imports\nfunction main():Int return X.fromA();');
			try {
				compiler.compile("Main");
				throw '$imports: X is not reported as ambiguous';
			} catch (error:CompileError) {
				var expected = 'Type name "X" is ambiguous: imports bring in both ';
				if ((error.diagnostic.code:String) != "E1029"
					|| !error.diagnostic.message.startsWith(expected))
					throw '$imports: expected the ambiguity, got ${error.diagnostic.format()}';
			}
			return;
		}
		var other = winner == "a" ? "fromB" : "fromA";
		compiler.update("Main.hx", '$imports\nfunction main():Int return X.from${winner.toUpperCase()}();');
		compiler.compile("Main");
		compiler.update("Main.hx", '$imports\nfunction main():Int return X.$other();');
		try {
			compiler.compile("Main");
			throw '$imports: X is not the one in package $winner';
		} catch (_:CompileError) {}
	}

	/**
	 * `expectCompileError` with null safety off, for an error strict null safety reports first in its own words: the typer's
	 * explanation of a nullable receiver or callee (NullSafety.checkReceiverId), which code outside null safety sees, and the
	 * wire-schema errors of records whose fields have no initializer.
	 */
	static function expectUncheckedError(source:String, expected:String):Void {
		try {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
			compiler.update("Main.hx", source);
			compiler.compile("Main");
			throw 'compiler accepted invalid source; expected "$expected"';
		} catch (error:CompileError) {
			if (error.diagnostic.message != expected)
				throw error;
		}
	}

	static function expectCompileError(source:String, expected:String, modules = false):Void {
		try {
			if (modules) {
				var compiler = new Compiler("stdlib");
				compiler.update("Main.hx", source);
				compiler.compile("Main");
			} else
				Frontend.compile(source);
			throw 'compiler accepted invalid source; expected "$expected"';
		} catch (error:CompileError) {
			if (error.diagnostic.message != expected)
				throw error;
		}
	}

	/**
	 * Purity and no-return are computed over the whole program, but typed bodies are cached
	 * between incremental compiles. An edit that only changes a callee's purity or no-return
	 * answer (not its own caller's source) must still retype every caller that relied on the
	 * old answer, on the very next `compile` call.
	 */
	static function expectDependentAnswerInvalidated(initial:Array<{path:String, source:String}>, edit:{
		path:String,
		source:String
	}, expectedSubstring:String,
			label:String):Void {
		var compiler = new Compiler("stdlib");
		for (module in initial)
			compiler.update(module.path, module.source);
		compiler.compile("Main");
		compiler.update(edit.path, edit.source);
		try {
			compiler.compile("Main");
			throw 'Incremental recompile after $label accepted a caller whose narrowing should have been invalidated';
		} catch (error:CompileError) {
			if (error.diagnostic.message.utf8Bytes().indexOf(expectedSubstring) < 0)
				throw 'Incremental recompile after $label produced "${error.diagnostic.message}", expected it to mention "$expectedSubstring"';
		}
	}

	static function expectParserError(source:String, expected:String):Void {
		try {
			new Parser(new Lexer(new SourceFile("invalid.hx", source)).tokenize()).parseProgram();
			throw 'parser accepted invalid source; expected "$expected"';
		} catch (error:CompileError) {
			if (error.diagnostic.message != expected)
				throw error;
		}
	}

	static function expectBuilderError(build:IrBuilder->Void, expected:String):Void {
		try {
			var builder = new IrBuilder(new IrBuilderScratch());
			build(builder);
			builder.finish("invalid", Void, Ordinary);
			throw 'the builder with locals accepted an invalid function; expected "$expected"';
		} catch (error:InternalError) {
			if (error.message != expected)
				throw error;
		}
	}

	static function expectIrError(program:IrProgram, expected:String):Void {
		try {
			compiler.ir.IrVerifier.verify(program);
			throw 'IR verifier accepted invalid program; expected "$expected"';
		} catch (error:InternalError) {
			if (error.message != expected)
				throw error;
		}
	}

	static function expectIdentityError(state:HaxeBytes, expected:String):Void {
		try {
			new Compiler("stdlib", state);
			throw 'compiler accepted invalid identity state; expected "$expected"';
		} catch (error:InternalError) {
			if (error.message != expected)
				throw error;
		}
	}

	static function expectStringError(action:Void->Void, expected:String):Void {
		try {
			action();
			throw 'operation succeeded; expected "$expected"';
		} catch (error:InternalError) {
			if (error.message != expected)
				throw error;
		}
	}

	static function decodeIndex(input:std.bytes.BytesReader):Int {
		var first = input.readUInt8();
		if ((first & 0x80) == 0)
			return first & 0x7F;
		if ((first & 0x40) == 0) {
			var value = input.readUInt8() | ((first & 31) << 8);
			return (first & 0x20) == 0 ? value : -value;
		}
		var value = ((first & 31) << 24) | (input.readUInt8() << 16) | (input.readUInt8() << 8) | input.readUInt8();
		return (first & 0x20) == 0 ? value : -value;
	}

	static function parseFile(file:SourceFile):compiler.syntax.Ast.AstProgram
		return new Parser(new Lexer(file).tokenize()).parseProgram();

	/** `file` typed as a build types it, with the standard library (`Frontend.typeFile`); a `library` declares no `main`. */
	static function typeSource(file:SourceFile, library = false):compiler.types.TypedAst.TypedProgram
		return Frontend.typeFile(file, Frontend.DEFAULT_TARGET, library);

	/** What the standard library alone gives a typed program: what any test source's program has beside its own. */
	static var standardOnly:Null<compiler.types.TypedAst.TypedProgram>;

	static function standardProgram():compiler.types.TypedAst.TypedProgram {
		var typed = standardOnly;
		if (typed == null)
			standardOnly = typed = Frontend.type("function main():Int return 0;");
		return typed;
	}

	/** The class `name` of a typed test source. */
	static function sourceClass(typed:compiler.types.TypedAst.TypedProgram,
			name:String):compiler.types.TypedAst.TypedClass {
		for (declaration in typed.classes)
			if (declaration.name == name)
				return declaration;
		throw 'The typed program has no class "$name"';
	}

	/** The function `name` a typed test source declares at its top. */
	static function sourceFunction(typed:compiler.types.TypedAst.TypedProgram,
			name:String):compiler.types.TypedAst.TypedFunction {
		var qualified = Frontend.functionName(name);
		for (fn in typed.functions)
			if (fn.name == qualified)
				return fn;
		throw 'The typed program has no function "$qualified"';
	}

	/** The classes a typed test source has beyond the standard library's. */
	static function sourceClasses(typed:compiler.types.TypedAst.TypedProgram):Array<compiler.types.TypedAst.TypedClass> {
		var standard = [for (declaration in standardProgram().classes) declaration.name => true];
		return [for (declaration in typed.classes) if (!standard.exists(declaration.name)) declaration];
	}

	/** The closure environments a typed test source has beyond the standard library's. */
	static function sourceEnvironments(typed:compiler.types.TypedAst.TypedProgram):Array<compiler.types.TypedAst.TypedEnvironmentRequirement> {
		var standard = [for (environment in standardProgram().closurePlan.environments) environment.name => true];
		return [for (environment in typed.closurePlan.environments) if (!standard.exists(environment.name))
			environment];
	}

	/** The cells a typed test source stores captured or exception-edge locals in, beyond the standard library's. */
	static function sourceStorage(typed:compiler.types.TypedAst.TypedProgram):Array<compiler.types.TypedAst.TypedStorageRequirement> {
		var standard = [for (cell in standardProgram().closurePlan.storage) cell.name => true];
		return [for (cell in typed.closurePlan.storage) if (!standard.exists(cell.name)) cell];
	}
}
