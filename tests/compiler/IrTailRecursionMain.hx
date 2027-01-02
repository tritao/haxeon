import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.passes.cleanup.IrTailRecursion;

class IrTailRecursionMain {
	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function runPass(fn:IrFunction):{changed:Bool, result:IrFunction} {
		var edit = IrBodyEdit.openCopy(fn.body), body = edit.acquire();
		var changed = IrTailRecursion.runBody(body, fn.name);
		var result = changed ? IrFunction.ofOwnedBody(edit.publish(true), fn) : {edit.discard();
		fn;
		};
		if (changed) {
			var program = new IrProgram(result.name);
			var nodeType:IrType = Obj(SymbolTable.intern("Node"));
			program.objects = [
				{
					name: "Node",
					isValue: false,
					base: null,
					interfaces: [],
					fields: [{name: "left", type: nodeType}, {name: "right", type: nodeType}],
					methods: []
				}
			];
			program.functions = [result];
			IrVerifier.verify(program);
		}
		return {changed: changed, result: result};
	}

	static function countOpcode(fn:IrFunction, opcode:IrOpcode):Int {
		return IrRows.count(fn, opcode);
	}

	static function countSelfCalls(fn:IrFunction):Int {
		var count = 0;
		for (row in IrRows.of(fn, IrOpcode.Call)) {
			if (fn.body.symbol(row).name == fn.name)
				count++;
		}
		return count;
	}

	static function buildGcd():IrFunction {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("b", I32);
		var base = b.createBlock();
		var rec = b.createBlock();
		var isZero = b.equal(c, b.constInt(0));
		b.branch(isZero, base, rec);
		b.select(base);
		b.returnValue(a);
		b.select(rec);
		var next = b.call("gcd", [c, b.mod(a, c)], I32);
		b.returnValue(next);
		return b.finish("gcd", I32, Ordinary);
	}

