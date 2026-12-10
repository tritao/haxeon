import compiler.ir.codec.IrBodyCodec;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

class IrEscapeSroaMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function makeObjects():Array<IrObject> {
		var pair:IrObject = {
			name: "Pair",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [
				{name: "x", type: I32},
				{name: "y", type: I32},
				{name: "flag", type: Bool},
				{name: "f", type: F64}
			]
		};
		var subPair:IrObject = {
			name: "SubPair",
			base: "Pair",
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [{name: "z", type: I32}]
		};
		var holder:IrObject = {
			name: "Holder",
			base: null,
			isValue: false,
			interfaces: [],
			methods: [],
			fields: [{name: "inner", type: Obj("Pair")}, {name: "next", type: Obj("Holder")}]
		};
		return [pair, subPair, holder];
	}

	static function makeEnums():Array<IrEnum> {
		var opt:IrEnum = {
			name: "Opt",
			cases: [{name: "None", params: []}, {name: "Some", params: [I32, I32]}]
		};
		var boxOpt:IrEnum = {
			name: "BoxOpt",
			cases: [{name: "Empty", params: []}, {name: "Wrap", params: [Obj("Pair")]}]
		};
		return [opt, boxOpt];
	}

	static function makeProgram(functions:Array<IrFunction>, ?statics:Array<IrStaticField>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.objects = makeObjects();
		program.enums = makeEnums();
		program.natives = [
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			},
			{
				name: "__array_alloc_i8",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i8",
				arguments: [I32],
				result: Array(I8)
			},
			{
				name: "__array_alloc_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_ref",
				arguments: [I32],
				result: Array(Dyn)
			},
			{
				name: "__array_push_i32",
				library: "haxeon_runtime",
				symbol: "__array_push_i32",
				arguments: [Array(I32), I32],
				result: I32
			}
		];
		program.functions = functions;
		if (statics != null)
			program.staticFields = statics;
		return program;
	}

	static function table():IrObjectTable
		return IrObjectTable.of([for (o in makeObjects()) o.name => o]);

	static function runPass(fn:IrFunction, preserveBindings:Bool = true):IrFunction
		return IrEscapeSroa.rewriteBody(fn, table(), new IrPassScratch(), preserveBindings);

	static function testSingleBlockObject():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32), c = b.argument("c", I32);
		var obj = b.newObject("Pair");
		// Receiver check on fresh object should also be eliminated.
		b.call(IrReceiverCheck.NAME, [obj], Void);
		b.fieldSet(obj, "x", a);
		// Read default-initialized field y (0) before writing it.
		var defaultY = b.fieldGet(obj, "y", I32);
		b.fieldSet(obj, "y", c);
		var rx = b.fieldGet(obj, "x", I32);
		var ry = b.fieldGet(obj, "y", I32);
		b.returnValue(b.add(b.add(rx, ry), defaultY));
		var fn = b.finish("singleBlock", I32, Ordinary);
		fn.freeze(new compiler.ir.model.IrBodyBuilder());

		var before = IrBodyCodec.encode(fn);
		var out = runPass(fn);
		expect(before.compare(IrBodyCodec.encode(fn)) == 0, "frozen input function must not be mutated");
		expect(IrRows.count(out, IrOpcode.NewObject) == 0, "single-block NewObject should be eliminated");
		expect(IrRows.count(out, IrOpcode.FieldGet) == 0, "FieldGet should be eliminated");
		expect(IrRows.count(out, IrOpcode.FieldSet) == 0, "FieldSet should be eliminated");
		expect(IrRows.count(out, IrOpcode.Call) == 0, "receiver check on fresh object should be eliminated");

		var program = makeProgram([out]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("singleBlock", [10, 32]) == 42, "single-block SRoA result mismatch");
	}

	static function testInheritedFields():Void {
		var b = new IrBuilder();
		var a = b.argument("a", I32), c = b.argument("c", I32);
		var sub = b.newObject("SubPair");
		b.fieldSet(sub, "x", a);
		b.fieldSet(sub, "z", c);
		var sum = b.add(b.fieldGet(sub, "x", I32), b.fieldGet(sub, "z", I32));
		b.returnValue(sum);
		var fn = b.finish("inherited", I32, Ordinary);

		var out = runPass(fn);
		expect(IrRows.count(out, IrOpcode.NewObject) == 0, "subclass NewObject should be eliminated");
		expect(IrRows.count(out, IrOpcode.FieldGet) == 0, "subclass FieldGet should be eliminated");
		expect(IrRows.count(out, IrOpcode.FieldSet) == 0, "subclass FieldSet should be eliminated");

		var program = makeProgram([out]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("inherited", [15, 27]) == 42, "inherited field SRoA result mismatch");
	}

	static function testMultiBlockDiamondAndLoop():Void {
		// Diamond branch updating a field.
		var b = new IrBuilder();
		var cond = b.argument("cond", Bool);
		var obj = b.newObject("Pair");
		b.fieldSet(obj, "x", b.constInt(1));
		var left = b.createBlock(), right = b.createBlock(), merge = b.createBlock();
		b.branch(cond, left, right);
		b.select(left);
		b.fieldSet(obj, "x", b.constInt(40));
		b.jump(merge);
		b.select(right);
		b.fieldSet(obj, "x", b.constInt(98));
		b.jump(merge);
		b.select(merge);
		b.returnValue(b.add(b.fieldGet(obj, "x", I32), b.constInt(2)));
		var diamond = b.finish("diamond", I32, Ordinary);

		var outDiamond = runPass(diamond);
		expect(IrRows.count(outDiamond, IrOpcode.NewObject) == 0, "diamond NewObject should be eliminated");
		expect(IrRows.count(outDiamond, IrOpcode.Phi) == 1, "diamond SRoA should insert 1 phi");

		// Loop mutating an accumulator object's field.
		var lb = new IrBuilder();
		var n = lb.argument("n", I32);
		var acc = lb.newObject("Pair");
		lb.fieldSet(acc, "x", lb.constInt(0));
		lb.fieldSet(acc, "y", lb.constInt(0));
		var header = lb.createBlock(), loopBody = lb.createBlock(), exit = lb.createBlock();
		lb.jump(header);
		lb.select(header);
		var curI = lb.fieldGet(acc, "y", I32);
		lb.branch(lb.less(curI, n), loopBody, exit);
		lb.select(loopBody);
		var curSum = lb.fieldGet(acc, "x", I32);
		lb.fieldSet(acc, "x", lb.add(curSum, curI));
		lb.fieldSet(acc, "y", lb.add(curI, lb.constInt(1)));
		lb.jump(header);
		lb.select(exit);
		lb.returnValue(lb.fieldGet(acc, "x", I32));
		var loopFn = lb.finish("loopAcc", I32, Ordinary);

		var outLoop = runPass(loopFn);
		expect(IrRows.count(outLoop, IrOpcode.NewObject) == 0, "loop accumulator NewObject should be eliminated");

		var program = makeProgram([outDiamond, outLoop]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("diamond", [true]) == 42 && interp.run("diamond", [false]) == 100,
			"diamond SRoA result mismatch");
		expect(interp.run("loopAcc", [5]) == 10, "loop accumulator SRoA result mismatch");
	}

	static function testNonEscapingEnumAndCascade():Void {
		// Non-escaping MakeEnum across blocks.
		var b = new IrBuilder();
		var a = b.argument("a", I32), c = b.argument("c", I32);
		var e = b.makeEnum("Opt", 1, [a, c]);
		var next = b.createBlock();
		b.jump(next);
		b.select(next);
		var tag = b.enumIndex(e);
		var f0 = b.enumField(e, 1, 0, I32);
		var f1 = b.enumField(e, 1, 1, I32);
		b.returnValue(b.add(tag, b.add(f0, f1)));
		var enumFn = b.finish("enumLocal", I32, Ordinary);

		var outEnum = runPass(enumFn);
		expect(IrRows.count(outEnum, IrOpcode.MakeEnum) == 0, "non-escaping MakeEnum should be eliminated");
		expect(IrRows.count(outEnum, IrOpcode.EnumIndex) == 0, "EnumIndex should be eliminated");
		expect(IrRows.count(outEnum, IrOpcode.EnumField) == 0, "EnumField should be eliminated");

		// Cascading: MakeEnum wrapping a non-escaping NewObject, and outer Holder wrapping inner Pair.
		var cb = new IrBuilder();
		var v = cb.argument("v", I32);
		var inner = cb.newObject("Pair");
		cb.fieldSet(inner, "x", v);
		var wrapped = cb.makeEnum("BoxOpt", 1, [inner]);
		var unwrapped = cb.enumField(wrapped, 1, 0, Obj("Pair"));
		var outer = cb.newObject("Holder");
		cb.fieldSet(outer, "inner", unwrapped);
		var loaded = cb.fieldGet(outer, "inner", Obj("Pair"));
		cb.returnValue(cb.fieldGet(loaded, "x", I32));
		var cascadeFn = cb.finish("cascade", I32, Ordinary);

		var outCascade = runPass(cascadeFn);
		expect(IrRows.count(outCascade, IrOpcode.MakeEnum) == 0, "cascading MakeEnum should be eliminated");
		expect(IrRows.count(outCascade, IrOpcode.NewObject) == 0, "cascading NewObjects should all be eliminated");

		var program = makeProgram([outEnum, outCascade]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("enumLocal", [20, 21]) == 42, "enum SRoA result mismatch");
		expect(interp.run("cascade", [77]) == 77, "cascade SRoA result mismatch");
	}

	static function testEscapingCasesPreserved():Void {
		// 1. Returned object.
		var b = new IrBuilder();
		var retObj = b.newObject("Pair");
		b.fieldSet(retObj, "x", b.constInt(5));
		b.returnValue(retObj);
		var fRet = b.finish("escReturn", Obj("Pair"), Ordinary);
		expect(runPass(fRet) == fRet, "returned object must be preserved");

		// 2. Passed to call.
		b = new IrBuilder();
		var callObj = b.newObject("Pair");
		b.call("sink", [callObj], Void);
		b.returnValue(b.constInt(0));
		var fCall = b.finish("escCall", I32, Ordinary);
		expect(runPass(fCall) == fCall, "object passed to call must be preserved");

		// 3. Stored into another escaping object's field.
		b = new IrBuilder();
		var dst = b.argument("dst", Obj("Holder"));
		var storedObj = b.newObject("Pair");
		b.fieldSet(dst, "inner", storedObj);
		b.returnValue(b.constInt(0));
		var fField = b.finish("escField", I32, Ordinary);
		expect(runPass(fField) == fField, "object stored into field must be preserved");

		// 4. Stored into self field (self-cycle).
		b = new IrBuilder();
		var selfObj = b.newObject("Holder");
		b.fieldSet(selfObj, "next", selfObj);
		b.returnValue(b.constInt(0));
		var fSelf = b.finish("escSelf", I32, Ordinary);
		expect(runPass(fSelf) == fSelf, "object stored into its own field must be preserved");

		// 5. Stored into an array.
		b = new IrBuilder();
		var arr = b.argument("arr", Array(Obj("Pair")));
		var arrObj = b.newObject("Pair");
		b.arraySet(arr, b.constInt(0), arrObj);
		b.returnValue(b.constInt(0));
		var fArr = b.finish("escArray", I32, Ordinary);
		expect(runPass(fArr) == fArr, "object stored into array must be preserved");

		// 6. Stored into a global.
		b = new IrBuilder();
		var globObj = b.newObject("Pair");
		b.globalSet("G", globObj);
		b.returnValue(b.constInt(0));
		var fGlob = b.finish("escGlobal", I32, Ordinary);
		expect(runPass(fGlob) == fGlob, "object stored into global must be preserved");

		// 7. Reference identity comparison (Equal).
		b = new IrBuilder();
		var other = b.argument("other", Obj("Pair"));
		var cmpObj = b.newObject("Pair");
		b.returnValue(b.equal(cmpObj, other));
		var fCmp = b.finish("escEqual", Bool, Ordinary);
		expect(runPass(fCmp) == fCmp, "reference-compared object must be preserved");

		// 8. Cast to Dynamic (ToDyn).
		b = new IrBuilder();
		var dynObj = b.newObject("Pair");
		b.returnValue(b.toDyn(dynObj));
		var fDyn = b.finish("escDyn", Dyn, Ordinary);
		expect(runPass(fDyn) == fDyn, "object cast to Dynamic must be preserved");

		// 9. Used in a Phi.
		b = new IrBuilder();
		var cond = b.argument("cond", Bool),
			existing = b.argument("existing", Obj("Pair")),
			l = b.createBlock(),
			r = b.createBlock(),
			m = b.createBlock();
		b.branch(cond, l, r);
		b.select(l);
		var phiObj = b.newObject("Pair");
		b.fieldSet(phiObj, "x", b.constInt(3));
		b.jump(m);
		b.select(r);
		b.jump(m);
		b.select(m);
		var merged = b.phi(Obj("Pair"), [{block: l.id, value: phiObj}, {block: r.id, value: existing}]);
		b.returnValue(b.fieldGet(merged, "x", I32));
		var fPhi = b.finish("escPhi", I32, Ordinary);
		expect(runPass(fPhi) == fPhi, "object flowing into phi must be preserved");

		// 10. Referenced by a debug binding.
		b = new IrBuilder();
		var dbgObj = b.newObject("Pair");
		b.fieldSet(dbgObj, "x", b.constInt(9));
		b.returnValue(b.fieldGet(dbgObj, "x", I32));
		var binding:IrDebugBinding = {
			identity: "dbg",
			name: "dbg",
			value: dbgObj,
			anchor: compiler.core.SourceAnchor.file("test.hx"),
			scopeStart: 0,
			scopeEnd: 1
		};
		var fDbg = b.finish("escBinding", I32, Ordinary, [binding]);
		expect(runPass(fDbg) == fDbg, "debug-bound object must be preserved");

		// 11. Multi-block NewObject in a function with exception handlers.
		b = new IrBuilder();
		var tryObj = b.newObject("Pair");
		b.fieldSet(tryObj, "x", b.constInt(1));
		var handler = b.createBlock(), after = b.createBlock();
		b.beginTry(handler, after);
		b.fieldSet(tryObj, "x", b.constInt(2));
		b.endTry(handler);
		b.jump(after);
		b.select(handler);
		b.caught();
		b.jump(after);
		b.select(after);
		b.returnValue(b.fieldGet(tryObj, "x", I32));
		var fTry = b.finish("escTry", I32, Ordinary);
		expect(runPass(fTry) == fTry, "multi-block object across try/catch must be preserved");

		// 12. Escaping MakeEnum (returned and compared).
		b = new IrBuilder();
		var escEnum = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.returnValue(escEnum);
		var fEnumRet = b.finish("escEnumRet", Enum("Opt"), Ordinary);
		expect(runPass(fEnumRet) == fEnumRet, "returned MakeEnum must be preserved");

		b = new IrBuilder();
		var otherEnum = b.argument("other", Enum("Opt"));
		var cmpEnum = b.makeEnum("Opt", 1, [b.constInt(1), b.constInt(2)]);
		b.returnValue(b.equal(cmpEnum, otherEnum));
		var fEnumCmp = b.finish("escEnumCmp", Bool, Ordinary);
		expect(runPass(fEnumCmp) == fEnumCmp, "compared MakeEnum must be preserved");
	}

	static function testReleaseBindingPruning():Void {
		var b = new IrBuilder();
		var arg = b.argument("arg", I32);
		var dbgObj = b.newObject("Pair");
		b.fieldSet(dbgObj, "x", arg);
		var loaded = b.fieldGet(dbgObj, "x", I32);
		b.returnValue(b.add(loaded, b.constInt(10)));
		var anchor = compiler.core.SourceAnchor.file("test.hx");
		var bindings:Array<IrDebugBinding> = [
			{identity: "arg", name: "arg", value: arg, anchor: anchor, scopeStart: 0, scopeEnd: 1},
			{identity: "dbg", name: "dbg", value: dbgObj, anchor: anchor, scopeStart: 0, scopeEnd: 1},
			{identity: "loaded", name: "loaded", value: loaded, anchor: anchor, scopeStart: 0, scopeEnd: 1}
		];
		var fn = b.finish("releaseBinding", I32, Ordinary, bindings);

		// Development mode (preserveBindings = true): allocation and bindings preserved.
		var devOut = runPass(fn, true);
		expect(devOut == fn, "dev mode must preserve debug-bound allocation");
		expect(devOut.encodedBody().bindingCount() == 3, "dev mode must keep all bindings");

		// Release mode (preserveBindings = false): allocation eliminated, dead binding pruned, other bindings intact.
		var relOut = runPass(fn, false);
		expect(IrRows.count(relOut, IrOpcode.NewObject) == 0, "release mode must eliminate debug-bound NewObject");
		expect(IrRows.count(relOut, IrOpcode.FieldGet) == 0, "release mode must eliminate FieldGet");
		expect(IrRows.count(relOut, IrOpcode.FieldSet) == 0, "release mode must eliminate FieldSet");
		expect(relOut.encodedBody().bindingCount() == 2, "release mode must prune dead binding to eliminated object");

		var program = makeProgram([relOut]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("releaseBinding", [32]) == 42, "release-mode binding-pruned SRoA result mismatch");
	}

	static function testFixedSizeArraySroa():Void {
		// 1. Single-block fixed-size Array<Int> with ArraySize, default-zero read, receiver check, and writes.
		var b = new IrBuilder();
		var a = b.argument("a", I32), c = b.argument("c", I32);
		var arr = b.call("__array_alloc_i32", [b.constInt(3)], Array(I32));
		b.call(IrReceiverCheck.NAME, [arr], Void);
		var def1 = b.arrayGet(arr, b.constInt(1), I32);
		b.arraySet(arr, b.constInt(0), a);
		b.arraySet(arr, b.constInt(2), c);
		var len = b.arraySize(arr);
		var sum = b.add(b.add(b.arrayGet(arr, b.constInt(0), I32), def1),
			b.add(b.arrayGet(arr, b.constInt(2), I32), len));
		b.returnValue(sum);
		var fnSingle = b.finish("arrSingle", I32, Ordinary);

		var outSingle = runPass(fnSingle, false);
		expect(IrRows.count(outSingle, IrOpcode.Call) == 0, "single-block array alloc + check should be eliminated");
		expect(IrRows.count(outSingle, IrOpcode.ArrayGet) == 0, "ArrayGet should be eliminated");
		expect(IrRows.count(outSingle, IrOpcode.ArraySet) == 0, "ArraySet should be eliminated");
		expect(IrRows.count(outSingle, IrOpcode.ArraySize) == 0, "ArraySize should be eliminated");

		// 2. Multi-block diamond updating fixed-size Array<Int>.
		var db = new IrBuilder();
		var cond = db.argument("cond", Bool);
		var darr = db.call("__array_alloc_i32", [db.constInt(2)], Array(I32));
		db.arraySet(darr, db.constInt(0), db.constInt(1));
		db.arraySet(darr, db.constInt(1), db.constInt(2));
		var left = db.createBlock(), right = db.createBlock(), merge = db.createBlock();
		db.branch(cond, left, right);
		db.select(left);
		db.arraySet(darr, db.constInt(0), db.constInt(40));
		db.jump(merge);
		db.select(right);
		db.arraySet(darr, db.constInt(0), db.constInt(98));
		db.jump(merge);
		db.select(merge);
		db.returnValue(db.add(db.arrayGet(darr, db.constInt(0), I32), db.arrayGet(darr, db.constInt(1), I32)));
		var fnDiamond = db.finish("arrDiamond", I32, Ordinary);

		var outDiamond = runPass(fnDiamond, false);
		expect(IrRows.count(outDiamond, IrOpcode.Call) == 0, "diamond array alloc should be eliminated");
		expect(IrRows.count(outDiamond, IrOpcode.ArrayGet) == 0, "diamond ArrayGet should be eliminated");
		expect(IrRows.count(outDiamond, IrOpcode.ArraySet) == 0, "diamond ArraySet should be eliminated");
		expect(IrRows.count(outDiamond, IrOpcode.Phi) == 1, "diamond array SRoA should insert 1 phi");

		// 3. Narrow integer element storage (Array<I8>) normalizes stored values.
		var nb = new IrBuilder();
		var raw = nb.argument("raw", I32);
		var i8arr = nb.call("__array_alloc_i8", [nb.constInt(2)], Array(I8));
		nb.arraySet(i8arr, nb.constInt(0), raw);
		nb.returnValue(nb.arrayGet(i8arr, nb.constInt(0), I32));
		var fnNarrow = nb.finish("arrNarrow", I32, Ordinary);

		var outNarrow = runPass(fnNarrow, false);
		expect(IrRows.count(outNarrow, IrOpcode.Call) == 0, "narrow array alloc should be eliminated");
		expect(IrRows.count(outNarrow, IrOpcode.ArrayGet) == 0, "narrow ArrayGet should be eliminated");
		expect(IrRows.count(outNarrow, IrOpcode.ArraySet) == 0, "narrow ArraySet should be eliminated");

		// 4. Zero-length array with only ArraySize.
		var zb = new IrBuilder();
		var zarr = zb.call("__array_alloc_i32", [zb.constInt(0)], Array(I32));
		zb.returnValue(zb.arraySize(zarr));
		var fnZero = zb.finish("arrZero", I32, Ordinary);

		var outZero = runPass(fnZero, false);
		expect(IrRows.count(outZero, IrOpcode.Call) == 0, "zero-length array alloc should be eliminated");
		expect(IrRows.count(outZero, IrOpcode.ArraySize) == 0, "zero-length ArraySize should be eliminated");

		// 5. Cascading: fixed-size Array<Pair> holding a non-escaping Pair -> both eliminated!
		var cb = new IrBuilder();
		var v = cb.argument("v", I32);
		var pair = cb.newObject("Pair");
		cb.fieldSet(pair, "x", v);
		var objArr = cb.call("__array_alloc_ref", [cb.constInt(2)], Array(Obj("Pair")));
		cb.arraySet(objArr, cb.constInt(0), pair);
		var got = cb.arrayGet(objArr, cb.constInt(0), Obj("Pair"));
		cb.returnValue(cb.fieldGet(got, "x", I32));
		var fnCascade = cb.finish("arrCascade", I32, Ordinary);

		var outCascade = runPass(fnCascade, false);
		expect(IrRows.count(outCascade, IrOpcode.Call) == 0, "cascading array alloc should be eliminated");
		expect(IrRows.count(outCascade, IrOpcode.NewObject) == 0,
			"cascading NewObject inside array should be eliminated");

		var program = makeProgram([outSingle, outDiamond, outNarrow, outZero, outCascade]);
		IrVerifier.verify(program);
		var interp = new IrInterpreter(program);
		expect(interp.run("arrSingle", [10, 29]) == 42, "single-block array SRoA result mismatch");
		expect(interp.run("arrDiamond", [true]) == 42 && interp.run("arrDiamond", [false]) == 100,
			"diamond array SRoA result mismatch");
		expect(interp.run("arrNarrow", [200]) == -56, "narrow I8 array SRoA sign-extension mismatch");
		expect(interp.run("arrZero", []) == 0, "zero-length array SRoA result mismatch");
		expect(interp.run("arrCascade", [77]) == 77, "cascading array+object SRoA result mismatch");

		// Preserved / unsound array cases:
		// a. Returned array.
		b = new IrBuilder();
		var retArr = b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		b.returnValue(retArr);
		var fRet = b.finish("arrEscRet", Array(I32), Ordinary);
		expect(runPass(fRet, false) == fRet, "returned array must be preserved");

		// b. Non-constant index.
		b = new IrBuilder();
		var dynIdx = b.argument("idx", I32);
		var dynArr = b.call("__array_alloc_i32", [b.constInt(3)], Array(I32));
		b.returnValue(b.arrayGet(dynArr, dynIdx, I32));
		var fDynIdx = b.finish("arrDynIdx", I32, Ordinary);
		expect(runPass(fDynIdx, false) == fDynIdx, "array with dynamic index must be preserved");

		// c. Out-of-bounds constant index (>= len).
		b = new IrBuilder();
		var oobArr = b.call("__array_alloc_i32", [b.constInt(3)], Array(I32));
		b.returnValue(b.arrayGet(oobArr, b.constInt(3), I32));
		var fOob = b.finish("arrOob", I32, Ordinary);
		expect(runPass(fOob, false) == fOob, "array with OOB index must be preserved");

		// d. Negative constant index.
		b = new IrBuilder();
		var negIdxArr = b.call("__array_alloc_i32", [b.constInt(3)], Array(I32));
		b.returnValue(b.arrayGet(negIdxArr, b.constInt(-1), I32));
		var fNegIdx = b.finish("arrNegIdx", I32, Ordinary);
		expect(runPass(fNegIdx, false) == fNegIdx, "array with negative index must be preserved");

		// e. Length > 8.
		b = new IrBuilder();
		var bigArr = b.call("__array_alloc_i32", [b.constInt(9)], Array(I32));
		b.returnValue(b.arraySize(bigArr));
		var fBig = b.finish("arrBig", I32, Ordinary);
		expect(runPass(fBig, false) == fBig, "array with length > 8 must be preserved");

		// f. Negative length.
		b = new IrBuilder();
		var negLenArr = b.call("__array_alloc_i32", [b.constInt(-1)], Array(I32));
		b.returnValue(b.arraySize(negLenArr));
		var fNegLen = b.finish("arrNegLen", I32, Ordinary);
		expect(runPass(fNegLen, false) == fNegLen, "array with negative length must be preserved");

		// g. Dynamic length.
		b = new IrBuilder();
		var dynLen = b.argument("n", I32);
		var dynLenArr = b.call("__array_alloc_i32", [dynLen], Array(I32));
		b.returnValue(b.arraySize(dynLenArr));
		var fDynLen = b.finish("arrDynLen", I32, Ordinary);
		expect(runPass(fDynLen, false) == fDynLen, "array with dynamic length must be preserved");

		// h. Length-mutating call (__array_push_i32).
		b = new IrBuilder();
		var pushArr = b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		b.call("__array_push_i32", [pushArr, b.constInt(5)], I32);
		b.returnValue(b.arrayGet(pushArr, b.constInt(0), I32));
		var fPush = b.finish("arrPush", I32, Ordinary);
		expect(runPass(fPush, false) == fPush, "array passed to push must be preserved");

		// i. Multi-block array across try/catch.
		b = new IrBuilder();
		var tryArr = b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		b.arraySet(tryArr, b.constInt(0), b.constInt(1));
		var handler = b.createBlock(), after = b.createBlock();
		b.beginTry(handler, after);
		b.arraySet(tryArr, b.constInt(0), b.constInt(2));
		b.endTry(handler);
		b.jump(after);
		b.select(handler);
		b.caught();
		b.jump(after);
		b.select(after);
		b.returnValue(b.arrayGet(tryArr, b.constInt(0), I32));
		var fTry = b.finish("arrTry", I32, Ordinary);
		expect(runPass(fTry, false) == fTry, "multi-block array across try/catch must be preserved");
	}

	static function main():Void {
		testSingleBlockObject();
		testInheritedFields();
		testMultiBlockDiamondAndLoop();
		testNonEscapingEnumAndCascade();
		testEscapingCasesPreserved();
		testReleaseBindingPruning();
		testFixedSizeArraySroa();
		Sys.println("PASS: IrEscapeSroa eliminates non-escaping objects/enums/arrays, prunes release bindings, and preserves all escaping cases");
	}
}
