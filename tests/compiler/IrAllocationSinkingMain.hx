import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.objects.IrAllocationSinking;

/**
 * Unit tests for `IrAllocationSinking`: an allocation moves past the calls between it and its first use, and stays where no
 * call separates them, where the block does not use it, and in a function with an exception handler.
 */
class IrAllocationSinkingMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function pairType():IrType
		return Obj(SymbolTable.intern("Pair"));

	static function sink(fn:IrFunction):IrFunction {
		var scratch = new IrPassScratch(), body = fn.encodedBody();
		if (!IrAllocationSinking.mayHaveCandidates(body))
			return fn;
		var edited = IrAllocationSinking.run(body, () -> IrBodyEdit.acquireBody(body, scratch.bodyBuilder));
		return edited == null ? fn : IrFunction.ofOwnedBody(edited, fn);
	}

	/** The opcodes of `body`'s allocations, calls and field stores, in order. */
	static function shape(body:IrBody):String {
		var out:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.NewObject: out.push("new");
					case IrOpcode.Call: out.push("call");
					case IrOpcode.FieldSet: out.push("set");
					default:
				}
				row = body.nextRow(row);
			}
		}
		return out.join(" ");
	}

	static function child():IrFunction {
		var b = new IrBuilder();
		b.returnValue(b.constInt(20));
		return b.finish("child", I32, Ordinary);
	}

	static function run(functions:Array<IrFunction>):Dynamic {
		var program = new IrProgram("main");
		program.objects = [
			{
				name: "Pair",
				base: null,
				interfaces: [],
				isValue: false,
				fields: [
					{name: "left", type: I32, nativeLayout: null},
					{name: "right", type: I32, nativeLayout: null}
				],
				methods: []
			}
		];
		program.functions = functions;
		IrVerifier.verify(program);
		return new IrInterpreter(program).run("main", []);
	}

	static function check(name:String, fn:IrFunction, before:String, after:String):Void {
		expect(shape(fn.encodedBody()) == before, '$name: built ${shape(fn.encodedBody())}');
		var result = sink(fn);
		expect(shape(result.encodedBody()) == after, '$name: expected $after, got ${shape(result.encodedBody())}');
		var expected = run([fn, child()]), got = run([result, child()]);
		expect(got == expected, '$name: expected $expected, got $got');
	}

	static function testSinksPastCalls():Void {
		var b = new IrBuilder();
		var pair = b.newObject("Pair");
		var left = b.call("child", [], I32), right = b.call("child", [], I32);
		b.fieldSet(pair, "left", left);
		b.fieldSet(pair, "right", right);
		b.returnValue(b.add(b.fieldGet(pair, "left", I32), b.fieldGet(pair, "right", I32)));
		check("two calls", b.finish("main", I32, Ordinary), "new call call set set", "call call new set set");
	}

	static function testSinksEachOfTwo():Void {
		var b = new IrBuilder();
		var outer = b.newObject("Pair");
		var value = b.call("child", [], I32);
		var inner = b.newObject("Pair");
		var other = b.call("child", [], I32);
		b.fieldSet(inner, "left", other);
		b.fieldSet(outer, "left", value);
		b.returnValue(b.add(b.fieldGet(outer, "left", I32), b.fieldGet(inner, "left", I32)));
		check("two objects", b.finish("main", I32, Ordinary), "new call new call set set", "call call new set new set");
	}

	static function testStaysWithoutCall():Void {
		var b = new IrBuilder();
		var value = b.call("child", [], I32);
		var pair = b.newObject("Pair");
		b.fieldSet(pair, "left", value);
		b.returnValue(b.fieldGet(pair, "left", I32));
		check("no call between", b.finish("main", I32, Ordinary), "call new set", "call new set");
	}

	static function testStaysWhenUsedInALaterBlock():Void {
		var b = new IrBuilder();
		var pair = b.newObject("Pair");
		var value = b.call("child", [], I32);
		var next = b.createBlock();
		b.jump(next);
		b.select(next);
		b.fieldSet(pair, "left", value);
		b.returnValue(b.fieldGet(pair, "left", I32));
		check("used in a later block", b.finish("main", I32, Ordinary), "new call set", "new call set");
	}

	static function testLeavesHandlers():Void {
		var b = new IrBuilder();
		var pair = b.newObject("Pair");
		var body = b.createBlock(), catchBlock = b.createBlock(), after = b.createBlock(), done = b.createBlock();
		b.beginTry(catchBlock, after, false);
		b.jump(body);
		b.select(body);
		var value = b.call("child", [], I32);
		b.fieldSet(pair, "left", value);
		b.jump(after);
		b.select(after);
		b.endTry(catchBlock, false);
		b.jump(done);
		b.select(catchBlock);
		b.caught(Dyn);
		b.jump(done);
		b.select(done);
		b.returnValue(b.fieldGet(pair, "left", I32));
		check("handler", b.finish("main", I32, Ordinary), "new call set", "new call set");
	}

	public static function main():Void {
		testSinksPastCalls();
		testSinksEachOfTwo();
		testStaysWithoutCall();
		testStaysWhenUsedInALaterBlock();
		testLeavesHandlers();
		println("IrAllocationSinking ok");
	}
}
