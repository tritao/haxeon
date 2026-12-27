import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.cleanup.IrGvn;

class IrGvnMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function baseObject():IrObject {
		return {
			name: "Base",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "id", type: I32, nativeLayout: null}],
			methods: []
		};
	}

	static function boxObject():IrObject {
		return {
			name: "Box",
			base: "Base",
			interfaces: [],
			isValue: false,
			fields: [
				{name: "x", type: I32, nativeLayout: null},
				{name: "y", type: I32, nativeLayout: null}
			],
			methods: []
		};
	}

	static function valObject():IrObject {
		return {
			name: "ValBox",
			base: null,
			interfaces: [],
			isValue: true,
			fields: [
				{name: "v", type: I32, nativeLayout: null},
				{name: "w", type: I32, nativeLayout: null}
			],
			methods: []
		};
	}

	static function holderObject():IrObject {
		return {
			name: "ValHolder",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "inner", type: Obj(SymbolTable.intern("ValBox")), nativeLayout: null}],
			methods: []
		};
	}

	static function nativeValObject():IrObject {
		return {
			name: "NativeVal",
			base: null,
			interfaces: [],
			isValue: true,
			nativeLayout: {target: "x86_64-linux-gnu", size: 4, alignment: 4},
			fields: [{
				name: "n",
				type: I32,
				nativeLayout: {size: 4, alignment: 4, offset: 0, signed: true, inlineRecord: false}
			}],
			methods: []
		};
	}

	static function makeProgram(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.objects = [baseObject(), boxObject(), valObject(), holderObject(), nativeValObject()];
		program.natives = [
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			},
			{
				name: "__array_push_i32",
				library: "haxeon_runtime",
				symbol: "__array_push_i32",
				arguments: [Array(I32), I32],
				result: I32
			},
			{
				name: "__array_pop_i32",
				library: "haxeon_runtime",
				symbol: "__array_pop_i32",
				arguments: [Array(I32)],
				result: I32
			},
			{
				name: "__string_length",
				library: "haxeon_runtime",
				symbol: "__string_length",
				arguments: [Bytes],
				result: I32
			},
			{
				name: "__string_equal",
				library: "haxeon_runtime",
				symbol: "__string_equal",
				arguments: [Bytes, Bytes],
				result: Bool
			},
			{
				name: "__string_concat",
				library: "haxeon_runtime",
				symbol: "__string_concat",
				arguments: [Bytes, Bytes],
				result: Bytes
			},
			{
				name: "__bytes_length",
				library: "haxeon_runtime",
				symbol: "__bytes_length",
				arguments: [ManagedBytes],
				result: I32
			}
		];
		program.staticFields = [
			{name: "g_const", type: I32},
			{name: "g_mut", type: I32}
		];
		program.enums = [
			{
				name: "Pair",
				cases: [{name: "Two", params: [I32, I32]}]
			}
		];
		program.functions = functions;
		return program;
	}

	static function objectTable():IrObjectTable {
		var prog = new IrProgram("main");
		prog.objects = [baseObject(), boxObject(), valObject(), holderObject(), nativeValObject()];
		return IrObjectTable.ofIndex(IrProgramIndex.of(prog));
	}

	static function countOpcode(body:IrBody, op:IrOpcode):Int {
		var count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == op)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	static function countOpcodeInBlock(body:IrBody, blockId:Int, op:IrOpcode):Int {
		var count = 0;
		for (block in 0...body.blockCount()) {
			if (body.blockId(block) != blockId)
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == op)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	static function runPass(fn:IrFunction):IrFunction
		return IrGvn.rewriteBody(fn, new IrPassScratch(), objectTable());

	static function verifyAndRun(fn:IrFunction, extraFunctions:Array<IrFunction>, driver:IrFunction,
			expectedResult:Int, label:String):Void {
		var prog = makeProgram([driver, fn].concat(extraFunctions));
		IrVerifier.verify(prog);
		var interp = new IrInterpreter(prog);
		var got:Dynamic = interp.run("main", []);
		expect(got == expectedResult, '$label: expected $expectedResult, got $got');
	}

	static function makeMutateBoxHelper():IrFunction {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		b.fieldSet(box, "x", b.constInt(99));
		b.returnValue(b.constInt(0));
		return b.finish("mutate_box", I32, Ordinary);
	}

	// ---- Positive tests (MUST eliminate) ----

	static function testCommutativeAndCascade():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var d = b.argument("d", I32);

		var s1 = b.add(a, c);
		var s2 = b.add(c, a); // commutative duplicate of s1
		var p1 = b.mul(s1, d);
		var p2 = b.mul(d, s2); // cascading commutative duplicate of p1
		var x1 = b.bitXor(a, c);
		var x2 = b.bitXor(c, a); // duplicate of x1
		var res = b.add(b.add(p1, p2), b.add(x1, x2));
		b.returnValue(res);

		var raw = b.finish("comm_cascade", I32, Ordinary);
		raw.freeze(new IrBodyBuilder());
		var before = IrBodyCodec.encode(raw);
		var fn = runPass(raw);
		expect(before.compare(IrBodyCodec.encode(raw)) == 0, "frozen input function must not be mutated");

		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Mul) == 1, "cascading commutative Mul should be deduplicated to 1");
		expect(countOpcode(body, IrOpcode.BitXor) == 1, "commutative BitXor should be deduplicated to 1");
		// Original had 5 Adds (s1, s2, p1+p2, x1+x2, total); s2 is eliminated -> 4 Adds remain
		expect(countOpcode(body, IrOpcode.Add) == 4, "commutative Add s2 should be eliminated");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("comm_cascade", [driver.constInt(3), driver.constInt(5), driver.constInt(7)],
			I32));
		// s1 = 8, p1 = 56, p2 = 56, x1 = 6, x2 = 6 -> 112 + 12 = 124
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 124, "comm_cascade");
	}

	static function testNestedDominatorScopesAndPhi():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var cond1 = b.argument("cond1", Bool);
		var cond2 = b.argument("cond2", Bool);

		var entry = b.currentBlock();
		var then1 = b.createBlock();
		var inner = b.createBlock();
		var join1 = b.createBlock();
		var else1 = b.createBlock();
		var exit = b.createBlock();

		// Entry computes a + c
		var _eSum = b.add(a, c);
		b.branch(cond1, then1, else1);

		// then1 computes c + a (dominated by entry) and a * c
		b.select(then1);
		var tSum = b.add(c, a);
		var _tProd = b.mul(a, c);
		b.branch(cond2, inner, join1);

		// inner computes c * a (dominated by then1) and a + c (dominated by entry)
		b.select(inner);
		var iProd = b.mul(c, a);
		var iSum = b.add(a, c);
		var iRes = b.add(iProd, iSum);
		b.jump(join1);

		// join1 merges inner and then1 via Phi (references eliminated tSum!)
		b.select(join1);
		var jVal = b.phi(I32, [{block: then1.id, value: tSum}, {block: inner.id, value: iRes}]);
		b.jump(exit);

		// else1 computes c * a (NOT dominated by then1, MUST NOT reuse tProd!)
		// but DOES reuse eSum for a + c (dominated by entry)
		b.select(else1);
		var elProd = b.mul(c, a);
		var elSum = b.add(c, a);
		var elRes = b.sub(elProd, elSum);
		b.jump(exit);

		b.select(exit);
		var finalVal = b.phi(I32, [{block: join1.id, value: jVal}, {block: else1.id, value: elRes}]);
		b.returnValue(finalVal);

		var fn = runPass(b.finish("nested_dom", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Add) == 1, "entry Add must remain");
		expect(countOpcodeInBlock(body, then1.id, IrOpcode.Add) == 0, "then1 Add should be eliminated");
		expect(countOpcodeInBlock(body, inner.id, IrOpcode.Mul) == 0, "inner Mul should be eliminated");
		expect(countOpcodeInBlock(body, inner.id, IrOpcode.Add) == 1,
			"inner should keep only iProd+iSum Add (iSum eliminated)");
		expect(countOpcodeInBlock(body, else1.id, IrOpcode.Mul) == 1,
			"else1 Mul MUST remain (then1 does not dominate else1)");
		expect(countOpcodeInBlock(body, else1.id, IrOpcode.Add) == 0,
			"else1 Add should be eliminated (entry dominates else1)");

		var driver1 = new IrBuilder();
		driver1.returnValue(driver1.call("nested_dom",
			[driver1.constInt(4), driver1.constInt(5), driver1.constBool(true), driver1.constBool(true)], I32));
		// inner: 4*5 + (4+5) = 29
		verifyAndRun(fn, [], driver1.finish("main", I32, Ordinary), 29, "nested_dom_inner");

		var driver2 = new IrBuilder();
		driver2.returnValue(driver2.call("nested_dom",
			[driver2.constInt(4), driver2.constInt(5), driver2.constBool(false), driver2.constBool(false)], I32));
		// else1: 4*5 - (4+5) = 11
		verifyAndRun(fn, [], driver2.finish("main", I32, Ordinary), 11, "nested_dom_else");
	}

	static function testConversionsUpcastClassId():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var x = b.argument("x", I32);

		var u1 = b.upcast(box, Obj(SymbolTable.intern("Base")));
		var u2 = b.upcast(box, Obj(SymbolTable.intern("Base")));
		var cid1 = b.classId(u1);
		var cid2 = b.classId(u2); // cascades via u2 -> u1!
		var f1 = b.intToInt64(x);
		var f2 = b.intToInt64(x);
		var eq = b.equal(f1, f2);
		var res = b.add(cid1, cid2);
		var exit = b.createBlock();
		var other = b.createBlock();
		b.branch(eq, exit, other);

		b.select(exit);
		b.returnValue(res);

		b.select(other);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("conv_upcast", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Upcast) == 1, "duplicate Upcast should be eliminated");
		expect(countOpcode(body, IrOpcode.ClassId) == 1, "cascading duplicate ClassId should be eliminated");
		expect(countOpcode(body, IrOpcode.IntToInt64) == 1, "duplicate IntToInt64 should be eliminated");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.returnValue(driver.call("conv_upcast", [obj, driver.constInt(12)], I32));
		var prog = makeProgram([driver.finish("main", I32, Ordinary), fn]);
		IrVerifier.verify(prog);
	}

	static function testCrossBlockArraySizeAndFieldGet():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var cond = b.argument("cond", Bool);

		var thenB = b.createBlock();
		var elseB = b.createBlock();

		var len1 = b.arraySize(arr);
		var x1 = b.fieldGet(box, "x", I32);
		// Writing a DIFFERENT field `y` must NOT block deduplicating `box.x`
		b.fieldSet(box, "y", len1);
		b.branch(cond, thenB, elseB);

		b.select(thenB);
		var len2 = b.arraySize(arr);
		var x2 = b.fieldGet(box, "x", I32);
		b.returnValue(b.add(b.add(len1, len2), b.add(x1, x2)));

		b.select(elseB);
		b.returnValue(b.add(len1, x1));

		var fn = runPass(b.finish("rle_cross", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.ArraySize) == 1, "cross-block ArraySize should be deduplicated");
		expect(countOpcode(body, IrOpcode.FieldGet) == 1, "cross-block FieldGet(x) should be deduplicated");

		var driver = new IrBuilder();
		var a = driver.call("__array_alloc_i32", [driver.constInt(4)], Array(I32));
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(10));
		driver.returnValue(driver.call("rle_cross", [a, obj, driver.constBool(true)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 28, "rle_cross");
	}

	static function testBlockLocalFieldGetAndArraySizeWithBarriers():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));

		// First pair before barriers: MUST be deduplicated block-locally
		var l1 = b.arraySize(arr);
		var l2 = b.arraySize(arr);
		var x1 = b.fieldGet(box, "x", I32);
		var x2 = b.fieldGet(box, "x", I32);

		// Barriers: pop resizes arr; mutate_box modifies box.x
		b.call("__array_pop_i32", [arr], I32);
		b.call("mutate_box", [box], I32);

		// After barriers: MUST NOT reuse l1 or x1!
		var l3 = b.arraySize(arr);
		var x3 = b.fieldGet(box, "x", I32);
		b.returnValue(b.add(b.add(l1, l2), b.add(b.add(x1, x2), b.add(l3, x3))));

		var fn = runPass(b.finish("rle_local_barrier", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.ArraySize) == 2,
			"l2 eliminated, l3 preserved across __array_pop barrier");
		expect(countOpcode(body, IrOpcode.FieldGet) == 2, "x2 eliminated, x3 preserved across call barrier");

		var driver = new IrBuilder();
		var a = driver.call("__array_alloc_i32", [driver.constInt(4)], Array(I32));
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(5));
		driver.returnValue(driver.call("rle_local_barrier", [a, obj], I32));
		// l1=4, l2=4, x1=5, x2=5, l3=3, x3=99 -> 8 + 10 + 102 = 120
		verifyAndRun(fn, [makeMutateBoxHelper()], driver.finish("main", I32, Ordinary), 120, "rle_local_barrier");
	}

	// ---- Negative tests (MUST NOT eliminate) ----

	static function testNoEliminateNonDominatingSiblings():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var cond = b.argument("cond", Bool);

		var thenB = b.createBlock();
		var elseB = b.createBlock();
		var merge = b.createBlock();

		b.branch(cond, thenB, elseB);

		b.select(thenB);
		var t = b.add(a, c);
		b.jump(merge);

		b.select(elseB);
		var e = b.add(a, c);
		b.jump(merge);

		b.select(merge);
		var res = b.phi(I32, [{block: thenB.id, value: t}, {block: elseB.id, value: e}]);
		b.returnValue(res);

		var fn = runPass(b.finish("no_sibling", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Add) == 2, "sibling Adds must NOT be deduplicated");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_sibling", [driver.constInt(3), driver.constInt(4), driver.constBool(false)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 7, "no_sibling");
	}

	static function testNoEliminateNonCommutative():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);

		var s1 = b.sub(a, c);
		var s2 = b.sub(c, a);
		var sh1 = b.shiftLeft(a, c);
		var sh2 = b.shiftLeft(c, a);
		b.returnValue(b.add(b.add(s1, s2), b.add(sh1, sh2)));

		var fn = runPass(b.finish("no_noncomm", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Sub) == 2, "a-c and c-a must NOT be deduplicated");
		expect(countOpcode(body, IrOpcode.ShiftLeft) == 2, "a<<c and c<<a must NOT be deduplicated");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_noncomm", [driver.constInt(5), driver.constInt(2)], I32));
		// s1=3, s2=-3, sh1=20, sh2=64 -> 0 + 84 = 84
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 84, "no_noncomm");
	}

	static function testPreserveBranchFusedComparison():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);

		var b1 = b.createBlock();
		var b2 = b.createBlock();
		var b3 = b.createBlock();

		// Entry has a branch-fused Less(a, c)
		var cmp1 = b.less(a, c);
		b.branch(cmp1, b1, b3);

		// b1 ALSO has a branch-fused Less(a, c): must stay fused for HlLower!
		b.select(b1);
		var cmp2 = b.less(a, c);
		b.branch(cmp2, b2, b3);

		b.select(b2);
		b.returnValue(b.constInt(1));

		b.select(b3);
		b.returnValue(b.constInt(0));

		var fn = runPass(b.finish("preserve_branch_cmp", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Less) == 2, "branch-fused comparisons must be preserved");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("preserve_branch_cmp", [driver.constInt(2), driver.constInt(5)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 1, "preserve_branch_cmp");
	}

	static function testNoEliminateTrappingAndConsts():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var cond = b.argument("cond", Bool);

		var thenB = b.createBlock();
		var elseB = b.createBlock();

		var q1 = b.div(a, c);
		var r1 = b.mod(a, c);
		var k1 = b.constInt(7);
		b.branch(cond, thenB, elseB);

		b.select(thenB);
		var q2 = b.div(a, c);
		var r2 = b.mod(a, c);
		var k2 = b.constInt(7);
		b.returnValue(b.add(b.add(q1, q2), b.add(b.add(r1, r2), b.add(k1, k2))));

		b.select(elseB);
		b.returnValue(b.add(q1, k1));

		var fn = runPass(b.finish("no_trap_const", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Div) == 2, "Div must NOT be deduplicated");
		expect(countOpcode(body, IrOpcode.Mod) == 2, "Mod must NOT be deduplicated");
		expect(countOpcode(body, IrOpcode.ConstInt) == 2, "ConstInt must NOT be deduplicated across blocks");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_trap_const",
			[driver.constInt(11), driver.constInt(3), driver.constBool(true)], I32));
		// q=3, r=2, k=7 -> 6 + 4 + 14 = 24
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 24, "no_trap_const");
	}

	static function testNoEliminateFieldSetBarrierAndValueObject():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var val = b.argument("val", Obj(SymbolTable.intern("ValBox")));

		var x1 = b.fieldGet(box, "x", I32);
		b.fieldSet(box, "x", b.constInt(42));
		var x2 = b.fieldGet(box, "x", I32);

		// Plain non-native-layout value-object FieldGet IS deduplicated when unwritten.
		var v1 = b.fieldGet(val, "v", I32);
		var v2 = b.fieldGet(val, "v", I32);

		b.returnValue(b.add(b.add(x1, x2), b.add(v1, v2)));

		var fn = runPass(b.finish("no_fieldset_val", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.FieldGet) == 3,
			"FieldGet across FieldSet stays (2), duplicate value-object FieldGet deduplicates (1)");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(10));
		var vobj = driver.valueInit("ValBox");
		driver.fieldSet(vobj, "v", driver.constInt(3));
		driver.returnValue(driver.call("no_fieldset_val", [obj, vobj], I32));
		// x1=10, x2=42, v1=3, v2=3 -> 58
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 58, "no_fieldset_val");
	}

	static function testValueObjectFieldGvnAndBarriers():Void {
		// 1. Nested value-object FieldGet chain collapses in one pass, and writing an unrelated scalar field preserves it.
		var b = new IrBuilder();
		var holder = b.argument("holder", Obj(SymbolTable.intern("ValHolder")));
		var a = b.fieldGet(holder, "inner", Obj(SymbolTable.intern("ValBox")));
		var v1 = b.fieldGet(a, "v", I32);
		b.fieldSet(a, "w", b.constInt(99));
		var a2 = b.fieldGet(holder, "inner", Obj(SymbolTable.intern("ValBox")));
		var v2 = b.fieldGet(a2, "v", I32);
		b.returnValue(b.add(v1, v2));
		var fn = runPass(b.finish("val_nested_cse", I32, Ordinary));
		expect(countOpcode(fn.encodedBody(), IrOpcode.FieldGet) == 2,
			"nested value-object FieldGet chain must collapse to 2 loads across unrelated scalar FieldSet");

		// 2. Writing a value-object field (interior copy!) MUST invalidate value-object FieldGet facts.
		var b2 = new IrBuilder();
		var h2 = b2.argument("holder", Obj(SymbolTable.intern("ValHolder")));
		var replacement = b2.argument("replacement", Obj(SymbolTable.intern("ValBox")));
		var interior = b2.fieldGet(h2, "inner", Obj(SymbolTable.intern("ValBox")));
		var beforeCopy = b2.fieldGet(interior, "v", I32);
		b2.fieldSet(h2, "inner", replacement);
		var afterCopy = b2.fieldGet(interior, "v", I32);
		b2.returnValue(b2.add(beforeCopy, afterCopy));
		var fn2 = runPass(b2.finish("val_copy_barrier", I32, Ordinary));
		expect(countOpcode(fn2.encodedBody(), IrOpcode.FieldGet) == 3,
			"value-object copy FieldSet must block FieldGet CSE on interior pointers");

		// 3. Flat native-layout value objects also deduplicate pure reads, while FieldSet of the same field is a barrier.
		var b3 = new IrBuilder();
		var nv = b3.argument("nv", Obj(SymbolTable.intern("NativeVal")));
		var n1 = b3.fieldGet(nv, "n", I32);
		var n2 = b3.fieldGet(nv, "n", I32);
		b3.fieldSet(nv, "n", b3.constInt(7));
		var n3 = b3.fieldGet(nv, "n", I32);
		b3.returnValue(b3.add(b3.add(n1, n2), n3));
		var fn3 = runPass(b3.finish("native_val_cse", I32, Ordinary));
		expect(countOpcode(fn3.encodedBody(), IrOpcode.FieldGet) == 2,
			"flat value-object FieldGet deduplicates pure reads but respects FieldSet barrier");
	}

	static function testNoEliminateWithTryCatch():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);

		var bodyB = b.createBlock();
		var handler = b.createBlock();
		var afterTry = b.createBlock();

		b.beginTry(handler, afterTry, false);
		b.jump(bodyB);

		b.select(bodyB);
		var s1 = b.add(a, c);
		var s2 = b.add(a, c);
		var sum = b.add(s1, s2);
		b.jump(afterTry);

		b.select(handler);
		b.caught(Dyn);
		b.returnValue(b.constInt(-1));

		b.select(afterTry);
		b.endTry(handler, false);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_try", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Add) == 3, "functions with try/catch must be skipped completely");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_try", [driver.constInt(4), driver.constInt(6)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 20, "no_try");
	}

	static function testNoEliminateCheckField():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var c1 = b.fieldGet(box, IrReceiverCheck.CHECK_FIELD, I32);
		var c2 = b.fieldGet(box, IrReceiverCheck.CHECK_FIELD, I32);
		b.returnValue(b.add(c1, c2));

		var fn = runPass(b.finish("no_check_field", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.FieldGet) == 2, "CHECK_FIELD FieldGet must NOT be eliminated");
	}

	static function testRuntimePurityAndPureEqual():Void {
		// Pure runtime calls (__string_concat, __array_alloc_i32) and null-check Equal preserve both
		// ArraySize and FieldGet across blocks.
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var s = b.argument("s", Bytes);
		var cond = b.argument("cond", Bool);

		var thenB = b.createBlock();
		var elseB = b.createBlock();

		var l1 = b.arraySize(arr);
		var x1 = b.fieldGet(box, "x", I32);
		b.call("__string_concat", [s, s], Bytes);
		b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		var _isNull = b.equal(box, b.constNull(Obj(SymbolTable.intern("Box"))));
		b.branch(cond, thenB, elseB);

		b.select(thenB);
		var l2 = b.arraySize(arr);
		var x2 = b.fieldGet(box, "x", I32);
		b.returnValue(b.add(b.add(l1, l2), b.add(x1, x2)));

		b.select(elseB);
		b.returnValue(b.add(l1, x1));

		var fn = runPass(b.finish("runtime_purity", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.ArraySize) == 1,
			"ArraySize should deduplicate across pure runtime calls and null Equal");
		expect(countOpcode(body, IrOpcode.FieldGet) == 1,
			"FieldGet should deduplicate across pure runtime calls and null Equal");

		var driver = new IrBuilder();
		var a = driver.call("__array_alloc_i32", [driver.constInt(4)], Array(I32));
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(10));
		driver.returnValue(driver.call("runtime_purity",
			[a, obj, driver.constString("hi"), driver.constBool(true)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 28, "runtime_purity");

		// __array_push_i32 preserves FieldGet, but MUST invalidate ArraySize!
		var b2 = new IrBuilder();
		var arr2 = b2.argument("arr", Array(I32));
		var box2 = b2.argument("box", Obj(SymbolTable.intern("Box")));
		var al1 = b2.arraySize(arr2);
		var fx1 = b2.fieldGet(box2, "x", I32);
		b2.call("__array_push_i32", [arr2, b2.constInt(7)], I32);
		var al2 = b2.arraySize(arr2);
		var fx2 = b2.fieldGet(box2, "x", I32);
		b2.returnValue(b2.add(b2.add(al1, al2), b2.add(fx1, fx2)));

		var fn2 = runPass(b2.finish("push_purity", I32, Ordinary));
		var body2 = fn2.encodedBody();
		expect(countOpcode(body2, IrOpcode.ArraySize) == 2,
			"ArraySize MUST NOT deduplicate across __array_push_i32");
		expect(countOpcode(body2, IrOpcode.FieldGet) == 1,
			"FieldGet SHOULD deduplicate across __array_push_i32");

		var driver2 = new IrBuilder();
		var a2 = driver2.call("__array_alloc_i32", [driver2.constInt(4)], Array(I32));
		var obj2 = driver2.newObject("Box");
		driver2.fieldSet(obj2, "x", driver2.constInt(10));
		driver2.returnValue(driver2.call("push_purity", [a2, obj2], I32));
		// al1=4, al2=5, fx1=10, fx2=10 -> 9 + 20 = 29
		verifyAndRun(fn2, [], driver2.finish("main", I32, Ordinary), 29, "push_purity");
	}

	static function testPureCallsEnumFieldAndGlobalGet():Void {
		var b = new IrBuilder();
		var s1 = b.argument("s1", Bytes);
		var s2 = b.argument("s2", Bytes);
		var e = b.argument("e", Enum(SymbolTable.intern("Pair")));
		var cond = b.argument("cond", Bool);

		var thenB = b.createBlock();
		var elseB = b.createBlock();

		var len1 = b.call("__string_length", [s1], I32);
		var eq1 = b.call("__string_equal", [s1, s2], Bool);
		var ef0a = b.enumField(e, 0, 0, I32);
		var ef1 = b.enumField(e, 0, 1, I32);
		var g1 = b.globalGet("g_const", I32);
		var gm1 = b.globalGet("g_mut", I32);
		b.globalSet("g_mut", b.constInt(77));
		var gm2 = b.globalGet("g_mut", I32);
		b.branch(cond, thenB, elseB);

		b.select(thenB);
		var len2 = b.call("__string_length", [s1], I32);
		var eq2 = b.call("__string_equal", [s2, s1], Bool); // commutative!
		var ef0b = b.enumField(e, 0, 0, I32);
		var g2 = b.globalGet("g_const", I32);
		var eqInt = b.createBlock();
		var sum = b.add(b.add(b.add(len1, len2), b.add(ef0a, ef0b)), b.add(b.add(ef1, g1), b.add(g2, b.add(gm1, gm2))));
		b.branch(eq2, eqInt, elseB);

		b.select(eqInt);
		b.returnValue(sum);

		b.select(elseB);
		b.returnValue(b.add(len1, b.add(ef0a, b.add(g1, gm1))));

		var fn = runPass(b.finish("pure_calls_enum_global", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Call) == 2,
			"duplicate __string_length and commutative __string_equal should be deduplicated");
		expect(countOpcode(body, IrOpcode.EnumField) == 2,
			"duplicate EnumField(e,0,0) should be deduplicated while EnumField(e,0,1) remains");
		expect(countOpcode(body, IrOpcode.GlobalGet) == 3,
			"g_const should deduplicate across blocks (1), g_mut across GlobalSet must stay (2)");

		var driver = new IrBuilder();
		driver.globalSet("g_const", driver.constInt(5));
		driver.globalSet("g_mut", driver.constInt(3));
		var pair = driver.makeEnum("Pair", 0, [driver.constInt(10), driver.constInt(20)]);
		var str = driver.constString("abc");
		driver.returnValue(driver.call("pure_calls_enum_global", [str, str, pair, driver.constBool(true)], I32));
		// len1=3, len2=3, ef0a=10, ef0b=10, ef1=20, g1=5, g2=5, gm1=3, gm2=77 -> 6+20 + 25+85 = 136
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 136, "pure_calls_enum_global");
	}

	static function testImpureEqualAndStructureSetSoundness():Void {
		// Non-null Obj Equal can invoke __compare: MUST NOT CSE and MUST invalidate FieldGet and ArraySize!
		var b = new IrBuilder();
		var box1 = b.argument("box1", Obj(SymbolTable.intern("Box")));
		var box2 = b.argument("box2", Obj(SymbolTable.intern("Box")));
		var arr = b.argument("arr", Array(I32));
		var x1 = b.fieldGet(box1, "x", I32);
		var l1 = b.arraySize(arr);
		var eq1 = b.equal(box1, box2);
		var eq2 = b.equal(box1, box2);
		var x2 = b.fieldGet(box1, "x", I32);
		var l2 = b.arraySize(arr);
		var exitT = b.createBlock();
		var exitF = b.createBlock();
		b.branch(eq1, exitT, exitF);
		b.select(exitT);
		var outT = b.createBlock();
		b.branch(eq2, outT, exitF);
		b.select(outT);
		b.returnValue(b.add(b.add(x1, x2), b.add(l1, l2)));
		b.select(exitF);
		b.returnValue(b.constInt(0));

		var fn = runPass(b.finish("impure_equal_barrier", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.Equal) == 2,
			"non-null Obj Equal must NOT be CSE'd (may invoke __compare)");
		expect(countOpcode(body, IrOpcode.FieldGet) == 2,
			"FieldGet must NOT be deduplicated across non-null Obj Equal");
		expect(countOpcode(body, IrOpcode.ArraySize) == 2,
			"ArraySize must NOT be deduplicated across non-null Obj Equal");

		// StructureSet MUST invalidate FieldGet, while preserving ArraySize!
		var b2 = new IrBuilder();
		var box = b2.argument("box", Obj(SymbolTable.intern("Box")));
		var s = b2.argument("s", Structure(SymbolTable.intern("S")));
		var a = b2.argument("a", Array(I32));
		var fx1 = b2.fieldGet(box, "x", I32);
		var al1 = b2.arraySize(a);
		b2.fieldSet(s, "x", b2.constInt(99));
		var fx2 = b2.fieldGet(box, "x", I32);
		var al2 = b2.arraySize(a);
		b2.returnValue(b2.add(b2.add(fx1, fx2), b2.add(al1, al2)));

		var fn2 = runPass(b2.finish("struct_set_barrier", I32, Ordinary));
		var body2 = fn2.encodedBody();
		expect(countOpcode(body2, IrOpcode.FieldGet) == 2,
			"FieldGet must NOT be deduplicated across StructureSet");
		expect(countOpcode(body2, IrOpcode.ArraySize) == 1,
			"ArraySize SHOULD be deduplicated across StructureSet");
	}

	static function testDuplicateConstOperandCse():Void {
		// Distinct ConstInt rows with the same value unify for expression keys without deleting the ConstInt rows.
		var b = new IrBuilder();
		var x = b.argument("x", I32);
		var m1 = b.bitAnd(x, b.constInt(255));
		var m2 = b.bitAnd(x, b.constInt(255));
		b.returnValue(b.mul(m1, m2));

		var fn = runPass(b.finish("const_operand_cse", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.BitAnd) == 1,
			"duplicate BitAnd with distinct equal ConstInt rows must be CSE'd");
		expect(countOpcode(body, IrOpcode.ConstInt) == 2,
			"ConstInt rows themselves are not deleted by GVN");
		var prog = makeProgram([fn]);
		expect(new IrInterpreter(prog).run("const_operand_cse", [300]) == (300 & 255) * (300 & 255),
			"const_operand_cse semantics preserved");
	}

	static function testConversionRoundTripAndIdentity():Void {
		// 1. `SafeCast(ToDyn(x))` with exact same type folds to `x` (non-value Obj and I32),
		//    and `Int64ToInt(IntToInt64(n))` folds to `n`.
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var dBox = b.toDyn(box);
		var rtBox = b.safeCast(dBox, Obj(SymbolTable.intern("Box")));
		var dN = b.toDyn(n);
		var rtN = b.safeCast(dN, I32);
		var i64 = b.intToInt64(rtN);
		var rtI32 = b.int64ToInt(i64);
		b.returnValue(b.add(b.fieldGet(rtBox, "x", I32), rtI32));

		var fn = runPass(b.finish("conv_roundtrip", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcode(body, IrOpcode.SafeCast) == 0,
			'same-type SafeCast(ToDyn(x)) should fold away, left ${countOpcode(body, IrOpcode.SafeCast)}');
		expect(countOpcode(body, IrOpcode.Int64ToInt) == 0,
			"Int64ToInt(IntToInt64(n)) should fold away");
		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(12));
		driver.returnValue(driver.call("conv_roundtrip", [obj, driver.constInt(30)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 42, "conv_roundtrip");

		// 2. `ToDyn(SafeCast(d))` folds to `d` for plain `Obj(Box)` while preserving `SafeCast`,
		//    but does NOT fold for `Array(I32)` (preserves backend `isArrayRecast` fast path).
		var b2 = new IrBuilder();
		var d = b2.argument("d", Dyn);
		var castBox = b2.safeCast(d, Obj(SymbolTable.intern("Box")));
		var reDynBox = b2.toDyn(castBox);
		var castArr = b2.safeCast(reDynBox, Array(I32));
		var reDynArr = b2.toDyn(castArr);
		var castArr2 = b2.safeCast(reDynArr, Array(Dyn));
		b2.returnValue(b2.arraySize(castArr2));

		var fn2 = runPass(b2.finish("todyn_of_safecast", I32, Ordinary));
		var body2 = fn2.encodedBody();
		expect(countOpcode(body2, IrOpcode.SafeCast) == 3, "all SafeCasts must remain intact");
		expect(countOpcode(body2, IrOpcode.ToDyn) == 1,
			'plain Obj ToDyn(SafeCast) folds while Array ToDyn(SafeCast) stays for isArrayRecast; got ${countOpcode(body2, IrOpcode.ToDyn)}');

		// 3. Value-object `SafeCast(ToDyn(v))` MUST NOT fold (value objects copy through boxes).
		var b3 = new IrBuilder();
		var pt = b3.argument("pt", Obj(SymbolTable.intern("ValPt")));
		var dPt = b3.toDyn(pt);
		var rtPt = b3.safeCast(dPt, Obj(SymbolTable.intern("ValPt")));
		b3.returnValue(b3.fieldGet(rtPt, "x", I32));
		var prog3 = new IrProgram("val_roundtrip");
		prog3.objects = [
			{
				name: "ValPt",
				base: null,
				interfaces: [],
				isValue: true,
				fields: [{name: "x", type: I32, nativeLayout: null}],
				methods: []
			}
		];
		var table3 = IrObjectTable.ofIndex(IrProgramIndex.of(prog3));
		var fn3 = IrGvn.rewriteBody(b3.finish("val_roundtrip", I32, Ordinary), new IrPassScratch(), table3);
		expect(countOpcode(fn3.encodedBody(), IrOpcode.SafeCast) == 1,
			"value-object SafeCast(ToDyn(v)) must NOT be folded");
	}

	public static function main():Void {
		testCommutativeAndCascade();
		testNestedDominatorScopesAndPhi();
		testConversionsUpcastClassId();
		testCrossBlockArraySizeAndFieldGet();
		testBlockLocalFieldGetAndArraySizeWithBarriers();
		testNoEliminateNonDominatingSiblings();
		testNoEliminateNonCommutative();
		testPreserveBranchFusedComparison();
		testNoEliminateTrappingAndConsts();
		testNoEliminateFieldSetBarrierAndValueObject();
		testValueObjectFieldGvnAndBarriers();
		testNoEliminateWithTryCatch();
		testNoEliminateCheckField();
		testRuntimePurityAndPureEqual();
		testPureCallsEnumFieldAndGlobalGet();
		testImpureEqualAndStructureSetSoundness();
		testDuplicateConstOperandCse();
		testConversionRoundTripAndIdentity();
		Sys.println("OK");
	}
}
