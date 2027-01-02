import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrPosition;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.cleanup.IrJumpThreading;

class JumpThreadingMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function threadJumps(fn:IrFunction):IrFunction {
		var edit = IrBodyEdit.openCopy(fn.body), body = edit.acquire();
		if (IrJumpThreading.runBody(body, new compiler.ir.IrPassScratch()))
			return IrFunction.ofBody(edit.publish(true));
		edit.discard();
		return fn;
	}

	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function threadConstantBranches(fn:IrFunction):IrFunction {
		var edit = IrBodyEdit.openCopy(fn.body), body = edit.acquire();
		if (IrJumpThreading.threadConstantBranchesBody(body, new compiler.ir.IrPassScratch()))
			return IrFunction.ofBody(edit.publish(true));
		edit.discard();
		return fn;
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
		var frozen = fn.freezeBody(), before = IrBodyCodec.encode(fn);
		var edges = new compiler.ir.PhiEdges(), builder = new compiler.ir.IrBodyBuilder();
		var split = edges.splitBody(frozen, builder);
		expect(split.blockCount() == frozen.blockCount() + 1 && split.layoutDifference() == null,
			"split only the branch edge into the phi");
		expect(edges.splitBody(split, builder) == split, "splitting edges twice keeps the same body");
		verify(IrFunction.ofBody(split.freeze(true)), 41, 40);
		expect(IrBodyCodec.encode(fn).compare(before) == 0, "edge splitting preserves the frozen source");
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

		// The bypassed predecessor is the first phi input. Its replacement must follow the surviving input.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(40);
		var source = b.createBlock();
		bridge = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, source, exit);
		b.select(source);
		second = b.constInt(41);
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: bridge.id, value: second}, {block: 0, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		fn.freezeBody();
		optimized = threadJumps(fn);
		var threaded = optimized.body, merged = threaded.firstRow(2);
		expect(threaded.blockCount() == 3 && threaded.operandCount(merged) == 2 && threaded.auxInt(merged, 0) == 0
			&& threaded.auxInt(merged, 1) == source.id, "redirected input keeps append-then-remove order");
		verify(optimized, 41, 40);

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
		// Both sides of the branch bypass `left` and `right` straight to `bridge`, which stays as the critical-edge split block before `exit`.
		expect(optimized.body.blockCount() == fn.body.blockCount() - 2,
			"empty branch sides shorten to the shared critical-edge bridge before a phi block");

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
		b.rowsIn(compiler.ir.IrBlockId.of(0)).endTry(0, false, IrPosition.generated("test"));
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
		// Multi-predecessor empty jump block into a phi-bearing target: both predecessors thread directly to `exit` and `mid` is removed.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(10);
		var a = b.createBlock(), c = b.createBlock(), mid = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, a, c);
		b.select(a);
		var va = b.constInt(11);
		b.jump(mid);
		b.select(c);
		var vc = b.constInt(12);
		b.jump(mid);
		b.select(mid);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: mid.id, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == fn.body.blockCount() - 1,
			"multi-predecessor empty jump block threads into phi block");
		expect([for (block in 0...optimized.body.blockCount()) optimized.body.blockId(block)].indexOf(mid.id) < 0,
			"multi-predecessor empty jump block is removed");
		verify(optimized, 10, 10);

		// Branch edge into a phi-bearing block through a 2-hop empty chain: shortens to 1 hop (preserving the
		// critical-edge split block so lowering does not re-split it with extra moves/jumps).
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(20);
		second = b.constInt(21);
		var otherSide = b.createBlock();
		var firstHop = b.createBlock();
		bridge = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, firstHop, otherSide);
		b.select(firstHop);
		b.jump(bridge);
		b.select(bridge);
		b.jump(exit);
		b.select(otherSide);
		var sideVal = b.constInt(21);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: bridge.id, value: first}, {block: otherSide.id, value: sideVal}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == fn.body.blockCount() - 1,
			"branch edge into phi block shortens multi-hop chain while keeping the critical-edge split block");
		verify(optimized, 20, 21);

		// Duplicate-predecessor safety with matching phi values: `0 -> bridge -> exit` and `0 -> exit` agree on `first`,
		// so `bridge` threads away without duplicating predecessor 0 in the phi.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(30);
		bridge = b.createBlock();
		exit = b.createBlock();
		b.branch(condition, bridge, exit);
		b.select(bridge);
		b.jump(exit);
		b.select(exit);
		b.returnValue(b.phi(I32, [{block: 0, value: first}, {block: bridge.id, value: first}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		expect(optimized.body.blockCount() == 2,
			"duplicate predecessor with matching phi values threads without duplicating phi input");
		verify(optimized, 30, 30);

		// Try-region safety: a function with BeginTry/EndTry/Catch still threads non-try empty jump blocks,
		// while preserving try-bearing blocks and BeginTry's handler/after targets (even when `after` is an empty jump).
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		var fallback = b.constInt(88);
		var tryEntry = b.createBlock(),
			tryBody = b.createBlock(),
			tryEmpty = b.createBlock(),
			tryEnd = b.createBlock(),
			handler = b.createBlock(),
			after = b.createBlock(),
			done = b.createBlock(),
			plainEmpty = b.createBlock();
		var plainWork = b.createBlock();
		b.branch(condition, tryEntry, plainWork);
		b.select(plainWork);
		var workVal = b.constInt(88);
		b.jump(plainEmpty);
		b.select(tryEntry);
		b.beginTry(handler, after);
		b.jump(tryBody);
		b.select(tryBody);
		var ok = b.constInt(77);
		b.jump(tryEmpty);
		b.select(tryEmpty);
		b.jump(tryEnd);
		b.select(tryEnd);
		b.endTry(handler);
		b.jump(after);
		b.select(handler);
		b.caught();
		b.jump(after);
		b.select(after);
		b.jump(done);
		b.select(plainEmpty);
		b.jump(done);
		b.select(done);
		b.returnValue(b.phi(I32, [{block: after.id, value: fallback}, {block: plainEmpty.id, value: fallback}]));
		fn = b.finish("main", I32, Ordinary);
		optimized = threadJumps(fn);
		var optIds = [for (block in 0...optimized.body.blockCount()) optimized.body.blockId(block)];
		expect(optIds.indexOf(tryEmpty.id) < 0, "empty jump inside try body is threaded");
		expect(optIds.indexOf(plainEmpty.id) < 0, "empty jump outside try region is threaded");
		expect(optIds.indexOf(after.id) >= 0, "BeginTry after-target empty jump block is preserved");
		expect(optIds.indexOf(handler.id) >= 0, "BeginTry handler block is preserved");
		verify(optimized, 88, 88);

		// `hasCandidate` read-only pre-check matches `runBody` on both threadable and non-threadable diamonds.
		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		first = b.constInt(50);
		second = b.constInt(51);
		var dLeft = b.createBlock(), dRight = b.createBlock(), dExit = b.createBlock();
		b.branch(condition, dLeft, dRight);
		b.select(dLeft);
		b.jump(dExit);
		b.select(dRight);
		b.jump(dExit);
		b.select(dExit);
		b.returnValue(b.phi(I32, [{block: dLeft.id, value: first}, {block: dRight.id, value: second}]));
		fn = b.finish("main", I32, Ordinary);
		var scratch = new compiler.ir.IrPassScratch();
		expect(!IrJumpThreading.hasCandidate(fn.encodedBody(), scratch),
			"non-mergeable critical-edge diamond with conflicting phi inputs has no threadable candidate");
		expect(threadJumps(fn) == fn, "non-mergeable critical-edge diamond remains unchanged");
		verify(fn, 50, 51);

		b = new IrBuilder();
		condition = b.argument("condition", Bool);
		var hMid = b.createBlock(), hEnd = b.createBlock();
		b.jump(hMid);
		b.select(hMid);
		b.jump(hEnd);
		b.select(hEnd);
		b.returnValue(b.constInt(99));
		fn = b.finish("main", I32, Ordinary);
		expect(IrJumpThreading.hasCandidate(fn.encodedBody(), scratch),
			"linear empty jump chain reports hasCandidate == true");
		optimized = threadJumps(fn);
		expect(!IrJumpThreading.hasCandidate(optimized.encodedBody(), scratch),
			"after threading, hasCandidate reports false");
		verify(optimized, 99, 99);

		println("PASS: jump threading preserves phi edges and exception regions, and threads branches on constants");
	}
}
