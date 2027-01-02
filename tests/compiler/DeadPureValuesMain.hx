import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.cleanup.IrDeadPureValues;

class DeadPureValuesMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function removeDeadValues(fn:IrFunction):IrFunction {
		var edit = IrBodyEdit.openCopy(fn.body), body = edit.acquire();
		if (IrDeadPureValues.runBody(body, new compiler.ir.IrPassScratch()))
			return IrFunction.ofBody(edit.publish(true));
		edit.discard();
		return fn;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition) throw message;
	}

	static function main():Void {
		var b = new IrBuilder(), input = b.argument("x", I32);
		var dead = b.add(b.constInt(2), b.constInt(3));
		b.mul(dead, b.constInt(4));
		var debug = b.constInt(7), zero = b.constInt(0);
		b.div(input, zero); // Division may trap even if its result is unused.
		b.call("effect", [input], I32); // Calls remain observable.
		b.returnValue(input);
		var binding:IrDebugBinding = {
			identity: "debug",
			name: "debug",
			value: debug,
			anchor: compiler.core.SourceAnchor.file("test.hx"),
			scopeStart: 0,
			scopeEnd: 1
		};
		var fn = b.finish("test", I32, Ordinary, [binding]);
		var before = IrBodyCodec.encode(fn), result = removeDeadValues(fn);
		expect(before.compare(IrBodyCodec.encode(fn)) == 0, "input was mutated");
		expect(IrRows.instructions(result, 0).length == 4,
			"dead chain removed, debug value, divisor, division and call retained");
		expect(result.body.bindingValue(0) == debug.id, "debug value remains defined");
		expect(removeDeadValues(result) == result, "unchanged result retains identity");

		b = new IrBuilder();
		var condition = b.argument("condition", Bool),
			left = b.createBlock(),
			right = b.createBlock(),
			merge = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		var a = b.constInt(40);
		b.jump(merge);
		b.select(right);
		var c = b.constInt(41);
		b.jump(merge);
		b.select(merge);
		var chosen = b.phi(I32, [{block: left.id, value: a}, {block: right.id, value: c}]);
		b.returnValue(b.add(chosen, b.constInt(2)));
		fn = b.finish("main", I32, Ordinary);
		var program = new IrProgram("main");
		program.functions = [removeDeadValues(fn)];
		IrVerifier.verify(program);
		var interpreter = new IrInterpreter(program);
		expect(interpreter.run("main", [true]) == 42 && interpreter.run("main", [false]) == 43,
			"phi operands survive on both edges");
		b = new IrBuilder();
		b.valueInit("Point"); // An unused default value has no effect.
		var liveValue = b.valueInit("Point"), field = b.constInt(1);
		b.fieldSet(liveValue, "x", field);
		b.returnValue(field);
		fn = b.finish("values", I32, Ordinary);
		result = removeDeadValues(fn);
		var initializers = IrRows.count(result, IrOpcode.ValueInit), stores = IrRows.count(result, IrOpcode.FieldSet);
		expect(initializers == 1 && stores == 1, "dead defaults are removed and field writes keep their initializer");
		println("PASS: dead pure values preserve effects, debug bindings and live phi inputs");
	}
}
