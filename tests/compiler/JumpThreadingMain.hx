import compiler.ir.codec.IrBodyCodec;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrPosition;
import compiler.ir.model.SourceProvenance;
import compiler.ir.passes.cleanup.IrJumpThreading;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

class JumpThreadingMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function threadJumps(fn:IrFunction):IrFunction {
		var body = fn.body.thaw();
		return IrJumpThreading.runBody(body, new compiler.ir.model.IrPassScratch())
			? IrFunction.ofBody(body.freeze(true)) : fn;
	}

	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function threadConstantBranches(fn:IrFunction):IrFunction {
		var body = fn.body.thaw();
		return IrJumpThreading.threadConstantBranchesBody(body, new compiler.ir.model.IrPassScratch())
			? IrFunction.ofBody(body.freeze(true)) : fn;
	}

	static function expect(value:Bool, message:String):Void {
		if (!value) throw message;
	}
	static function verify(fn:IrFunction, whenTrue:Int, whenFalse:Int):Void {
		var program = new IrProgram("main");
		program.functions = [fn];
		IrVerifier.verify(program);
		var interpreter = new IrInterpreter(program);
		expect(interpreter.run("main", [true]) == whenTrue && interpreter.run("main", [false]) == whenFalse,
			"edge values changed");
	}
	static function main():Void {
		var b = new IrBuilder(),
			condition = b.argument("condition", Bool),
			first = b.constInt(40),
			second = b.constInt(41);
		var bridge = b.createBlock(), exit = b.createBlock();
		b.branch(condition, bridge, exit);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: 0, value: first}, {block: bridge.id, value: second}]));
		var fn = b.finish("main", I32, Ordinary);
		expect(threadJumps(fn) == fn, "branch edges are not rewritten");
		verify(fn, 41, 40);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		bridge = b.createBlock();
		exit = b.createBlock();
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: bridge.id, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		var bytes = IrBodyCodec.encode(fn), optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == 2, "linear edges thread through the empty block");
		expect(bytes.compare(IrBodyCodec.encode(fn)) == 0, "input remains unchanged");
		expect(threadJumps(optimized) == optimized, "pass is idempotent");
		verify(optimized, 42, 42);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(40);
		second = b.constInt(41);
		var path = b.createBlock();
		bridge = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, path, exit);
		b.select(path);
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: 0, value: first}, {block: bridge.id, value: second}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == 3, "threaded linear predecessor replaces the phi edge");
		verify(optimized, 41, 40);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		var left = b.createBlock(), right = b.createBlock();
		bridge = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, left, right);
		b.select(left);
		b.jump(bridge);
		b.select(right);
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: bridge.id, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		verify(optimized, 42, 42);
		// Both sides of the branch only jump to `bridge`, which has no phis: the branch goes there itself.
		expect(optimized.body.blockCount() == fn.body.blockCount() - 2,
			"empty branch sides thread to a block without phis");

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		bridge = b.createBlock();
		exit = b.createBlock();
		var unreachable = b.createBlock();
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(first);
		b.select(unreachable);
		b.jump(bridge);
		fn = b.finish("main", I32, Ordinary);
		expect(threadJumps(fn) == fn, "an unreachable predecessor cannot be left pointing at a removed block");

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		for (_ in 0...128) {
			var next = b.createBlock();
			b.jump(next);
			b.select(next);
		}
		b.returnValue(first);
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == 2, "a whole linear chain is threaded in one analysis");
		verify(optimized, 42, 42);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		var firstBridge = b.createBlock(), secondBridge = b.createBlock();
		exit = b.createBlock();
		b.jump(firstBridge);
		b.select(firstBridge);
		b.jump(secondBridge);
		b.select(secondBridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: secondBridge.id, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == 2,
			"a chain of removed blocks maps its final phi to the original predecessor");
		verify(optimized, 42, 42);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(42);
		bridge = b.createBlock();
		exit = b.createBlock();
		b.rowsIn(compiler.ir.model.IrBlockId.of(0)).endTry(0, false, IrPosition.of(SourceProvenance.generated("test")));
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(first);
		fn = b.finish("main", I32, Ordinary);
		expect(threadJumps(fn) == fn, "handler-bearing functions remain unchanged");

		// Both sides of a branch reach a phi block through chains of empty blocks: bridging them would give the phi two inputs
		// from the branch, so neither side is bridged to it.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(40);
		second = b.constInt(41);
		var leftHead = b.createBlock(),
			leftTail = b.createBlock(),
			rightHead = b.createBlock(),
			rightTail = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, leftHead, rightHead);
		b.select(leftHead);
		b.jump(leftTail);
		b.select(leftTail);
		b.jump(exit);
		b.select(rightHead);
		b.jump(rightTail);
		b.select(rightTail);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: leftTail.id, value: first}, {block: rightTail.id, value: second}]));
		fn = b.finish("main", I32, Ordinary);
		verify(threadJumps(fn), 40, 41);

		// A branch side that only jumps to a block without phis goes there directly.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		var empty = b.createBlock(), yes = b.createBlock(), no = b.createBlock();
		b.branch(condition, empty, no);
		b.select(empty);
		b.jump(yes);
		b.select(yes);
		b.returnValue(b.constInt(1));
		b.select(no);
		b.returnValue(b.constInt(2));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == fn.body.blockCount() - 1,
			"a conditional edge threads past an empty block");
		verify(optimized, 1, 2);

		// `condition || false` made into a Bool and branched on: each constant goes to its side, and the phi block is gone.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		var whenTrue = b.createBlock(), whenFalse = b.createBlock(), join = b.createBlock();
		yes = b.createBlock();
		no = b.createBlock();
		b.branch(condition, whenTrue, whenFalse);
		b.select(whenTrue);
		var t = b.constBool(true);
		b.jump(join);
		b.select(whenFalse);
		var f = b.constBool(false);
		b.jump(join);
		b.select(join);
		b.branch(b.phi(Bool, [{block: whenTrue.id, value: t}, {block: whenFalse.id, value: f}]), yes, no);
		b.select(yes);
		b.returnValue(b.constInt(1));
		b.select(no);
		b.returnValue(b.constInt(2));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadConstantBranches(fn);
		expect([for (block in 0...optimized.body.blockCount()) optimized.body.blockId(block)].indexOf(join.id) < 0,
			"a branch on constant phi inputs is threaded");
		verify(optimized, 1, 2);
		// The side a constant selects has a phi: the threaded predecessor gives it what the skipped block gave.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		var viaConstant = b.createBlock(), other = b.createBlock();
		join = b.createBlock();
		var merge = b.createBlock(), never = b.createBlock();
		var five = b.constInt(5);
		b.branch(condition, viaConstant, other);
		b.select(viaConstant);
		var constant = b.constBool(true);
		b.jump(join);
		b.select(other);
		var seven = b.constInt(7);
		b.jump(merge);
		b.select(join);
		b.branch(b.phi(Bool, [{block: viaConstant.id, value: constant}]), merge, never);
		b.select(merge);
		b.returnValue(b.phi(I32, [{block: join.id, value: five}, {block: other.id, value: seven}]));
		b.select(never);
		b.returnValue(b.constInt(9));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadConstantBranches(fn);
		expect([for (block in 0...optimized.body.blockCount()) optimized.body.blockId(block)].indexOf(join.id) < 0,
			"a constant is threaded into a block with phis");
		verify(optimized, 5, 7);
		Sys.println("PASS: jump threading preserves phi edges and exception regions, and threads branches on constants");
	}
}
