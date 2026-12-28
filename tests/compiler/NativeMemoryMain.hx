import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.Ir.IrType;
import compiler.ir.IrOpcode;
import compiler.ir.codec.IrBodyCodec;
import sys.io.File;

class NativeMemoryMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("NativeMemory.hx", File.getContent("tests/programs/native-memory.hx"));
		var result = compiler.compile("NativeMemory"),
			sawOffset = false,
			sawLoad = false,
			sawStore = false,
			sawF32Load = false,
			mainFunction:Null<compiler.ir.IrFunction> = null;
		for (fn in result.ir.functions)
			if (fn.name == result.ir.mainFunction)
				mainFunction = fn;
		var f32 = (body:compiler.ir.IrBody, row:Int) -> body.valueType(body.output(row)) == F32;
		for (fn in result.ir.functions) {
			if (IrRows.has(fn, IrOpcode.PointerOffset))
				sawOffset = true;
			if (IrRows.has(fn, IrOpcode.MemoryLoad))
				sawLoad = true;
			if (IrRows.has(fn, IrOpcode.MemoryLoad, f32))
				sawF32Load = true;
			if (IrRows.has(fn, IrOpcode.MemoryStore))
				sawStore = true;
		}
		if (!sawOffset || !sawLoad || !sawStore || !sawF32Load)
			throw "RawPtr operations must lower to explicit pointer and memory IR instructions";
		if ([
			for (object in result.ir.objects)
				if (object.name.indexOf("NativeNode") >= 0) object
		].length != 0)
			throw "Native records must not become HashLink objects";
		if (mainFunction == null)
			throw "Native memory fixture did not produce an entry function";
		var restored = IrBodyCodec.decode(IrBodyCodec.encode(mainFunction)),
			restoredF32Load = IrRows.has(restored, IrOpcode.MemoryLoad, f32);
		if (!restoredF32Load)
			throw "Native pointer memory instructions and F32 types must survive IR persistence";

		var u32Compiler = new Compiler("stdlib");
		u32Compiler.options = new compiler.CompileOptions({inlining: false});
		u32Compiler.update("NativeU32RuntimeValues.hx", File.getContent("tests/programs/NativeU32RuntimeValues.hx"));
		var u32Result = u32Compiler.compile("NativeU32RuntimeValues"),
			u32RoundTrip:Null<compiler.ir.IrFunction> = null,
			u32ArrayRoundTrip:Null<compiler.ir.IrFunction> = null;
		for (fn in u32Result.ir.functions)
			if (StringTools.endsWith(fn.name, "roundTripTick"))
				u32RoundTrip = fn;
			else if (StringTools.endsWith(fn.name, "roundTripTicks"))
				u32ArrayRoundTrip = fn;
		if (u32RoundTrip == null
			|| u32RoundTrip.arguments.length != 1
			|| u32RoundTrip.arguments[0].type != I32
			|| u32RoundTrip.result != U32)
			throw "a UInt32 parameter must use the lossless I32 carrier, and a result declare its width (ADR 0024 step 6)";
		var u32ArrayInputIsU32 = u32ArrayRoundTrip != null
			&& u32ArrayRoundTrip.arguments.length == 1
			&& switch u32ArrayRoundTrip.arguments[0].type {
				case Array(U32): true;
				case _: false;
			};
		var u32ArrayResultIsU32 = u32ArrayRoundTrip != null && switch u32ArrayRoundTrip.result {
			case Array(U32): true;
			case _: false;
		};
		if (!u32ArrayInputIsU32 || !u32ArrayResultIsU32)
			throw "Array<UInt32> parameters and results must keep the u32 array kind (ADR 0024 decision 7)";
		var sawU32Field = false;
		for (object in u32Result.ir.objects)
			if (StringTools.endsWith(object.name, "TickValue"))
				for (field in object.fields)
					if (field.name == "tick" && field.type == U32)
						sawU32Field = true;
		if (!sawU32Field)
			throw "A managed UInt32 field must declare its U32 width (DECLARED_WIDTHS)";

		var incrementalFlat = new Compiler("stdlib");
		incrementalFlat.options = new compiler.CompileOptions({inlining: false});
		incrementalFlat.update("model/Packet.hx", "package model; struct Packet { public var value:Int32; }");
		incrementalFlat.update("app/Reader.hx",
			"package app; import model.Packet; import runtime.memory.NativeSpan; class Reader { public static function copy(span:NativeSpan<Packet>):Packet return span.get(0); }");
		incrementalFlat.update("Main.hx",
			"import app.Reader; import model.Packet; import runtime.memory.NativeSpan; import runtime.memory.RawPtr; "
			+ "function main():Int { var pointer:RawPtr<Packet> = RawPtr.nullPtr(), span:NativeSpan<Packet> = new NativeSpan<Packet>(pointer, 1); "
			+ "Reader.copy(span); return 42; }");
		incrementalFlat.compile("Main");
		incrementalFlat.update("app/Reader.hx",
			"package app; import model.Packet; import runtime.memory.NativeSpan; class Reader { public static function copy(span:NativeSpan<Packet>):Packet { "
			+ "var packet:Packet = span.get(0); return packet; } }");
		var incrementalFlatResult = incrementalFlat.compile("Main"),
			sawFlatGetSpecialization = false,
			sawFlatMemoryLoad = false;
		for (fn in incrementalFlatResult.ir.functions)
			if (fn.name.indexOf("runtime.memory.NativeSpan.get[layout]") >= 0) {
				sawFlatGetSpecialization = true;
				if (IrRows.has(fn, IrOpcode.MemoryLoad))
					sawFlatMemoryLoad = true;
			}
		if (!incrementalFlatResult.retyped.contains("app.Reader.copy") || !sawFlatGetSpecialization
			|| !sawFlatMemoryLoad)
			throw 'Incremental Flat RawPtr lowering must preserve its cached layout and exact specialization: retyped=${incrementalFlatResult.retyped}';

		expectCompileError('class Bad { public var value:Map<Int, CLong>; } function main():Int return 0;',
			"C types and native records can only appear in value structs or native value record fields");
		expectCompileError('class Bad { public var value:Null<Array<Map<Int, CLong>>>; } function main():Int return 0;',
			"C types and native records can only appear in value structs or native value record fields");
		expectCompileError('import runtime.memory.RawPtr; function bad(pointer:RawPtr<String>):String return pointer.load(); function main():Int return 0;',
			"has no fixed native memory layout");
		expectCompileError('import runtime.memory.RawPtr; struct Rich { public var text:String; } function bad(pointer:RawPtr<Rich>):String return pointer.ref.text; function main():Int return 0;',
			"RawPtr.ref requires a Flat struct pointee");
		expectCompileError('import runtime.memory.RawPtr; @:value @:repr("C") class Pair { public var value:Int32; } function bad(pointer:RawPtr<Pair>):Void { pointer.store(null); } function main():Int return 0;',
			"address-only and cannot be stored by value");
		expectCompileError('import runtime.memory.RawPtr; @:value @:repr("C") class Pair { public var value:Int32; } function bad(pointer:RawPtr<Pair>):Int return pointer.ref.value; function main():Int return 0;',
			"RawPtr.ref requires a Flat struct pointee");
		var layoutCompiler = new Compiler("stdlib");
		var validLayout =
			'@:value @:repr("C") @:assertLayout(4, "x", 0) class Pair { public var x:Int; } function main():Int return 0;';
		layoutCompiler.update("Layout.hx", validLayout);
		layoutCompiler.compile("Layout");
		layoutCompiler.update("Layout.hx", StringTools.replace(validLayout, '"x", 0', '"x", 4'));
		try {
			layoutCompiler.compile("Layout");
			throw "Expected an edited layout assertion to be checked again";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1022"
				|| error.diagnostic.message.indexOf('offsetof<Pair>("x") is 0, expected 4') < 0)
				throw error;
		}

		expectCompileError('@:value @:repr("C") @:assertLayout(8) class Pair { public var x:Int; } function main():Int return 0;',
			"sizeof<Pair>() is 4, expected 8");
		expectCompileError('@:value @:repr("C") @:assertLayout(4, "missing", 0) class Pair { public var x:Int; } function main():Int return 0;',
			'Record "Pair" has no field "missing"');
		expectCompileError('@:value @:repr("C") @:assertLayout(4, "x", 4) class Pair { public var x:Int; } function main():Int return 0;',
			'offsetof<Pair>("x") is 0, expected 4');
		expectCompileError('@:assertLayout(4) class Pair { public var x:Int; } function main():Int return 0;',
			"@:assertLayout requires a native layout");
		// A flat struct that holds a generic one is asserted as any other; a C record holds none, nor does one of references lie flat.
		var both = 'struct Both<A, B> { public var a:A; public var b:B; } ';
		expectCompileError(both
			+ '@:assertLayout(13) struct Labelled { public var both:Both<UInt8, Int>; public var label:UInt8; } function main():Int return 0;',
			"sizeof<Labelled>() is 12, expected 13");
		expectCompileError(both
			+ '@:assertLayout(12, "label", 9) struct Labelled { public var both:Both<UInt8, Int>; public var label:UInt8; } function main():Int return 0;',
			'offsetof<Labelled>("label") is 8, expected 9');
		expectCompileError(both
			+ '@:assertLayout(16) struct Named { public var both:Both<UInt8, String>; } function main():Int return 0;',
			"@:assertLayout requires a native layout");
		expectCompileError(both
			+ '@:value @:repr("C") class Held { public var both:Both<UInt8, Int>; } function main():Int return sizeof<Held>();',
			"Generic struct field \"Both\" has no fixed layout");
		expectCompileError('import runtime.memory.RawPtr; ' + both
			+ 'function f(at:RawPtr<Both<Int, String>>):Int return at.ref.a; function main():Int return 0;',
			"RawPtr.ref requires a Flat struct pointee");
	}

	static function expectCompileError(source:String, expected:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Negative.hx", source);
		try {
			compiler.compile("Negative");
			throw 'expected compile error containing "$expected"';
		} catch (error:CompileError) {
			if (error.diagnostic.message.indexOf(expected) < 0)
				throw error;
		}
	}
}