	static function buildVoidCountdown():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var rec = b.createBlock();
		var cond = b.lessEqual(n, b.constInt(0));
		b.branch(cond, done, rec);
		b.select(done);
		b.returnVoid();
		b.select(rec);
		b.call("countdown", [b.sub(n, b.constInt(1))], Void);
		b.returnVoid();
		return b.finish("countdown", Void, Ordinary);
	}

	static function buildSumAdd(reversed:Bool):IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var rec = b.createBlock();
		b.branch(b.lessEqual(n, b.constInt(0)), done, rec);
		b.select(done);
		b.returnValue(b.constInt(0));
		b.select(rec);
		var r = b.call("sumAdd", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(reversed ? b.add(r, n) : b.add(n, r));
		return b.finish("sumAdd", I32, Ordinary);
	}

	static function buildNodeCheck():IrFunction {
		var nodeType:IrType = Obj(SymbolTable.intern("Node"));
		var b = new IrBuilder();
		var self = b.argument("this", nodeType);
		var leaf = b.createBlock();
		var recurse = b.createBlock();
		var left = b.fieldGet(self, "left", nodeType);
		var right = b.fieldGet(self, "right", nodeType);
		var isLeaf = b.equal(left, b.constNull(nodeType));
		b.branch(isLeaf, leaf, recurse);
		b.select(leaf);
		b.returnValue(b.constInt(1));
		b.select(recurse);
		var l = b.call("Node.check", [left], I32);
		var r = b.call("Node.check", [right], I32);
		var pair = b.add(l, r);
		var total = b.add(b.constInt(1), pair);
		b.returnValue(total);
		return b.finish("Node.check", I32, Ordinary);
	}

	static function buildFactMul():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var rec = b.createBlock();
		b.branch(b.lessEqual(n, b.constInt(1)), done, rec);
		b.select(done);
		b.returnValue(b.constInt(1));
		b.select(rec);
		var r = b.call("fact", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(b.mul(n, r));
		return b.finish("fact", I32, Ordinary);
	}

	static function buildSum64Add():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I64);
		var done = b.createBlock();
		var rec = b.createBlock();
		b.branch(b.lessEqual(n, b.constInt64(0, 0)), done, rec);
		b.select(done);
		b.returnValue(b.constInt64(0, 0));
		b.select(rec);
		var r = b.call("sum64", [b.sub(n, b.constInt64(0, 1))], I64);
		b.returnValue(b.add(n, r));
		return b.finish("sum64", I64, Ordinary);
	}

	static function buildMixedDirectAndAdd():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var even = b.createBlock();
		var odd = b.createBlock();
		var checkEven = b.createBlock();
		b.branch(b.lessEqual(n, b.constInt(0)), done, checkEven);
		b.select(done);
		b.returnValue(b.constInt(0));
		b.select(checkEven);
		b.branch(b.equal(b.mod(n, b.constInt(2)), b.constInt(0)), even, odd);
		b.select(even);
		b.returnValue(b.call("mixedSum", [b.sub(n, b.constInt(1))], I32));
		b.select(odd);
		var r = b.call("mixedSum", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(b.add(n, r));
		return b.finish("mixedSum", I32, Ordinary);
	}

	static function buildFloatAdd(type:IrType):IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", type);
		var done = b.createBlock();
		var rec = b.createBlock();
		var zero = b.constFloat(0.0);
		if (type == F32)
			zero = b.floatToFloat(zero, F32);
		b.branch(b.lessEqual(n, zero), done, rec);
		b.select(done);
		b.returnValue(zero);
		b.select(rec);
		var one = b.constFloat(1.0);
		if (type == F32)
			one = b.floatToFloat(one, F32);
		var r = b.call("sumFloat", [b.sub(n, one)], type);
		b.returnValue(b.add(n, r));
		return b.finish("sumFloat", type, Ordinary);
	}

	static function buildMixedAddMul():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var check = b.createBlock();
		var addBlk = b.createBlock();
		var mulBlk = b.createBlock();
		b.branch(b.lessEqual(n, b.constInt(0)), done, check);
		b.select(done);
		b.returnValue(b.constInt(1));
		b.select(check);
		b.branch(b.equal(b.bitAnd(n, b.constInt(1)), b.constInt(0)), addBlk, mulBlk);
		b.select(addBlk);
		var r1 = b.call("mixedOp", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(b.add(n, r1));
		b.select(mulBlk);
		var r2 = b.call("mixedOp", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(b.mul(n, r2));
		return b.finish("mixedOp", I32, Ordinary);
	}

	static function buildTryCatch():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var done = b.createBlock();
		var rec = b.createBlock();
		var handler = b.createBlock();
		var endTry = b.createBlock();
		b.beginTry(handler, endTry, false);
		b.branch(b.lessEqual(n, b.constInt(0)), done, rec);
		b.select(done);
		b.returnValue(b.constInt(0));
		b.select(rec);
		var r = b.call("tryRec", [b.sub(n, b.constInt(1))], I32);
		b.returnValue(r);
		b.select(handler);
		b.caught(Dyn);
		b.returnValue(b.constInt(-1));
		b.select(endTry);
		b.returnValue(b.constInt(0));
		return b.finish("tryRec", I32, Ordinary);
	}

	static function buildNonSelfCall():IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		b.returnValue(b.call("other", [n], I32));
		return b.finish("caller", I32, Ordinary);
	}

	static function buildThrowing():IrFunction {
		var b = new IrBuilder();
		var depth = b.argument("depth", I32);
		var fail = b.createBlock();
		var recurse = b.createBlock();
		b.branch(b.equal(depth, b.constInt(2)), fail, recurse);
		b.select(fail);
		b.throwValue(b.constString("failed"));
		b.select(recurse);
		var next = b.add(depth, b.constInt(1));
		var rec = b.call("fail", [next], I32);
		b.returnValue(b.add(rec, b.constInt(1)));
		return b.finish("fail", I32, Ordinary);
	}

	static function buildMergedExitNodeCheck():IrFunction {
		var nodeType:IrType = Obj(SymbolTable.intern("Node"));
		var b = new IrBuilder();
		var self = b.argument("this", nodeType);
		var leaf = b.createBlock();
		var recurse = b.createBlock();
		var exit = b.createBlock();
		var left = b.fieldGet(self, "left", nodeType);
		var right = b.fieldGet(self, "right", nodeType);
		var isLeaf = b.equal(left, b.constNull(nodeType));
		b.branch(isLeaf, leaf, recurse);
		b.select(leaf);
		var oneLeaf = b.constInt(1);
		b.jump(exit);
		b.select(recurse);
		var l = b.call("Node.check", [left], I32);
		var r = b.call("Node.check", [right], I32);
		var pair = b.add(l, r);
		var total = b.add(b.constInt(1), pair);
		b.jump(exit);
		b.select(exit);
		var merged = b.phi(I32, [{block: leaf.id, value: oneLeaf}, {block: recurse.id, value: total}]);
		b.returnValue(merged);
		return b.finish("Node.check", I32, Ordinary);
	}

	static function main():Void {
		// Direct tail recursion: gcd
		var gcd = buildGcd();
		expect(IrTailRecursion.hasCandidate(gcd.body, gcd.name), "gcd must be a candidate");
		var gcdRes = runPass(gcd);
		expect(gcdRes.changed, "gcd must transform");
		expect(countSelfCalls(gcdRes.result) == 0, "gcd must eliminate self call");
		expect(countOpcode(gcdRes.result, IrOpcode.Phi) == 2, "gcd must create 2 parameter phis");
		expect(!runPass(gcdRes.result).changed, "gcd must be idempotent");

		// Direct Void tail recursion
		var cd = buildVoidCountdown();
		var cdRes = runPass(cd);
		expect(cdRes.changed, "void countdown must transform");
		expect(countSelfCalls(cdRes.result) == 0, "countdown must eliminate self call");
		expect(countOpcode(cdRes.result, IrOpcode.Phi) == 1, "countdown must create 1 parameter phi");

		// Associative I32 Add (both operand orders)
		var sum = buildSumAdd(false);
		var sumRes = runPass(sum);
		expect(sumRes.changed, "sumAdd must transform");
		expect(countSelfCalls(sumRes.result) == 0, "sumAdd must eliminate self call");
		expect(countOpcode(sumRes.result, IrOpcode.Phi) == 2, "sumAdd must create param + acc phi");

		var sumRev = buildSumAdd(true);
		var sumRevRes = runPass(sumRev);
		expect(sumRevRes.changed, "reversed sumAdd must transform");
		expect(countSelfCalls(sumRevRes.result) == 0, "reversed sumAdd must eliminate self call");

		// binarytrees Node.check: 1 + left.check() + right.check()
		var node = buildNodeCheck();
		var nodeRes = runPass(node);
		expect(nodeRes.changed, "Node.check must transform");
		expect(countSelfCalls(nodeRes.result) == 1, "Node.check must keep only left.check() call");
		expect(countOpcode(nodeRes.result, IrOpcode.Phi) == 2, "Node.check must create this + acc phi");

		// binarytrees Node.check: 1 + left.check() + right.check() (merged exit Jump -> Phi -> Return)
		var mergedNode = buildMergedExitNodeCheck();
		var mergedNodeRes = runPass(mergedNode);
		expect(mergedNodeRes.changed, "merged-exit Node.check must transform");
		expect(countSelfCalls(mergedNodeRes.result) == 1, "merged-exit Node.check must keep only left.check() call");
		expect(countOpcode(mergedNodeRes.result, IrOpcode.Phi) >= 2,
			"merged-exit Node.check must create this + acc phi");

		// Associative I32 Mul
		var fact = buildFactMul();
		var factRes = runPass(fact);
		expect(factRes.changed, "fact must transform");
		expect(countSelfCalls(factRes.result) == 0, "fact must eliminate self call");

		// Associative I64 Add
		var sum64 = buildSum64Add();
		var sum64Res = runPass(sum64);
		expect(sum64Res.changed, "sum64 must transform");
		expect(countSelfCalls(sum64Res.result) == 0, "sum64 must eliminate self call");

		// Mixed direct + Add accumulator
		var mixed = buildMixedDirectAndAdd();
		var mixedRes = runPass(mixed);
		expect(mixedRes.changed, "mixed direct+add must transform");
		expect(countSelfCalls(mixedRes.result) == 0, "mixed direct+add must eliminate both self calls");

		// Negative: F64/F32 Add (non-associative!)
		expect(!runPass(buildFloatAdd(F64)).changed, "F64 Add must NOT transform");
		expect(!runPass(buildFloatAdd(F32)).changed, "F32 Add must NOT transform");

		// Negative: mixed Add + Mul
		expect(!runPass(buildMixedAddMul()).changed, "mixed Add+Mul must NOT transform");

		// Negative: try/catch
		expect(!runPass(buildTryCatch()).changed, "try/catch must NOT transform");

		// Negative: explicit throw (preserves recursive exception stack frames)
		var throwing = buildThrowing();
		expect(!IrTailRecursion.hasCandidate(throwing.body, throwing.name), "throwing function must not be candidate");
		expect(!runPass(throwing).changed, "throwing function must NOT transform");

		// Negative: non-self call
		var nonSelf = buildNonSelfCall();
		expect(!IrTailRecursion.hasCandidate(nonSelf.body, nonSelf.name), "non-self call must not be candidate");
		expect(!runPass(nonSelf).changed, "non-self call must NOT transform");
	}
}
