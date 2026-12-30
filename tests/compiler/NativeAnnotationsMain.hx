using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DynamicJson;
import compiler.core.Source.SourceFile;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.NativeTypeDescriptorCodec;
import platform.HostFiles;
import platform.HostSystem;
import std.process.Environment;

class NativeAnnotationsMain {
	static function main():Void {
		var source = "@:annotation struct Range { public var min:Float; public var max:Float; } "
			+ "@:annotation enum abstract Replicate(Int) { var all = 1; var owner = 2; } "
			+ "@:annotation struct Options { public var label:String; public var enabled:Bool; public var parent:Null<Int>; public var count:Int; } "
			+ "@:Range(0.25, 1.0) struct Position { @:Replicate(owner) public var flags:Int; } "
			+ "@:Options(\"server\", true, null, -2) struct Config { public var id:Int; }",
			typed = Frontend.typeFile(new SourceFile("NativeAnnotations.hx", source), Frontend.DEFAULT_TARGET, true),
			position = requireDescriptor(typed.nativeTypeDescriptors, "Position"),
			range = position.annotationValues[0],
			replicate = position.fields[0].annotationValues[0],
			options = requireDescriptor(typed.nativeTypeDescriptors, "Config").annotationValues[0];
		expect(range.name == "Range" && range.arguments.length == 2,
			"struct annotation values must use their declared fields");
		expect(range.arguments[0].name == "min"
			&& range.arguments[0].type == "Float"
			&& runtime.EnumOf.enumEq(range.arguments[0].value, FloatValue(0.25)),
			"float annotation values must be type-checked and retained");
		expect(range.arguments[1].name == "max" && runtime.EnumOf.enumEq(range.arguments[1].value, FloatValue(1.0)),
			"all ordered struct annotation values must be retained");
		expect(replicate.name == "Replicate"
			&& replicate.arguments.length == 1
			&& replicate.arguments[0].type == "Int"
			&& runtime.EnumOf.enumEq(replicate.arguments[0].value, IntValue(2)),
			"enum abstract annotation values must retain the checked underlying constant");
		expect(options.arguments.length == 4
			&& runtime.EnumOf.enumEq(options.arguments[0].value, StringValue("server"))
			&& runtime.EnumOf.enumEq(options.arguments[1].value, BoolValue(true))
			&& runtime.EnumOf.enumEq(options.arguments[2].value, NullValue)
			&& runtime.EnumOf.enumEq(options.arguments[3].value, IntValue(-2)),
			"string, Boolean, nullable, and negative integer annotation constants must remain typed");
		var decoded = NativeTypeDescriptorCodec.decode(NativeTypeDescriptorCodec.encode([position]));
		expect(NativeTypeDescriptorCodec.toJson(decoded).contains('"value": 0.25'),
			"typed annotation values must survive descriptor artifact serialization");
		// Verify single-pass float marker replacement matches exact values and leaves literal marker-like strings untouched.
		var floatStress = Frontend.typeFile(new SourceFile("FloatStress.hx",
			"@:annotation struct FloatPair { public var min:Float; public var max:Float; public var tag:String; } "
			+ "@:FloatPair(0.25, 4294967295.0, \"__HAXEON_NOT_A_MARKER__\") struct First { public var x:Float = 1.5; } "
			+ "@:FloatPair(-3.75, 100.5, \"__HAXEON_FLOAT_VALUE_999__\") struct Second { public var y:Float = -0.125; }"),
			Frontend.DEFAULT_TARGET, true);
		var floatJson = NativeTypeDescriptorCodec.toJson([
			requireDescriptor(floatStress.nativeTypeDescriptors, "First"),
			requireDescriptor(floatStress.nativeTypeDescriptors, "Second")
		]);
		expect(floatJson.contains('"value": 0.25')
			&& floatJson.contains('"value": 4294967295.0')
			&& floatJson.contains('"value": -3.75')
			&& floatJson.contains('"value": 100.5')
			&& floatJson.contains('"value": 1.5')
			&& floatJson.contains('"value": -0.125')
			&& floatJson.contains('"__HAXEON_NOT_A_MARKER__"')
			&& floatJson.contains('"__HAXEON_FLOAT_VALUE_999__"')
			&& !floatJson.contains('"__HAXEON_FLOAT_VALUE_0__"'),
			"single-pass descriptor JSON writer must replace all float markers and preserve literal strings");
		expect(DynamicJson.parse(floatJson).descriptors.length == 2,
			"single-pass descriptor JSON writer must emit valid JSON");
		var defaultedAnnotation = Frontend.typeFile(new SourceFile("AnnotationDefaults.hx",
			"@:annotation struct Options { public var label:String; public var enabled:Bool = true; public var retries:Int = 3; } "
			+ "@:Options(retries = 5, label = \"server\") struct Config { public var id:Int; } "
			+ "@:Options(\"client\", retries = 2) struct MixedConfig { public var id:Int; }"), Frontend.DEFAULT_TARGET,
			true),
			defaultedValues = requireDescriptor(defaultedAnnotation.nativeTypeDescriptors,
				"Config").annotationValues[0].arguments,
			mixedValues = requireDescriptor(defaultedAnnotation.nativeTypeDescriptors,
				"MixedConfig").annotationValues[0].arguments;
		expect(defaultedValues.length == 3
			&& defaultedValues[0].name == "label"
			&& runtime.EnumOf.enumEq(defaultedValues[0].value, StringValue("server"))
			&& defaultedValues[1].name == "enabled"
			&& runtime.EnumOf.enumEq(defaultedValues[1].value, BoolValue(true))
			&& defaultedValues[2].name == "retries"
			&& runtime.EnumOf.enumEq(defaultedValues[2].value, IntValue(5)),
			"named annotation arguments must canonicalize by schema order and omitted fields must use typed defaults");
		expect(runtime.EnumOf.enumEq(mixedValues[0].value, StringValue("client"))
			&& runtime.EnumOf.enumEq(mixedValues[1].value, BoolValue(true))
			&& runtime.EnumOf.enumEq(mixedValues[2].value, IntValue(2)),
			"a positional prefix may be combined with named arguments and defaults");

		var colonNamedAnnotation = Frontend.typeFile(new SourceFile("ColonNamedAnnotations.hx",
			"@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:annotation struct Options { public var label:String; public var enabled:Bool = true; public var retries:Int = 3; } "
			+ "@:Options(retries: 5, label: \"server\") struct ColonConfig { "
			+ "@:Range(min: 50.0) public var onlyMin:Float; "
			+ "@:Range(max: 2000.0) public var onlyMax:Float; "
			+ "@:Range(max: 5000.0, min: 50.0) public var reordered:Float; "
			+ "@:Range(min: 50.0, max: 5000.0) public var ordered:Float; "
			+ "@:Range(50.0, max: 5000.0) public var mixed:Float; "
			+ "@:Range(50.0, 5000.0) public var positional:Float; "
			+ "@:Range(min: -50, max: 5000.0) public var negInt:Float; "
			+ "@:Range() public var defaults:Float; } "
			+ "@:Options(\"client\", retries: 2) struct ColonMixedConfig { public var id:Int; }"),
			Frontend.DEFAULT_TARGET, true),
			colonConfig = requireDescriptor(colonNamedAnnotation.nativeTypeDescriptors, "ColonConfig"),
			colonConfigArgs = colonConfig.annotationValues[0].arguments,
			colonMixedArgs = requireDescriptor(colonNamedAnnotation.nativeTypeDescriptors,
				"ColonMixedConfig").annotationValues[0].arguments;
		expect(colonConfigArgs.length == 3
			&& colonConfigArgs[0].name == "label"
			&& runtime.EnumOf.enumEq(colonConfigArgs[0].value, StringValue("server"))
			&& colonConfigArgs[1].name == "enabled"
			&& runtime.EnumOf.enumEq(colonConfigArgs[1].value, BoolValue(true))
			&& colonConfigArgs[2].name == "retries"
			&& runtime.EnumOf.enumEq(colonConfigArgs[2].value, IntValue(5)),
			"colon-named annotation arguments must canonicalize by schema order and fill defaults");
		expect(runtime.EnumOf.enumEq(colonMixedArgs[0].value, StringValue("client"))
			&& runtime.EnumOf.enumEq(colonMixedArgs[1].value, BoolValue(true))
			&& runtime.EnumOf.enumEq(colonMixedArgs[2].value, IntValue(2)),
			"positional prefix combined with colon-named arguments must work");
		var fOnlyMin = colonConfig.fields[0].annotationValues[0].arguments,
			fOnlyMax = colonConfig.fields[1].annotationValues[0].arguments,
			fReordered = colonConfig.fields[2].annotationValues[0].arguments,
			fOrdered = colonConfig.fields[3].annotationValues[0].arguments,
			fMixed = colonConfig.fields[4].annotationValues[0].arguments,
			fPositional = colonConfig.fields[5].annotationValues[0].arguments,
			fNegInt = colonConfig.fields[6].annotationValues[0].arguments,
			fDefaults = colonConfig.fields[7].annotationValues[0].arguments;
		expect(fOnlyMin.length == 2 && fOnlyMin[0].name == "min"
			&& runtime.EnumOf.enumEq(fOnlyMin[0].value, FloatValue(50.0)) && fOnlyMin[1].name == "max"
			&& runtime.EnumOf.enumEq(fOnlyMin[1].value, NullValue),
			"@:Range(min: 50.0) must keep min and default max to null");
		expect(fOnlyMax.length == 2 && fOnlyMax[0].name == "min" && runtime.EnumOf.enumEq(fOnlyMax[0].value, NullValue)
			&& fOnlyMax[1].name == "max" && runtime.EnumOf.enumEq(fOnlyMax[1].value, FloatValue(2000.0)),
			"@:Range(max: 2000.0) must default min to null and keep max");
		for (pair in [fReordered, fOrdered, fMixed, fPositional])
			expect(pair.length == 2 && pair[0].name == "min" && runtime.EnumOf.enumEq(pair[0].value, FloatValue(50.0))
				&& pair[1].name == "max" && runtime.EnumOf.enumEq(pair[1].value, FloatValue(5000.0)),
				"reordered, ordered, mixed, and positional @:Range arguments must canonicalize identically");
		expect(fNegInt.length == 2 && runtime.EnumOf.enumEq(fNegInt[0].value, FloatValue(-50.0))
			&& runtime.EnumOf.enumEq(fNegInt[1].value, FloatValue(5000.0)),
			"negative integer named annotation arguments must coerce cleanly to Null<Float>");
		expect(fDefaults.length == 2 && runtime.EnumOf.enumEq(fDefaults[0].value, NullValue)
			&& runtime.EnumOf.enumEq(fDefaults[1].value, NullValue),
			"@:Range() with all defaults must emit both default values");

		// Verify runtime typeInfo<T>().fields[i].annotationValues emission for named, mixed, and positional args.
		var runtimeCompiler = new Compiler("stdlib");
		runtimeCompiler.update("Main.hx",
			'@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; }
@:annotation struct Tag { public var name:String; public var priority:Int = 1; }
@:Tag(priority: 7, name: "slider")
struct Slider {
	@:Range(min: 50.0) public var low:Float;
	@:Range(max: 2000.0) public var high:Float;
	@:Range(max: 5000.0, min: 50.0) public var both:Float;
	@:Range(50.0, max: 5000.0) public var mixed:Float;
	@:Range(50.0, 5000.0) public var pos:Float;
	@:Range() public var empty:Float;
}
function main():Int {
	var info = typeInfo<Slider>();
	if (info.annotationValues.length != 1) return 1;
	var tag = info.annotationValues[0];
	if (tag.name != "Tag" || tag.arguments.length != 2) return 2;
	if (tag.arguments[0].name != "name" || tag.arguments[0].value != "slider") return 3;
	if (tag.arguments[1].name != "priority" || tag.arguments[1].value != 7) return 4;
	var f0 = info.fields[0].annotationValues[0].arguments;
	if (f0[0].name != "min" || f0[0].value != 50.0 || f0[1].name != "max" || f0[1].value != null) return 5;
	var f1 = info.fields[1].annotationValues[0].arguments;
	if (f1[0].name != "min" || f1[0].value != null || f1[1].name != "max" || f1[1].value != 2000.0) return 6;
	for (idx in [2, 3, 4]) {
		var args = info.fields[idx].annotationValues[0].arguments;
		if (args[0].name != "min" || args[0].value != 50.0 || args[1].name != "max" || args[1].value != 5000.0)
			return 10 + idx;
	}
	var f5 = info.fields[5].annotationValues[0].arguments;
	if (f5[0].name != "min" || f5[0].value != null || f5[1].name != "max" || f5[1].value != null) return 7;
	return 42;
}');
		var runtimeBytes = runtimeCompiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var runtimePath = "out/native-annotations-runtime.hl";
		HostFiles.writeBytes(runtimePath, runtimeBytes);
		var sdkDir = Environment.variable("HAXEON_SDK");
		var hlBin = (sdkDir != null && sdkDir != "" ? sdkDir : "out/sdk") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : "");
		var child = new TestProcess(hlBin, [runtimePath]);
		var childOutput = child.stdout.text() + child.stderr.text(),
			childCode = child.exitCode();
		child.close();
		if (HostFiles.exists(runtimePath))
			HostFiles.deleteFile(runtimePath);
		expect(childCode == 42, 'runtime typeInfo annotationValues test returned $childCode: $childOutput');

		var incremental = new Compiler("stdlib");
		incremental.update("schema/Range.hx",
			"package schema; @:annotation struct Range { public var min:Float; public var max:Float; }");
		incremental.update("schema/Replicate.hx",
			"package schema; @:annotation enum abstract Replicate(Int) { var all = 1; var owner = 2; }");
		incremental.update("game/Position.hx",
			"package game; import schema.Range; import schema.Replicate; struct Position { @:Range(0.25, 1.0) public var x:Int; @:Replicate(owner) public var flags:Int; }");
		incremental.update("game/Main.hx",
			"package game; import game.Position; class Main { static function main():Int return typeInfo<Position>().hash.byteLength(); }");
		var firstCompile = incremental.compile("game.Main"),
			firstPosition = requireDescriptor(Needed.present(incremental.lastTypedProgram,
				"incremental.lastTypedProgram").nativeTypeDescriptors, "game.Position"),
			firstHash = firstPosition.hash;
		expect(containsString(firstCompile.artifact.hashLink().module.strings, firstHash),
			"typeInfo for an imported annotation must publish a descriptor hash");
		incremental.update("game/Position.hx",
			"package game; import schema.Range; import schema.Replicate; struct Position { @:Range(0.5, 1.0) public var x:Int; @:Replicate(owner) public var flags:Int; }");
		var changedCompile = incremental.compile("game.Main"),
			changedPosition = requireDescriptor(Needed.present(incremental.lastTypedProgram,
				"incremental.lastTypedProgram").nativeTypeDescriptors, "game.Position");
		expect(changedPosition.hash != firstHash
			&& containsString(changedCompile.artifact.hashLink().module.strings, changedPosition.hash),
			'editing an annotation value must update the emitted typeInfo hash (first=$firstHash, changed=${changedPosition.hash})');
		expect(changedCompile.retyped.indexOf("game.Main.main") >= 0,
			'annotation metadata edits must invalidate typeInfo callers across modules (retyped=${changedCompile.retyped})');
		expect(runtime.EnumOf.enumEq(changedPosition.fields[0].annotationValues[0].arguments[0].value, FloatValue(0.5)),
			"imported annotation declarations must resolve and the updated artifact must hold the new value");
		incremental.update("schema/Range.hx",
			"package schema; @:annotation struct Range { public var floor:Float; public var ceiling:Float; }");
		var schemaCompile = incremental.compile("game.Main"),
			schemaPosition = requireDescriptor(Needed.present(incremental.lastTypedProgram,
				"incremental.lastTypedProgram").nativeTypeDescriptors, "game.Position");
		expect(schemaPosition.fields[0].annotationValues[0].arguments[0].name == "floor",
			"annotation schema edits must refresh dependent descriptor argument names");
		expect(schemaPosition.hash != changedPosition.hash
			&& containsString(schemaCompile.artifact.hashLink().module.strings, schemaPosition.hash),
			"annotation schema edits must refresh the emitted typeInfo descriptor hash");
		expect(schemaCompile.retyped.indexOf("game.Main.main") >= 0,
			"annotation schema edits must invalidate imported typeInfo callers");
		var schemaHash = schemaPosition.hash;
		incremental.update("schema/Replicate.hx",
			"package schema; @:annotation enum abstract Replicate(Int) { var all = 1; var owner = 7; }");
		var abstractCompile = incremental.compile("game.Main"),
			abstractPosition = requireDescriptor(Needed.present(incremental.lastTypedProgram,
				"incremental.lastTypedProgram").nativeTypeDescriptors, "game.Position");
		expect(runtime.EnumOf.enumEq(abstractPosition.fields[1].annotationValues[0].arguments[0].value, IntValue(7)),
			"enum abstract value edits must refresh imported typed annotations");
		expect(abstractPosition.hash != schemaHash
			&& containsString(abstractCompile.artifact.hashLink().module.strings, abstractPosition.hash),
			"enum abstract value edits must refresh the emitted descriptor hash");
		expect(abstractCompile.retyped.indexOf("game.Main.main") >= 0,
			"enum abstract value edits must invalidate imported typeInfo callers");
		var defaultIncremental = new Compiler("stdlib");
		defaultIncremental.update("schema/Options.hx",
			"package schema; @:annotation struct Options { public var label:String; public var enabled:Bool = true; }");
		defaultIncremental.update("game/Config.hx",
			"package game; import schema.Options; @:Options(\"server\") struct Config { public var id:Int; }");
		defaultIncremental.update("game/Main.hx",
			"package game; import game.Config; class Main { static function main():Int return typeInfo<Config>().hash.byteLength(); }");
		defaultIncremental.compile("game.Main");
		var firstConfig = requireDescriptor(Needed.present(defaultIncremental.lastTypedProgram,
			"defaultIncremental.lastTypedProgram").nativeTypeDescriptors, "game.Config"),
			firstConfigHash = firstConfig.hash;
		expect(runtime.EnumOf.enumEq(firstConfig.annotationValues[0].arguments[1].value, BoolValue(true)),
			"an omitted imported annotation value must use its schema default");
		defaultIncremental.update("schema/Options.hx",
			"package schema; @:annotation struct Options { public var label:String; public var enabled:Bool = false; }");
		var defaultCompile = defaultIncremental.compile("game.Main"),
			changedConfig = requireDescriptor(Needed.present(defaultIncremental.lastTypedProgram,
				"defaultIncremental.lastTypedProgram").nativeTypeDescriptors, "game.Config");
		expect(runtime.EnumOf.enumEq(changedConfig.annotationValues[0].arguments[1].value, BoolValue(false))
			&& changedConfig.hash != firstConfigHash,
			"an imported annotation default edit must update typed descriptor values and hashes");
		expect(defaultCompile.retyped.indexOf("game.Main.main") >= 0,
			"imported annotation default edits must invalidate descriptor callers");

		expectTypeError("struct Position { @:Unknown(1) public var value:Int; }", 'Unknown annotation "Unknown"');
		expectTypeError("@:annotation class Range { public var min:Float; }", "requires a value struct");
		expectTypeError("@:annotation struct Range { public var min:Float; public var max:Float; } "
			+ "@:Range(1.0) struct Position { public var value:Int; }",
			"expects 2 arguments, got 1");
		expectTypeError("@:annotation struct Range { public var min:Float; public var max:Float; } "
			+ "@:Range(\"low\", 1.0) struct Position { public var value:Int; }",
			"annotation argument \"min\"");
		expectTypeError("@:annotation struct Range { public var min:Float; public var max:Float; } "
			+ "@:Range(1.0 + 2.0, 4.0) struct Position { public var value:Int; }",
			"compile-time scalar constants");
		expectTypeError("@:annotation struct Options { public var label:String; public var count:Int = 1; } "
			+ "@:Options(unknown = 1, label = \"server\") struct Config { public var id:Int; }",
			"unknown named argument \"unknown\"");
		expectTypeError("@:annotation struct Options { public var label:String; public var count:Int = 1; } "
			+ "@:Options(label = \"server\", label = \"client\") struct Config { public var id:Int; }",
			"Duplicate named argument \"label\"");
		expectTypeError("@:annotation struct Options { public var label:String; public var count:Int = 1; } "
			+ "@:Options(label = \"server\", 2) struct Config { public var id:Int; }",
			"Positional annotation arguments cannot follow named arguments");
		expectTypeError("@:annotation struct Options { public var enabled:Bool = !false; }",
			"compile-time scalar constants");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(step: 1.0) struct S { public var x:Float; }",
			"unknown named argument \"step\"");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(min: 1.0, min: 2.0) struct S { public var x:Float; }",
			"Duplicate named argument \"min\"");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(1.0, min: 2.0) struct S { public var x:Float; }",
			"Duplicate named argument \"min\"");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(min: 1.0, 2.0) struct S { public var x:Float; }",
			"Positional annotation arguments cannot follow named arguments");
		expectTypeError("@:annotation struct Options { public var label:String; public var count:Int = 1; } "
			+ "@:Options(count: 2) struct Config { public var id:Int; }",
			"missing required argument \"label\"");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(max: \"high\") struct S { public var x:Float; }",
			"annotation argument \"max\"");
		expectTypeError("@:annotation struct Range { public var min:Null<Float> = null; public var max:Null<Float> = null; } "
			+ "@:Range(min: 1.0 + 2.0) struct S { public var x:Float; }",
			"compile-time scalar constants");

		// Verify nested struct type-level annotations, closed string enumValues, and doc comments in runtime typeInfo<T>().
		var reflectionCompiler = new Compiler("stdlib");
		reflectionCompiler.livePatching = false;
		reflectionCompiler.update("Main.hx",
			"@:annotation struct Labels { public final count:Int; }\n"
			+ "@:annotation struct Block { public final kind:String; }\n"
			+ "enum WallRole:String { Interior = \"interior\"; Exterior = \"exterior\"; }\n"
			+ "enum abstract Finish(String) { var Matte = \"matte\"; var Gloss = \"gloss\"; }\n"
			+ "/** A child wall block. */\n"
			+ "@:Block(\"wall\") @:Labels(1) struct ChildWall {\n"
			+ "\t/** Structural role. */\n"
			+ "\tpublic final role:WallRole;\n"
			+ "\tpublic final finish:Null<Finish>;\n"
			+ "\tpublic final plain:Int;\n"
			+ "}\n"
			+ "struct Building {\n"
			+ "\t/** Child walls. */\n"
			+ "\tpublic final wall:Array<ChildWall>;\n"
			+ "}\n"
			+ "function main():Int {\n"
			+ "\tfinal info = typeInfo<Building>();\n"
			+ "\tfinal wallField = info.fields[0];\n"
			+ "\tif (wallField.doc != \"Child walls.\") return 1;\n"
			+ "\tfinal elem = wallField.arguments[0];\n"
			+ "\tif (elem.doc != \"A child wall block.\") return 2;\n"
			+ "\tif (elem.annotationValues.length != 2) return 3;\n"
			+ "\tif (elem.annotationValues[0].name != \"Block\" || elem.annotationValues[0].arguments[0].value != \"wall\") return 4;\n"
			+ "\tif (elem.annotationValues[1].name != \"Labels\" || elem.annotationValues[1].arguments[0].value != 1) return 5;\n"
			+ "\tfinal roleField = elem.fields[0];\n"
			+ "\tif (roleField.doc != \"Structural role.\") return 6;\n"
			+ "\tif (roleField.enumValues == null || roleField.enumValues.join(\",\") != \"interior,exterior\") return 7;\n"
			+ "\tfinal finishElem = elem.fields[1].arguments[0];\n"
			+ "\tif (finishElem.enumValues == null || finishElem.enumValues.join(\",\") != \"matte,gloss\") return 8;\n"
			+ "\tif (elem.fields[2].doc != null || elem.fields[2].enumValues != null) return 9;\n"
			+ "\treturn 42;\n"
			+ "}\n");
		var reflectionResult = reflectionCompiler.compile("Main");
		var reflectionExit = GeneratedProgramRunner.exitCode(reflectionResult);
		expect(reflectionExit == 42, 'nested TypeInfo reflection test returned $reflectionExit');

		// Warm struct-member patch must still reject unknown annotations even when the program declares no @:annotation.
		var warmUnknown = new Compiler("stdlib");
		warmUnknown.update("Position.hx", "struct Position { public var value:Int; }");
		warmUnknown.update("Main.hx", "class Main { static function main():Int return new Position(1).value; }");
		warmUnknown.compile("Main");
		warmUnknown.update("Position.hx", "struct Position { @:Unknown(1) public var value:Int; }");
		var rejectedWarmUnknown = false;
		try {
			warmUnknown.compile("Main");
		} catch (error:CompileError) {
			rejectedWarmUnknown = error.diagnostic.message.contains('Unknown annotation "Unknown"');
		}
		expect(rejectedWarmUnknown, 'warm struct edit without declared annotations must reject unknown annotation');

		println("PASS: declared annotations are checked and typed values reach descriptors");
	}

	static function requireDescriptor(descriptors:Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData>,
			name:String):compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData {
		for (descriptor in descriptors)
			if (descriptor.name == name)
				return descriptor;
		throw 'Missing native type descriptor "$name"';
	}

	static function containsString(strings:Array<String>, expected:String):Bool {
		for (value in strings)
			if (value == expected)
				return true;
		return false;
	}

	static function expectTypeError(source:String, expected:String):Void {
		try {
			Frontend.typeFile(new SourceFile("InvalidAnnotation.hx", source), Frontend.DEFAULT_TARGET, true);
			throw 'expected an annotation diagnostic containing "$expected"';
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(expected))
				throw 'expected "$expected", got "${error.diagnostic.message}"';
		}
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;
}
