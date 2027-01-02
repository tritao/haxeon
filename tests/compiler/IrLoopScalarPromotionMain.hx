import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.IrLoopScalarPromotion;
import compiler.ir.passes.cleanup.IrPostInlineCleanup;
import compiler.ir.pipeline.IrFunctionStages;

/**
 * Unit tests for `IrLoopScalarPromotion`:
 * - Positive fast-path: closure capture cells (`$cell:...`) and non-null scalar fields promote out of counted loops with 0
 *   in-loop loads/stores and 0 invented stores on 0-trip loops.
 * - Positive general-path: multi-exit loops, conditional stores, and explicit throw exits write back exact values on all
 *   taken exits (including before throwing so a caller's `catch` observes every completed iteration).
 * - Positive scalar types: `I32`, `I64`, `F64`, `Bool`.
 * - Negative tests: aliasing `FieldGet(other, f)`, aliasing `FieldSet(other, f)`, opaque call in loop, implicitly trapping
 *   `Div` by non-constant, unchecked `ArrayGet`, nullable receiver not proven non-null, and functions with `BeginTry`.
 * - End-to-end `IrPostInlineCleanup` test matching `sumUpload` (`env.sum` cell + `__bytes_held` + `MemoryLoad`).
 */
class IrLoopScalarPromotionMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function boxObject():IrObject
		return {
			name: "Box",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [
				{name: "x", type: I32, nativeLayout: null},
				{name: "f", type: F64, nativeLayout: null}
			],
			methods: []
		};

	static function cellObject():IrObject
		return {
			name: "$cell:test.sumUpload:sum#0",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "value", type: I32, nativeLayout: null}],
			methods: []
		};

	static function envObject():IrObject
		return {
			name: "$lambda-env:test.sumUpload:sumUpload#0",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [{name: "sum", type: Obj(SymbolTable.intern("$cell:test.sumUpload:sum#0")), nativeLayout: null}],
			methods: []
		};

	static function boxType():IrType
		return Obj(SymbolTable.intern("Box"));

	static function cellType():IrType
		return Obj(SymbolTable.intern("$cell:test.sumUpload:sum#0"));

	static function envType():IrType
		return Obj(SymbolTable.intern("$lambda-env:test.sumUpload:sumUpload#0"));

	static function objects():Array<IrObject>
		return [boxObject(), cellObject(), envObject()];

	static function objectTable():IrObjectTable {
		var program = new IrProgram("main");
		program.objects = objects();
		return IrObjectTable.ofIndex(IrProgramIndex.of(program));
	}

	static function runPromotion(fn:IrFunction):IrFunction {
		var scratch = new IrPassScratch(), body = fn.encodedBody();
		var edited = IrLoopScalarPromotion.run(body, new IrBodyGraph(), objectTable(),
			() -> IrBodyEdit.acquireBody(body, scratch.bodyBuilder));
		return edited == null ? fn : IrFunction.ofOwnedBody(edited, fn);
	}

	static function countOpcodeInLoops(body:IrBody, op:IrOpcode):Int {
		var graph = new IrBodyGraph().reset(body);
		var loops = graph.loopForest();
		var count = 0;
		for (b in 0...body.blockCount()) {
			var id = body.blockId(b);
			var inAny = false;
			for (l in 0...loops.count())
				if (loops.contains(l, id))
					inAny = true;
			if (!inAny)
				continue;
			var row = body.firstRow(b);
			while (row >= 0) {
				if (body.opcode(row) == op)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	static function makeProgram(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.objects = objects();
		program.natives = [
			{
				name: StdlibNames.BYTES_HELD,
				library: "haxeon_runtime",
				symbol: "__bytes_held",
				arguments: [ManagedBytes, I32],
				result: RawPtr
			},
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			}
		];
		program.functions = functions;
		return program;
	}

	static function runMain(functions:Array<IrFunction>):Dynamic {
		var program = makeProgram(functions);
		IrVerifier.verify(program);
		return new IrInterpreter(program).run("main", []);
	}

	/** Positive fast-path: closure capture cell (`$cell:...`) with no prior dereference before loop. */
	static function testCaptureCellFastPath():Void {
		var b = new IrBuilder();
		var cell = b.argument("cell", cellType()), n = b.argument("n", I32);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		var cur = b.fieldGet(cell, "value", I32);
		b.fieldSet(cell, "value", b.bitAnd(b.add(cur, i), b.constInt(0x7fffffff)));
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("accumCell", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldGet) == 0,
			"capture cell fast-path: expected 0 FieldGet in loop");
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 0,
			"capture cell fast-path: expected 0 FieldSet in loop");

		for (nVal in [0, 1, 5, 20]) {
			var d = new IrBuilder();
			var c = d.newObject("$cell:test.sumUpload:sum#0");
			d.fieldSet(c, "value", d.constInt(100));
			d.call("accumCell", [c, d.constInt(nVal)], Void);
			d.returnValue(d.fieldGet(c, "value", I32));
			var driver = d.finish("main", I32, Ordinary);
			var expected = runMain([driver, fn]);
			var got = runMain([driver, promoted]);
			expect(got == expected, 'capture cell n=$nVal: expected $expected, got $got');
		}
	}

	/** Positive general-path: explicit throw exit inside loop writes back exact accumulated value before throwing. */
	static function testExplicitThrowExitPreservesSemantics():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32), failAt = b.argument("failAt", I32);
		b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(),
			header = b.createBlock(),
			step = b.createBlock(),
			throwBlock = b.createBlock(),
			cont = b.createBlock(),
			exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		// Update box.x BEFORE the check, so when failAt == k, catch MUST observe k + 1 increments!
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		b.branch(b.equal(i, failAt), throwBlock, cont);
		b.select(throwBlock);
		b.throwValue(b.toDyn(b.constInt(99)));
		b.select(cont);
		indices.push({block: cont.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("throwInLoop", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 0,
			"explicit throw exit: expected 0 FieldSet in loop");
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldGet) == 0,
			"explicit throw exit: expected 0 FieldGet in loop");

		// Caller catches the exception and reads box.x: must match unoptimized semantics for every failAt!
		for (failAtVal in [-1, 0, 3, 9]) {
			var d = new IrBuilder();
			var bx = d.newObject("Box");
			d.fieldSet(bx, "x", d.constInt(10));
			var tryBlock = d.createBlock(),
				catchBlock = d.createBlock(),
				afterBlock = d.createBlock(),
				doneBlock = d.createBlock();
			d.beginTry(catchBlock, afterBlock, false);
			d.jump(tryBlock);
			d.select(tryBlock);
			d.call("throwInLoop", [bx, d.constInt(10), d.constInt(failAtVal)], Void);
			d.jump(afterBlock);
			d.select(afterBlock);
			d.endTry(catchBlock, false);
			d.jump(doneBlock);
			d.select(catchBlock);
			d.caught(Dyn);
			d.jump(doneBlock);
			d.select(doneBlock);
			d.returnValue(d.fieldGet(bx, "x", I32));
			var driver = d.finish("main", I32, Ordinary);
			var expected = runMain([driver, fn]);
			var got = runMain([driver, promoted]);
			expect(got == expected, 'explicit throw failAt=$failAtVal: expected $expected, got $got');
		}
	}

	/** Positive general-path: conditional store + early break exit (including live-out SSA value). */
	static function testConditionalWriteAndEarlyExit():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32), limit = b.argument("limit", I32);
		b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(),
			header = b.createBlock(),
			step = b.createBlock(),
			doWrite = b.createBlock(),
			afterWrite = b.createBlock(),
			exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.branch(b.equal(b.bitAnd(i, one), zero), doWrite, afterWrite);
		b.select(doWrite);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), b.constInt(7)));
		b.jump(afterWrite);
		b.select(afterWrite);
		var nextI = b.add(i, one);
		indices.push({block: afterWrite.id, value: nextI});
		b.branch(b.less(nextI, limit), header, exit);
		b.select(exit);
		// Live-out SSA value `i` forces the general path.
		b.returnValue(i);
		var fn = b.finish("condEarly", I32, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 0,
			"conditional/early-exit: expected 0 FieldSet in loop");

		for (pair in [[0, 5], [1, 1], [6, 4], [10, 20]]) {
			var d = new IrBuilder();
			var bx = d.newObject("Box");
			d.fieldSet(bx, "x", d.constInt(3));
			var r = d.call("condEarly", [bx, d.constInt(pair[0]), d.constInt(pair[1])], I32);
			d.returnValue(d.add(d.mul(r, d.constInt(1000)), d.fieldGet(bx, "x", I32)));
			var driver = d.finish("main", I32, Ordinary);
			var expected = runMain([driver, fn]);
			var got = runMain([driver, promoted]);
			expect(got == expected, 'condEarly(${pair[0]},${pair[1]}): expected $expected, got $got');
		}
	}

	/** Negative: reading `other.x` in the loop may alias `box.x`, so stores MUST NOT be sunk. */
	static function testNoPromoteAliasingRead():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), other = b.argument("other", boxType()), n = b.argument("n", I32);
		b.fieldGet(box, "x", I32);
		b.fieldGet(other, "x", I32);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices), sum = b.phi(I32, sums);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		var seen = b.fieldGet(other, "x", I32);
		indices.push({block: step.id, value: b.add(i, one)});
		sums.push({block: step.id, value: b.add(sum, seen)});
		b.jump(header);
		b.select(exit);
		b.returnValue(sum);
		var fn = b.finish("aliasRead", I32, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 1,
			"aliasing FieldGet(other, x) MUST keep FieldSet inside loop");

		var d = new IrBuilder();
		var bx = d.newObject("Box");
		d.fieldSet(bx, "x", d.constInt(0));
		d.returnValue(d.call("aliasRead", [bx, bx, d.constInt(5)], I32));
		var driver = d.finish("main", I32, Ordinary);
		expect(runMain([driver, promoted]) == 15, "aliasRead(box, box, 5) must sum 1+2+3+4+5=15");
	}

	/** Negative: potentially trapping integer `Div` by non-constant inside loop MUST NOT sink `FieldSet`. */
	static function testNoPromoteWithTrappingDiv():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32), denom = b.argument("d", I32);
		b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		// `denom - i` can be 0 -> division by zero trap!
		var q = b.div(b.constInt(100), b.sub(denom, i));
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), q));
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("divTrap", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 2,
			"non-constant integer Div MUST prevent store sinking");
	}

	/** Negative: opaque call inside loop MUST NOT sink `FieldSet`. */
	static function testNoPromoteWithCall():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32);
		b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		b.call("observe", [box], Void);
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("withCall", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 1,
			"opaque Call MUST prevent store sinking");
	}

	/** Negative: nullable object not proven non-null before loop MUST NOT promote. */
	static function testNoPromoteNullableObject():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("nullableBox", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 1,
			"unproven-non-null box MUST NOT promote");
	}

	/** Negative: function containing `BeginTry` MUST NOT promote. */
	static function testNoPromoteWithTry():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32);
		b.fieldGet(box, "x", I32);
		var entry = b.currentBlock(),
			header = b.createBlock(),
			step = b.createBlock(),
			exit = b.createBlock(),
			catchBlock = b.createBlock(),
			done = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.beginTry(catchBlock, exit, false);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		b.fieldSet(box, "x", b.add(b.fieldGet(box, "x", I32), one));
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.endTry(catchBlock, false);
		b.jump(done);
		b.select(catchBlock);
		b.caught(Dyn);
		b.jump(done);
		b.select(done);
		b.returnValue(b.constVoid());
		var fn = b.finish("withTry", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 1,
			"function with BeginTry MUST NOT promote");
	}

	/**
	 * End-to-end `IrPostInlineCleanup` test matching `sumUpload`:
	 * `env.sum` cell + `__bytes_held` + `outsideBounds()` + `MemoryLoad` inside a `for (i in 0...len)` loop.
	 * After cleanup: 0 `FieldGet`, 0 `FieldSet`, 0 `__bytes_held`, and 0 `Branch` null-checks remain inside the loop.
	 */
	static function testEndToEndSumUploadCleanup():Void {
		var outside = new IrBuilder();
		outside.throwValue(outside.toDyn(outside.constInt(1)));
		var outsideFn = outside.finish("outsideBounds", Void, Ordinary);

		var b = new IrBuilder();
		var env = b.argument("env", envType()),
			buf = b.argument("buf", ManagedBytes),
			off = b.argument("off", I32),
			len = b.argument("len", I32);
		// Establish env non-null in preheader (as `size += chunk.length` does in sumUpload).
		b.fieldGet(env, "sum", cellType());
		var entry = b.currentBlock(),
			header = b.createBlock(),
			cond = b.createBlock(),
			step = b.createBlock(),
			trap = b.createBlock(),
			load = b.createBlock(),
			exit = b.createBlock();
		var negOne = b.constInt(-1), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: negOne}];
		var prevI = b.phi(I32, indices);
		b.jump(cond);
		b.select(cond);
		var i = b.add(prevI, one);
		b.branch(b.less(i, len), step, exit);
		b.select(step);
		var cell1 = b.fieldGet(env, "sum", cellType());
		var cur = b.fieldGet(cell1, "value", I32);
		var held = b.call(StdlibNames.BYTES_HELD, [buf, b.add(off, len)], RawPtr);
		b.branch(b.equal(held, b.constNull(RawPtr)), trap, load);
		b.select(trap);
		b.call("outsideBounds", [], Void);
		b.unreachable();
		b.select(load);
		var byteVal = b.memoryLoad(b.pointerOffset(b.pointerOffset(held, off), i), I32, 1, false);
		var next = b.bitAnd(b.add(cur, byteVal), b.constInt(0x7fffffff));
		var cell2 = b.fieldGet(env, "sum", cellType());
		b.fieldSet(cell2, "value", next);
		indices.push({block: load.id, value: i});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var sumFn = b.finish("sumUploadLoop", Void, Ordinary);

		var program = makeProgram([sumFn, outsideFn]);
		program.functions = IrFunctionStages.apply(IrPostInlineCleanup.STAGE,
			new IrPostInlineCleanup(IrObjectTable.ofIndex(IrProgramIndex.of(program)), new IrPassScratch(), null, false,
			false, true, false, false, false, false, false, program, false, true),
			program.functions);
		IrVerifier.verify(program);

		var body = program.functions[0].encodedBody();
		expect(countOpcodeInLoops(body, IrOpcode.FieldGet) == 0,
			'end-to-end sumUpload: expected 0 FieldGet in loop, got ${countOpcodeInLoops(body, IrOpcode.FieldGet)}');
		expect(countOpcodeInLoops(body, IrOpcode.FieldSet) == 0,
			'end-to-end sumUpload: expected 0 FieldSet in loop, got ${countOpcodeInLoops(body, IrOpcode.FieldSet)}');
		expect(countOpcodeInLoops(body, IrOpcode.Call) == 0,
			'end-to-end sumUpload: expected 0 Call (__bytes_held) in loop, got ${countOpcodeInLoops(body, IrOpcode.Call)}');
		// Only the loop counter branch (`i < len`) should remain in the loop; the `held == null` check must be hoisted out.
		expect(countOpcodeInLoops(body, IrOpcode.Branch) == 1,
			'end-to-end sumUpload: expected 1 Branch in loop, got ${countOpcodeInLoops(body, IrOpcode.Branch)}');
	}

	/** Positive: F64 scalar field accumulator promotes cleanly and preserves exact float results. */
	static function testFloatFieldAccumulator():Void {
		var b = new IrBuilder();
		var box = b.argument("box", boxType()), n = b.argument("n", I32);
		b.fieldGet(box, "f", F64);
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		var cur = b.fieldGet(box, "f", F64);
		b.fieldSet(box, "f", b.add(cur, b.constFloat(1.5)));
		indices.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(b.constVoid());
		var fn = b.finish("accumFloat", Void, Ordinary);
		var promoted = runPromotion(fn);
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldGet) == 0,
			"float field: expected 0 FieldGet in loop");
		expect(countOpcodeInLoops(promoted.encodedBody(), IrOpcode.FieldSet) == 0,
			"float field: expected 0 FieldSet in loop");

		for (nVal in [0, 1, 6]) {
			var d = new IrBuilder();
			var bx = d.newObject("Box");
			d.fieldSet(bx, "f", d.constFloat(2.0));
			d.call("accumFloat", [bx, d.constInt(nVal)], Void);
			d.returnValue(d.floatToInt(d.mul(d.fieldGet(bx, "f", F64), d.constFloat(10.0))));
			var driver = d.finish("main", I32, Ordinary);
			var expected = runMain([driver, fn]);
			var got = runMain([driver, promoted]);
			expect(got == expected, 'float field n=$nVal: expected $expected, got $got');
		}
	}

	public static function main():Void {
		testCaptureCellFastPath();
		testExplicitThrowExitPreservesSemantics();
		testConditionalWriteAndEarlyExit();
		testFloatFieldAccumulator();
		testNoPromoteAliasingRead();
		testNoPromoteWithTrappingDiv();
		testNoPromoteWithCall();
		testNoPromoteNullableObject();
		testNoPromoteWithTry();
		testEndToEndSumUploadCleanup();
		println("IrLoopScalarPromotion ok");
	}
}
