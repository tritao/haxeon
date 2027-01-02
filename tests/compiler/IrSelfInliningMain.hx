import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.IrInliner;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.pipeline.TargetProfile;

/**
 * Unit tests for bounded 1-level self-inlining of tiny branching recursive functions in release mode:
 * - Tiny branching recursive function (2 self-calls, <= budget) self-inlines exactly 1 level in release mode
 *   (2 -> 4 self-calls, never cascades to depth 2), verifies cleanly, and preserves exact semantics.
 * - Development mode (`release = false`) does NOT self-inline.
 * - Single-call linear recursive function (< 2 self-calls) is NOT self-inlined.
 * - Large recursive function (> budget) is NOT self-inlined.
 * - Recursive function with `try`/`catch` is NOT self-inlined.
 * - Recursive function with frame-bytes allocation is NOT self-inlined.
 * - Tiny branching recursive method (`MethodCall` uniquely resolving to self) self-inlines 1 level in release mode.
 */
class IrSelfInliningMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function countSelfCalls(fn:IrFunction):Int {
		var body = fn.encodedBody();
		var count = 0;
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.Call && body.symbol(row).name == fn.name)
					count++;
				else if (op == IrOpcode.MethodCall)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	static function findFn(program:IrProgram, name:String):IrFunction {
		for (fn in program.functions)
			if (fn.name == name)
				return fn;
		throw 'missing function $name';
	}

	/** Tiny non-tail-recursive branching function: `tree(d) = d < 1 ? 1 : 1 + (tree(d - 1) ^ (tree(d - 1) << 1))`. */
	static function buildTinyTree(name:String):IrFunction {
		var b = new IrBuilder();
		var d = b.argument("d", I32);
		var base = b.createBlock(), rec = b.createBlock();
		b.branch(b.less(d, b.constInt(1)), base, rec);
		b.select(base);
		b.returnValue(b.constInt(1));
		b.select(rec);
		var d1 = b.sub(d, b.constInt(1));
		var l = b.call(name, [d1], I32);
		var r = b.call(name, [d1], I32);
		b.returnValue(b.add(b.constInt(1), b.bitXor(l, b.shiftLeft(r, b.constInt(1)))));
		return b.finish(name, I32, Ordinary);
	}

	/** Associative-Add tail-recursive branching function: must be left to `IrTailRecursion`. */
	static function buildTailRecTree(name:String):IrFunction {
		var b = new IrBuilder();
		var d = b.argument("d", I32);
		var base = b.createBlock(), rec = b.createBlock();
		b.branch(b.less(d, b.constInt(1)), base, rec);
		b.select(base);
		b.returnValue(b.constInt(1));
		b.select(rec);
		var d1 = b.sub(d, b.constInt(1));
		var l = b.call(name, [d1], I32);
		var r = b.call(name, [d1], I32);
		b.returnValue(b.add(b.constInt(1), b.add(l, r)));
		return b.finish(name, I32, Ordinary);
	}

	/** Single-call linear recursive function: `lin(n) = n < 1 ? 0 : 1 + lin(n - 1)`. */
	static function buildLinearRec(name:String):IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var base = b.createBlock(), rec = b.createBlock();
		b.branch(b.less(n, b.constInt(1)), base, rec);
		b.select(base);
		b.returnValue(b.constInt(0));
		b.select(rec);
		var sub = b.call(name, [b.sub(n, b.constInt(1))], I32);
		b.returnValue(b.add(b.constInt(1), sub));
		return b.finish(name, I32, Ordinary);
	}

	/** Large branching recursive function (> SelfInlineMaxRows). */
	static function buildLargeTree(name:String):IrFunction {
		var b = new IrBuilder();
		var d = b.argument("d", I32);
		var base = b.createBlock(), rec = b.createBlock();
		b.branch(b.less(d, b.constInt(1)), base, rec);
		b.select(base);
		b.returnValue(b.constInt(1));
		b.select(rec);
		var acc = b.sub(d, b.constInt(1));
		// Pad with > 30 instructions so total row count exceeds SelfInlineMaxRows.
		for (i in 0...25)
			acc = b.bitXor(acc, b.constInt(i));
		var d1 = b.sub(d, b.constInt(1));
		var l = b.call(name, [d1], I32);
		var r = b.call(name, [d1], I32);
		b.returnValue(b.add(acc, b.add(l, r)));
		return b.finish(name, I32, Ordinary);
	}

	/** Tiny branching recursive function containing a `try`/`catch` region. */
	static function buildTryTree(name:String):IrFunction {
		var b = new IrBuilder();
		var d = b.argument("d", I32);
		var base = b.createBlock(),
			tryEnter = b.createBlock(),
			tryBody = b.createBlock(),
			after = b.createBlock(),
			handler = b.createBlock();
		b.branch(b.less(d, b.constInt(1)), base, tryEnter);
		b.select(base);
		b.returnValue(b.constInt(1));
		b.select(tryEnter);
		b.beginTry(handler, after, false);
		b.jump(tryBody);
		b.select(tryBody);
		var d1 = b.sub(d, b.constInt(1));
		var l = b.call(name, [d1], I32);
		var r = b.call(name, [d1], I32);
		var sum = b.add(l, r);
		b.jump(after);
		b.select(after);
		b.endTry(handler, false);
		b.returnValue(sum);
		b.select(handler);
		b.caught(Dyn);
		b.returnValue(b.constInt(0));
		return b.finish(name, I32, Ordinary);
	}

	/** Tiny branching recursive function containing a `$frame-bytes` stack allocation call. */
	static function buildFrameBytesTree(name:String):IrFunction {
		var b = new IrBuilder();
		var d = b.argument("d", I32);
		var base = b.createBlock(), rec = b.createBlock();
		b.branch(b.less(d, b.constInt(1)), base, rec);
		b.select(base);
		b.returnValue(b.constInt(1));
		b.select(rec);
		b.call(IrHlFrameStorage.FRAME_BYTES, [b.constInt(8)], RawPtr);
		var d1 = b.sub(d, b.constInt(1));
		var l = b.call(name, [d1], I32);
		var r = b.call(name, [d1], I32);
		b.returnValue(b.add(l, r));
		return b.finish(name, I32, Ordinary);
	}

	static function testTinyBranchingReleaseVsDev():Void {
		// Release mode: 2 self-calls -> exactly 4 self-calls (1 level, no depth-2 cascade).
		var pRel = new IrProgram("main");
		pRel.functions.push(buildTinyTree("tree"));
		var mb = new IrBuilder();
		var n = mb.argument("n", I32);
		mb.returnValue(mb.call("tree", [n], I32));
		pRel.functions.push(mb.finish("main", I32, Ordinary));

		IrInliner.run(pRel, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pRel);
		var relTree = findFn(pRel, "tree");
		expect(countSelfCalls(relTree) == 4,
			'release tiny branching tree must expand 1 level (2 -> 4 self-calls), got ${countSelfCalls(relTree)}');

		// Verify exact runtime semantics for depths 0..6 against reference recurrence.
		function refTree(d:Int):Int {
			if (d < 1)
				return 1;
			var sub = refTree(d - 1);
			return 1 + (sub ^ (sub << 1));
		}
		var interp = new IrInterpreter(pRel);
		for (d in 0...7) {
			var expected = refTree(d);
			var got:Int = interp.run("main", [d]);
			expect(got == expected, 'tree($d): expected $expected, got $got');
		}

		// Dev mode (`release = false`): must NOT self-inline.
		var pDev = new IrProgram("main");
		pDev.functions.push(buildTinyTree("tree"));
		var mb2 = new IrBuilder();
		mb2.returnValue(mb2.call("tree", [mb2.constInt(4)], I32));
		pDev.functions.push(mb2.finish("main", I32, Ordinary));

		IrInliner.run(pDev, TargetProfile.hashLink, null, null, null, null, null, false);
		IrVerifier.verify(pDev);
		var devTree = findFn(pDev, "tree");
		expect(countSelfCalls(devTree) == 2,
			'dev mode must not self-inline (expected 2 self-calls), got ${countSelfCalls(devTree)}');
	}

	static function testRejections():Void {
		// 1. Single-call linear recursion.
		var pLin = new IrProgram("main");
		pLin.functions.push(buildLinearRec("lin"));
		var b1 = new IrBuilder();
		b1.returnValue(b1.call("lin", [b1.constInt(5)], I32));
		pLin.functions.push(b1.finish("main", I32, Ordinary));
		IrInliner.run(pLin, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pLin);
		expect(countSelfCalls(findFn(pLin, "lin")) == 1, "linear recursion must not self-inline");

		// 2. Large branching recursion (> SelfInlineMaxRows).
		var pLarge = new IrProgram("main");
		pLarge.functions.push(buildLargeTree("bigTree"));
		var b2 = new IrBuilder();
		b2.returnValue(b2.call("bigTree", [b2.constInt(3)], I32));
		pLarge.functions.push(b2.finish("main", I32, Ordinary));
		IrInliner.run(pLarge, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pLarge);
		expect(countSelfCalls(findFn(pLarge, "bigTree")) == 2, "large recursive function must not self-inline");

		// 3. Try/catch recursive function.
		var pTry = new IrProgram("main");
		pTry.functions.push(buildTryTree("tryTree"));
		var b3 = new IrBuilder();
		b3.returnValue(b3.call("tryTree", [b3.constInt(3)], I32));
		pTry.functions.push(b3.finish("main", I32, Ordinary));
		IrInliner.run(pTry, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pTry);
		expect(countSelfCalls(findFn(pTry, "tryTree")) == 2, "try/catch recursive function must not self-inline");

		// 4. Frame-bytes recursive function.
		var pFrame = new IrProgram("main");
		pFrame.natives.push({
			name: IrHlFrameStorage.FRAME_BYTES,
			library: "haxeon_runtime",
			symbol: "__frame_bytes",
			arguments: [I32],
			result: RawPtr
		});
		pFrame.functions.push(buildFrameBytesTree("frameTree"));
		var b4 = new IrBuilder();
		b4.returnValue(b4.call("frameTree", [b4.constInt(3)], I32));
		pFrame.functions.push(b4.finish("main", I32, Ordinary));
		IrInliner.run(pFrame, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pFrame);
		expect(countSelfCalls(findFn(pFrame, "frameTree")) == 2, "frame-bytes recursive function must not self-inline");

		// 5. Associative-Add tail-recursive branching function (left to IrTailRecursion).
		var pTail = new IrProgram("main");
		pTail.functions.push(buildTailRecTree("tailTree"));
		var b5 = new IrBuilder();
		b5.returnValue(b5.call("tailTree", [b5.constInt(3)], I32));
		pTail.functions.push(b5.finish("main", I32, Ordinary));
		IrInliner.run(pTail, TargetProfile.hashLinkRelease, null, null, null, null, null, true);
		IrVerifier.verify(pTail);
		expect(countSelfCalls(findFn(pTail, "tailTree")) == 2,
			"tail-recursive branching function must be left to IrTailRecursion");
	}

	static function testRecursiveMethodSelfInline():Void {
		var nodeSym = SymbolTable.intern("Node");
		var nodeType = IrType.Obj(nodeSym);
		var p = new IrProgram("main");
		p.objects.push({
			name: "Node",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [
				{name: "left", type: nodeType, nativeLayout: null},
				{name: "right", type: nodeType, nativeLayout: null}
			],
			methods: [{name: "check", functionName: IrSymbol.of("Node.check")}]
		});

		// Node.check: if (this.left == null) return 1; return 1 + left.check() + right.check();
		var cb = new IrBuilder();
		var self = cb.argument("this", nodeType);
		var leaf = cb.createBlock(), branch = cb.createBlock();
		var left = cb.fieldGet(self, "left", nodeType);
		cb.branch(cb.equal(left, cb.constNull(nodeType)), leaf, branch);
		cb.select(leaf);
		cb.returnValue(cb.constInt(1));
		cb.select(branch);
		var right = cb.fieldGet(self, "right", nodeType);
		var lc = cb.methodCall(left, "check", [], I32);
		var rc = cb.methodCall(right, "check", [], I32);
		cb.returnValue(cb.add(cb.constInt(1), cb.add(lc, rc)));
		p.functions.push(cb.finish("Node.check", I32, Ordinary));

		// main: build a depth-2 full tree (7 nodes) and call root.check().
		var mb = new IrBuilder();
		function mkLeaf():IrValue {
			var n = mb.newObject("Node");
			mb.fieldSet(n, "left", mb.constNull(nodeType));
			mb.fieldSet(n, "right", mb.constNull(nodeType));
			return n;
		}
		function mkNode(l:IrValue, r:IrValue):IrValue {
			var n = mb.newObject("Node");
			mb.fieldSet(n, "left", l);
			mb.fieldSet(n, "right", r);
			return n;
		}
		var root = mkNode(mkNode(mkLeaf(), mkLeaf()), mkNode(mkLeaf(), mkLeaf()));
		mb.returnValue(mb.methodCall(root, "check", [], I32));
		p.functions.push(mb.finish("main", I32, Ordinary));

		IrInliner.run(p, TargetProfile.wasm, null, null, null, null, null, true);
		IrVerifier.verify(p);
		var checkFn = findFn(p, "Node.check");
		expect(countSelfCalls(checkFn) == 4,
			'recursive method Node.check must expand 1 level (2 -> 4 self-calls), got ${countSelfCalls(checkFn)}');
		var got:Int = new IrInterpreter(p).run("main", []);
		expect(got == 7, 'Node.check on depth-2 tree: expected 7, got $got');
	}

	static function main():Void {
		testTinyBranchingReleaseVsDev();
		testRejections();
		testRecursiveMethodSelfInline();
		println("PASS: bounded 1-level self-inlining for tiny branching recursive functions");
	}
}
