import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.passes.scalars.IrScalarWordBits;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;
class InlineEnumScalarWordBoundaryMain {
	static function tempRoot():String {
		var root = Environment.variable("TMPDIR");
		return root == null ? "/tmp" : root;
	}
	static final uniqueStem = "InlineEnumScalarWordBoundaryMain-" + SystemRandom.next(0x7fffffff) + "-";
	static function reject(label:String, create:IrBuilder->Void, expected:String):Void {
		var b = new IrBuilder();
		create(b);
		b.returnValue(b.constInt(42));
		var p = new IrProgram("main");
		p.objects = [{name: "Owner", isValue: false, base: null, interfaces: [], methods: [], fields: []}];
		p.functions = [b.finish("main", I32, Ordinary)];
		var error = "";
		try compiler.ir.IrVerifier.verify(p) catch (e:Dynamic) error = ValueText.of(e);
		if (!error.contains(expected)) throw label + ": " + error;
		println("PASS: rejects " + label);
	}
	static function main():Void {
		reject("managed object in scalar word", b -> {
			b.call(IrScalarWordBits.PACK, [b.newObject("Owner")], I64);
		}, "Invalid scalar word transport signature");
		reject("Dynamic in scalar word", b -> {
			b.call(IrScalarWordBits.PACK, [b.constNull(Dyn)], I64);
		}, "Invalid scalar word transport signature");
		reject("scalar bits decoded as managed object", b -> {
			b.call(IrScalarWordBits.UNPACK, [b.constInt(0, I64)], Obj(SymbolTable.intern("Owner")));
		}, "Invalid scalar word transport signature");
		reject("wrong scalar word arity", b -> {
			b.call(IrScalarWordBits.PACK, [], I64);
		}, "Invalid scalar word transport signature");
		reject("word transport as C native", b -> {
			b.cNativeCall(IrScalarWordBits.UNPACK, [b.constInt(0, I64)], RawPtr);
		}, "Scalar word transport is not a C native");
		var b = new IrBuilder();
		b.call(IrScalarWordBits.PACK, [b.constNull(Abstract(SymbolTable.intern("native_callback")))], I64);
		b.returnValue(b.constInt(42));
		var p = new IrProgram("main");
		p.functions = [b.finish("main", I32, Ordinary)];
		compiler.ir.IrVerifier.verify(p);
		var error = "";
		try compiler.backend.hl.lower.HlLower.lower(p) catch (e:Dynamic) error = ValueText.of(e);
		if (!error.contains("HashLink callbacks belong in the reference lane"))
			throw "HashLink callback word escape: " + error;
		println("PASS: HashLink callback handles cannot enter scalar words");
	}
}
