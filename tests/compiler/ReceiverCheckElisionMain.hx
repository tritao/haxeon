import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.cleanup.IrReceiverCheckElision;

class ReceiverCheckElisionMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function elideChecks(fn:IrFunction):IrFunction {
		var body = fn.body.thaw();
		return IrReceiverCheckElision.runBody(body, new compiler.ir.IrPassScratch())
			? IrFunction.ofBody(body.freeze(true)) : fn;
	}

	static function expect(value:Bool, message:String):Void {
		if (!value) throw message;
	}
	static function check(b:IrBuilder, receiver:IrValue):IrValue return b.call(IrReceiverCheck.NAME, [receiver], Void);
	static function checks(fn:IrFunction):Int
		return IrRows.count(fn, IrOpcode.Call, (body, row) -> body.symbol(row).name == IrReceiverCheck.NAME);
	static function program(fn:IrFunction):IrProgram {
		var result = new IrProgram(fn.name);
		result.functions = [fn];
		result.objects = [{name: "Box", isValue: false, base: null, interfaces: [], fields: [], methods: []}];
		return result;
	}
	static function main():Void {
		var b = new IrBuilder(),
			receiver = b.argument("receiver", Obj(SymbolTable.intern("Box"))),
			fresh = b.newObject("Box");
		check(b, fresh);
		check(b, receiver);
		check(b, receiver);
		var condition = b.argument("condition", Bool),
			yes = b.createBlock(),
			no = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, yes, no);
		b.select(yes);
		check(b, receiver);
		b.jump(merge);
		b.select(no);
		b.jump(merge);
		b.select(merge);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		var fn = b.finish("main", I32, Ordinary), bytes = IrBodyCodec.encode(fn);
		var optimized = elideChecks(fn);
		expect(checks(optimized) == 1, "fresh, repeated and dominating checks are eliminated");
		expect(bytes.compare(IrBodyCodec.encode(fn)) == 0, "input remains unchanged");
		expect(elideChecks(optimized) == optimized, "pass is idempotent");
		var p = program(optimized);
		IrVerifier.verify(p);
		var threw = false;
		try new IrInterpreter(p).run("main", [null, true]) catch (_:Dynamic) threw = true;
		expect(threw, "first check must still reject null");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		condition = b.argument("condition", Bool);
		yes = b.createBlock();
		no = b.createBlock();
		merge = b.createBlock();
		b.branch(condition, yes, no);
		b.select(yes);
		check(b, receiver);
		b.jump(merge);
		b.select(no);
		b.jump(merge);
		b.select(merge);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		fn = b.finish("main", I32, Ordinary);
		optimized = elideChecks(fn);
		expect(checks(optimized) == 2, "a check on only one predecessor does not dominate the merge");
		p = program(optimized);
		IrVerifier.verify(p);
		threw = false;
		try new IrInterpreter(p).run("main", [null, false]) catch (_:Dynamic) threw = true;
		expect(threw, "unchecked branch must retain its null failure");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		condition = b.argument("condition", Bool);
		var header = b.createBlock(), body = b.createBlock(), exit = b.createBlock();
		check(b, receiver);
		b.jump(header);
		b.select(header);
		b.branch(condition, body, exit);
		b.select(body);
		check(b, receiver);
		b.jump(header);
		b.select(exit);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		fn = b.finish("main", I32, Ordinary);
		optimized = elideChecks(fn);
		expect(checks(optimized) == 1, "a pre-loop check dominates checks on both loop and exit edges");
		IrVerifier.verify(program(optimized));

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		condition = b.argument("condition", Bool);
		header = b.createBlock();
		body = b.createBlock();
		exit = b.createBlock();
		b.jump(header);
		b.select(header);
		b.branch(condition, body, exit);
		b.select(body);
		check(b, receiver);
		b.jump(header);
		b.select(exit);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		fn = b.finish("main", I32, Ordinary);
		optimized = elideChecks(fn);
		expect(checks(optimized) == 2, "a back-edge check must not justify the first iteration or exit");
		p = program(optimized);
		IrVerifier.verify(p);
		threw = false;
		try new IrInterpreter(p).run("main", [null, false]) catch (_:Dynamic) threw = true;
		expect(threw, "zero iterations still check the receiver");

		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var checked = check(b, receiver);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		var binding:IrDebugBinding = {
			identity: "checked",
			name: "checked",
			value: checked,
			anchor: compiler.core.SourceAnchor.file("test.hx"),
			scopeStart: 0,
			scopeEnd: 1
		};
		fn = b.finish("main", I32, Ordinary, [binding]);
		optimized = elideChecks(fn);
		expect(checks(optimized) == 1, "a debug-referenced check remains defined");

		// A handler is entered from anywhere in its try region, before the check there may have run: no fact reaches it. The
		// protected body's own successors still see the check.
		b = new IrBuilder();
		receiver = b.argument("receiver", Obj(SymbolTable.intern("Box")));
		var protectedBody = b.createBlock(), handler = b.createBlock(), afterTry = b.createBlock();
		b.beginTry(handler, afterTry, false);
		b.jump(protectedBody);
		b.select(protectedBody);
		check(b, receiver);
		b.jump(afterTry);
		b.select(handler);
		b.caught(Dyn);
		check(b, receiver);
		b.returnValue(b.constInt(1));
		b.select(afterTry);
		b.endTry(handler, false);
		check(b, receiver);
		b.returnValue(b.constInt(42));
		fn = b.finish("main", I32, Ordinary);
		expect(checks(elideChecks(fn)) == 2, "a catch handler does not inherit its try region's check facts");
		Sys.println("PASS: receiver checks preserve null failures across control flow");
	}
}
