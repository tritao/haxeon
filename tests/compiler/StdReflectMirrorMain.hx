import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import std.Exception;

/**
 * `std.reflect.Mirror` provides read-only runtime inspection across classes,
 * structs, enums, anonymous records, arrays, primitives, functions, and `null`.
 */
class StdReflectMirrorMain {
	static final runtimeSource = '
import std.reflect.Mirror;

class MirrorSampleClass {
	public final title:String;
	public final count:Int;
	public final note:Null<String>;

	public function new(title:String, count:Int, note:Null<String>) {
		this.title = title;
		this.count = count;
		this.note = note;
	}

	public function summary():String
		return \'$${title}:$${count}\';
}

struct MirrorSampleStruct {
	public final x:Int;
	public final label:Null<String>;
}

enum MirrorSampleEnum {
	Empty;
	Pair(label:Null<String>, count:Int);
}

function expect(condition:Bool, code:Int):Int
	return condition ? 0 : code;

function expectString(value:Null<Any>, expected:String, code:Int):Int {
	if (value is String) {
		var text:String = value;
		return text == expected ? 0 : code;
	}
	return code;
}

function expectInt(value:Null<Any>, expected:Int, code:Int):Int {
	if (value is Int) {
		var number:Int = cast value;
		return number == expected ? 0 : code;
	}
	return code;
}

function testClass():Int {
	var sample = MirrorSampleClass("alpha", 7, null);
	var mirror = Mirror.of(sample);
	if (mirror.typeName != "MirrorSampleClass") return 10;
	if (!mirror.kind.match(Class)) return 11;
	var fields:Array<MirrorField> = mirror.fields();
	if (fields.length != 3) return 12;
	if (fields[0].name != "title" || fields[1].name != "count" || fields[2].name != "note") return 13;
	if (expectString(fields[0].value, "alpha", 14) != 0) return 14;
	if (expectInt(fields[1].value, 7, 15) != 0) return 15;
	if (fields[2].value != null) return 16;
	if (!mirror.hasField("title") || !mirror.hasField("note") || mirror.hasField("missing")) return 17;
	if (expectString(mirror.field("title"), "alpha", 18) != 0) return 18;
	if (expectInt(mirror.field("count"), 7, 19) != 0) return 19;
	if (mirror.field("note") != null || mirror.field("missing") != null) return 20;
	return 0;
}

function testStruct():Int {
	var sample = MirrorSampleStruct(12, "ok");
	var mirror = Mirror.of(sample);
	if (mirror.typeName != "Object" || !mirror.kind.match(Object)) return 21;
	var fields = mirror.fields();
	if (fields.length != 2 || fields[0].name != "x" || fields[1].name != "label") return 22;
	if (expectInt(fields[0].value, 12, 23) != 0) return 23;
	if (expectString(fields[1].value, "ok", 24) != 0) return 24;
	if (!mirror.hasField("x") || mirror.hasField("y")) return 25;
	if (expectInt(mirror.field("x"), 12, 26) != 0) return 26;
	if (expectString(mirror.field("label"), "ok", 27) != 0) return 27;

	var withNull = MirrorSampleStruct(0, null);
	var nullMirror = Mirror.of(withNull);
	if (!nullMirror.hasField("label") || nullMirror.field("label") != null) return 28;
	return 0;
}

function testEnum():Int {
	var emptyMirror = Mirror.of(MirrorSampleEnum.Empty);
	if (emptyMirror.typeName != "MirrorSampleEnum") return 30;
	if (emptyMirror.kind is Enum(caseName)) {
		if (caseName != "Empty") return 31;
	} else return 31;
	if (emptyMirror.fields().length != 0 || emptyMirror.hasField("arg0") || emptyMirror.field("arg0") != null) return 32;

	var pairMirror = Mirror.of(MirrorSampleEnum.Pair(null, 99));
	if (pairMirror.typeName != "MirrorSampleEnum") return 33;
	if (pairMirror.kind is Enum(caseName)) {
		if (caseName != "Pair") return 34;
	} else return 34;
	var fields = pairMirror.fields();
	if (fields.length != 2 || fields[0].name != "arg0" || fields[1].name != "arg1") return 35;
	if (fields[0].value != null || expectInt(fields[1].value, 99, 36) != 0) return 36;
	if (!pairMirror.hasField("arg0") || !pairMirror.hasField("arg1")) return 37;
	if (pairMirror.hasField("arg2") || pairMirror.hasField("arg01") || pairMirror.hasField("other")) return 38;
	if (pairMirror.field("arg0") != null || expectInt(pairMirror.field("arg1"), 99, 39) != 0 || pairMirror.field("arg2") != null) return 39;
	return 0;
}

function testAnonymous():Int {
	var anon = {first: 10, second: "two", empty: (null: Null<String>)};
	var mirror = Mirror.of(anon);
	if (mirror.typeName != "Object" || !mirror.kind.match(Object)) return 40;
	if (mirror.fields().length != 3) return 41;
	if (!mirror.hasField("first") || !mirror.hasField("second") || !mirror.hasField("empty") || mirror.hasField("missing")) return 42;
	if (expectInt(mirror.field("first"), 10, 43) != 0) return 43;
	if (expectString(mirror.field("second"), "two", 44) != 0) return 44;
	if (mirror.field("empty") != null) return 45;
	return 0;
}

function testArray():Int {
	var values = [10, 20, 30];
	var mirror = Mirror.of(values);
	if (mirror.typeName != "Array" || !mirror.kind.match(Array)) return 50;
	var fields = mirror.fields();
	if (fields.length != 3 || fields[0].name != "0" || fields[2].name != "2") return 51;
	if (expectInt(fields[0].value, 10, 52) != 0 || expectInt(fields[2].value, 30, 52) != 0) return 52;
	if (!mirror.hasField("0") || !mirror.hasField("2") || mirror.hasField("3") || mirror.hasField("-1") || mirror.hasField("01")) return 53;
	if (expectInt(mirror.field("1"), 20, 54) != 0 || mirror.field("3") != null) return 54;

	var nullableArray:Array<Null<String>> = ["a", null];
	var nullableMirror = Mirror.of(nullableArray);
	if (!nullableMirror.hasField("1") || nullableMirror.field("1") != null) return 55;
	return 0;
}

function testPrimitivesAndNull():Int {
	var boolMirror = Mirror.of(true);
	if (boolMirror.typeName != "Bool" || !boolMirror.kind.match(Primitive)) return 60;
	if (boolMirror.fields().length != 0 || boolMirror.hasField("x") || boolMirror.field("x") != null) return 61;

	var intMirror = Mirror.of(42);
	if (intMirror.typeName != "Int" || !intMirror.kind.match(Primitive) || intMirror.fields().length != 0) return 62;

	var floatMirror = Mirror.of(3.5);
	if (floatMirror.typeName != "Float" || !floatMirror.kind.match(Primitive) || floatMirror.fields().length != 0) return 63;

	var int64Value:Int64 = 5000000000;
	var int64Mirror = Mirror.of(int64Value);
	if (int64Mirror.typeName != "Int64" || !int64Mirror.kind.match(Primitive) || int64Mirror.fields().length != 0) return 64;

	var stringMirror = Mirror.of("hello");
	if (stringMirror.typeName != "String" || !stringMirror.kind.match(Primitive) || stringMirror.fields().length != 0 || stringMirror.hasField("length"))
		return 65;

	var fnMirror = Mirror.of((x:Int) -> x + 1);
	if (fnMirror.typeName != "Function" || !fnMirror.kind.match(Function) || fnMirror.fields().length != 0) return 66;

	var nullMirror = Mirror.of(null);
	if (nullMirror.typeName != "Null" || !nullMirror.kind.match(Null) || nullMirror.fields().length != 0 || nullMirror.hasField("x")
		|| nullMirror.field("x") != null)
		return 67;
	return 0;
}

function main():Int {
	var code = testClass();
	if (code != 0) return code;
	code = testStruct();
	if (code != 0) return code;
	code = testEnum();
	if (code != 0) return code;
	code = testAnonymous();
	if (code != 0) return code;
	code = testArray();
	if (code != 0) return code;
	return testPrimitivesAndNull();
}
';

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Strict)]});
		compiler.update("Main.hx", runtimeSource);
		var code = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (code != 0)
			throw new Exception('StdReflectMirror runtime fixture failed with exit code $code');
		println("PASS: std.reflect.Mirror inspects classes, structs, enums, anonymous objects, arrays, primitives, functions, and null");
	}
}
