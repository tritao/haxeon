import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.inspect.IrInterpreter;

/**
 * `Bytes.sizeOf`, `alignOf`, `getStruct` and `setStruct` take flat types only: a type holding a reference is an E1003 that
 * names it, at the call, or through `Arena.alloc`'s `Portable` bound at the allocation. The layout of a type parameter is
 * its specialization's, which the IR interpreter runs.
 */
class BytesStructMain {
	static final DECLARATIONS = "import std.bytes.Bytes;\nimport std.memory.Arena;\n"
		+ "struct Named { public var id:Int; public var name:String; public function new() { id = 0; name = \"\"; } }\n"
		+ "struct Holder { public var items:Array<Int>; public function new() { items = []; } }\n"
		+ "struct Outer { public var count:Int; public var inner:Holder; public function new() { count = 0; inner = new Holder(); } }\n"
		+ "struct Pair<T> { public var first:T; public var second:T; public function new(value:T) { first = value; second = value; } }\n"
		+ "struct MaybeManaged { public var value:Null<String>; public function new() { value = null; } }\n"
		+ "struct MaybeInt { public var value:Null<Int>; public function new() { value = null; } }\n"
		+ "class Box { public var value = 0; public function new() {} }\n"
		+ "function read<T>(bytes:Bytes):T return bytes.getStruct<T>(0);\n";

	static function main():Void {
		rejected('Bytes.sizeOf<Named>()', "E1003", 'Named is not one: field "Named.name" is String, a reference');
		rejected('Bytes.alignOf<Outer>()', "E1003", 'field "Outer.inner.items" is Array<Int>, a reference');
		rejected('Bytes.sizeOf<MaybeManaged>()', "E1003", 'field "MaybeManaged.value" is Null<String>, a reference');
		rejected('Bytes.sizeOf<Null<String>>()', "E1003", "Null<String> is a reference");
		rejected('Bytes.sizeOf<Null<Named>>()', "E1003", 'field "Null<Named>.name" is String, a reference');
		rejected('Bytes.sizeOf<Null<runtime.memory.RawPtr<Int>>>()', "E1003", "a pointer");
		rejected('Bytes.sizeOf<String>()', "E1003", "String is a reference");
		rejected('Bytes.sizeOf<Pair<String>>()', "E1003", 'field "Pair<String>.first" is String, a reference');
		rejected('Bytes.sizeOf<Pair<Pair<Null<String>>>>()', "E1003", 'first.first" is Null<String>, a reference');
		rejected('Bytes.sizeOf<Pair<runtime.memory.RawPtr<Int>>>()', "E1003", "a pointer");
		rejected('bytes.getStruct<Box>(0)', "E1003", "Box is a class, whose values are references");
		rejected('bytes.getStruct<Dynamic>(0)', "E1003", "Dynamic is a reference");
		rejected('bytes.setStruct(0, [1, 2])', "E1003", "Array<Int> is a reference");
		rejected('bytes.setStruct(0, () -> 1)', "E1003", "is a reference");
		rejected('bytes.setStruct(0, new Named())', "E1003", 'field "Named.name" is String');
		rejected('Bytes.sizeOf()', "E1008", "Bytes.sizeOf needs its type written");
		rejected('bytes.getStruct(0)', "E1008", "Bytes.getStruct needs its type written");
		rejected('bytes.getStruct<Int>()', "E1008", "Bytes.getStruct expects 1 argument, got 0");
		// Through a generic function the error is the specialization's; through the arena it is the allocation's.
		rejected('read<Named>(bytes).id', "E1003", 'field "Named.name" is String');
		rejected('new Arena(64).alloc<Named>(2).length', "E1003", 'field "Named.name" is not Portable');
		rejected('new Arena(64).alloc<Box>(2).length', "E1003", "type Box is not Portable");
		// An array viewed or copied as bytes, by the same bound.
		for (made in ["viewStructs", "ofStructs"]) {
			rejected('Bytes.$made([new Named()]).length', "E1003", 'field "Named.name" is not Portable');
			rejected('Bytes.$made([new Outer()]).length', "E1003", 'field "Outer.inner.items" is not Portable');
			rejected('Bytes.$made([new MaybeManaged()]).length', "E1003", 'field "MaybeManaged.value" is not Portable');
			rejected('Bytes.$made([new Box()]).length', "E1003", "type Box is not Portable");
			rejected('Bytes.$made([new Pair<String>("")]).length', "E1003", "is not Portable");
		}
		interpreted();
		println("PASS: Bytes struct operations reject types that are not flat, accept optional flat values, and lay out type parameters by specialization");
	}

	/** `expression`, an Int, in a program of `DECLARATIONS` with `bytes` in scope, fails with `code` and a message with `text`. */
	static function rejected(expression:String, code:String, text:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			DECLARATIONS + 'function main():Int { var bytes = Bytes.alloc(64); $expression; return 0; }');
		try {
			compiler.compile("Main");
		} catch (error:CompileError) {
			var message = error.diagnostic.message;
			if (error.diagnostic.code != code || !message.contains(text))
				throw '$expression: expected $code with "$text", got ${error.diagnostic.code}: $message';
			return;
		}
		throw '$expression was accepted';
	}

	/** Sizes and alignments, of concrete types and of a generic function's parameter, as the IR interpreter computes them. */
	static function interpreted():Void {
		var program = Frontend.compile("import std.bytes.Bytes;\n"
			+ "struct Inner { public var a:Int16; public var b:UInt8; public function new() { a = 0; b = 0; } }\n"
			+ "struct Outer { public var flag:Bool; public var wide:Int64; public var inner:Inner; public var single:Float32;"
			+ " public function new() { flag = false; wide = 0; inner = new Inner(); single = 0; } }\n"
			+ "function stride<T>(count:Int):Int return count * Bytes.sizeOf<T>() + Bytes.alignOf<T>();\n"
			+ "function main():Int return Bytes.sizeOf<Inner>() * 1000000 + Bytes.sizeOf<Outer>() * 1000"
			+ " + stride<Outer>(2) * 10 + Bytes.alignOf<Inner>();\n");
		// Inner: 4 bytes, 2-aligned; Outer: flag 0, wide 8, inner 16, single 20, 24 bytes, 8-aligned; stride 2 * 24 + 8.
		var result:Int = new IrInterpreter(program).run(Frontend.functionName("main"));
		if (result != 4 * 1000000 + 24 * 1000 + 56 * 10 + 2)
			throw 'interpreted layouts gave $result';
		// A generic struct has a layout for each instance: 1, padding to 4, 4; that and a byte, 9 rounded up to 12.
		program = Frontend.compile("import std.bytes.Bytes;\n"
			+ "struct Pair<A, B> { public var a:A; public var b:B; public function new(a:A, b:B) { this.a = a; this.b = b; } }\n"
			+ "function size<T>():Int return Bytes.sizeOf<Pair<Pair<UInt8, T>, UInt8>>();\n"
			+ "function main():Int return Bytes.sizeOf<Pair<UInt8, Int>>() * 10000 + size<Int>() * 100"
			+ " + Bytes.alignOf<Pair<UInt8, Int64>>();\n");
		result = new IrInterpreter(program).run(Frontend.functionName("main"));
		if (result != 8 * 10000 + 12 * 100 + 8)
			throw 'interpreted generic layouts gave $result';
	}
}
