import compiler.core.StdlibNames;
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
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.IrLicm;
import compiler.ir.passes.cleanup.IrPostInlineCleanup;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.TargetCapabilities;

class IrLicmMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function boxObject():IrObject {
		return {
			name: "Box",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [
				{name: "x", type: I32, nativeLayout: null},
				{name: "y", type: I32, nativeLayout: null}
			],
			methods: []
		};
	}

	static function makeProgram(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.objects = [boxObject()];
		program.enums = [
			{
				name: "Color",
				cases: [
					{name: "Red", params: []},
					{name: "Green", params: []},
					{name: "Blue", params: []}
				]
			}
		];
		program.staticFields = [
			{
				name: "g_val",
				type: I32
			}
		];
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
				name: "__bytes_length",
				library: "haxeon_runtime",
				symbol: "__bytes_length",
				arguments: [ManagedBytes],
				result: I32
			},
			{
				name: StdlibNames.BYTES_HELD,
				library: "haxeon_runtime",
				symbol: "__bytes_held",
				arguments: [ManagedBytes, I32],
				result: RawPtr
			},
			{
				name: "__string_equal",
				library: "haxeon_runtime",
				symbol: "__string_equal",
				arguments: [Bytes, Bytes],
				result: Bool
			}
		];
		program.functions = functions;
		return program;
	}

	static function objectTable():IrObjectTable {
		var prog = new IrProgram("main");
		prog.objects = [boxObject()];
		return IrObjectTable.ofIndex(IrProgramIndex.of(prog));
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
		return IrLicm.rewriteBody(fn, new IrPassScratch(), objectTable());

	static function verifyAndRun(fn:IrFunction, extraFunctions:Array<IrFunction>, driver:IrFunction,
			expectedResult:Int, label:String):Void {
		var prog = makeProgram([driver, fn].concat(extraFunctions));
		IrVerifier.verify(prog);
		var interp = new IrInterpreter(prog);
		var got:Dynamic = interp.run("main", []);
		expect(got == expectedResult, '$label: expected $expectedResult, got $got');
	}

	static function makeArrayDriver(targetName:String, extraInts:Array<Int>):IrFunction {
		var b = new IrBuilder();
		var arr = b.newArray(b.constInt(4), Array(I32));
		b.arraySet(arr, b.constInt(0), b.constInt(10));
		b.arraySet(arr, b.constInt(1), b.constInt(20));
		b.arraySet(arr, b.constInt(2), b.constInt(30));
		b.arraySet(arr, b.constInt(3), b.constInt(40));
		var args = [arr];
		for (v in extraInts)
			args.push(b.constInt(v));
		b.returnValue(b.call(targetName, args, I32));
		return b.finish("main", I32, Ordinary);
	}

	static function makeHelperOpaque():IrFunction {
		var b = new IrBuilder();
		var _box = b.argument("box", Obj(SymbolTable.intern("Box")));
		b.returnValue(b.constInt(0));
		return b.finish("opaque_box", I32, Ordinary);
	}

	// ---- Positive tests (MUST hoist) ----

	/** Independent computations extend many live ranges. A dependency chain needs just one result. */
	static function testIntegerPressure():Void {
		for (chain in [false, true]) {
			var b = new IrBuilder();
			var n = b.argument("n", I32), x = b.argument("x", I32);
			var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
			var zero = b.constInt(0), one = b.constInt(1);
			b.jump(header);
			b.select(header);
			var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, indices), sum = b.phi(I32, sums);
			b.branch(b.less(i, n), step, exit);
			b.select(step);
			var value = x, nextSum = sum;
			for (k in 1...13) {
				value = b.mul(chain ? value : x, b.constInt(chain ? 2 : k));
				if (!chain)
					nextSum = b.add(nextSum, value);
			}
			if (chain)
				nextSum = b.add(nextSum, value);
			indices.push({block: step.id, value: b.add(i, one)});
			sums.push({block: step.id, value: nextSum});
			b.jump(header);
			b.select(exit);
			b.returnValue(sum);
			var fn = runPass(b.finish("pressure", I32, Ordinary));
			var moved = countOpcodeInBlock(fn.encodedBody(), entry.id, IrOpcode.Mul);
			expect(chain ? moved == 12 : moved > 0 && moved < 12,
				'expected the whole chain or a subset of independent products, got $moved (chain=$chain)');
			var driver = new IrBuilder();
			driver.returnValue(driver.call("pressure", [driver.constInt(3), driver.constInt(2)], I32));
			verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 6 * (chain ? 4096 : 78), "pressure");
		}
	}

	static function testHoistProfitability():Void {
		for (mode in ["zero", "one", "masked", "two", "unknown"]) {
			var b = new IrBuilder();
			var n = b.argument("n", I32), x = b.argument("x", I32);
			var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
			var zero = b.constInt(0), one = b.constInt(1);
			var limit = switch mode {
				case "zero": zero;
				case "one": one;
				case "masked": b.bitAnd(n, one);
				case "two": b.constInt(2);
				default: n;
			};
			b.jump(header);
			b.select(header);
			var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, indices), sum = b.phi(I32, sums);
			b.branch(b.less(i, limit), step, exit);
			b.select(step);
			var next = sum;
			// Earlier cheap expressions would otherwise consume every available slot.
			for (k in 1...13)
				next = b.add(next, b.add(x, b.constInt(k)));
			next = b.add(next, b.mul(x, b.constInt(7)));
			indices.push({block: step.id, value: b.add(i, one)});
			sums.push({block: step.id, value: next});
			b.jump(header);
			b.select(exit);
			b.returnValue(sum);
			var fn = runPass(b.finish("profit", I32, Ordinary));
			var trips = switch mode {
				case "zero": 0;
				case "two": 2;
				case "unknown": 3;
				default: 1;
			};
			var body = fn.encodedBody();
			expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mul) == (trips > 1 ? 1 : 0),
				'product priority in $mode');
			if (trips <= 1)
				expect(countOpcodeInBlock(body, entry.id, IrOpcode.Add) == 0, 'speculative add in $mode');
			var driver = new IrBuilder();
			driver.returnValue(driver.call("profit", [driver.constInt(3), driver.constInt(2)], I32));
			verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), trips * 116, mode);
		}
	}

	static function testHoistPureArithmetic():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var prod = b.mul(a, c);
		var inv = b.add(prod, b.constInt(5));
		var nextSum = b.add(sum, inv);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var raw = b.finish("hoist_pure", I32, Ordinary);
		raw.freeze(new IrBodyBuilder());
		var before = IrBodyCodec.encode(raw);
		var fn = runPass(raw);
		expect(before.compare(IrBodyCodec.encode(raw)) == 0, "frozen input function must not be mutated");

		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mul) == 1, "Mul should be hoisted to preheader");
		expect(countOpcodeInBlock(body, bodyBlock.id, IrOpcode.Mul) == 0, "Mul should be removed from loop body");
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Add) == 1, "invariant Add should be hoisted to preheader");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("hoist_pure", [driver.constInt(4), driver.constInt(3), driver.constInt(7)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 4 * (3 * 7 + 5), "hoist_pure");
	}

	static function testHoistArraySizeAndCascade():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		// ArraySize in header + cascading Sub(len, 1)
		var len = b.arraySize(arr);
		var one = b.constInt(1);
		var limit = b.sub(len, one);
		b.branch(b.less(i, limit), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_arr_size", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.ArraySize) == 1,
			"ArraySize should be hoisted to preheader");
		expect(countOpcodeInBlock(body, header.id, IrOpcode.ArraySize) == 0,
			"ArraySize should be removed from header");
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Sub) == 1,
			"cascading Sub(len, 1) should be hoisted to preheader");
		expect(countOpcodeInBlock(body, header.id, IrOpcode.Sub) == 0,
			"cascading Sub(len, 1) should be removed from header");

		verifyAndRun(fn, [], makeArrayDriver("hoist_arr_size", []), 60, "hoist_arr_size");
	}

	/**
	 * A header that only joins the loop's values: the condition's `ArraySize`, a block further on, still runs on every
	 * entry. Behind an access that may trap, it must stay where it is.
	 */
	static function testHoistArraySizeAfterJoiningHeader():Void {
		for (trapFirst in [false, true]) {
			var b = new IrBuilder();
			var arr = b.argument("arr", Array(I32)), other = b.argument("other", Array(I32));
			var entry = b.currentBlock();
			var header = b.createBlock(),
				condition = b.createBlock(),
				bodyBlock = b.createBlock(),
				exit = b.createBlock();
			var zero = b.constInt(0), one = b.constInt(1);
			b.jump(header);

			b.select(header);
			var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, iInputs);
			if (trapFirst)
				b.arrayGet(other, i, I32);
			b.jump(condition);

			b.select(condition);
			b.branch(b.less(i, b.arraySize(arr)), bodyBlock, exit);

			b.select(bodyBlock);
			iInputs.push({block: bodyBlock.id, value: b.add(i, one)});
			b.jump(header);

			b.select(exit);
			b.returnValue(i);

			var fn = runPass(b.finish("joining_header", I32, Ordinary));
			var body = fn.encodedBody();
			expect(countOpcodeInBlock(body, entry.id, IrOpcode.ArraySize) == (trapFirst ? 0 : 1),
				'ArraySize after a joining header (trapFirst=$trapFirst)');
			verifyAndRun(fn, [], makeTwoArrayDriver("joining_header"), 4, "joining_header");
		}
	}

	static function makeTwoArrayDriver(targetName:String):IrFunction {
		var b = new IrBuilder();
		var arr = b.newArray(b.constInt(4), Array(I32));
		var other = b.newArray(b.constInt(8), Array(I32));
		b.returnValue(b.call(targetName, [arr, other], I32));
		return b.finish("main", I32, Ordinary);
	}

	static function testHoistFieldGetNonMutating():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var preheader = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();
		var bail = b.createBlock();

		// Guard box != null so box is provably non-null at preheader
		var isNull = b.equal(box, b.constNull(Obj(SymbolTable.intern("Box"))));
		b.branch(isNull, bail, preheader);

		b.select(bail);
		b.returnValue(b.constInt(-1));

		b.select(preheader);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var vx = b.fieldGet(box, "x", I32);
		// Writing a DIFFERENT field `y` must NOT block hoisting `box.x`
		b.fieldSet(box, "y", i);
		var nextSum = b.add(sum, vx);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_field_get", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.FieldGet) == 1,
			"FieldGet(box, x) should be hoisted to preheader");
		expect(countOpcodeInBlock(body, bodyBlock.id, IrOpcode.FieldGet) == 0,
			"FieldGet(box, x) should be removed from loop body");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(11));
		driver.fieldSet(obj, "y", driver.constInt(0));
		driver.returnValue(driver.call("hoist_field_get", [obj, driver.constInt(5)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 55, "hoist_field_get");
	}

	static function testHoistNestedLoops():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var outerPre = b.currentBlock();
		var outerHeader = b.createBlock();
		var innerPre = b.createBlock();
		var innerHeader = b.createBlock();
		var innerBody = b.createBlock();
		var innerExit = b.createBlock();
		var outerExit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(outerHeader);

		b.select(outerHeader);
		var iInputs:Array<IrPhiInput> = [{block: outerPre.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: outerPre.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), innerPre, outerExit);

		b.select(innerPre);
		b.jump(innerHeader);

		b.select(innerHeader);
		var jInputs:Array<IrPhiInput> = [{block: innerPre.id, value: zero}];
		var accInputs:Array<IrPhiInput> = [{block: innerPre.id, value: sum}];
		var j = b.phi(I32, jInputs);
		var acc = b.phi(I32, accInputs);
		b.branch(b.less(j, n), innerBody, innerExit);

		b.select(innerBody);
		var inv = b.mul(a, c);
		var nextAcc = b.add(acc, inv);
		var nextJ = b.add(j, one);
		b.jump(innerHeader);

		jInputs.push({block: innerBody.id, value: nextJ});
		accInputs.push({block: innerBody.id, value: nextAcc});

		b.select(innerExit);
		var nextI = b.add(i, one);
		b.jump(outerHeader);

		iInputs.push({block: innerExit.id, value: nextI});
		sumInputs.push({block: innerExit.id, value: acc});

		b.select(outerExit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_nested", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, outerPre.id, IrOpcode.Mul) == 1,
			"nested invariant Mul should hoist all the way to outer preheader");
		expect(countOpcodeInBlock(body, innerBody.id, IrOpcode.Mul) == 0,
			"nested invariant Mul should be removed from inner body");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("hoist_nested", [driver.constInt(3), driver.constInt(2), driver.constInt(5)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 90, "hoist_nested");
	}

	// ---- Negative tests (MUST NOT hoist) ----

	static function testNoHoistDivModByZero():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var d = b.argument("d", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var q = b.div(a, d);
		var r = b.mod(a, d);
		var nextSum = b.add(sum, b.add(q, r));
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_div", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Div) == 0, "Div must NOT be hoisted");
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mod) == 0, "Mod must NOT be hoisted");

		// Calling with n=0, d=0 MUST return 0 without trapping!
		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_div", [driver.constInt(0), driver.constInt(10), driver.constInt(0)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 0, "no_hoist_div");
	}

	static function testNoHoistFieldGetWhenWritten():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var preheader = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();
		var bail = b.createBlock();

		b.branch(b.equal(box, b.constNull(Obj(SymbolTable.intern("Box")))), bail, preheader);

		b.select(bail);
		b.returnValue(b.constInt(-1));

		b.select(preheader);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var vx = b.fieldGet(box, "x", I32);
		b.fieldSet(box, "x", b.add(vx, one));
		var nextSum = b.add(sum, vx);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_field_written", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.FieldGet) == 0,
			"FieldGet must NOT be hoisted when loop writes that field");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(1));
		driver.returnValue(driver.call("no_hoist_field_written", [obj, driver.constInt(4)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 1 + 2 + 3 + 4, "no_hoist_field_written");
	}

	static function testNoHoistFieldGetWithCall():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var preheader = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();
		var bail = b.createBlock();

		b.branch(b.equal(box, b.constNull(Obj(SymbolTable.intern("Box")))), bail, preheader);

		b.select(bail);
		b.returnValue(b.constInt(-1));

		b.select(preheader);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var vx = b.fieldGet(box, "x", I32);
		b.call("opaque_box", [box], I32);
		var nextSum = b.add(sum, vx);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_field_call", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.FieldGet) == 0,
			"FieldGet must NOT be hoisted when loop contains a call");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(7));
		driver.returnValue(driver.call("no_hoist_field_call", [obj, driver.constInt(3)], I32));
		verifyAndRun(fn, [makeHelperOpaque()], driver.finish("main", I32, Ordinary), 21, "no_hoist_field_call");
	}

	static function testNoHoistArraySizeWhenResized():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		var len = b.arraySize(arr);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.call("__array_pop_i32", [arr], I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_arr_pop", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.ArraySize) == 0,
			"ArraySize must NOT be hoisted when loop calls __array_pop");
		expect(countOpcodeInBlock(body, header.id, IrOpcode.ArraySize) == 1,
			"ArraySize must remain in header");

		// Pops 40 (i=0, len=4 -> len=3), pops 30 (i=1, len=3 -> len=2), then i=2 < 2 is false -> sum=70
		verifyAndRun(fn, [], makeArrayDriver("no_hoist_arr_pop", []), 70, "no_hoist_arr_pop");
	}

	static function testNoHoistArraySizeWithUncheckedArraySet():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var len = b.arraySize(arr);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		// Unchecked ArraySet can grow `arr` (e.g. writing at index 4 on a length-4 array)
		b.arraySet(arr, i, b.constInt(99));
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(i);

		var fn = runPass(b.finish("no_hoist_arr_set", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.ArraySize) == 0,
			"ArraySize must NOT be hoisted when loop has unchecked ArraySet");
		verifyAndRun(fn, [], makeArrayDriver("no_hoist_arr_set", []), 4, "no_hoist_arr_set");
	}

	static function testNoHoistConditionalFieldGetOnNullable():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var cond = b.argument("cond", Bool);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var thenBlock = b.createBlock();
		var latch = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		b.branch(cond, thenBlock, latch);

		b.select(thenBlock);
		var vx = b.fieldGet(box, "x", I32);
		var added = b.add(sum, vx);
		b.jump(latch);

		b.select(latch);
		var mergedSum = b.phi(I32, [{block: bodyBlock.id, value: sum}, {block: thenBlock.id, value: added}]);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: latch.id, value: nextI});
		sumInputs.push({block: latch.id, value: mergedSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_cond_null", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.FieldGet) == 0,
			"conditional FieldGet on possibly-null receiver must NOT be hoisted");

		// Calling with box=null and cond=false MUST return 0 without crashing!
		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_cond_null",
			[driver.constNull(Obj(SymbolTable.intern("Box"))), driver.constInt(3), driver.constBool(false)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 0, "no_hoist_cond_null");
	}

	static function testNoHoistWithTryCatch():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var handler = b.createBlock();
		var afterTry = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.beginTry(handler, afterTry, false);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, afterTry);

		b.select(bodyBlock);
		var inv = b.mul(a, c);
		var nextSum = b.add(sum, inv);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(handler);
		b.caught(Dyn);
		b.returnValue(b.constInt(-1));

		b.select(afterTry);
		b.endTry(handler, false);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_try", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mul) == 0,
			"functions with try/catch must be skipped completely");
		expect(countOpcodeInBlock(body, bodyBlock.id, IrOpcode.Mul) == 1,
			"Mul must remain inside try loop");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_try", [driver.constInt(3), driver.constInt(4), driver.constInt(5)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 60, "no_hoist_try");
	}

	static function testNoHoistWithoutStrictJumpPreheader():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var c = b.argument("c", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		// Entry branches directly to header or exit (not an unconditional Jump preheader)
		b.branch(b.less(zero, n), header, exit);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var inv = b.mul(a, c);
		var nextSum = b.add(sum, inv);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		var res = b.phi(I32, [{block: entry.id, value: zero}, {block: header.id, value: sum}]);
		b.returnValue(res);

		var fn = runPass(b.finish("no_hoist_branch_pre", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mul) == 0,
			"must NOT hoist into a Branch predecessor");
		expect(countOpcodeInBlock(body, bodyBlock.id, IrOpcode.Mul) == 1,
			"Mul must remain in loop body");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_branch_pre",
			[driver.constInt(3), driver.constInt(4), driver.constInt(5)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 60, "no_hoist_branch_pre");
	}

	static function testHoistArraySizeWithNullCheckAndRuntimeCalls():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var s = b.argument("s", Bytes);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var addBlock = b.createBlock();
		var latch = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		var len = b.arraySize(arr);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		var isNull = b.equal(box, b.constNull(Obj(SymbolTable.intern("Box"))));
		b.branch(isNull, latch, addBlock);

		b.select(addBlock);
		var elem = b.arrayGet(arr, i, I32);
		var added = b.add(sum, elem);
		b.jump(latch);

		b.select(latch);
		var mergedSum = b.phi(I32, [{block: bodyBlock.id, value: sum}, {block: addBlock.id, value: added}]);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: latch.id, value: nextI});
		sumInputs.push({block: latch.id, value: mergedSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_arr_null_rt", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.ArraySize) == 1,
			"ArraySize should be hoisted even with Equal(obj, null) in loop");

		var driver = new IrBuilder();
		var a = driver.newArray(driver.constInt(4), Array(I32));
		driver.arraySet(a, driver.constInt(0), driver.constInt(10));
		driver.arraySet(a, driver.constInt(1), driver.constInt(20));
		driver.arraySet(a, driver.constInt(2), driver.constInt(30));
		driver.arraySet(a, driver.constInt(3), driver.constInt(40));
		var obj = driver.newObject("Box");
		driver.returnValue(driver.call("hoist_arr_null_rt", [a, obj, driver.constString("hi")], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 100, "hoist_arr_null_rt");
	}

	static function testHoistFieldGetWithArrayPushAndRuntimeCalls():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var out = b.argument("out", Array(I32));
		var s1 = b.argument("s1", Bytes);
		var s2 = b.argument("s2", Bytes);
		var n = b.argument("n", I32);
		var preheader = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();
		var bail = b.createBlock();

		b.branch(b.equal(box, b.constNull(Obj(SymbolTable.intern("Box")))), bail, preheader);

		b.select(bail);
		b.returnValue(b.constInt(-1));

		b.select(preheader);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var vx = b.fieldGet(box, "x", I32);
		var eq = b.call("__string_equal", [s1, s2], Bool);
		b.call("__array_push_i32", [out, vx], I32);
		var curLen = b.arraySize(out);
		var nextSum = b.add(b.add(sum, vx), curLen);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_fget_push", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.FieldGet) == 1,
			"FieldGet should be hoisted even when loop calls __array_push_i32 and __string_equal");
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.Call) == 1,
			"__string_equal should be hoisted to preheader");
		expect(countOpcodeInBlock(body, preheader.id, IrOpcode.ArraySize) == 0,
			"ArraySize must NOT be hoisted when loop calls __array_push_i32");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.fieldSet(obj, "x", driver.constInt(7));
		var arr = driver.newArray(driver.constInt(0), Array(I32));
		driver.returnValue(driver.call("hoist_fget_push",
			[obj, arr, driver.constString("a"), driver.constString("a"), driver.constInt(3)], I32));
		// i=0: 7+1=8; i=1: 7+2=9; i=2: 7+3=10 -> total 27
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 27, "hoist_fget_push");
	}

	static function testHoistSafeConstantDivMod():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var three = b.constInt(3);
		var q = b.div(a, three);
		var r = b.mod(a, three);
		var nextSum = b.add(sum, b.add(q, r));
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_const_div", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Div) == 1,
			"Div by non-zero non--1 constant should be hoisted");
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Mod) == 1,
			"Mod by non-zero non--1 constant should be hoisted");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("hoist_const_div", [driver.constInt(4), driver.constInt(11)], I32));
		// 11/3=3, 11%3=2 => 5 * 4 = 20
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 20, "hoist_const_div");
	}

	static function testNoHoistSignedDivByNegOne():Void {
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var a = b.argument("a", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var negOne = b.constInt(-1);
		var q = b.div(a, negOne);
		var nextSum = b.add(sum, q);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_div_neg1", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Div) == 0,
			"Signed Div by -1 must NOT be hoisted (INT_MIN / -1 can trap)");

		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_div_neg1", [driver.constInt(0), driver.constInt(-2147483648)], I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 0, "no_hoist_div_neg1");
	}

	static function testNoHoistNullableStringLengthInBody():Void {
		var b = new IrBuilder();
		var s = b.argument("s", ManagedBytes);
		var n = b.argument("n", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var slen = b.call("__bytes_length", [s], I32);
		var nextSum = b.add(sum, slen);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("no_hoist_null_strlen", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Call) == 0,
			"__bytes_length on possibly-null bytes in loop body must NOT be hoisted");

		// Calling with s=null and n=0 MUST return 0 without trapping!
		var driver = new IrBuilder();
		driver.returnValue(driver.call("no_hoist_null_strlen", [driver.constNull(ManagedBytes), driver.constInt(0)],
			I32));
		verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 0, "no_hoist_null_strlen");
	}

	static function testHoistGlobalGetAndRespectWrite():Void {
		// Case 1: GlobalGet without GlobalSet -> MUST hoist
		{
			var b = new IrBuilder();
			var n = b.argument("n", I32);
			var entry = b.currentBlock();
			var header = b.createBlock();
			var bodyBlock = b.createBlock();
			var exit = b.createBlock();

			var zero = b.constInt(0);
			var one = b.constInt(1);
			b.jump(header);

			b.select(header);
			var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, iInputs);
			var sum = b.phi(I32, sumInputs);
			b.branch(b.less(i, n), bodyBlock, exit);

			b.select(bodyBlock);
			var g = b.globalGet("g_val", I32);
			var nextSum = b.add(sum, g);
			var nextI = b.add(i, one);
			b.jump(header);

			iInputs.push({block: bodyBlock.id, value: nextI});
			sumInputs.push({block: bodyBlock.id, value: nextSum});

			b.select(exit);
			b.returnValue(sum);

			var fn = runPass(b.finish("hoist_global", I32, Ordinary));
			var body = fn.encodedBody();
			expect(countOpcodeInBlock(body, entry.id, IrOpcode.GlobalGet) == 1,
				"GlobalGet without GlobalSet should be hoisted to preheader");

			var driver = new IrBuilder();
			driver.globalSet("g_val", driver.constInt(5));
			driver.returnValue(driver.call("hoist_global", [driver.constInt(4)], I32));
			verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 20, "hoist_global");
		}
		// Case 2: GlobalGet WITH GlobalSet in loop -> MUST NOT hoist
		{
			var b = new IrBuilder();
			var n = b.argument("n", I32);
			var entry = b.currentBlock();
			var header = b.createBlock();
			var bodyBlock = b.createBlock();
			var exit = b.createBlock();

			var zero = b.constInt(0);
			var one = b.constInt(1);
			b.jump(header);

			b.select(header);
			var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, iInputs);
			var sum = b.phi(I32, sumInputs);
			b.branch(b.less(i, n), bodyBlock, exit);

			b.select(bodyBlock);
			var g = b.globalGet("g_val", I32);
			b.globalSet("g_val", b.add(g, one));
			var nextSum = b.add(sum, g);
			var nextI = b.add(i, one);
			b.jump(header);

			iInputs.push({block: bodyBlock.id, value: nextI});
			sumInputs.push({block: bodyBlock.id, value: nextSum});

			b.select(exit);
			b.returnValue(sum);

			var fn = runPass(b.finish("no_hoist_global", I32, Ordinary));
			var body = fn.encodedBody();
			expect(countOpcodeInBlock(body, entry.id, IrOpcode.GlobalGet) == 0,
				"GlobalGet must NOT be hoisted when loop writes that global");

			var driver = new IrBuilder();
			driver.globalSet("g_val", driver.constInt(1));
			driver.returnValue(driver.call("no_hoist_global", [driver.constInt(4)], I32));
			verifyAndRun(fn, [], driver.finish("main", I32, Ordinary), 10, "no_hoist_global");
		}
	}

	static function testHoistEnumIndexAcrossOpaqueCall():Void {
		var b = new IrBuilder();
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var n = b.argument("n", I32);
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var color = b.makeEnum("Color", 2, []);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		b.call("opaque_box", [box], I32);
		var idx = b.enumIndex(color);
		var nextSum = b.add(sum, idx);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("hoist_enum_idx", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.EnumIndex) == 1,
			"EnumIndex on non-null MakeEnum should be hoisted even across opaque call");

		var driver = new IrBuilder();
		var obj = driver.newObject("Box");
		driver.returnValue(driver.call("hoist_enum_idx", [obj, driver.constInt(4)], I32));
		verifyAndRun(fn, [makeHelperOpaque()], driver.finish("main", I32, Ordinary), 8, "hoist_enum_idx");
	}

	/**
	 * `ClassId` reads through its operand, so it traps on null: a read under a `!= null` test inside the loop stays there.
	 * The pattern of `IrStageFacts.compactReaders`, whose `stage.holds(slot)` behind `stage != null` crashed the compile
	 * server once its class id was hoisted above the test.
	 */
	static function testNoHoistGuardedClassIdOnNullable():Void {
		function build(name:String, fromNewObject:Bool):{fn:IrFunction, entry:Int} {
			var b = new IrBuilder();
			var argument = b.argument("stage", Obj(SymbolTable.intern("Box")));
			var n = b.argument("n", I32);
			var entry = b.currentBlock();
			var header = b.createBlock();
			var bodyBlock = b.createBlock();
			var thenBlock = b.createBlock();
			var latch = b.createBlock();
			var exit = b.createBlock();

			var zero = b.constInt(0);
			var one = b.constInt(1);
			var stage = fromNewObject ? b.newObject("Box") : argument;
			b.jump(header);

			b.select(header);
			var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var i = b.phi(I32, iInputs);
			var sum = b.phi(I32, sumInputs);
			b.branch(b.less(i, n), bodyBlock, exit);

			b.select(bodyBlock);
			b.branch(b.equal(stage, b.constNull(Obj(SymbolTable.intern("Box")))), latch, thenBlock);

			b.select(thenBlock);
			var added = b.add(sum, b.classId(stage));
			b.jump(latch);

			b.select(latch);
			var mergedSum = b.phi(I32, [{block: bodyBlock.id, value: sum}, {block: thenBlock.id, value: added}]);
			var nextI = b.add(i, one);
			b.jump(header);

			iInputs.push({block: latch.id, value: nextI});
			sumInputs.push({block: latch.id, value: mergedSum});

			b.select(exit);
			b.returnValue(sum);
			return {fn: runPass(b.finish(name, I32, Ordinary)), entry: entry.id};
		}
		function run(fn:IrFunction, stage:IrBuilder->IrValue, expected:Int, label:String):Void {
			var driver = new IrBuilder();
			driver.returnValue(driver.call(fn.name, [stage(driver), driver.constInt(3)], I32));
			var prog = makeProgram([driver.finish("main", I32, Ordinary), fn]);
			prog.classIds.ids.set("Box", 5);
			IrVerifier.verify(prog);
			var got:Dynamic = new IrInterpreter(prog).run("main", []);
			expect(got == expected, '$label: expected $expected, got $got');
		}

		var guarded = build("no_hoist_class_id", false);
		expect(countOpcodeInBlock(guarded.fn.encodedBody(), guarded.entry, IrOpcode.ClassId) == 0,
			"ClassId under a null test on a possibly-null value must NOT be hoisted");
		run(guarded.fn, driver -> driver.constNull(Obj(SymbolTable.intern("Box"))), 0, "no_hoist_class_id null");
		run(guarded.fn, driver -> driver.newObject("Box"), 15, "no_hoist_class_id object");

		var allocated = build("hoist_class_id", true);
		expect(countOpcodeInBlock(allocated.fn.encodedBody(), allocated.entry, IrOpcode.ClassId) == 1,
			"ClassId of a new object should be hoisted");
		run(allocated.fn, driver -> driver.constNull(Obj(SymbolTable.intern("Box"))), 15, "hoist_class_id");
	}

	/**
	 * Floating-point LICM mirrors the integer live-register budget in call-free loops and declines to hoist cheap
	 * float `FieldGet` loads across loops that retain a real call (where all XMM registers are caller-saved on x64).
	 * `__math_sqrt` is no such call: every backend computes it in place.
	 */
	static function testFloatPressureAndCallFieldGet():Void {
		var fbox:IrObject = {
			name: "FBox",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [
				{name: "x", type: F64, nativeLayout: null},
				{name: "y", type: F64, nativeLayout: null}
			],
			methods: []
		};
		var fboxProg = new IrProgram("main");
		fboxProg.objects = [fbox];
		var fboxTable = IrObjectTable.ofIndex(IrProgramIndex.of(fboxProg));

		function buildFloatLoop(name:String, mode:String):{fn:IrFunction, preheader:Int} {
			var b = new IrBuilder();
			var box = b.argument("box", Obj(SymbolTable.intern("FBox")));
			var n = b.argument("n", I32);
			var other = b.argument("other", Obj(SymbolTable.intern("FBox")));
			var log = b.argument("log", Array(I32));
			var preheader = b.createBlock();
			var header = b.createBlock();
			var bodyBlock = b.createBlock();
			var exit = b.createBlock();
			var bail = b.createBlock();

			b.branch(b.equal(box, b.constNull(Obj(SymbolTable.intern("FBox")))), bail, preheader);
			b.select(bail);
			b.returnValue(b.constFloat(0.0));

			b.select(preheader);
			var zero = b.constInt(0), one = b.constInt(1), fzero = b.constFloat(0.0), four = b.constFloat(4.0);
			b.jump(header);

			b.select(header);
			var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
			var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: fzero}];
			var i = b.phi(I32, iInputs), sum = b.phi(F64, sumInputs);
			b.branch(b.less(i, n), bodyBlock, exit);

			b.select(bodyBlock);
			var fx = b.fieldGet(box, "x", F64);
			var fy = b.fieldGet(box, "y", F64);
			var term = switch mode {
				case "variant-math" | "variant-math-writes":
					var fi = b.intToFloat(i);
					var rt = b.call("__math_sqrt", [b.add(fi, four)], F64);
					// `other` may be `box`, so its `x` is not the same every turn.
					if (mode == "variant-math-writes")
						b.fieldSet(other, "x", rt);
					b.add(b.add(fx, fy), rt);
				case "real-call":
					// Writes no field, but is a callee all the same.
					b.call("__array_push_i32", [log, i], I32);
					b.add(fx, fy);
				case "invariant-call":
					var rt = b.call("__math_sqrt", [four], F64);
					b.add(b.add(fx, fy), rt);
				default:
					b.add(fx, fy);
			};
			var nextSum = b.add(sum, term);
			var nextI = b.add(i, one);
			b.jump(header);
			iInputs.push({block: bodyBlock.id, value: nextI});
			sumInputs.push({block: bodyBlock.id, value: nextSum});

			b.select(exit);
			b.returnValue(sum);
			return {
				fn: IrLicm.rewriteBody(b.finish(name, F64, Ordinary), new IrPassScratch(), fboxTable),
				preheader: preheader.id
			};
		}

		// 1. Call-free loop: hoists both F64 FieldGets.
		var callFree = buildFloatLoop("f_call_free", "call-free");
		expect(countOpcodeInBlock(callFree.fn.encodedBody(), callFree.preheader, IrOpcode.FieldGet) == 2,
			"call-free loop should hoist both F64 FieldGets");

		// 2. A loop-variant __math_sqrt is computed in place: both F64 FieldGets still hoist, as in the inner loop of nbody.
		var variantMath = buildFloatLoop("f_variant_math", "variant-math");
		expect(countOpcodeInBlock(variantMath.fn.encodedBody(), variantMath.preheader, IrOpcode.FieldGet) == 2,
			"a loop-variant __math_sqrt should not keep F64 FieldGets in the loop");

		// 2.1. A field written through another reference stays; the field nothing writes still hoists.
		var writes = buildFloatLoop("f_variant_math_writes", "variant-math-writes");
		expect(countOpcodeInBlock(writes.fn.encodedBody(), writes.preheader, IrOpcode.FieldGet) == 1,
			"only the field the loop does not write should hoist");

		// 2.2. A call that leaves the loop's code keeps F64 loads in the loop.
		var realCall = buildFloatLoop("f_real_call", "real-call");
		expect(countOpcodeInBlock(realCall.fn.encodedBody(), realCall.preheader, IrOpcode.FieldGet) == 0,
			"loop with a real call must not hoist F64 FieldGets across the call");

		// 3. Loop whose only call is a loop-invariant __math_sqrt: hoists the call AND then both F64 FieldGets.
		var invCall = buildFloatLoop("f_inv_call", "invariant-call");
		expect(countOpcodeInBlock(invCall.fn.encodedBody(), invCall.preheader, IrOpcode.Call) == 1,
			"loop-invariant __math_sqrt should still hoist");
		expect(countOpcodeInBlock(invCall.fn.encodedBody(), invCall.preheader, IrOpcode.FieldGet) == 2,
			"once the sole call hoists out, F64 FieldGets should hoist too");

		// 3.1. Float loads stop short of the budget for float arithmetic: repeating one is cheap, spilling a carried value is not.
		var names = [for (k in 0...8) 'f$k'];
		var wide:IrObject = {
			name: "Wide",
			base: null,
			interfaces: [],
			isValue: false,
			fields: [for (name in names) {name: name, type: F64, nativeLayout: null}],
			methods: []
		};
		var wideProg = new IrProgram("main");
		wideProg.objects = [wide];
		var bw = new IrBuilder();
		var source = bw.newObject("Wide"), count = bw.argument("n", I32);
		var from = bw.currentBlock(), top = bw.createBlock(), turn = bw.createBlock(), done = bw.createBlock();
		var first = bw.constInt(0), next = bw.constInt(1), nothing = bw.constFloat(0.0);
		bw.jump(top);
		bw.select(top);
		var turns:Array<IrPhiInput> = [{block: from.id, value: first}],
			totals:Array<IrPhiInput> = [{
				block: from.id,
				value: nothing
			}];
		var at = bw.phi(I32, turns), total = bw.phi(F64, totals);
		bw.branch(bw.less(at, count), turn, done);
		bw.select(turn);
		var running = total;
		for (name in names)
			running = bw.add(running, bw.fieldGet(source, name, F64));
		turns.push({block: turn.id, value: bw.add(at, next)});
		totals.push({block: turn.id, value: running});
		bw.jump(top);
		bw.select(done);
		bw.returnValue(total);
		var wideTable = IrObjectTable.ofIndex(IrProgramIndex.of(wideProg));
		var wideOrig = bw.finish("f_wide", F64, Ordinary);
		var wideFn = IrLicm.rewriteBody(wideOrig, new IrPassScratch(), wideTable, null,
			TargetCapabilities.hashLink.floatLoadHoistBudget);
		// HashLink JIT keeps a tighter float load budget (6): the carried total is one of the six.
		expect(TargetCapabilities.hashLink.floatLoadHoistBudget == 6
			&& TargetCapabilities.hashLinkRelease.floatLoadHoistBudget == 6,
			"HashLink JIT targets must keep floatLoadHoistBudget == 6");
		var movedLoads = countOpcodeInBlock(wideFn.encodedBody(), from.id, IrOpcode.FieldGet);
		expect(movedLoads == 5, 'expected five float loads to hoist beside one carried float on HL, got $movedLoads');

		// C/AOT and Wasm targets raise floatLoadHoistBudget so loops like nbody can hoist > 6 float loads.
		for (caps in [TargetCapabilities.hashLinkC, TargetCapabilities.wasmGc, TargetCapabilities.wasm32]) {
			expect(caps.floatLoadHoistBudget > 6, 'expected raised floatLoadHoistBudget for ${caps.profile.key()}');
			var targetFn = IrLicm.rewriteBody(wideOrig, new IrPassScratch(), wideTable, null,
				caps.floatLoadHoistBudget);
			var targetMoved = countOpcodeInBlock(targetFn.encodedBody(), from.id, IrOpcode.FieldGet);
			expect(targetMoved == 8,
				'expected all 8 float loads to hoist with budget ${caps.floatLoadHoistBudget}, got $targetMoved');
		}

		// 4. Independent float computations stop hoisting at FLOAT_LIVE_BUDGET.
		var bp = new IrBuilder();
		var n = bp.argument("n", I32), x = bp.argument("x", F64);
		var entry = bp.currentBlock(), header = bp.createBlock(), step = bp.createBlock(), exit = bp.createBlock();
		var zero = bp.constInt(0), one = bp.constInt(1), fzero = bp.constFloat(0.0);
		bp.jump(header);
		bp.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sums:Array<IrPhiInput> = [{block: entry.id, value: fzero}];
		var i = bp.phi(I32, indices), sum = bp.phi(F64, sums);
		bp.branch(bp.less(i, n), step, exit);
		bp.select(step);
		var nextSum = sum;
		for (k in 1...13)
			nextSum = bp.add(nextSum, bp.mul(x, bp.constFloat(k * 1.5)));
		indices.push({block: step.id, value: bp.add(i, one)});
		sums.push({block: step.id, value: nextSum});
		bp.jump(header);
		bp.select(exit);
		bp.returnValue(sum);
		var fpFn = IrLicm.rewriteBody(bp.finish("f_pressure", F64, Ordinary), new IrPassScratch(), fboxTable);
		var movedMuls = countOpcodeInBlock(fpFn.encodedBody(), entry.id, IrOpcode.Mul);
		expect(movedMuls > 0 && movedMuls < 12,
			'expected float live budget to cap independent float hoists, got $movedMuls');
	}

	static function testHoistLoopInvariantRefToDynAndRespectBudget():Void {
		// 1. Loop-invariant reference `ToDyn(ConstString)` and `ToDyn(Obj)` hoist to preheader,
		//    while scalar boxing `ToDyn(I32)` stays inside the loop.
		var b = new IrBuilder();
		var n = b.argument("n", I32);
		var box = b.argument("box", Obj(SymbolTable.intern("Box")));
		var entry = b.currentBlock(), header = b.createBlock(), step = b.createBlock(), exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var iIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iIn);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		var dynStr = b.toDyn(b.constString("tag"));
		var dynBox = b.toDyn(box);
		var dynInt = b.toDyn(zero); // scalar boxing must NOT hoist
		b.equal(dynStr, dynBox);
		b.equal(dynInt, dynBox);
		iIn.push({block: step.id, value: b.add(i, one)});
		b.jump(header);
		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("hoist_ref_todyn", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.ToDyn) == 2,
			'expected 2 ref ToDyn hoisted to preheader, got ${countOpcodeInBlock(body, entry.id, IrOpcode.ToDyn)}');
		expect(countOpcodeInBlock(body, step.id, IrOpcode.ToDyn) == 1,
			"scalar boxing ToDyn(I32) must remain inside loop");
		IrVerifier.verify(makeProgram([fn]));

		// 2. Cap independent hoisted `ToDyn(ConstString)` at REF_TO_DYN_BUDGET (4).
		var b2 = new IrBuilder();
		var n2 = b2.argument("n", I32);
		var e2 = b2.currentBlock(), h2 = b2.createBlock(), s2 = b2.createBlock(), ex2 = b2.createBlock();
		var z2 = b2.constInt(0), o2 = b2.constInt(1);
		b2.jump(h2);
		b2.select(h2);
		var i2In:Array<IrPhiInput> = [{block: e2.id, value: z2}];
		var i2 = b2.phi(I32, i2In);
		b2.branch(b2.less(i2, n2), s2, ex2);
		b2.select(s2);
		var prev = b2.toDyn(b2.constString("s0"));
		for (k in 1...8) {
			var cur = b2.toDyn(b2.constString('s$k'));
			b2.equal(prev, cur);
			prev = cur;
		}
		i2In.push({block: s2.id, value: b2.add(i2, o2)});
		b2.jump(h2);
		b2.select(ex2);
		b2.returnValue(z2);
		var fn2 = runPass(b2.finish("todyn_budget", I32, Ordinary));
		var hoisted = countOpcodeInBlock(fn2.encodedBody(), e2.id, IrOpcode.ToDyn);
		expect(hoisted == 4, 'expected REF_TO_DYN_BUDGET to cap hoisted ConstString ToDyn at 4, got $hoisted');
		IrVerifier.verify(makeProgram([fn2]));
	}

	/**
	 * Wave-3 `IrPostInlineCleanup`: running GVN before LICM collapses duplicate `__bytes_length` calls to the
	 * dominating preheader length BEFORE LICM counts `liveInts`, so the loop's `Sub(len, 4)` expressions stay
	 * within `INTEGER_LIVE_BUDGET`, hoist to the preheader, and then post-LICM GVN merges all 4 hoisted `Sub`s
	 * into a single `Sub` in the preheader (the `TextEditorLayout.wholeLineRects` pattern).
	 */
	static function testPostInlineGvnBeforeLicmUnblocksBudget():Void {
		var b = new IrBuilder();
		var buf = b.argument("buf", ManagedBytes);
		var n = b.argument("n", I32);
		var a1 = b.argument("a1", I32), a2 = b.argument("a2", I32), a3 = b.argument("a3", I32);
		var entry = b.currentBlock(), header = b.createBlock(), check1 = b.createBlock(), check2 = b.createBlock();
		var check3 = b.createBlock(), check4 = b.createBlock(), latch = b.createBlock(), exit = b.createBlock();

		var preLen = b.call("__bytes_length", [buf], I32);
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iIn), sum = b.phi(I32, sumIn);
		// Pre-populate liveInts = 6 (i, sum, n, a1, a2, a3) + preLen = 7; without pre-LICM GVN, hoisting 4 duplicate
		// __bytes_length calls would push liveInts to 10 >= INTEGER_LIVE_BUDGET (8) and block the Sub(len, 4) rows.
		b.branch(b.less(i, n), check1, exit);

		b.select(check1);
		var l1 = b.call("__bytes_length", [buf], I32);
		var s1 = b.sub(l1, b.constInt(4));
		var t1 = b.add(sum, b.add(s1, a1));
		b.branch(b.less(i, a2), check2, check3);

		b.select(check2);
		var l2 = b.call("__bytes_length", [buf], I32);
		var s2 = b.sub(l2, b.constInt(4));
		var t2 = b.add(t1, s2);
		b.jump(check4);

		b.select(check3);
		var l3 = b.call("__bytes_length", [buf], I32);
		var s3 = b.sub(l3, b.constInt(4));
		var t3 = b.add(t1, b.add(s3, a3));
		b.jump(check4);

		b.select(check4);
		var merged = b.phi(I32, [{block: check2.id, value: t2}, {block: check3.id, value: t3}]);
		var l4 = b.call("__bytes_length", [buf], I32);
		var s4 = b.sub(l4, b.constInt(4));
		var t4 = b.add(merged, s4);
		b.jump(latch);

		b.select(latch);
		var nextI = b.add(i, one);
		iIn.push({block: latch.id, value: nextI});
		sumIn.push({block: latch.id, value: b.add(t4, preLen)});
		b.jump(header);

		b.select(exit);
		b.returnValue(sum);

		var fn = b.finish("gvn_before_licm", I32, Ordinary);
		var prog = makeProgram([fn]);
		var objects = IrObjectTable.ofIndex(IrProgramIndex.of(prog));
		prog.functions = IrFunctionStages.apply(IrPostInlineCleanup.STAGE,
			new IrPostInlineCleanup(objects, new IrPassScratch(), null, false, false, false, false, false, false,
			false, false, prog),
			prog.functions);
		IrVerifier.verify(prog);
		var body = prog.functions[0].encodedBody();
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Sub) == 1,
			'expected all 4 Sub(len, 4) to hoist and post-LICM GVN into 1 Sub in preheader, got ${countOpcodeInBlock(body, entry.id, IrOpcode.Sub)}');
		for (bid in [check1.id, check2.id, check3.id, check4.id])
			expect(countOpcodeInBlock(body, bid, IrOpcode.Sub) == 0,
				'expected zero Sub remaining inside loop block $bid');
		expect(countOpcodeInBlock(body, entry.id, IrOpcode.Call) == 1,
			'expected only 1 __bytes_length call in preheader');
		for (bid in [check1.id, check2.id, check3.id, check4.id])
			expect(countOpcodeInBlock(body, bid, IrOpcode.Call) == 0,
				'expected zero __bytes_length calls remaining inside loop block $bid');

		// Negative soundness check: opaque call inside loop still prevents hoisting mutable FieldGet across it.
		var b2 = new IrBuilder();
		var box = b2.argument("box", Obj(SymbolTable.intern("Box")));
		var n2 = b2.argument("n", I32);
		var e2 = b2.currentBlock(), h2 = b2.createBlock(), s2 = b2.createBlock(), ex2 = b2.createBlock();
		var z2 = b2.constInt(0), o2 = b2.constInt(1);
		var preX = b2.fieldGet(box, "x", I32);
		b2.jump(h2);
		b2.select(h2);
		var i2In:Array<IrPhiInput> = [{block: e2.id, value: z2}];
		var accIn:Array<IrPhiInput> = [{block: e2.id, value: preX}];
		var i2 = b2.phi(I32, i2In), acc = b2.phi(I32, accIn);
		b2.branch(b2.less(i2, n2), s2, ex2);
		b2.select(s2);
		b2.call("opaque_box", [box], I32);
		var loopX = b2.fieldGet(box, "x", I32);
		i2In.push({block: s2.id, value: b2.add(i2, o2)});
		accIn.push({block: s2.id, value: b2.add(acc, loopX)});
		b2.jump(h2);
		b2.select(ex2);
		b2.returnValue(acc);
		var fn2 = b2.finish("gvn_licm_opaque_barrier", I32, Ordinary);
		var prog2 = makeProgram([fn2, makeHelperOpaque()]);
		var objects2 = IrObjectTable.ofIndex(IrProgramIndex.of(prog2));
		prog2.functions = IrFunctionStages.apply(IrPostInlineCleanup.STAGE,
			new IrPostInlineCleanup(objects2, new IrPassScratch(), null, false, false, false, false, false, false,
			false, false, prog2),
			prog2.functions);
		IrVerifier.verify(prog2);
		expect(countOpcodeInBlock(prog2.functions[0].encodedBody(), s2.id, IrOpcode.FieldGet) == 1,
			"FieldGet after opaque call in loop must NOT be CSEd or hoisted across the call");
	}

	/**
	 * `__bytes_held` leaves a loop only when nothing there gives memory back, and where something may collect only when its answer is
	 * compared to null and not read through. Two that ask the same become one. A call counts for what the program's functions do
	 * (`IrFunctionEffects`), and for anything where that is not known.
	 */
	static function testHoistBytesHeld():Void {
		var stays = [
			"unsummarized",
			"frees",
			"frees_far",
			"frees_in_circle",
			"frees_caught",
			"method",
			"closure",
			"native"
		],
			allocates = ["push", "allocates_far"];
		for (work in ["none", "opaque_box", "counts", "calls_in_circle",
			"frees_then_throws"].concat(allocates).concat(stays))
			for (reads in [false, true]) {
				var b = new IrBuilder();
				var buf = b.argument("buf", ManagedBytes),
					n = b.argument("n", I32),
					box = b.argument("box", Obj(SymbolTable.intern("Box"))),
					list = b.argument("list", Array(I32));
				var entry = b.currentBlock(),
					header = b.createBlock(),
					step = b.createBlock(),
					load = b.createBlock(),
					again = b.createBlock(),
					latch = b.createBlock(),
					exit = b.createBlock(),
					gone = b.createBlock();
				var zero = b.constInt(0), one = b.constInt(1);
				b.jump(header);
				b.select(header);
				var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}],
					sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
				var i = b.phi(I32, indices), sum = b.phi(I32, sums);
				b.branch(b.less(i, n), step, exit);
				b.select(step);
				var held = b.call(StdlibNames.BYTES_HELD, [buf, n], RawPtr);
				b.branch(b.equal(held, b.constNull(RawPtr)), gone, load);
				b.select(load);
				var value = reads ? b.memoryLoad(b.pointerOffset(held, i), I32, 1, false) : one;
				switch work {
					case "none":
					case "unsummarized" | "opaque_box": b.call("opaque_box", [box], I32);
					case "push": b.call("__array_push_i32", [list, i], I32);
					case "allocates_far": b.call(work, [list, i], I32);
					case "method": b.methodCall(box, "work", [], I32);
					case "closure": b.callClosure(b.staticClosure("counts", Function([I32], I32)), [i], I32);
					case "native": b.call("__release_memory", [i], I32);
					default: b.call(work, [i], I32);
				}
				var second = b.call(StdlibNames.BYTES_HELD, [buf, n], RawPtr);
				b.branch(b.equal(second, b.constNull(RawPtr)), gone, again);
				b.select(again);
				b.jump(latch);
				b.select(latch);
				indices.push({block: latch.id, value: b.add(i, one)});
				sums.push({block: latch.id, value: b.add(sum, value)});
				b.jump(header);
				b.select(gone);
				b.returnValue(b.constInt(-1));
				b.select(exit);
				b.returnValue(sum);
				var program = makeProgram([b.finish("held", I32, Ordinary),
					makeHelperOpaque()].concat(makeEffectHelpers()));
				program.natives.push({
					name: "__release_memory",
					library: "haxeon_runtime",
					symbol: "__release_memory",
					arguments: [I32],
					result: I32
				});
				program.objects[0].methods.push({
					name: "work",
					functionName: IrSymbol.of("opaque_box")
				});
				cleanUp(program, work != "unsummarized");
				var body = program.functions[0].encodedBody(),
					before = countHeld(body, entry.id),
					total = 0;
				for (block in 0...body.blockCount())
					total += countHeld(body, body.blockId(block));
				var label = '__bytes_held with $work, reads=$reads';
				if (stays.contains(work))
					expect(before == 0 && total == 2, '$label: both stay, got $before of $total');
				else if (allocates.contains(work))
					expect(before == 1 && total == (reads ? 2 : 1),
						'$label: only what is not read through moves, got $before of $total');
				else
					expect(before == 1 && total == 1, '$label: one before the loop, got $before of $total');
			}
	}

	static function cleanUp(program:IrProgram, knowsCallees:Bool):Void {
		program.functions = IrFunctionStages.apply(IrPostInlineCleanup.STAGE,
			new IrPostInlineCleanup(IrObjectTable.ofIndex(IrProgramIndex.of(program)), new IrPassScratch(), null, false,
			false,
			false, false, false, false, false, false, program, false, knowsCallees),
			program.functions);
		IrVerifier.verify(program);
	}

	/** Functions of an `Int` that give one, named for what a call of each does; `allocates_far` takes an array as well. */
	static function makeEffectHelpers():Array<IrFunction> {
		var made:Array<IrFunction> = [];
		function helper(name:String, write:(IrBuilder, IrValue) -> IrValue):Void {
			var b = new IrBuilder(), n = b.argument("n", I32);
			b.returnValue(write(b, n));
			made.push(b.finish(name, I32, Ordinary));
		}
		// One that calls `next` only for a positive argument, so that the circles end.
		function circle(name:String, next:String, frees:Bool):Void {
			var b = new IrBuilder(), n = b.argument("n", I32), more = b.createBlock(), done = b.createBlock();
			b.branch(b.less(b.constInt(0), n), more, done);
			b.select(more);
			b.returnValue(b.call(next, [b.sub(n, b.constInt(1))], I32));
			b.select(done);
			b.returnValue(frees ? b.call("__release_memory", [n], I32) : n);
			made.push(b.finish(name, I32, Ordinary));
		}
		helper("counts", (b, n) -> b.mul(n, b.constInt(3)));
		helper("frees", (b, n) -> b.call("__release_memory", [n], I32));
		helper("frees_near", (b, n) -> b.add(b.call("counts", [n], I32), b.call("frees", [n], I32)));
		helper("frees_far", (b, n) -> b.call("frees_near", [n], I32));
		helper("writes_global", (b, n) -> {
			b.globalSet("g_val", n);
			n;
		});
		circle("calls_in_circle", "calls_back", false);
		circle("calls_back", "calls_in_circle", false);
		circle("frees_in_circle", "frees_back", false);
		circle("frees_back", "frees_in_circle", true);
		{
			var b = new IrBuilder(), list = b.argument("list", Array(I32)), n = b.argument("n", I32);
			b.returnValue(b.call("__array_push_i32", [list, b.call("counts", [n], I32)], I32));
			made.push(b.finish("allocates_far", I32, Ordinary));
		}
		for (caught in [false, true]) {
			var b = new IrBuilder(),
				n = b.argument("n", I32),
				negative = b.createBlock(),
				after = b.createBlock(),
				handler = b.createBlock(),
				protected = b.createBlock(),
				leave = b.createBlock();
			if (caught)
				b.beginTry(handler, after, false);
			b.jump(protected);
			b.select(protected);
			b.branch(b.less(n, b.constInt(0)), negative, leave);
			b.select(leave);
			if (caught)
				b.endTry(handler, false);
			b.jump(after);
			b.select(negative);
			b.call("__release_memory", [n], I32);
			b.throwValue(b.constNull(Dyn));
			b.select(after);
			b.returnValue(n);
			b.select(handler);
			if (caught) {
				b.caught();
				b.returnValue(b.constInt(-1));
			} else
				b.unreachable();
			made.push(b.finish(caught ? "frees_caught" : "frees_then_throws", I32, Ordinary));
		}
		return made;
	}

	/**
	 * A field, a global and an array's length leave a loop whose helper writes and resizes nothing; and a call with the same scalars
	 * as one that dominates it goes, when its callee computes its result from them alone.
	 */
	static function testCalleesKeepLoadsAndRepeat():Void {
		for (callee in ["counts", "writes_global", "frees"]) {
			var b = new IrBuilder(),
				box = b.argument("box", Obj(SymbolTable.intern("Box"))),
				list = b.argument("list", Array(I32)),
				n = b.argument("n", I32),
				entry = b.currentBlock(),
				header = b.createBlock(),
				step = b.createBlock(),
				exit = b.createBlock(),
				zero = b.constInt(0),
				start = b.add(b.fieldGet(box, "y", I32), b.arraySize(list));
			b.jump(header);
			b.select(header);
			var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}],
				sums:Array<IrPhiInput> = [{block: entry.id, value: start}];
			var i = b.phi(I32, indices), sum = b.phi(I32, sums);
			b.branch(b.less(i, n), step, exit);
			b.select(step);
			var once = b.call(callee, [i], I32), twice = b.call(callee, [i], I32);
			var loads = b.add(b.add(b.fieldGet(box, "x", I32), b.globalGet("g_val", I32)), b.arraySize(list));
			indices.push({block: step.id, value: b.add(i, b.constInt(1))});
			sums.push({block: step.id, value: b.add(sum, b.add(b.add(once, twice), loads))});
			b.jump(header);
			b.select(exit);
			b.returnValue(sum);
			var program = makeProgram([b.finish("loads", I32, Ordinary)].concat(makeEffectHelpers()));
			program.natives.push({
				name: "__release_memory",
				library: "haxeon_runtime",
				symbol: "__release_memory",
				arguments: [I32],
				result: I32
			});
			cleanUp(program, true);
			var body = program.functions[0].encodedBody();
			var pure = callee == "counts", left = pure ? 0 : 1;
			for (load in [IrOpcode.FieldGet, IrOpcode.GlobalGet])
				expect(countOpcodeInBlock(body, step.id, load) == left,
					'$callee: opcode $load in the loop $left times');
			expect(countOpcodeInBlock(body, step.id, IrOpcode.ArraySize) == (callee == "frees" ? 1 : 0),
				'$callee: the length leaves the loop unless anything may happen there');
			expect(countOpcodeInBlock(body, step.id, IrOpcode.Call) == (pure ? 1 : 2),
				'$callee: only a pure call made twice is made once');
		}
	}

	static function countHeld(body:IrBody, blockId:Int):Int {
		var count = 0;
		for (block in 0...body.blockCount()) {
			if (body.blockId(block) != blockId)
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && body.symbol(row).name == StdlibNames.BYTES_HELD)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}

	/**
	 * `__bytes_held` (`std.bytes.BytesView.nativeHeld`) writes no fields and resizes no arrays, so its presence in a loop must
	 * not block LICM from hoisting `FieldGet` or `ArraySize` out of the same loop.
	 */
	static function testBytesHeldPreservesFieldAndArrayHoisting():Void {
		var b = new IrBuilder();
		var buf = b.argument("buf", ManagedBytes),
			box = b.argument("box", Obj(SymbolTable.intern("Box"))),
			arr = b.argument("arr", Array(I32)),
			n = b.argument("n", I32);
		b.fieldGet(box, "y", I32);
		b.arraySize(arr);
		var entry = b.currentBlock(),
			header = b.createBlock(),
			step = b.createBlock(),
			gone = b.createBlock(),
			bodyBlk = b.createBlock(),
			exit = b.createBlock();
		var zero = b.constInt(0), one = b.constInt(1);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: zero}],
			sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, indices), sum = b.phi(I32, sums);
		b.branch(b.less(i, n), step, exit);
		b.select(step);
		var held = b.call(StdlibNames.BYTES_HELD, [buf, n], RawPtr);
		b.branch(b.equal(held, b.constNull(RawPtr)), gone, bodyBlk);
		b.select(bodyBlk);
		var x = b.fieldGet(box, "x", I32);
		var len = b.arraySize(arr);
		indices.push({block: bodyBlk.id, value: b.add(i, one)});
		sums.push({block: bodyBlk.id, value: b.add(sum, b.add(x, len))});
		b.jump(header);
		b.select(gone);
		b.returnValue(b.constInt(-1));
		b.select(exit);
		b.returnValue(sum);
		var fn = runPass(b.finish("held_and_fields", I32, Ordinary));
		var body = fn.encodedBody();
		expect(countHeld(body, entry.id) == 1 && countHeld(body, step.id) == 0,
			"__bytes_held must hoist to preheader");
		expect(countOpcodeInBlock(body, bodyBlk.id, IrOpcode.FieldGet) == 0,
			"FieldGet must hoist across __bytes_held");
		expect(countOpcodeInBlock(body, bodyBlk.id, IrOpcode.ArraySize) == 0,
			"ArraySize must hoist across __bytes_held");
	}

	public static function main():Void {
		testHoistBytesHeld();
		testBytesHeldPreservesFieldAndArrayHoisting();
		testCalleesKeepLoadsAndRepeat();
		testIntegerPressure();
		testHoistProfitability();
		testHoistPureArithmetic();
		testHoistArraySizeAndCascade();
		testHoistArraySizeAfterJoiningHeader();
		testHoistFieldGetNonMutating();
		testHoistNestedLoops();
		testNoHoistDivModByZero();
		testNoHoistFieldGetWhenWritten();
		testNoHoistFieldGetWithCall();
		testNoHoistArraySizeWhenResized();
		testNoHoistArraySizeWithUncheckedArraySet();
		testNoHoistConditionalFieldGetOnNullable();
		testNoHoistWithTryCatch();
		testNoHoistWithoutStrictJumpPreheader();
		testHoistArraySizeWithNullCheckAndRuntimeCalls();
		testHoistFieldGetWithArrayPushAndRuntimeCalls();
		testHoistSafeConstantDivMod();
		testNoHoistSignedDivByNegOne();
		testNoHoistNullableStringLengthInBody();
		testHoistGlobalGetAndRespectWrite();
		testHoistEnumIndexAcrossOpaqueCall();
		testNoHoistGuardedClassIdOnNullable();
		testFloatPressureAndCallFieldGet();
		testHoistLoopInvariantRefToDynAndRespectBudget();
		testPostInlineGvnBeforeLicmUnblocksBudget();
		println("OK");
	}
}
